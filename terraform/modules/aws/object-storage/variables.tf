variable "bucket_name" {
  description = "Globally unique S3 bucket name. Feeds sessions-pipeline worker.locker.bucket and alleyoop.locker.bucket (or durable-actors storage.bucket)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.bucket_name))
    error_message = "bucket_name must be 3-63 lowercase letters, digits, dots and hyphens."
  }
}

variable "kms_key_arn" {
  description = "Customer managed KMS key for SSE-KMS (with an S3 Bucket Key). null uses SSE-KMS with the AWS managed aws/s3 key. With sse_algorithm = \"AES256\" it no longer encrypts new objects, but access_role keeps its kms:Decrypt/GenerateDataKey grant on it: keep it set, and the key enabled and not scheduled for deletion, while any object in the bucket is still SSE-KMS under it."
  type        = string
  default     = null
}

variable "sse_algorithm" {
  description = "Bucket default encryption for new objects: \"aws:kms\" (SSE-KMS with kms_key_arn, the default) or \"AES256\" (SSE-S3). Operator session erase with the fence-aware workers (08-session-erase.sh) accepts only none or AES256. Changing it on an existing bucket updates the encryption configuration in place and affects new objects only: existing SSE-KMS objects stay SSE-KMS until rewritten. AES256 also adds DenySSEKMSWrites and DenySSECWrites to the bucket policy (denies on PutObject that explicitly requests SSE-KMS, DSSE-KMS or SSE-C); with unmanaged \"policy\" they are not applied and must be merged by hand from bucket_policy_statements. AES256 cannot be combined with history_upload."
  type        = string
  default     = "aws:kms"
  nullable    = false
  validation {
    condition     = contains(["aws:kms", "AES256"], var.sse_algorithm)
    error_message = "sse_algorithm must be \"aws:kms\" or \"AES256\"."
  }
}

variable "versioning_enabled" {
  description = "Keep object versions (recovery from overwrites and deletes)."
  type        = bool
  default     = true
}

variable "noncurrent_version_expiration_days" {
  description = "Delete noncurrent object versions after this many days (0 keeps them forever)."
  type        = number
  default     = 30

  validation {
    condition     = var.noncurrent_version_expiration_days >= 0
    error_message = "noncurrent_version_expiration_days must be 0 or more."
  }
}

variable "abort_incomplete_multipart_upload_days" {
  description = "Abort incomplete multipart uploads after this many days."
  type        = number
  default     = 7
}

variable "lifecycle_rules" {
  description = "Extra lifecycle rules: id, optional prefix, and optional expiration_days, noncurrent_expiration_days (noncurrent versions only, e.g. a sessions bucket's processed inbox copies) / transition (days, storage_class)."
  type = list(object({
    id                         = string
    prefix                     = optional(string, "")
    expiration_days            = optional(number)
    noncurrent_expiration_days = optional(number)
    transitions = optional(list(object({
      days          = number
      storage_class = string
    })), [])
  }))
  default = []

  validation {
    condition     = alltrue([for r in var.lifecycle_rules : r.noncurrent_expiration_days == null || try(r.noncurrent_expiration_days >= 1, false)])
    error_message = "lifecycle_rules noncurrent_expiration_days must be 1 or more."
  }
}

variable "access_log_bucket" {
  description = "Existing bucket for S3 server access logs. null disables access logging."
  type        = string
  default     = null
}

variable "access_log_prefix" {
  description = "Key prefix for access logs."
  type        = string
  default     = null
}

variable "force_destroy" {
  description = "Allow destroy to delete every object. Keep false for real data."
  type        = bool
  default     = false
}

variable "object_lock_enabled" {
  description = "Create the bucket with Object Lock enabled (cannot be changed later)."
  type        = bool
  default     = false
}

variable "unmanaged" {
  description = "Bucket configuration this module must leave alone on an existing bucket: \"policy\" and/or \"lifecycle_configuration\". Listed resources are neither created, imported nor replaced; whatever the bucket already has stays. With \"policy\" the TLS denies, history_upload's inbox wall and additional_policy_statements are NOT applied: bucket_policy_statements lists them for the operator, and the caller must verify them (aws-environments does). Default [] manages both."
  type        = set(string)
  default     = []
  nullable    = false
  validation {
    condition     = length(setsubtract(var.unmanaged, ["policy", "lifecycle_configuration"])) == 0
    error_message = "unmanaged may only list policy and lifecycle_configuration."
  }
}

variable "additional_policy_statements" {
  description = "Extra bucket policy statements (decoded IAM statement objects), merged after the TLS-only denies."
  type        = any
  default     = []
}

variable "access_role" {
  description = <<-EOT
    Optional IAM role for workloads that read and write the bucket (the sessions worker and alleyoop, durable-actors).
    The trust policy admits EKS Pod Identity (pods.eks.amazonaws.com) and, when oidc_provider_arn is set, IRSA for
    the listed service accounts. prefixes limits object access to those key prefixes (empty: the whole bucket).
    pod_identity_associations creates aws_eks_pod_identity_association resources on an existing cluster.
  EOT
  type = object({
    name                     = string
    path                     = optional(string, "/")
    prefixes                 = optional(list(string), [])
    allow_delete             = optional(bool, true)
    oidc_provider_arn        = optional(string)
    permissions_boundary_arn = optional(string)
    pod_identity_associations = optional(list(object({
      cluster_name    = string
      namespace       = string
      service_account = string
    })), [])
    irsa_service_accounts = optional(list(object({
      namespace       = string
      service_account = string
    })), [])
  })
  default = null

  validation {
    condition     = var.access_role == null || length(try(var.access_role.irsa_service_accounts, [])) == 0 || try(var.access_role.oidc_provider_arn, null) != null
    error_message = "access_role.irsa_service_accounts needs access_role.oidc_provider_arn."
  }
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}

variable "history_upload" {
  description = "Optional direct-upload issuer and write-only role. Consumer role ARNs alone may read the raw upload inbox (including versions). Control role must already exist; its KMS key policy must delegate IAM permissions to this account. Bucket Keys are disabled for new objects so per-user session encryption-context restrictions work. No credentials or witness keys belong in Terraform."
  type = object({
    name                     = string
    path                     = optional(string, "/")
    permissions_boundary_arn = optional(string)
    control_role_arn         = string
    consumer_role_arns       = set(string)
    key_root                 = optional(string, "96bulls")
  })
  default = null
  validation {
    condition = var.history_upload == null ? true : (
      can(regex("^[a-z0-9][a-z0-9-]{0,62}$", var.history_upload.key_root)) &&
      can(regex("^arn:aws(-[a-z]+)*:iam::[0-9]{12}:role/.+", var.history_upload.control_role_arn)) &&
      length(var.history_upload.consumer_role_arns) > 0 &&
      alltrue([for arn in var.history_upload.consumer_role_arns : can(regex("^arn:aws(-[a-z]+)*:iam::[0-9]{12}:role/.+", arn))])
    )
    error_message = "history_upload requires a contract key root, a Control IAM role and at least one consumer IAM role."
  }
}
