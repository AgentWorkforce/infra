#!/usr/bin/env python3
"""Explicit protected static-site baseline/creator commands; defaults to pure plan."""
import argparse
import hashlib
import json
import sys
import time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from app_cleanup import Adapter, Arm, Plan, Store, protected, subscription
from create_app import WriterArm
import static_storage as s


def read_baseline_document(store, path, sha256):
    source = Path(path)
    s.need(source == store.folder/'root-static-baseline.json' and source.resolve(strict=True) == source, 'static_approval_path')
    protected(source.parent, True); protected(source)
    s.need(source.stat().st_size <= 4*1024*1024, 'static_baseline_size')
    raw = source.read_bytes(); s.need(len(raw) <= 4*1024*1024 and hashlib.sha256(raw).hexdigest() == sha256, 'static_baseline_hash')
    approval = json.loads(raw)
    for r in approval.get('creatorEvidence', []):
        evidence = Path(r['path'])
        s.need(evidence.parent == store.folder and evidence.name in ('parent201', 'cluster201', 'cluster-get-identity', 'node-birth', 'root-creator-inventory.json'), 'static_creator_evidence_path')
        protected(evidence)
        s.need(evidence.is_absolute() and evidence.resolve() == evidence and evidence.stat().st_size <= 4*1024*1024
               and hashlib.sha256(evidence.read_bytes()).hexdigest() == r['sha256'], 'static_creator_evidence_hash')
    names = {Path(r['path']).name for r in approval['creatorEvidence']}
    s.need({'parent201', 'node-birth', 'root-creator-inventory.json'} <= names and len(names & {'cluster201', 'cluster-get-identity'}) == 1 and len(names) == 4 and len(approval['creatorEvidence']) == 4, 'static_creator_evidence_set')
    inventory = json.loads((store.folder/'root-creator-inventory.json').read_bytes())
    s.need(set(inventory) == {'schema', 'run', 'view'} and inventory['schema'] == 'root-observed-static-site-creator-inventory/v1' and inventory['run'] == approval['run'] and inventory['view'] == approval['view'], 'static_creator_inventory_binding')
    return approval


def main():
    p = argparse.ArgumentParser()
    p.add_argument('mode', choices=['plan', 'baseline', 'create', 'inspect'])
    p.add_argument('run')
    p.add_argument('--baseline')
    p.add_argument('--sha256')
    a = p.parse_args()
    plan = Plan(subscription(), a.run, a.run)
    if a.mode == 'plan':
        print(json.dumps(s.policy(plan), sort_keys=True)); return
    store = Store(plan)
    with store.lock():
        if a.mode == 'baseline':
            approval = read_baseline_document(store, a.baseline, a.sha256)
            adapter = Adapter(plan, Arm(), store)
            store.put('static-baseline', s.baseline(adapter, plan, approval))
        elif a.mode == 'create':
            arm = WriterArm(); adapter = Adapter(plan, arm, store)
            import subprocess
            def armed():
                return subprocess.run(['/usr/bin/systemctl', 'is-active', '--quiet', 'azure-app-proof-'+plan.run+'.timer']).returncode == 0
            def put(path, api, body, request):
                # ACK is diagnostic only; actual birth is learned by two fixed GETs.
                status, _, _ = arm.put(path, api, body, request, lambda status, headers: None)
                s.need(status in (200, 201, 202), 'static_put_status')
            s.create(adapter, plan, store, put, armed=armed)
        else:
            adapter = Adapter(plan, Arm(), store, check=True)
            observation = s.inspect_ready(adapter, plan, store)
            print(json.dumps(observation, sort_keys=True)); return
        print(json.dumps({'schema': 'guard-static-site-command/v1', 'mode': a.mode,
                          'status': 'PASS', 'run': plan.run, 'provisioning': 'STATIC_SITE_ONLY'}))


SAFE_REFUSALS = frozenset(('static_birth_reconciliation_required', 'static_inspection_expired',
                           'static_cleanup_already_started', 'static_ready_disks_absent',
                           'static_registered_disk_missing', 'static_registered_birth_changed',
                           'static_foreign_inventory'))


def refusal_code(error):
    if isinstance(error, ValueError) and len(error.args) == 1:
        code = error.args[0]
        if isinstance(code, str) and code in SAFE_REFUSALS:
            return code
    return 'static_site_refused'


def cli():
    try:
        main()
        return 0
    except Exception as error:
        # Fixed local recovery codes only. Never echo provider/credential errors.
        print('static site refused: '+refusal_code(error), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(cli())
