#!/usr/bin/env python3
"""Search preflight and OpenSearch URL auto-correction.

- A bare OpenSearch host (no scheme) becomes https://<host> in site.opensearchUrl,
  the sessions-pipeline indexer, the read API (standalone and as a subchart) and
  the status test; http://, a path or a query still fail with the old message.
- templates/search-preflight.yaml renders its hook Jobs (and helm test Pods) only
  for OpenSearch workloads, as each workload's own ServiceAccount and image, on
  every profile where that applies (the EKS profiles), and nothing on GKE, AKS,
  Postgres search, or with searchPreflight.enabled=false.
- The FGAC role bodies the preflight prints equal those of
  scripts/support/diagnose-install.py and the Terraform search module README.
Needs the chart dependencies built (scripts/ci/charts.sh or helm dependency build).
"""
from pathlib import Path
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
SP = ROOT / 'charts/sessions-pipeline'
AR = ROOT / 'charts/agent-relay'
RA = ROOT / 'charts/session-read-api'
SCRIPT = SP / 'files/search-preflight.mjs'
BARE = 'vpc-relay-abc123.us-west-2.es.amazonaws.com'


def helm(chart, *args, files=(), hooks=True):
    cmd = ['helm', 'template', 'ci', str(chart), '-n', 'ci']
    if not hooks:
        cmd.append('--no-hooks')
    for f in files:
        cmd += ['-f', str(f)]
    return subprocess.run(cmd + list(args), capture_output=True, text=True, cwd=ROOT)


def render(chart, *args, files=(), hooks=True):
    out = helm(chart, *args, files=files, hooks=hooks)
    if out.returncode:
        raise AssertionError(out.stderr[:2000])
    return [d for d in yaml.safe_load_all(out.stdout) if d]


def fails(chart, *args, files=()):
    out = helm(chart, *args, files=files)
    if out.returncode == 0:
        raise AssertionError('rendered, expected a failure')
    return out.stderr


def preflight(objs):
    return {f"{o['kind']}/{o['metadata']['name']}": o for o in objs
            if (o['metadata'].get('labels') or {}).get('app.kubernetes.io/name') == 'search-preflight'
            or (o['kind'] == 'ServiceAccount' and 'helm.sh/hook' in (o['metadata'].get('annotations') or {}))}


def env(container):
    return {e['name']: e.get('value') for e in container.get('env', [])}


def all_env(objs, name):
    vals = []
    for o in objs:
        spec = (o.get('spec') or {})
        pod = (spec.get('template') or {}).get('spec') or (spec if o['kind'] == 'Pod' else {})
        for c in (pod.get('containers') or []) + (pod.get('initContainers') or []):
            for e in c.get('env') or []:
                if e.get('name') == name and 'value' in e:
                    vals.append(e['value'])
    return vals


SP_INDEXER = [SP / 'ci/search-indexer-values.yaml']


