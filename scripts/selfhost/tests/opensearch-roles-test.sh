#!/usr/bin/env bash
# shellcheck disable=SC2015,SC1003 # "cond && check || fail" lines; a literal backslash in a password
# Offline tests for scripts/selfhost/opensearch-roles.sh. curl, aws and kubectl
# are stubs: curl answers as a small OpenSearch security API backed by a JSON
# state file, with injected faults; nothing contacts a cluster or AWS.
# The real-OpenSearch proof is ci/sessions-pipeline-search-preflight/opensearch-proof/roles-script.sh.
set -euo pipefail
TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$TEST_DIR/../../.." && pwd)"
SCRIPT="$ROOT/scripts/selfhost/opensearch-roles.sh"
TEST_BASH="${TEST_BASH:-bash}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0
ok() { printf 'ok - %s\n' "$*"; pass=$((pass + 1)); }
fail() { printf 'not ok - %s\n' "$*" >&2; [[ -s "$T/out" ]] && sed 's/^/# /' "$T/out" >&2; exit 1; }

mkdir -p "$T/bin"
cat >"$T/bin/curl" <<'PY'
#!/usr/bin/env python3
# A stub of curl in front of a stub OpenSearch security API.
import json, os, re, stat, sys
args = sys.argv[1:]
log = os.environ['STUB_LOG']
state_file = os.environ['STUB_STATE']
with open(log, 'a') as f:
    f.write(json.dumps({'argv': args, 'secret_in_env': 'AWS_SECRET_ACCESS_KEY' in os.environ}) + '\n')
out = None; method = 'GET'; url = None; data = None; cfg = None
i = 0
while i < len(args):
    a = args[i]
    if a == '-o': out = args[i + 1]; i += 1
    elif a == '-X': method = args[i + 1]; i += 1
    elif a == '--data-binary': data = args[i + 1]; i += 1
    elif a == '-K': cfg = args[i + 1]; i += 1
    elif a in ('-w', '-H', '--max-time', '--aws-sigv4', '--connect-to', '--cacert'): i += 1
    elif a.startswith('https://'): url = a
    i += 1
if cfg:
    mode = stat.S_IMODE(os.stat(cfg).st_mode)
    with open(log, 'a') as f:
        f.write(json.dumps({'cfg_mode': oct(mode), 'cfg': open(cfg).read()}) + '\n')
# The local port-forward answers only while the stub kubectl port-forward runs
# (STUB_PF exists); STUB_PF_BUSY makes something else answer there first.
if (url or '').startswith('https://127.0.0.1:') and not (os.path.exists(os.environ.get('STUB_PF', '/nonexistent')) or os.environ.get('STUB_PF_BUSY')):
    if '-w' in args: sys.stdout.write('000')
    sys.exit(7)
path = re.sub(r'^https://[^/]+', '', url or '')
state = json.load(open(state_file))
def reply(code, body=''):
    if out:
        open(out, 'w').write(body if isinstance(body, str) else json.dumps(body))
    else:
        sys.stdout.write(body if isinstance(body, str) else json.dumps(body))
    if '-w' in args:
        sys.stdout.write(str(code))
    sys.exit(0)
# STUB_FAULT: "METHOD kind/name=code[|body]" entries separated by ";"; code 000 is a timeout.
for spec in filter(None, os.environ.get('STUB_FAULT', '').split(';')):
    key, val = spec.split('=', 1)
    m, target = key.split(' ', 1)
    if m == method and path.endswith('/' + target):
        code, _, body = val.partition('|')
        if code == '000':
            if '-w' in args: sys.stdout.write('000')
            sys.stderr.write('curl: (28) Operation timed out\n'); sys.exit(28)
        reply(int(code), body)
if path.startswith('/_plugins/_security/authinfo'):
    reply(200, {'user_name': 'admin', 'backend_roles': [], 'roles': ['all_access']})
m = re.match(r'^/_plugins/_security/api/(roles|rolesmapping)/([^/?]+)$', path)
if not m:
    reply(200, '{}')
