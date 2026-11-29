"""Synthetic integration tests. Pass the directory containing the pinned two public TS modules."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SOURCE = sys.argv.pop(1)


class PreserveCheck(unittest.TestCase):
    def test_pair_and_drift(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)

            def save(name, obj):
                data = json.dumps(obj).encode()
                (root / name).write_bytes(data)
                return hashlib.sha256(data).hexdigest()

            old = {'approvalWindowMinutes': 30, 'humanApprovers': ['operator']}
            old_digest = save('old', old)
            proposed = {**old, 'humanApprovers': [{'name': 'operator', 'agentId': '123456'}]}
            new_digest = save('new', proposed)
            snap = dict(policy_sha256=old_digest, approval_window_minutes=30,
                        lock_identity='1:2', cutoff='2026-01-01T00:00:00Z',
                        expired_pending=1, pending=1, within_window=0, claims_with_id=0,
                        claims_without_id=1, delivered_flags={'true': 1, 'false': 0, 'absent': 0})
            for key in ('claims_sha256', 'pending_sha256', 'audit_sha256', 'replay_sha256'):
                snap[key] = 'a' * 64
            base_digest = save('base', snap)
            snap['cutoff'] = '2026-01-01T00:01:00Z'

            def run():
                save('latest', snap)
                return subprocess.run([
                    'node', Path(__file__).with_name('preserve-check.mjs'), SOURCE,
                    root/'base', base_digest, root/'latest', root/'old', root/'new', new_digest,
                ], capture_output=True).returncode

            self.assertEqual(run(), 2)
            snap['pending_sha256'] = 'b' * 64
            self.assertEqual(run(), 1)
            snap['pending_sha256'] = 'a' * 64
            new_digest = save('new', {**proposed, 'approvalWindowMinutes': 90})
            self.assertEqual(run(), 1)
            new_digest = save('new', old)
            self.assertEqual(run(), 1)


if __name__ == '__main__':
    unittest.main()
