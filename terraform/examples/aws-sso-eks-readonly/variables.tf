variable "sso_account_id" {
  description = "Account that holds the IAM Identity Center instance (private tfvars)."
  type        = string
}

variable "sso_region" {
  description = "Region of the IAM Identity Center instance."
  type        = string
}

variable "sso_instance_arn" {
  description = "IAM Identity Center instance ARN (private tfvars)."
  type        = string
}

variable "target_account_id" {
  description = "Account that runs the cluster (private tfvars)."
  type        = string
}

variable "region" {
  description = "Region of the cluster."
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster the permission set may read."
  type        = string
}

variable "principal" {
  description = "Who gets the permission set in the target account: an Identity Store GROUP (preferred) or USER id (private tfvars)."
  type = object({
    type = string
    id   = string
  })
  validation {
    condition     = contains(["GROUP", "USER"], var.principal.type)
    error_message = "principal.type must be GROUP or USER."
  }
}

variable "permission_set_name" {
  description = "Name of the permission set (and so of its role, AWSReservedSSO_<name>_<suffix>)."
  type        = string
  default     = "EksReadOnly"
  validation {
    condition     = can(regex("^[A-Za-z0-9+=,.@-]{1,32}$", var.permission_set_name))
    error_message = "permission_set_name must be 1-32 of [A-Za-z0-9+=,.@-]."
  }
}

variable "session_duration" {
  description = "Session length (ISO 8601). Short by default: this is for log and pod reads."
  type        = string
  default     = "PT1H"
}

variable "tags" {
  description = "Tags for the permission set and access entry."
  type        = map(string)
  default     = {}
}