kind, name = m.groups()
if method == 'GET':
    for var, create in (('STUB_CHANGE_ON_GET', False), ('STUB_CREATE_ON_GET', True)):
        spec = os.environ.get(var, '')
        if spec:
            target, nth = spec.split('=')
            if target == kind + '/' + name:
                cf = state_file + '.gets-' + kind + name
                n = int(open(cf).read()) + 1 if os.path.exists(cf) else 1
                open(cf, 'w').write(str(n))
                if n == int(nth):
                    if create:
                        state[kind][name] = {'backend_roles': [], 'users': ['someone-else'], 'hosts': []}
                    else:
                        state[kind][name].setdefault('users', []).append('someone-else')
                    json.dump(state, open(state_file, 'w'))
    if name in state[kind]:
        reply(200, {name: state[kind][name]})
    reply(404, {'status': 'NOT_FOUND', 'message': "Resource '%s' not found." % name})
if method in ('PUT', 'PATCH'):
    # STUB_RACE="kind/name=value": another admin adds a backend role between
    # this script's read and its write.
    race = os.environ.get('STUB_RACE', '')
    if race:
        target, value = race.split('=', 1)
        if target == kind + '/' + name and name in state[kind]:
            state[kind][name].setdefault('backend_roles', []).append(value)
    if method == 'PUT':
        state[kind][name] = json.loads(data)
    else:
        if name not in state[kind]:
            reply(404, {'status': 'NOT_FOUND', 'message': 'not found'})
        obj = state[kind][name]
        for op in json.loads(data):
            assert op['op'] == 'add', op
            parts = op['path'].lstrip('/').split('/')
            tgt = obj
            for p in parts[:-1]:
                tgt = tgt[int(p)] if isinstance(tgt, list) else tgt[p]
            last = parts[-1]
            if last == '-':
                tgt.append(op['value'])
            elif isinstance(tgt, list):
                tgt.insert(int(last), op['value'])
            else:
                tgt[last] = op['value']
    json.dump(state, open(state_file, 'w'))
    with open(log, 'a') as f:
        f.write(json.dumps({'put': kind + '/' + name, 'method': method, 'body': json.loads(data)}) + '\n')
    reply(200, {'status': 'OK'})
reply(405, '{}')
PY
cat >"$T/bin/aws" <<'SH'
#!/usr/bin/env bash
[[ "$*" == "configure export-credentials --format process" ]] || { echo "unexpected aws $*" >&2; exit 1; }
printf '{"Version":1,"AccessKeyId":"ASIASTUBSTUBSTUBSTUB","SecretAccessKey":"STUB-SECRET-ACCESS-KEY","SessionToken":"STUB-SESSION-TOKEN"}\n'
SH
cat >"$T/bin/kubectl" <<'SH'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >>"$STUB_KLOG"
case " $* " in
  *" port-forward "*) [[ -n "${STUB_PF_DIES:-}" ]] && { echo 'error: unable to listen on any of the requested ports' >&2; exit 1; }
                      : >"$STUB_PF"; trap 'rm -f "$STUB_PF"; exit 0' TERM; sleep 30 & wait ;;
esac
exit 0
SH
chmod +x "$T/bin/"*

IDX=arn:aws:iam::111122223333:role/workloads/relay-indexer
IDX_SHORT=arn:aws:iam::111122223333:role/relay-indexer
RD=arn:aws:iam::111122223333:role/relay-reader
export STUB_LOG="$T/log" STUB_STATE="$T/state.json" STUB_KLOG="$T/klog" STUB_PF="$T/pf-up"
pw="$T/pw"; printf 'Stub-Admin-Pw"1\\' >"$pw"

run() { # [env...] -- args...: runs the script in --direct basic mode against the stub
  local envs=()
  while [[ "$1" != -- ]]; do envs+=("$1"); shift; done; shift
  : >"$STUB_LOG"; : >"$STUB_KLOG"; rm -f "$STUB_PF"
  set +e
  env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN -u AWS_PROFILE -u AWS_REGION -u AWS_DEFAULT_REGION \
    -u OPENSEARCH_ENDPOINT -u OPENSEARCH_DOMAIN -u OPENSEARCH_CA_FILE -u OPENSEARCH_INSECURE -u OS_ADMIN_USER -u OS_ADMIN_PASSWORD_CMD \
    -u KUBE_CONTEXT -u RELAY_NAMESPACE -u OS_RELAY_PORT -u INDEX_PREFIX -u HTTPS_PROXY -u https_proxy \
    PATH="$T/bin:$PATH" OPENSEARCH_URL=https://search.stub.test OS_AUTH=basic OS_ADMIN_PASSWORD_FILE="$pw" \
    INDEXER_ROLE_ARN="$IDX" READER_ROLE_ARN="$RD" ${envs[@]+"${envs[@]}"} \
    "$TEST_BASH" "$SCRIPT" "$@" >"$T/out" 2>&1
  rc=$?
  set -e
}
state() { printf '%s' "$1" >"$STUB_STATE"; rm -f "$STUB_STATE".gets-*; }
puts() { grep -c '"put"' "$STUB_LOG" || true; }
q() { jq -e "$1" "$STUB_STATE" >/dev/null; }

