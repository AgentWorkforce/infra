locals {
  repository    = "relayhistory-pipeline"
  have_bindings = nonsensitive(var.bindings != null)
}

resource "github_repository_environment" "trusted" {
  repository          = local.repository
  environment         = "trusted-pipeline-ci"
  can_admins_bypass   = false
  prevent_self_review = true

  reviewers {
    users = [var.reviewer_id]
  }

  deployment_branch_policy {
    protected_branches     = false
    custom_branch_policies = true
  }
}

resource "github_repository_environment_deployment_policy" "main" {
  repository     = local.repository
  environment    = github_repository_environment.trusted.environment
  branch_pattern = "main"
}

resource "github_actions_environment_secret" "launcher" {
  for_each = local.have_bindings ? toset(["TRUSTED_FLOW_GITHUB_TOKEN", "BL_API_KEY"]) : toset([])

  repository      = local.repository
  environment     = github_repository_environment.trusted.environment
  secret_name     = each.key
  key_id          = var.bindings.key_id
  value_encrypted = each.key == "BL_API_KEY" ? var.bindings.encrypted_bl_api_key : var.bindings.encrypted_github_token
  depends_on      = [github_repository_environment_deployment_policy.main]
}

resource "github_actions_environment_variable" "workspace" {
  count = local.have_bindings ? 1 : 0

  repository    = local.repository
  environment   = github_repository_environment.trusted.environment
  variable_name = "BL_WORKSPACE"
  value         = var.bindings.workspace
  depends_on    = [github_repository_environment_deployment_policy.main]
}
