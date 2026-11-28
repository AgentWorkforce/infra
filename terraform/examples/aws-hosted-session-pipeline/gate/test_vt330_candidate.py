"""The post-adoption visibility-timeout candidate (1800 -> 330) and its rollback, against the gate.

The fixtures are synthetic plans in `terraform show -json` shape: the events queue changes its visibility
timeout and nothing else, and the mapping keeps concurrency 20. The approved --allow strings are read from
the README, so the documented GATE_ALLOW values are the ones tested.
"""
import copy
import json
import os
import re
import unittest

from zero_diff_gate import check, parse_allow

HERE = os.path.dirname(os.path.abspath(__file__))
QUEUE = "module.pipeline.aws_sqs_queue.events"
ESM = "module.pipeline.aws_lambda_event_source_mapping.events"


def load(name):
    with open(os.path.join(HERE, "fixtures", name)) as f:
        return json.load(f)


def readme_allow(label):
    with open(os.path.join(HERE, "..", "README.md")) as f:
        m = re.search(rf"{label}:\s*`([^`]+)`", f.read())
    assert m, f"README has no {label} allow string"
    return [parse_allow(m.group(1))]


FORWARD = readme_allow("Forward")
ROLLBACK = readme_allow("Rollback")


def change(plan, address):
    return next(r["change"] for r in plan["resource_changes"] if r["address"] == address)


class Vt330Candidate(unittest.TestCase):
    def test_documented_strings_name_only_the_queue_timeout(self):
        for allow in (FORWARD, ROLLBACK):
            self.assertEqual([(a, p) for a, p, _, _ in allow], [(QUEUE, ("visibility_timeout_seconds",))])

    def test_forward_passes(self):
        self.assertEqual(check(load("vt330-forward.plan.json"), FORWARD), [])

    def test_rollback_passes(self):
        self.assertEqual(check(load("vt330-rollback.plan.json"), ROLLBACK), [])

    def test_each_direction_needs_its_own_allow(self):
        self.assertTrue(check(load("vt330-forward.plan.json"), ROLLBACK))
        self.assertTrue(check(load("vt330-rollback.plan.json"), FORWARD))

    def test_forward_without_allow_refused(self):
        self.assertTrue(check(load("vt330-forward.plan.json"), []))

    def test_other_target_value_refused(self):
        p = load("vt330-forward.plan.json")
        change(p, QUEUE)["after"]["visibility_timeout_seconds"] = 300
        self.assertTrue(any("not the approved change" in x for x in check(p, FORWARD)))

    def test_concurrency_change_alongside_refused(self):
        # The cap stays 20 until a verified successor target is approved separately.
        p = load("vt330-forward.plan.json")
        c = change(p, ESM)
        c["actions"] = ["update"]
        c["after"]["scaling_config"][0]["maximum_concurrency"] = 25
        self.assertTrue(any(ESM in x for x in check(p, FORWARD)))

    def test_other_queue_attribute_alongside_refused(self):
        p = load("vt330-forward.plan.json")
        change(p, QUEUE)["after"]["delay_seconds"] = 0
        self.assertTrue(any("beyond" in x for x in check(p, FORWARD)))

    def test_redrive_change_alongside_refused(self):
        p = load("vt330-forward.plan.json")
        a = change(p, QUEUE)["after"]
        a["redrive_policy"] = a["redrive_policy"].replace('"maxReceiveCount":8', '"maxReceiveCount":3')
        self.assertTrue(check(p, FORWARD))

    def test_queue_replace_refused(self):
        p = load("vt330-forward.plan.json")
        change(p, QUEUE)["actions"] = ["delete", "create"]
        self.assertTrue(check(p, FORWARD))

    def test_mapping_baseline_is_20(self):
        for name in ("vt330-forward.plan.json", "vt330-rollback.plan.json"):
            c = change(load(name), ESM)
            self.assertEqual(c["actions"], ["no-op"])
            self.assertEqual(c["after"]["scaling_config"][0]["maximum_concurrency"], 20)


if __name__ == "__main__":
    unittest.main()