# 1 fresh domain: both roles and mappings created, both ARN forms mapped.
state '{"roles":{},"rolesmapping":{}}'
run -- --direct
[[ $rc == 0 ]] || fail "fresh apply exits 0 (rc $rc)"
q '.rolesmapping.relayhistory_indexer.backend_roles == ["'"$IDX"'","'"$IDX_SHORT"'"]' || fail "indexer mapped with and without the IAM path"
q '.rolesmapping.relayhistory_reader.backend_roles == ["'"$RD"'"]' || fail "a path-less ARN is mapped once"
q '.roles.relayhistory_indexer.cluster_permissions | index("indices:data/read/mget")' || fail "indexer role has cluster indices:data/read/mget"
q '.roles.relayhistory_indexer.index_permissions[0].allowed_actions | index("indices:data/read/mget*")' || fail "indexer role has index indices:data/read/mget*"
q '.roles.relayhistory_indexer.index_permissions[0].index_patterns == ["relayhistory-*"]' || fail "release index pattern relayhistory-*"
grep -q 'RESULT: PASS' "$T/out" || fail "fresh apply prints RESULT: PASS"
ok "fresh domain: roles created, both ARN forms mapped, _mget granted"

# The bodies equal the ones the search preflight prints.
if command -v node >/dev/null; then
  bodies="$(node --input-type=module -e "import * as p from '$ROOT/charts/sessions-pipeline/files/search-preflight.mjs'; console.log(JSON.stringify({i:p.indexerRoleBody('relayhistory'), r:p.readerRoleBody('relayhistory')}))")"
  jq -e --argjson b "$bodies" '.roles.relayhistory_indexer == ($b.i) and (.roles.relayhistory_reader | .index_permissions) == $b.r.index_permissions' "$STUB_STATE" >/dev/null ||
    fail "role bodies equal search-preflight.mjs indexerRoleBody/readerRoleBody"
  ok "role bodies equal the search preflight's"
fi

# Credentials only in a 0600 config file, never in argv.
argv="$(grep '"argv"' "$STUB_LOG")"
! grep -q 'Stub-Admin-Pw' <<<"$argv" || fail "password not in curl argv"
grep -q '"cfg_mode": "0o600"' "$STUB_LOG" || fail "curl config is 0600"
grep -qF '"cfg": "user = \"admin:Stub-Admin-Pw\\\"1\\\\\"\n"' "$STUB_LOG" || fail "password quoted for the curl config"
ok "basic auth: password only in the 0600 curl config, escaped"

# 2 existing mapping with other entries and an existing role with other grants: all kept.
state '{"roles":{"relayhistory_indexer":{"reserved":false,"hidden":false,"static":false,"description":"ops",
  "cluster_permissions":["cluster_monitor","indices:data/write/bulk","cluster_composite_ops_ro"],
  "index_permissions":[{"index_patterns":["relayhistory-*"],"allowed_actions":["write","create_index"],"dls":"","fls":[],"masked_fields":[]},
                       {"index_patterns":["audit-*"],"allowed_actions":["read"]}],"tenant_permissions":[]}},
  "rolesmapping":{"relayhistory_indexer":{"reserved":false,"hidden":false,"backend_roles":["arn:aws:iam::111122223333:role/other-team"],
  "users":["ops-user"],"hosts":["10.0.0.0/8"],"and_backend_roles":[]},
  "relayhistory_reader":{"backend_roles":["'"$RD"'"],"users":["dash"],"hosts":[]}}}'
run -- --direct
[[ $rc == 0 ]] || fail "update exits 0 (rc $rc)"
q '.rolesmapping.relayhistory_indexer | {backend_roles, users, hosts} == {"backend_roles":["arn:aws:iam::111122223333:role/other-team","'"$IDX"'","'"$IDX_SHORT"'"],"users":["ops-user"],"hosts":["10.0.0.0/8"]}' ||
  fail "existing backend roles, users and hosts kept: $(jq -c .rolesmapping.relayhistory_indexer "$STUB_STATE")"