class SessionsPipelineHook(unittest.TestCase):
    def test_renders_as_the_indexer(self):
        objs = render(SP, files=SP_INDEXER)
        p = preflight(objs)
        self.assertEqual(sorted(p), ['ConfigMap/ci-search-preflight',
                                     'Job/ci-search-preflight-indexer', 'Pod/ci-search-preflight-indexer-test',
                                     'ServiceAccount/agent-relay-search-indexer'])
        # The test Pod is self-contained (helm test --filter name=<pod> creates nothing else).
        tpod = p['Pod/ci-search-preflight-indexer-test']['spec']
        self.assertEqual(env(tpod['containers'][0])['PREFLIGHT_SCRIPT'], SCRIPT.read_text())
        self.assertNotIn('script', [v['name'] for v in tpod['volumes']])
        job = p['Job/ci-search-preflight-indexer']
        ann = job['metadata']['annotations']
        self.assertEqual(ann['helm.sh/hook'], 'pre-install,pre-upgrade')
        self.assertEqual(ann['agentworkforce.dev/preflight'], 'true')
        self.assertEqual(ann['helm.sh/hook-delete-policy'], 'before-hook-creation,hook-succeeded')
        pod = job['spec']['template']['spec']
        deploy = next(o for o in objs if o['kind'] == 'Deployment' and o['metadata']['name'] == 'ci-search-indexer')
        dpod = deploy['spec']['template']['spec']
        # Same ServiceAccount (so Pod Identity injects the same credentials) and image.
        self.assertEqual(pod['serviceAccountName'], dpod['serviceAccountName'])
        self.assertEqual(pod['containers'][0]['image'], dpod['containers'][0]['image'])
        self.assertFalse(pod['automountServiceAccountToken'])
        self.assertEqual(job['spec']['backoffLimit'], 0)
        e = env(pod['containers'][0])
        self.assertEqual(e['PREFLIGHT_OPENSEARCH_URL'], env(dpod['containers'][0])['SEARCH_INDEX_OPENSEARCH_URL'])
        self.assertEqual(e['PREFLIGHT_ROLE'], 'indexer')
        self.assertNotIn('PREFLIGHT_INDEX_VERSION', e)
        self.assertEqual(e['PREFLIGHT_WARN_ONLY'], 'false')
        cm = p['ConfigMap/ci-search-preflight']
        self.assertEqual(cm['data']['search-preflight.mjs'], SCRIPT.read_text())
        self.assertEqual(cm['metadata']['annotations']['helm.sh/hook-weight'], '-10')
        sa = p['ServiceAccount/agent-relay-search-indexer']
        # pre-upgrade too: the retry of a failed first install (lookup gates it on a live cluster).
        self.assertEqual(sa['metadata']['annotations']['helm.sh/hook'], 'pre-install,pre-upgrade')
        self.assertIn('hook-succeeded', sa['metadata']['annotations']['helm.sh/hook-delete-policy'])
        self.assertIn('hook-failed', sa['metadata']['annotations']['helm.sh/hook-delete-policy'])

    def test_v2_only_indexer_preflight_targets_v2_index(self):
        objs = render(SP, '--set', 'searchIndexer.enabled=false',
                      '--set', 'searchIndexer.v2.enabled=true', files=SP_INDEXER)
        p = preflight(objs)
        job = p['Job/ci-search-preflight-indexer']
        e = env(job['spec']['template']['spec']['containers'][0])
        self.assertEqual(e['PREFLIGHT_INDEX_VERSION'], '2')
        self.assertEqual(e['PREFLIGHT_INDEX_PREFIX'], 'relayhistory')
        self.assertEqual(job['spec']['template']['spec']['volumes'][1]['configMap']['name'],
                         'ci-search-preflight-v2')
        self.assertEqual(p['ConfigMap/ci-search-preflight']['data']['search-preflight.mjs'], SCRIPT.read_text())
        script = p['ConfigMap/ci-search-preflight-v2']['data']['search-preflight.mjs']
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'preflight-v2.mjs'
            path.write_text(script)
            code = (f'import {{ config, bulkProbe }} from {json.dumps(path.as_uri())}; '
                    'const c = config({PREFLIGHT_INDEX_PREFIX:"relayhistory",PREFLIGHT_INDEX_VERSION:"2"}); '
                    'console.log(JSON.stringify({index:c.index,pattern:c.pattern,bulk:bulkProbe(c,{status:"PASS"},"x")}));')
            result = subprocess.run(['node', '--input-type=module', '-e', code],
                                    capture_output=True, text=True, cwd=ROOT)
        self.assertEqual(result.returncode, 0, result.stderr)
        probe = json.loads(result.stdout)
        self.assertEqual(probe['index'], 'relayhistory-transcript-events-v2')
        self.assertEqual(probe['pattern'], 'relayhistory-transcript-events-v2')
        self.assertIn('"_index":"relayhistory-transcript-events-v2"', probe['bulk'])

    def test_hooks_are_dropped_by_no_hooks(self):
        self.assertEqual(preflight(render(SP, files=SP_INDEXER, hooks=False)), {})

    def test_opt_out_and_switches(self):
        self.assertEqual(preflight(render(SP, '--set', 'searchPreflight.enabled=false', files=SP_INDEXER)), {})
        p = preflight(render(SP, '--set', 'searchPreflight.helmTest=false', files=SP_INDEXER))
        self.assertNotIn('Pod/ci-search-preflight-indexer-test', p)
        p = preflight(render(SP, '--set', 'searchIndexer.serviceAccount.create=false', files=SP_INDEXER))
        self.assertNotIn('ServiceAccount/agent-relay-search-indexer', p)
        self.assertIn('Job/ci-search-preflight-indexer', p)
        p = preflight(render(SP, '--set', 'searchPreflight.warnOnly=true', '--set', 'searchPreflight.eksClusterName=relay-eks',
                             '--set', 'searchPreflight.indexerRoleArn=arn:aws:iam::111122223333:role/relay-indexer', files=SP_INDEXER))
        e = env(p['Job/ci-search-preflight-indexer']['spec']['template']['spec']['containers'][0])
        self.assertEqual((e['PREFLIGHT_WARN_ONLY'], e['PREFLIGHT_EKS_CLUSTER'], e['PREFLIGHT_ROLE_ARN']),
                         ('true', 'relay-eks', 'arn:aws:iam::111122223333:role/relay-indexer'))

    def test_postgres_search_renders_nothing(self):
        self.assertEqual(preflight(render(SP, '--set', 'searchIndexer.search.backend=postgres', files=SP_INDEXER)), {})
        self.assertEqual(preflight(render(SP, files=[SP / 'ci/default-values.yaml'])), {})

    def test_bare_host_is_corrected(self):
        for raw in (BARE, BARE + '/', BARE + ':443'):
            objs = render(SP, '--set', f'searchIndexer.search.opensearch.url={raw}', files=SP_INDEXER)
            want = 'https://' + raw.rstrip('/')
            self.assertEqual(set(all_env(objs, 'SEARCH_INDEX_OPENSEARCH_URL')), {want}, raw)
            self.assertEqual(set(all_env(objs, 'PREFLIGHT_OPENSEARCH_URL')), {want}, raw)

    def test_non_string_urls_are_not_converted(self):
        # true or 123 must fail the URL check, never become https://true.
        for raw in ('true', '123'):
            err = fails(SP, '--set', f'searchIndexer.search.opensearch.url={raw}', files=SP_INDEXER)
            self.assertNotIn('https://' + raw, err)

    def test_other_bad_urls_still_fail(self):
        for raw in ('http://' + BARE, 'https://' + BARE + '/_dashboards', 'https://' + BARE + '/', 'https://user@' + BARE,
                    'https://' + BARE + '?foo=bar', BARE + '?foo=bar', BARE + ':0', BARE + ':65536'):
            err = fails(SP, '--set', f'searchIndexer.search.opensearch.url={raw}', files=SP_INDEXER)
            self.assertIn('searchIndexer.search.opensearch.url must be an https endpoint with no path, credentials or query', err)


