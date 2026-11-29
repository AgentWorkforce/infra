mock_provider "github" {}

variables {
  reviewer_id = 1234
}

run "environment_first" {
  command = plan
  assert {
    condition = (
      github_repository_environment.trusted.repository == "relayhistory-pipeline" &&
      github_repository_environment.trusted.environment == "trusted-pipeline-ci" &&
      !github_repository_environment.trusted.can_admins_bypass &&
      github_repository_environment.trusted.prevent_self_review &&
      one(one(github_repository_environment.trusted.reviewers).users) == var.reviewer_id &&
      one(github_repository_environment.trusted.deployment_branch_policy).custom_branch_policies &&
      github_repository_environment_deployment_policy.main.branch_pattern == "main" &&
      length(github_actions_environment_secret.launcher) == 0 &&
      length(github_actions_environment_variable.workspace) == 0
    )
    error_message = "The environment must require independent review and initially contain no bindings."
  }
}

run "launcher_bindings" {
  command = plan
  variables {
    bindings = {
      workspace              = "fixture-sandbox"
      key_id                 = "synthetic"
      encrypted_github_token = "Zml4dHVyZTE="
      encrypted_bl_api_key   = "Zml4dHVyZTI="
    }
  }
  assert {
    condition = (
      github_actions_environment_secret.launcher["TRUSTED_FLOW_GITHUB_TOKEN"].value_encrypted == var.bindings.encrypted_github_token &&
      github_actions_environment_secret.launcher["BL_API_KEY"].value_encrypted == var.bindings.encrypted_bl_api_key &&
      github_actions_environment_variable.workspace[0].variable_name == "BL_WORKSPACE" &&
      github_actions_environment_variable.workspace[0].value == var.bindings.workspace
    )
    error_message = "The protected environment must bind the three inputs consumed by the launcher."
  }
}
