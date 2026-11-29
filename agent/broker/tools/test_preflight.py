"""Offline tests with an isolated synthetic broker directory."""
import datetime
import fcntl
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class PreflightTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.lock = self.root / '.lock'
        self.lock.touch()
        info = self.lock.stat()
        self.identity = f'{info.st_dev}:{info.st_ino}'
        self.policy = self.root / 'policy'
        self.policy.write_text('{"approvalWindowMinutes":30}')
        self.digest = hashlib.sha256(self.policy.read_bytes()).hexdigest()
        (self.root / 'pending').mkdir()
        (self.root / 'audit.jsonl').touch()
        (self.root / 'used-messages.json').write_text('{}')
        (self.root / 'run-tags.json').write_text(json.dumps({
            'private-tag': {'owner': 'private-owner', 'namespace': 'fixture', 'delivered': True},
            'other': {'owner': 'fixture', 'ownerAgentId': 'fixture-id', 'namespace': 'other'},
        }))

    def invoke(self):
        return subprocess.run([
            sys.executable, '-I', Path(__file__).with_name('preflight.py'),
            self.root, self.policy, self.digest, self.identity,
        ], capture_output=True, text=True)

    def test_inventory_only(self):
        now = datetime.datetime.now(datetime.timezone.utc)
        for number, age in enumerate((1, 60)):
            ident = f'cb-{number:012x}'
            created = now - datetime.timedelta(minutes=age)
            (self.root / 'pending' / (ident + '.json')).write_text(json.dumps({
                'requestId': ident, 'createdAt': created.isoformat().replace('+00:00', 'Z'),
            }))
        result = self.invoke()
        self.assertEqual(result.returncode, 2, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual((report['within_window'], report['expired_pending']), (1, 1))
        self.assertEqual((report['claims_with_id'], report['claims_without_id']), (1, 1))
        self.assertEqual(report['delivered_flags'], {'true': 1, 'absent': 1, 'false': 0})
        self.assertNotIn('private-', result.stdout)

    def assert_blocked(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 1)
        self.assertFalse(result.stdout)

    def test_busy_lock(self):
        with self.lock.open() as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            self.assert_blocked()

    def test_replaced_lock(self):
        self.lock.rename(self.root / 'old-lock')
        self.lock.touch()
        self.assert_blocked()

    def test_missing_lock_stays_missing(self):
        self.lock.unlink()
        self.assert_blocked()
        self.assertFalse(self.lock.exists())

    def test_changed_policy(self):
        self.policy.write_text('{"approvalWindowMinutes":90}')
        self.assert_blocked()

    def test_corrupt_chain(self):
        (self.root / 'audit.jsonl').write_text('{}\n')
        self.assert_blocked()


if __name__ == '__main__':
    unittest.main()