class ReadApi(unittest.TestCase):
    VALUES = {'sessionReadApi': {'enabled': True, 'serviceAccountName': 'relay-session-read',
                                 'search': {'backend': 'opensearch', 'backendId': 'opensearch-main',
                                            'opensearch': {'url': BARE, 'region': 'us-west-2', 'indexPrefix': 'relayhistory'}}}}

    def values_file(self, extra):
        f = tempfile.NamedTemporaryFile('w', suffix='.yaml', delete=False)
        yaml.safe_dump(extra, f)
        f.close()
        self.addCleanup(os.unlink, f.name)
        return f.name

    def test_reader_hook_and_corrected_url(self):
        objs = render(SP, '--set', f'searchIndexer.search.opensearch.url={BARE}/',
                      files=SP_INDEXER + [SP / 'ci/read-api-values.yaml', self.values_file(self.VALUES)])
        p = preflight(objs)
        job = p['Job/ci-search-preflight-reader']['spec']['template']['spec']
        self.assertEqual(job['serviceAccountName'], 'relay-session-read')
        self.assertEqual(env(job['containers'][0])['PREFLIGHT_ROLE'], 'reader')
        self.assertEqual(set(all_env(objs, 'SEARCH_INDEX_OPENSEARCH_URL')), {'https://' + BARE})
        v2_objs = render(SP, '--set', 'sessionReadApi.search.opensearch.indexVersion=2',
                         files=SP_INDEXER + [SP / 'ci/read-api-values.yaml', self.values_file(self.VALUES)])
        v2_reader = preflight(v2_objs)['Job/ci-search-preflight-reader']['spec']['template']['spec']
        self.assertEqual(env(v2_reader['containers'][0])['PREFLIGHT_INDEX_VERSION'], '2')
        self.assertEqual(v2_reader['volumes'][1]['configMap']['name'], 'ci-search-preflight-v2')

    def test_reader_backend_is_trimmed_like_the_read_api(self):
        vals = {'sessionReadApi': {**self.VALUES['sessionReadApi'],
                                   'search': {**self.VALUES['sessionReadApi']['search'], 'backend': ' opensearch '}}}
        p = preflight(render(SP, files=SP_INDEXER + [SP / 'ci/read-api-values.yaml', self.values_file(vals)]))
        self.assertIn('Job/ci-search-preflight-reader', p)

    def test_site_corrects_a_mixed_case_reader_host(self):
        files = [AR / 'values-eks.yaml', AR / 'values-eks-native.yaml', ROOT / 'examples/aws/values.yaml']
        objs = render(AR, '--set', 'site.opensearchUrl=', '--set', 'sessions-pipeline.sessionReadApi.search.opensearch.url=Search.Example.com',
                      '--set', 'sessions-pipeline.searchIndexer.search.opensearch.url=search.example.com',
                      '--set', 'sessions-pipeline.sessionReadApi.search.opensearch.region=us-east-1',
                      '--set', 'sessions-pipeline.searchIndexer.search.opensearch.region=us-east-1', files=files)
        self.assertEqual(set(all_env(objs, 'SEARCH_INDEX_OPENSEARCH_URL')), {'https://Search.Example.com', 'https://search.example.com'})

    def test_reader_runs_its_own_probe_runtime(self):
        vals = {'sessionReadApi': {**self.VALUES['sessionReadApi'], 'probeRuntime': 'node'}}
        p = preflight(render(SP, files=SP_INDEXER + [SP / 'ci/read-api-values.yaml', self.values_file(vals)]))
        self.assertEqual(p['Job/ci-search-preflight-reader']['spec']['template']['spec']['containers'][0]['command'],
                         ['node', '/preflight/search-preflight.mjs'])
        self.assertIn('exec node /tmp/search-preflight.mjs', p['Pod/ci-search-preflight-reader-test']['spec']['containers'][0]['command'][2])
        self.assertEqual(p['Job/ci-search-preflight-indexer']['spec']['template']['spec']['containers'][0]['command'],
                         ['bun', '/preflight/search-preflight.mjs'])

    def test_standalone_read_api_chart(self):
        base = yaml.safe_load((SP / 'ci/read-api-values.yaml').read_text())['sessionReadApi']
        base = {**base, **self.VALUES['sessionReadApi']}
        base.pop('enabled', None)
        objs = render(RA, files=[self.values_file(base)])
        self.assertEqual(all_env(objs, 'SEARCH_INDEX_OPENSEARCH_URL'), ['https://' + BARE])
        # The read API's own https check is case-insensitive; so is the bare-host rule.
        base['search']['opensearch']['url'] = 'VPC-Relay.us-west-2.es.amazonaws.com'
        self.assertEqual(all_env(render(RA, files=[self.values_file(base)]), 'SEARCH_INDEX_OPENSEARCH_URL'),
                         ['https://VPC-Relay.us-west-2.es.amazonaws.com'])
        for raw in (True, 123, BARE + ':65536'):
            base['search']['opensearch']['url'] = raw
            self.assertIn('search.opensearch.url must be a base https origin', fails(RA, files=[self.values_file(base)]))
        base['search']['opensearch']['url'] = 'http://' + BARE
        err = fails(RA, files=[self.values_file(base)])
        self.assertIn('search.opensearch.url must be a base https origin', err)


