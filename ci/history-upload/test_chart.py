"""Direct-upload authority is API-only and strictly opt-in."""
from pathlib import Path
import hashlib
import json
import shutil
import subprocess
import tempfile
import unittest
import yaml

ROOT = Path(__file__).resolve().parents[2]
UPLOAD = dict(mode="allowlist", allowlist=["test_user"], bucket="test-relay-sessions", region="us-west-2",
              roleArn="arn:aws:iam::111111111111:role/desktop-upload",
              kmsKeyArn="arn:aws:kms:us-west-2:111111111111:key/00000000-0000-4000-8000-000000000000",
              witness=dict(existingSecret="test-upload-witness", key="key"))

class HistoryUpload(unittest.TestCase):
    def render(self, upload=None, extra=None, failure=None, chart=None, upgrade=False):
        v = yaml.safe_load((ROOT / 'charts/relay-control/ci/default-values.yaml').read_text())
        if upload is not None:
            v['historyUpload'] = upload
        if extra:
            v.update(extra)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'values.yaml'
            path.write_text(yaml.safe_dump(v))
            p = subprocess.run(['helm', 'template', 'test', str(chart or ROOT / 'charts/relay-control'), '-f', str(path), *(['--is-upgrade'] if upgrade else [])], text=True, capture_output=True)
        if failure:
            self.assertNotEqual(p.returncode, 0)
            self.assertIn(failure, p.stderr)
            return []
        self.assertEqual(p.returncode, 0, p.stderr)
        return [d for d in yaml.safe_load_all(p.stdout) if d]

    def test_frozen_contract_vector_pin(self):
        data=(ROOT/'ci/history-upload/relay-upload-inbox-v1.vectors.json').read_bytes()
        self.assertEqual(hashlib.sha256(data).hexdigest(), '54438c939e85b11d255e25f80c0257994c54d5de5f8cf73adf9450aba94723c3')

    def test_compatible_contract_vector_is_presigned_without_kms(self):
        vector=json.loads((ROOT/'ci/history-upload/relay-upload-inbox-v1.vectors.json').read_text())['credentials']['presignedSelfhost']
        self.assertEqual(vector['kind'],'presigned')
        self.assertIsNone(vector['kmsKeyId'])
        self.assertEqual(vector['endpoint'],'https://objects.example.test:9000/relayhistory')
        self.assertNotIn('credentials',vector)
        self.assertTrue(vector['urls'][0]['url'].startswith(vector['endpoint']+'/'))

    def test_default_off_has_no_upload_secret(self):
        pod = next(d for d in self.render() if d['kind'] == 'Deployment')['spec']['template']['spec']
        env = {v['name']: v for v in pod['containers'][0]['env']}
        self.assertFalse(any(e.startswith('SELFHOST_HISTORY_UPLOAD_') for e in env))
        self.assertFalse(any('WITNESS' in e for e in env))
        self.assertFalse(any(v['name'] == 'history-upload' for v in pod['volumes']))

    def test_witness_is_file_mounted_only_in_api(self):
        docs = self.render(UPLOAD)
        pod = next(d for d in docs if d['kind'] == 'Deployment')['spec']['template']['spec']
        api = pod['containers'][0]
        env = {v['name']: v for v in api['env']}
        self.assertEqual(env['SELFHOST_HISTORY_UPLOAD_MAX_OBJECT_BYTES']['value'], '2097152')
        self.assertEqual(env['SELFHOST_HISTORY_UPLOAD_WITNESS_KEY_FILE']['value'], '/var/run/agent-relay/history-upload/witness')
        self.assertEqual(next(v for v in pod['volumes'] if v['name'] == 'history-upload')['secret'], dict(secretName='test-upload-witness', defaultMode=288, items=[dict(key='key', path='witness')]))
        job = next(d for d in docs if d['kind'] == 'Job')['spec']['template']['spec']
        self.assertFalse(any(v['name'] == 'history-upload' for v in job['volumes']))
        self.assertFalse(any(e['name'].startswith('SELFHOST_HISTORY_UPLOAD_') for c in job['containers'] for e in c.get('env', [])))

    def test_missing_inputs_refuse(self):
        for field, value in [('allowlist', []), ('bucket', ''), ('roleArn', ''), ('kmsKeyArn', ''), ('witness', dict(existingSecret='', key='key'))]:
            with self.subTest(field=field):
                self.render({**UPLOAD, field: value}, failure='historyUpload')

    def test_extra_env_cannot_override_guard_or_leak_witness(self):
        for name in ['SELFHOST_HISTORY_UPLOAD_DIRECT', 'SELFHOST_HISTORY_UPLOAD_WITNESS_KEY', 'SELFHOST_HISTORY_UPLOAD_WITNESS_KEY_FILE']:
            self.render(extra=dict(extraEnv=[dict(name=name, value='unsafe')]), failure='managed by historyUpload')

