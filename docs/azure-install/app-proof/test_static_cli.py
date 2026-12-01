"""Real CLI orchestration with in-memory public provider fixtures only."""
from contextlib import nullcontext, redirect_stdout
from copy import deepcopy
import io
import json
from pathlib import Path
import tempfile
import subprocess
import unittest
from unittest.mock import patch

import app_cleanup as cli
import static_storage as storage
import test_static_storage as fixtures


class CliStore(fixtures.MemoryStore):
    def __init__(self, folder, rows):
        super().__init__()
        self.folder = folder
        for key, value in rows.items():
            self.put(key, value)

    def put(self, key, value):
        super().put(key, value)
        (self.folder / key).write_text(json.dumps(value))

    def lock(self):
        return nullcontext()


class StaticCliTest(unittest.TestCase):
    def setUp(self):
        self.fixture = fixtures.StaticTest('test_three_disk_registration_then_guard_cleanup')
        self.fixture.setUp()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.fixture.store = CliStore(Path(self.tmp.name), self.fixture.store.rows)
        self.fixture.check = False
        self.fixture.static_expected = None

    def run_cli(self, mode):
        f = self.fixture
        def adapter(plan, arm, store, check=False):
            self.assertEqual(plan.paths(), f.plan.paths())
            self.assertIs(store, f.store)
            f.check = check
            return f
        with patch.object(cli, 'subscription', return_value=f.plan.subscription), \
             patch.object(cli, 'Store', return_value=f.store), \
             patch.object(cli, 'Arm', return_value=None), \
             patch.object(cli, 'Adapter', side_effect=adapter), \
             patch('sys.argv', ['app_cleanup.py', mode, f.plan.run]), \
             redirect_stdout(io.StringIO()):
            cli.main()

    def crash_after_put(self):
        f = self.fixture
        def crash(*args):
            f.put(*args)
            raise RuntimeError('synthetic post-PUT crash')
        with self.assertRaisesRegex(RuntimeError, 'post-PUT crash'):
            f.create(crash)
        self.assertNotIn('static-birth-pg1', f.store.rows)

    def test_cli_register_three_then_seal_preserves_original_inventory(self):
        f = self.fixture
        original = deepcopy(f.store.read('node-inventory'))
        f.store.put('parent-inventory', f.view['parent']['inventory'])
        f.create()
        self.run_cli('seal')
        self.assertEqual(f.store.read('node-inventory'), original)
        self.assertEqual(len(f.store.read('sealed')['nodeInventory']), 3)
        self.assertEqual(f.store.read('sealed')['nodeInventory'], f.view['nodes']['inventory'])
        self.assertEqual(len(f.puts), 3)

    def test_cli_seal_refuses_durable_pending_intent_after_cutoff_without_put(self):
        f = self.fixture
        f.store.put('parent-inventory', f.view['parent']['inventory'])
        clock = [1300]; original = f.store.put
        def persist(key, value):
            original(key, value)
            if key == 'static-intent-pg1':
                clock[0] = f.store.read('create-intent')['started'] + 21600 - 299
        f.store.put = persist
        with self.assertRaisesRegex(ValueError, '^static_creation_window$'):
            storage.create(f, f.plan, f.store, f.put, clock=lambda:clock[0], armed=lambda:True)
        f.store.put = original
        before = deepcopy(f.store.rows)
        self.assertIn('static-intent-pg1', before); self.assertEqual(f.puts, [])
        for _ in range(2):
            with self.assertRaisesRegex(ValueError, '^static_birth_reconciliation_required$'):
                self.run_cli('seal')
            self.assertEqual(f.store.rows, before)
            self.assertNotIn('sealed', f.store.rows)
        # GET-only cleanup still accepts the unchanged original inventory; it
        # cannot abandon the intent, invent a birth or issue the missed PUT.
        self.assertEqual(storage.reconcile(f,f.plan,f.store,clock=lambda:1300), {})
        self.assertEqual(f.store.rows, before); self.assertEqual(f.puts, [])

    def test_cli_seal_reconciles_observed_pending_birth_without_second_put(self):
        f = self.fixture
        f.store.put('parent-inventory', f.view['parent']['inventory'])
        self.crash_after_put()
        self.run_cli('seal')
        self.assertEqual(len(f.puts), 1)
        self.assertIn('static-birth-pg1', f.store.rows)
        self.assertEqual(f.store.read('sealed')['nodeInventory'], f.view['nodes']['inventory'])
        self.assertEqual(len(f.store.read('sealed')['nodeInventory']), 1)

    def test_real_cli_unsealed_recheck_refuses_list_omission_before_delete(self):
        from unittest.mock import Mock
        f=self.fixture; uid='00000000-0000-4000-8000-000000000002'
        birth='1970-01-01T00:10:00Z'; parent_birth='req@1970-01-01T00:01:00+00:00'
        f.view['parent'].update(birth=parent_birth,inventory={f.c:uid});f.view['cluster']['uid']=uid;f.view['nodes']['birth']=birth
        f.store.rows['create-intent']=dict(parent=f.p,cluster=f.c,nodes=f.n,run=f.plan.run,absentIds=list(f.plan.paths()),started=0,parentRequest='req')
        f.store.rows['parent201']=dict(id=f.p,run=f.plan.run,status=201,previouslyAbsent=True,httpDate='Thu, 01 Jan 1970 00:01:00 GMT',birth=parent_birth)
        f.store.rows['cluster201'].update(uid=uid);f.store.rows['node-birth']={'birth':birth};f.store.rows['static-baseline']['view']=deepcopy(f.view)
        f.create(); f.parent,f.cluster,f.nodes=f.plan.paths();f.arm=Mock();f.arm.call.side_effect=RuntimeError('synthetic DELETE reached')
        def get(path,api):
            if path==f.p:return {'tags':{'runId':f.plan.run}}
            if path==f.c:return {'tags':{'runId':f.plan.run},'properties':{'resourceUID':uid,'nodeResourceGroup':f.n.split('/')[-1]}}
            if path==f.n:return {'managedBy':f.c,'systemData':{'createdAt':birth}}
            return deepcopy(f.objects.get(path))
        def items(path,partial=False):
            inventory=f.view['parent' if path==f.p else 'nodes']['inventory']
            return {k:{'runId':f.plan.run}for k in inventory}if partial else deepcopy(inventory)
        reads=[]; actual_read=cli.Adapter.read
        def read(plan):
            reads.append(1)
            if len(reads)==3:f.view['nodes']['inventory'].pop(next(iter(f.view['nodes']['inventory'])))
            return actual_read(f,plan)
        f.get=get;f.items=items;f.read=read
        with self.assertRaisesRegex(ValueError,'^static_original_inventory_removed$'):
            self.run_cli('apply')
        self.assertEqual(len(reads),3);f.arm.call.assert_not_called()
        self.assertEqual(len(f.objects),3);self.assertNotIn('partial-delete-parent-0',f.store.rows)

    def test_cli_check_does_not_reconcile_missing_birth_by_writing(self):
        self.crash_after_put()
        f = self.fixture
        before = deepcopy(f.store.rows)
        try:
            with self.assertRaisesRegex(ValueError, '^static_birth_reconciliation_required$'):
                self.run_cli('check')
        finally:
            self.assertEqual(f.store.rows, before)
        self.assertEqual(len(f.puts), 1)

    def test_inspect_is_observational_and_requires_prior_reconciliation(self):
        self.crash_after_put()
        f = self.fixture
        before = deepcopy(f.store.rows)
        try:
            with self.assertRaisesRegex(ValueError, '^static_birth_reconciliation_required$'):
                storage.inspect_ready(f, f.plan, f.store, clock=lambda: 1300)
        finally:
            self.assertEqual(f.store.rows, before)

    def test_ready_check_and_inspect_validate_without_journal_writes(self):
        f = self.fixture
        f.create()
        before = deepcopy(f.store.rows)
        expected = storage.reconcile(f, f.plan, f.store, clock=lambda: 1300, persist=False)
        observed = storage.inspect_ready(f, f.plan, f.store, clock=lambda: 1300)
        self.assertEqual(len(expected), 3)
        self.assertEqual(observed['dataDiskCount'], 3)
        self.assertFalse(observed['rootAttested'])
        self.assertEqual(f.store.rows, before)

    def test_offline_runner_never_installs_and_reports_missing_yaml(self):
        runner = Path(__file__).resolve().parents[3] / 'scripts/selfhost/tests/run-tests.sh'
        command = runner.read_text().split('# BEGIN SELFHOST_YAML_PREFLIGHT\n',1)[1].split('# END SELFHOST_YAML_PREFLIGHT',1)[0]
        root = Path(self.tmp.name); fake = root / 'python3'; log = root / 'calls'
        fake.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >>"$CALLS"\n'
                        '[ "$1" = -c ] || exit 77\nexit "$MISSING"\n')
        fake.chmod(0o700)
        for missing in (0, 1):
            with self.subTest(missing=missing):
                log.write_text('')
                result = subprocess.run(['/bin/bash','-c',command],env={'PATH':str(root),'CALLS':str(log),'MISSING':str(missing)},stdout=subprocess.PIPE,stderr=subprocess.PIPE)
                self.assertEqual(result.returncode,missing);self.assertEqual(log.read_text().splitlines(),['-c import yaml'])
                if missing:self.assertIn(b'Prepare the pinned test dependencies first',result.stderr)
                else:self.assertEqual(result.stderr,b'')
        repo = runner.parents[3]; workflow = (repo/'.github/workflows/lint.yml').read_text()
        self.assertLess(workflow.index('name: Install self-hosted operator test dependencies'),workflow.index('name: Self-hosted operator script tests'))
        self.assertEqual((runner.parent/'requirements.txt').read_text(),'PyYAML==6.0.2\n')

    def test_cli_check_refuses_absent_pending_intent_without_writing(self):
        f=self.fixture
        def crash(*args):raise RuntimeError('synthetic pre-PUT crash')
        with self.assertRaises(RuntimeError):f.create(crash)
        before=deepcopy(f.store.rows)
        with self.assertRaisesRegex(ValueError,'^static_birth_reconciliation_required$'):self.run_cli('check')
        self.assertEqual(f.store.rows,before);self.assertEqual(f.puts,[])

    def test_missing_or_mismatched_original_inventory_cannot_authorize_baseline(self):
        f = self.fixture
        b = f.store.read('static-baseline')
        approval = dict(schema='root-reviewed-static-site-baseline/v1', rootApproved=True,
                        run=f.plan.run, policySha256=storage.digest(storage.policy(f.plan)),
                        view=b['view'], creatorEvidence=b['creatorEvidence'])
        for original in (None, {f.n + '/providers/foreign/resource': 'birth'}):
            with self.subTest(original=original):
                if original is None:
                    f.store.rows.pop('node-inventory', None)
                else:
                    f.store.rows['node-inventory'] = original
                with self.assertRaisesRegex(ValueError, '^static_original_node_inventory$'):
                    storage.baseline(f, f.plan, approval)
                with self.assertRaisesRegex(ValueError, '^static_original_node_inventory$'):
                    storage.reconcile(f, f.plan, f.store, clock=lambda: 1300)


if __name__ == '__main__':
    unittest.main()
