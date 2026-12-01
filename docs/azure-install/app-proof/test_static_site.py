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

if __name__ == '__main__': unittest.main()
