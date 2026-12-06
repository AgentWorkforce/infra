"""Offline checks for handler.scale_down with stub clients (no AWS): python3 -I test_handler.py"""
import sys
import types
import unittest
from pathlib import Path

sys.modules.setdefault("boto3", types.ModuleType("boto3"))
sys.path.insert(0, str(Path(__file__).parent))
from handler import scale_down  # noqa: E402


class NotFound(Exception):
    pass


class BadState(Exception):
    pass


class Eks:
    def __init__(self, groups=("app", "actors", "loadgen"), fail_list=False, fail_groups=()):
        self.groups, self.fail_list, self.fail_groups, self.scaled = groups, fail_list, set(fail_groups), []

    def list_nodegroups(self, clusterName):
        if self.fail_list:
            raise RuntimeError("AccessDenied")
        return {"nodegroups": list(self.groups)}

    def update_nodegroup_config(self, clusterName, nodegroupName, scalingConfig):
        if nodegroupName in self.fail_groups:
            raise RuntimeError("Throttling")
        self.scaled.append(nodegroupName)


class Rds:
    exceptions = types.SimpleNamespace(DBInstanceNotFoundFault=NotFound, InvalidDBInstanceStateFault=BadState)

    def __init__(self, states):
        self.states, self.stopped = states, []

    def stop_db_instance(self, DBInstanceIdentifier):
        state = self.states.get(DBInstanceIdentifier)
        if state is None:
            raise NotFound()
        if state != "available":
            raise BadState(state)
        self.stopped.append(DBInstanceIdentifier)

    def describe_db_instances(self, DBInstanceIdentifier):
        return {"DBInstances": [{"DBInstanceStatus": self.states[DBInstanceIdentifier]}]}


class ScaleDown(unittest.TestCase):
    def test_everything_scales_down_when_nothing_fails(self):
        eks, rds = Eks(), Rds({"r-pg": "available", "r-actors": "available"})
        self.assertEqual(scale_down("r", eks, rds), [])
        self.assertEqual(eks.scaled, ["app", "actors", "loadgen"])
        self.assertEqual(rds.stopped, ["r-pg", "r-actors"])

    def test_an_eks_failure_does_not_skip_the_databases(self):
        eks, rds = Eks(fail_list=True), Rds({"r-pg": "available", "r-actors": "available"})
        failures = scale_down("r", eks, rds)
        self.assertEqual(rds.stopped, ["r-pg", "r-actors"])
        self.assertEqual(len(failures), 1)
        self.assertIn("eks list", failures[0])

    def test_one_node_group_failing_does_not_skip_the_others(self):
        eks, rds = Eks(fail_groups=["actors"]), Rds({"r-pg": "available", "r-actors": "available"})
        failures = scale_down("r", eks, rds)
        self.assertEqual(eks.scaled, ["app", "loadgen"])
        self.assertEqual(rds.stopped, ["r-pg", "r-actors"])
        self.assertEqual(failures, ["nodegroup actors: Throttling"])

    def test_a_database_already_stopping_counts_as_done(self):
        rds = Rds({"r-pg": "stopping", "r-actors": "stopped"})
        self.assertEqual(scale_down("r", Eks(), rds), [])

    def test_a_database_it_cannot_stop_stays_a_failure(self):
        rds = Rds({"r-pg": "modifying", "r-actors": "available"})
        failures = scale_down("r", Eks(), rds)
        self.assertEqual(rds.stopped, ["r-actors"])
        self.assertEqual(len(failures), 1)
        self.assertIn("r-pg (modifying)", failures[0])

    def test_missing_databases_are_not_failures(self):
        self.assertEqual(scale_down("r", Eks(), Rds({})), [])


if __name__ == "__main__":
    unittest.main()
