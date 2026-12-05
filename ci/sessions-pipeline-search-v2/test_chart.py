#!/usr/bin/env python3
"""Render contract for transcript search v2 rollout values."""
import copy
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
PIPELINE = ROOT / 'charts/sessions-pipeline'
INDEXER = yaml.safe_load((PIPELINE / 'ci/search-indexer-values.yaml').read_text())


def render(values, chart=PIPELINE):
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / 'values.yaml'
        path.write_text(yaml.safe_dump(values))
        return subprocess.run(['helm', 'template', 'proof', str(chart), '-n', 'ci', '-f', str(path)],
                              capture_output=True, text=True)


def docs(result):
    assert result.returncode == 0, result.stderr
    return [doc for doc in yaml.safe_load_all(result.stdout) if doc]


def env(doc):
    return {item['name']: item.get('value') for item in doc['spec']['template']['spec']['containers'][0]['env']}


class SearchV2(unittest.TestCase):
    def test_default_does_not_render_v2_or_new_environment(self):
        rendered = render(INDEXER)
        self.assertEqual(rendered.returncode, 0, rendered.stderr)
        self.assertNotIn('proof-search-indexer-v2', rendered.stdout)
        for name in ('SEARCH_INDEX_OPENSEARCH_INDEX_VERSION', 'SEARCH_INDEX_OPENSEARCH_NUMBER_OF_SHARDS',
                     'SEARCH_INDEX_OPENSEARCH_ERASE_BOTH_VERSIONS', 'SEARCH_INDEX_POSTGRES_BACKFILL_FOLD_ORG_ID'):
            self.assertNotIn(name, rendered.stdout)

    def test_parallel_v2_has_distinct_identity_and_shared_inputs(self):
        values = copy.deepcopy(INDEXER)
        values['searchIndexer']['v2'] = {'enabled': True, 'numberOfShards': 5}
        values['searchIndexer']['search']['opensearch']['eraseBothVersions'] = True
        objects = docs(render(values))
        deploy = {d['metadata']['name']: d for d in objects if d['kind'] == 'Deployment'}
        v1, v2 = (deploy[name] for name in ('proof-search-indexer', 'proof-search-indexer-v2'))
        self.assertEqual(v1['spec']['template']['spec']['serviceAccountName'], v2['spec']['template']['spec']['serviceAccountName'])
        self.assertEqual(v1['spec']['selector']['matchLabels']['app.kubernetes.io/component'], 'search-indexer')
        self.assertEqual(v2['spec']['selector']['matchLabels']['app.kubernetes.io/component'], 'search-indexer-v2')
        self.assertEqual(v1['spec']['replicas'], v2['spec']['replicas'])
        first, second = env(v1), env(v2)
        for key in ('SEARCH_INDEX_POSTGRES_BACKEND_ID', 'PIPELINE_KEY_PREFIX', 'LOCKER_BUCKET'):
            self.assertEqual(first[key], second[key])
        self.assertEqual(first['SEARCH_INDEX_OPENSEARCH_ERASE_BOTH_VERSIONS'], 'true')
        self.assertEqual(second['SEARCH_INDEX_OPENSEARCH_INDEX_VERSION'], '2')
        self.assertEqual(second['SEARCH_INDEX_OPENSEARCH_NUMBER_OF_SHARDS'], '5')
        self.assertNotIn('SEARCH_INDEX_OPENSEARCH_ERASE_BOTH_VERSIONS', second)
        jobs = {d['metadata']['name']: d for d in objects if d['kind'] == 'Job'}
        self.assertEqual(len([n for n in jobs if n.startswith('proof-search-indexer-v2-bootstrap-')]), 1)
        job = next(d for n, d in jobs.items() if n.startswith('proof-search-indexer-v2-bootstrap-'))
        self.assertEqual(env(job)['SEARCH_INDEX_OPENSEARCH_INDEX_VERSION'], '2')
        self.assertEqual(job['spec']['template']['spec']['serviceAccountName'], v1['spec']['template']['spec']['serviceAccountName'])

    def test_v2_bootstrap_phase_precedes_writer_without_rotating_job(self):
        values = copy.deepcopy(INDEXER)
        values['searchIndexer']['v2'] = {'enabled': True, 'bootstrapOnly': True}
        values['searchIndexer']['search']['opensearch']['eraseBothVersions'] = True
        first = docs(render(values))
        self.assertNotIn('proof-search-indexer-v2', [d['metadata']['name'] for d in first if d['kind'] == 'Deployment'])
        names = [d['metadata']['name'] for d in first if d['kind'] == 'Job' and
                 d['metadata']['name'].startswith('proof-search-indexer-v2-bootstrap-')]
        self.assertEqual(len(names), 1)
        values['searchIndexer']['v2']['bootstrapOnly'] = False
        second = docs(render(values))
        self.assertIn('proof-search-indexer-v2', [d['metadata']['name'] for d in second if d['kind'] == 'Deployment'])
        self.assertIn(names[0], [d['metadata']['name'] for d in second if d['kind'] == 'Job'])

    def test_parallel_v2_requires_v1_dual_erasure(self):
        values = copy.deepcopy(INDEXER)
        values['searchIndexer']['v2'] = {'enabled': True, 'bootstrapOnly': True}
        for erase in (None, False):
            values['searchIndexer']['search']['opensearch']['eraseBothVersions'] = erase
            result = render(values)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('requires searchIndexer.search.opensearch.eraseBothVersions=true', result.stderr)
        values['searchIndexer']['search']['opensearch']['eraseBothVersions'] = True
        self.assertEqual(render(values).returncode, 0)
        values['searchIndexer']['enabled'] = False
        values['searchIndexer']['v2']['bootstrapOnly'] = False
        values['searchIndexer']['search']['opensearch']['eraseBothVersions'] = None
        self.assertEqual(render(values).returncode, 0, 'v2-only needs no v1 erasure flag')

    def test_bootstrap_only_requires_boolean_enabled_bootstrap(self):
        values = copy.deepcopy(INDEXER)
        values['searchIndexer']['v2'] = {'enabled': True, 'bootstrapOnly': True}
        values['searchIndexer']['search']['opensearch']['eraseBothVersions'] = True
        for enabled, expected in ((False, 'requires v2.enabled=true and bootstrap.enabled=true'),
                                  ('false', 'bootstrap.enabled must be a boolean'),
                                  ('true', 'bootstrap.enabled must be a boolean')):
            with self.subTest(enabled=enabled):
                values['searchIndexer']['bootstrap']['enabled'] = enabled
                result = render(values)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected, result.stderr)

    def test_v2_backend_id_matches_runtime_state_limit(self):
        values = copy.deepcopy(INDEXER)
        values['searchIndexer']['enabled'] = False
        values['searchIndexer']['v2'] = {'enabled': True}
        values['searchIndexer']['search']['backendId'] = 'a' * 125
        self.assertEqual(render(values).returncode, 0)
        for backend_id in ('a' * 126, 'bad id', 'bad/id'):
            values['searchIndexer']['search']['backendId'] = backend_id
            result = render(values)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('backendId for OpenSearch v2 must be 1..125 characters', result.stderr)

    def test_postgres_backfill_is_bootstrap_only(self):
        values = copy.deepcopy(INDEXER)
        search = values['searchIndexer']['search']
        search['backend'] = 'postgres'
        search['postgres'] = {'backfillFoldOrgId': 'org_a', 'backfillFoldWorkspaceId': 'ws_a'}
        objects = docs(render(values))
        writer = next(d for d in objects if d['kind'] == 'Deployment' and d['metadata']['name'] == 'proof-search-indexer')
        bootstrap = next(d for d in objects if d['kind'] == 'Job' and d['metadata']['name'].startswith('proof-search-indexer-bootstrap-'))
        self.assertNotIn('SEARCH_INDEX_POSTGRES_BACKFILL_FOLD_ORG_ID', env(writer))
        self.assertEqual(env(bootstrap)['SEARCH_INDEX_POSTGRES_BACKFILL_FOLD_ORG_ID'], 'org_a')
        self.assertEqual(env(bootstrap)['SEARCH_INDEX_POSTGRES_BACKFILL_FOLD_WORKSPACE_ID'], 'ws_a')

    def test_v1_can_stop_after_rollback_window(self):
        values = copy.deepcopy(INDEXER)
        values['searchIndexer']['enabled'] = False
        values['searchIndexer']['v2'] = {'enabled': True}
        objects = docs(render(values))
        deployments = [d['metadata']['name'] for d in objects if d['kind'] == 'Deployment']
        self.assertIn('proof-search-indexer-v2', deployments)
        self.assertNotIn('proof-search-indexer', deployments)
        self.assertEqual(len([d for d in objects if d['kind'] == 'Job' and
                              d['metadata']['name'].startswith('proof-search-indexer-v2-bootstrap-')]), 1)
        self.assertEqual(len([d for d in objects if d['kind'] == 'ServiceAccount' and
                              d['metadata']['name'] == 'agent-relay-search-indexer' and
                              d['metadata']['labels'].get('app.kubernetes.io/name') == 'session-search-indexer']), 1)

    def test_v2_only_keeps_output_facts_bootstrap_rerunnable(self):
        values = copy.deepcopy(INDEXER)
        values['searchIndexer']['v2'] = {'enabled': True}
        values['searchIndexer']['search']['opensearch']['eraseBothVersions'] = True
        values['searchIndexer']['outputFacts'] = {
            'enabled': True, 'bootstrap': {'enabled': True, 'runId': 'workspace-a'}}
        parallel = docs(render(values))
        self.assertEqual(len([d for d in parallel if d['kind'] == 'Job' and
                              '-output-facts-' in d['metadata']['name']]), 1)
        values['searchIndexer']['enabled'] = False
        first = docs(render(values))
        jobs = [d['metadata']['name'] for d in first if d['kind'] == 'Job' and
                '-output-facts-' in d['metadata']['name']]
        self.assertEqual(len(jobs), 1)
        self.assertIn('-v2-output-facts-', jobs[0])
        values['searchIndexer']['outputFacts']['bootstrap']['runId'] = 'workspace-b'
        second = docs(render(values))
        next_jobs = [d['metadata']['name'] for d in second if d['kind'] == 'Job' and
                     '-output-facts-' in d['metadata']['name']]
        self.assertEqual(len(next_jobs), 1)
        self.assertNotEqual(jobs[0], next_jobs[0])

    def test_long_v1_name_keeps_distinct_bootstrap_configmaps(self):
        for v1_name in ('a' * 44, 'a' * 32 + '-v2', 'a' * 32 + '-v2tail'):
            with self.subTest(v1_name=v1_name):
                values = copy.deepcopy(INDEXER)
                values['searchIndexer']['fullnameOverride'] = v1_name
                values['searchIndexer']['v2'] = {'enabled': True}
                values['searchIndexer']['search']['opensearch']['eraseBothVersions'] = True
                objects = docs(render(values))
                identities = [(d['kind'], d['metadata']['name']) for d in objects if
                              d['kind'] in ('ConfigMap', 'Deployment', 'Job') and
                              d['metadata']['name'].startswith('a')]
                self.assertEqual(len(identities), len(set(identities)))
                deployments = [d['metadata']['name'] for d in objects if d['kind'] == 'Deployment' and
                               d['metadata']['name'].startswith('a')]
                self.assertEqual(len(deployments), 2)
                self.assertIn(v1_name, deployments)
                expected_v2 = ('a' * 32 + '-v2') if len(v1_name) == 44 else ('a' * 31 + '-v2a')
                self.assertIn(expected_v2, deployments)
                configmaps = [d['metadata']['name'] for d in objects if d['kind'] == 'ConfigMap' and
                              d['metadata']['name'].startswith('a')]
                self.assertEqual(len(configmaps), 4)
                self.assertEqual(len([name for name in configmaps if name.startswith(expected_v2 + '-')]), 2)

    def test_reader_index_selection_and_refusal(self):
        values = yaml.safe_load((ROOT / 'charts/session-read-api/ci/default-values.yaml').read_text())
        values['search'].update(backend='opensearch', opensearch={
            'url': 'https://search.ci.example.com', 'region': 'us-west-2',
            'indexPrefix': 'relayhistory', 'indexVersion': 2})
        chart = ROOT / 'charts/session-read-api'
        reader = next(d for d in docs(render(values, chart)) if d['kind'] == 'Deployment')
        self.assertEqual(env(reader)['SEARCH_INDEX_OPENSEARCH_INDEX_VERSION'], '2')
        values['search']['backendId'] = 'a' * 125
        self.assertEqual(render(values, chart).returncode, 0)
        values['search']['backendId'] = 'a' * 126
        result = render(values, chart)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('backendId for OpenSearch v2 must be 1..125 ASCII', result.stderr)
        values['search']['backendId'] = 'bad/id'
        result = render(values, chart)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('backendId for OpenSearch v2 must be 1..125 ASCII', result.stderr)
        values['search']['backendId'] = '.v2base'
        self.assertEqual(render(values, chart).returncode, 0, 'runtime permits a leading dot')
        values['search']['backendId'] = 'idx-1'
        values['search']['opensearch']['indexVersion'] = 3
        result = render(values, chart)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('indexVersion must be 1 or 2', result.stderr)
        values['search']['opensearch']['indexVersion'] = 2
        values['extraEnv'] = [{'name': 'SEARCH_INDEX_OPENSEARCH_INDEX_VERSION', 'value': '1'}]
        result = render(values, chart)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('duplicates a managed or repeated variable', result.stderr)
        values.pop('extraEnv')
        values['search']['backend'] = 'postgres'
        result = render(values, chart)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('requires the OpenSearch backend', result.stderr)
        values['search']['opensearch'] = None
        self.assertEqual(render(values, chart).returncode, 0)

    def test_operator_eraser_refuses_dual_erasure_on_v2(self):
        values = copy.deepcopy(INDEXER)
        values['operatorSessionErase'] = {'bytes': {'opensearch': {
            'indexVersion': 2, 'eraseBothVersions': True}}}
        result = render(values)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('eraseBothVersions is only for v1', result.stderr)

    def test_invalid_combinations_fail_closed(self):
        cases = [
            ({'search': {'opensearch': {'numberOfShards': 3}}}, 'requires indexVersion=2'),
            ({'search': {'opensearch': {'indexVersion': 2, 'eraseBothVersions': True}}}, 'only for v1'),
            ({'search': {'opensearch': {'indexVersion': 3}}}, 'indexVersion must be 1 or 2'),
            ({'search': {'opensearch': {'indexVersion': 2, 'numberOfShards': 1025}}}, 'integer 1..1024'),
            ({'search': {'postgres': {'backfillFoldOrgId': 'org'}}}, 'require backend=postgres'),
            ({'v2': {'enabled': 'true'}}, 'v2.enabled must be a boolean'),
            ({'enabled': False, 'v2': True}, 'v2 must be a map'),
            ({'v2': {'numberOfShards': 3}}, 'requires v2.enabled=true'),
            ({'v2': {'bootstrapOnly': True}}, 'requires v2.enabled=true'),
            ({'v2': {'extraEnv': []}}, 'v2.extraEnv is unsupported'),
            ({'v2Mode': True}, 'v2Mode is internal'),
        ]
        for overlay, message in cases:
            with self.subTest(overlay=overlay):
                values = copy.deepcopy(INDEXER)
                for key, value in overlay.items():
                    if isinstance(value, dict) and isinstance(values['searchIndexer'].get(key), dict):
                        values['searchIndexer'][key].update(value)
                    else:
                        values['searchIndexer'][key] = value
                result = render(values)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)


if __name__ == '__main__':
    unittest.main()
