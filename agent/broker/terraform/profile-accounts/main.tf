# Add the missing non-lease account targets without changing any existing target role,
# the broker's original vend policy, or another root's state. These roles add
# read-only reach, deliberately not PowerUser/administrator access. The
# operator's SSO profiles provision IAM only; runtime uses broker AssumeRole.
locals {
  profiles        = jsondecode(file(var.profile_inventory_path))
  accounts        = jsondecode(file(var.allowlist_path)).accounts
  broker_account  = local.profiles[var.broker_profile]
  broker_role_arn = "arn:aws:iam::${local.broker_account}:role/agent-cred-broker"
  role_name       = "agent-broker-profile-read"
  allowed_regions = ["us-east-1", "us-west-2"]
  additional_targets = [
    for profile in [var.tooling_profile, var.management_profile, var.sessions_profile] :
    local.accounts[local.profiles[profile]].roles.elevated
  ]
  source_policy = {
    Version = "2012-10-17"
    Statement = [{
      Sid      = "VendConfiguredProfileSessions"
      Effect   = "Allow"
      Action   = ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"]
      Resource = local.additional_targets
    }]
  }
}

provider "aws" {
  alias               = "broker"
  region              = "us-west-2"
  profile             = var.broker_profile
  allowed_account_ids = [local.profiles[var.broker_profile]]
}

provider "aws" {
  alias               = "tooling"
  region              = "us-west-2"
  profile             = var.tooling_profile
  allowed_account_ids = [local.profiles[var.tooling_profile]]
}

provider "aws" {
  alias               = "management"
  region              = "us-west-2"
  profile             = var.management_profile
  allowed_account_ids = [local.profiles[var.management_profile]]
}

module "tooling_read" {
  source          = "../modules/elevated-role"
  providers       = { aws = aws.tooling }
  name            = local.role_name
  broker_role_arn = local.broker_role_arn
  allowed_regions = local.allowed_regions
  base_policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

module "management_read" {
  source          = "../modules/elevated-role"
  providers       = { aws = aws.management }
  name            = local.role_name
  broker_role_arn = local.broker_role_arn
  allowed_regions = local.allowed_regions
  base_policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

# Pippen lease accounts use a separate issuer. No permanent target role is created
# here: Pippen owns its session role, boundary and sweep lifecycle.

# Separate policy: the sandbox root owns vend-agent-sessions. In particular,
# do not overwrite a newer policy or undo another broker rollout's targets.
resource "aws_iam_role_policy" "additional_vend" {
  provider = aws.broker
  name     = "vend-configured-profile-sessions"
  role     = "agent-cred-broker"
  policy   = jsonencode(local.source_policy)
}