patches="$(grep '"method": "PATCH"' "$STUB_LOG")"
grep -q '"put": "rolesmapping/relayhistory_indexer"' <<<"$patches" || fail "an existing mapping is changed with PATCH"
[[ "$(grep '"method": "PUT"' "$STUB_LOG" | grep -o '"put": "[^"]*"')" == '"put": "roles/relayhistory_reader"' ]] ||
  fail "only the absent reader role is PUT; nothing existing is replaced"
grep -q 'not written' "$T/out" && grep -q 'mapping relayhistory_reader already has everything' "$T/out" || fail "a mapping that is already right is not written"
grep -q 'WARN  role relayhistory_indexer also grants more than the workload needs (cluster: cluster_composite_ops_ro; audit-\*: read)' "$T/out" || fail "extra grants shown as WARN"
q '.rolesmapping.relayhistory_reader.users == ["dash"] and .rolesmapping.relayhistory_reader.backend_roles == ["'"$RD"'"]' || fail "reader mapping kept, no duplicate ARN"
q '.roles.relayhistory_indexer.cluster_permissions == ["cluster_monitor","indices:data/write/bulk","cluster_composite_ops_ro","indices:data/read/mget"]' || fail "role keeps its cluster grants and gains mget"
q '.roles.relayhistory_indexer.index_permissions[1] == {"index_patterns":["audit-*"],"allowed_actions":["read"]}' || fail "role keeps other index patterns"
q '.roles.relayhistory_indexer.index_permissions[0].allowed_actions == ["write","create_index"]
   and .roles.relayhistory_indexer.index_permissions[2] == {"index_patterns":["relayhistory-*"],"allowed_actions":["indices:data/write/bulk*","indices:monitor/settings/get","indices:admin/mapping/put","indices:data/read/search*","indices:data/read/scroll*","indices:data/read/mget*","indices:data/write/delete/byquery","indices:admin/refresh*","indices:admin/get"]}' ||
  fail "existing entries untouched; one appended entry holds only the missing actions (nothing addressed by position): $(jq -c .roles.relayhistory_indexer.index_permissions "$STUB_STATE")"
! grep -q '"path": "/index_permissions/[0-9]' "$STUB_LOG" || fail "no patch addresses an entry by position"
q '.roles.relayhistory_indexer.description == "ops"' || fail "description kept"
grep -q 'kept every entry it had before' "$T/out" || fail "readback asserts nothing was dropped"
ok "existing mapping entries and role grants are preserved; mget added"

# 3 a failed or unsafe read means no write at all.
existing='{"roles":{},"rolesmapping":{"relayhistory_reader":{"backend_roles":["arn:aws:iam::111122223333:role/keep"],"users":["keep"],"hosts":[]}}}'
for fault in 'GET rolesmapping/relayhistory_reader=500|{"error":"boom"}' \
             'GET rolesmapping/relayhistory_reader=403|{"status":"FORBIDDEN"}' \
             'GET rolesmapping/relayhistory_reader=401|' \
             'GET rolesmapping/relayhistory_reader=000' \
             'GET rolesmapping/relayhistory_reader=200|' \
             'GET rolesmapping/relayhistory_reader=200|<html>sign in</html>' \
             'GET rolesmapping/relayhistory_reader=200|{"other":{}}' \
             'GET rolesmapping/relayhistory_reader=404|<html>not here</html>' \
             'GET rolesmapping/relayhistory_reader=404|{"message":"Not Found"}' \
             'GET rolesmapping/relayhistory_reader=404|' \
             'GET rolesmapping/relayhistory_reader=404|   ' \
             'GET rolesmapping/relayhistory_reader=200|   ' \
             'GET rolesmapping/relayhistory_reader=200|{"relayhistory_reader":{}}{"relayhistory_reader":{}}' \
             'GET roles/relayhistory_indexer=502|' \
             'GET roles/relayhistory_reader=200|{"relayhistory_reader":"x"}'; do
  state "$existing"
  run "STUB_FAULT=$fault" -- --direct
  [[ $rc == 1 ]] || fail "[$fault] exits 1 (rc $rc)"
  [[ "$(puts)" == 0 ]] || fail "[$fault] no PUT before the failed read"
  grep -q 'nothing written' "$T/out" || fail "[$fault] says nothing was written"
  [[ "$(cat "$STUB_STATE")" == "$existing" ]] || fail "[$fault] state unchanged"
done
ok "500/403/401/timeout/empty/blank/non-JSON/wrong-shape/two-document/proxy-404 reads abort before any write"

# Another admin adds a backend role between this run's read and its write: kept.
state '{"roles":{},"rolesmapping":{"relayhistory_indexer":{"backend_roles":["arn:aws:iam::111122223333:role/first"],"users":[],"hosts":[]}}}'
run "STUB_RACE=rolesmapping/relayhistory_indexer=arn:aws:iam::111122223333:role/late-arrival" -- --direct --indexer-only
[[ $rc == 0 ]] || fail "race run exits 0 (rc $rc)"
q '.rolesmapping.relayhistory_indexer.backend_roles == ["arn:aws:iam::111122223333:role/first","arn:aws:iam::111122223333:role/late-arrival","'"$IDX"'","'"$IDX_SHORT"'"]' ||
  fail "a backend role added after the read is kept: $(jq -c .rolesmapping.relayhistory_indexer "$STUB_STATE")"
ok "concurrent change between read and write is kept (additive PATCH)"

# OpenSearch stores an empty list as an absent field: "/backend_roles/-" would be
# refused (400 Missing field), so an empty list is set whole.
state '{"roles":{},"rolesmapping":{"relayhistory_reader":{"backend_roles":[],"users":["dash"],"hosts":[]}}}'
run -- --direct --reader-only
[[ $rc == 0 ]] || fail "empty backend_roles run exits 0 (rc $rc)"
writes="$(grep '"put": "rolesmapping/relayhistory_reader"' "$STUB_LOG")"
grep -q '"path": "/backend_roles", "value": \["'"$RD"'"\]' <<<"$writes" ||
  fail "an empty backend_roles list is set whole"
q '.rolesmapping.relayhistory_reader.users == ["dash"]' || fail "users kept when backend_roles was empty"
ok "empty backend_roles: set whole (OpenSearch has no list to append to), users kept"

# A document- or field-restricted entry for the pattern is refused, and never credited.
for restriction in '"dls":"{\"term\":{\"project\":\"demo\"}}"' '"fls":["~secret"]' '"masked_fields":["user"]'; do
  restricted='{"roles":{"relayhistory_reader":{"index_permissions":[{"index_patterns":["relayhistory-*"],"allowed_actions":["read"],'"$restriction"'}]}},"rolesmapping":{}}'
  state "$restricted"
  run -- --direct --reader-only
  [[ $rc == 1 && "$(puts)" == 0 ]] && grep -q 'document- or field-level restricted' "$T/out" ||
    fail "[$restriction] restricted entry refused before any write (rc $rc)"
  run -- --direct --reader-only --check
  [[ $rc == 1 ]] && grep -q 'FAIL  role relayhistory_reader lacks required permissions' "$T/out" || fail "[$restriction] --check does not credit a restricted entry"
done
# A restricted entry next to an unrestricted one for the same pattern still refuses (conservative).
state '{"roles":{"relayhistory_reader":{"index_permissions":[{"index_patterns":["relayhistory-*"],"allowed_actions":["read"],"dls":"{\"x\":1}"},{"index_patterns":["relayhistory-*"],"allowed_actions":[]}]}},"rolesmapping":{}}'
run -- --direct --reader-only
[[ $rc == 1 && "$(puts)" == 0 ]] || fail "restricted entry with an unrestricted sibling still refused (rc $rc)"
ok "DLS/FLS/masked entries: refused before any write and never credited"

# A restricted entry that only overlaps the pattern (a multi-pattern or wider glob, or
# one whose disjointness cannot be proven) is refused too, naming the entry.
# shellcheck disable=SC2016 # an OpenSearch ${user.name} pattern, not shell
for pats in '["relayhistory-*","audit-*"]' '["relayhistory*"]' '["*"]' \
  '["relay*-private"]' '["*-private"]' '["relay*"]' '["r*y-*"]' '["relayhistory-?ecret"]' \
  '["/relay.*/"]' '["relayhistory-${user.name}"]'; do
  state '{"roles":{"relayhistory_indexer":{"cluster_permissions":["cluster_monitor"],"index_permissions":[{"index_patterns":'"$pats"',"allowed_actions":["read"],"dls":"{\"x\":1}"}]}},"rolesmapping":{}}'
  run -- --direct --indexer-only
  [[ $rc == 1 && "$(puts)" == 0 ]] && grep -q 'restricted entry covering relayhistory-\*' "$T/out" &&
    grep -qF "\"index_patterns\":$pats" "$T/out" || fail "[$pats] overlapping restricted entry refused, naming it (rc $rc)"
done
for pats in '["audit-*"]' '["other-index"]' '["audit(-*","a+b[1]{2}|c$^"]'; do
  state '{"roles":{"relayhistory_indexer":{"cluster_permissions":["cluster_monitor"],"index_permissions":[{"index_patterns":'"$pats"',"allowed_actions":["read"],"dls":"{\"x\":1}"}]}},"rolesmapping":{}}'
  run -- --direct --indexer-only
  [[ $rc == 0 ]] || fail "[$pats] a restricted entry on an unrelated pattern (regex characters included) does not block (rc $rc)"
done
ok "restricted entries not proven disjoint from the pattern (overlapping or unprovable globs, regex, variables) are refused; disjoint ones are not"

# The object changes between the plan and the write: stop.
state '{"roles":{},"rolesmapping":{"relayhistory_indexer":{"backend_roles":["arn:aws:iam::111122223333:role/first"],"users":[],"hosts":[]}}}'
run "STUB_CHANGE_ON_GET=rolesmapping/relayhistory_indexer=2" -- --direct --indexer-only
[[ $rc == 1 ]] && grep -q 'mapping relayhistory_indexer changed since it was read' "$T/out" || fail "a change between plan and write stops the run (rc $rc)"
! grep '"put": "rolesmapping/relayhistory_indexer"' "$STUB_LOG" >/dev/null || fail "no write to the changed mapping"
state '{"roles":{},"rolesmapping":{}}'
run "STUB_CREATE_ON_GET=rolesmapping/relayhistory_indexer=2" -- --direct --indexer-only
[[ $rc == 1 ]] && grep -q 'mapping relayhistory_indexer was created by someone else' "$T/out" || fail "a concurrent create stops the run (rc $rc)"
q '.rolesmapping.relayhistory_indexer.users == ["someone-else"]' || fail "the other admin's mapping is not replaced"
ok "pre-write re-read: a change or a concurrent create since the plan stops the run"

# A second apply writes nothing.
state '{"roles":{},"rolesmapping":{}}'
run -- --direct --reader-only
run -- --direct --reader-only
[[ $rc == 0 && "$(puts)" == 0 ]] || fail "a second apply writes nothing (rc $rc)"
ok "second apply: no writes"

# A reserved role is refused without writing.
state '{"roles":{"relayhistory_reader":{"reserved":true,"index_permissions":[]}},"rolesmapping":{}}'
run -- --direct
[[ $rc == 1 && "$(puts)" == 0 ]] || fail "reserved role refused, nothing written (rc $rc)"
ok "reserved role: refused, nothing written"

# A failed PUT fails the run.
state '{"roles":{},"rolesmapping":{}}'
run "STUB_FAULT=PUT rolesmapping/relayhistory_indexer=403|{\"status\":\"FORBIDDEN\",\"message\":\"no permissions\"}" -- --direct
[[ $rc == 1 ]] && grep -q 'PUT mapping relayhistory_indexer failed (HTTP 403)' "$T/out" || fail "a failed PUT exits 1 (rc $rc)"
ok "failed PUT exits 1"

# A login the domain refuses stops before anything else.
run "STUB_FAULT=GET _plugins/_security/authinfo=401|" -- --direct
[[ $rc == 1 && "$(puts)" == 0 ]] && grep -q 'refused this login' "$T/out" || fail "refused login exits 1 (rc $rc)"
ok "refused login: exit 1, nothing written"

# 4 --check is read-only and fails on what is missing.
state '{"roles":{},"rolesmapping":{}}'
run -- --direct --check
[[ $rc == 1 && "$(puts)" == 0 ]] || fail "--check on an empty domain exits 1 without PUT (rc $rc)"
grep -q 'FAIL  role relayhistory_indexer missing' "$T/out" || fail "--check names the missing role"
ok "--check: no PUT, missing roles FAIL"

# Readback catches a role without _mget (#572) and a mapping without the path-less form.
state '{"roles":{"relayhistory_indexer":{"cluster_permissions":["cluster_monitor","indices:data/write/bulk"],
  "index_permissions":[{"index_patterns":["relayhistory-*"],"allowed_actions":["write","create_index","indices:data/write/bulk*","indices:monitor/settings/get","indices:admin/mapping/put","indices:data/read/search*","indices:data/read/scroll*","indices:data/read/mget*","indices:data/write/delete/byquery","indices:admin/refresh*","indices:admin/get"]}]},
  "relayhistory_reader":{"index_permissions":[{"index_patterns":["relayhistory*"],"allowed_actions":["read"]}]}},
  "rolesmapping":{"relayhistory_indexer":{"backend_roles":["'"$IDX"'"]},"relayhistory_reader":{"backend_roles":["'"$RD"'"]}}}'
