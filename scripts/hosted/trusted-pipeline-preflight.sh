#!/usr/bin/env bash
# Read the target repository using the phase's protected provider credential.
set -euo pipefail
export GH_TOKEN=${GITHUB_TOKEN:?target repository credential required}
repo=repos/AgentWorkforce/relayhistory-pipeline
env_path=$repo/environments/trusted-pipeline-ci
if [[ $1 == trusted-environment ]]; then
  # Listing distinguishes an absent environment from an unreadable repository.
  gh api --paginate "$repo/environments?per_page=100" |
    jq -es 'all(.[]; (.environments | type) == "array" and all(.environments[]; .name != "trusted-pipeline-ci"))' >/dev/null
  exit
fi
[[ $1 == trusted-bindings ]]
gh api "$env_path" | jq -e --slurpfile vars "$2" '
  .can_admins_bypass == false and .deployment_branch_policy.custom_branch_policies == true
  and .deployment_branch_policy.protected_branches == false
  and ([.protection_rules[] | select(.type == "required_reviewers")] |
    length == 1 and .[0].prevent_self_review == true and
    ([.[0].reviewers[] | [.type,.reviewer.id]] == [["User",$vars[0].reviewer_id]]))
' >/dev/null
gh api --paginate "$env_path/deployment-branch-policies?per_page=100" |
  jq -es '[.[].branch_policies[] | [.type,.name]] == [["branch","main"]]' >/dev/null
gh api "$env_path/secrets/public-key" |
  jq -e --slurpfile vars "$2" '.key_id == $vars[0].bindings.key_id' >/dev/null
gh api --paginate "$env_path/secrets?per_page=100" |
  jq -es 'all(.[].secrets[]; .name != "TRUSTED_FLOW_GITHUB_TOKEN" and .name != "BL_API_KEY")' >/dev/null
gh api --paginate "$env_path/variables?per_page=100" |
  jq -es 'all(.[].variables[]; .name != "BL_WORKSPACE")' >/dev/null
