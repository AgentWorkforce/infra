import json
import unittest

from policy_diff_gate import check, digest, parse_allow

APPLY = 'aws_iam_role_policy.ci["apply"]'
PLAN = 'aws_iam_role_policy.ci["plan"]'
STATE = {"Sid": "WriteState", "Effect": "Allow", "Action": "s3:PutObject", "Resource": "arn:aws:s3:::b/k"}
QUEUE = {"Sid": "WriteEventsQueueAttributes", "Effect": "Allow", "Action": ["sqs:SetQueueAttributes"], "Resource": "arn:aws:sqs:us-east-1:111111111111:p-session-events"}


def doc(*stmts, version="2012-10-17", **extra):
    return json.dumps({"Version": version, "Statement": list(stmts), **extra})


def rc(address, before, after, actions=("update",), extra_before=None, extra_after=None, **change):
    b = {"name": "hosted-session-pipeline", "role": "ci-apply", "policy": before, **(extra_before or {})}
    a = {"name": "hosted-session-pipeline", "role": "ci-apply", "policy": after, **(extra_after or {})}
    return {"address": address, "type": "aws_iam_role_policy", "change": {"actions": list(actions), "before": b, "after": a, "after_unknown": {}, **change}}


def plan(*changes, **top):
    return {"complete": True, "errored": False, "applyable": True, "resource_changes": list(changes), **top}


ADD = [parse_allow(f"{APPLY}:+WriteEventsQueueAttributes@{digest(QUEUE)}")]
REMOVE = [parse_allow(f"{APPLY}:-WriteEventsQueueAttributes@{digest(QUEUE)}")]


