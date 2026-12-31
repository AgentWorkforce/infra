#!/usr/bin/env python3
"""Render checks for searchIndexer.searchLanes: default off, runtime consumer only, boolean only."""
import copy
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

from test_search_limits import env, render
from test_search_streaming import bootstrap_names

NAME = 'CONSUMER_SEARCH_LANES'
CONSUMER = 'proof-search-indexer'
ROOT = Path(__file__).resolve().parents[2]
PIPELINE = ROOT / 'charts/sessions-pipeline'
# OpenSearch fixture: the only backend that supports the v2 writer.
INDEXER = yaml.safe_load((PIPELINE / 'ci/search-indexer-values.yaml').read_text())
V1, V2 = 'proof-search-indexer', 'proof-search-indexer-v2'


def render_pipeline(values):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / 'values.yaml'
        path.write_text(yaml.safe_dump(values))
        return subprocess.run(['helm', 'template', 'proof', str(PIPELINE), '-n', 'ci', '--no-hooks', '-f', str(path)],
                              cwd=ROOT, capture_output=True, text=True)


def v2_values(case, lanes):
    values = copy.deepcopy(INDEXER)
    indexer = values['searchIndexer']
    if case == 'v2-only':
        indexer['enabled'] = False
        indexer['v2'] = {'enabled': True}
    elif case == 'overlap':
        indexer['v2'] = {'enabled': True}
        indexer['search']['opensearch']['eraseBothVersions'] = True
    elif case == 'bootstrap-only':
        indexer['v2'] = {'enabled': True, 'bootstrapOnly': True}
        indexer['bootstrap'] = {**indexer.get('bootstrap', {}), 'enabled': True}
        indexer['search']['opensearch']['eraseBothVersions'] = True
    if lanes is not None:
        indexer['searchLanes'] = lanes
    return values


def consumer_env(doc):
    return doc['spec']['template']['spec']['containers'][0]['env']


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

    def test_v2_runtime_consumers_each_get_one_binding_and_jobs_do_not_change(self):
        # Running consumer Deployments per case; bootstrap-only keeps the v1
        # writer running but renders no v2 consumer Deployment.
        expected = {'v2-only': [V2], 'overlap': [V1, V2], 'bootstrap-only': [V1]}
        for case, consumers in expected.items():
            with self.subTest(case=case):
                off_result = render_pipeline(v2_values(case, None))
                off = documents(off_result)
                self.assertEqual(documents(render_pipeline(v2_values(case, False))), off)
                self.assertNotIn(NAME, off_result.stdout)
                on_result = render_pipeline(v2_values(case, True))
                on = documents(on_result)
                self.assertEqual(off.keys(), on.keys())
                running = sorted(name for kind, name in on if kind == 'Deployment'
                                 and {'name': 'SERVICE', 'value': 'session-pipeline-consumer'} in consumer_env(on[(kind, name)]))
                self.assertEqual(running, sorted(consumers))
                if case == 'bootstrap-only':
                    self.assertNotIn(('Deployment', V2), on)
                    self.assertTrue(any(kind == 'Job' and name.startswith(V2 + '-bootstrap-') for kind, name in on))
                self.assertEqual(on_result.stdout.count(NAME), len(consumers))
                differences = sorted(key for key in off if off[key] != on[key])
                self.assertEqual(differences, sorted(('Deployment', name) for name in consumers))
                for name in consumers:
                    deployment = copy.deepcopy(on[('Deployment', name)])
                    flag = [e for e in consumer_env(deployment) if e['name'] == NAME]
                    self.assertEqual(flag, [{'name': NAME, 'value': 'true'}])
                    consumer_env(deployment).remove(flag[0])
                    self.assertEqual(deployment, off[('Deployment', name)])
                # Jobs (bootstrap and output-facts) and the guard/wait ConfigMaps:
                # same names and same content with the flag on.
                for key in off:
                    if key[0] in ('Job', 'ConfigMap'):
                        self.assertEqual(on[key], off[key], key)
                        self.assertNotIn(NAME, str(on[key]))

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
