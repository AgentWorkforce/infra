from copy import deepcopy
from uuid import uuid4
import unittest
from contextlib import nullcontext
from guard import Plan, guarded_cleanup
import static_storage as s


class MemoryStore:
    def __init__(self): self.rows = {}
    def read(self, k):
        if k not in self.rows: raise FileNotFoundError(k)
        return deepcopy(self.rows[k])
    def put(self, k, v):
        if k in self.rows and self.rows[k] != v: raise ValueError('immutable collision')
        self.rows[k] = deepcopy(v)


class StaticTest(unittest.TestCase):
    def setUp(self):
        self.plan = Plan('00000000-0000-4000-8000-000000000001', 'araz0000000000abcd', 'araz0000000000abcd')
        p, c, n = self.plan.paths(); self.p, self.c, self.n = p, c, n
        self.view = dict(parent=dict(id=p, birth='pb', run=self.plan.run, inventory={c:'uid'}, inventoryComplete=True),
                         cluster=dict(id=c, uid='uid', nodes=n, run=self.plan.run),
                         nodes=dict(id=n, birth='nb', managedBy=c, tags={}, inventory={}, inventoryComplete=True))
        self.store = MemoryStore(); self.objects = {}; self.puts = []; self.deletes = []; self.receipt = None
        self.store.put('static-policy', s.policy(self.plan)); self.store.put('create-intent', {'started': 1000})
        self.store.put('parent201', {'id':p,'birth':'pb'})
        self.store.put('cluster201', {'cluster':c,'uid':'uid'})
        self.store.put('node-birth', {'birth':'nb'})
        self.store.put('node-inventory', self.view['nodes']['inventory'])
        creator_documents = {name:self.store.read(name) for name in ('parent201', 'cluster201', 'node-birth')}
        creator_documents['root-creator-inventory.json'] = dict(schema='root-observed-static-site-creator-inventory/v1', run=self.plan.run, view=deepcopy(self.view))
        self.creator_evidence = {name:dict(raw=s.wire(value), document=deepcopy(value)) for name,value in creator_documents.items()}
        approval = dict(schema='root-reviewed-static-site-baseline/v1', rootApproved=True, run=self.plan.run,
                        policySha256=s.digest(s.policy(self.plan)), view=deepcopy(self.view),
                        creatorEvidence=[{'path':'/synthetic/'+name, 'sha256':s.digest(value)} for name,value in creator_documents.items()])
        self.store.put('static-baseline', s.baseline(self, self.plan, approval, creator_evidence=self.creator_evidence))
    def read(self, plan): return deepcopy(self.view)
    def items(self, group): return deepcopy(self.view['nodes']['inventory'])
    def get(self, path, api): return deepcopy(self.objects.get(path))
    def put(self, path, api, body, request):
        self.puts.append(path)
        obj = deepcopy(body); obj['id'] = path
        obj['properties'].update(uniqueId=str(uuid4()), provisioningState='Succeeded', timeCreated='1970-01-01T00:21:40Z')
        self.objects[path] = obj
        key = self.n+'/providers/'+path.split('/providers/')[1].lower()
        self.view['nodes']['inventory'][key] = '1970-01-01T00:21:40Z'
    def create(self, put=None): return s.create(self, self.plan, self.store, put or self.put, clock=lambda:1300, armed=lambda:True)
    def test_three_disk_registration_then_guard_cleanup(self):
        r = self.create(); self.assertEqual(len(self.puts), 3); self.assertTrue(r['applicationPvcAllowed'])
        expected = s.reconcile(self, self.plan, self.store, clock=lambda:1300)
        j = dict(parent201=dict(status=201,id=self.p,run=self.plan.run,previouslyAbsent=True,birth='pb'),
                 intent=dict(cluster=self.c,parent=self.p,nodes=self.n,run=self.plan.run,operation='op'),
                 providerBirth=dict(cluster=self.c,nodes=self.n,operation='op',uid='uid',nodeBirth='nb'),
                 parentInventory={self.c:'uid'},nodeInventory=expected)
        guarded_cleanup(self, self.plan, j)
        self.assertEqual(self.deletes, [self.p, self.n])
    def single_operator(self, plan): return nullcontext()
    def checkpoint(self, r): self.receipt = r
    def previous_checkpoint(self): return self.receipt
    def delete_and_wait(self, path):
        self.deletes.append(path)
        if path == self.p: self.view.update(parent=None,cluster=None)
        else: self.view['nodes'] = None
    def test_crash_after_intent_before_put_never_retries(self):
        def crash(*args): raise RuntimeError('synthetic crash')
        with self.assertRaises(RuntimeError): self.create(crash)
        with self.assertRaises(ValueError): self.create()
        self.assertEqual(self.puts, [])
        self.assertNotIn('static-ready', self.store.rows)
    def test_lost_ack_get_reconciles_no_second_put(self):
        def lost(*args): self.put(*args); raise TimeoutError()
        self.create(lost); self.assertEqual(len(self.puts), 3)
        self.create(); self.assertEqual(len(self.puts), 3)
    def test_crash_after_put_before_birth_cleanup_get_only(self):
        def crash(*args): self.put(*args); raise RuntimeError('synthetic crash')
        with self.assertRaises(RuntimeError): self.create(crash)
        expected = s.reconcile(self,self.plan,self.store,clock=lambda:1300)
        self.assertEqual(len(expected),1); self.assertEqual(len(self.puts),1)
        self.assertNotIn('static-ready',self.store.rows)
        self.create(); self.assertEqual(len(self.puts),3)
    def test_unknown_disk_and_fourth_disk_refuse(self):
        self.create(); self.view['nodes']['inventory'][self.n+'/providers/microsoft.compute/disks/foreign'] = 'T'
        with self.assertRaisesRegex(ValueError,'foreign_inventory'): s.reconcile(self,self.plan,self.store,clock=lambda:1300)
        self.assertFalse(self.deletes)
    def test_changed_birth_profile_nonce_size_sku_import_cluster_refuse(self):
        self.create(); path = self.puts[0]; saved = deepcopy(self.objects[path])
        changes = [('tags','guardStaticRequest','foreign'),('properties','uniqueId',str(uuid4())),
                   ('properties','diskSizeGB',33),('sku','name','Premium_LRS'),
                   ('properties','creationData',{'createOption':'Import'}),('properties','timeCreated','1970-01-01T00:10:00Z')]
        for group, key, value in changes:
            with self.subTest(key=key):
                self.objects[path] = deepcopy(saved); self.objects[path][group][key] = value
                with self.assertRaises(ValueError): s.reconcile(self,self.plan,self.store,clock=lambda:1300)
        self.objects[path] = saved; self.view['cluster']['uid'] = 'foreign'
        with self.assertRaises(ValueError): s.reconcile(self,self.plan,self.store,clock=lambda:1300)
    def test_collision_missing_baseline_or_disabled_guard_no_put(self):
        p = s.policy(self.plan)['slots'][0]['id']; self.objects[p] = {'foreign':True}
        with self.assertRaises(ValueError): self.create()
        self.assertFalse(self.puts)
        self.objects.clear(); del self.store.rows['static-baseline']
        with self.assertRaises(FileNotFoundError): self.create()
        self.assertFalse(self.puts)
    def test_fsync_boundary_crashes_are_reconciled_without_replay(self):
        # Each durable birth/ready boundary is exercised before and after persistence.
        for key in ('static-birth-pg1','static-birth-pg2','static-birth-relaycast','static-ready'):
            for after in (False, True):
                with self.subTest(key=key, after=after):
                    self.setUp(); original = self.store.put
                    def crash(k,v):
                        if k == key:
                            if after: original(k,v)
                            raise RuntimeError('synthetic fsync boundary')
                        original(k,v)
                    self.store.put = crash
                    with self.assertRaises(RuntimeError): self.create()
                    count = len(self.puts); self.store.put = original
                    s.reconcile(self,self.plan,self.store,clock=lambda:1300)
                    self.assertEqual(len(self.puts),count)
                    self.create(); self.assertEqual(len(self.puts),3)

    def test_birth_list_disagreement_missing_anchor_and_original_removal_refuse(self):
        def inconsistent(*args):
            self.put(*args)
            self.view['nodes']['inventory'][next(reversed(self.view['nodes']['inventory']))] = '1970-01-01T00:21:41Z'
        with self.assertRaisesRegex(ValueError,'inventory_birth'): self.create(inconsistent)
        self.setUp(); self.view['nodes'] = None
        with self.assertRaises(ValueError): self.create()
        self.assertFalse(self.puts)
        self.setUp(); del self.view['parent']['inventory'][self.c]
        with self.assertRaisesRegex(ValueError,'original_inventory_removed'): self.create()
        self.assertFalse(self.puts)

    def test_inspection_is_fresh_live_evidence_not_ready_marker_alone(self):
        self.create(); obs = s.inspect_ready(self,self.plan,self.store,clock=lambda:1300)
        self.assertFalse(obs['rootAttested']); self.assertEqual(obs['dataDiskCount'],3)
        self.view.update(parent=None,cluster=None,nodes=None); self.objects.clear()
        with self.assertRaises(ValueError): s.inspect_ready(self,self.plan,self.store,clock=lambda:1300)
        self.setUp(); self.create(); self.store.put('delete-parent',{'path':self.p})
        with self.assertRaises(ValueError): s.inspect_ready(self,self.plan,self.store,clock=lambda:1300)

    def test_real_partial_path_rechecks_disk_uid_before_delete(self):
        from test_partial import PartialTest
        from uuid import uuid4
        self.create()
        other = PartialTest('test_parent_only'); other.setUp()
        try:
            other.a.static_expected = {}
            calls = []
            def fresh_read(plan):
                calls.append(1)
                # Drift between two ownership sweeps, keeping list timestamp intact.
                if len(calls) == 2:
                    self.objects[self.puts[0]]['properties']['uniqueId'] = str(uuid4())
                s.recheck_disks(self,self.plan,self.store,clock=lambda:1300)
            other.a.read = fresh_read
            with self.assertRaisesRegex(ValueError,'registered_birth_changed'): other.run_guard()
            self.assertEqual(len(calls),2)
            other.arm.call.assert_not_called()
        finally: other.doCleanups()

    def test_creation_window_is_rechecked_after_reads_and_durable_intent(self):
        for change in ('clock','armed'):
            with self.subTest(change=change):
                self.setUp(); clock=[1300]; active=[True];original=self.store.put
                def persist(key,value):
                    original(key,value)
                    if key=='static-intent-pg1':
                        if change=='clock':clock[0]=self.store.read('create-intent')['started']+21600-299
                        else:active[0]=False
                self.store.put=persist
                with self.assertRaisesRegex(ValueError,'^static_creation_window$'):
                    s.create(self,self.plan,self.store,self.put,clock=lambda:clock[0],armed=lambda:active[0])
                self.assertIn('static-intent-pg1',self.store.rows);self.assertEqual(self.puts,[])

    def test_readonly_absent_pending_intent_refuses_without_persistence(self):
        def crash(*args):raise RuntimeError('synthetic pre-PUT crash')
        with self.assertRaises(RuntimeError):self.create(crash)
        before=deepcopy(self.store.rows)
        with self.assertRaisesRegex(ValueError,'^static_birth_reconciliation_required$'):
            s.reconcile(self,self.plan,self.store,clock=lambda:1300,persist=False)
        self.assertEqual(self.store.rows,before);self.assertFalse(self.puts)
        self.assertEqual(s.reconcile(self,self.plan,self.store,clock=lambda:1300),{})
        self.assertFalse(self.puts)

    def test_inspect_final_get_revalidates_birth_and_profile_readonly(self):
        for change in ('uid','sku'):
            with self.subTest(change=change):
                self.setUp();self.create();original=StaticTest.get.__get__(self,StaticTest);calls=[0];path=self.puts[0];before=deepcopy(self.store.rows)
                def get(resource,api):
                    if resource==path:
                        calls[0]+=1
                        if calls[0]==3:
                            if change=='uid':self.objects[path]['properties']['uniqueId']=str(uuid4())
                            else:self.objects[path]['sku']['name']='Premium_LRS'
                    return original(resource,api)
                self.get=get
                with self.assertRaisesRegex(ValueError,'static_registered_birth_changed|static_disk_profile'):
                    s.inspect_ready(self,self.plan,self.store,clock=lambda:1300)
                self.assertEqual(self.store.rows,before);self.assertEqual(len(self.puts),3)
                self.get=original

    def test_registered_disk_404_requires_exact_recorded_parent_or_nodes_delete(self):
        self.create();path=self.puts[0];self.objects.pop(path);before=deepcopy(self.store.rows)
        with self.assertRaisesRegex(ValueError,'^static_registered_disk_missing$'):
            s.recheck_disks(self,self.plan,self.store,clock=lambda:1300)
        self.assertEqual(self.store.rows,before)
        targets = {'delete-parent':self.p, 'delete-nodes':self.n}
        targets.update({f'partial-delete-{group}-{i}':path for group,path in (('parent',self.p),('nodes',self.n)) for i in range(3)})
        for key, target in targets.items():
            with self.subTest(key=key):
                self.store.rows=deepcopy(before);self.store.put(key,{'path':target})
                s.recheck_disks(self,self.plan,self.store,clock=lambda:1300)
        self.store.rows=deepcopy(before)
        self.store.put('delete-parent',{'path':self.p});self.store.put('partial-delete-nodes-0',{'path':self.n})
        s.recheck_disks(self,self.plan,self.store,clock=lambda:1300)
        for key, target in list(targets.items()) + [('partial-delete-nodes-3',self.n)]:
            for bad_path in ('/foreign', self.p if target==self.n else self.n):
                with self.subTest(key=key,bad_path=bad_path):
                    self.store.rows=deepcopy(before);self.store.put(key,{'path':bad_path})
                    with self.assertRaisesRegex(ValueError,'^static_registered_disk_missing$'):
                        s.recheck_disks(self,self.plan,self.store,clock=lambda:1300)
        self.store.rows=deepcopy(before);self.store.put('delete-parent',{'path':self.p});self.store.put('delete-nodes',{'path':self.p})
        with self.assertRaisesRegex(ValueError,'^static_registered_disk_missing$'):
            s.recheck_disks(self,self.plan,self.store,clock=lambda:1300)

    def test_registered_inventory_complete_until_exact_parent_delete(self):
        self.create(); self.view['nodes']['inventory'].pop(next(iter(self.view['nodes']['inventory'])))
        # Exact GET still identifies the registered disk; list omission alone
        # must fail before any parent-delete journal can relax completeness.
        s.recheck_disks(self,self.plan,self.store,clock=lambda:1300)
        before=deepcopy(self.store.rows)
        with self.assertRaisesRegex(ValueError,'^static_original_inventory_removed$'):
            s.verify_view(self.read(self.plan),self.plan,self.store,allow_pending=True)
        for key in ('delete-parent','partial-delete-parent-0','partial-delete-parent-1','partial-delete-parent-2'):
            with self.subTest(key=key):
                self.store.rows=deepcopy(before);self.store.put(key,{'path':self.p})
                s.verify_view(self.read(self.plan),self.plan,self.store,allow_pending=True)
                self.store.rows=deepcopy(before);self.store.put(key,{'path':'/foreign'})
                with self.assertRaisesRegex(ValueError,'^static_original_inventory_removed$'):
                    s.verify_view(self.read(self.plan),self.plan,self.store,allow_pending=True)
        self.store.rows=deepcopy(before);self.store.put('delete-parent',{'path':self.p});self.store.put('partial-delete-parent-0',{'path':self.n})
        with self.assertRaisesRegex(ValueError,'^static_original_inventory_removed$'):
            s.verify_view(self.read(self.plan),self.plan,self.store,allow_pending=True)
        self.store.rows=deepcopy(before);self.store.put('delete-nodes',{'path':self.n})
        with self.assertRaisesRegex(ValueError,'^static_original_inventory_removed$'):
            s.verify_view(self.read(self.plan),self.plan,self.store,allow_pending=True)
        self.store.rows=deepcopy(before);self.store.put('delete-parent',{'path':self.p,'unexpected':True})
        with self.assertRaisesRegex(ValueError,'^static_original_inventory_removed$'):
            s.verify_view(self.read(self.plan),self.plan,self.store,allow_pending=True)
        # The inherited parent-already-absent orphan branch is unchanged;
        # its outer guard still validates the original ownership relationship.
        self.store.rows=deepcopy(before);self.view['parent']=None
        s.verify_view(self.read(self.plan),self.plan,self.store,allow_pending=True)

    def test_unregistered_pending_slot_is_not_required_in_complete_inventory(self):
        def crash(*args):raise RuntimeError('synthetic pre-PUT crash')
        with self.assertRaisesRegex(RuntimeError,'pre-PUT crash'):self.create(crash)
        before=deepcopy(self.store.rows)
        s.verify_view(self.read(self.plan),self.plan,self.store,allow_pending=True)
        self.assertEqual(self.store.rows,before);self.assertFalse(self.puts)

    def test_static_manifest_candidate_maps_exact_claims_no_dynamic_provisioner(self):
        from static_manifests import build
        r = self.create(); out = build(self.plan,r,str(uuid4()),str(uuid4()))
        self.assertFalse(out['rootApproved'])
        self.assertEqual(out['objects'][0]['provisioner'],'kubernetes.io/no-provisioner')
        pvs = out['objects'][1:]
        self.assertEqual([p['spec']['claimRef']['name'] for p in pvs],list(s.CLAIMS))
        self.assertEqual([p['spec']['csi']['volumeHandle'] for p in pvs],self.puts)
        self.assertTrue(all(p['spec']['persistentVolumeReclaimPolicy']=='Retain' for p in pvs))
        self.assertEqual(out['cnpgStorage']['pvcTemplate']['resources']['requests']['storage'],'32Gi')
        self.assertEqual(out['relaycastPvcSpec']['volumeName'],pvs[2]['metadata']['name'])
        self.assertEqual(out['requiredPostBindChecks']['registeredDiskBirths'],
                         [{k:d[k] for k in ('id','slot','uniqueId','createdAt','inventoryCreatedTime')}
                          for d in r['disks']])
        self.assertTrue(all(pv['spec']['capacity'] == {'storage':'32Gi'} and
                            pv['spec']['nodeAffinity']['required']['nodeSelectorTerms'][0]['matchExpressions'][0]['values'] == ['eastus2-1']
                            for pv in pvs))
        bad = deepcopy(r); bad['disks'][2] = deepcopy(bad['disks'][0])
        with self.assertRaises(ValueError): build(self.plan,bad,str(uuid4()),str(uuid4()))

    def test_baseline_and_managedby_only_refuse(self):
        b = self.store.read('static-baseline'); a = dict(schema='root-reviewed-static-site-baseline/v1',rootApproved=True,run=self.plan.run,policySha256=s.digest(s.policy(self.plan)),view=deepcopy(b['view']),creatorEvidence=b['creatorEvidence'])
        self.view['nodes']['birth'] = 'managedBy-only'; a['view'] = deepcopy(self.view)
        name = 'root-creator-inventory.json'; value = self.creator_evidence[name]['document']; value['view'] = deepcopy(self.view)
        self.creator_evidence[name]['raw'] = s.wire(value)
        next(r for r in a['creatorEvidence'] if r['path'].endswith('/'+name))['sha256'] = s.digest(value)
        with self.assertRaisesRegex(ValueError, '^static_baseline_identity$'): s.baseline(self,self.plan,a,creator_evidence=self.creator_evidence)
        self.assertFalse(self.puts)

    def skewed_put(self, created, inventory=None):
        def put(*args):
            self.put(*args)
            self.objects[args[0]]['properties']['timeCreated'] = created
            key = self.n+'/providers/'+args[0].split('/providers/')[1].lower()
            self.view['nodes']['inventory'][key] = inventory or created
        return put

    def test_symmetric_birth_tolerance_get_and_inventory_at_fractional_start(self):
        # Local intent start1000; provider fractional timestamps may precede it
        # slightly, but both GET and list must identify exactly the same birth.
        for created in ('1970-01-01T00:16:39.5Z', '1970-01-01T00:15:40Z', '1970-01-01T00:17:40Z'):
            with self.subTest(created=created):
                self.setUp()
                s.create(self,self.plan,self.store,self.skewed_put(created),clock=lambda:1000,armed=lambda:True)
                self.assertEqual(len(self.puts),3)
                self.assertEqual(self.store.read('static-birth-pg1')['inventoryCreatedTime'],created)
        for created in ('1970-01-01T00:15:39.5Z', '1970-01-01T00:17:40.5Z'):
            with self.subTest(created=created):
                self.setUp()
                with self.assertRaisesRegex(ValueError,'^static_disk_time$'):
                    s.create(self,self.plan,self.store,self.skewed_put(created),clock=lambda:1000,armed=lambda:True)
                self.assertEqual(len(self.puts),1);self.assertNotIn('static-birth-pg1',self.store.rows)

    def test_reconcile_fractional_birth_and_exact_inventory_agreement(self):
        created = '1970-01-01T00:16:39.5Z'
        def crash(*args):
            self.skewed_put(created)(*args)
            raise RuntimeError('synthetic after PUT')
        with self.assertRaisesRegex(RuntimeError,'synthetic after PUT'):
            s.create(self,self.plan,self.store,crash,clock=lambda:1000,armed=lambda:True)
        s.reconcile(self,self.plan,self.store,clock=lambda:1000)
        self.assertEqual(self.store.read('static-birth-pg1')['inventoryCreatedTime'],created)
        self.assertEqual(len(self.puts),1)
        self.setUp()
        with self.assertRaisesRegex(ValueError,'^static_inventory_birth$'):
            s.create(self,self.plan,self.store,self.skewed_put(created,'1970-01-01T00:16:40Z'),clock=lambda:1000,armed=lambda:True)

    def test_extra_disk_tag_is_not_an_ownership_exception(self):
        def tagged(*args):
            self.put(*args);self.objects[args[0]]['tags']['externalPolicyTag']='extra'
        with self.assertRaisesRegex(ValueError,'^static_disk_profile$'):self.create(tagged)
        self.assertNotIn('static-birth-pg1',self.store.rows)

if __name__ == '__main__': unittest.main()