class OrgFenceAuthority(unittest.TestCase):
    render = HistoryUpload.render

    def values(self, **changes):
        rearm = dict(namespace='pipeline-test', cronJob='test-rearm-sweeper',
                     imageDigests=['sha256:' + 'a' * 64], gitShas=[],
                     ledgerBucket='', maxAgeSeconds=1800)
        return {**UPLOAD, 'orgFenceAuthority': dict(mode='on', rearm={**rearm, **changes})}

    def test_authority_is_opt_in_and_api_only(self):
        docs = self.render(self.values(gitShas=['b' * 40], ledgerBucket='test-ledger'))
        pod = next(d for d in docs if d['kind'] == 'Deployment')['spec']['template']['spec']
        env = {e['name']: e['value'] for e in pod['containers'][0]['env'] if 'value' in e}
        expected = dict(ORG_FENCE_AUTHORITY='on', REARM_NAMESPACE='pipeline-test',
                        REARM_CRONJOB='test-rearm-sweeper', REARM_IMAGE_DIGESTS='sha256:' + 'a' * 64,
                        REARM_GIT_SHAS='b' * 40, REARM_LEDGER_BUCKET='test-ledger', REARM_MAX_AGE_SECONDS='1800')
        for name, value in expected.items():
            self.assertEqual(env['SELFHOST_HISTORY_UPLOAD_' + name], value)
        job = next(d for d in docs if d['kind'] == 'Job')['spec']['template']
        base = next(d for d in self.render(UPLOAD) if d['kind'] == 'Job')['spec']['template']
        self.assertEqual(job, base)
        off = self.render(UPLOAD)
        names = [e['name'] for d in off if d['kind'] == 'Deployment'
                 for e in d['spec']['template']['spec']['containers'][0]['env']]
        self.assertNotIn('SELFHOST_HISTORY_UPLOAD_ORG_FENCE_AUTHORITY', names)
        self.assertFalse(any(n.startswith('SELFHOST_HISTORY_UPLOAD_REARM_') for n in names))

    def test_old_reused_defaults_keep_authority_off(self):
        with tempfile.TemporaryDirectory() as tmp:
            chart = Path(tmp) / 'relay-control'
            shutil.copytree(ROOT / 'charts/relay-control', chart)
            values_path = chart / 'values.yaml'
            values = yaml.safe_load(values_path.read_text())
            values['historyUpload'].pop('orgFenceAuthority')
            values_path.write_text(yaml.safe_dump(values))
            for upload in (None, UPLOAD):
                with self.subTest(direct_uploads=upload is not None):
                    self.assertEqual(self.render(upload, chart=chart, upgrade=True), self.render(upload, upgrade=True))
            for invalid in (False, 0, '', []):
                with self.subTest(invalid=invalid):
                    self.render({**UPLOAD, 'orgFenceAuthority': invalid}, chart=chart,
                                failure='orgFenceAuthority must be an object')

    def test_kubernetes_sweeper_names(self):
        self.render(self.values(namespace='a' * 63, cronJob='a' * 52))
        self.render(self.values(namespace='a', cronJob='a.b'))
        for changes in [dict(namespace='pipeline.test'), dict(namespace='a' * 64),
                        dict(namespace='-pipeline'), dict(cronJob='a' * 53),
                        dict(cronJob='a..b'), dict(cronJob='a.-b'), dict(cronJob='sweeper-')]:
            with self.subTest(changes=changes):
                self.render(self.values(**changes), failure='historyUpload.orgFenceAuthority.rearm')

    def test_git_only_revision_and_age_boundaries(self):
        for age in (60, 1800):
            docs = self.render(self.values(imageDigests=[], gitShas=['b' * 40], maxAgeSeconds=age))
            env = {e['name']: e.get('value') for d in docs if d['kind'] == 'Deployment'
                   for e in d['spec']['template']['spec']['containers'][0]['env']}
            self.assertEqual(env['SELFHOST_HISTORY_UPLOAD_REARM_IMAGE_DIGESTS'], '')
            self.assertEqual(env['SELFHOST_HISTORY_UPLOAD_REARM_MAX_AGE_SECONDS'], str(age))

    def test_incomplete_or_malformed_expectations_refuse(self):
        cases = [dict(namespace=''), dict(namespace='bad namespace'), dict(cronJob=''),
                 dict(imageDigests=[], gitShas=[]), dict(imageDigests='sha256:' + 'a' * 64),
                 dict(imageDigests=['sha256:bad']), dict(imageDigests=[17]), dict(gitShas=['abcd']),
                 dict(gitShas='b' * 40), dict(ledgerBucket=17), dict(ledgerBucket=UPLOAD['bucket']),
                 dict(ledgerBucket='bad bucket'), dict(maxAgeSeconds=59), dict(maxAgeSeconds=1801),
                 dict(maxAgeSeconds=60.5), dict(maxAgeSeconds=True), dict(maxAgeSeconds='1800')]
        for changes in cases:
            with self.subTest(changes=changes):
                self.render(self.values(**changes), failure='historyUpload.orgFenceAuthority.rearm')
        self.render({**self.values(), 'mode': 'off'}, failure='requires direct uploads')
        self.render({**UPLOAD, 'orgFenceAuthority': dict(mode='yes')}, failure='mode must be off or on')
        self.render({**UPLOAD, 'orgFenceAuthority': 'on'}, failure='must be an object')
        self.render({**UPLOAD, 'orgFenceAuthority': dict(mode='on', rearm='invalid')}, failure='rearm must be an object')

    def test_extra_env_cannot_replace_protected_expectations(self):
        for name in ['ORG_FENCE_AUTHORITY', 'REARM_NAMESPACE', 'REARM_CRONJOB', 'REARM_IMAGE_DIGESTS',
                     'REARM_GIT_SHAS', 'REARM_LEDGER_BUCKET', 'REARM_MAX_AGE_SECONDS']:
            self.render(extra=dict(extraEnv=[dict(name='SELFHOST_HISTORY_UPLOAD_' + name, value='unsafe')]),
                        failure='managed by historyUpload')

