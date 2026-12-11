variable "account_id" {
  description = "Exact target AWS account. The provider refuses any other account. Use the allocated account from Pippen in sandbox mode."
  type        = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be the exact 12-digit AWS account ID."
  }
}

variable "region" {
  description = "AWS region for this environment."
  type        = string
  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]+$", var.region))
    error_message = "region must be an explicit AWS region."
  }
}

variable "environment" {
  description = "Unique environment slug, e.g. dev, staging, production or team-a. It scopes resource names, tags, the namespace and the verification prefix."
  type        = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9]*(-[a-z0-9]+)*$", var.environment)) && length(var.environment) <= 16
    error_message = "environment must be a lowercase slug of at most 16 characters."
  }
}

variable "environment_class" {
  description = "Sizing/protection tier; environment names remain independent of this classification."
  type        = string
  default     = "development"
  validation {
    condition     = contains(["development", "staging", "production"], var.environment_class)
    error_message = "environment_class must be development, staging or production."
  }
}

variable "name_prefix" {
  description = "Product prefix. prefix-environment must be at most 21 characters. For Pippen use e.g. pippen-sbx-ar."
  type        = string
  default     = "agent-relay"
  validation {
    condition     = can(regex("^[a-z][a-z0-9]*(-[a-z0-9]+)*$", var.name_prefix))
    error_message = "name_prefix must be a lowercase slug."
  }
}

variable "enable_database" {
  description = "Create this environment's RDS/Aurora PostgreSQL (module.postgres). Default true: self-host keeps it. false is an opt-out for an environment whose databases live elsewhere: no database resource is created, private_subnet_ids/database_security_group_ids are not required (unless pipeline_runtime=lambda, which needs both modules), and the postgres verification/binding outputs are null. Turning it off on an existing environment plans the database's destruction; never do that without a reviewed migration."
  type        = bool
  default     = true
  nullable    = false
}

variable "enable_search" {
  description = "Create this environment's OpenSearch domain and its search-indexer/session-read roles and Pod Identity associations (module.search). Default true: self-host keeps it. false is an opt-out for an environment whose search lives elsewhere: no domain, search role or association is created; search_subnet_ids, search_security_group_ids and search_master_user_arn are not required; the search outputs are null. An existing protected domain refuses removal (prevent_destroy)."
  type        = bool
  default     = true
  nullable    = false
}

variable "private_subnet_ids" {
  description = "Existing private database subnets in at least two AZs. The foundation stack owns VPC/subnets/routes. Required when enable_database or pipeline_runtime=lambda."
  type        = list(string)
  default     = []
  nullable    = false
  validation {
    condition     = !(var.enable_database || var.pipeline_runtime == "lambda") || length(distinct(var.private_subnet_ids)) >= 2
    error_message = "Supply at least two distinct private database subnet IDs."
  }
}

variable "database_security_group_ids" {
  description = "Database security groups allowing PostgreSQL only from the approved application/proof runner. Required when enable_database."
  type        = list(string)
  default     = []
  nullable    = false
}

variable "search_subnet_ids" {
  description = "Existing private OpenSearch subnets, one per AZ. Production requires three. Required when enable_search."
  type        = list(string)
  default     = []
  nullable    = false
  validation {
    condition     = !var.enable_search || (length(var.search_subnet_ids) >= 1 && length(var.search_subnet_ids) <= 3 && length(distinct(var.search_subnet_ids)) == length(var.search_subnet_ids))
    error_message = "Supply one to three distinct OpenSearch subnet IDs, one per AZ."
  }
}

variable "search_security_group_ids" {
  description = "Search security groups allowing HTTPS only from approved application/proof runner identities. Required when enable_search."
  type        = list(string)
  default     = []
  nullable    = false
}

variable "search_master_user_arn" {
  description = "Existing environment-specific IAM administrator for OpenSearch role bootstrap. Never a runtime role. Required when enable_search."
  type        = string
  default     = null
  validation {
    condition     = !var.enable_search || can(regex("^arn:aws:iam::[0-9]{12}:role/.+$", var.search_master_user_arn))
    error_message = "search_master_user_arn must be an explicit AWS IAM administrator role ARN."
  }
}

