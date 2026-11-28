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

variable "sso_admin_role_arn" {
  description = "Role in the Identity Center account that this root assumes to manage the permission set and assignment (private tfvars)."
  type        = string
  validation {
    condition     = can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$", var.sso_admin_role_arn))
    error_message = "sso_admin_role_arn must be an IAM role ARN."
  }
}

variable "target_admin_role_arn" {
  description = "Role in the cluster account that this root assumes to manage the EKS access entry (private tfvars). A different identity from sso_admin_role_arn."
  type        = string
  validation {
    condition     = can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$", var.target_admin_role_arn))
    error_message = "target_admin_role_arn must be an IAM role ARN."
  }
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

variable "namespaces" {
  description = "Namespaces whose workloads, pod logs and events the role may read. Named namespaces only (cluster scope would read unrelated workloads)."
  type        = list(string)
  validation {
    condition     = length(var.namespaces) > 0 && alltrue([for n in var.namespaces : can(regex("^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$", n))])
    error_message = "namespaces must be a non-empty list of Kubernetes namespace names."
  }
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
  description = "Session length (ISO 8601), PT1H to PT4H (IAM Identity Center's minimum for account permission sets is one hour). Short by default: this is for log and pod reads."
  type        = string
  default     = "PT1H"
  validation {
    # PTnH, PTnM or PTnHnM, between 1 hour (the Identity Center minimum) and 4 hours. try() makes a malformed value fail.
    condition = try(
      var.session_duration != "PT" && (
        tonumber(coalesce(regex("^PT(?:([0-9]+)H)?(?:([0-9]+)M)?$", var.session_duration)[0], "0")) * 60 +
        tonumber(coalesce(regex("^PT(?:([0-9]+)H)?(?:([0-9]+)M)?$", var.session_duration)[1], "0"))
        ) >= 60 && (
        tonumber(coalesce(regex("^PT(?:([0-9]+)H)?(?:([0-9]+)M)?$", var.session_duration)[0], "0")) * 60 +
        tonumber(coalesce(regex("^PT(?:([0-9]+)H)?(?:([0-9]+)M)?$", var.session_duration)[1], "0"))
      ) <= 240,
      false,
    )
    error_message = "session_duration must be an ISO 8601 duration (PTnH, PTnM or PTnHnM) from PT1H to PT4H."
  }
}

variable "tags" {
  description = "Tags for the permission set and access entry."
  type        = map(string)
  default     = {}
}