class CompatibleUpload(unittest.TestCase):
    render = HistoryUpload.render
    def values(self, **changes):
        return {**UPLOAD, 'roleArn':'', 'kmsKeyArn':'',
                'publicEndpoint':'https://objects.selfhost.example/',
                'internalEndpoint':'http://session-object-storage.ci.svc.cluster.local:9000',
                'credentials':dict(existingSecret='minio-upload-issuer', accessKeyIdKey='id', secretAccessKeyKey='secret'), **changes}

    def test_compatible_credentials_are_api_only_scoped_files(self):
        docs=self.render(self.values())
        pod=next(d for d in docs if d['kind']=='Deployment')['spec']['template']['spec']
        c=pod['containers'][0]; env={e['name']:e for e in c['env']}
        self.assertEqual(env['SELFHOST_HISTORY_UPLOAD_PUBLIC_ENDPOINT']['value'],'https://objects.selfhost.example')
        self.assertEqual(env['SELFHOST_HISTORY_UPLOAD_INTERNAL_ENDPOINT']['value'],'http://session-object-storage.ci.svc.cluster.local:9000')
        self.assertNotIn('SELFHOST_HISTORY_UPLOAD_ROLE_ARN',env)
        self.assertNotIn('SELFHOST_HISTORY_UPLOAD_KMS_KEY_ARN',env)
        self.assertFalse(any(e.startswith('AWS_') for e in env))
        self.assertEqual(env['SELFHOST_HISTORY_UPLOAD_ACCESS_KEY_ID_FILE']['value'],'/var/run/agent-relay/history-upload-store/access-key-id')
        self.assertEqual(env['SELFHOST_HISTORY_UPLOAD_SECRET_ACCESS_KEY_FILE']['value'],'/var/run/agent-relay/history-upload-store/secret-access-key')
        volume=next(v for v in pod['volumes'] if v['name']=='history-upload-store')
        self.assertEqual(volume['secret'],dict(secretName='minio-upload-issuer',defaultMode=288,items=[dict(key='id',path='access-key-id'),dict(key='secret',path='secret-access-key')]))
        self.assertTrue(next(m for m in c['volumeMounts'] if m['name']=='history-upload-store')['readOnly'])
        job=next(d for d in docs if d['kind']=='Job')['spec']['template']
        base_job=next(d for d in self.render() if d['kind']=='Job')['spec']['template']
        self.assertEqual(job,base_job)
        check=subprocess.run(['kubeconform','-strict','-summary'],input=yaml.safe_dump_all(docs),capture_output=True,text=True)
        self.assertEqual(check.returncode,0,check.stdout+check.stderr)

    def test_opaque_kms_id_is_optional_only_for_compatible_store(self):
        for key in ['kes/tenant-key','k'*2048]:
            docs=self.render(self.values(kmsKeyArn=key))
            env={e['name']:e for d in docs if d['kind']=='Deployment' for e in d['spec']['template']['spec']['containers'][0]['env']}
            self.assertEqual(env['SELFHOST_HISTORY_UPLOAD_KMS_KEY_ARN']['value'],key)
        for key in ['bad key','k'*2049]:
            self.render(self.values(kmsKeyArn=key),failure='key ID without whitespace')
        self.render({**UPLOAD,'kmsKeyArn':''},failure='customer-managed KMS')
        self.render({**UPLOAD,'kmsKeyArn':'kes/tenant-key'},failure='customer-managed KMS')
        self.render(self.values(roleArn=UPLOAD['roleArn']),failure='roleArn must be empty')

    def test_endpoint_validation_and_dedicated_credentials(self):
        for url in ['http://objects.example','https://objects.example/path','https://user:password@objects.example','https://objects.example?x=y','https://objects.example#x','https://objects.example:0','https://objects.example:65536','https://objects.example//']:
            self.render(self.values(publicEndpoint=url),failure='historyUpload.publicEndpoint')
        self.render(self.values(internalEndpoint='http://unrelated.example:9000'),failure='internalEndpoint')
        self.render(self.values(credentials=dict(existingSecret='')),failure='credentials.existingSecret')
        self.render({**UPLOAD,'internalEndpoint':'https://private.example'},failure='internalEndpoint requires')
        self.render({**UPLOAD,'credentials':dict(existingSecret='minio-upload-issuer')},failure='credentials requires')

    def test_upload_credentials_do_not_override_other_aws_features(self):
        other=[dict(name='AWS_ACCESS_KEY_ID',valueFrom=dict(secretKeyRef=dict(name='separate-feed-aws',key='id')))]
        docs=self.render(self.values(),extra=dict(extraEnv=other))
        env={e['name']:e for d in docs if d['kind']=='Deployment' for e in d['spec']['template']['spec']['containers'][0]['env']}
        self.assertEqual(env['AWS_ACCESS_KEY_ID']['valueFrom']['secretKeyRef']['name'],'separate-feed-aws')
        self.assertIn('SELFHOST_HISTORY_UPLOAD_ACCESS_KEY_ID_FILE',env)

    def test_issuer_cannot_mount_owner_key_or_duplicate_keys(self):
        self.render(self.values(credentials=dict(existingSecret='relay-cloud-api',accessKeyIdKey='database-migrations-url',secretAccessKeyKey='secret')),failure='migration credential')
        self.render(self.values(credentials=dict(existingSecret='minio-upload-issuer',accessKeyIdKey='same',secretAccessKeyKey='same')),failure='distinct access and secret')

    def test_off_does_not_project_preconfigured_issuer_credentials(self):
        docs=self.render(self.values(mode='off'))
        pod=next(d for d in docs if d['kind']=='Deployment')['spec']['template']['spec']
        self.assertFalse(any(v['name']=='history-upload-store' for v in pod['volumes']))
        self.assertFalse(any(e['name'].startswith('SELFHOST_HISTORY_UPLOAD_') for e in pod['containers'][0]['env']))

    def test_endpoint_and_issuer_env_cannot_bypass_chart_values(self):
        for name in ['SELFHOST_HISTORY_UPLOAD_PUBLIC_ENDPOINT','SELFHOST_HISTORY_UPLOAD_INTERNAL_ENDPOINT','SELFHOST_HISTORY_UPLOAD_ACCESS_KEY_ID','SELFHOST_HISTORY_UPLOAD_SECRET_ACCESS_KEY_FILE']:
            self.render(extra=dict(extraEnv=[dict(name=name,value='unsafe')]),failure='managed by historyUpload')

