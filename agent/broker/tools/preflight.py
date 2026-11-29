"""Linux, Python 3. Custodian verifies the running broker configuration before taking a snapshot.
Run: python3 -I preflight.py STATE_DIR ACTIVE_ALLOWLIST EXPECTED_POLICY_SHA256 EXPECTED_LOCK_DEVICE:INODE
Exit 2 = inventory only, rollout blocked pending separate evidence. Exit 1 = no usable snapshot.
Resolve the active allowlist from the broker launcher; verify its digest independently.
Take the expected lock identity from the verified writer lock (stat -Lc %d:%i).
The tool cannot establish launcher provenance. Requires all writers to use STATE_DIR/.lock, as in legacy 4495179 and shared 346b1fe8.
"""
import datetime as dt
import fcntl
import hashlib
import json
import os
import re
import stat
import sys

def require(condition):
    if not condition:
        raise ValueError

def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs))
    return obj

def readfile(directory, name):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    with os.fdopen(fd, 'rb') as stream:
        require(stat.S_ISREG(os.fstat(fd).st_mode))
        data = stream.read(32 * 1024 * 1024 + 1)
        require(len(data) <= 32 * 1024 * 1024)
        return data

def obj(data):
    value = json.loads(data, object_pairs_hook=unique)
    require(isinstance(value, dict))
    return value

def timestamp(value):
    require(isinstance(value, str) and value.endswith('Z'))
    return dt.datetime.fromisoformat(value[:-1] + '+00:00')

def msg(value):
    return isinstance(value, str) and bool(re.fullmatch('[0-9]+', value))

def main():
    _, path, policy_path, policy_hash, lock_identity = sys.argv
    for location in (path, policy_path):
        require(os.path.isabs(location) and os.path.realpath(location) == location)
    directory = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    root = os.open(path, directory)
    lock = os.open('.lock', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=root)
    require(stat.S_ISREG(os.fstat(lock).st_mode))
    fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
    lock_stat = os.fstat(lock)
    require(f"{lock_stat.st_dev}:{lock_stat.st_ino}" == lock_identity)
    policy_dir = os.open(os.path.dirname(policy_path), directory)
    policy = readfile(policy_dir, os.path.basename(policy_path))
    require(hashlib.sha256(policy).hexdigest() == policy_hash)
    minutes = obj(policy)['approvalWindowMinutes']
    require(type(minutes) is int and minutes > 0)
    cutoff = dt.datetime.now(dt.timezone.utc)
    audit = readfile(root, 'audit.jsonl')
    replay = readfile(root, 'used-messages.json')
    claim_bytes = readfile(root, 'run-tags.json')
    claims = obj(claim_bytes)
    used = obj(replay)
    for ident, at in used.items():
        require(msg(ident) and timestamp(at) <= cutoff)
    events = audit.splitlines()
    prev = '0' * 64
    requested = {}
    issued = {}
    for seq, line in enumerate(events, 1):
        event = obj(line)
        require(event['seq'] == seq and event['prev'] == prev)
        # appendAudit writes compact JSON with hash last: hash original bytes, avoiding JS reserialization.
        tail = re.search(rb',"hash":"([a-f0-9]{64})"}$', line)
        require(tail and event['hash'] == tail[1].decode())
        prev = hashlib.sha256(prev.encode() + b'\n' + line[:tail.start()] + b'}').hexdigest()
        require(prev == event['hash'])
        if event['kind'] == 'requested' and msg(event.get('relayMessageId')):
            requested[event['requestId']] = event
        if event['kind'] == 'issued':
            key = (event.get('runTag'), (event.get('requester') or {}).get('name'))
            issued.setdefault(key, []).append(event['requestId'])
    pdir = os.open('pending', directory, dir_fd=root)
    files = os.listdir(pdir)
    fresh = pending_refs = 0
    pending_digest = hashlib.sha256()
    for filename in sorted(files):
        require(re.fullmatch(r'cb-[0-9a-f]{12}\.json', filename))
        data = readfile(pdir, filename)
        pending_digest.update(filename.encode() + hashlib.sha256(data).digest())
        p = obj(data)
        require(p['requestId'] + '.json' == filename)
        age = (cutoff - timestamp(p['createdAt'])).total_seconds()
        require(age >= 0)
        fresh += age <= minutes * 60
        req = requested.get(p['requestId'], {})
        pending_refs += msg(p.get('relayMessageId')) and p['relayMessageId'] == req.get('relayMessageId')
    with_id = candidates = 0
    flags = dict(absent=0, true=0, false=0)
    for tag, claim in claims.items():
        require(isinstance(claim, dict) and set(claim) <= {'owner','ownerAgentId','namespace','delivered'})
        require(all(isinstance(claim.get(k), str) and claim[k] for k in ('owner','namespace')))
        if 'ownerAgentId' in claim:
            require(isinstance(claim['ownerAgentId'], str) and claim['ownerAgentId'].strip())
            with_id += 1
        if 'delivered' in claim:
            require(type(claim['delivered']) is bool)
        flags[str(claim.get('delivered','absent')).lower()] += 1
        # Candidate references only. A tag may have been reused; a display name is not identity proof.
        candidates += any(i in requested and requested[i].get('runTag') == tag
                          for i in issued.get((tag, claim['owner']), []))
    require(os.path.samestat(os.fstat(root), os.stat(path, follow_symlinks=False)))
    require(os.path.samestat(os.fstat(policy_dir), os.stat(os.path.dirname(policy_path))))
    require(policy == readfile(policy_dir, os.path.basename(policy_path)))
    require(os.path.samestat(os.fstat(lock), os.stat('.lock', dir_fd=root, follow_symlinks=False)))
    print(json.dumps(dict(cutoff=cutoff.isoformat(), approval_window_minutes=minutes,
        policy_sha256=policy_hash, lock_identity=lock_identity,
        claims_sha256=hashlib.sha256(claim_bytes).hexdigest(), pending_sha256=pending_digest.hexdigest(),
        pending=len(files), within_window=fresh, expired_pending=len(files)-fresh,
        claims_with_id=with_id, claims_without_id=len(claims)-with_id, delivered_flags=flags,
        pending_with_request_audit_reference=pending_refs, claims_with_candidate_request_reference=candidates,
        original_relay_evidence='unknown; no authenticated original messages inspected',
        replay_entries=len(used), replay_sha256=hashlib.sha256(replay).hexdigest(),
        audit_entries=len(events), audit_sha256=hashlib.sha256(audit).hexdigest(), audit_chain_tip=prev,
        rollout='blocked; verify identity, entitlement, preserved legacy claim reuse refusal and cutover delta independently')))
    return 2

if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception:
        sys.exit('Preflight incomplete: lock, input, schema, time or audit-chain check failed.')
