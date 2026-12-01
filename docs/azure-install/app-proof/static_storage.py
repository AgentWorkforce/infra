"""Bounded static-site disk policy. No credential acquisition or implicit adoption.

Caller holds the original cleanup lock. The protected creator is the sole writer
for these predeclared fresh slots. Unknown PUT ACKs are never replayed: a fixed
GET can reconcile the intent/body nonce and independently observe disk birth.
"""
import hashlib
import json
import re
import time
import calendar
from decimal import Decimal
from datetime import datetime, timezone
from pathlib import Path
from uuid import UUID, uuid4

DISK_API = '?api-version=2024-03-02'
SLOTS = ('pg1', 'pg2', 'relaycast')
CLAIMS = ('hoopdb-1', 'hoopdb-2', 'relaycast-data')
BIRTH_TOLERANCE_SECONDS = 60


def need(v, code):
    if not v:
        raise ValueError(code)


def wire(v):
    return json.dumps(v, sort_keys=True, separators=(',', ':')).encode()


def digest(v):
    return hashlib.sha256(wire(v)).hexdigest()


def stamp(v):
    need(isinstance(v, str) and re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?(?:Z|\+00:00)', v), 'static_birth')
    main = v[:19]
    seconds = calendar.timegm(datetime.strptime(main, '%Y-%m-%dT%H:%M:%S').timetuple())
    tail = v[19:].replace('Z', '').replace('+00:00', '')
    return Decimal(seconds) + (Decimal(tail) if tail else Decimal(0))


def policy(plan):
    parent, cluster, nodes = plan.paths()
    return dict(schema='guard-static-three-disk-policy/v1', run=plan.run,
                parent=parent, cluster=cluster, nodes=nodes,
                provisioning='STATIC_SITE_ONLY',
                slots=[dict(slot=s, claim=c, id=nodes+'/providers/Microsoft.Compute/disks/'+plan.run+'-'+s,
                            sizeGiB=32, sku='StandardSSD_LRS', location='eastus2', zone='1')
                       for s, c in zip(SLOTS, CLAIMS)])


def optional(store, name):
    try:
        return store.read(name)
    except FileNotFoundError:
        return None


def original_node_inventory(store, baseline_view):
    # Only the immutable creator receipt authorizes the pre-disk resource set.
    original = optional(store, 'node-inventory')
    need(isinstance(original, dict) and original == baseline_view['nodes']['inventory'],
         'static_original_node_inventory')
    return dict(original)


def creator_snapshots(approval, evidence):
    """Consume only the four captured, hash-bound creator records, never a fallback file."""
    refs = approval['creatorEvidence']
    names = [Path(r['path']).name for r in refs]
    need(len(names) == len(set(names)) == 4
         and {'parent201', 'node-birth', 'root-creator-inventory.json'} <= set(names)
         and len(set(names) & {'cluster201', 'cluster-get-identity'}) == 1,
         'static_creator_evidence_set')
    need(isinstance(evidence, dict) and set(evidence) == set(names), 'static_creator_snapshots')
    parsed = {}
    for r, name in zip(refs, names):
        snapshot = evidence[name]
        need(isinstance(snapshot, dict) and set(snapshot) == {'raw', 'document'}
             and isinstance(snapshot['raw'], bytes) and len(snapshot['raw']) <= 4*1024*1024
             and hashlib.sha256(snapshot['raw']).hexdigest() == r['sha256'], 'static_creator_evidence_hash')
        document = json.loads(snapshot['raw'])
        need(document == snapshot['document'], 'static_creator_snapshot_changed')
        parsed[name] = document
    inventory = parsed['root-creator-inventory.json']
    need(set(inventory) == {'schema', 'run', 'view'}
         and inventory['schema'] == 'root-observed-static-site-creator-inventory/v1'
         and inventory['run'] == approval['run'] and inventory['view'] == approval['view'],
         'static_creator_inventory_binding')
    return parsed


def baseline(adapter, plan, approval, *, creator_evidence=None):
    """Root reviews original creator evidence, not cleanup-discovered ownership."""
    p = policy(plan)
    need(set(approval) == {'schema', 'rootApproved', 'run', 'policySha256', 'view', 'creatorEvidence'}, 'static_baseline_keys')
    need(approval.get('schema') == 'root-reviewed-static-site-baseline/v1'
         and approval.get('rootApproved') is True and approval.get('run') == plan.run
         and approval.get('policySha256') == digest(p)
         and isinstance(approval.get('creatorEvidence'), list) and approval['creatorEvidence'], 'static_baseline_approval')
    need(all(isinstance(r, dict) and set(r) == {'path', 'sha256'} and r['path'].startswith('/')
             and re.fullmatch('[0-9a-f]{64}', r['sha256']) for r in approval['creatorEvidence']), 'static_creator_refs')
    expected = approval.get('view')
    need(isinstance(expected, dict) and set(expected) == {'parent', 'cluster', 'nodes'}, 'static_baseline_view')
    original_node_inventory(adapter.store, expected)
    creators = creator_snapshots(approval, creator_evidence)
    for _ in range(2):
        actual = adapter.read(plan)
        need(actual == expected, 'static_baseline_drift')
    parent, cluster, nodes = expected['parent'], expected['cluster'], expected['nodes']
    need(parent and cluster and nodes and parent['id'] == p['parent'] and parent['run'] == plan.run
         and cluster['id'] == p['cluster'] and cluster['run'] == plan.run and cluster['nodes'] == p['nodes']
         and nodes['id'] == p['nodes'] and nodes['managedBy'] == p['cluster']
         and nodes['birth'] != 'managedBy-only' and nodes['birth'] and cluster['uid'], 'static_baseline_identity')
    creator_parent = creators['parent201']
    cluster_name, = creators.keys() & {'cluster201', 'cluster-get-identity'}
    creator_cluster = creators[cluster_name]
    creator_node = creators['node-birth']
    need(creator_parent['id'] == p['parent'] and creator_parent['birth'] == parent['birth']
         and creator_cluster['cluster'] == p['cluster'] and creator_cluster['uid'] == cluster['uid']
         and creator_node['birth'] == nodes['birth'], 'static_creator_identity')
    for group in (parent, nodes):
        need(group['inventoryComplete'] is True and isinstance(group['inventory'], dict)
             and all(k.startswith(group['id']+'/providers/') and isinstance(v, str) and v
                     for k, v in group['inventory'].items()), 'static_closed_baseline')
    need(parent['inventory'].get(p['cluster']) == cluster['uid'], 'static_cluster_inventory')
    need(not any(s['id'].casefold() in {k.casefold() for k in nodes['inventory']} for s in p['slots']), 'static_slot_collision')
    return dict(schema='guard-static-baseline/v1', policySha256=digest(p), view=expected,
                rootReviewSha256=digest(approval), creatorEvidence=approval['creatorEvidence'])


def body(plan, slot, request):
    p = policy(plan)
    return dict(location=slot['location'], zones=[slot['zone']], sku={'name': slot['sku']},
                tags={'runId': plan.run, 'guardStaticPolicy': digest(p), 'guardStaticSlot': slot['slot'],
                      'guardStaticRequest': request},
                properties={'creationData': {'createOption': 'Empty'}, 'diskSizeGB': slot['sizeGiB'],
                            'networkAccessPolicy': 'DenyAll', 'publicNetworkAccess': 'Disabled'})


def disk_birth(plan, slot, intent, obj, now):
    need(obj is not None and isinstance(obj.get('id'), str) and obj['id'].isascii()
         and obj['id'].casefold() == slot['id'].casefold(), 'static_disk_scope')
    expected = body(plan, slot, intent['requestId'])
    need(intent['id'] == slot['id'] and intent['bodySha256'] == digest(expected), 'static_intent_binding')
    need(obj.get('location') == expected['location'] and obj.get('zones') == expected['zones']
         and obj.get('sku', {}).get('name') == slot['sku'] and obj.get('tags') == expected['tags'], 'static_disk_profile')
    props = obj.get('properties', {})
    need(props.get('diskSizeGB') == 32 and type(props.get('diskSizeGB')) is int
         and props.get('creationData') == {'createOption': 'Empty'}
         and props.get('networkAccessPolicy') == 'DenyAll' and props.get('publicNetworkAccess') == 'Disabled'
         and props.get('provisioningState') == 'Succeeded'
         and props.get('burstingEnabled', False) is False and props.get('performancePlus', False) is False
         and type(props.get('maxShares', 1)) is int and props.get('maxShares', 1) == 1
         and props.get('encryption', {'type':'EncryptionAtRestWithPlatformKey'}) == {'type':'EncryptionAtRestWithPlatformKey'}
         and not props.get('diskAccessId') and not props.get('encryptionSettingsCollection')
         and not props.get('osType'), 'static_disk_properties')
    uid = props.get('uniqueId')
    need(isinstance(uid, str) and re.fullmatch(r'[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}', uid) and UUID(uid).int != 0, 'static_disk_uid')
    created = props.get('timeCreated')
    need(Decimal(str(intent['started']))-BIRTH_TOLERANCE_SECONDS <= stamp(created)
         <= Decimal(str(now))+BIRTH_TOLERANCE_SECONDS, 'static_disk_time')
    return dict(id=slot['id'], slot=slot['slot'], uniqueId=uid, createdAt=created,
                policySha256=digest(policy(plan)), requestId=intent['requestId'],
                bodySha256=intent['bodySha256'], source='PROVIDER_GET_NOT_PUT_ACK')


def create(adapter, plan, store, put, *, clock=time.time, armed=lambda: False):
    """One creation per slot. put(path, api, body, request) returns or raises.

    Its return value never substitutes for GET birth evidence. If a process dies
    after fsync intent, this function can ONLY GET/reconcile that existing slot.
    """
    p = policy(plan)
    need(store.read('static-policy') == p, 'static_policy')
    b = store.read('static-baseline')
    need(b['policySha256'] == digest(p), 'static_baseline_policy')
    cutoff = store.read('create-intent')['started']+21600
    need(not any(optional(store, key) is not None for key in ('delete-parent', 'partial-delete-parent-0', 'partial-delete-parent-1', 'partial-delete-parent-2')), 'static_cleanup_already_started')
    for slot in p['slots']:
        need(armed() and clock()+300 < cutoff, 'static_creation_window')
        # Original closed baseline + previously registered slots must still agree.
        key = 'static-intent-'+slot['slot']; intent = optional(store, key)
        if intent is None:
            verify_view(adapter.read(plan), plan, store, allow_pending=True)
        else:
            verify_anchors(adapter.read(plan), b['view'])
        need(all(adapter.read(plan)[g] is not None for g in ('parent', 'cluster', 'nodes')), 'static_creation_anchors_absent')
        if intent is None:
            need(adapter.get(slot['id'], DISK_API) is None, 'static_disk_collision')
            request = str(uuid4())
            intent = dict(id=slot['id'], requestId=request, started=clock(),
                          bodySha256=digest(body(plan, slot, request)), freshAbsence=True)
            store.put(key, intent)  # fsync before any PUT
            need(armed() and clock()+300 < cutoff, 'static_creation_window')
            try:
                put(slot['id'], DISK_API, body(plan, slot, request), request)
            except (TimeoutError, ConnectionError):
                pass  # Only the following fixed GETs may resolve an unknown ACK.
        need(intent.get('freshAbsence') is True, 'static_intent_absence')
        birth = None
        for _ in range(2):
            observed = disk_birth(plan, slot, intent, adapter.get(slot['id'], DISK_API), clock())
            need(birth is None or birth == observed, 'static_disk_replaced')
            birth = observed
        listed = adapter.items(p['nodes'])
        matches = [v for k, v in listed.items() if k.casefold() == slot['id'].casefold()]
        need(len(matches) == 1 and stamp(birth['createdAt']) == stamp(matches[0])
             and Decimal(str(intent['started']))-BIRTH_TOLERANCE_SECONDS <= stamp(matches[0])
             <= Decimal(str(clock()))+BIRTH_TOLERANCE_SECONDS, 'static_inventory_birth')
        birth['inventoryCreatedTime'] = matches[0]
        store.put('static-birth-'+slot['slot'], birth)
    births = [store.read('static-birth-'+s) for s in SLOTS]
    need(len({v['uniqueId'] for v in births}) == 3, 'static_duplicate_disk')
    receipt = dict(schema='guard-static-three-disks-registered/v1', policySha256=digest(p),
                   baselineSha256=digest(b), disks=births, applicationPvcAllowed=True)
    verify_view(adapter.read(plan), plan, store, allow_pending=True)
    store.put('static-ready', receipt)
    verify_view(adapter.read(plan), plan, store)
    return receipt


def verify_anchors(view, original):
    for group, fields in {'parent': ('id', 'birth', 'run'), 'cluster': ('id', 'uid', 'nodes', 'run'),
                          'nodes': ('id', 'birth', 'managedBy')}.items():
        if view[group] is not None:
            need(all(view[group][k] == original[group][k] for k in fields), 'static_anchor_changed')


def reconcile(adapter, plan, store, clock=time.time, *, persist=True):
    # No creation from cleanup. Existing intents authorize GET-only reconciliation.
    p = policy(plan)
    original = store.read('static-baseline')['view']
    original_node_inventory(store, original)
    verify_anchors(adapter.read(plan), original)
    for slot in p['slots']:
        intent = optional(store, 'static-intent-'+slot['slot'])
        birth = optional(store, 'static-birth-'+slot['slot'])
        # Read-only inspection cannot resolve even an absent pending PUT.
        need(persist or intent is None or birth is not None, 'static_birth_reconciliation_required')
        obj = adapter.get(slot['id'], DISK_API)
        if obj is None:
            continue
        need(intent is not None and intent.get('freshAbsence') is True, 'static_unowned_slot')
        observed = disk_birth(plan, slot, intent, obj, clock())
        second = disk_birth(plan, slot, intent, adapter.get(slot['id'], DISK_API), clock())
        need(observed == second, 'static_disk_replaced')
        if birth:
            need(all(birth[k] == v for k, v in observed.items()), 'static_registered_birth_changed')
        else:
            # Check/inspect may validate already durable births, but cannot
            # advance an unknown-ACK journal. An explicit mutating path must
            # reconcile that existing intent first; never replay its PUT.
            need(persist, 'static_birth_reconciliation_required')
            matches = [v for k, v in adapter.items(p['nodes']).items() if k.casefold() == slot['id'].casefold()]
            need(len(matches) == 1 and stamp(observed['createdAt']) == stamp(matches[0])
                 and Decimal(str(intent['started']))-BIRTH_TOLERANCE_SECONDS <= stamp(matches[0])
                 <= Decimal(str(clock()))+BIRTH_TOLERANCE_SECONDS, 'static_inventory_birth')
            observed['inventoryCreatedTime'] = matches[0]
            store.put('static-birth-'+slot['slot'], observed)
    view = adapter.read(plan)
    verify_view(view, plan, store, allow_pending=True)
    expected = original_node_inventory(store, original)
    for slot in p['slots']:
        birth = optional(store, 'static-birth-'+slot['slot'])
        if birth:
            expected[p['nodes']+'/providers/'+slot['id'].split('/providers/')[1].lower()] = birth['inventoryCreatedTime']
    return expected


def require_reconciled_intents(store):
    # A durable intent may have failed before PUT or may still have an unknown
    # ACK. Neither absence nor cleanup reconciliation is an abandonment record.
    need(all(optional(store, 'static-intent-'+slot) is None
             or optional(store, 'static-birth-'+slot) is not None for slot in SLOTS),
         'static_birth_reconciliation_required')


def inspect_ready(adapter, plan, store, clock=time.time):
    need(clock()+300 < store.read('create-intent')['started']+21600, 'static_inspection_expired')
    need(not any(optional(store, k) is not None for k in ('delete-parent', 'partial-delete-parent-0', 'partial-delete-parent-1', 'partial-delete-parent-2')), 'static_cleanup_already_started')
    reconcile(adapter, plan, store, clock=clock, persist=False)
    view = adapter.read(plan)
    need(all(view[g] is not None for g in ('parent', 'cluster', 'nodes')), 'static_ready_anchors_absent')
    verify_view(view, plan, store)
    for slot in policy(plan)['slots']:
        obj = adapter.get(slot['id'], DISK_API)
        need(obj is not None, 'static_ready_disks_absent')
        birth = store.read('static-birth-'+slot['slot'])
        observed = disk_birth(plan, slot, store.read('static-intent-'+slot['slot']), obj, clock())
        need(all(birth[k] == v for k, v in observed.items()), 'static_registered_birth_changed')
    return dict(schema='guard-static-site-ready-observation/v1', run=plan.run,
                policySha256=digest(policy(plan)), baselineSha256=digest(store.read('static-baseline')),
                registrationSha256=digest(store.read('static-ready')),
                clusterResourceUid=view['cluster']['uid'], nodeBirth=view['nodes']['birth'],
                observedAtUtc=datetime.fromtimestamp(clock(), timezone.utc).isoformat(),
                dataDiskCount=3, provisioning='STATIC_SITE_ONLY', rootAttested=False)


def recheck_disks(adapter, plan, store, clock=time.time):
    # Invoked by every cleanup read after reconciliation, including the second
    # ownership sweep and every resume. Never infer disk identity from list tags.
    for slot in policy(plan)['slots']:
        obj = adapter.get(slot['id'], DISK_API)
        if obj is None:
            birth = optional(store, 'static-birth-'+slot['slot'])
            parent, _, nodes = plan.paths()
            targets = {'delete-parent':parent, 'delete-nodes':nodes}
            targets.update({f'partial-delete-{group}-{i}':path
                            for group,path in (('parent',parent),('nodes',nodes)) for i in range(3)})
            deleting = [(optional(store, key), path) for key,path in targets.items()]
            deleting = [(record, path) for record,path in deleting if record is not None]
            need(birth is None or (deleting and all(record == {'path':path} for record,path in deleting)),
                 'static_registered_disk_missing')
            continue
        birth = store.read('static-birth-'+slot['slot'])
        observed = disk_birth(plan, slot, store.read('static-intent-'+slot['slot']), obj, clock())
        need(all(birth[k] == v for k, v in observed.items()), 'static_registered_birth_changed')


def verify_view(view, plan, store, allow_pending=False):
    p = policy(plan); b = store.read('static-baseline'); original = b['view']
    original_node_inventory(store, original)
    need(store.read('static-policy') == p and b['policySha256'] == digest(p), 'static_policy_binding')
    for group in ('parent', 'cluster', 'nodes'):
        actual = view[group]; before = original[group]
        if actual is None:
            continue  # Deleted objects need no adoption; original guard handles orphan gates.
        for field in ({'parent': ('id', 'birth', 'run'), 'cluster': ('id', 'uid', 'nodes', 'run'),
                       'nodes': ('id', 'birth', 'managedBy')}[group]):
            need(actual[field] == before[field], 'static_anchor_changed')
        if group == 'cluster':
            continue
        allowed = dict(before['inventory'])
        if group == 'nodes':
            for slot in p['slots']:
                birth = optional(store, 'static-birth-'+slot['slot'])
                if birth:
                    need(birth['id'] == slot['id'] and birth['policySha256'] == digest(p), 'static_registered_slot')
                    allowed[p['nodes']+'/providers/'+slot['id'].split('/providers/')[1].lower()] = birth['inventoryCreatedTime']
                elif allow_pending and optional(store, 'static-intent-'+slot['slot']):
                    # A pending slot is never adopted from a list. Reconcile by exact GET first.
                    present = [k for k in actual['inventory'] if k.casefold() == slot['id'].casefold()]
                    need(not present, 'static_pending_needs_reconciliation')
        need(actual['inventoryComplete'] is True and all(allowed.get(k) == v for k, v in actual['inventory'].items()), 'static_foreign_inventory')
        deleting = [optional(store, key) for key in ('delete-parent', 'partial-delete-parent-0', 'partial-delete-parent-1', 'partial-delete-parent-2')]
        deleting = [record for record in deleting if record is not None]
        deleting = bool(deleting) and all(record == {'path':p['parent']} for record in deleting)
        if not deleting and view['parent'] is not None:
            # Before parent deletion, list evidence must include every durable
            # registered birth as well as the original creator inventory.
            need(all(actual['inventory'].get(k) == v for k, v in allowed.items()), 'static_original_inventory_removed')
    if not allow_pending:
        ready = store.read('static-ready')
        need(ready['policySha256'] == digest(p) and ready['baselineSha256'] == digest(b)
             and ready['disks'] == [store.read('static-birth-'+s) for s in SLOTS], 'static_ready_binding')
