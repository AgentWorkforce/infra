#!/usr/bin/env python3
"""Render checks for searchIndexer.searchLanes: default off, runtime consumer only, boolean only."""
import copy
import unittest

import yaml

from test_search_limits import env, render
from test_search_streaming import bootstrap_names

NAME = 'CONSUMER_SEARCH_LANES'
CONSUMER = 'proof-search-indexer'


def documents(result):
    if result.returncode:
        raise AssertionError(result.stderr)
    return {(d['kind'], d['metadata']['name']): d for d in yaml.safe_load_all(result.stdout) if d}


class SearchLanes(unittest.TestCase):
    def test_default_and_explicit_false_render_nothing(self):
        baseline = render()
        self.assertEqual(baseline.returncode, 0, baseline.stderr)
        self.assertNotIn(NAME, baseline.stdout)
        explicit = render({'searchIndexer': {'searchLanes': False}})
        self.assertEqual(explicit.returncode, 0, explicit.stderr)
        self.assertEqual(baseline.stdout, explicit.stdout)
        unset = render({'searchIndexer': {'searchLanes': None}})
        self.assertEqual(unset.returncode, 0, unset.stderr)
        self.assertEqual(baseline.stdout, unset.stdout)

    def test_true_renders_once_on_the_runtime_consumer_only(self):
        for other in ({}, {'outputFacts': {'enabled': True, 'bootstrap': {'enabled': True}}}):
            with self.subTest(other=other):
                baseline = documents(render({'searchIndexer': other}))
                result = render({'searchIndexer': {**other, 'searchLanes': True}})
                enabled = documents(result)
                self.assertEqual(result.stdout.count(NAME), 1)
                self.assertEqual(env(result.stdout, CONSUMER)[NAME], 'true')
                self.assertEqual(baseline.keys(), enabled.keys())
                differences = [key for key in baseline if baseline[key] != enabled[key]]
                self.assertEqual(differences, [('Deployment', CONSUMER)])
                deployment = copy.deepcopy(enabled[differences[0]])
                container = deployment['spec']['template']['spec']['containers'][0]
                self.assertIn({'name': 'SERVICE', 'value': 'session-pipeline-consumer'}, container['env'])
                flag = [e for e in container['env'] if e['name'] == NAME]
                self.assertEqual(flag, [{'name': NAME, 'value': 'true'}])
                container['env'].remove(flag[0])
                self.assertEqual(deployment, baseline[differences[0]])
                self.assertNotIn('SEARCH_INDEX_LAG_CERTIFY', result.stdout)

    def test_bootstrap_job_names_do_not_move(self):
        base, on = render(), render({'searchIndexer': {'searchLanes': True}})
        self.assertEqual(base.returncode, 0, base.stderr)
        self.assertEqual(on.returncode, 0, on.stderr)
        self.assertEqual(bootstrap_names(base.stdout), bootstrap_names(on.stdout))

    def test_refusals(self):
        for values, message in (
            ({'searchLanes': 'true'}, 'searchIndexer.searchLanes must be a boolean'),
            ({'searchLanes': 'false'}, 'searchIndexer.searchLanes must be a boolean'),
            ({'searchLanes': 1}, 'searchIndexer.searchLanes must be a boolean'),
            ({'searchLanes': {'enabled': True}}, 'searchIndexer.searchLanes must be a boolean'),
            ({'enabled': False, 'searchLanes': True}, 'searchIndexer.searchLanes requires searchIndexer.enabled=true'),
            ({'extraEnv': [{'name': NAME, 'value': 'true'}]}, 'unsupported'),
        ):
            with self.subTest(values=values):
                result = render({'searchIndexer': values})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)


if __name__ == '__main__':
    unittest.main()
