import unittest

from zero_diff_gate import check, parse_allow, parse_expect

ESM = "aws_lambda_event_source_mapping.events"
QUEUE = "module.pipeline.aws_sqs_queue.events"


def rc(address, actions, before=None, after=None, importing=False, after_unknown=None):
    change = {"actions": actions, "before": before, "after": after, "after_unknown": after_unknown or {}}
    if importing:
        change["importing"] = {"id": "x"}
    return {"address": address, "change": change}


def esm(n):
    return {"batch_size": 10, "scaling_config": [{"maximum_concurrency": n}]}


ALLOW = [parse_allow(f"{ESM}:scaling_config.0.maximum_concurrency=20->25")]
DELAY_ALLOW = [parse_allow(f"{QUEUE}:delay_seconds=30->10")]


def plan(*changes, **top):
    return {"complete": True, "errored": False, "applyable": True, "resource_changes": list(changes), **top}


class Gate(unittest.TestCase):
    def test_imports_only_pass(self):
        self.assertEqual(check(plan(rc("aws_sqs_queue.events", ["no-op"], importing=True)), []), [])

    def test_approved_concurrency_change_passes(self):
        self.assertEqual(check(plan(rc(ESM, ["update"], esm(20), esm(25))), ALLOW), [])

    def test_rollback_requires_the_exact_reverse_change(self):
        reverse = [parse_allow(f"{ESM}:scaling_config.0.maximum_concurrency=25->20")]
        rollback = rc(ESM, ["update"], esm(25), esm(20))
        self.assertEqual(check(plan(rollback), reverse), [])
        self.assertTrue(check(plan(rollback), ALLOW))
        self.assertTrue(check(plan(rc(ESM, ["update"], esm(25), esm(19))), reverse))
        queue = rc(QUEUE, ["update"], {"delay_seconds": 30}, {"delay_seconds": 10})
        self.assertIn(f"{QUEUE}: update is not approved", check(plan(rollback, queue), reverse))

    def test_exact_queue_delay_change_passes(self):
        queue = rc(QUEUE, ["update"], {"delay_seconds": 30}, {"delay_seconds": 10})
        self.assertEqual(check(plan(queue), DELAY_ALLOW), [])
        self.assertTrue(check(plan(queue), ALLOW))

    def test_queue_delay_gate_refuses_extra_change_or_import(self):
        queue = rc(QUEUE, ["update"], {"delay_seconds": 30}, {"delay_seconds": 10})
        extra = rc(ESM, ["update"], esm(20), esm(25))
        imported = rc("aws_sqs_queue_policy.events", ["no-op"], importing=True)
        self.assertIn(f"{ESM}: update is not approved", check(plan(queue, extra), DELAY_ALLOW))
        self.assertTrue(any("cannot include imports" in p for p in check(plan(queue, imported), DELAY_ALLOW)))
        self.assertTrue(any("cannot include imports" in p for p in check(plan(
            rc(QUEUE, ["update"], {"delay_seconds": 30}, {"delay_seconds": 10}, importing=True)
        ), DELAY_ALLOW)))

    def test_other_attribute_on_same_resource_refused(self):
        after = esm(25)
        after["batch_size"] = 5
        self.assertTrue(any("beyond" in p for p in check(plan(rc(ESM, ["update"], esm(20), after)), ALLOW)))

    def test_wrong_values_refused(self):
        self.assertTrue(check(plan(rc(ESM, ["update"], esm(4), esm(25))), ALLOW))

    def test_any_other_update_refused(self):
        self.assertTrue(check(plan(rc("aws_sqs_queue.events", ["update"], {"v": 1820}, {"v": 1800})), []))

    def test_create_and_replace_refused(self):
        for actions in (["create"], ["delete"], ["delete", "create"], ["create", "delete"]):
            self.assertTrue(check(plan(rc("aws_iam_role.pipeline", actions)), []))

    def test_approved_change_missing_refused(self):
        self.assertTrue(any("not in the plan" in p for p in check(plan(rc(ESM, ["no-op"], esm(25), esm(25))), ALLOW)))

    def test_incomplete_plan_refused_even_with_allowed_change(self):
        p = plan(rc(ESM, ["update"], esm(20), esm(25)), complete=False)
        self.assertTrue(any("not complete" in x for x in check(p, ALLOW)))

    def test_missing_complete_field_refused(self):
        p = plan(rc("aws_sqs_queue.events", ["no-op"]))
        del p["complete"]
        self.assertTrue(check(p, []))

    def test_errored_and_unapplyable_refused(self):
        self.assertTrue(check(plan(errored=True), []))
        self.assertTrue(check(plan(applyable=False), []))

    def test_unknown_after_value_on_allowed_resource_refused(self):
        p = plan(rc(ESM, ["update"], esm(20), esm(25), after_unknown={"tags_all": True}))
        self.assertTrue(any("unknown" in x for x in check(p, ALLOW)))

    def test_nested_unknown_refused(self):
        p = plan(rc(ESM, ["update"], esm(20), esm(25), after_unknown={"scaling_config": [{"maximum_concurrency": True}]}))
        self.assertTrue(check(p, ALLOW))

    def test_unrelated_change_next_to_allowed_one_refused(self):
        p = plan(rc(ESM, ["update"], esm(20), esm(25)), rc("aws_kms_key_policy.transcripts", ["update"], {"policy": "a"}, {"policy": "b"}))
        self.assertTrue(any("aws_kms_key_policy.transcripts" in x for x in check(p, ALLOW)))

    def test_import_only_passes_noop_imports(self):
        self.assertEqual(check(plan(rc(ESM, ["no-op"], esm(20), esm(20), importing=True)), [], import_only=True), [])

    def test_import_only_refuses_cap_change_even_if_allowed(self):
        p = plan(rc(ESM, ["update"], esm(20), esm(25), importing=True))
        self.assertTrue(check(p, [], import_only=True))
        self.assertTrue(any("--import-only" in x for x in check(p, ALLOW, import_only=True)))

    def test_import_only_refuses_visibility_timeout_change(self):
        q = rc("module.pipeline.aws_sqs_queue.events", ["update"], {"visibility_timeout_seconds": 1800}, {"visibility_timeout_seconds": 330}, importing=True)
        self.assertTrue(check(plan(q), [], import_only=True))

    def test_import_only_refuses_a_plan_without_imports(self):
        self.assertTrue(any("not an import" in x for x in check(plan(rc(ESM, ["no-op"], esm(20), esm(20))), [], import_only=True)))
        self.assertTrue(any("imports nothing" in x for x in check(plan(), [], import_only=True)))

    def test_import_only_refuses_noop_that_is_not_an_import(self):
        p = plan(rc(ESM, ["no-op"], esm(20), esm(20), importing=True), rc("aws_sqs_queue_policy.events", ["no-op"], {}, {}))
        self.assertTrue(any("not an import" in x for x in check(p, [], import_only=True)))

    def test_import_only_expectations(self):
        q = "module.pipeline.aws_sqs_queue.events"
        exp = [parse_expect(f"{q}:visibility_timeout_seconds=1800"), parse_expect(f"{ESM}:scaling_config.0.maximum_concurrency=20")]
        good = plan(rc(ESM, ["no-op"], esm(20), esm(20), importing=True), rc(q, ["no-op"], {"visibility_timeout_seconds": 1800}, {"visibility_timeout_seconds": 1800}, importing=True))
        self.assertEqual(check(good, [], import_only=True, expects=exp), [])
        wrong = plan(rc(ESM, ["no-op"], esm(25), esm(25), importing=True), rc(q, ["no-op"], {"visibility_timeout_seconds": 1800}, {"visibility_timeout_seconds": 1800}, importing=True))
        self.assertTrue(any("expected live value" in x for x in check(wrong, [], import_only=True, expects=exp)))
        missing = plan(rc(ESM, ["no-op"], esm(20), esm(20), importing=True))
        self.assertTrue(any("expected import is not in the plan" in x for x in check(missing, [], import_only=True, expects=exp)))

    def test_expect_without_import_only_refused(self):
        self.assertTrue(check(plan(rc(ESM, ["no-op"], esm(20), esm(20), importing=True)), [], expects=[parse_expect(f"{ESM}:batch_size=10")]))

    def test_incremental_adoption_of_the_function(self):
        fn = "aws_lambda_function.pipeline[0]"
        q = "module.pipeline.aws_sqs_queue.events"
        env = {"environment": [{"variables": {"A": "1"}}]}
        p = plan(rc(fn, ["no-op"], env, env, importing=True), rc(q, ["no-op"], {"visibility_timeout_seconds": 1800}, {"visibility_timeout_seconds": 1800}))
        self.assertEqual(check(p, [], import_only=True, incremental=[fn]), [])
        # Without the incremental mode the already-managed queue is refused (first-adoption rule).
        self.assertTrue(any("not an import" in x for x in check(p, [], import_only=True)))

    def test_incremental_refuses_other_imports_changes_and_missing_target(self):
        fn = "aws_lambda_function.pipeline[0]"
        env = {"environment": [{"variables": {"A": "1"}}]}
        other = rc("aws_sqs_queue_policy.events", ["no-op"], {}, {}, importing=True)
        self.assertTrue(any("not named by --incremental" in x for x in check(plan(rc(fn, ["no-op"], env, env, importing=True), other), [], import_only=True, incremental=[fn])))
        changed = rc(fn, ["update"], env, {"environment": [{"variables": {"A": "2"}}]}, importing=True)
        self.assertTrue(check(plan(changed), [], import_only=True, incremental=[fn]))
        self.assertTrue(any("not in the plan" in x for x in check(plan(rc("aws_sqs_queue_policy.events", ["no-op"], {}, {})), [], import_only=True, incremental=[fn])))

    def test_resource_drift_refused_in_every_mode(self):
        fn = "aws_lambda_function.pipeline[0]"
        drift = {"address": fn, "change": {"actions": ["update"], "before": {"environment": [{"variables": {"A": "1"}}]}, "after": {"environment": [{"variables": {"A": "2"}}]}}}
        noop = plan(rc(fn, ["no-op"], {}, {}), resource_drift=[drift])
        self.assertTrue(any("resource_drift" in x for x in check(noop, [])))
        self.assertTrue(any("resource_drift" in x for x in check(noop, [], import_only=True, incremental=[fn])))

    def test_code_only_deploy_drift_is_expected(self):
        fn = "aws_lambda_function.pipeline[0]"
        env = {"environment": [{"variables": {"A": "1"}}]}
        before = dict(env, code_sha256="old", last_modified="t1", version="20", qualified_arn="arn:...:20", source_code_size=1)
        after = dict(env, code_sha256="new", last_modified="t2", version="21", qualified_arn="arn:...:21", source_code_size=2)
        drift = {"address": fn, "change": {"actions": ["update"], "before": before, "after": after}}
        self.assertEqual(check(plan(rc(fn, ["no-op"], {}, {}), resource_drift=[drift]), []), [])
        # A code deploy that also changed the environment, or any other field, still refuses.
        env_too = {"address": fn, "change": {"actions": ["update"], "before": before, "after": dict(after, environment=[{"variables": {"A": "2"}}])}}
        self.assertTrue(any("resource_drift" in x for x in check(plan(rc(fn, ["no-op"], {}, {}), resource_drift=[env_too]), [])))
        mem = {"address": fn, "change": {"actions": ["update"], "before": dict(before, memory_size=512), "after": dict(after, memory_size=1024)}}
        self.assertTrue(any("resource_drift" in x for x in check(plan(rc(fn, ["no-op"], {}, {}), resource_drift=[mem]), [])))
        # The exception is for the managed function only.
        other = {"address": "aws_sqs_queue.events", "change": {"actions": ["update"], "before": {"version": "1"}, "after": {"version": "2"}}}
        self.assertTrue(any("resource_drift" in x for x in check(plan(rc(fn, ["no-op"], {}, {}), resource_drift=[other]), [])))

    def test_deferred_data_read_refused(self):
        self.assertTrue(check(plan(rc("data.aws_lambda_function.pipeline", ["read"])), []))


    def test_skip_current_off_is_an_approved_removal(self):
        fn = "aws_lambda_function.pipeline[0]"
        on = {"environment": [{"variables": {"A": "1", "SEARCH_INDEX_SKIP_CURRENT_ENABLED": "true"}}]}
        off = {"environment": [{"variables": {"A": "1"}}]}
        allow = [parse_allow(f'{fn}:environment.0.variables.SEARCH_INDEX_SKIP_CURRENT_ENABLED="true"->null')]
        self.assertEqual(check(plan(rc(fn, ["update"], on, off)), allow), [])
        # The removal approval covers only that key: dropping another key too is refused.
        self.assertTrue(check(plan(rc(fn, ["update"], on, {"environment": [{"variables": {}}]})), allow))
        # And it is not a licence to set the key to some other value.
        self.assertTrue(check(plan(rc(fn, ["update"], on, {"environment": [{"variables": {"A": "1", "SEARCH_INDEX_SKIP_CURRENT_ENABLED": "false"}}]})), allow))

    def test_skip_current_on_is_an_approved_addition(self):
        fn = "aws_lambda_function.pipeline[0]"
        off = {"environment": [{"variables": {"A": "1"}}]}
        on = {"environment": [{"variables": {"A": "1", "SEARCH_INDEX_SKIP_CURRENT_ENABLED": "true"}}]}
        allow = [parse_allow(f'{fn}:environment.0.variables.SEARCH_INDEX_SKIP_CURRENT_ENABLED=null->"true"')]
        self.assertEqual(check(plan(rc(fn, ["update"], off, on)), allow), [])

if __name__ == "__main__":
    unittest.main()