class UploadConsumer(unittest.TestCase):
    def render(self, mode='allowlist', admission='async', allowlist=None, failure=None, **upload):
        v = {'ingestEdge': {'createServiceAccount': True, 'admission': {'mode': admission}, 'uploadDirect': dict(mode=mode,
            allowlist=['org:test_org'] if allowlist is None else allowlist,
            witness=dict(existingSecret='test-upload-witness', key='key'), **{'scanBatch': 16, **upload})}}
        with tempfile.TemporaryDirectory() as tmp:
            path=Path(tmp)/'values.yaml'; path.write_text(yaml.safe_dump(v))
            p=subprocess.run(['helm','template','test',str(ROOT/'charts/sessions-pipeline'),'-n','ci',
                '-f',str(ROOT/'charts/sessions-pipeline/ci/ingest-edge-pod-identity-values.yaml'),'-f',str(path)],capture_output=True,text=True)
        if failure:
            self.assertNotEqual(p.returncode,0); self.assertIn(failure,p.stderr); return []
        self.assertEqual(p.returncode,0,p.stderr)
        return [d for d in yaml.safe_load_all(p.stdout) if d]

    def test_async_scan_and_witness_use_existing_secret(self):
        docs=self.render()
        sa=next(d for d in docs if d['kind']=='ServiceAccount' and d['metadata']['name']=='agent-relay-ingest')
        self.assertFalse(sa['automountServiceAccountToken'])
        pod=next(d for d in docs if d['kind']=='Deployment' and d['metadata']['name']=='test-ingest-edge')['spec']['template']['spec']
        env={e['name']:e for e in pod['containers'][0]['env']}
        self.assertEqual(env['HISTORY_UPLOAD_DIRECT']['value'],'allowlist')
        self.assertEqual(env['HISTORY_UPLOAD_DIRECT_ALLOWLIST']['value'],'org:test_org')
        self.assertEqual(env['SELFHOST_INGEST_ADMISSION']['value'],'async')
        self.assertEqual(env['UPLOAD_WITNESS_KEY']['valueFrom']['secretKeyRef'],dict(name='test-upload-witness',key='key'))
        self.assertIn('exec',pod['containers'][0]['readinessProbe'])
        check=subprocess.run(['kubeconform','-strict','-summary'],input=yaml.safe_dump_all(docs),capture_output=True,text=True)
        self.assertEqual(check.returncode,0,check.stdout+check.stderr)
        self.assertFalse(any('UPLOAD_WITNESS_KEY'==e['name'] for d in docs if d['kind']=='Job' for c in d['spec']['template']['spec']['containers'] for e in c.get('env',[])))

    def test_scan_batch_and_promote_concurrency(self):
        env=lambda docs:{e['name']:e.get('value') for e in next(d for d in docs if d['kind']=='Deployment' and d['metadata']['name']=='test-ingest-edge')['spec']['template']['spec']['containers'][0]['env']}
        default=env(self.render())
        self.assertEqual(default['SELFHOST_UPLOAD_SCAN_BATCH'],'16')
        self.assertNotIn('SELFHOST_UPLOAD_PROMOTE_CONCURRENCY',default)
        tuned=env(self.render(scanBatch=256,promoteConcurrency=16))
        self.assertEqual(tuned['SELFHOST_UPLOAD_SCAN_BATCH'],'256')
        self.assertEqual(tuned['SELFHOST_UPLOAD_PROMOTE_CONCURRENCY'],'16')
        for value in (0,2001):
            self.render(scanBatch=value,failure='ingestEdge.uploadDirect.scanBatch must be 1..2000')
        for value in (0,65,'x'):
            self.render(promoteConcurrency=value,failure='ingestEdge.uploadDirect.promoteConcurrency must be 1..64')

    def test_off_does_not_receive_witness(self):
        docs=self.render(mode='off',admission='sync')
        pod=next(d for d in docs if d['kind']=='Deployment' and d['metadata']['name']=='test-ingest-edge')['spec']['template']['spec']
        self.assertFalse(any(e['name']=='UPLOAD_WITNESS_KEY' for e in pod['containers'][0]['env']))

    def test_sync_and_drain_cannot_accidentally_restore_sql_on_the_hot_path(self):
        for mode in ['sync','drain']:
            self.render(admission=mode,failure='admission.mode=async')

    def test_empty_or_malformed_consumer_allowlist_refuses(self):
        for entries in [[],['user:test'],['org:.hidden'],['ws:a,b']]:
            self.render(allowlist=entries,failure='uploadDirect.allowlist')