class PolicyGate(unittest.TestCase):
    def test_no_changes_pass(self):
        self.assertEqual(check(plan(rc(APPLY, doc(STATE), doc(STATE), actions=["no-op"])), []), [])

    def test_approved_addition_passes(self):
        self.assertEqual(check(plan(rc(APPLY, doc(STATE), doc(STATE, QUEUE))), ADD), [])

    def test_approved_removal_passes(self):
        self.assertEqual(check(plan(rc(APPLY, doc(STATE, QUEUE), doc(STATE))), REMOVE), [])

    def test_statement_order_does_not_matter(self):
        self.assertEqual(check(plan(rc(APPLY, doc(STATE), doc(QUEUE, STATE))), ADD), [])

    def test_digest_mismatch_refused(self):
        wider = dict(QUEUE, Resource="*")
        self.assertTrue(any("digest" in p for p in check(plan(rc(APPLY, doc(STATE), doc(STATE, wider))), ADD)))

    def test_extra_statement_refused(self):
        other = {"Sid": "Extra", "Effect": "Allow", "Action": "iam:*", "Resource": "*"}
        self.assertTrue(any("+Extra" in p for p in check(plan(rc(APPLY, doc(STATE), doc(STATE, QUEUE, other))), ADD)))

    def test_in_place_statement_change_refused(self):
        wider = dict(STATE, Resource="*")
        self.assertTrue(any("in place" in p for p in check(plan(rc(APPLY, doc(STATE), doc(wider, QUEUE))), ADD)))

    def test_wrong_address_refused(self):
        self.assertTrue(check(plan(rc(PLAN, doc(STATE), doc(STATE, QUEUE))), ADD))

    def test_version_change_refused(self):
        self.assertTrue(check(plan(rc(APPLY, doc(STATE), doc(STATE, QUEUE, version="2008-10-17"))), ADD))

    def test_other_attribute_refused(self):
        self.assertTrue(any("beyond" in p for p in check(plan(rc(APPLY, doc(STATE), doc(STATE, QUEUE), extra_after={"role": "other"})), ADD)))

    def test_missing_approved_change_refused(self):
        self.assertTrue(any("not in the plan" in p for p in check(plan(rc(APPLY, doc(STATE), doc(STATE), actions=["no-op"])), ADD)))

    def test_any_other_resource_change_refused(self):
        role = {"address": 'aws_iam_role.ci["apply"]', "type": "aws_iam_role", "change": {"actions": ["update"], "before": {}, "after": {}, "after_unknown": {}}}
        self.assertTrue(check(plan(rc(APPLY, doc(STATE), doc(STATE, QUEUE)), role), ADD))

    def test_non_policy_type_at_allowed_address_refused(self):
        r = rc(APPLY, doc(STATE), doc(STATE, QUEUE))
        r["type"] = "aws_iam_role"
        self.assertTrue(check(plan(r), ADD))

    def test_create_delete_replace_refused(self):
        for actions in (["create"], ["delete"], ["delete", "create"]):
            self.assertTrue(check(plan(rc(APPLY, doc(STATE), doc(STATE, QUEUE), actions=actions)), ADD))

    def test_unknown_and_replace_paths_refused(self):
        self.assertTrue(check(plan(rc(APPLY, doc(STATE), doc(STATE, QUEUE), after_unknown={"policy": True})), ADD))
        self.assertTrue(check(plan(rc(APPLY, doc(STATE), doc(STATE, QUEUE), replace_paths=[["name"]])), ADD))

    def test_incomplete_errored_unapplyable_refused(self):
        for top in ({"complete": False}, {"errored": True}, {"applyable": False}):
            self.assertTrue(check(plan(rc(APPLY, doc(STATE), doc(STATE, QUEUE)), **top), ADD))

    def test_missing_or_duplicate_sid_refused(self):
        nosid = {k: v for k, v in QUEUE.items() if k != "Sid"}
        self.assertTrue(check(plan(rc(APPLY, doc(STATE), doc(STATE, nosid))), ADD))
        self.assertTrue(check(plan(rc(APPLY, doc(STATE), doc(STATE, STATE, QUEUE))), ADD))

    def test_trust_policy_change_refused(self):
        trust = {"address": 'aws_iam_role.ci["apply"]', "type": "aws_iam_role", "change": {"actions": ["update"], "before": {"assume_role_policy": "a"}, "after": {"assume_role_policy": "b"}, "after_unknown": {}}}
        self.assertTrue(any("aws_iam_role.ci" in p for p in check(plan(trust), [])))

    def test_allow_for_other_addresses_rejected(self):
        for address in ('aws_iam_role_policy.bootstrap["bootstrap"]', 'aws_iam_role_policy.bootstrap["bootstrap-plan"]', 'aws_iam_role.ci["apply"]', "aws_s3_bucket_policy.state"):
            with self.assertRaises(ValueError):
                parse_allow(f"{address}:+X@{digest(QUEUE)}")

    def test_bootstrap_role_policy_change_refused_even_with_allow_for_apply(self):
        own = rc('aws_iam_role_policy.bootstrap["bootstrap"]', doc(STATE), doc(STATE, QUEUE))
        self.assertTrue(any("aws_iam_role_policy.bootstrap" in p for p in check(plan(own), ADD)))

    def test_extra_action_or_resource_on_approved_sid_refused(self):
        for wider in (dict(QUEUE, Action=["sqs:SetQueueAttributes", "sqs:DeleteQueue"]), dict(QUEUE, Resource=[QUEUE["Resource"], QUEUE["Resource"] + "-dlq"])):
            self.assertTrue(any("digest" in p for p in check(plan(rc(APPLY, doc(STATE), doc(STATE, wider))), ADD)))

    def test_other_resource_types_refused(self):
        for address, typ in (("aws_s3_bucket_policy.state", "aws_s3_bucket_policy"), ("aws_kms_key.state", "aws_kms_key"), ("aws_iam_openid_connect_provider.github[0]", "aws_iam_openid_connect_provider")):
            r = {"address": address, "type": typ, "change": {"actions": ["update"], "before": {"x": 1}, "after": {"x": 2}, "after_unknown": {}}}
            self.assertTrue(check(plan(r), []))

    def test_pending_import_refused_even_as_noop(self):
        self.assertTrue(any("pending import" in p for p in check(plan(rc(APPLY, doc(STATE), doc(STATE), actions=["no-op"], importing={"id": "x"})), [])))

    def test_id_or_other_top_level_field_change_refused(self):
        self.assertTrue(any("outside Statement" in p for p in check(plan(rc(APPLY, doc(STATE), doc(STATE, QUEUE, Id="x"))), ADD)))
        self.assertTrue(any("outside Statement" in p for p in check(plan(rc(APPLY, doc(STATE, Id="a"), doc(STATE, QUEUE, Id="b"))), ADD)))

    def test_bad_allow_spec_rejected(self):
        for spec in (f"{APPLY}:WriteX@abc", f"{APPLY}:+WriteX"):
            with self.assertRaises(ValueError):
                parse_allow(spec)


    def test_lambda_reads_ship_as_an_added_statement(self):
        # The bootstrapped policy has the original ReadFunction; #598 adds its reads under a new Sid, so the gate
        # sees an approved addition, never an in-place change of ReadFunction.
        read = {"Sid": "ReadFunction", "Effect": "Allow", "Action": ["lambda:GetFunction", "lambda:GetFunctionConfiguration", "lambda:GetPolicy", "lambda:ListTags", "lambda:GetFunctionCodeSigningConfig"], "Resource": "arn:aws:lambda:us-east-1:111111111111:function:p-session-pipeline"}
        meta = {"Sid": "ReadFunctionEnvironmentMetadata", "Effect": "Allow", "Action": ["lambda:GetFunctionConcurrency", "lambda:GetRuntimeManagementConfig", "lambda:ListVersionsByFunction"], "Resource": read["Resource"]}
        allow = [parse_allow(f"{a}:+ReadFunctionEnvironmentMetadata@{digest(meta)}") for a in (PLAN, APPLY)]
        self.assertEqual(check(plan(rc(PLAN, doc(STATE, read), doc(STATE, read, meta)), rc(APPLY, doc(STATE, read), doc(STATE, read, meta))), allow), [])
        widened = dict(read, Action=read["Action"] + meta["Action"])
        # Widening ReadFunction in place (#598's old head) is refused, even with an approval for the new reads.
        self.assertTrue(any("ReadFunction changes in place" in p for p in check(plan(rc(PLAN, doc(STATE, read), doc(STATE, widened))), [allow[0]])))

if __name__ == "__main__":
    unittest.main()