variable "sessions_bucket_name" {
  description = "Override the sessions bucket name. null (default) keeps the computed <name_prefix>-<environment>-<account_id>-<region>-sessions. Only for an environment whose sessions bucket already exists under another name: this state then manages that bucket, so import it first (see the README) instead of letting Terraform try to create a duplicate."
  type        = string
  default     = null
  validation {
    condition     = var.sessions_bucket_name == null || can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.sessions_bucket_name))
    error_message = "sessions_bucket_name must be a valid S3 bucket name (3-63 lowercase letters, digits, dots and hyphens)."
  }
}

variable "sessions_bucket_noncurrent_version_expiration_days" {
  description = "Expire noncurrent object versions in the sessions bucket after this many days. Default 0: no expiry rule. Operator session erase deletes and then verifies exact object versions, so it needs no lifecycle rule that expires objects, noncurrent versions or delete markers under the session key root (08-session-erase.sh refuses one when the fence-aware workers are on; 01-preflight.sh warns). Set a value only if this install never runs session erase."
  type        = number
  default     = 0
  nullable    = false
  validation {
    condition     = var.sessions_bucket_noncurrent_version_expiration_days >= 0
    error_message = "sessions_bucket_noncurrent_version_expiration_days must be 0 or more."
  }
}

variable "sessions_bucket_encryption" {
  description = "Sessions bucket default encryption for new objects: \"aws:kms\" (SSE-KMS with kms_key_arn; the default, so existing states plan no change) or \"AES256\" (SSE-S3, which the fence-aware operator session erase requires). Objects already written keep their encryption: with a customer-managed kms_key_arn, keep that key set, enabled and not scheduled for deletion while any remain SSE-KMS. See docs/self-hosted-eks.md#sessions-bucket-settings. AES256 cannot be combined with history_upload."
  type        = string
  default     = "aws:kms"
  nullable    = false
  validation {
    condition     = contains(["aws:kms", "AES256"], var.sessions_bucket_encryption)
    error_message = "sessions_bucket_encryption must be \"aws:kms\" or \"AES256\"."
  }
  validation {
    condition     = var.sessions_bucket_encryption == "aws:kms" || var.history_upload == null
    error_message = "history_upload needs sessions_bucket_encryption = \"aws:kms\": direct uploads are SSE-KMS under kms_key_arn, and the fence-aware session erase that SSE-S3 is for requires direct uploads off."
  }
}

variable "sessions_bucket_import" {
  description = "Adopt the EXISTING bucket named by sessions_bucket_name into this state with import blocks instead of creating it. Requires sessions_bucket_name. Imports the bucket and its public access block, ownership controls, encryption, versioning, lifecycle and policy (each by bucket name), except those in sessions_bucket_import_skip; the module's settings then apply as in-place updates. Default false: no import. Never point it at a bucket another tool manages (see the README)."
  type        = bool
  default     = false
  nullable    = false
  validation {
    condition     = !var.sessions_bucket_import || var.sessions_bucket_name != null
    error_message = "sessions_bucket_import requires sessions_bucket_name: the name of the existing bucket to adopt."
  }
  validation {
    condition     = !var.sessions_bucket_import || !strcontains(coalesce(var.sessions_bucket_name, "-"), "aws-sessions-prod")
    error_message = "Refusing to import the relayhistory-pipeline aws-sessions-prod bucket: it is Alchemy-managed and must not be adopted into this state."
  }
}

variable "sessions_bucket_import_skip" {
  description = "Bucket configuration resources to create instead of import when sessions_bucket_import is true, because the existing bucket has none (S3 returns no bucket policy or lifecycle configuration until one is set, and importing a missing one fails). Allowed: public_access_block, ownership_controls, server_side_encryption_configuration, versioning, lifecycle_configuration, policy. The bucket itself is always imported."
  type        = set(string)
  default     = []
  nullable    = false
  validation {
    condition     = length(setsubtract(var.sessions_bucket_import_skip, ["public_access_block", "ownership_controls", "server_side_encryption_configuration", "versioning", "lifecycle_configuration", "policy"])) == 0
    error_message = "sessions_bucket_import_skip may only name public_access_block, ownership_controls, server_side_encryption_configuration, versioning, lifecycle_configuration or policy."
  }
}

