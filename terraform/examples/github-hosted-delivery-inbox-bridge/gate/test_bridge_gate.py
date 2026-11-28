import unittest

from bridge_gate import ADDRESS, check

BASE = {"repository": "relayhistory-cloud", "environment": "production", "variable_name": "DELIVERY_INBOX_BRIDGE", "value": "a", "created_at": "t", "updated_at": "t"}


def rc(actions, before=None, after=None, address=ADDRESS, **change):
    return {"address": address, "change": {"actions": actions, "before": before or dict(BASE), "after": after or dict(BASE), "after_unknown": {}, **change}}


def plan(*changes, **top):
    return {"complete": True, "errored": False, "applyable": True, "resource_changes": list(changes), **top}


class BridgeGate(unittest.TestCase):
    def test_import_noop_passes(self):
        self.assertEqual(check(plan(rc(["no-op"], importing={"id": "x"}))), [])

    def test_unrelated_noop_import_refused(self):
        r = check(plan(rc(["no-op"], importing={"id": "x"}), rc(["no-op"], address="github_actions_variable.other", importing={"id": "y"})))
        self.assertTrue(any("github_actions_variable.other" in p and "import" in p for p in r))

    def test_bridge_import_with_update_refused(self):
        r = check(plan(rc(["update"], after=dict(BASE, value="b"), importing={"id": "x"})))
        self.assertTrue(any("no-op import" in p for p in r))

    def test_value_update_passes(self):
        self.assertEqual(check(plan(rc(["update"], after=dict(BASE, value="b"), after_unknown={"updated_at": True}))), [])

    def test_other_attribute_refused(self):
        for k in ("repository", "environment", "variable_name"):
            self.assertTrue(check(plan(rc(["update"], after=dict(BASE, **{k: "other"})))))

    def test_create_delete_replace_refused(self):
        for actions in (["create"], ["delete"], ["delete", "create"], ["create", "delete"]):
            self.assertTrue(check(plan(rc(actions))))

    def test_extra_resource_refused(self):
        self.assertTrue(any("github_actions_variable.other" in p for p in check(plan(rc(["no-op"]), rc(["create"], address="github_actions_variable.other")))))

    def test_missing_resource_refused(self):
        self.assertTrue(check(plan()))

    def test_unknown_value_refused(self):
        self.assertTrue(check(plan(rc(["update"], after_unknown={"value": True}))))

    def test_incomplete_errored_refused(self):
        for top in ({"complete": False}, {"errored": True}, {"applyable": False}):
            self.assertTrue(check(plan(rc(["no-op"]), **top)))

    def test_no_values_in_output(self):
        out = " ".join(check(plan(rc(["update"], after=dict(BASE, value="SECRETORG", environment="x")))))
        self.assertNotIn("SECRETORG", out)


if __name__ == "__main__":
    unittest.main()
