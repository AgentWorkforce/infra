variable "account_id" {
  description = "Account that owns both the legacy buffered-upload bucket and its reader role."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be a 12-digit AWS account id."
  }
}

variable "region" {
  description = "AWS region for the reader's Terraform provider."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]$", var.region))
    error_message = "region must be one literal AWS region."
  }
}

variable "broker_role_arn" {
  description = "Exact layered-infra-ops credential broker role from the broker provisioning root."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^arn:aws:iam::[0-9]{12}:role/([A-Za-z0-9+=,.@_-]+/)*agent-cred-broker$", var.broker_role_arn))
    error_message = "broker_role_arn must name the exact agent-cred-broker IAM role."
  }
}

variable "bucket" {
  description = "The verified legacy buffered-upload bucket and the deployed writer's key root."
  type = object({
    name     = string
    key_root = string
  })
  sensitive = true
  nullable  = false

  validation {
    condition = (
      can(regex("^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$", var.bucket.name)) &&
      can(regex("^[a-z0-9][a-z0-9-]{0,62}$", var.bucket.key_root))
    )
    error_message = "bucket requires one literal bucket name and writer key root."
  }
}

variable "tenant" {
  description = "Privately verified Cyclon organization and Default workspace IDs from the same directory binding."
  type = object({
    organization_id = string
    workspace_id    = string
  })
  sensitive = true
  nullable  = false

  validation {
    condition = alltrue([
      for id in [var.tenant.organization_id, var.tenant.workspace_id] :
      can(regex("^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$", id))
    ])
    error_message = "tenant requires literal lowercase organization and workspace UUIDs."
  }
}