class BundledMinio(unittest.TestCase):
    def test_public_ingress_exposes_only_the_s3_api_with_tls(self):
        p=subprocess.run(['helm','template','test',str(ROOT/'charts/sessions-pipeline'),'-n','ci',
            '-f',str(ROOT/'charts/sessions-pipeline/ci/ingest-edge-values.yaml'),
            '-f',str(ROOT/'ci/history-upload/fixtures/minio-storage-values.yaml')],capture_output=True,text=True)
        self.assertEqual(p.returncode,0,p.stderr)
        docs=[d for d in yaml.safe_load_all(p.stdout) if d]
        ingress=next(d for d in docs if d['kind']=='Ingress' and d['metadata']['name']=='session-object-storage')
        self.assertEqual(ingress['spec']['ingressClassName'],'nginx')
        self.assertEqual(ingress['spec']['tls'],[dict(hosts=['objects.selfhost.example'],secretName='minio-public-tls')])
        self.assertEqual(ingress['spec']['rules'][0]['host'],'objects.selfhost.example')
        path=ingress['spec']['rules'][0]['http']['paths'][0]
        self.assertEqual(path['path'],'/')
        self.assertEqual(path['backend']['service'],dict(name='session-object-storage',port=dict(number=9000)))
        self.assertFalse(any('rewrite' in k for k in ingress['metadata'].get('annotations',{})))
        self.assertFalse(any('console' in d['metadata']['name'] for d in docs if d['kind']=='Ingress'))
        check=subprocess.run(['kubeconform','-strict','-summary'],input=yaml.safe_dump(ingress),capture_output=True,text=True)
        self.assertEqual(check.returncode,0,check.stdout+check.stderr)