run -- --direct --check
[[ $rc == 1 && "$(puts)" == 0 ]] || fail "--check on drift exits 1 without PUT (rc $rc)"
grep -q 'FAIL  role relayhistory_indexer lacks required permissions' "$T/out" || fail "missing cluster mget reported"
grep -q "FAIL  mapping relayhistory_indexer lacks $IDX_SHORT" "$T/out" || fail "missing path-less form reported"
grep -q 'FAIL  role relayhistory_reader lacks required permissions' "$T/out" || fail "pattern drift relayhistory* vs relayhistory-* reported"
grep -q 'PASS  mapping relayhistory_reader' "$T/out" || fail "a right mapping passes"
ok "readback: missing _mget, missing path-less ARN and index-pattern drift FAIL"

# The fix: apply, then --check passes.
run -- --direct
[[ $rc == 0 ]] || fail "apply fixes the drift (rc $rc)"
q '.roles.relayhistory_reader.index_permissions | length == 2' || fail "drifted pattern entry kept, release pattern added"
run -- --direct --check
[[ $rc == 0 && "$(puts)" == 0 ]] || fail "--check passes after apply (rc $rc)"
ok "apply fixes the drift; --check then passes"

# --indexer-only, INDEX_PREFIX.
state '{"roles":{},"rolesmapping":{}}'
run INDEX_PREFIX=sessions READER_ROLE_ARN= -- --direct --indexer-only
[[ $rc == 0 ]] || fail "--indexer-only exits 0 (rc $rc)"
q '(.roles | keys) == ["relayhistory_indexer"] and .roles.relayhistory_indexer.index_permissions[0].index_patterns == ["sessions-*"]' || fail "--indexer-only with INDEX_PREFIX"
ok "--indexer-only and INDEX_PREFIX"

