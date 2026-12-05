#!/usr/bin/env python3
"""helm test status table: the search rows (charts/agent-relay/templates/status-test.yaml,
files/db-guard/status.mjs, files/db-guard/workload-health.mjs).

- The status Pod runs after the sessions-pipeline search preflight test Pods
  (hook weight 10 > 0, whatever the release name sorts to).
- STATUS_CONFIG names the search indexer and the read API Deployments the
  values turn on (fullnameOverride honoured; the names match the rendered
  Deployments), and whether preflight test Pods exist.
- Search off (components.sessionsPipeline=false, or the workloads disabled):
  no search workload rows, no preflight.
- The predicates pass their node unit tests (ci/agent-relay/db-guard/workload-health.test.mjs).
Needs the chart's dependencies built (scripts/selfhost/helm-deps.sh).
"""
from pathlib import Path
import json
import shutil
import subprocess
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
CHART = ROOT / 'charts/agent-relay'
FILES = [CHART / 'values-eks.yaml', CHART / 'values-eks-native.yaml', ROOT / 'examples/aws/values.yaml']


def render(*args):
    cmd = ['helm', 'template', 'agent-relay', str(CHART), '-n', 'agent-relay']
    for f in FILES:
        cmd += ['-f', str(f)]
    out = subprocess.run(cmd + list(args), capture_output=True, text=True, cwd=ROOT)
    if out.returncode:
        raise AssertionError(out.stderr)
    return [d for d in yaml.safe_load_all(out.stdout) if d]


def pod(docs, name):
    hits = [d for d in docs if d['kind'] == 'Pod' and d['metadata']['name'] == name]
    return hits[0] if hits else None


def config(docs):
    p = pod(docs, 'agent-relay-status')
    assert p is not None, 'the status test Pod renders'
    for e in p['spec']['containers'][0]['env']:
        if e['name'] == 'STATUS_CONFIG':
            return json.loads(e['value'])
    raise AssertionError('no STATUS_CONFIG')


