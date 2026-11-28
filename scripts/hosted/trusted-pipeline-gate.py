"""Check a complete plan for the fixed trusted-pipeline root without printing values."""
import json
import sys

ENV = "github_repository_environment.trusted"
MAIN = "github_repository_environment_deployment_policy.main"
SECRETS = {
    f'github_actions_environment_secret.launcher["{name}"]': name
    for name in ("TRUSTED_FLOW_GITHUB_TOKEN", "BL_API_KEY")
}
WORKSPACE = "github_actions_environment_variable.workspace[0]"


def require(condition):
    if not condition:
        raise ValueError("unexpected plan")


def check(plan, phase):
    require(phase in ("trusted-environment", "trusted-bindings"))
    require(plan["complete"] is True and plan["errored"] is False and plan["applyable"] is True)
    require(not any(plan.get(key) for key in ("deferred_changes", "resource_drift", "output_changes")))
    environment_phase = phase == "trusted-environment"
    bindings = plan["variables"].get("bindings", {}).get("value")
    require((bindings is None) == environment_phase)
    expected = {ENV, MAIN} if environment_phase else {ENV, MAIN, WORKSPACE, *SECRETS}
    rows = plan["resource_changes"]
    require(len(rows) == len(expected) and {row["address"] for row in rows} == expected)
    for row in rows:
        address = row["address"]
        change = row["change"]
        require(row["mode"] == "managed" and not row.get("previous_address"))
        require(not change.get("importing") and not row.get("deposed"))
        create = environment_phase or address not in (ENV, MAIN)
        require(change["actions"] == (["create"] if create else ["no-op"]))
        after = change["after"]
        require(after["repository"] == "relayhistory-pipeline")
        # The policy references the environment name, known even on creation.
        require(after["environment"] == "trusted-pipeline-ci")
        if address == ENV:
            require(after["can_admins_bypass"] is False and after["prevent_self_review"] is True)
            require(after["reviewers"][0]["users"] == [plan["variables"]["reviewer_id"]["value"]])
            require(len(after["reviewers"]) == 1 and not after["reviewers"][0].get("teams"))
            require(after["deployment_branch_policy"] == [
                {"custom_branch_policies": True, "protected_branches": False}
            ])
        elif address == MAIN:
            require(after["branch_pattern"] == "main" and not after.get("tag_pattern"))
        elif address == WORKSPACE:
            require(after["variable_name"] == "BL_WORKSPACE" and after["value"] == bindings["workspace"])
        else:
            key = "encrypted_bl_api_key" if SECRETS[address] == "BL_API_KEY" else "encrypted_github_token"
            require(after["secret_name"] == SECRETS[address] and after["key_id"] == bindings["key_id"])
            require(after["value_encrypted"] == bindings[key] and not after.get("plaintext_value"))


if __name__ == "__main__":
    try:
        check(json.load(sys.stdin), sys.argv[1])
    except (KeyError, ValueError, IndexError, TypeError):
        sys.exit("REFUSED: plan does not match the selected provisioning phase")
    print("PASS: exact provisioning phase")