# Usage errors exit 2.
run INDEXER_ROLE_ARN=not-an-arn -- --direct
[[ $rc == 2 ]] || fail "bad ARN exits 2 (rc $rc)"
run OS_AUTH=token -- --direct
[[ $rc == 2 ]] || fail "bad OS_AUTH exits 2 (rc $rc)"
ok "usage errors exit 2"

# 5 SigV4 through the relay pod: keys only in the config file, never exported or in argv.
state '{"roles":{},"rolesmapping":{}}'
run OS_AUTH=sigv4 OPENSEARCH_URL= OPENSEARCH_ENDPOINT=vpc-relay-abc123.us-west-2.es.amazonaws.com KUBE_CONTEXT=stub-ctx --
[[ $rc == 0 ]] || fail "sigv4 relay run exits 0 (rc $rc)"
argv="$(grep '"argv"' "$STUB_LOG" | grep -v '127.0.0.1:19443/"' || true)"
grep -q '"--aws-sigv4", "aws:amz:us-west-2:es"' <<<"$argv" || fail "SigV4 scope from the endpoint's region"
grep -q '"--noproxy", "\*", "--connect-to", "vpc-relay-abc123.us-west-2.es.amazonaws.com:443:127.0.0.1:19443"' <<<"$argv" || fail "--connect-to the port-forward, never through a proxy"
! grep -q 'STUB-SECRET-ACCESS-KEY\|STUB-SESSION-TOKEN' <<<"$argv" || fail "keys not in argv"
! grep -q '"secret_in_env": true' "$STUB_LOG" || fail "keys not exported"
grep -q 'x-amz-security-token: STUB-SESSION-TOKEN' "$STUB_LOG" || fail "session token in the config file"
grep -q 'kubectl --context stub-ctx -n default run opensearch-roles-relay-' "$STUB_KLOG" || fail "relay pod created in default"
grep -q '"runAsNonRoot":true' "$STUB_KLOG" || fail "relay pod runs as non-root"
grep -q 'TCP:vpc-relay-abc123.us-west-2.es.amazonaws.com:443' "$STUB_KLOG" || fail "relay forwards to the endpoint"
grep -q 'kubectl --context stub-ctx -n default delete pod opensearch-roles-relay-' "$STUB_KLOG" || fail "relay pod deleted on exit"
ok "sigv4 via relay pod: signed for the domain region, keys only in the private config, pod deleted"

