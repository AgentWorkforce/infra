variable "account_id" {
  description = "Account that owns the existing sessions broker role, plan store bucket, and KMS key."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "Use the verified 12-digit plan-store account ID."
  }
}

variable "region" {
  description = "Verified plan-store and KMS region. The existing sessions-prod broker approval route is restricted to us-east-1."
  type        = string

  validation {
    condition     = var.region == "us-east-1"
    error_message = "The sessions-prod broker issues credentials only for us-east-1. Verify the plan store is in that region."
  }
}

variable "grant" {
  description = "Private binding for one approved Infra Ops broker request. Null removes the temporary inline policy."
  type = object({
    bucket_name     = string
    state_key       = string
    kms_key_id      = string
    bucket_key      = bool
    source_identity = string
    request_id      = string
    starts_at       = string
  })
  default = null

  validation {
    condition = var.grant == null ? true : (
      can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.grant.bucket_name)) &&
      !strcontains(var.grant.bucket_name, "..") &&
      can(regex("^([A-Za-z0-9_-][A-Za-z0-9_.-]*/)*[A-Za-z0-9_-][A-Za-z0-9_.-]*\\.tfstate$", var.grant.state_key)) &&
      can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.grant.kms_key_id))
    )
    error_message = "The bucket, hosted state key and KMS key ID must be literal identifiers without wildcards."
  }

  validation {
    condition = var.grant == null ? true : (
      can(regex("^[a-z0-9][a-z0-9_.-]{1,63}$", var.grant.source_identity)) &&
      var.grant.source_identity != "layered-infra-ops" &&
      can(regex("^cb-[0-9a-f]{12}$", var.grant.request_id)) &&
      can(regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$", var.grant.starts_at)) &&
      can(timeadd(var.grant.starts_at, "15m"))
    )
    error_message = "Bind one broker request, a verified Infra Ops operator distinct from the broker itself, and a UTC start timestamp."
  }
}
