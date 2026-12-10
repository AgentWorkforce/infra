terraform {
  # The postgres module writes the admin password with write-only attributes.
  required_version = ">= 1.11"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 7.0, < 8.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = ">= 3.0, < 4.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.30, < 4.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# Helm and Kubernetes are used only by the optional search module, against the
# existing GKE cluster that runs agent-relay.
data "google_client_config" "this" {}

data "google_project" "this" {
  project_id = var.project_id
}

data "google_container_cluster" "this" {
  count = var.enable_search ? 1 : 0

  project  = var.project_id
  location = var.gke_cluster_location
  name     = var.gke_cluster_name
}

locals {
  gke_cluster = var.enable_search ? data.google_container_cluster.this[0] : null
  gke_private = try(local.gke_cluster.private_cluster_config[0].private_endpoint, "")
  gke_host    = var.enable_search ? "https://${var.gke_use_private_endpoint && local.gke_private != "" ? local.gke_private : local.gke_cluster.endpoint}" : null
  gke_ca      = var.enable_search ? base64decode(data.google_container_cluster.this[0].master_auth[0].cluster_ca_certificate) : null
}

provider "kubernetes" {
  host                   = local.gke_host
  token                  = data.google_client_config.this.access_token
  cluster_ca_certificate = local.gke_ca
}

provider "helm" {
  kubernetes = {
    host                   = local.gke_host
    token                  = data.google_client_config.this.access_token
    cluster_ca_certificate = local.gke_ca
  }
}

# Postgres for relaycontrol, Relaycast and HoopDb (native Sessions history).
# relayhistory is retained so applying this root to a legacy installation can
# never schedule deletion of its history database. The native profile does not
# connect to it. Add a database here if you enable durable-actors or Relayfile.
#
# existing_cloud_sql_instance adopts a Cloud SQL instance another state owns
# (the customer's own Terraform, or the console): this root then reads it,
# creates only the application databases on it, and never manages the
# instance itself.
locals {
  create_postgres       = var.existing_cloud_sql_instance == null
  create_sessions       = var.existing_sessions_bucket == null
  create_cloud_sql_zone = local.create_postgres || !var.existing_cloud_sql_dns_zone
  application_databases = ["relaycontrol", "relaycast", "hoopdb", "relayhistory"]
  # projects/<p>/global/networks/<n>, whether given as a path or a full URL.
  network_path_re = "projects/[^/]+/global/networks/[^/]+$"
}

module "postgres" {
  source = "../../modules/gcp/postgres"
  count  = local.create_postgres ? 1 : 0

  project_id        = var.project_id
  region            = var.region
  name              = "${var.name}-pg"
  network_self_link = var.network_self_link
  kms_key_name      = var.kms_key_name
  # CMEK for the admin password secret needs a replica in the key's region.
  admin_user          = { secret_kms_key = var.admin_secret_kms_key_name, secret_locations = var.admin_secret_kms_key_name == null ? [] : [var.region] }
  databases           = local.application_databases
  deletion_protection = var.deletion_protection
  server_ca_mode      = "GOOGLE_MANAGED_CAS_CA"
  labels              = var.labels
}

data "google_sql_database_instance" "existing" {
  count   = local.create_postgres ? 0 : 1
  project = var.project_id
  name    = var.existing_cloud_sql_instance

  # The API always returns settings for a real instance. Mock providers in the
  # tests cannot fill that deeply nested block, so the settings checks treat a
  # missing block as unknown rather than wrong.
  lifecycle {
    postcondition {
      condition     = self.database_version == "POSTGRES_17"
      error_message = "existing_cloud_sql_instance must be PostgreSQL 17 (database_version POSTGRES_17)."
    }
    postcondition {
      condition     = length(self.settings) == 0 || try(self.settings[0].ip_configuration[0].server_ca_mode, "") == "GOOGLE_MANAGED_CAS_CA"
      error_message = "existing_cloud_sql_instance must use server CA mode GOOGLE_MANAGED_CAS_CA (shared CA): the services verify it with sslmode=verify-full against its DNS name."
    }
    postcondition {
      condition     = length([for i in self.dns_names : i.name if i.connection_type == "PRIVATE_SERVICES_ACCESS"]) == 1
      error_message = "existing_cloud_sql_instance needs a private IP through Private Services Access."
    }
    postcondition {
      condition     = length(self.settings) == 0 || try(regex(local.network_path_re, self.settings[0].ip_configuration[0].private_network), "") == try(regex(local.network_path_re, var.network_self_link), "-")
      error_message = "existing_cloud_sql_instance must have its private IP on network_self_link, the cluster VPC."
    }
  }
}

# The application databases on an adopted instance. ABANDON: destroying this
# root never drops a database on an instance it does not own. Databases that
# already exist (cloud-sql-setup.sh ran, or a previous install's teardown kept
# them) are imported first, not created: see "Bringing your own Terraform" in
# docs/gcp-install/0-START-HERE.md for the import blocks.
resource "google_sql_database" "existing" {
  for_each        = local.create_postgres ? toset([]) : toset(local.application_databases)
  project         = var.project_id
  instance        = var.existing_cloud_sql_instance
  name            = each.value
  deletion_policy = "ABANDON"
}

locals {
  existing_pg_dns = local.create_postgres ? null : one([
    for i in data.google_sql_database_instance.existing[0].dns_names : i.name
    if i.connection_type == "PRIVATE_SERVICES_ACCESS"
  ])
  pg = local.create_postgres ? {
    instance_name            = module.postgres[0].instance_name
    connection_name          = module.postgres[0].connection_name
    private_ip_address       = module.postgres[0].private_ip_address
    dns_name                 = module.postgres[0].dns_name
    server_ca_cert           = module.postgres[0].server_ca_cert
    admin_username           = module.postgres[0].admin_username
    admin_password_secret_id = module.postgres[0].admin_password_secret_id
    database_url_template    = module.postgres[0].database_url_template
    databases                = module.postgres[0].databases
    } : {
    instance_name            = data.google_sql_database_instance.existing[0].name
    connection_name          = data.google_sql_database_instance.existing[0].connection_name
    private_ip_address       = data.google_sql_database_instance.existing[0].private_ip_address
    dns_name                 = local.existing_pg_dns
    server_ca_cert           = nonsensitive(data.google_sql_database_instance.existing[0].server_ca_cert[0].cert)
    admin_username           = trimspace(var.existing_cloud_sql_admin_username)
    admin_password_secret_id = trimspace(var.existing_cloud_sql_admin_password_secret)
    database_url_template    = "postgresql://<role>:<password>@${local.existing_pg_dns}:5432/<database>?sslmode=verify-full"
    databases                = [for d in google_sql_database.existing : d.name]
  }
}

# Shared-CA Cloud SQL certificates carry the instance DNS identity. Resolve
# that identity to the private address inside this VPC so every service can use
# sslmode=verify-full without a proxy or public IP. An adopted instance whose
# owner already created this zone sets existing_cloud_sql_dns_zone = true.
resource "google_dns_managed_zone" "cloud_sql" {
  count       = local.create_cloud_sql_zone ? 1 : 0
  labels      = var.labels
  project     = var.project_id
  name        = "${var.name}-cloud-sql"
  dns_name    = local.pg.dns_name
  description = "Private verified-DNS route to ${var.name} Cloud SQL"
  visibility  = "private"

  lifecycle {
    precondition {
      condition     = can(regex("^[^.].*\\.sql-psa\\.goog\\.$", local.pg.dns_name))
      error_message = "Cloud SQL did not return a private-services-access DNS identity; refusing to create an empty or root private DNS zone."
    }
  }

  private_visibility_config {
    networks {
      network_url = var.network_self_link
    }
  }
}

resource "google_dns_record_set" "cloud_sql" {
  count        = local.create_cloud_sql_zone ? 1 : 0
  project      = var.project_id
  managed_zone = google_dns_managed_zone.cloud_sql[0].name
  name         = local.pg.dns_name
  type         = "A"
  ttl          = 300
  rrdatas      = [local.pg.private_ip_address]
}

# Session objects (Locker), read and written by the native pipeline pods
# through GKE Workload Identity (direct principals; no Google service account).
locals {
  sessions_workloads = concat([
    for sa in ["worker", "alleyoop"] :
    { namespace = var.namespace, name = "${var.release_name}-${sa}" }
    ], [
    # values-gcp.yaml pins the ingest ServiceAccount, whatever the release name;
    # pipeline.tf grants Pub/Sub to the same name.
    { namespace = var.namespace, name = "agent-relay-session-ingest-api" },
    { namespace = var.namespace, name = "agent-relay-read-api" },
    { namespace = var.namespace, name = "agent-relay-search-indexer" },
  ])
}

module "sessions_bucket" {
  source = "../../modules/gcp/object-storage"
  count  = local.create_sessions ? 1 : 0

  project_id   = var.project_id
  bucket_name  = var.sessions_bucket_name
  location     = var.region
  kms_key_name = var.kms_key_name
  workload_identity = {
    direct_kubernetes_service_accounts = local.sessions_workloads
  }
  labels = var.labels
}

# An adopted bucket (existing_sessions_bucket) gets only the same object-level
# Workload Identity grants; its settings stay with the state that owns it.
data "google_storage_bucket" "existing_sessions" {
  count = local.create_sessions ? 0 : 1
  name  = var.existing_sessions_bucket

  lifecycle {
    postcondition {
      condition     = can(regex("^[a-z]+-[a-z]+[0-9]+$", lower(self.location)))
      error_message = "existing_sessions_bucket must be a single-region bucket: the pipeline's locker.region needs one region."
    }
  }
}

resource "google_storage_bucket_iam_member" "existing_sessions" {
  for_each = local.create_sessions ? {} : { for k in local.sessions_workloads : "${k.namespace}/${k.name}" => k }
  bucket   = var.existing_sessions_bucket
  role     = "roles/storage.objectUser"
  member   = "principal://iam.googleapis.com/projects/${data.google_project.this.number}/locations/global/workloadIdentityPools/${var.project_id}.svc.id.goog/subject/ns/${each.value.namespace}/sa/${each.value.name}"
}

locals {
  existing_sessions_location = local.create_sessions ? null : lower(data.google_storage_bucket.existing_sessions[0].location)
  sessions = local.create_sessions ? {
    bucket_name = module.sessions_bucket[0].bucket_name
    region      = module.sessions_bucket[0].region
    } : {
    bucket_name = data.google_storage_bucket.existing_sessions[0].name
    region      = can(regex("^[a-z]+-[a-z]+[0-9]+$", local.existing_sessions_location)) ? local.existing_sessions_location : null
  }
}

# Existing states keep every address: these resources gained count above.
# Created resources stay created: switching an existing install from created
# to adopted (setting existing_* on a state that already owns module.postgres
# or module.sessions_bucket) plans their destruction and is not supported.
# Move ownership with `terraform state rm` and an import into the owning state
# first, then set the existing_* inputs.
moved {
  from = module.postgres
  to   = module.postgres[0]
}

moved {
  from = google_dns_managed_zone.cloud_sql
  to   = google_dns_managed_zone.cloud_sql[0]
}

moved {
  from = google_dns_record_set.cloud_sql
  to   = google_dns_record_set.cloud_sql[0]
}

moved {
  from = module.sessions_bucket
  to   = module.sessions_bucket[0]
}

# Optional: OpenSearch on GKE as the transcript search index.
module "search" {
  source = "../../modules/gcp/search"
  count  = var.enable_search ? 1 : 0

  admin_credentials_secret_name = var.search_admin_credentials_secret_name
  security_config_secret_name   = var.search_security_config_secret_name
  storage_class                 = var.search_storage_class
  labels                        = var.labels
  network_policy = {
    allowed_namespaces = [var.namespace]
  }
}

# Optional: the sessions pipeline's event-driven mode (GCS -> Pub/Sub -> Cloud
# Run functions), instead of the long-running worker stages.
module "functions" {
  source = "../../modules/gcp/functions"
  count  = var.enable_functions ? 1 : 0

  project_id            = var.project_id
  region                = var.region
  name                  = var.name
  bucket_name           = local.sessions.bucket_name
  source_archive        = var.pipeline_source_archive
  vpc_connector         = var.vpc_connector
  notification_channels = var.notification_channels
  labels                = var.labels
}
