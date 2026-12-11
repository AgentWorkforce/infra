# Required: your account and existing network.

variable "account_id" {
  description = "AWS account to install into. Terraform refuses to run against any other account."
  type        = string
}

variable "region" {
  description = "AWS region of your EKS cluster, e.g. us-east-1."
  type        = string
}

variable "eks_cluster_name" {
  description = "Name of your existing EKS cluster."
  type        = string
}

variable "domain" {
  description = "Hostname for the app, e.g. ar.example.com. The certificate also covers api., cast. and history. under it."
  type        = string
}

variable "database_subnet_ids" {
  description = "Private subnets for the database, in at least two Availability Zones."
  type        = list(string)
}

variable "database_security_group_id" {
  description = "Security group for the database. Allow TCP 5432 from your EKS nodes or pods."
  type        = string
}

variable "sessions_bucket_name" {
  description = "Name for the new S3 bucket that holds session data. Must be globally unique."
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
  description = "Default encryption for new objects in the sessions bucket: \"aws:kms\" (SSE-KMS with kms_key_arn; the default, so an existing state plans no change) or \"AES256\" (SSE-S3). Operator session erase with the fence-aware workers (08-session-erase.sh) accepts only none or AES256, so a new install that will run it sets AES256, as terraform.tfvars.example does. Switching an existing bucket is an in-place update of its default encryption that affects new objects only: objects already written stay SSE-KMS, and the fence-aware erase still cannot handle them until they are rewritten (infra#730). kms_key_arn stays granted for them."
  type        = string
  default     = "aws:kms"
  nullable    = false
  validation {
    condition     = contains(["aws:kms", "AES256"], var.sessions_bucket_encryption)
    error_message = "sessions_bucket_encryption must be \"aws:kms\" or \"AES256\"."
  }
}

# Search (Amazon OpenSearch). Turn off to use PostgreSQL search instead.

variable "enable_search" {
  description = "Create an Amazon OpenSearch domain for transcript search."
  type        = bool
  default     = true
}

variable "search_subnet_ids" {
  description = "Private subnets for OpenSearch, one per Availability Zone (three recommended)."
  type        = list(string)
  default     = []
}

variable "search_security_group_id" {
  description = "Security group for OpenSearch. Allow TCP 443 from your EKS nodes or pods."
  type        = string
  default     = null
}

variable "search_admin_role_arn" {
  description = "Existing IAM role that administers OpenSearch access. Not used by the app at runtime."
  type        = string
  default     = null
}

# Optional: sizes and settings. The defaults suit about 100 users.

variable "name" {
  description = "Prefix for every resource name."
  type        = string
  default     = "agent-relay"
}

variable "release_name" {
  description = "Helm release name. The chart names its ServiceAccounts after it, and Pod Identity binds to those names."
  type        = string
  default     = "agent-relay"
}

variable "namespace" {
  description = "Kubernetes namespace the Helm chart installs into."
  type        = string
  default     = "agent-relay"
}

variable "database_instance_class" {
  description = "RDS instance class."
  type        = string
  default     = "db.r7g.large"
}

variable "database_backup_retention_days" {
  description = "Days of automated database backups (point-in-time recovery)."
  type        = number
  default     = 35
}

variable "search_instance_type" {
  description = "OpenSearch data node type."
  type        = string
  default     = "r7g.large.search"
}

variable "kms_key_arn" {
  description = "Your KMS key for the database, bucket and search. null uses AWS-managed keys."
  type        = string
  default     = null
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = { app = "agent-relay" }
}
