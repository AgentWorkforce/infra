#!/usr/bin/env python3
"""databaseGuard.repair (charts/agent-relay/templates/db-repair.yaml) renders.

- Off (the default) renders no repair object, no Role, and the same HoopDb
  layout as today.
- On: the repair hook runs before the db-guard check (hook weights), its Role
  names exactly the release's database Secrets (get, patch; no list, create or
  delete), the master Secret is get-only, the activation is an ordinary Job
  (never a hook, so helm upgrade --wait cannot wait on it) named per revision.
- On, the HoopDb layout values configure-rds.sh writes are filled when unset,
  an explicit value wins, and the legacy master-owner layout, a non-rds
  databaseMode and an externalSecrets-managed Secret are refused.
- databaseGuard.repair.reownMasterObjects is off by default, reaches the
  hook's config only as a boolean, and changes no rendered object or RBAC.
- The pure helpers pass their node unit tests (ci/agent-relay/db-repair).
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
SECRETS = ['agent-relay-ingest-edge-runtime', 'agent-relay-read-api', 'agent-relay-secrets',
           'search-indexer-owner', 'search-indexer-runtime']
ON = ['--set', 'databaseGuard.repair.enabled=true']


def helm(*args, values=None):
    cmd = ['helm', 'template', 'agent-relay', str(CHART), '-n', 'agent-relay']
    for f in FILES:
        cmd += ['-f', str(f)]
    if values is not None:
        cmd += ['-f', '-']
    cmd += list(args)
    return subprocess.run(cmd, input=yaml.safe_dump(values) if values is not None else None,
                          capture_output=True, text=True, cwd=ROOT)


def render(*args, values=None):
    out = helm(*args, values=values)
    if out.returncode:
        raise AssertionError(out.stderr)
    return [d for d in yaml.safe_load_all(out.stdout) if d]


def find(docs, kind, name):
    hits = [d for d in docs if d['kind'] == kind and d['metadata']['name'] == name]
    return hits[0] if hits else None


def env(job, var):
    for c in job['spec']['template']['spec']['containers']:
        for e in c.get('env', []):
            if e['name'] == var:
                return e.get('value')
    return None


def migrate_job(docs):
    return next(d for d in docs if d['kind'] == 'Job' and 'worker-migrate' in d['metadata']['name'])


def bootstrap_job(docs):
    return next(d for d in docs if d['kind'] == 'Job' and 'search-indexer-bootstrap' in d['metadata']['name'])


class Off(unittest.TestCase):
    def test_nothing_renders(self):
        docs = render()
        names = [d['metadata']['name'] for d in docs]
        self.assertFalse([n for n in names if 'db-repair' in n or 'db-activate' in n])
        self.assertFalse([d for d in docs if d['kind'] in ('Role', 'RoleBinding')])
        self.assertEqual(env(migrate_job(docs), 'HOOPDB_RDS_LAYOUT'), 'separate-database')

    def test_guard_message_names_the_flag(self):
        guard = find(render(), 'Job', 'agent-relay-db-guard')
        self.assertIn('--set databaseGuard.repair.enabled=true', env(guard, 'DB_GUARD_POINTER'))

    def test_pg16_refusal_scope(self):
        """The hook refuses PostgreSQL < 16 only where it is needed: never for
        an existing legacy (master-owner) or HoopDb-less install."""
        guard = lambda *a: env(find(render(*a), 'Job', 'agent-relay-db-guard'), 'DB_GUARD_REQUIRE_PG16')
        self.assertEqual(guard(), 'hoopdb')   # the example: dedicated hoopdb_owner layout
        self.assertEqual(guard('--set', 'sessions-pipeline.worker.migrations.rdsLayout=master-owner'), '')
        self.assertEqual(guard('--set', 'components.sessionsPipeline=false'), '')
        self.assertEqual(guard(*ON), 'all')

    def test_status_test_mounts_rds_ca(self):
        """With the chart-managed RDS CA, only the pre-install hook carries its
        own copy of the bundle (rds-ca does not exist yet); helm test runs after
        the install and mounts rds-ca, keeping the release record small."""
        docs = render('--set', 'global.rdsCa.bundle=global')
        self.assertIn('rds-ca.crt', find(docs, 'ConfigMap', 'agent-relay-db-guard')['data'])
        self.assertNotIn('rds-ca.crt', find(docs, 'ConfigMap', 'agent-relay-status')['data'])
        vols = find(docs, 'Pod', 'agent-relay-status')['spec']['volumes']
        self.assertIn('rds-ca', [v.get('configMap', {}).get('name') for v in vols if v['name'].startswith('ca-')])

    def test_not_a_bool(self):
        out = helm('--set-string', 'databaseGuard.repair.enabled=yes')
        self.assertNotEqual(out.returncode, 0)
        self.assertIn('databaseGuard.repair.enabled must be true or false', out.stderr)


class On(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.docs = render(*ON)

    def hook(self, d):
        return d['metadata'].get('annotations', {})

    def test_repair_hook_runs_before_the_guard(self):
        job = find(self.docs, 'Job', 'agent-relay-db-repair')
        guard = find(self.docs, 'Job', 'agent-relay-db-guard')
        self.assertEqual(self.hook(job)['helm.sh/hook'], 'pre-install,pre-upgrade')
        self.assertLess(int(self.hook(job)['helm.sh/hook-weight']), int(self.hook(guard)['helm.sh/hook-weight']))
        self.assertLess(int(self.hook(job)['helm.sh/hook-weight']),
                        int(self.hook(find(self.docs, 'ConfigMap', 'agent-relay-db-guard'))['helm.sh/hook-weight']))
        for kind in ('ServiceAccount', 'Role', 'RoleBinding', 'ConfigMap'):
            a = self.hook(find(self.docs, kind, 'agent-relay-db-repair'))
            self.assertEqual(a['helm.sh/hook'], 'pre-install,pre-upgrade', kind)
            self.assertLess(int(a['helm.sh/hook-weight']), int(self.hook(job)['helm.sh/hook-weight']), kind)
            self.assertIn('hook-succeeded', a['helm.sh/hook-delete-policy'], kind)
        spec = job['spec']['template']['spec']
        self.assertEqual(spec['serviceAccountName'], 'agent-relay-db-repair')
        self.assertEqual(spec['initContainers'][0]['image'],
                         'ghcr.io/agentworkforce/sessions-pipeline@sha256:10848c5ea79c560da22de3a1b381310946f3ac98c8b2c302c54dbe14684c68c8')
        self.assertEqual(spec['containers'][0]['command'], ['node', '/opt/relaycast/db-repair/repair.mjs'])
        # The Secrets are read through the API, never mounted.
        self.assertFalse([v for v in spec['volumes'] if 'secret' in v and v['name'].startswith('secret-')])

    def test_role_names_exact_secrets(self):
        rules = find(self.docs, 'Role', 'agent-relay-db-repair')['rules']
        secret_rules = [r for r in rules if 'secrets' in r['resources']]
        self.assertEqual(len(secret_rules), 1)
        self.assertEqual(sorted(secret_rules[0]['resourceNames']), SECRETS)
        self.assertEqual(sorted(secret_rules[0]['verbs']), ['get', 'patch'])
        for r in rules:
            if 'secrets' not in r['resources']:
                self.assertNotIn('secrets', r['resources'])

    def test_no_unrestricted_write(self):
        """Every patch or delete names its objects: never every Deployment or Job
        in the namespace. Under helm template (no cluster, lookup empty) the
        repair Role has no Deployment patch at all; the activation Role may
        patch only the read API and ingest edge."""
        for name in ('agent-relay-db-repair', 'agent-relay-db-activate'):
            for r in find(self.docs, 'Role', name)['rules']:
                if set(r['verbs']) & {'patch', 'delete', 'update', 'create'}:
                    self.assertTrue(r.get('resourceNames'), f'{name}: {r}')
        act = [r for r in find(self.docs, 'Role', 'agent-relay-db-activate')['rules'] if 'deployments' in r['resources'] and 'patch' in r['verbs']]
        self.assertEqual(act[0]['resourceNames'], ['agent-relay-read-api', 'agent-relay-ingest-edge'])
        rep = [r for r in find(self.docs, 'Role', 'agent-relay-db-repair')['rules'] if 'deployments' in r['resources']]
        self.assertEqual(rep, [{'apiGroups': ['apps'], 'resources': ['deployments'], 'verbs': ['list']}])

    def test_pull_secrets_and_registry(self):
        docs = render(*ON, '--set', 'sessions-pipeline.worker.imagePullSecrets[0].name=services-pull',
                      '--set', 'databaseGuard.repair.imagePullSecrets[0].name=extra-pull',
                      '--set', 'sessions-pipeline.worker.image.repository=agentworkforce/96bulls-services',
                      '--set', 'global.imageRegistry=registry.example.net')
        spec = find(docs, 'Job', 'agent-relay-db-repair')['spec']['template']['spec']
        self.assertEqual([s['name'] for s in spec['imagePullSecrets']], ['services-pull', 'extra-pull'])
        self.assertTrue(spec['initContainers'][0]['image'].startswith('registry.example.net/agentworkforce/96bulls-services@sha256:'))
        act = find(docs, 'Job', 'agent-relay-db-activate-r1')['spec']['template']['spec']
        self.assertEqual([s['name'] for s in act['imagePullSecrets']], ['services-pull', 'extra-pull'])

    def test_master_secret_is_get_only(self):
        docs = render(*ON, '--set', 'databaseGuard.repair.masterSecret.name=rds-master')
        rules = find(docs, 'Role', 'agent-relay-db-repair')['rules']
        master = [r for r in rules if r.get('resourceNames') == ['rds-master']]
        self.assertEqual(len(master), 1)
        self.assertEqual(master[0]['verbs'], ['get'])

    def test_activation_is_an_ordinary_job(self):
        job = find(self.docs, 'Job', 'agent-relay-db-activate-r1')
        self.assertIsNotNone(job)
        self.assertNotIn('helm.sh/hook', job['metadata'].get('annotations', {}) or {})
        for kind in ('ServiceAccount', 'Role', 'RoleBinding', 'ConfigMap'):
            d = find(self.docs, kind, 'agent-relay-db-activate')
            self.assertNotIn('helm.sh/hook', d['metadata'].get('annotations', {}) or {}, kind)
        rules = find(self.docs, 'Role', 'agent-relay-db-activate')['rules']
        # Only this revision's Helm release record (it names the exact migrate Job).
        self.assertEqual([r for r in rules if 'secrets' in r['resources']],
                         [{'apiGroups': [''], 'resources': ['secrets'], 'resourceNames': ['sh.helm.release.v1.agent-relay.v1'], 'verbs': ['get']}])
        envs = {e['name']: e for e in job['spec']['template']['spec']['containers'][0]['env']}
        self.assertEqual(envs['HOOPDB_OWNER_URL']['valueFrom']['secretKeyRef'],
                         {'name': 'agent-relay-secrets', 'key': 'HOOPDB_MIGRATION_URL'})
        self.assertEqual(envs['READ_API_LOGIN']['valueFrom']['secretKeyRef']['name'], 'agent-relay-read-api')
        docs = render(*ON, '--set', 'databaseGuard.repair.activate.enabled=false')
        self.assertFalse([d for d in docs if 'db-activate' in d['metadata']['name']])

    def test_revision_names_the_activation(self):
        out = subprocess.run(['helm', 'template', 'agent-relay', str(CHART), '-n', 'agent-relay', '--is-upgrade']
                             + sum([['-f', str(f)] for f in FILES], []) + ON, capture_output=True, text=True, cwd=ROOT)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn('agent-relay-db-activate-r', out.stdout)

    def test_scripts_are_in_the_configmap(self):
        data = find(self.docs, 'ConfigMap', 'agent-relay-db-repair')['data']
        for f in ('repair.mjs', 'activate.mjs', 'common.mjs', 'shape.mjs', 'reown.mjs', 'lib.mjs', 'targets.json', 'config.json'):
            self.assertIn(f, data)

    def test_reown_off_by_default(self):
        cfg = json.loads(find(self.docs, 'ConfigMap', 'agent-relay-db-repair')['data']['config.json'])
        self.assertIs(cfg['reownMasterObjects'], False)

    def test_reown_on(self):
        docs = render(*ON, '--set', 'databaseGuard.repair.reownMasterObjects=true')
        cfg = json.loads(find(docs, 'ConfigMap', 'agent-relay-db-repair')['data']['config.json'])
        self.assertIs(cfg['reownMasterObjects'], True)
        # Nothing else changes: the same objects, the same RBAC (every Role and
        # RoleBinding, the activation's included).
        rbac = lambda ds: sorted((d['kind'], d['metadata']['name'], json.dumps(d.get('rules', d.get('subjects')), sort_keys=True),
                                  json.dumps(d.get('roleRef'), sort_keys=True)) for d in ds if d['kind'] in ('Role', 'RoleBinding', 'ClusterRole', 'ClusterRoleBinding'))
        self.assertEqual(rbac(docs), rbac(self.docs))
        self.assertTrue(rbac(docs))
        self.assertEqual(sorted((d['kind'], d['metadata']['name']) for d in docs),
                         sorted((d['kind'], d['metadata']['name']) for d in self.docs))

    def test_digest_narrative_login(self):
        # bulls96_digest_narrative is NOLOGIN on a fresh HoopDb unless the narrative writer
        # is on: the opt-in, or a model on a running session-read-api (a leftover model
        # with the read API off deploys no writer).
        cfg = lambda *extra: json.loads(find(render(*ON, *extra), 'ConfigMap', 'agent-relay-db-repair')['data']['config.json'])
        self.assertIs(cfg()['digestNarrativeLogin'], False)
        self.assertIs(cfg('--set', 'databaseGuard.repair.digestNarrativeLogin=true')['digestNarrativeLogin'], True)
        model = ('--set', 'sessions-pipeline.sessionReadApi.digest.enabled=true',
                 '--set', 'sessions-pipeline.sessionReadApi.digest.narrative.model=gpt-test',
                 '--set', 'sessions-pipeline.sessionReadApi.digest.narrative.apiKey.existingSecret=digest-model',
                 '--set', 'sessions-pipeline.sessionReadApi.digest.narrative.apiKey.key=OPENAI_API_KEY',
                 '--set', 'sessions-pipeline.sessionReadApi.digest.narrative.writerDatabaseUrl.existingSecret=digest-writer',
                 '--set', 'sessions-pipeline.sessionReadApi.digest.narrative.writerDatabaseUrl.key=READ_API_DIGEST_NARRATIVE_DB_URL')
        self.assertIs(cfg(*model, '--set', 'sessions-pipeline.sessionReadApi.enabled=false')['digestNarrativeLogin'], False)
        self.assertIs(cfg(*model, '--set', 'sessions-pipeline.sessionReadApi.enabled=true')['digestNarrativeLogin'], True)

    def test_reown_not_a_bool(self):
        # Checked whether or not the repair is on.
        for extra in (ON, []):
            out = helm(*extra, '--set-string', 'databaseGuard.repair.reownMasterObjects=yes')
            self.assertNotEqual(out.returncode, 0)
            self.assertIn('databaseGuard.repair.reownMasterObjects must be true or false', out.stderr)

    def test_no_hooks_render(self):
        out = helm(*ON, '--no-hooks')
        self.assertEqual(out.returncode, 0, out.stderr)
        docs = [d for d in yaml.safe_load_all(out.stdout) if d]
        self.assertIsNone(find(docs, 'Job', 'agent-relay-db-repair'))
        self.assertIsNotNone(find(docs, 'Job', 'agent-relay-db-activate-r1'))


class Layout(unittest.TestCase):
    """The values configure-rds.sh writes (rds-setup.sh write_layout_values)."""
    BARE = {'sessions-pipeline': {'worker': {'migrations': {'rdsLayout': '', 'hoopdb': {'existingSecret': '', 'key': ''}}},
                                  'searchIndexer': {'bootstrap': {'existingSecret': ''}}}}

    def test_filled_when_unset(self):
        docs = render(*ON, values=self.BARE)
        job = migrate_job(docs)
        self.assertEqual(env(job, 'HOOPDB_RDS_LAYOUT'), 'separate-database')
        envs = {e['name']: e for e in job['spec']['template']['spec']['containers'][0]['env']}
        refs = [e['valueFrom']['secretKeyRef'] for e in envs.values() if e.get('valueFrom', {}).get('secretKeyRef')]
        self.assertIn({'name': 'agent-relay-secrets', 'key': 'HOOPDB_MIGRATION_URL'}, [{'name': r['name'], 'key': r['key']} for r in refs])
        boot = yaml.safe_dump(bootstrap_job(docs))
        self.assertIn('search-indexer-owner', boot)

    def test_unset_without_repair_stays_unset(self):
        out = helm(values=self.BARE)
        # Without the flag nothing is filled: the subchart's own rule refuses
        # the unset bootstrap Secret, exactly as before this change.
        self.assertNotEqual(out.returncode, 0)
        self.assertIn('searchIndexer.bootstrap.existingSecret requires the owner-connection secret', out.stderr)
        bare = {'sessions-pipeline': {'worker': {'migrations': {'rdsLayout': ''}}}}
        docs = render(values=bare)
        self.assertIsNone(env(migrate_job(docs), 'HOOPDB_RDS_LAYOUT'))

    def test_explicit_value_wins(self):
        docs = render(*ON, '--set', 'sessions-pipeline.searchIndexer.bootstrap.existingSecret=my-owner')
        self.assertIn('my-owner', yaml.safe_dump(bootstrap_job(docs)))

    def test_master_owner_refused(self):
        out = helm(*ON, '--set', 'sessions-pipeline.worker.migrations.rdsLayout=master-owner')
        self.assertNotEqual(out.returncode, 0)
        self.assertIn('never the legacy master-owner layout', out.stderr)

    def test_non_rds_mode_refused(self):
        out = helm(*ON, '--set', 'sessions-pipeline.worker.migrations.databaseMode=selfhosted')
        self.assertNotEqual(out.returncode, 0)
        self.assertIn('databaseMode is "selfhosted"', out.stderr)

    def test_guard_off_refused(self):
        out = helm(*ON, '--set', 'databaseGuard.enabled=false')
        self.assertNotEqual(out.returncode, 0)
        self.assertIn('needs databaseGuard.enabled=true', out.stderr)

    def test_external_secret_refused(self):
        out = helm(*ON, values={'externalSecrets': {'enabled': True, 'secretStoreRef': {'name': 's', 'kind': 'ClusterSecretStore'},
                                                    'secrets': {'agent-relay-read-api': {'data': {'RELAYHISTORY_READ_API_SECRET': 'k'}}}}})
        self.assertNotEqual(out.returncode, 0)
        self.assertIn('cannot write Secret agent-relay-read-api', out.stderr)


class Helpers(unittest.TestCase):
    def test_node_unit_tests(self):
        node = shutil.which('node')
        if not node:
            self.skipTest('node is not installed')
        out = subprocess.run([node, '--test', 'ci/agent-relay/db-repair/shape.test.mjs', 'ci/agent-relay/db-repair/jobs.test.mjs',
                              'ci/agent-relay/db-repair/reown.test.mjs', 'ci/agent-relay/db-repair/digest-narrative.test.mjs'], capture_output=True, text=True, cwd=ROOT)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)


if __name__ == '__main__':
    unittest.main()