# Something else already answers on the local port: stop before sending credentials.
state '{"roles":{},"rolesmapping":{}}'
run STUB_PF_BUSY=1 OPENSEARCH_URL= OPENSEARCH_ENDPOINT=vpc-relay-abc123.us-west-2.es.amazonaws.com --
[[ $rc == 1 ]] && grep -q 'local port 19443 is already in use' "$T/out" || fail "busy local port refused (rc $rc)"
! grep -q 'kubectl.* port-forward' "$STUB_KLOG" || fail "no port-forward over a busy port"
# The port-forward exits: stop, never probe something else.
run STUB_PF_DIES=1 OPENSEARCH_URL= OPENSEARCH_ENDPOINT=vpc-relay-abc123.us-west-2.es.amazonaws.com --
[[ $rc == 1 ]] && grep -q 'kubectl port-forward exited' "$T/out" || fail "dead port-forward stops the run (rc $rc)"
[[ "$(puts)" == 0 ]] && ! grep -q '_security' "$STUB_LOG" || fail "no OpenSearch request after the port-forward died"
grep -q 'delete pod opensearch-roles-relay-' "$STUB_KLOG" || fail "relay pod deleted after a failed port-forward"
ok "relay: busy local port and a dead port-forward stop before any OpenSearch request"

# OPENSEARCH_URL implies --direct: no relay pod.
run OPENSEARCH_URL=https://search.stub.test --
[[ $rc == 0 ]] && ! grep -q ' run ' "$STUB_KLOG" || fail "OPENSEARCH_URL runs direct (rc $rc)"
ok "OPENSEARCH_URL implies --direct"

