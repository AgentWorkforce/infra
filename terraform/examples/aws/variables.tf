variable "region" {
  description = "AWS region."
  type        = string
}

variable "name" {
  description = "Name prefix for every resource (lowercase; at most 21 characters, so <name>-search fits OpenSearch's 28)."
  type        = string
  default     = "agent-relay"

  validation {
    condition     = length(var.name) <= 21 && can(regex("^[a-z]([a-z0-9]|-[a-z0-9])*$", var.name))
    error_message = "name must be 1-21 lowercase letters, digits and single hyphens, starting with a letter and not ending with a hyphen (RDS identifier rules)."
  }
}

variable "tags" {
  description = "Tags for every resource (provider default_tags)."
  type        = map(string)
  default     = {}
}

variable "kms_key_arn" {
  description = "Customer managed KMS key for Postgres, the sessions bucket and OpenSearch (null: AWS managed keys). The optional pipeline keeps its module defaults (SQS-managed SSE, AWS managed keys); pass the functions module's *_kms_key_arn inputs to change that. With sessions_bucket_encryption = \"AES256\" new sessions-bucket objects use SSE-S3 instead; keep this key set, enabled and not scheduled for deletion while any bucket object is still SSE-KMS under it."
  type        = string
  default     = null
}

# --- Bring your own network ---------------------------------------------------

variable "private_subnet_ids" {
  description = "Existing private subnets (two or more AZs) for the database and the function."
  type        = list(string)
}

variable "database_security_group_ids" {
  description = "Existing security groups for Postgres (5432 from the EKS nodes/pods)."
  type        = list(string)
}

variable "search_subnet_ids" {
  description = "Existing private subnets for OpenSearch (one per AZ, 2 or 3)."
  type        = list(string)
  default     = []
}

variable "search_security_group_ids" {
  description = "Existing security groups for OpenSearch. Allow TCP 443 from the indexer and read API pods and, with enable_functions, from function_security_group_ids."
  type        = list(string)
  default     = []
}

variable "function_security_group_ids" {
  description = "Existing security groups for the pipeline function ENIs (egress to Postgres and, with enable_search, to the OpenSearch security groups on 443)."
  type        = list(string)
  default     = []
}

# --- Cluster and release ------------------------------------------------------

variable "eks_cluster_name" {
  description = "Existing EKS cluster that runs agent-relay (Pod Identity associations)."
  type        = string
}

variable "namespace" {
  description = "agent-relay release namespace."
  type        = string
  default     = "agent-relay"
}

variable "release_name" {
  description = "agent-relay Helm release name."
  type        = string
  default     = "agent-relay"
}

# --- Components ---------------------------------------------------------------

variable "postgres_engine_mode" {
  description = "rds or aurora."
  type        = string
  default     = "rds"
}

variable "aurora_engine_version" {
  description = "Aurora PostgreSQL version when postgres_engine_mode is aurora."
  type        = string
  default     = "17.9"
}

variable "sessions_bucket_name" {
  description = "Globally unique S3 bucket name for session objects."
  type        = string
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
  description = "Sessions bucket default encryption for new objects: \"aws:kms\" (SSE-KMS with kms_key_arn; the default, so existing states plan no change) or \"AES256\" (SSE-S3, which the fence-aware operator session erase requires). Objects already written keep their encryption: with a customer-managed kms_key_arn, keep that key set, enabled and not scheduled for deletion while any remain SSE-KMS. See docs/self-hosted-eks.md#sessions-bucket-settings."
  type        = string
  default     = "aws:kms"
  nullable    = false
  validation {
    condition     = contains(["aws:kms", "AES256"], var.sessions_bucket_encryption)
    error_message = "sessions_bucket_encryption must be \"aws:kms\" or \"AES256\"."
  }
}

variable "enable_search" {
  description = "Create the optional OpenSearch domain."
  type        = bool
  default     = false
}

variable "search_sessions_bucket_read_enabled" {
  description = "With enable_search, grant the search indexer and session-read roles read-only access to the sessions bucket and the kms_key_arn that encrypts it. Defaults on: without it the indexer fails with unauthorized and the read API lists no sessions. false omits the two inline policies."
  type        = bool
  default     = true
  nullable    = false
}

variable "indexer_service_account" {
  description = "ServiceAccount (in namespace) of the search indexer (the hoopdb-indexer worker), bound to the write role. Must differ from reader_service_account and the sessions worker/alleyoop ServiceAccounts. null creates the role without an association."
  type        = string
  default     = null
}

variable "reader_service_account" {
  description = "ServiceAccount (in namespace) of the session read API, bound to the read-only role. null creates the role without an association."
  type        = string
  default     = null
}

variable "search_master_user_arn" {
  description = "IAM role that administers OpenSearch fine-grained access control."
  type        = string
  default     = null
}

variable "enable_functions" {
  description = "Create the optional pipeline Lambda resources; automatic queue and schedule processing remains disabled until the per-service-database application is qualified."
  type        = bool
  default     = false
}

variable "pipeline_package" {
  description = "Pipeline Lambda package (see modules/aws/functions)."
  type = object({
    image_uri         = optional(string)
    s3_bucket         = optional(string)
    s3_key            = optional(string)
    s3_object_version = optional(string)
    filename          = optional(string)
    source_code_hash  = optional(string)
  })
  # Empty: with enable_functions the module refuses it until one source is set.
  default = {}
}

variable "alarm_actions" {
  description = "SNS topics for the pipeline alarms."
  type        = list(string)
  default     = []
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