class Profiles(unittest.TestCase):
    """On for every shipped profile whose search is OpenSearch (EKS); off for GKE and AKS."""

    @classmethod
    def setUpClass(cls):
        cls.aks_site = tempfile.NamedTemporaryFile(suffix='.yaml', delete=False).name
        subprocess.run(['ci/agent-relay/aks-native-site-values.sh', cls.aks_site], cwd=ROOT, check=True)

    @classmethod
    def tearDownClass(cls):
        os.unlink(cls.aks_site)

    def layers(self):
        e = [AR / 'values-eks.yaml']
        return {
            'eks short form (values-eks-native.yaml)': (e + [AR / 'values-eks-native.yaml', ROOT / 'examples/aws/values.yaml'], {'indexer', 'reader'}),
            'eks rds native (values-eks-rds-native.yaml)': (e + [AR / 'values-eks-rds-native.yaml', ROOT / 'ci/agent-relay/eks-rds-native-site-values.yaml'], {'indexer', 'reader'}),
            'gcp (values-gcp.yaml)': ([AR / 'values-gcp.yaml'], set()),
            'gcp native (values-gcp-native.yaml)': ([AR / 'values-gcp.yaml', AR / 'values-gcp-native.yaml', AR / 'ci/gcp-native-values.yaml'], set()),
            'aks (docs/azure-install)': (e + [self.aks_site, AR / 'ci/aks-native-values.yaml'], set()),
        }

    def test_each_profile_on_and_off(self):
        for label, (files, roles) in self.layers().items():
            with self.subTest(label):
                p = preflight(render(AR, files=files))
                got = {k.rsplit('-', 1)[-1] for k in p if k.startswith('Job/')}
                self.assertEqual(got, roles)
                for k, o in p.items():
                    if k.startswith('Job/'):
                        self.assertEqual(o['metadata']['annotations']['agentworkforce.dev/preflight'], 'true')
                if roles:
                    off = preflight(render(AR, '--set', 'sessions-pipeline.searchPreflight.enabled=false', files=files))
                    self.assertEqual(off, {})

    def test_every_profile_that_enables_opensearch_is_covered(self):
        covered = {'values-eks.yaml', 'values-eks-native.yaml', 'values-eks-rds-native.yaml', 'values-gcp.yaml', 'values-gcp-native.yaml'}
        for f in sorted(AR.glob('values-*.yaml')):
            v = yaml.safe_load(f.read_text()) or {}
            sp = v.get('sessions-pipeline') or {}
            os_search = any(((sp.get(k) or {}).get('search') or {}).get('backend') == 'opensearch' for k in ('searchIndexer', 'sessionReadApi'))
            if os_search:
                self.assertIn(f.name, covered, f'{f.name} sets OpenSearch search: add it to Profiles.layers')

    def test_site_bare_host_is_corrected_everywhere(self):
        files = [AR / 'values-eks.yaml', AR / 'values-eks-native.yaml', ROOT / 'examples/aws/values.yaml']
        objs = render(AR, '--set', f'site.opensearchUrl={BARE}', files=files)
        self.assertEqual(set(all_env(objs, 'SEARCH_INDEX_OPENSEARCH_URL')), {'https://' + BARE})
        self.assertEqual(set(all_env(objs, 'PREFLIGHT_OPENSEARCH_URL')), {'https://' + BARE})
        status = [o for o in objs if o['kind'] == 'Pod' and o['metadata']['name'] == 'ci-status']
        self.assertEqual(len(status), 1, 'the agent-relay status test Pod renders in this profile')
        cfg = json.loads(env(status[0]['spec']['containers'][0])['STATUS_CONFIG'])
        self.assertEqual(cfg['search'], ['https://' + BARE])

    def test_site_http_still_fails(self):
        files = [AR / 'values-eks.yaml', AR / 'values-eks-native.yaml', ROOT / 'examples/aws/values.yaml']
        out = helm(AR, '--set', f'site.opensearchUrl=http://{BARE}', files=files)
        self.assertNotEqual(out.returncode, 0)
        self.assertIn('must be a base HTTPS origin', out.stderr)
        out = helm(AR, '--set', f'site.opensearchUrl=https://{BARE}/x', files=files)
        self.assertNotEqual(out.returncode, 0)
        self.assertIn('must be a base HTTPS origin', out.stderr)
        out = helm(AR, '--set', f'site.opensearchUrl={BARE}:65536', files=files)
        self.assertNotEqual(out.returncode, 0)
        self.assertIn('must be a base HTTPS origin', out.stderr)