RTH = dict(enabled=True, url='https://verifier.example.test/rest/v1', issuer='https://issuer.example.test',
           audience='relayhistory-edge', jwtSecret=dict(existingSecret='test-rth-verifier', key='jwt'))


class UploadReadinessVerifier(unittest.TestCase):
    """ingestEdge.uploadDirect.rthVerifier: default off renders nothing; on renders the verifier env with the key
    from a dedicated Secret only (relayhistory-pipeline rth-verifier.ts)."""

    def env(self, docs):
        pod = next(d for d in docs if d['kind'] == 'Deployment' and d['metadata']['name'] == 'test-ingest-edge')
        return {e['name']: e for e in pod['spec']['template']['spec']['containers'][0]['env']}

    def render(self, rth=None, mode='allowlist', failure=None, values=None):
        v = {'ingestEdge': {'createServiceAccount': True, 'ledger': 's3', 'sessionSelection': False, 'admission': {'mode': 'async' if mode != 'off' else 'sync'},
             'uploadDirect': dict(mode=mode, allowlist=['org:test_org'], scanBatch=16,
                                  witness=dict(existingSecret='test-upload-witness', key='key'),
                                  **({'rthVerifier': rth} if rth is not None else {}))}}
        for k, val in (values or {}).items():
            v['ingestEdge'][k] = val
        return self._helm(v, failure)

    def _helm(self, v, failure):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'values.yaml'; path.write_text(yaml.safe_dump(v))
            p = subprocess.run(['helm', 'template', 'test', str(ROOT / 'charts/sessions-pipeline'), '-n', 'ci',
                '-f', str(ROOT / 'charts/sessions-pipeline/ci/ingest-edge-pod-identity-values.yaml'), '-f', str(path)],
                capture_output=True, text=True)
        if failure:
            self.assertNotEqual(p.returncode, 0); self.assertIn(failure, p.stderr); return []
        self.assertEqual(p.returncode, 0, p.stderr)
        return [d for d in yaml.safe_load_all(p.stdout) if d]

    def test_default_off_renders_no_verifier_env(self):
        for rth in (None, {}, dict(enabled=False), dict(RTH, enabled=False)):
            with self.subTest(rth=rth):
                env = self.env(self.render(rth))
                self.assertFalse(any(n.startswith('INGEST_EDGE_RTH_VERIFIER') for n in env))

    def test_on_renders_the_verifier_with_the_key_from_its_secret(self):
        docs = self.render(RTH)
        env = self.env(docs)
        self.assertEqual(env['INGEST_EDGE_RTH_VERIFIER']['value'], 'supabase')
        self.assertEqual(env['INGEST_EDGE_RTH_VERIFIER_URL']['value'], RTH['url'])
        self.assertEqual(env['INGEST_EDGE_RTH_VERIFIER_ISSUER']['value'], RTH['issuer'])
        self.assertEqual(env['INGEST_EDGE_RTH_VERIFIER_AUDIENCE']['value'], RTH['audience'])
        self.assertEqual(env['INGEST_EDGE_RTH_VERIFIER_JWT_SECRET'], {'name': 'INGEST_EDGE_RTH_VERIFIER_JWT_SECRET',
                         'valueFrom': {'secretKeyRef': {'name': 'test-rth-verifier', 'key': 'jwt'}}})
        self.assertNotIn('INGEST_EDGE_RTH_VERIFIER_POSITIVE_TTL_MS', env)
        self.assertNotIn('INGEST_EDGE_RTH_VERIFIER_NEGATIVE_TTL_MS', env)
        # The key never appears as a literal anywhere, and no Job gets it.
        self.assertFalse(any(e['name'].startswith('INGEST_EDGE_RTH_VERIFIER') for d in docs if d['kind'] == 'Job'
                             for c in d['spec']['template']['spec']['containers'] for e in c.get('env', [])))
        tuned = self.env(self.render(dict(RTH, positiveTtlMs=30000, negativeTtlMs=0)))
        self.assertEqual(tuned['INGEST_EDGE_RTH_VERIFIER_POSITIVE_TTL_MS']['value'], '30000')
        self.assertEqual(tuned['INGEST_EDGE_RTH_VERIFIER_NEGATIVE_TTL_MS']['value'], '0')

    def test_url_destination_policy(self):
        # Accepted: https; http to loopback; http to <svc>.<ns>.svc[.cluster.local] only with allowInClusterHttp.
        for url in ('https://verifier.example.test/rest/v1', 'http://localhost:3000', 'http://127.0.0.1:3000/rest/v1'):
            with self.subTest(url=url):
                self.assertEqual(self.env(self.render(dict(RTH, url=url)))['INGEST_EDGE_RTH_VERIFIER_URL']['value'], url)
        for url in ('http://postgrest.db.svc/rest/v1', 'http://postgrest.db.svc.cluster.local:3000'):
            with self.subTest(url=url):
                docs = self.render(dict(RTH, url=url), values={'allowInClusterHttp': True})
                self.assertEqual(self.env(docs)['INGEST_EDGE_RTH_VERIFIER_URL']['value'], url)
                # The same Service URL without the in-cluster opt-in is refused.
                self.render(dict(RTH, url=url), values={'allowInClusterHttp': False},
                            failure='rthVerifier.url must be the PostgREST base URL over https')

    def test_refusals(self):
        cases = {
            'enabled as a string': (dict(RTH, enabled='true'), 'allowlist', 'rthVerifier.enabled must be a boolean'),
            'upload direct off': (RTH, 'off', 'rthVerifier requires uploadDirect.mode allowlist or on'),
            'url missing': (dict(RTH, url=''), 'allowlist', 'rthVerifier.url must be the PostgREST base URL over https'),
            'url without scheme': (dict(RTH, url='verifier.example.test'), 'allowlist', 'rthVerifier.url must be the PostgREST base URL over https'),
            'url plain http to an external host': (dict(RTH, url='http://verifier.example.test/rest/v1'), 'allowlist', 'rthVerifier.url must be the PostgREST base URL over https'),
            'url http to a name that only contains .svc': (dict(RTH, url='http://postgrest.svc.example.com/rest/v1'), 'allowlist', 'rthVerifier.url must be the PostgREST base URL over https'),
            'issuer without scheme': (dict(RTH, issuer='issuer'), 'allowlist', 'rthVerifier.issuer must start with http'),
            'audience missing': (dict(RTH, audience=''), 'allowlist', 'rthVerifier.audience is required'),
            'secret missing': (dict(RTH, jwtSecret=dict(existingSecret='', key='jwt')), 'allowlist', 'rthVerifier.jwtSecret needs'),
            'secret is the witness secret': (dict(RTH, jwtSecret=dict(existingSecret='test-upload-witness', key='jwt')), 'allowlist',
                                             'rthVerifier.jwtSecret must be a dedicated Secret'),
            'positive ttl over 60000': (dict(RTH, positiveTtlMs=60001), 'allowlist', 'rthVerifier.positiveTtlMs must be an integer 0..60000'),
            'negative ttl over 5000': (dict(RTH, negativeTtlMs=5001), 'allowlist', 'rthVerifier.negativeTtlMs must be an integer 0..5000'),
            'ttl not an integer': (dict(RTH, positiveTtlMs='x'), 'allowlist', 'rthVerifier.positiveTtlMs must be an integer'),
        }
        for name, (rth, mode, message) in cases.items():
            with self.subTest(case=name):
                self.render(rth, mode=mode, failure=message)

if __name__ == '__main__':
    unittest.main()
