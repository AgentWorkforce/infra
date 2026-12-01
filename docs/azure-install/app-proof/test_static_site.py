import hashlib
import os
import io
from contextlib import redirect_stderr
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
import static_site as m
import static_storage as storage
from copy import deepcopy


class CustodyTest(unittest.TestCase):
    def setUp(self):
        self.t = tempfile.TemporaryDirectory(); self.addCleanup(self.t.cleanup)
        self.root = Path(self.t.name).resolve(); self.store = SimpleNamespace(folder=self.root)
        self.approval = {'run':'synthetic','view':{'actual':'public'},'creatorEvidence':[]}
        for name, value in [('parent201',{}),('node-birth',{}),('cluster201',{}),('root-creator-inventory.json',{'schema':'root-observed-static-site-creator-inventory/v1','run':'synthetic','view':{'actual':'public'}})]:
            p = self.root/name; p.write_text(json.dumps(value)); self.approval['creatorEvidence'].append({'path':str(p),'sha256':hashlib.sha256(p.read_bytes()).hexdigest()})
        self.path = self.root/'root-static-baseline.json'; self.save()
    def save(self):
        self.path.write_text(json.dumps(self.approval)); self.sha = hashlib.sha256(self.path.read_bytes()).hexdigest()
    def test_nonroot_custody_refuses_independently_of_runner_uid(self):
        original=Path.lstat
        def nonroot(path):
            fields=list(original(path));fields[4]=1001
            return os.stat_result(fields)
        with patch.object(Path,'lstat',nonroot):
            with self.assertRaisesRegex(ValueError,'^unsafe custody$'):m.read_baseline_document(self.store,str(self.path),self.sha)
    def test_cli_refusal_codes_are_allowlisted_and_never_raw_messages(self):
        for message,code in [('static_birth_reconciliation_required','static_birth_reconciliation_required'),('static_inspection_expired','static_inspection_expired'),('provider-secret-diagnostic','static_site_refused')]:
            err=io.StringIO()
            with patch.object(m,'main',side_effect=ValueError(message)),redirect_stderr(err):result=m.cli()
            self.assertEqual(result,1);self.assertEqual(err.getvalue(),'static site refused: '+code+'\n')
            self.assertNotIn('provider-secret-diagnostic',err.getvalue())

    def test_exact_paths_hashes_and_bound_inventory_with_simulated_root_metadata(self):
        # Root ownership is simulated only here; no live/root file or authority is authored.
        with patch.object(m,'protected') as check:
            self.assertEqual(m.read_baseline_document(self.store,str(self.path),self.sha),self.approval)
            self.assertEqual(check.call_count,6)
            with self.assertRaisesRegex(ValueError, '^static_baseline_hash$'): m.read_baseline_document(self.store,str(self.path),'0'*64)
            with self.assertRaisesRegex(ValueError, '^static_approval_path$'): m.read_baseline_document(self.store,str(self.root.parent/'other.json'),self.sha)
            link = self.root/'alias'; link.symlink_to(self.path)
            with self.assertRaisesRegex(ValueError, '^static_approval_path$'): m.read_baseline_document(self.store,str(link),self.sha)
    def test_creator_mismatch_or_foreign_parent_refuses(self):
        with patch.object(m,'protected'):
            self.approval['view'] = {'foreign':'view'}; self.save()
            with self.assertRaisesRegex(ValueError, '^static_creator_inventory_binding$'): m.read_baseline_document(self.store,str(self.path),self.sha)
            self.approval['creatorEvidence'][0]['path'] = '/etc/shadow'; self.save()
            with self.assertRaisesRegex(ValueError, '^static_creator_evidence_path$'): m.read_baseline_document(self.store,str(self.path),self.sha)
    def test_missing_creator_or_hash_tamper_refuses(self):
        with patch.object(m,'protected'):
            self.approval['creatorEvidence'].pop(); self.save()
            with self.assertRaisesRegex(ValueError, '^static_creator_evidence_set$'): m.read_baseline_document(self.store,str(self.path),self.sha)
            self.setUp(); (self.root/'parent201').write_text('tampered')
            with self.assertRaisesRegex(ValueError, '^static_creator_evidence_hash$'): m.read_baseline_document(self.store,str(self.path),self.sha)

    def coherent_creator(self, cluster_name='cluster201', cluster_uid='uid'):
        from test_static_storage import StaticTest
        f=StaticTest('test_three_disk_registration_then_guard_cleanup');f.setUp()
        f.store.folder=self.root
        values={name:deepcopy(snapshot['document']) for name,snapshot in f.creator_evidence.items()}
        values[cluster_name]=values.pop('cluster201');values[cluster_name]['uid']=cluster_uid
        refs=[]
        for name,value in values.items():
            path=self.root/name;path.write_bytes(storage.wire(value))
            refs.append({'path':str(path),'sha256':hashlib.sha256(path.read_bytes()).hexdigest()})
        self.approval=dict(schema='root-reviewed-static-site-baseline/v1',rootApproved=True,
                           run=f.plan.run,policySha256=storage.digest(storage.policy(f.plan)),
                           view=deepcopy(f.view),creatorEvidence=refs)
        self.save()
        return f

    def test_baseline_consumes_only_exact_referenced_cluster_evidence(self):
        for selected_uid,alternate_uid,accepted in [('uid','foreign',True),('foreign','uid',False)]:
            with self.subTest(selected_uid=selected_uid):
                f=self.coherent_creator('cluster-get-identity',selected_uid)
                # This optional file is deliberately NOT in creatorEvidence.
                (self.root/'cluster201').write_text(json.dumps({'cluster':f.c,'uid':alternate_uid}))
                f.store.rows['cluster201']={'cluster':f.c,'uid':alternate_uid}
                with patch.object(m,'protected'):
                    approval,snapshots=m.read_baseline_bundle(f.store,str(self.path),self.sha)
                if accepted:
                    result=storage.baseline(f,f.plan,approval,creator_evidence=snapshots)
                    self.assertEqual(result['creatorEvidence'],approval['creatorEvidence'])
                else:
                    with self.assertRaisesRegex(ValueError,'^static_creator_identity$'):
                        storage.baseline(f,f.plan,approval,creator_evidence=snapshots)

    def test_real_cli_carries_verified_bytes_without_reopening_creator_files(self):
        f=self.coherent_creator();f.store.rows.pop('static-baseline')
        class LockedStore(type(f.store)):
            def lock(self):
                from contextlib import nullcontext
                return nullcontext()
        f.store.__class__=LockedStore
        def adapter(*args):
            # Between verification and baseline, every file changes. Only the
            # already captured approved snapshots may determine this baseline.
            for r in self.approval['creatorEvidence']:Path(r['path']).write_text('{"substituted":true}')
            return f
        original=Path.read_bytes;reads=[]
        def read(path):
            if path.name in ('parent201','cluster201','node-birth','root-creator-inventory.json'):
                reads.append(path.name)
            return original(path)
        with patch.object(m,'protected'),patch.object(m,'subscription',return_value=f.plan.subscription), \
             patch.object(m,'Store',return_value=f.store),patch.object(m,'Arm',return_value=None), \
             patch.object(m,'Adapter',side_effect=adapter),patch.object(Path,'read_bytes',read), \
             patch('sys.argv',['static_site.py','baseline',f.plan.run,'--baseline',str(self.path),'--sha256',self.sha]):
            m.main()
        self.assertEqual(sorted(reads),['cluster201','node-birth','parent201','root-creator-inventory.json'])
        self.assertEqual(f.store.read('static-baseline')['creatorEvidence'],self.approval['creatorEvidence'])

    def test_captured_raw_or_parsed_substitution_and_missing_snapshots_refuse(self):
        f=self.coherent_creator()
        with patch.object(m,'protected'):
            approval,snapshots=m.read_baseline_bundle(f.store,str(self.path),self.sha)
        for changed,code in [('document','static_creator_snapshot_changed'),('raw','static_creator_evidence_hash')]:
            with self.subTest(changed=changed):
                altered=deepcopy(snapshots)
                altered['cluster201'][changed]=({'cluster':f.c,'uid':'foreign'} if changed=='document' else b'{"uid":"foreign"}')
                with self.assertRaisesRegex(ValueError,'^'+code+'$'):
                    storage.baseline(f,f.plan,approval,creator_evidence=altered)
        with self.assertRaisesRegex(ValueError,'^static_creator_snapshots$'):
            storage.baseline(f,f.plan,approval)

if __name__ == '__main__': unittest.main()