class AgreesWithDiagnose(unittest.TestCase):
    """The laptop diagnostic and the in-cluster hook print the same role bodies."""

    def test_role_bodies(self):
        node = subprocess.run(['node', '--input-type=module', '-e',
                               f'import * as p from {json.dumps(str(SCRIPT))};'
                               'console.log(JSON.stringify([p.indexerRoleBody("relayhistory"), p.readerRoleBody("relayhistory")]))'],
                              capture_output=True, text=True, check=True)
        indexer, reader = json.loads(node.stdout)
        sys.path.insert(0, str(ROOT / 'scripts/support'))
        import importlib.util
        spec = importlib.util.spec_from_file_location('diagnose', ROOT / 'scripts/support/diagnose-install.py')
        diag = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(diag)
        _, _, action = diag.classify_opensearch(
            {'kind': 'http', 'status': 403, 'body': 'security_exception no permissions for [x]'},
            {'url': 'https://' + BARE, 'sa': 'sa', 'prefix': 'relayhistory'}, 'arn:aws:iam::111122223333:role/r')
        m = re.search(r'roles/relayhistory_indexer (\{.*?\})  and', action)
        self.assertEqual(json.loads(m.group(1)), indexer)
        readme = (ROOT / 'terraform/modules/aws/search/README.md').read_text()
        m = re.search(r"roles/relayhistory_indexer \\\n\s+-d '(.*?)'\n", readme)
        self.assertEqual(json.loads(m.group(1).replace("'\"$INDEX_PATTERN\"'", 'relayhistory-*')), indexer)
        m = re.search(r"roles/relayhistory_reader \\\n\s+-d '(.*?)'\n", readme)
        self.assertEqual(json.loads(m.group(1).replace("'\"$INDEX_PATTERN\"'", 'relayhistory-*')), reader)


if __name__ == '__main__':
    unittest.main()
