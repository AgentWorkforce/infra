terraform {
  required_version = ">= 1.7"
  required_providers {
    aws = { source = "hashicorp/aws", version = ">= 6.72, < 7.0" }
  }
}

variable "target_account_id" {
  type = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.target_account_id))
    error_message = "Pin one exact target AWS account."
  }
}

variable "source_admin_role_arn" {
  type = string
  validation {
    condition     = can(regex("^arn:aws:iam::[0-9]{12}:role/layered-agent-admin-infra-ops-[a-z0-9-]+$", var.source_admin_role_arn))
    error_message = "Pin the existing infra-ops administrator role; no wildcard or session principal."
  }
}

variable "region" {
  type    = string
  default = "us-west-2"
}

variable "access_level" {
  type = string
  validation {
    condition     = contains(["administrator", "read_only"], var.access_level)
    error_message = "Choose the reviewed administrator or read_only permission set explicitly."
  }
}

provider "aws" {
  region              = var.region
  allowed_account_ids = [var.target_account_id]
}

locals {
  inventory         = jsondecode(file("${path.module}/../environments.json"))
  approved_targets  = { for account in local.inventory.accounts : account.account_id => account if account.provision == "new" }
  source_account_id = split(":", var.source_admin_role_arn)[4]
  # Accounts under an SCP that refuses roles without a boundary (the Sandbox OU's
  # pippen-sandbox-baseline) name that account-local boundary policy in the inventory.
  boundary_name        = try(local.approved_targets[var.target_account_id].permissions_boundary, null)
  permissions_boundary = local.boundary_name == null ? null : "arn:aws:iam::${var.target_account_id}:policy/${local.boundary_name}"
  trust = {
    Version = "2012-10-17"
    Statement = [{
      Sid       = "PinnedInfraOpsAdministrator"
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::${local.source_account_id}:root" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:PrincipalArn" = var.source_admin_role_arn } }
    }]
  }
}

# Operator-only bootstrap. Never grant the EC2 host role directly, never copy
# an SSO token onto the host, and never widen an existing unrelated trust.
resource "aws_iam_role" "operator" {
  name                 = "layered-infra-ops"
  description          = "Infra-ops operator access from its exact existing administrator role"
  assume_role_policy   = jsonencode(local.trust)
  max_session_duration = 3600
  permissions_boundary = local.permissions_boundary
  tags                 = { "agent-relay/operator" = "layered-infra-ops" }

  lifecycle {
    prevent_destroy = true
    precondition {
      condition     = var.target_account_id != local.source_account_id
      error_message = "The source account already uses its platform-owned administrator role."
    }
    precondition {
      condition     = var.source_admin_role_arn == local.inventory.source_admin_role_arn
      error_message = "The source must equal the reviewed inventory's existing infra-ops administrator."
    }
    precondition {
      condition     = contains(keys(local.approved_targets), var.target_account_id)
      error_message = "The target must be a new role in the reviewed active-account inventory."
    }
    precondition {
      condition     = try(local.approved_targets[var.target_account_id].access_level == var.access_level, false)
      error_message = "The permission set must equal the reviewed account permission set."
    }
  }
}

resource "aws_iam_role_policy_attachment" "operator" {
  role       = aws_iam_role.operator.name
  policy_arn = "arn:aws:iam::aws:policy/${var.access_level == "administrator" ? "AdministratorAccess" : "ReadOnlyAccess"}"
}

output "role_arn" { value = aws_iam_role.operator.arn }
output "trust" { value = local.trust }
output "permissions_boundary" { value = local.permissions_boundary }