# The Helm Job uses this same entry point and only mounts the Secret files.
mkdir "$T/admin"
cp "$pw" "$T/admin/password"
printf 'test-admin' >"$T/admin/username"
admin_run() { run FGAC_SECRET_DIR="$T/admin" "$@" -- --admin-secret; }
for url in http://vpc-test.us-west-2.es.amazonaws.com https://wrong.test \
  https://user:private@vpc-test.us-west-2.es.amazonaws.com https://vpc-test.us-west-2.es.amazonaws.com/path; do
  printf '%s' "$url" >"$T/admin/endpoint"
  admin_run
  [[ $rc != 0 && ! -s "$STUB_LOG" ]] || fail "unsafe admin endpoint reached curl"
  ! grep -Fq "$url" "$T/out" || fail "unsafe endpoint logged"
done
ok "hook rejects unsafe endpoints before any request"
printf 'https://vpc-test.us-west-2.es.amazonaws.com' >"$T/admin/endpoint"
state '{"roles":{},"rolesmapping":{}}'
printf 'invalid\ncredential' >"$T/admin/password"
admin_run
[[ $rc != 0 && ! -s "$STUB_LOG" ]] || fail "multiline password reached curl"
! grep -q 'credential' "$T/out" || fail "invalid password logged"
cp "$pw" "$T/admin/password"
admin_run "STUB_FAULT=PUT rolesmapping/relayhistory_reader=503|private-response"
[[ $rc != 0 ]] && ! grep -Eq 'private-response|test-admin|Stub-Admin' "$T/out" || fail "failed hook disclosed credentials or response"
admin_run
[[ $rc == 0 && "$(puts)" == 1 ]] || fail "hook retry must finish only the missing mapping"
admin_run
[[ $rc == 0 && "$(puts)" == 0 ]] && ! grep -q '"patch"' "$STUB_LOG" || fail "completed hook retry wrote again"
ok "hook recovers a partial failure and a subsequent run performs no writes"

echo "# $pass passed"
