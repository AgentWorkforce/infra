import runpy
import unittest
from pathlib import Path

gate = runpy.run_path(str(Path(__file__).resolve().parents[1] / "trusted-pipeline-gate.py"))
check = gate["check"]


def fixture(bind=False):
    variables = {"reviewer_id": {"value": 1234}}
    config = {
        gate["ENV"]: dict(can_admins_bypass=False, prevent_self_review=True,
                          reviewers=[{"users": [1234]}],
                          deployment_branch_policy=[dict(custom_branch_policies=True, protected_branches=False)]),
        gate["MAIN"]: {"branch_pattern": "main"}
    }
    if bind:
        variables["bindings"] = {"value": dict(workspace="sandbox", key_id="key",
                                               encrypted_bl_api_key="sealed1", encrypted_github_token="sealed2")}
        config[gate["WORKSPACE"]] = dict(variable_name="BL_WORKSPACE", value="sandbox")
        for address, name in gate["SECRETS"].items():
            config[address] = dict(secret_name=name, key_id="key",
                                   value_encrypted="sealed1" if name == "BL_API_KEY" else "sealed2")
    changes = []
    for address, attrs in config.items():
        action = "no-op" if bind and address in (gate["ENV"], gate["MAIN"]) else "create"
        after = dict(repository="relayhistory-pipeline", environment="trusted-pipeline-ci", **attrs)
        changes.append(dict(address=address, mode="managed", change=dict(actions=[action], after=after)))
    return dict(complete=True, errored=False, applyable=True, variables=variables, resource_changes=changes)


class GateTests(unittest.TestCase):
    def test_phases(self):
        check(fixture(), "trusted-environment")
        check(fixture(True), "trusted-bindings")
        with self.assertRaises(ValueError):
            check(fixture(True), "trusted-environment")

    def test_rejects_drift_partial_plan_import_and_extra_resources(self):
        for key, value in [("complete", False), ("resource_drift", [{}]), ("deferred_changes", [{}])]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                check(dict(fixture(), **{key: value}), "trusted-environment")
        for change in [{"importing": {"id": "fixture"}}, {"actions": ["update"]}]:
            plan = fixture()
            plan["resource_changes"][0]["change"].update(change)
            with self.assertRaises(ValueError):
                check(plan, "trusted-environment")
        plan = fixture()
        plan["resource_changes"].append(plan["resource_changes"][0])
        with self.assertRaises(ValueError):
            check(plan, "trusted-environment")

    def test_rejects_widened_protections_and_wrong_binding(self):
        for bind, index, field, val in [(False, 0, "can_admins_bypass", True),
                                        (False, 1, "branch_pattern", "*"),
                                        (True, 2, "value", "other")]:
            plan = fixture(bind)
            plan["resource_changes"][index]["change"]["after"][field] = val
            with self.assertRaises(ValueError):
                check(plan, "trusted-bindings" if bind else "trusted-environment")