class StatusSearchRows(unittest.TestCase):
    def test_status_pod_runs_after_the_preflight_test_pods(self):
        docs = render()
        status = pod(docs, 'agent-relay-status')
        weight = int(status['metadata']['annotations']['helm.sh/hook-weight'])
        tests = [d for d in docs if d['kind'] == 'Pod' and d['metadata']['name'].endswith('-test')
                 and 'search-preflight' in d['metadata']['name']]
        self.assertEqual(len(tests), 2, 'indexer and reader preflight test Pods on the EKS profile')
        for t in tests:
            self.assertLess(int(t['metadata']['annotations']['helm.sh/hook-weight']), weight, t['metadata']['name'])

    def test_config_names_the_search_workloads(self):
        cfg = config(render())
        self.assertEqual(cfg['searchWorkloads'], [
            {'role': 'indexer', 'deployment': 'agent-relay-search-indexer'},
            {'role': 'reader', 'deployment': 'agent-relay-read-api'},
        ])
        self.assertEqual(cfg['searchPreflight'], ['indexer', 'reader'])

    def test_fullname_overrides(self):
        cfg = config(render('--set', 'sessions-pipeline.searchIndexer.fullnameOverride=idx',
                            '--set', 'sessions-pipeline.sessionReadApi.fullnameOverride=rd'))
        self.assertEqual([w['deployment'] for w in cfg['searchWorkloads']], ['idx', 'rd'])
        names = {d['metadata']['name'] for d in render('--set', 'sessions-pipeline.searchIndexer.fullnameOverride=idx',
                                                        '--set', 'sessions-pipeline.sessionReadApi.fullnameOverride=rd')
                 if d['kind'] == 'Deployment'}
        self.assertTrue({'idx', 'rd'} <= names, 'the names match the rendered Deployments')

    def test_default_names_match_the_rendered_deployments(self):
        docs = render()
        names = {d['metadata']['name'] for d in docs if d['kind'] == 'Deployment'}
        for w in config(docs)['searchWorkloads']:
            self.assertIn(w['deployment'], names)

    def test_v2_writer_is_a_required_status_workload(self):
        docs = render('--set', 'sessions-pipeline.searchIndexer.v2.enabled=true',
                      '--set', 'sessions-pipeline.searchIndexer.search.opensearch.eraseBothVersions=true')
        cfg = config(docs)
        self.assertEqual([w['deployment'] for w in cfg['searchWorkloads']],
                         ['agent-relay-search-indexer', 'agent-relay-search-indexer-v2', 'agent-relay-read-api'])
        names = {d['metadata']['name'] for d in docs if d['kind'] == 'Deployment'}
        self.assertIn('agent-relay-search-indexer-v2', names)
        bootstrap = render('--set', 'sessions-pipeline.searchIndexer.v2.enabled=true',
                           '--set', 'sessions-pipeline.searchIndexer.search.opensearch.eraseBothVersions=true',
                           '--set', 'sessions-pipeline.searchIndexer.v2.bootstrapOnly=true')
        self.assertNotIn('agent-relay-search-indexer-v2',
                         [w['deployment'] for w in config(bootstrap)['searchWorkloads']])
        retired = render('--set', 'sessions-pipeline.searchIndexer.enabled=false',
                         '--set', 'sessions-pipeline.searchIndexer.v2.enabled=true')
        self.assertEqual([w['deployment'] for w in config(retired)['searchWorkloads']],
                         ['agent-relay-search-indexer-v2', 'agent-relay-read-api'])
        self.assertIn('indexer', config(retired)['searchPreflight'])
        self.assertIn('agent-relay-search-indexer-v2',
                      {d['metadata']['name'] for d in retired if d['kind'] == 'Deployment'})
        def writer_env(docs, name):
            deployment = next(d for d in docs if d['kind'] == 'Deployment' and d['metadata']['name'] == name)
            return {e['name']: e.get('value') for e in deployment['spec']['template']['spec']['containers'][0]['env']}
        for key in ('LOCKER_BUCKET', 'LOCKER_REGION', 'SEARCH_INDEX_OPENSEARCH_URL'):
            self.assertEqual(writer_env(docs, 'agent-relay-search-indexer')[key],
                             writer_env(retired, 'agent-relay-search-indexer-v2')[key])
        long_name = 'a' * 44
        named = render('--set', 'sessions-pipeline.searchIndexer.v2.enabled=true',
                       '--set', 'sessions-pipeline.searchIndexer.search.opensearch.eraseBothVersions=true',
                       '--set', f'sessions-pipeline.searchIndexer.fullnameOverride={long_name}')
        expected = 'a' * 32 + '-v2'
        self.assertIn(expected, [w['deployment'] for w in config(named)['searchWorkloads']])
        self.assertIn(expected, {d['metadata']['name'] for d in named if d['kind'] == 'Deployment'})
        colliding_v1 = 'a' * 32 + '-v2'
        collision = render('--set', 'sessions-pipeline.searchIndexer.v2.enabled=true',
                           '--set', 'sessions-pipeline.searchIndexer.search.opensearch.eraseBothVersions=true',
                           '--set', f'sessions-pipeline.searchIndexer.fullnameOverride={colliding_v1}')
        expected_v2 = 'a' * 31 + '-v2a'
        self.assertIn(expected_v2, [w['deployment'] for w in config(collision)['searchWorkloads']])
        self.assertEqual({colliding_v1, expected_v2},
                         {d['metadata']['name'] for d in collision if d['kind'] == 'Deployment' and
                          d['metadata']['name'].startswith('a' * 31)})

    def test_v2_only_keeps_database_guard_indexer_target(self):
        def targets(*args):
            docs = render(*args)
            cm = next(d for d in docs if d['kind'] == 'ConfigMap' and
                      d['metadata']['name'] == 'agent-relay-status')
            return json.loads(cm['data']['targets.json'])

        retired = targets('--set', 'sessions-pipeline.searchIndexer.enabled=false',
                          '--set', 'sessions-pipeline.searchIndexer.v2.enabled=true')
        indexer = [t for t in retired if t['role'] == 'search indexer runtime']
        self.assertEqual(len(indexer), 1)
        self.assertEqual(indexer[0]['secret'], 'search-indexer-runtime')
        self.assertEqual(indexer[0]['ca'], {'kind': 'configMap', 'name': 'rds-ca', 'key': 'ca.crt'})
        self.assertIn('search-indexer-owner', [t['secret'] for t in retired if t['role'] == 'HoopDb owner'])

        off = targets('--set', 'sessions-pipeline.searchIndexer.enabled=false')
        self.assertNotIn('search indexer runtime', [t['role'] for t in off])

    def test_nonmap_v2_reports_chart_validation_error(self):
        cmd = ['helm', 'template', 'agent-relay', str(CHART), '-n', 'agent-relay']
        for f in FILES:
            cmd += ['-f', str(f)]
        for extra in ([], ['--set', 'sessions-pipeline.searchIndexer.enabled=false']):
            result = subprocess.run(cmd + extra + ['--set', 'sessions-pipeline.searchIndexer.v2=true'],
                                    capture_output=True, text=True, cwd=ROOT)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('searchIndexer.v2 must be a map', result.stderr)
            self.assertNotIn('error calling dig', result.stderr)

    def test_search_off_has_no_search_rows(self):
        cfg = config(render('--set', 'sessions-pipeline.searchIndexer.enabled=false',
                            '--set', 'sessions-pipeline.sessionReadApi.enabled=false'))
        self.assertEqual(cfg['searchWorkloads'], [])
        self.assertEqual(cfg['searchPreflight'], [])

    def test_sessions_pipeline_component_off(self):
        docs = render('--set', 'components.sessionsPipeline=false')
        self.assertFalse([d for d in docs if d['kind'] == 'Deployment' and 'search-indexer' in d['metadata']['name']])
        cfg = config(docs)
        self.assertEqual(cfg['searchWorkloads'], [])
        self.assertEqual(cfg['searchPreflight'], [])

    def test_preflight_roles_match_the_rendered_test_pods(self):
        for args in [(), ('--set', 'sessions-pipeline.searchIndexer.enabled=false'),
                     ('--set', 'sessions-pipeline.searchIndexer.enabled=false', '--set', 'sessions-pipeline.searchIndexer.v2.enabled=true'),
                     ('--set', 'sessions-pipeline.searchPreflight.enabled=false'),
                     ('--set', 'sessions-pipeline.searchPreflight.helmTest=false')]:
            docs = render(*args)
            rendered = sorted(d['metadata']['labels']['app.kubernetes.io/component'] for d in docs
                              if d['kind'] == 'Pod' and d['metadata'].get('labels', {}).get('app.kubernetes.io/name') == 'search-preflight')
            self.assertEqual(sorted(config(docs)['searchPreflight']), rendered, args)
        self.assertEqual(config(render())['searchPreflight'], ['indexer', 'reader'])
        self.assertEqual(config(render('--set', 'sessions-pipeline.searchPreflight.enabled=false'))['searchPreflight'], [])

    def test_rbac_role_unchanged(self):
        docs = render('--set', 'databaseGuard.statusTest.rbac.create=true')
        role = [d for d in docs if d['kind'] == 'Role' and d['metadata']['name'] == 'agent-relay-status'][0]
        self.assertEqual(sorted((r['resources'][0], tuple(r['verbs'])) for r in role['rules']),
                         [('deployments', ('list',)), ('jobs', ('list',)), ('pods', ('list',))],
                         'still list-only on jobs, deployments and pods; never Secrets')

    def test_node_unit_tests(self):
        node = shutil.which('node')
        if not node:
            self.skipTest('node not installed')
        out = subprocess.run([node, '--test', 'ci/agent-relay/db-guard/workload-health.test.mjs'],
                             capture_output=True, text=True, cwd=ROOT)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)


if __name__ == '__main__':
    unittest.main()
