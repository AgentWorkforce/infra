"""Typed native model worker admission and component-only network/secret/CA contract."""
from copy import deepcopy
import hashlib
import json
import os
import shutil
from pathlib import Path
import subprocess
import tempfile
import unittest
import yaml

ROOT=Path(__file__).resolve().parents[2]
CHART='charts/sessions-pipeline-worker'

class NativeBrief(unittest.TestCase):
    def render(self,values,refuses=None):
        with tempfile.TemporaryDirectory() as t:
            f=Path(t)/'values.json';f.write_text(json.dumps(values))
            r=subprocess.run(['helm','template','proof',CHART,'-n','agent-relay','-f',CHART+'/ci/default-values.yaml','-f',str(f)],cwd=ROOT,text=True,capture_output=True)
        if refuses:
            self.assertNotEqual(r.returncode,0);self.assertIn(refuses.lower(),r.stderr.lower());return []
        self.assertEqual(r.returncode,0,r.stderr)
        return [d for d in yaml.safe_load_all(r.stdout) if d]

    def selected(self):
        return {'migrations':{'enabled':False},'components':{'session-brief':{'enabled':True},'hoopdb-indexer':{'enabled':False},'referee':{'enabled':False},'bob-costas':{'enabled':False},'work-groups-producer':{'enabled':False}},'nativeBrief':{'enabled':True,'image':{'repository':'agentworkforce/native-services','digest':'sha256:'+'b'*64},'workspaceIds':['default-workspace'],'openaiSecret':{'name':'brief-model-key'},'openaiEgress':{'enabled':True,'to':[{'ipBlock':{'cidr':'203.0.113.0/24'}}]}},'postgresCa':{'enabled':True,'configMap':'public-pg-ca','sha256':'a'*64},'networkPolicy':{'enabled':True,'dns':{'to':[{'namespaceSelector':{'matchLabels':{'kubernetes.io/metadata.name':'kube-system'}}}]},'database':{'to':[{'podSelector':{'matchLabels':{'app':'postgres'}}}]},'objectStorage':{'to':[{'podSelector':{'matchLabels':{'app':'locker'}}}]}}}

    def brief(self,docs):
        return next(d for d in docs if d['kind']=='Deployment' and d['spec']['template']['metadata']['labels']['app.kubernetes.io/component']=='session-brief')['spec']['template']['spec']

    def analytics_selected(self):
        values = self.selected()
        values['nativeBrief']['analytics'] = {
            'enabled': True, 'deploymentId': 'test-install',
            'collectorUrl': 'https://collector.agent-relay.svc:8443/v1/events',
            'existingSecret': 'brief-producer', 'caConfigMap': 'collector-ca',
            'egress': {'to': [{'podSelector': {'matchLabels': {'app': 'telemetry-collector'}}}]},
        }
        return values

    def test_brief_analytics_is_off_by_default_and_scoped_when_enabled(self):
        self.assertNotIn('ANALYTICS_', json.dumps(self.render(self.selected())))
        values = self.analytics_selected()
        values['image'] = deepcopy(values['nativeBrief']['image'])
        values['components']['referee']['enabled'] = True
        docs = self.render(values)
        pod = self.brief(docs)
        main = pod['containers'][0]
        env = {entry['name']: entry for entry in main['env']}
        self.assertEqual(len(env), len(main['env']))
        self.assertEqual(env['ANALYTICS_SINK']['value'], 'collector')
        self.assertEqual(env['ANALYTICS_COLLECTOR_TOKEN']['valueFrom']['secretKeyRef'], {
            'name': 'brief-producer', 'key': 'token',
        })
        self.assertEqual(env['NODE_EXTRA_CA_CERTS']['value'], '/etc/postgres-ca/ca.crt')
        self.assertEqual(env['ANALYTICS_COLLECTOR_CA_FILE']['value'], '/etc/brief-analytics-ca/ca.crt')
        self.assertIn({'name': 'brief-analytics-ca', 'mountPath': '/etc/brief-analytics-ca', 'readOnly': True},
                      main['volumeMounts'])
        self.assertEqual(next(v for v in pod['volumes'] if v['name'] == 'brief-analytics-ca')['configMap']['name'],
                         'collector-ca')
        for resource in docs:
            if resource['kind'] not in ('Deployment', 'Job'):
                continue
            template = resource['spec']['template']
            if template['spec'] is pod:
                self.assertEqual(template['metadata']['labels']['agentworkforce.dev/analytics-producer'], 'true')
                self.assertNotIn('ANALYTICS_', json.dumps(pod['initContainers']))
            else:
                self.assertNotIn('agentworkforce.dev/analytics-producer', template['metadata']['labels'])
                self.assertNotIn('brief-producer', json.dumps(template))
        policy = next(d for d in docs if d['metadata']['name'].endswith('-brief-analytics'))
        self.assertEqual(policy['spec']['podSelector']['matchLabels']['app.kubernetes.io/component'], 'session-brief')
        self.assertEqual(policy['spec']['egress'], [{
            'to': values['nativeBrief']['analytics']['egress']['to'],
            'ports': [{'protocol': 'TCP', 'port': 8443}],
        }])

    def test_brief_analytics_refuses_unmanaged_and_unbounded_configuration(self):
        for overrides, reason in [
            ({'existingSecret': ''}, 'existingSecret is required'),
            ({'enabled': 'true'}, 'enabled must be a boolean'),
            ({'collectorUrl': 'https://collector:8443/v1/events?token=hidden'}, 'HTTPS collector URL'),
            ({'egress': {'to': []}}, 'must list collector peers'),
            ({'egress': {'to': [{'podSelector': {}}]}}, 'match explicit labels'),
            ({'egress': {'port': 65536}}, 'port must be an integer'),
        ]:
            with self.subTest(overrides=overrides):
                values = self.analytics_selected()
                if 'egress' in overrides:
                    overrides = {**overrides, 'egress': {
                        **values['nativeBrief']['analytics']['egress'], **overrides['egress'],
                    }}
                values['nativeBrief']['analytics'].update(overrides)
                self.render(values, reason)
        values = self.analytics_selected()
        values['extraEnv'] = [{'name': 'ANALYTICS_SINK', 'value': 'posthog'}]
        self.render(values, 'managed brief analytics')

    def test_push_briefs_are_off_by_default_and_render_when_enabled(self):
        env=lambda docs:{e['name']:e.get('value') for e in self.brief(docs)['containers'][0]['env']}
        off=env(self.render(self.selected()))
        self.assertNotIn('SESSION_BRIEF_IDLE_SECONDS',off);self.assertNotIn('SESSION_BRIEF_MAX_DELAY_SECONDS',off)
        v=self.selected();v['nativeBrief']['push']={'enabled':True,'maxDelaySeconds':8,'idleSeconds':600}
        on=env(self.render(v))
        self.assertEqual((on['SESSION_BRIEF_MAX_DELAY_SECONDS'],on['SESSION_BRIEF_IDLE_SECONDS']),('8','600'))
        self.assertEqual(on['SESSION_BRIEF_SWEEP_SECONDS'],'60')
        for field,value in [('maxDelaySeconds',0),('maxDelaySeconds',61),('idleSeconds',0),('enabled','yes')]:
            bad=self.selected();bad['nativeBrief']['push']={'enabled':True,'maxDelaySeconds':8,'idleSeconds':600};bad['nativeBrief']['push'][field]=value
            self.render(bad,refuses='nativeBrief.push.'+field)
        manual=self.selected();manual['components']['session-brief']['env']=[{'name':'SESSION_BRIEF_IDLE_SECONDS','value':'0'}]
        self.assertEqual(env(self.render(manual))['SESSION_BRIEF_IDLE_SECONDS'],'0')
        unmanaged=self.selected();unmanaged['nativeBrief']['push']={'enabled':True,'maxDelaySeconds':8,'idleSeconds':600};unmanaged['components']['session-brief']['env']=[{'name':'SESSION_BRIEF_MAX_DELAY_SECONDS','value':'1'}]
        self.render(unmanaged,refuses='SESSION_BRIEF_MAX_DELAY_SECONDS')
        # With push on, the timing is refused in every component (the hoopdb indexer producer included); with it off, allowed.
        indexer=self.selected();indexer['nativeBrief']['push']={'enabled':True,'maxDelaySeconds':8,'idleSeconds':600};indexer['components']['hoopdb-indexer']['env']=[{'name':'SESSION_BRIEF_IDLE_SECONDS','value':'5'}]
        self.render(indexer,refuses='components.hoopdb-indexer.env')
        indexer_off=self.selected();indexer_off['components']['hoopdb-indexer']['env']=[{'name':'SESSION_BRIEF_IDLE_SECONDS','value':'5'}]
        self.render(indexer_off)
        hosted=self.selected();hosted['components']['session-brief']['env']=[{'name':'SESSION_BRIEF_QUEUE_URL','value':'https://sqs.example/q'}]
        self.render(hosted,refuses='SESSION_BRIEF_QUEUE_URL')

    def test_first_summary_default_is_single_worker_and_explicit_off_is_identical(self):
        values = self.selected()
        baseline = self.render(values)
        self.assertNotIn('SESSION_BRIEF_FIRST_SUMMARY_', json.dumps(baseline))
        values['nativeBrief']['firstSummary'] = {'enabled': False, 'windowSeconds': 120, 'freshReplicas': 1}
        self.assertEqual(baseline, self.render(values))
        self.assertEqual(len([d for d in baseline if d['kind'] == 'Deployment']), 1)

    def test_first_summary_pair_has_disjoint_selectors_shared_preflight_and_explicit_policies(self):
        values = self.analytics_selected()
        baseline = self.render(values)
        old = next(d for d in baseline if d['kind'] == 'Deployment')
        values['nativeBrief']['firstSummary'] = {'enabled': True, 'windowSeconds': 90, 'freshReplicas': 2}
        values['nativeBrief']['sweepSeconds'] = 5
        docs = self.render(values)
        deployments = [d for d in docs if d['kind'] == 'Deployment']
        self.assertEqual(len(deployments), 2)
        backfill = next(d for d in deployments if d['metadata']['name'] == old['metadata']['name'])
        fresh = next(d for d in deployments if d['metadata']['name'] != old['metadata']['name'])
        self.assertEqual(backfill['spec']['selector'], old['spec']['selector'])
        self.assertEqual(backfill['spec']['replicas'], 1)
        self.assertEqual(fresh['spec']['replicas'], 2)
        old_selector = backfill['spec']['selector']['matchLabels']
        fresh_labels = fresh['spec']['template']['metadata']['labels']
        self.assertFalse(all(fresh_labels.get(k) == v for k, v in old_selector.items()))
        self.assertNotEqual(backfill['spec']['selector'], fresh['spec']['selector'])
        pods = [d['spec']['template']['spec'] for d in (backfill, fresh)]
        self.assertEqual(pods[0]['initContainers'], pods[1]['initContainers'])
        self.assertNotIn('OPENAI_API_KEY', json.dumps(pods[1]['initContainers']))
        for key in ('serviceAccountName', 'securityContext', 'volumes'):
            self.assertEqual(pods[0][key], pods[1][key])
        envs = []
        for deployment, lane in ((backfill, 'backfill'), (fresh, 'fresh')):
            pod = deployment['spec']['template']['spec']
            container = pod['containers'][0]
            self.assertEqual(deployment['spec']['strategy']['type'], 'Recreate')
            self.assertEqual(container['image'], old['spec']['template']['spec']['containers'][0]['image'])
            self.assertEqual(pod['initContainers'][0]['image'], container['image'])
            env = {entry['name']: entry for entry in container['env']}
            self.assertEqual(len(env), len(container['env']))
            self.assertEqual(env['SERVICE']['value'], 'session-brief')
            self.assertEqual(env.pop('SESSION_BRIEF_FIRST_SUMMARY_LANE')['value'], lane)
            self.assertEqual(env['SESSION_BRIEF_FIRST_SUMMARY_WINDOW_SECONDS']['value'], '90')
            self.assertEqual(env['SESSION_BRIEF_SWEEP_SECONDS']['value'], '5')
            envs.append(env)
        self.assertEqual(envs[0], envs[1])
        policies = [d for d in docs if d['kind'] == 'NetworkPolicy']
        model = [d for d in policies if '-brief-openai' in d['metadata']['name']]
        analytics = [d for d in policies if '-brief-analytics' in d['metadata']['name']]
        for group in (model, analytics):
            self.assertEqual(len(group), 2)
            self.assertEqual({d['spec']['podSelector']['matchLabels']['app.kubernetes.io/component'] for d in group}, {'session-brief', 'session-brief-fresh'})
            self.assertEqual(group[0]['spec']['egress'], group[1]['spec']['egress'])
        self.assertEqual(pods[0]['containers'][0]['command'], pods[1]['containers'][0]['command'])
        self.assertEqual(pods[0]['containers'][0]['args'], pods[1]['containers'][0]['args'])

    def test_first_summary_fresh_name_follows_custom_backfill_name_without_collision(self):
        values = self.selected()
        values['components']['session-brief']['fullnameOverride'] = 'custom-native'
        values['nativeBrief']['firstSummary'] = {'enabled': True}
        names = {d['metadata']['name'] for d in self.render(values) if d['kind'] == 'Deployment'}
        self.assertEqual(names, {'custom-native', 'custom-native-fresh'})

    def test_first_summary_reserves_existing_global_headroom_only_for_backfill(self):
        values = self.analytics_selected()
        values['nativeBrief']['firstSummary'] = {'enabled': True}
        baseline = self.render(values)
        values['nativeBrief']['firstSummary']['reservedDailyAttempts'] = 500
        changed = self.render(values)
        self.assertEqual(len(baseline), len(changed))
        differences = []
        for before, after in zip(baseline, changed):
            if before == after:
                continue
            self.assertEqual(after['kind'], 'Deployment')
            pod = after['spec']['template']['spec']
            env = pod['containers'][0]['env']
            lane = next(e['value'] for e in env if e['name'] == 'SESSION_BRIEF_FIRST_SUMMARY_LANE')
            self.assertEqual(lane, 'backfill')
            cap = next(e for e in env if e['name'] == 'SESSION_BRIEF_GLOBAL_DAILY_CAP')
            self.assertEqual(cap['value'], '1500')
            cap['value'] = '2000'
            self.assertEqual(after, before, 'only the backfill global cap may change')
            differences.append(lane)
        self.assertEqual(differences, ['backfill'])
        for deployment in [d for d in self.render(values) if d['kind'] == 'Deployment']:
            env = {e['name']: e.get('value') for e in deployment['spec']['template']['spec']['containers'][0]['env']}
            self.assertEqual(env['SESSION_BRIEF_SESSION_DAILY_CAP'], '10')
            self.assertEqual(env['SESSION_BRIEF_GLOBAL_DAILY_CAP'], '2000' if env['SESSION_BRIEF_FIRST_SUMMARY_LANE'] == 'fresh' else '1500')
        # Reserve is against the selected existing cap, not an additional allowance.
        values['nativeBrief']['globalDailyCap'] = 11
        values['nativeBrief']['firstSummary']['reservedDailyAttempts'] = 10
        caps = [e['value'] for d in self.render(values) if d['kind'] == 'Deployment'
                for e in d['spec']['template']['spec']['containers'][0]['env'] if e['name'] == 'SESSION_BRIEF_GLOBAL_DAILY_CAP']
        self.assertCountEqual(caps, ['1', '11'])
        values['components']['session-brief']['env'] = [{'name': 'SESSION_BRIEF_GLOBAL_DAILY_CAP', 'value': '2000'}]
        self.render(values, 'nativeBrief manages SESSION_BRIEF_GLOBAL_DAILY_CAP')

    def test_first_summary_reserve_zero_is_compatible_and_invalid_reserves_are_refused(self):
        values = self.selected()
        values['nativeBrief']['firstSummary'] = {'enabled': True}
        baseline = self.render(values)
        values['nativeBrief']['firstSummary']['reservedDailyAttempts'] = 0
        self.assertEqual(baseline, self.render(values))
        for reserve in (-1, 0.5, '1', True, 10000000, 2000, 2001):
            with self.subTest(reserve=reserve):
                values['nativeBrief']['firstSummary']['reservedDailyAttempts'] = reserve
                self.render(values, 'reservedDailyAttempts')
        values['nativeBrief']['firstSummary'] = {'enabled': False, 'reservedDailyAttempts': 1}
        self.render(values, 'requires firstSummary.enabled=true')
        values['nativeBrief']['firstSummary'] = {'enabled': True, 'reservedDailyAttempts': 0}
        values['nativeBrief']['globalDailyCap'] = 0
        self.render(values, 'globalDailyCap must be an integer 1')

    def test_first_summary_refuses_invalid_config_and_unmanaged_override(self):
        for settings in (True, {'enabled': 'true'}, {'enabled': True, 'windowSeconds': 0},
                         {'enabled': True, 'windowSeconds': 3601}, {'enabled': True, 'windowSeconds': '90'},
                         {'enabled': True, 'freshReplicas': 0}, {'enabled': True, 'freshReplicas': 11},
                         {'enabled': True, 'freshReplicas': 1.5}):
            with self.subTest(settings=settings):
                values = self.selected()
                values['nativeBrief']['firstSummary'] = settings
                self.render(values, 'nativeBrief.firstSummary')
        values = self.selected()
        values['nativeBrief']['firstSummary'] = {'enabled': True}
        values['components']['referee'] = {'enabled': True}
        self.render(values, 'active sibling workers')
        values = self.selected()
        values['nativeBrief']['firstSummary'] = {'enabled': True}
        values['migrations']['enabled'] = True
        self.render(values, 'migration Job image')
        values = self.selected()
        values['nativeBrief']['firstSummary'] = {'enabled': True}
        values['components']['session-brief']['env'] = [{'name': 'SESSION_BRIEF_FIRST_SUMMARY_LANE', 'value': 'all'}]
        self.render(values, 'nativeBrief manages SESSION_BRIEF_FIRST_SUMMARY_LANE')
        values = self.selected()
        values['components']['session-brief-fresh'] = {'enabled': False}
        self.render(values, 'session-brief-fresh is managed')

    def test_default_has_no_brief_resources_or_model_secret(self):
        docs=self.render({});s=json.dumps(docs)
        self.assertNotIn('SESSION_BRIEF_CANONICAL_INPUT',s);self.assertNotIn('OPENAI_API_KEY',s)
        self.assertFalse(any(d['metadata']['name'].endswith('-brief-openai') for d in docs))
        self.render({'extraEnv':[{'name':'SESSION_BRIEF_CANONICAL_INPUT','value':'true'}]},'use nativeBrief.enabled')
        self.render({'components':{'session-brief':{'enabled':True}}},'requires nativeBrief.enabled')
        self.assertFalse(any(d.get('spec',{}).get('template',{}).get('metadata',{}).get('labels',{}).get('app.kubernetes.io/component')=='session-brief' for d in docs))

    def test_null_optional_environment_preserves_disabled_and_native_rendering(self):
        self.render({'extraEnv':None,'components':{'session-brief':{'env':None}}})
        selected=self.selected();selected['extraEnv']=None;selected['components']['session-brief']['env']=None
        self.assertEqual(self.brief(self.render(selected))['containers'][0]['env'][0]['name'],'SERVICE')

    def test_siblings_cannot_select_the_native_worker_but_indexer_wakeups_remain_supported(self):
        for entry in [{'name':'SERVICE','value':'session-brief'}, {'name':'SERVICE','valueFrom':{'secretKeyRef':{'name':'selection','key':'service'}}}, {'name':'SESSION_BRIEF_CANONICAL_INPUT','value':'true'}]:
            self.render({'components':{'referee':{'enabled':True,'env':[entry]}}},'managed' if entry['name']=='SERVICE' else 'nativeBrief.enabled')
        self.render({'components':{'hoopdb-indexer':{'enabled':True,'env':[{'name':'SESSION_BRIEF_ENABLED','value':'true'}]}}})

    def test_native_component_name_override_reaches_the_deployment(self):
        selected=self.selected();selected['components']['session-brief']['fullnameOverride']='explicit-native-brief'
        docs=self.render(selected)
        deployment=next(d for d in docs if d['kind']=='Deployment' and d['spec']['template']['metadata']['labels']['app.kubernetes.io/component']=='session-brief')
        self.assertEqual(deployment['metadata']['name'],'explicit-native-brief')

    def test_each_worker_start_rechecks_rotated_url_before_the_entrypoint(self):
        pod=self.brief(self.render(self.selected()));main=pod['containers'][0]
        self.assertEqual(main['command'],['/bin/sh','-ec']);self.assertEqual(main['args'][2],'/entrypoint.sh')
        cert=subprocess.check_output(['node','-e',"const t=require('node:tls'),c=require('node:crypto');console.log(t.rootCertificates.find(p=>{const x=new c.X509Certificate(p);return x.ca&&Date.parse(x.validFrom)<Date.now()&&Date.parse(x.validTo)>Date.now()}))"],text=True)
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);source=root/'source.crt';verified=root/'verified.crt';source.write_text(cert)
            marker=root/'entrypoint-ran';entry=root/'entry point.sh';entry.write_text('#!/bin/sh\nprintf started > "$TEST_ENTRYPOINT_MARKER"\n');entry.chmod(0o700)
            # The rendered JS uses Node-compatible APIs; production Bun is qualified separately.
            binaries=root/'bin';binaries.mkdir();(binaries/'bun').symlink_to(shutil.which('node'))
            env={**os.environ,'PATH':str(binaries)+os.pathsep+os.environ['PATH'],'NATIVE_BRIEF_CA_SOURCE':str(source),'NATIVE_BRIEF_CA_FILE':str(verified),'NATIVE_BRIEF_CA_SHA256':hashlib.sha256(source.read_bytes()).hexdigest(),'HOOPDB_URL':f'postgresql://test-only@postgres/hoopdb?sslmode=verify-full&sslrootcert={verified}','TEST_ENTRYPOINT_MARKER':str(marker)}
            admitted=subprocess.run(['node','-e',pod['initContainers'][0]['args'][0]],env=env,capture_output=True,text=True)
            self.assertEqual(admitted.returncode,0,admitted.stderr)
            env['NATIVE_BRIEF_CA_SOURCE']=str(verified)
            def start(url):
                marker.unlink(missing_ok=True)
                return subprocess.run(main['command']+[main['args'][0],main['args'][1],str(entry)],env={**env,'HOOPDB_URL':url},capture_output=True,text=True)
            self.assertEqual(start(env['HOOPDB_URL']).returncode,0);self.assertTrue(marker.exists())
            for changed in [env['HOOPDB_URL'].replace('verify-full','require'),env['HOOPDB_URL'].replace(str(verified),'/other/ca.crt')]:
                result=start(changed);self.assertNotEqual(result.returncode,0);self.assertFalse(marker.exists());self.assertNotIn(changed,result.stderr)
            self.assertEqual(start(env['HOOPDB_URL'].replace('test-only@','rotated-test-only@')).returncode,0);self.assertTrue(marker.exists())

    def test_native_env_secret_ca_health_and_egress_are_component_scoped(self):
        docs=self.render(self.selected());pod=self.brief(docs);main=pod['containers'][0]
        env={e['name']:e for e in main['env']};self.assertEqual(len(env),len(main['env']))
        self.assertNotIn('READER_MAX_RULESET',env)
        self.assertEqual(env['SESSION_BRIEF_WORKSPACE_IDS']['value'],'default-workspace')
        self.assertEqual(env['SESSION_BRIEF_BATCH']['value'],'1');self.assertEqual(env['SESSION_BRIEF_GLOBAL_DAILY_CAP']['value'],'2000');self.assertEqual(env['SESSION_BRIEF_SESSION_DAILY_CAP']['value'],'10');self.assertEqual(env['PIPELINE_KEY_PREFIX']['value'],'96bulls');self.assertEqual(env['PIPELINE_ORG_FROM_PREFIX']['value'],'true')
        self.assertEqual(env['OPENAI_API_KEY']['valueFrom']['secretKeyRef'],{'name':'brief-model-key','key':'OPENAI_API_KEY'})
        self.assertIn('readinessProbe',main)
        init=pod['initContainers'][0];self.assertEqual(init['command'],['bun','-e']);self.assertEqual(init['image'],main['image']);self.assertTrue(main['image'].endswith('@sha256:'+'b'*64))
        self.assertNotIn('OPENAI_API_KEY',json.dumps(init));self.assertTrue(init['volumeMounts'][0]['readOnly']);self.assertEqual(init['volumeMounts'][0]['mountPath'],'/var/run/native-brief-ca-source');self.assertEqual(next(m for m in main['volumeMounts'] if m['name']=='native-brief-verified-ca')['readOnly'],True);self.assertNotIn('postgres-ca',[m['name'] for m in main['volumeMounts']])
        self.assertEqual(next(v for v in pod['volumes'] if v['name']=='postgres-ca')['configMap']['name'],'public-pg-ca')
        policy=next(d for d in docs if d['kind']=='NetworkPolicy' and d['metadata']['name'].endswith('-brief-openai'))
        self.assertEqual(policy['spec']['podSelector']['matchLabels']['app.kubernetes.io/component'],'session-brief')
        self.assertEqual(policy['spec']['egress'][0]['ports'],[{'protocol':'TCP','port':443}])
        for d in docs:
            if d['kind'] not in ('Deployment','Job'):continue
            p=d['spec']['template']['spec']
            if p is pod:continue
            self.assertNotIn('brief-model-key',json.dumps(p));self.assertNotIn('SESSION_BRIEF_CANONICAL_INPUT',json.dumps(p))

    def test_reader_ruleset_ceiling_is_exact_managed_and_reader_scoped(self):
        for ceiling in [8,9,10]:
            with self.subTest(ceiling=ceiling):
                selected=self.selected();selected['nativeBrief']['readerMaxRuleset']=ceiling
                env={e['name']:e for e in self.brief(self.render(selected))['containers'][0]['env']}
                self.assertEqual(env['READER_MAX_RULESET']['value'],str(ceiling))
        for ceiling in [7,11,'09',' 8',8.5,True]:
            with self.subTest(ceiling=ceiling):
                selected=self.selected();selected['nativeBrief']['readerMaxRuleset']=ceiling
                self.render(selected,'readerMaxRuleset')
        selected=self.selected();selected['nativeBrief']['readerMaxRuleset']=None
        self.assertEqual(self.render(selected),self.render(self.selected()))
        for target in ['extraEnv','component']:
            selected=self.selected();entry={'name':'READER_MAX_RULESET','value':'10'}
            if target=='extraEnv':selected['extraEnv']=[entry]
            else:selected['components']['session-brief']['env']=[entry]
            self.render(selected,'use global.scrubEngine')

    def test_refuses_unbounded_selection_layout_key_and_image(self):
        for field,value,message in [('workspaceIds',[],'workspaceIds'),('workspaceIds',['*'],'workspaceIds'),('workspaceIds',['same','same'],'workspaceIds'),('keyPrefix','96bulls/org','bare writer root'),('model','bad model','model'),('sweepSeconds',0,'sweepSeconds'),('batch',0,'batch'),('batch',101,'batch'),('globalDailyCap',0,'globalDailyCap'),('globalDailyCap',1.5,'globalDailyCap'),('sessionDailyCap',10001,'sessionDailyCap'),('enabled','false','boolean')]:
            s=self.selected();s['nativeBrief'][field]=value;self.render(s,message)
        s=self.selected();s['nativeBrief']['image']['digest']='';self.render(s,'immutable')
        s=self.selected();s['nativeBrief']['openaiSecret']={'name':''};self.render(s,'openaiSecret')
        s=self.selected();s['components']['session-brief']['enabled']=False;self.render(s,'components.session-brief')

    def test_active_siblings_and_migrator_require_matching_generation_image(self):
        s=self.selected();s['components']['referee']={'enabled':True};self.render(s,'same qualified image')
        s=self.selected();s['migrations']['enabled']=True;self.render(s,'migration Job image')
        s['image']=deepcopy(s['nativeBrief']['image']);s['components']['referee']={'enabled':True}
        docs=self.render(s);brief=self.brief(docs)
        referee=next(d for d in docs if d['kind']=='Deployment' and d['spec']['template']['metadata']['labels']['app.kubernetes.io/component']=='session-status-worker')['spec']['template']['spec']
        self.assertEqual(brief['containers'][0]['image'],referee['containers'][0]['image'])
        self.assertNotIn('brief-model-key',json.dumps(referee))

    def test_refuses_ca_conflicts_and_env_overrides(self):
        for change,message in [({'enabled':False},'postgresCa'),({'sha256':'bad'},'sha256'),({'configMap':'','secret':'private-key'},'ConfigMap')]:
            s=self.selected();s['postgresCa'].update(change);self.render(s,message)
        for name in ['HOOPDB_URL','OPENAI_API_KEY','OPENAI_BASE_URL','SESSION_BRIEF_WORKSPACE_IDS','PIPELINE_KEY_PREFIX','NODE_TLS_REJECT_UNAUTHORIZED','NODE_EXTRA_CA_CERTS','SESSION_BRIEF_BATCH','SESSION_BRIEF_GLOBAL_DAILY_CAP','SESSION_BRIEF_SESSION_DAILY_CAP']:
            s=self.selected();s['components']['session-brief']['env']=[{'name':name,'value':'override'}];self.render(s,'manages' if name!='NODE_EXTRA_CA_CERTS' else 'manages')
        s=self.selected();s['extraEnv']=[{'name':'SESSION_BRIEF_ENABLED','value':'true'}];self.render(s,'manages')
        s=self.selected();s['podLabels']={'app.kubernetes.io/component':'unselected'};self.render(s,'selector labels')

    def env_of(self,pod):
        env=pod['containers'][0]['env'];names=[e['name'] for e in env]
        self.assertEqual(len(names),len(set(names)),'a duplicate env name breaks server-side apply')
        return {e['name']:e.get('value') for e in env}

    def test_base_url_defaults_leave_the_worker_on_the_hosted_endpoint(self):
        env=self.env_of(self.brief(self.render(self.selected())))
        self.assertNotIn('OPENAI_BASE_URL',env);self.assertEqual(env['ALLOW_IN_CLUSTER_HTTP'],'false')

    def test_base_url_and_in_cluster_http_render_on_session_brief_only(self):
        s=self.selected();s['nativeBrief'].update(baseUrl='http://llm-gateway.ai.svc:4000/v1',allowInClusterHttp=True)
        s['image']=deepcopy(s['nativeBrief']['image']);s['components']['referee']={'enabled':True}
        docs=self.render(s);pod=self.brief(docs);env=self.env_of(pod)
        self.assertEqual(env['OPENAI_BASE_URL'],'http://llm-gateway.ai.svc:4000/v1');self.assertEqual(env['ALLOW_IN_CLUSTER_HTTP'],'true')
        self.assertNotIn('OPENAI_BASE_URL',json.dumps(pod['initContainers']))
        checked=0
        for d in docs:
            if d['kind'] not in ('Deployment','Job') or d['spec']['template']['metadata']['labels'].get('app.kubernetes.io/component')=='session-brief':continue
            sibling=self.env_of(d['spec']['template']['spec']);checked+=1
            self.assertNotIn('OPENAI_BASE_URL',sibling);self.assertEqual(sibling['ALLOW_IN_CLUSTER_HTTP'],'false')
        self.assertGreater(checked,0)

    def test_top_level_in_cluster_http_keeps_applying_to_session_brief(self):
        s=self.selected();s['allowInClusterHttp']=True;s['nativeBrief']['baseUrl']='http://llm-gateway.ai.svc.cluster.local/v1'
        env=self.env_of(self.brief(self.render(s)))
        self.assertEqual(env['ALLOW_IN_CLUSTER_HTTP'],'true');self.assertEqual(env['OPENAI_BASE_URL'],'http://llm-gateway.ai.svc.cluster.local/v1')

    def test_https_base_url_needs_no_in_cluster_flag(self):
        for url in ['https://llm.example.com/v1','https://llm.example.com:8443/openai/v1/','https://gateway.ai.svc:8443/v1']:
            s=self.selected();s['nativeBrief']['baseUrl']=url
            env=self.env_of(self.brief(self.render(s)));self.assertEqual(env['OPENAI_BASE_URL'],url);self.assertEqual(env['ALLOW_IN_CLUSTER_HTTP'],'false')

    def test_refuses_base_urls_the_worker_would_refuse(self):
        for url,allow,message in [
            ('http://llm-gateway.ai.svc:4000/v1',False,'allowInClusterHttp'),
            ('http://llm.example.com/v1',True,'svc'),
            ('http://llm-gateway/v1',True,'svc'),
            ('http://llm-gateway.ai/v1',True,'svc'),
            ('http://a.b.c.svc/v1',True,'svc'),
            ('http://llm-gateway.ai.svc.evil.example/v1',True,'svc'),
            ('http://10.0.0.1:4000/v1',True,'svc'),
            ('http://localhost:4000/v1',True,'svc'),
            ('http://llm-gateway.ai.svc:99999/v1',True,'svc'),
            ('http://u:p@llm-gateway.ai.svc:4000/v1',True,'svc'),
            ('http://llm-gateway.ai.svc:4000/v1?x=1',True,'svc'),
            ('https://u:p@llm.example.com/v1',False,'credentials'),
            ('https://llm.example.com/v1?x=1',False,'credentials'),
            ('https://llm.example.com/v1#frag',False,'credentials'),
            ('https://llm.example.com:0/v1',False,'credentials'),
            ('https://llm.example.com/v1 ',False,'credentials'),
            ('ftp://llm.example.com/v1',False,'absolute'),
            ('llm.example.com/v1',False,'absolute'),
            ('HTTPS://llm.example.com/v1',False,'absolute'),
            (42,False,'must be a string')]:
            s=self.selected();s['nativeBrief'].update(baseUrl=url,allowInClusterHttp=allow);self.render(s,message)
        s=self.selected();s['nativeBrief']['allowInClusterHttp']='true';self.render(s,'must be a boolean')

    def test_base_url_settings_require_the_native_worker(self):
        self.render({'nativeBrief':{'baseUrl':'https://llm.example.com/v1'}},'requires nativeBrief.enabled')
        self.render({'nativeBrief':{'allowInClusterHttp':True}},'requires nativeBrief.enabled')

    def test_in_cluster_http_flag_cannot_be_set_through_env(self):
        s=self.selected();s['components']['session-brief']['env']=[{'name':'ALLOW_IN_CLUSTER_HTTP','value':'true'}];self.render(s,'must not set ALLOW_IN_CLUSTER_HTTP')
        s=self.selected();s['extraEnv']=[{'name':'ALLOW_IN_CLUSTER_HTTP','value':'true'}];self.render(s,'must not set ALLOW_IN_CLUSTER_HTTP')

    def test_openai_policy_refuses_disabled_or_empty_wildcard_rules(self):
        for peers in [[],[{}],[{'namespaceSelector':{}}],[{'namespaceSelector':{'matchLabels':{}}}],[{'ports':[443]}]]:
            s=self.selected();s['nativeBrief']['openaiEgress']['to']=peers;self.render(s,'openaiEgress')
        s=self.selected();s['networkPolicy']['enabled']=False;self.render(s,'networkPolicy.enabled')
        s=self.selected();s['nativeBrief']['openaiEgress']['enabled']=False;self.render(s,'openaiEgress')

    def test_actual_preflight_accepts_pinned_public_ca_and_refuses_url_hash_and_private_key(self):
        script=self.brief(self.render(self.selected()))['initContainers'][0]['args'][0]
        # Public certificates from the installed Node trust set: no private key is created.
        cert=subprocess.check_output(['node','-e',"const t=require('node:tls'),c=require('node:crypto');console.log(t.rootCertificates.find(p=>{const x=new c.X509Certificate(p);return x.ca&&Date.parse(x.validFrom)<Date.now()&&Date.parse(x.validTo)>Date.now()}))"],text=True)
        with tempfile.TemporaryDirectory()as t:
            f=Path(t)/'verified-ca.crt';source=Path(t)/'source-ca.crt';source.write_text(cert)
            env={**os.environ,'NATIVE_BRIEF_CA_FILE':str(f),'NATIVE_BRIEF_CA_SOURCE':str(source),'NATIVE_BRIEF_CA_SHA256':hashlib.sha256(source.read_bytes()).hexdigest(),'HOOPDB_URL':f'postgresql://reader@postgres/hoopdb?sslmode=verify-full&sslrootcert={f}'}
            def execute(e,clear=True):
                if clear:f.unlink(missing_ok=True)
                return subprocess.run(['node','-e',script],env=e,capture_output=True,text=True)
            self.assertEqual(execute(env).returncode,0);self.assertEqual(f.read_bytes(),source.read_bytes());self.assertEqual(f.stat().st_mode&0o777,0o440)
            self.assertEqual(execute(env,clear=False).returncode,0) # ordinary same-Pod init retry
            f.unlink();f.write_text('divergent');self.assertNotEqual(execute(env,clear=False).returncode,0);self.assertEqual(f.read_text(),'divergent')
            f.unlink();f.symlink_to(source);self.assertNotEqual(execute(env,clear=False).returncode,0);self.assertTrue(f.is_symlink());f.unlink()
            self.assertEqual(execute(env).returncode,0)
            original=f.read_bytes();source.write_text('not a certificate');self.assertEqual(f.read_bytes(),original);source.write_text(cert)
            for delta in [{'NATIVE_BRIEF_CA_SHA256':'0'*64},{'HOOPDB_URL':env['HOOPDB_URL'].replace('verify-full','require')},{'HOOPDB_URL':env['HOOPDB_URL']+'&sslmode=disable'},{'HOOPDB_URL':env['HOOPDB_URL']+'&uselibpqcompat=true'},{'HOOPDB_URL':env['HOOPDB_URL'].replace(str(f),'/other/ca.crt')}]:
                r=execute({**env,**delta});self.assertNotEqual(r.returncode,0);self.assertNotIn(env['HOOPDB_URL'],r.stderr);self.assertFalse(f.exists())
            raw=bytearray(cert.encode('ascii'));offset=raw.index(b'\n')+1;raw[offset]|=128;source.write_bytes(raw)
            self.assertNotEqual(execute({**env,'NATIVE_BRIEF_CA_SHA256':hashlib.sha256(source.read_bytes()).hexdigest()}).returncode,0)
            source.write_text(cert+'-----BEGIN PRIVATE KEY-----\nAA==\n-----END PRIVATE KEY-----\n')
            r=execute({**env,'NATIVE_BRIEF_CA_SHA256':hashlib.sha256(source.read_bytes()).hexdigest()});self.assertNotEqual(r.returncode,0)

if __name__=='__main__':unittest.main()
