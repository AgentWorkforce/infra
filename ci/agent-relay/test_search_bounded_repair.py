#!/usr/bin/env python3
"""Default-off repair flag changes only the managed runtime consumer."""
import copy
import unittest
from test_search_limits import render
import yaml


def documents(result):
    if result.returncode:
        raise AssertionError(result.stderr)
    return {(d['kind'], d['metadata']['name']): d for d in yaml.safe_load_all(result.stdout) if d}


class BoundedRepair(unittest.TestCase):
    def test_default_off_and_explicit_off_are_identical(self):
        baseline = render()
        self.assertNotIn('CONSUMER_BOUNDED_REPAIR_ENABLED', baseline.stdout)
        self.assertEqual(documents(baseline), documents(render({'searchIndexer': {'boundedRepair': {'enabled': False}}})))

    def test_only_runtime_changes_and_all_jobs_policies_and_selectors_are_identical(self):
        for other in ({}, {'reconcile': {'intervalSeconds': 20}, 'outputFacts': {'enabled': True, 'bootstrap': {'enabled': True}}}):
            with self.subTest(other=other):
                baseline = documents(render({'searchIndexer': other}))
                enabled = documents(render({'searchIndexer': {**other, 'boundedRepair': {'enabled': True}}}))
                self.assertEqual(baseline.keys(), enabled.keys())
                differences = [key for key in baseline if baseline[key] != enabled[key]]
                self.assertEqual(differences, [('Deployment', 'proof-search-indexer')])
                deployment = copy.deepcopy(enabled[differences[0]])
                env = deployment['spec']['template']['spec']['containers'][0]['env']
                flag = [e for e in env if e['name'] == 'CONSUMER_BOUNDED_REPAIR_ENABLED']
                self.assertEqual(flag, [{'name': 'CONSUMER_BOUNDED_REPAIR_ENABLED', 'value': 'true'}])
                env.remove(flag[0])
                self.assertEqual(deployment, baseline[differences[0]])
                for key in baseline:
                    if key[0] == 'Job':
                        self.assertEqual(baseline[key], enabled[key])
                self.assertNotIn('COMMITTED_DISCOVERY', str(enabled))

    def test_refuses_bad_types_disabled_parent_and_extra_env_bypass(self):
        for overrides, message in [
            ({'boundedRepair': True}, 'boundedRepair must be a map'),
            ({'boundedRepair': {'enabled': 'true'}}, 'boundedRepair.enabled must be a boolean'),
            ({'boundedRepair': {'enabled': 1}}, 'boundedRepair.enabled must be a boolean'),
            ({'enabled': False, 'boundedRepair': {'enabled': True}}, 'requires searchIndexer.enabled=true'),
            ({'extraEnv': [{'name': 'CONSUMER_BOUNDED_REPAIR_ENABLED', 'value': 'true'}]}, 'unsupported'),
        ]:
            with self.subTest(overrides=overrides):
                result = render({'searchIndexer': overrides})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)


if __name__ == '__main__':
    unittest.main()