variable "sessions_bucket_unmanaged" {
  description = "With sessions_bucket_import, bucket configuration to leave exactly as it is on the existing bucket: \"policy\" and/or \"lifecycle_configuration\". Listed resources are neither imported, created nor replaced. An unmanaged policy gets no TLS denies from this state, and history_upload then plans only if the live policy already contains the upload inbox wall (see the README). Default [] manages both."
  type        = set(string)
  default     = []
  nullable    = false
  validation {
    condition     = length(setsubtract(var.sessions_bucket_unmanaged, ["policy", "lifecycle_configuration"])) == 0
    error_message = "sessions_bucket_unmanaged may only list policy and lifecycle_configuration."
  }
  validation {
    condition     = length(var.sessions_bucket_unmanaged) == 0 || var.sessions_bucket_import
    error_message = "sessions_bucket_unmanaged applies only to an adopted bucket (sessions_bucket_import = true); a bucket this state creates is fully managed."
  }
}

variable "existing_pod_identity_service_accounts" {
  description = "ServiceAccounts in this environment's namespace that already have an EKS Pod Identity association, which must already grant equivalent access. No association is created for them (EKS allows one per ServiceAccount). Applies to the sessions storage (<release>-worker, -alleyoop, -session-ingest-api) and search (<release>-search-indexer, -session-read) ServiceAccounts. Control and the history consumer cannot be listed: history_upload and desktop_feed authorize those exact roles. Default [] creates every association."
  type        = set(string)
  default     = []
  nullable    = false
  validation {
    condition     = alltrue([for sa in var.existing_pod_identity_service_accounts : can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", sa))])
    error_message = "existing_pod_identity_service_accounts must be Kubernetes ServiceAccount names."
  }
}

variable "eks_cluster_name" {
  description = "Existing EKS cluster for Pod Identity; the foundation root owns the cluster."
  type        = string
}

variable "namespace" {
  description = "Environment namespace; null uses agent-relay-<environment>."
  type        = string
  default     = null
}

variable "release_name" {
  description = "Helm release name used in generated ServiceAccount names."
  type        = string
  default     = "agent-relay"
}

variable "kms_key_arn" {
  description = "Existing customer-managed key; null uses AWS-managed encryption keys. With sessions_bucket_encryption = \"AES256\" new sessions-bucket objects use SSE-S3 instead; keep this key set, enabled and not scheduled for deletion while any bucket object is still SSE-KMS under it."
  type        = string
  default     = null
}

variable "postgres_engine_mode" {
  description = "rds or aurora. Aurora requires an explicit full engine version and separate live validation."
  type        = string
  default     = "rds"
  validation {
    condition     = contains(["rds", "aurora"], var.postgres_engine_mode)
    error_message = "postgres_engine_mode must be rds or aurora."
  }
}

variable "aurora_engine_version" {
  description = "Explicit region-supported Aurora PostgreSQL 17 minor version when Aurora is selected."
  type        = string
  default     = null
}

variable "database_instance_class" {
  description = "Override the environment tier's instance class. Aurora needs an Aurora-supported class."
  type        = string
  default     = null
}

variable "search_sessions_bucket_read_enabled" {
  description = "Grant the search indexer and session-read roles read-only access to this environment's sessions bucket and the kms_key_arn that encrypts it. Defaults on: without it the indexer fails with unauthorized and the read API lists no sessions. false omits the two inline policies (for example, for one apply that enrolls an unmarked search state first)."
  type        = bool
  default     = true
  nullable    = false
}

variable "search_sessions_bucket_read" {
  description = "Optional explicit form of the default grant: exact ARNs of this environment's sessions bucket and, for a customer-managed key, its kms_key_arn (null for AWS-managed encryption). Any other bucket or key is refused. null uses the computed default."
  type = object({
    bucket_arn  = string
    kms_key_arn = optional(string)
  })
  default = null
}

variable "search_instance_type" {
  description = "Override the environment tier's OpenSearch data node type."
  type        = string
  default     = null
}

variable "search_engine_version" {
  description = "Region-supported OpenSearch engine version."
  type        = string
  default     = "OpenSearch_2.19"
}

variable "deletion_protection" {
  description = "Database API deletion protection. Production refuses false. Final snapshots and S3 versioning remain enabled."
  type        = bool
  default     = true
}

variable "pipeline_runtime" {
  description = "workers or lambda. Lambda requires its own compatible immutable handler artifact; application deployment must disable overlapping worker stages."
  type        = string
  default     = "workers"
  validation {
    condition     = contains(["workers", "lambda"], var.pipeline_runtime)
    error_message = "pipeline_runtime must be workers or lambda."
  }
}

variable "activate_lambda" {
  description = "Reserved activation input. This per-service-database profile currently refuses true until schema/bootstrap/runtime support is qualified by a reviewed implementation change; provision inactive infrastructure meanwhile."
  type        = bool
  default     = false
}

variable "lambda_package" {
  description = "Compatible pipeline artifact when pipeline_runtime=lambda: exactly one immutable image, versioned S3 zip, or local zip with hash. No credential values."
  type = object({
    image_uri         = optional(string)
    s3_bucket         = optional(string)
    s3_key            = optional(string)
    s3_object_version = optional(string)
    filename          = optional(string)
    source_code_hash  = optional(string)
  })
  default = null
}

variable "function_security_group_ids" {
  description = "Lambda security groups with private database/search access and egress to the required AWS services."
  type        = list(string)
  default     = []
}

variable "enable_relayfile" {
  description = "Include Relayfile in the full-suite application contract; its actor identities/Secrets must be configured by the application layer."
  type        = bool
  default     = false
}

variable "pippen" {
  description = "Pippen lease identity from sandbox status/exec. null for customer accounts. No credentials belong here."
  type = object({
    agent      = string
    session_id = string
  })
  default = null
}

variable "tags" {
  description = "Additional resource tags. Environment identity and Pippen conventions cannot be overridden."
  type        = map(string)
  default     = {}
  validation {
    condition     = alltrue([for k in keys(var.tags) : !startswith(k, "pippen:") && !contains(["Environment", "EnvironmentClass", "ManagedBy"], k)])
    error_message = "Environment, EnvironmentClass, ManagedBy and pippen:* tags are managed by this root."
  }
}

variable "existing_runtime_roles" {
  description = "Operator-owned runtime identities. Null manages search/pipeline roles here. Otherwise supply both search roles and, only in Lambda mode, the pipeline role. Trust, policies, guards and EKS associations must already be verified outside this state."
  type = object({
    indexer_role_arn  = string
    reader_role_arn   = string
    pipeline_role_arn = optional(string)
  })
  default = null

  validation {
    condition = var.existing_runtime_roles == null ? true : alltrue([
      for arn in values(var.existing_runtime_roles) : arn == null ? true : can(regex("^arn:aws:iam::[0-9]{12}:role/([A-Za-z0-9_+=,.@-]+/)*[A-Za-z0-9_+=,.@-]+$", arn))
    ]) && try(length(var.existing_runtime_roles.indexer_role_arn) > 0 && length(var.existing_runtime_roles.reader_role_arn) > 0, false)
    error_message = "Supply exact IAM role ARNs for both search identities (and optionally the pipeline), without empty values or wildcards."
  }
}

variable "lambda_runtime_bindings" {
  description = "Non-secret configuration for an independently verified private OpenSearch/Lambda artifact with its pinned public PostgreSQL CA at assets/postgres-ca.pem. Writer and reader must share these bindings. This is not artifact, bootstrap, FGAC or caller-transition proof."
  type = object({
    search_index       = string
    state_backend_id   = string
    complete_since     = string
    postgres_ca_sha256 = string
    projection_schema  = optional(string, "search_index")
  })
  default = null

  validation {
    condition = var.lambda_runtime_bindings == null ? true : (
      can(regex("^[a-z0-9][a-z0-9_-]{0,200}$", var.lambda_runtime_bindings.search_index)) &&
      can(regex("^[a-zA-Z0-9._-]{1,114}$", var.lambda_runtime_bindings.state_backend_id)) &&
      can(regex("^[a-z_][a-z0-9_]{0,62}$", var.lambda_runtime_bindings.projection_schema)) &&
      can(regex("^[0-9a-f]{64}$", var.lambda_runtime_bindings.postgres_ca_sha256)) &&
      (var.lambda_runtime_bindings.complete_since == "epoch" ? true : try(timecmp(var.lambda_runtime_bindings.complete_since, "1970-01-01T00:00:00Z") >= 0, false))
    )
    error_message = "Supply a lowercase OpenSearch index of at most 201 characters without dots, backend ID of at most 114 identifier characters (the artifact adds .js-literal-v2), PostgreSQL schema identifier, lowercase SHA256, and epoch or a nonnegative RFC3339 completeness timestamp."
  }
}

variable "application_database_name" {
  description = "Initial Control database only, on the shared RDS instance. Other services use separate logical databases. Default preserves the existing identity. Changing this value on an existing RDS instance forces instance replacement; review the plan and an explicit data migration/restore before changing it."
  type        = string
  default     = "relaycontrol"
  nullable    = false
  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{0,62}$", var.application_database_name)) && !contains(["postgres", "template0", "template1", "rdsadmin"], var.application_database_name)
    error_message = "application_database_name must be a lowercase application identifier, not a PostgreSQL maintenance database."
  }
}

variable "service_database_names" {
  description = "Existing or reviewed new database names for HoopDb, Relaycast and optional Relayfile on the same RDS instance. This metadata does not create or rename databases. Control uses application_database_name."
  type        = map(string)
  nullable    = false
  default     = { hoopdb = "hoopdb", relaycast = "relaycast", relayfile = "relayfile" }
  validation {
    condition     = toset(keys(var.service_database_names)) == toset(["hoopdb", "relaycast", "relayfile"])
    error_message = "service_database_names must name exactly hoopdb, relaycast and relayfile."
  }
  validation {
    condition     = alltrue([for database in values(var.service_database_names) : can(regex("^[a-z][a-z0-9_]{0,62}$", database)) && !contains(["postgres", "template0", "template1", "rdsadmin"], database)])
    error_message = "Service database names must be bounded application identifiers, not maintenance databases."
  }
  validation {
    condition     = length(distinct(values(var.service_database_names))) == 3 && !contains(values(var.service_database_names), var.application_database_name)
    error_message = "Each service needs a different database, distinct from the initial Control database."
  }
}

variable "chief_execution_node" {
  description = "Optional dedicated Chief execution host (modules/aws/chief-execution-node). null creates nothing. Private installation values only; no credentials belong here."
  type = object({
    subnet_id           = string
    relay_base_url      = string
    instance_type       = optional(string, "t3.medium")
    root_volume_size_gb = optional(number, 40)
    node_runtime = object({
      url    = string
      sha256 = string
    })
    relay_node = object({
      url    = string
      sha256 = string
    })
    harness = object({
      npm_package = string
      version     = string
    })
    bridge = object({
      repository = string
      commit     = string
    })
    repositories = list(string)
  })
  default = null
}

variable "desktop_feed" {
  description = "Optional private Desktop feed for Relay Control (modules/aws/desktop-feed): one Ed25519 KMS signing key and alias per profile ID, a private bucket, and a Pod Identity role for Control's ServiceAccount. null creates nothing. Profile IDs (^[a-z0-9]{1,32}$) come from the private handoff. service_account defaults to relay-control, the name every agent-relay profile overlay renders (relay-control.fullnameOverride)."
  type = object({
    profiles        = set(string)
    prefix          = optional(string, "desktop-feed")
    service_account = optional(string, "relay-control")
  })
  default = null
}

variable "history_upload" {
  description = "Optional self-host direct uploads. Creates a write-only desktop role, a native ingest-edge consumer role, and a Control issuer binding (reuses desktop_feed's binding). Does not activate Helm flags or create witness secrets. consumer_service_account must exactly match ingestEdge.serviceAccountName."
  type = object({
    key_root                 = optional(string, "96bulls")
    control_service_account  = optional(string, "relay-control")
    consumer_service_account = string
    # Optional S3 ledger re-arm sweeper (chart rearmSweeper, credentials.mode
    # podIdentity). Its role may delete canonical object versions, so it must
    # use its own ServiceAccount. Null creates nothing.
    rearm_sweeper_service_account = optional(string)
  })
  default = null
  validation {
    condition = var.history_upload == null ? true : (
      can(regex("^[a-z0-9][a-z0-9-]{0,62}$", var.history_upload.key_root)) &&
      alltrue([for sa in [var.history_upload.control_service_account, var.history_upload.consumer_service_account] : can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", sa))]) &&
      var.history_upload.control_service_account != var.history_upload.consumer_service_account
    )
    error_message = "history_upload requires a valid key root and distinct Control/consumer ServiceAccounts."
  }
  validation {
    condition = try(var.history_upload.rearm_sweeper_service_account, null) == null ? true : (
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.history_upload.rearm_sweeper_service_account)) &&
      !contains(concat([var.history_upload.control_service_account, var.history_upload.consumer_service_account, "default"],
      [for sa in ["worker", "alleyoop", "session-ingest-api", "search-indexer", "session-read"] : "${var.release_name}-${sa}"]), var.history_upload.rearm_sweeper_service_account)
    )
    error_message = "history_upload.rearm_sweeper_service_account must be a dedicated ServiceAccount (not default, Control, the ingest consumer, a legacy storage account or a search account)."
  }
}
