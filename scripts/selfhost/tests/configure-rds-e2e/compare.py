#!/usr/bin/env python3
"""Compare two Secret snapshots (env.sh snapshot): key names, non-database
values (sha256) and the login each database URL uses. Prints one PASS/FAIL
line per check; exits 1 on any FAIL. No value is ever read or printed.

  compare.py <before> <after> repaired    # URL keys changed, nothing else
  compare.py <before> <after> identical   # nothing changed at all
"""
import pathlib
import sys

# databaseGuard.masterLogins (values.yaml), matched case-insensitively.
MASTERS = {'postgres', 'rdsadmin', 'rds_superuser', 'admin', 'root', 'master', 'cloudsqladmin', 'cloudsqlsuperuser', 'azure_superuser', 'azuresu'}


def load(d):
    out = {}
    for f in sorted(pathlib.Path(d).glob('*.txt')):
        rows = {}
        for line in f.read_text().splitlines():
            key, _, rest = line.partition(' ')
            rows[key] = rest
        out[f.stem] = rows
    return out


before, after, mode = load(sys.argv[1]), load(sys.argv[2]), sys.argv[3]
fail = False


def check(name, ok, detail=''):
    global fail
    print(f"{'PASS' if ok else 'FAIL'} {name}{'' if ok else ': ' + detail}")
    fail |= not ok


expected = {'agent-relay-secrets', 'agent-relay-read-api', 'agent-relay-ingest-edge-runtime',
            'search-indexer-runtime', 'search-indexer-owner'}
for name, snap in (('before', before), ('after', after)):
    check(f'{name}: all five Secrets snapshotted', expected <= set(snap), ', '.join(sorted(expected - set(snap))))
    bad = sorted(s for s, rows in snap.items() if 'SNAPSHOT-ERROR' in rows)
    check(f'{name}: every Secret was read', not bad, ', '.join(bad))

for secret in sorted(before):
    b, a = before[secret], after.get(secret, {})
    lost = sorted(set(b) - set(a))
    check(f'{secret}: no key lost ({len(b)} keys before, {len(a)} after)', not lost, ', '.join(lost))
    other = [k for k, v in b.items() if v.startswith('sha256=') and k != 'ALL-VALUES']
    changed = [k for k in other if a.get(k) != b[k]]
    check(f'{secret}: {len(other)} non-database value(s) unchanged', not changed, ', '.join(changed))
    if mode == 'identical':
        check(f'{secret}: every value identical, database URLs included (no password rotated)', a.get('ALL-VALUES') == b.get('ALL-VALUES'))
    else:
        masters = [k for k, v in a.items() if 'db-url' in v and any(f'login={m} ' in v.lower() + ' ' for m in MASTERS)]
        check(f'{secret}: no database URL logs in as the master', not masters, ', '.join(masters))
        added = sorted(set(a) - set(b) - {'ALL-VALUES'})
        check(f'{secret}: only database-URL keys added', all(k.startswith('hoopdb-login-url-') or 'db-url' in a[k] for k in added), ', '.join(added))
sys.exit(1 if fail else 0)
