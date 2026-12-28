#!/usr/bin/env bash
# Offline tests for configure-rds.sh's guarded steps, called one by one: the
# database decision, the Secret backup's failure paths, the login re-key's
# refusals and its Job script's sign-in classification, and the setup-key
# port-forward. configure-rds.sh is sourced with CONFIGURE_RDS_LIB_ONLY=1;
# kubectl, helm, psql and curl's target are mocks. Nothing contacts a cluster.
# (configure-rds-chart-test.sh runs the same steps through the whole script;
# configure-rds-db-postgres-test.sh runs the SQL against real PostgreSQL.)
set -euo pipefail
TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$(cd -- "${TEST_DIR}/.." && pwd)/configure-rds.sh"
TEST_BASH="${TEST_BASH:-bash}"
tmp="$(mktemp -d)"
LIVE=""
trap '{ [[ -z "$LIVE" ]] || kill "$LIVE" 2>/dev/null; } || true; rm -rf "$tmp"' EXIT
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$*"; }
bin="$tmp/bin"; mkdir -p "$bin" "$tmp/secrets" "$tmp/state"
export MOCK_LOG="$tmp/argv.log" MOCK_SECRETS="$tmp/secrets" MOCK_STATE="$tmp/mockstate"
mkdir -p "$MOCK_STATE"

# kubectl: every argv recorded. Secrets from $MOCK_SECRETS/<name>.json, read
# number N from <name>.json.N when present (a Secret that changes between reads);
# Forbidden when $MOCK_STATE/forbid-<name> exists. Jobs, logs, port-forward.
cat >"$bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
printf 'kubectl' >>"$MOCK_LOG"; printf ' %q' "$@" >>"$MOCK_LOG"; printf '\n' >>"$MOCK_LOG"
args=" $* "
case "$args" in
  *" get secret "*" -o json "*)
    n="$(sed -E 's/.* get secret ([^ ]+) -o json .*/\1/' <<<"$args")"
    [[ -e "$MOCK_STATE/forbid-$n" ]] && { echo "Error from server (Forbidden): secrets \"$n\" is forbidden" >&2; exit 1; }
    c=$(( $(cat "$MOCK_STATE/reads-$n" 2>/dev/null || echo 0) + 1 )); echo "$c" >"$MOCK_STATE/reads-$n"
    [[ -f "$MOCK_SECRETS/$n.json.$c" ]] && { cat "$MOCK_SECRETS/$n.json.$c"; exit 0; }
    [[ -f "$MOCK_SECRETS/$n.json" ]] && { cat "$MOCK_SECRETS/$n.json"; exit 0; }
    echo "Error from server (NotFound): secrets \"$n\" not found" >&2; exit 1 ;;
  *" get secret agent-relay-secrets -o jsonpath={.data.selfhost-bootstrap-token} "*)
    jq -j '.data["selfhost-bootstrap-token"] // empty' "$MOCK_SECRETS/agent-relay-secrets.json" ;;
  *" create --dry-run=client --validate=false -f "*)
    [[ -e "$MOCK_STATE/parse-fail" ]] && { echo "error: unable to decode" >&2; exit 1; }
    f="$(sed -E 's/.* -f ([^ ]+) -o name .*/\1/' <<<"$args")"; jq -r '.items[].metadata.name | "secret/" + .' "$f" ;;
  *" port-forward "*)
    case "${MOCK_PF:-ok}" in
      ok) exec python3 "$MOCK_STATE/relay.py" ;;
      fail) echo 'error: unable to forward port because pod is not running' >&2; exit 1 ;;
      # A forward that kubectl reports but nothing answers on.
      noready) p="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
        echo "Forwarding from 127.0.0.1:$p -> 8787"; exec sleep 60 ;;
    esac ;;
  *" create secret generic "*|*" create configmap "*|*" delete "*|*" apply "*) cat >/dev/null 2>&1 || true; touch "$MOCK_STATE/mutated" ;;
esac
exit 0
MOCK
# helm status: MOCK_HELM_OUT on stderr, exit MOCK_HELM_RC.
cat >"$bin/helm" <<'MOCK'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >>"$MOCK_LOG"
[[ -n "${MOCK_HELM_OUT:-}" ]] && printf '%s\n' "$MOCK_HELM_OUT" >&2
exit "${MOCK_HELM_RC:-0}"
MOCK
# curl: argv recorded, then the real curl.
real_curl="$(command -v curl)"
cat >"$bin/curl" <<MOCK
#!/usr/bin/env bash
printf 'curl' >>"\$MOCK_LOG"; printf ' %q' "\$@" >>"\$MOCK_LOG"; printf '\n' >>"\$MOCK_LOG"
for arg in "\$@"; do
  case "\$arg" in http://127.0.0.1:18787/*) echo fixed-port >>"\$MOCK_LOG"; exit 1;; esac
done
exec "$real_curl" "\$@"
MOCK
printf '#!/usr/bin/env bash\nexit 0\n' >"$bin/aws"
chmod +x "$bin"/*

# lib <commands>: runs <commands> in a fresh shell that sourced configure-rds.sh's helpers.
lib() {
  env PATH="$bin:$PATH" CONFIGURE_RDS_LIB_ONLY=1 KUBE_CONTEXT=ctx NAMESPACE=agent-relay RELEASE=agent-relay \
    STATE_DIR="$tmp/state" AWS_REGION=us-west-2 RDS_HOST=db.abc.us-west-2.rds.amazonaws.com WORK="$tmp/work" \
    PSQL_IMAGE=img@sha256:1 JOB_POLL_SECONDS=0 "$TEST_BASH" -c 'S="$1" C="$2"; set --; source "$S"; eval "$C"' _ "$SCRIPT" "$1"
}
mkdir -p "$tmp/work"
sec() { # name key=value...
  local n="$1"; shift; local data='{}' kv
  for kv in "$@"; do data="$(jq -c --arg k "${kv%%=*}" --arg v "$(printf '%s' "${kv#*=}" | base64 | tr -d '\n')" '. + {($k): $v}' <<<"$data")"; done
  jq -n --arg n "$n" --argjson d "$data" '{kind: "Secret", type: "Opaque", metadata: {name: $n, namespace: "agent-relay", resourceVersion: "7"}, data: $d}'
}

# --- 1. The database decision -------------------------------------------------
decide() { lib 'db_decision' <<<"$1"; }
row() { # db master_owned rows
  printf 'DB %s owner=postgres master_owned=%s tables=%s views=0 sequences=0 types=0 routines=0 schemas=0 other=0 rows=%s\n' "$1" "$2" "$2" "$3"; }
ABSENT=$'DB relaycontrol absent\nDB relaycast absent\nDB hoopdb absent\nDONE'
[[ "$(decide "$ABSENT")" == "in place OK"* ]] || fail "decision: a fresh server is not in place OK"
d="$(decide "$(row relaycontrol 0 users:5,organizations:2,workspaces:9; row relaycast 0 none; row hoopdb 0 sessions:1000+; echo DONE)")"
[[ "$d" == "in place OK"* ]] || fail "decision: a healthy dedicated install with data is not in place OK: $d"
SEED="$(row relaycontrol 110 users:1,organizations:1,workspaces:0; row relaycast 0 none; row hoopdb 0 none; echo DONE)"
d="$(decide "$SEED")"
[[ "$d" == "reset needed: 110 master-owned object(s)"* && "$d" == *"--reown-master-objects hands them to the dedicated owners in place and keeps every row" ]] \
  || fail "decision: the install seed is not reset needed with the re-own path: $d"
d="$(decide "$(row relaycontrol 110 users:2,organizations:1,workspaces:0; row relaycast 0 none; row hoopdb 0 none; echo DONE)")"
[[ "$d" == "data present: STOP."*"never --reset-databases"* ]] || fail "decision: 2 users is not data: $d"
d="$(decide "$(row relaycontrol 110 users:1,organizations:1,workspaces:1; row relaycast 0 none; row hoopdb 0 none; echo DONE)")"
[[ "$d" == "data present: STOP."* ]] || fail "decision: a workspace is not data: $d"
d="$(decide "$(row relaycontrol 3 users:0; row relaycast 0 messages:4; row hoopdb 0 none; echo DONE)")"
[[ "$d" == "data present: STOP."* ]] || fail "decision: rows in another database (a reset drops all three) are not data: $d"
d="$(decide "$(row relaycontrol 110 users:unknown; row relaycast 0 none; row hoopdb 0 none; echo DONE)")"
[[ "$d" == "data present: STOP."*"could not be read"* ]] || fail "decision: an unreadable count is not treated as data: $d"
d="$(decide "$(row relaycontrol 0 none; echo 'DB relaycast ERROR timeout'; row hoopdb 0 none; echo DONE)")"
[[ "$d" == UNKNOWN:* ]] || fail "decision: a database that could not be checked is not UNKNOWN: $d"
d="$(decide "$(row relaycontrol 0 none; row hoopdb 0 none; echo DONE)")"
[[ "$d" == UNKNOWN:* ]] || fail "decision: a missing database line is not UNKNOWN: $d"
d="$(decide "$(row relaycontrol 0 none; row relaycast 0 none; row hoopdb 7 none; echo DONE)")"
[[ "$d" == "reset needed"*"--reown-master-objects does not apply" ]] || fail "decision: master-owned HoopDb objects offer the re-own: $d"
[[ "$(lib 'master_owned relaycontrol' <<<"$SEED")" == 110 && "$(lib 'master_owned relaycast' <<<"$ABSENT")" == 0 ]] || fail "master_owned parse"
pass "the database decision: in place OK / reset needed (the install seed: 1 user, 1 organization, no workspace) / data present: STOP / UNKNOWN, with the re-own path only where it applies"

# --- 2. The Secret backup -----------------------------------------------------
ALL5="agent-relay-secrets agent-relay-read-api agent-relay-ingest-edge-runtime search-indexer-runtime search-indexer-owner"
reset_mock() { rm -f "$MOCK_STATE"/reads-* "$MOCK_STATE"/forbid-* "$MOCK_STATE/parse-fail" "$MOCK_STATE/mutated" "$tmp"/secrets/*; : >"$MOCK_LOG"; rm -rf "$tmp/state/backups"; }
fill_secrets() {
  sec agent-relay-secrets selfhost-encryption-key=ENC-KEY-VALUE-0001 SUMMARY_MASTER_KEYS=k1:SUMMARY-VALUE-0002 selfhost-bootstrap-token=BOOT-TOKEN-0003 >"$tmp/secrets/agent-relay-secrets.json"
  for n in agent-relay-read-api agent-relay-ingest-edge-runtime search-indexer-runtime search-indexer-owner; do sec "$n" k=v-$n >"$tmp/secrets/$n.json"; done
}
reset_mock; fill_secrets
out="$(lib 'rc=0; backup_install_secrets before || rc=$?; echo "rc=$rc file=$BACKUP_FILE"')"
[[ "$out" == *"rc=0 file=$tmp/state/backups/"*"-before-"*"/secrets.json" ]] || fail "backup ok: $out"
f="$(sed -n 's/.*rc=0 file=//p' <<<"$out")"
for n in $ALL5; do
  [[ "$(jq -S -c --arg n "$n" '.items[] | select(.metadata.name == $n) | .data' "$f")" == "$(jq -S -c .data "$tmp/secrets/$n.json")" ]] || fail "backup ok: $n differs"
done
[[ "$(jq -r '.items[0] | .metadata | keys | join(",")' "$f")" == name,namespace ]] || fail "backup ok: carries server metadata (resourceVersion) a restore would trip on"
grep -q 'ENC-KEY-VALUE-0001\|RU5DLUtFWS1WQUxVRS0wMDAx\|BOOT-TOKEN-0003' "$MOCK_LOG" && fail "backup ok: a Secret value reached argv"
[[ -z "$(ls -A "$(dirname "$f")" | grep -v '^secrets.json$')" ]] || fail "backup ok: scratch files left next to the backup"
pass "backup: all five Secrets, every value equal to the cluster's, restorable metadata only, no value on argv, no scratch files left"

reset_mock; fill_secrets; touch "$MOCK_STATE/forbid-agent-relay-ingest-edge-runtime"
out="$(lib 'rc=0; backup_install_secrets before || rc=$?; echo "rc=$rc file=$BACKUP_FILE"')"
[[ "$out" == *"could not read Secret agent-relay-ingest-edge-runtime for the backup"*"rc=2 file=" ]] || fail "backup forbidden: $out"
nothing_left() { [[ -z "$(find "$tmp/state/backups" -mindepth 1 2>/dev/null)" ]]; }
nothing_left || fail "backup forbidden: something was left in the backups folder: $(find "$tmp/state/backups" -mindepth 1)"
pass "backup: a Forbidden read is a failure (rc 2), never 'absent', and leaves nothing behind"

reset_mock; fill_secrets
sec agent-relay-secrets selfhost-encryption-key=ROTATED-BY-SOMEONE SUMMARY_MASTER_KEYS=k1:SUMMARY-VALUE-0002 >"$tmp/secrets/agent-relay-secrets.json.2"
out="$(lib 'rc=0; backup_install_secrets before || rc=$?; echo "rc=$rc file=$BACKUP_FILE"')"
[[ "$out" == *"Secret agent-relay-secrets changed while it was backed up"*"rc=2 file=" ]] || fail "backup changed: $out"
nothing_left || fail "backup changed: the unverified copy was left behind"
reset_mock; fill_secrets; touch "$MOCK_STATE/parse-fail"
out="$(lib 'rc=0; backup_install_secrets before || rc=$?; echo "rc=$rc file=$BACKUP_FILE"')"
[[ "$out" == *"does not parse as the Secrets it should hold"*"rc=2 file=" ]] || fail "backup parse: $out"
nothing_left || fail "backup parse: the unparsable copy was left behind"
reset_mock
out="$(lib 'rc=0; backup_install_secrets before || rc=$?; echo "rc=$rc file=$BACKUP_FILE"')"
[[ "$out" == *"rc=1 file=" ]] || fail "backup none: $out"
nothing_left || fail "backup none: wrote something"
pass "backup: a value that changes between the copy and the re-read, or a file kubectl cannot parse, fails (rc 2) and leaves nothing; no Secret at all is rc 1"

# release_absent: only helm's own "release: not found".
ra() { lib 'if release_absent; then echo ABSENT; else echo "NOT: $RELEASE_STATUS_ERROR"; fi'; }
export MOCK_HELM_RC MOCK_HELM_OUT
MOCK_HELM_RC=1 MOCK_HELM_OUT='Error: release: not found'; [[ "$(ra 1 x)" == ABSENT ]] || fail "release_absent: not found"
MOCK_HELM_OUT=$'WARNING: Kubernetes configuration file is group-readable. This is insecure.\nError: release: not found'
[[ "$(ra 1 x)" == ABSENT ]] || fail "release_absent: a kubeconfig WARNING line hid not found"
for e in 'Error: Kubernetes cluster unreachable: context "ctx" does not exist' \
         'Error: Kubernetes cluster unreachable: Get "https://x/version": dial tcp: i/o timeout' \
         'Error: query: failed to query with labels: secrets is forbidden: User "u" cannot list resource "secrets"' \
         'Error: release: not found but also: Unauthorized'; do
  MOCK_HELM_OUT="$e"; [[ "$(ra 1 x)" == "NOT: "* ]] || fail "release_absent: '$e' counted as fresh"
done
MOCK_HELM_RC=0 MOCK_HELM_OUT=''; [[ "$(ra 0 x)" == "NOT: the release exists" ]] || fail "release_absent: an existing release"
unset MOCK_HELM_RC MOCK_HELM_OUT
pass "release_absent: only helm's own 'Error: release: not found' is fresh; unreachable, a missing context, Forbidden or an existing release is not"

# The API persisted the Secret but its reply was lost. A retry must delete
# only the UID and version carrying this attempt's marker.
# The snippet is written to a file first: Bash 3.2 mis-parses a quoted here-doc
# nested in "$(...)" and expands its $WORK in this shell.
cat >"$tmp/ownership.sh" <<'OWNERSHIP'
  mkdir -p "$WORK/owned"
  k() {
    case "$1" in
      create) cp "$WORK/owned/CONFIGURE_RDS_ATTEMPT" "$WORK/server-marker"; return 1 ;;
      get) jq -n --rawfile owner "$WORK/server-marker" '{metadata:{uid:"uid1",resourceVersion:"7"},data:{CONFIGURE_RDS_ATTEMPT:($owner|@base64)}}' ;;
      delete)
        jq -e '.preconditions == {uid:"uid1",resourceVersion:"7"}' >/dev/null || return 1
        echo delete >>"$WORK/deletes"
        [[ -f "$WORK/allow-delete" ]] ;;
    esac
  }
  master_secret_delete
  owned_secret_create "$MASTER_JOB_SECRET" "$WORK/owned" MASTER_SECRET_LIVE && exit 1
  master_secret_delete
  [[ -n "$MASTER_SECRET_LIVE" ]]
  touch "$WORK/allow-delete"
  master_secret_delete
  [[ -z "$MASTER_SECRET_LIVE" ]]
  REKEY_SECRET_NAME=agent-relay-verify-logins
  owned_secret_create "$REKEY_SECRET_NAME" "$WORK/owned" REKEY_SECRET_LIVE && exit 1
  printf foreign >"$WORK/server-marker"
  login_secret_delete
  [[ -z "$REKEY_SECRET_LIVE" && "$(wc -l <"$WORK/deletes")" -eq 2 ]]
OWNERSHIP
out="$(lib "$(cat "$tmp/ownership.sh")" 2>&1)" || fail "ambiguous create or foreign Secret reconciliation: $out"
[[ "$out" == *"kubectl --context ctx delete --raw"* ]] || fail "master cleanup: no guarded recovery command"
pass "ambiguous create retains ownership for retry; UID-conditional cleanup skips foreign Secrets"

lib 'f="$WORK/eraser"; : >"$f"; eraser_placeholder "$f"; [[ "$(wc -c <"$f")" -eq 48 ]]; cp "$f" "$f.saved"; eraser_placeholder "$f"; cmp -s "$f" "$f.saved"' || fail "eraser placeholder recovery"
pass "zero-byte eraser placeholder recovers and a valid file survives retries byte for byte"

# Child Jobs and pods need no Helm labels. The inventory joins by Kubernetes
# owner UID and separately checks an unlabelled HPA's scaleTargetRef.
CRON='{"kind":"CronJob","metadata":{"uid":"cron","labels":{"app.kubernetes.io/instance":"agent-relay"}},"spec":{"suspend":true}}'
JOB='{"kind":"Job","metadata":{"uid":"job","ownerReferences":[{"uid":"cron"}]},"status":{"conditions":[{"type":"Complete","status":"True"}]}}'
POD='{"kind":"Pod","metadata":{"ownerReferences":[{"uid":"job"}]},"status":{"phase":"Running"}}'
DEP='{"kind":"Deployment","metadata":{"name":"control","uid":"dep","labels":{"app.kubernetes.io/instance":"agent-relay"}},"spec":{"replicas":0}}'
HPA='{"kind":"HorizontalPodAutoscaler","spec":{"scaleTargetRef":{"kind":"Deployment","name":"control"}}}'
quiet() {
  jq -s '{items:.}' <<<"$1" >"$tmp/work/controllers.json"
  lib 'k() { cat "$WORK/controllers.json"; }; reset_controllers_quiet'
}
quiet "$CRON $JOB $DEP" || fail "suspended schedule, terminal Job and zero replicas should permit reset"
quiet "$(jq '.status.active=[{uid:"pending"}]' <<<"$CRON")" && fail "suspended schedule still reports active work"
quiet "$CRON $JOB $POD" && fail "unlabelled running pod was ignored"
quiet "$DEP $HPA" && fail "unlabelled release autoscaler was ignored"
quiet "$CRON $(jq 'del(.status)' <<<"$JOB")" && fail "unlabelled pending Job was ignored"
quiet "$(jq '.spec.suspend=false' <<<"$CRON")" && fail "unsuspended schedule was ignored"
quiet "$(jq '.metadata.labels["app.kubernetes.io/instance"]="another" | .spec.suspend=false' <<<"$CRON")" || fail "another release's schedule blocked reset"
pass "reset fences schedules, nonterminal jobs, generated descendants and autoscalers without blocking another release"

# --- 3. The re-key's refusals (before any file or Job) ---------------------------
printf '{"username":"rdsroot","password":"MASTER-PW-xyz"}' >"$tmp/work/admin.json"
for bad in bulls96_session_erase_search rdsroot postgres app_reporting 'control_owner;drop' rds_superuser; do
  reset_mock; rm -rf "$tmp/state/rekey-pending"
  out="$(lib "rekey_logins $(printf '%q' "$bad")" 2>&1)" && fail "rekey $bad: accepted"
  [[ ! -e "$tmp/state/rekey-pending" && ! -e "$MOCK_STATE/mutated" ]] || fail "rekey $bad: a journal or a Job was made before the refusal"
  case "$bad" in
    rdsroot) [[ "$out" == *"is not one of the release's dedicated logins"* || "$out" == *"is the master login"* ]] || fail "rekey master: $out" ;;
    'control_owner;drop') [[ "$out" == *"not a login name"* ]] || fail "rekey injection: $out" ;;
    *) [[ "$out" == *"is not one of the release's dedicated logins"* ]] || fail "rekey $bad: $out" ;;
  esac
done
# The master login itself, even when its name is a dedicated login's.
printf '{"username":"control_owner","password":"MASTER-PW-xyz"}' >"$tmp/work/admin.json"
out="$(lib 'rekey_logins control_owner' 2>&1)" && fail "rekey: the master login was accepted"
[[ "$out" == *"is the master login: it is never re-keyed here"* && ! -e "$tmp/state/rekey-pending" ]] || fail "rekey master-named: $out"
printf '{"username":"postgres","password":"MASTER-PW-xyz"}' >"$tmp/work/admin.json"
# A pending journal for another target, or for other logins, is refused.
reset_mock; rm -rf "$tmp/state/rekey-pending"
pend="$(lib 'rekey_dir')"; mkdir -p "$pend"
printf 'context=other\nnamespace=agent-relay\nregion=us-west-2\nrds_host=db.abc.us-west-2.rds.amazonaws.com\n' >"$pend/target"
printf 'control_owner\n' >"$pend/roles"; printf 'state=pending\n' >"$pend/journal"
out="$(lib 'rekey_logins' 2>&1)" && fail "rekey: another target's journal was used"
[[ "$out" == *"is for another target"* && ! -e "$MOCK_STATE/mutated" ]] || fail "rekey other target: $out"
lib 'rekey_target' >"$pend/target"
out="$(lib 'rekey_logins hoopdb_owner' 2>&1)" && fail "rekey: other logins while one is pending"
[[ "$out" == *"a re-key of other logins is pending"* && ! -e "$MOCK_STATE/mutated" ]] || fail "rekey other logins: $out"
rm -rf "$tmp/state/rekey-pending"
pass "re-key: the master login, unrelated roles, odd names, another target's journal and other pending logins are refused before any file or Job"

# One re-key per STATE_DIR. A run on this host that is alive holds the lock: a
# second run is refused before it reads or writes the journal or starts a Job.
lock="$tmp/state/rekey.lock"; host="$(uname -n)"
sleep 60 & LIVE=$!
reset_mock; rm -rf "$tmp/state/rekey-pending" "$lock" "$lock.takeover"; mkdir -p "$lock"; printf '%s %s n1\n' "$LIVE" "$host" >"$lock/owner"
out="$(lib 'rekey_logins control_owner' 2>&1)" && fail "rekey lock: a second run went ahead"
[[ "$out" == *"another configure-rds.sh run on this STATE_DIR holds the re-key lock"* && ! -e "$tmp/state/rekey-pending" && ! -e "$MOCK_STATE/mutated" ]] \
  || fail "rekey lock: not refused before the journal and Job: $out"
[[ "$(cat "$lock/owner")" == "$LIVE $host n1" ]] || fail "rekey lock: a live owner's lock was changed"
out="$(lib 'die() { if : >&9 2>/dev/null; then echo guard-open; else echo guard-closed; fi; exit 1; }; rekey_lock_acquire' 2>&1)" \
  && fail "rekey lock: a live owner was accepted"
[[ "$out" == *"guard-closed"* && "$out" != *"guard-open"* ]] || fail "rekey lock: refusal kept guard fd 9 open: $out"
# Another host's lock is never broken, even when its pid is not running here.
printf '%s %s n2\n' 999999 other-host.example >"$lock/owner"
out="$(lib 'rekey_logins control_owner' 2>&1)" && fail "rekey lock: another host's lock was broken"
[[ "$out" == *"holds the re-key lock"* && ! -e "$tmp/state/rekey-pending" ]] || fail "rekey lock other host: $out"
# A lock whose owner is not written yet is held.
rm -f "$lock/owner"
out="$(lib 'rekey_lock_acquire' 2>&1)" && fail "rekey lock: an unwritten owner was broken"
[[ "$out" == *"its owner is still being written"* ]] || fail "rekey lock unwritten owner: $out"
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null || true
# A displaced owner's release leaves the replacement's lock alone.
rm -rf "$lock"
out="$(lib 'rekey_lock_acquire && printf "%s\n" "999 elsewhere replacement" >"$STATE_DIR/rekey.lock/owner" && rekey_lock_release && cat "$STATE_DIR/rekey.lock/owner"' 2>&1)" \
  || fail "rekey lock: displaced release: $out"
[[ "$out" == *"999 elsewhere replacement"* && -d "$lock" ]] || fail "rekey lock: a displaced owner removed the replacement's lock: $out"
# Its own lock is released.
rm -rf "$lock"
lib 'rekey_lock_acquire && rekey_lock_release' && [[ ! -e "$lock" ]] || fail "rekey lock: own lock not released"
# A failed retirement leaves the owned lock for dead-owner recovery and closes
# the guard descriptor. The EXIT trap must still remove WORK after that failure.
out="$(lib 'rekey_lock_acquire; mv() { return 1; }; if rekey_lock_release; then echo unexpected-success; else echo release-failed; fi; if : >&9 2>/dev/null; then echo guard-open; else echo guard-closed; fi' 2>&1)"
[[ "$out" == *"release-failed"* && "$out" == *"guard-closed"* && "$out" != *"unexpected-success"* && -d "$lock" ]] \
  || fail "rekey lock: failed retirement did not close the guard and leave the lock: $out"
rm -rf "$lock"
out="$(lib 'rekey_lock_acquire; mkdir -p "$WORK/trap-clean"; mv() { return 1; }; trap '\''rm -rf "$WORK/trap-clean"; rekey_lock_release || true'\'' EXIT' 2>&1)"
[[ "$out" == *"leaving it in place for dead-owner recovery"* && -d "$lock" && ! -e "$tmp/work/trap-clean" ]] \
  || fail "rekey lock: EXIT trap skipped WORK cleanup after failed release: $out"
rm -rf "$lock"
# A failed guard, Python helper, or rename during EXIT must not retain the
# temporary master login or change the run's original exit status.
for failure in guard python rename; do
  setup=''
  case "$failure" in
    guard) setup='rekey_guard_acquire() { REKEY_GUARD_ERROR=busy; return 1; }' ;;
    python) setup='python3() { return 127; }' ;;
    rename) setup='mv() { return 1; }' ;;
  esac
  for expected in 0 7; do
    work="$tmp/work/exit-$failure-$expected"
    out="$(lib "rekey_lock_acquire; WORK=$work; mkdir -p \"\$WORK\"; printf synthetic >\"\$WORK/admin.json\"; master_secret_delete() { [[ ! -e \"\$WORK/admin.json\" && -d \"\$WORK\" ]] || echo admin-cleanup-out-of-order; }; $setup; trap 'rekey_exit_cleanup' EXIT; exit $expected" 2>&1)" && rc=0 || rc=$?
    [[ "$rc" == "$expected" && ! -e "$work" && "$out" == *"dead-owner recovery"* && "$out" != *"admin-cleanup-out-of-order"* ]] \
      || fail "rekey EXIT ($failure, $expected): status or temporary login cleanup was lost: rc=$rc $out"
    rm -rf "$lock"
  done
done
# A Secret cleanup helper may exit the shell before the rest of EXIT cleanup.
# The master login must already be gone when that helper starts.
work="$tmp/work/secret-delete-exits"
out="$(lib "WORK=$work; mkdir -p \"\$WORK\"; printf synthetic >\"\$WORK/admin.json\"; master_secret_delete() { exit 23; }; trap 'rekey_exit_cleanup' EXIT; exit 0" 2>&1)" && rc=0 || rc=$?
[[ "$rc" == 23 && ! -e "$work/admin.json" ]] \
  || fail "rekey EXIT: exiting Secret delete retained the master login: rc=$rc $out"
rm -rf "$work"
# T3746: every local password copy (admin.json, admin.pw and the master,
# re-key and verify Secret scratch directories) is gone before EXIT starts any
# cluster cleanup, which can exit (23 here) or be interrupted. The exit status
# is the one that ended the run (or the helper's own exit), and an owned lock is
# either released or left for dead-owner recovery, never removed half-way.
creds() { # <work>: synthetic credential material in every scratch location
  mkdir -p "$1/master-secret" "$1/rekey-secret" "$1/verify-secret"
  printf synthetic >"$1/admin.json"; printf synthetic >"$1/admin.pw"
  printf synthetic >"$1/master-secret/PGPASSWORD"; printf synthetic >"$1/rekey-secret/PGPASSWORD"
  printf synthetic >"$1/rekey-secret/pw-role_a"; printf synthetic >"$1/verify-secret/pw-role_a"
}
nocreds='for f in admin.json admin.pw master-secret rekey-secret verify-secret; do [[ ! -e "$WORK/$f" ]] || echo "credential-present:$f"; done'
for helper in master_secret_delete login_secret_delete; do
  work="$tmp/work/t3746-$helper"; rm -rf "$work" "$lock"; creds "$work"
  out="$(lib "rekey_lock_acquire; WORK=$work; $helper() { $nocreds; exit 23; }; trap 'rekey_exit_cleanup' EXIT; exit 0" 2>&1)" && rc=0 || rc=$?
  [[ "$rc" == 23 && "$out" != *credential-present* ]] \
    || fail "T3746 ($helper exits 23): a password copy was still on disk when it ran, or the status changed: rc=$rc $out"
  for f in admin.json admin.pw master-secret rekey-secret verify-secret; do [[ ! -e "$work/$f" ]] || fail "T3746 ($helper exits 23): $f left behind"; done
  [[ -d "$lock" && "$(cut -d' ' -f2 "$lock/owner")" == "$host" ]] \
    || fail "T3746 ($helper exits 23): the owned lock was not left whole for dead-owner recovery"
  rm -rf "$lock" "$work"
done
# Interrupted: the run is killed while a Secret delete hangs. Nothing local is left.
work="$tmp/work/t3746-killed"; rm -rf "$work" "$lock"; creds "$work"
( lib "rekey_lock_acquire; WORK=$work; master_secret_delete() { $nocreds >\"\$WORK/../t3746-killed.seen\"; echo \$\$ >\"\$WORK/../t3746-killed.hang\"; sleep 60; }; trap 'rekey_exit_cleanup' EXIT; exit 9" >/dev/null 2>&1 ) & kpid=$!
for _ in $(seq 1 100); do [[ -e "$tmp/work/t3746-killed.hang" ]] && break; sleep 0.05; done
[[ -e "$tmp/work/t3746-killed.hang" ]] || fail "T3746 (interrupted): cleanup did not reach the Secret delete"
sleep 0.1; hpid="$(cat "$tmp/work/t3746-killed.hang")"
pkill -KILL -P "$hpid" 2>/dev/null; kill -KILL "$hpid" 2>/dev/null; wait "$kpid" 2>/dev/null || true
[[ ! -s "$tmp/work/t3746-killed.seen" ]] || fail "T3746 (interrupted): a password copy existed when the Secret delete started: $(cat "$tmp/work/t3746-killed.seen")"
for f in admin.json admin.pw master-secret rekey-secret verify-secret; do [[ ! -e "$work/$f" ]] || fail "T3746 (interrupted): $f left behind"; done
[[ -d "$lock" ]] || fail "T3746 (interrupted): the owned lock vanished instead of staying for dead-owner recovery"
rm -rf "$lock" "$work" "$tmp/work/t3746-killed".*
# Normal exit: the run's status is kept and its lock released.
for expected in 0 7; do
  work="$tmp/work/t3746-normal-$expected"; rm -rf "$work"; creds "$work"
  out="$(lib "rekey_lock_acquire; WORK=$work; master_secret_delete() { $nocreds; }; login_secret_delete() { $nocreds; }; trap 'rekey_exit_cleanup' EXIT; exit $expected" 2>&1)" && rc=0 || rc=$?
  [[ "$rc" == "$expected" && "$out" != *credential-present* && ! -e "$work" && ! -e "$lock" ]] \
    || fail "T3746 (exit $expected): status, scrub order or lock release wrong: rc=$rc $out"
done
# --check-databases has its own EXIT trap: it scrubs before its Secret delete too.
trapline="$(sed -n 's/^  WORK="$(mktemp -d)"; trap '\''\(.*\)'\'' EXIT$/\1/p' "$SCRIPT")"
[[ "$trapline" == "scrub_local_credentials; master_secret_delete; "* ]] || fail "T3746 (check-only): trap does not scrub first: $trapline"
work="$tmp/work/t3746-check"; rm -rf "$work"; creds "$work"
out="$(lib "WORK=$work; master_secret_delete() { $nocreds; exit 23; }; trap '$trapline' EXIT; exit 0" 2>&1)" && rc=0 || rc=$?
[[ "$rc" == 23 && "$out" != *credential-present* && ! -e "$work/admin.json" && ! -e "$work/master-secret" ]] \
  || fail "T3746 (check-only): password copy present during the Secret delete: rc=$rc $out"
rm -rf "$work"
pass "T3746: every local password copy is removed before EXIT's Secret deletes; a delete that exits 23 or is killed leaves none, keeps the status and leaves the owned lock for recovery"
# A guard path replaced after flock is rejected, closed, and reopened at the
# new inode. The helper keeps the old inode locked only until that retry.
out="$(lib 'python3() { unset -f python3; mv "$STATE_DIR/rekey.lock.guard" "$STATE_DIR/rekey.lock.guard.old"; : >"$STATE_DIR/rekey.lock.guard"; command python3 "$@"; }; rekey_guard_acquire 0 && rekey_guard_release' 2>&1)" \
  || fail "rekey guard: replaced inode was not retried: $out"
rm -f "$lock.guard.old"
# A missing Python helper is an unusable guard, not contention, and never
# produces a Python traceback or creates the primary lock.
out="$(lib 'python3() { return 127; }; rekey_lock_acquire' 2>&1)" && fail "rekey guard: missing Python was accepted"
[[ "$out" == *"re-key guard"*"is not usable"* && "$out" != *"another run is acquiring"* && "$out" != *"Traceback"* && ! -e "$lock" ]] \
  || fail "rekey guard: missing Python was reported as contention: $out"
# Cleanup of a retired lock is inside the guard. An interrupted retirement
# must not persist after the next successful acquire and release.
mkdir -p "$lock.stale.synthetic"; printf 'retired\n' >"$lock.stale.synthetic/owner"
lib 'rekey_lock_acquire && rekey_lock_release' || fail "rekey guard: stale cleanup blocked acquisition"
[[ ! -e "$lock.stale.synthetic" ]] || fail "rekey guard: retired lock was not swept"
# The primary lock must bypass a mkdir implementation that incorrectly reports
# success when the directory already exists.
lib 'mkdir() { if [[ "$1" == "$STATE_DIR/rekey.lock" ]]; then touch "$WORK/racy-mkdir-called"; return 0; fi; command mkdir "$@"; }; rekey_lock_acquire && rekey_lock_release' \
  || fail "rekey lock: os.mkdir path failed"
[[ ! -e "$tmp/work/racy-mkdir-called" ]] || fail "rekey lock: primary creation still invokes shell mkdir"
# A contender cannot enter while another run is creating or retiring the
# directory. The guard is a persistent file, but its kernel lock is not.
rm -f "$tmp/work/guard-held" "$tmp/work/guard-release"
( lib 'rekey_guard_acquire 0; touch "$WORK/guard-held"; for _ in $(seq 1 300); do [[ -e "$WORK/guard-release" ]] && break; sleep 0.1; done; rekey_guard_release' >/dev/null 2>&1 ) & guard_pid=$!
for _ in $(seq 1 100); do [[ -e "$tmp/work/guard-held" ]] && break; sleep 0.01; done
[[ -e "$tmp/work/guard-held" ]] || fail "rekey guard: holder did not start"
out="$(lib 'rekey_lock_acquire' 2>&1)" && guard_entered=1 || guard_entered=0
touch "$tmp/work/guard-release"
wait "$guard_pid"
[[ "$guard_entered" == 0 ]] || fail "rekey guard: second run entered"
[[ "$out" == *"another run is acquiring or releasing the re-key lock"* && ! -e "$lock" ]] \
  || fail "rekey guard: contender was not refused before creating the lock: $out"
lib 'rekey_lock_acquire && rekey_lock_release' && [[ ! -e "$lock" && -f "$lock.guard" ]] \
  || fail "rekey guard: released guard did not allow a new run"
# EXIT must not hang forever when a different process holds the guard. The
# release times out, leaves the primary lock for dead-owner recovery, closes
# fd 9 and still cleans WORK through the trap.
rm -f "$tmp/work/releaser-ready" "$tmp/work/guard-held-for-release" "$tmp/work/release-go"
( lib 'rekey_lock_acquire; mkdir -p "$WORK/trap-clean"; trap '\''rm -rf "$WORK/trap-clean"; rekey_lock_release || true'\'' EXIT; touch "$WORK/releaser-ready"; for _ in $(seq 1 200); do [[ -e "$WORK/release-go" ]] && break; sleep 0.1; done; if rekey_lock_release; then echo unexpected-success; else echo release-timeout; fi; if : >&9 2>/dev/null; then echo guard-open; else echo guard-closed; fi; REKEY_LOCK_HELD=""' >"$tmp/release-timeout.out" 2>&1 ) & release_pid=$!
for _ in $(seq 1 100); do [[ -e "$tmp/work/releaser-ready" ]] && break; sleep 0.01; done
[[ -e "$tmp/work/releaser-ready" ]] || fail "rekey guard: releaser did not start"
( lib 'rekey_guard_acquire 0; touch "$WORK/guard-held-for-release"; sleep 13; rekey_guard_release' >/dev/null 2>&1 ) & guard_pid=$!
for _ in $(seq 1 100); do [[ -e "$tmp/work/guard-held-for-release" ]] && break; sleep 0.01; done
[[ -e "$tmp/work/guard-held-for-release" ]] || fail "rekey guard: holder did not start"
touch "$tmp/work/release-go"
wait "$release_pid"
[[ -d "$lock" && ! -e "$tmp/work/trap-clean" ]] \
  && grep -q 'release-timeout' "$tmp/release-timeout.out" \
  && grep -q 'guard-closed' "$tmp/release-timeout.out" \
  && ! grep -q 'unexpected-success\|guard-open' "$tmp/release-timeout.out" \
  && grep -q 're-key guard busy for 10 s' "$tmp/release-timeout.out" \
  || fail "rekey guard: timed release removed the lock, skipped WORK cleanup, or did not report timeout: $(cat "$tmp/release-timeout.out")"
wait "$guard_pid"
rm -rf "$lock"
# Contenders: fresh, and recovering a dead run's lock. Each round, exactly one
# proceeds and writes the "journal"; every other is refused.
race() { # <round>: three runs at once; prints how many won and the journal's writers
  local i d="$tmp/lock-race-$1"; rm -rf "$d"; mkdir -p "$d"
  for i in 1 2 3; do
    # The winner keeps the lock until both others have tried (their rc files), at most 30s.
    ( lib 'rekey_lock_acquire || exit 1; d="$WORK/../lock-race-'"$1"'"; printf "%s\n" "$$" >>"$d/journal"
           for _ in $(seq 1 300); do [[ "$(ls "$d" | grep -c "^rc-")" -ge 2 ]] && break; sleep 0.1; done; rekey_lock_release' >"$d/out-$i" 2>&1; echo "$?" >"$d/rc-$i" ) &
  done
  wait
  printf '%s %s\n' "$(cat "$d"/rc-* | grep -cx 0)" "$(wc -l <"$d/journal" 2>/dev/null | tr -d ' ')"
}
for round in fresh stale-1 stale-2 stale-3; do
  rm -rf "$lock" "$lock.takeover"
  if [[ "$round" == stale-* ]]; then
    sleep 0 & DEAD=$!; wait "$DEAD"
    mkdir -p "$lock"; printf '%s %s dead\n' "$DEAD" "$host" >"$lock/owner"
  fi
  r="$(race "$round")"
  [[ "$r" == "1 1" ]] || fail "rekey lock race ($round): winners and journal writers '$r': $(cat "$tmp/lock-race-$round"/out-*)"
  [[ ! -e "$lock" && ! -e "$lock.takeover" ]] || fail "rekey lock race ($round): a lock was left behind"
done
# Mixed versions (T2057, #792 review 4948200000): an installer from before the
# guard (tests/fixtures/configure-rds-legacy-rekey-lock.sh, verbatim) shares this
# STATE_DIR. It recovers a dead owner only under $lock.takeover and never takes
# the guard. A takeover here must hold that gate from before its final owner
# check until its replacement is published; a gate it did not create is
# ambiguous and refused; a live replacement lock is never removed.
LEGACY="$TEST_DIR/fixtures/configure-rds-legacy-rekey-lock.sh"
[[ -f "$LEGACY" ]] && grep -q 'mkdir "$lock.takeover"' "$LEGACY" || fail "mixed lock: legacy fixture missing"
legacy() { lib 'source "'"$LEGACY"'"; '"$1"; }
dead_lock() { # a lock left by a run on this host that is gone
  rm -rf "$lock" "$lock.takeover" "$lock".stale.*; sleep 0 & DEAD=$!; wait "$DEAD"
  mkdir -p "$lock"; printf '%s %s dead\n' "$DEAD" "$host" >"$lock/owner"
}
m="$tmp/mixed"; rm -rf "$m"; mkdir -p "$m"
# 1. Legacy pauses after rereading the dead owner, holding its gate (its next
#    step deletes $lock by path). The current run must refuse, not publish a
#    lock the legacy run would then delete.
dead_lock; dead_owner="$(cat "$lock/owner")"
( legacy 'info() { touch "$WORK/../mixed/legacy-paused"; for _ in $(seq 1 300); do [[ -e "$WORK/../mixed/legacy-go" ]] && break; sleep 0.1; done; }
          rekey_lock_acquire && cat "$STATE_DIR/rekey.lock/owner" >"$WORK/../mixed/legacy-owner"' >"$m/legacy.out" 2>&1; echo "$?" >"$m/legacy.rc" ) &
lpid=$!
for _ in $(seq 1 100); do [[ -e "$m/legacy-paused" ]] && break; sleep 0.05; done
[[ -e "$m/legacy-paused" && -d "$lock.takeover" ]] || fail "mixed lock: legacy did not pause holding its gate"
out="$(lib 'rekey_lock_acquire && echo current-acquired' 2>&1)" && rc=0 || rc=$?
[[ "$rc" != 0 && "$out" != *current-acquired* && "$out" == *"$lock.takeover exists"* ]] \
  || fail "mixed lock: current run proceeded during a legacy takeover: rc=$rc $out"
[[ "$(cat "$lock/owner")" == "$dead_owner" && -d "$lock.takeover" ]] \
  || fail "mixed lock: current refusal changed the lock or removed the legacy gate"
touch "$m/legacy-go"; wait "$lpid" || true
[[ "$(cat "$m/legacy.rc")" == 0 && -s "$m/legacy-owner" && "$(cat "$lock/owner")" == "$(cat "$m/legacy-owner")" && ! -e "$lock.takeover" ]] \
  || fail "mixed lock: legacy takeover did not finish as the single owner: $(cat "$m/legacy.out")"
pass "mixed lock: a current run refuses while an older installer holds its takeover gate; the older owner is the only one"
# 2. Current pauses after taking the gate and rereading the dead owner (its
#    next step retires $lock). The legacy run must be refused by the gate and
#    never delete the lock the current run then publishes.
rm -rf "$m"; mkdir -p "$m"; dead_lock
( lib 'info() { touch "$WORK/../mixed/current-paused"; for _ in $(seq 1 300); do [[ -e "$WORK/../mixed/current-go" ]] && break; sleep 0.1; done; }
       rekey_lock_acquire && cat "$STATE_DIR/rekey.lock/owner" >"$WORK/../mixed/current-owner"
       touch "$WORK/../mixed/current-held"; for _ in $(seq 1 300); do [[ -e "$WORK/../mixed/current-release" ]] && break; sleep 0.1; done
       rekey_lock_release' >"$m/current.out" 2>&1; echo "$?" >"$m/current.rc" ) &
cpid=$!
for _ in $(seq 1 100); do [[ -e "$m/current-paused" ]] && break; sleep 0.05; done
[[ -e "$m/current-paused" && -d "$lock.takeover" ]] || fail "mixed lock: current takeover did not hold the legacy gate before its final owner check"
out="$(legacy 'rekey_lock_acquire && echo legacy-acquired' 2>&1)" && rc=0 || rc=$?
[[ "$rc" != 0 && "$out" != *legacy-acquired* && "$out" == *"another run is recovering the re-key lock"* ]] \
  || fail "mixed lock: legacy proceeded during a current takeover: rc=$rc $out"
touch "$m/current-go"
for _ in $(seq 1 100); do [[ -e "$m/current-held" ]] && break; sleep 0.05; done
[[ -e "$m/current-held" && "$(cat "$lock/owner")" == "$(cat "$m/current-owner")" && ! -e "$lock.takeover" ]] \
  || fail "mixed lock: current replacement not published, or its gate kept after publishing: $(cat "$m/current.out")"
# The published replacement is live: a legacy run now neither deletes nor
# replaces it, and leaves no gate behind.
out="$(legacy 'rekey_lock_acquire && echo legacy-acquired' 2>&1)" && rc=0 || rc=$?
[[ "$rc" != 0 && "$out" == *"holds the re-key lock"* && "$(cat "$lock/owner")" == "$(cat "$m/current-owner")" && ! -e "$lock.takeover" ]] \
  || fail "mixed lock: legacy disturbed a live replacement lock: rc=$rc $out"
touch "$m/current-release"; wait "$cpid" || true
[[ "$(cat "$m/current.rc")" == 0 && ! -e "$lock" ]] || fail "mixed lock: current owner did not release cleanly: $(cat "$m/current.out")"
pass "mixed lock: an older installer is refused while a current takeover holds the gate, and a published replacement survives it"
# 3. Ambiguous ownership fails closed: an abandoned gate with a dead owner is
#    refused with recovery guidance and nothing is changed; a gate that cannot
#    be created (not EEXIST) is refused too.
dead_lock; dead_owner="$(cat "$lock/owner")"; mkdir -p "$lock.takeover"
out="$(lib 'rekey_lock_acquire && echo current-acquired' 2>&1)" && rc=0 || rc=$?
[[ "$rc" != 0 && "$out" == *"remove $lock.takeover, and rerun"* && "$(cat "$lock/owner")" == "$dead_owner" && -d "$lock.takeover" ]] \
  || fail "mixed lock: abandoned gate was not refused unchanged: rc=$rc $out"
rmdir "$lock.takeover"
out="$(lib 'rekey_lock_mkdir() { if [[ "$1" == *.takeover ]]; then return 2; fi; command python3 - "$1" <<<"import os,sys; os.mkdir(sys.argv[1], 0o700)"; }; rekey_lock_acquire && echo current-acquired' 2>&1)" && rc=0 || rc=$?
[[ "$rc" != 0 && "$out" == *"could not create the takeover gate"* && "$(cat "$lock/owner")" == "$dead_owner" && ! -e "$lock.takeover" ]] \
  || fail "mixed lock: an unusable gate was not refused: rc=$rc $out"
pass "mixed lock: an existing or unusable takeover gate fails closed and changes nothing"
# 4. Current-only: dead-owner recovery still succeeds, releases the gate on
#    publish, and an abandoned gate does not block a fresh (no lock) start.
dead_lock
lib 'rekey_lock_acquire && [[ ! -e "$STATE_DIR/rekey.lock.takeover" ]] && rekey_lock_release' \
  && [[ ! -e "$lock" && ! -e "$lock.takeover" ]] || fail "current lock: dead-owner recovery left a lock or gate"
rm -rf "$lock"; mkdir -p "$lock.takeover"
lib 'rekey_lock_acquire && rekey_lock_release' && [[ ! -e "$lock" && -d "$lock.takeover" ]] \
  || fail "current lock: a fresh start was blocked by, or removed, a gate it did not create"
rmdir "$lock.takeover"
pass "current lock: dead-owner recovery releases its gate once published; a fresh start ignores a foreign gate"
# Each Job status request is bounded by the time left.
out="$(lib 'k() { printf "%s\n" "$*" >>"$WORK/k-args"; echo "{\"status\":{\"conditions\":[{\"type\":\"Complete\",\"status\":\"True\"}]}}"; }; rm -f "$WORK/k-args"; wait_job agent-relay-db-reset 7 && cat "$WORK/k-args"' 2>&1)" || fail "wait_job: $out"
[[ "$out" == *"get job agent-relay-db-reset -o json --request-timeout=7s"* || "$out" == *"--request-timeout=6s"* ]] || fail "wait_job: the request is not bounded by the time left: $out"
out="$(lib 'k() { printf "%s\n" "$*" >>"$WORK/k-args"; echo "{\"status\":{\"conditions\":[{\"type\":\"Complete\",\"status\":\"True\"}]}}"; }; rm -f "$WORK/k-args"; wait_job x 45 && cat "$WORK/k-args"' 2>&1)" || fail "wait_job long: $out"
[[ "$out" == *"--request-timeout=30s"* ]] || fail "wait_job: a long wait must cap each request at 30s: $out"
pass "wait_job: every status request has a request timeout, capped by the time left (at most 30s)"
# The finished journal leaves the pending path in one rename; a failed rename keeps it whole.
pend="$(lib 'rekey_dir')"; rm -rf "$tmp/state/rekey-pending"; mkdir -p "$pend"; printf 'state=pending\n' >"$pend/journal"; printf x >"$pend/pw-control_owner"
lib "mv() { return 1; }; rekey_retire_journal '$pend'" >/dev/null 2>&1 && fail "journal: a failed rename was not an error"
[[ -s "$pend/journal" && -s "$pend/pw-control_owner" ]] || fail "journal: a failed retirement changed the journal"
lib "rekey_retire_journal '$pend'" || fail "journal: retirement failed"
[[ -z "$(ls -A "$tmp/state/rekey-pending")" ]] || fail "journal: left $(ls -A "$tmp/state/rekey-pending")"
# A retired copy an interrupted run left behind is swept, including by the next re-key.
mkdir -p "$tmp/state/rekey-pending/.done-1-2"; printf x >"$tmp/state/rekey-pending/.done-1-2/pw-control_owner"
lib 'rekey_sweep_done' || fail "journal sweep failed"
[[ -z "$(ls -A "$tmp/state/rekey-pending")" ]] || fail "journal sweep: left $(ls -A "$tmp/state/rekey-pending")"
mkdir -p "$tmp/state/rekey-pending/.done-3-4"; printf x >"$tmp/state/rekey-pending/.done-3-4/pw-control_owner"
lib 'rekey_lock_acquire; rekey_sweep_done; rekey_lock_release' || fail "journal sweep under the lock failed"
[[ ! -e "$tmp/state/rekey-pending/.done-3-4" ]] || fail "journal sweep under the lock: left the copy"
grep -q '^  rekey_sweep_done$' "$SCRIPT" && grep -q '^rekey_sweep_done$' "$SCRIPT" \
  && (( $(grep -n '^rekey_lock_acquire$' "$SCRIPT" | head -n1 | cut -d: -f1) < $(grep -n '^rekey_sweep_done$' "$SCRIPT" | head -n1 | cut -d: -f1) )) || fail "journal sweep: not called by every run and by the re-key"
pend="$(lib 'rekey_dir')"; rm -rf "$tmp/state/rekey-pending"; mkdir -p "$pend"; printf 'abc' >"$pend/pw-control_owner"
reset_mock
lib 'rekey_logins control_owner' >/dev/null 2>&1 || true
[[ "$(cat "$pend/pw-control_owner" 2>/dev/null)" =~ ^[0-9a-f]{48}$ ]] || fail "rekey: an incomplete password file left before the journal was not replaced ($(cat "$pend/pw-control_owner" 2>/dev/null))"
[[ -z "$(ls -A "$pend" | grep '^\.pw-')" ]] || fail "rekey: a temp password file was left: $(ls -A "$pend")"
rm -rf "$tmp/state/rekey-pending" "$tmp/state/rekey.lock"
pass "re-key journal: an incomplete password file left before the journal is replaced (temp file, checked, renamed)"
pass "re-key journal: retired by one rename (a failed rename keeps it whole for the replay); copies an interrupted run left behind are swept by the next run"

pass "re-key lock: one run per STATE_DIR (a second is refused before the journal or a Job); another host's or an unwritten lock is never broken; a displaced owner's release keeps the replacement's lock; of three concurrent runs, fresh or recovering a dead run's lock, exactly one writes the journal"

# --- 4. The re-key Job script: one transaction, then a strict sign-in each ----------
# A fake psql: the ALTER session's SQL is kept; each sign-in answers per role from
# $J/answer-<role> (exit status on the first line, the output after it).
J="$tmp/job"; mkdir -p "$J/secret" "$J/work" "$J/bin"
cat >"$J/bin/psql" <<'MOCK'
#!/usr/bin/env bash
f=""; prev=""; for a in "$@"; do [[ "$prev" == -f ]] && f="$a"; prev="$a"; done
printf '%s PGPASSWORD=%s\n' "$PGUSER" "$PGPASSWORD" >>"$J/sessions"
if [[ -n "$f" ]]; then cp "$f" "$J/alter.sql"; exit "${ALTER_RC:-0}"; fi
a="$J/answer-$PGUSER"; [[ -f "$a" ]] || { echo 'psql: error: no answer' >&2; exit 2; }
rc="$(head -n1 "$a")"; tail -n +2 "$a"; exit "$rc"
MOCK
chmod +x "$J/bin/psql"
lib 'rekey_job_sh' >"$J/run.sh"
printf 'postgres' >"$J/secret/PGUSER"; printf 'MASTER-PW-xyz' >"$J/secret/PGPASSWORD"
roles=(control_owner bulls96_session_erase_search hoopdb_owner bulls96_read_api relaycast_runtime search_consumer_runtime bulls96_digest_narrative)
printf '%s\n' "${roles[@]}" >"$J/secret/roles"
for r in "${roles[@]}"; do printf 'pw-%s-0123456789abcdef0123456789abcdef0123' "$r" | cut -c1-48 | tr -d '\n' >"$J/secret/pw-$r"; done
ans() { printf '%s\n%s\n' "$2" "$3" >"$J/answer-$1"; }
ans control_owner 0 1
ans bulls96_session_erase_search 2 'psql: error: connection to server at "db" (10.0.0.5), port 5432 failed: FATAL:  role "bulls96_session_erase_search" is not permitted to log in'
ans hoopdb_owner 2 'psql: error: connection to server at "db" (10.0.0.5), port 5432 failed: FATAL:  permission denied for database "postgres"'
ans bulls96_read_api 2 'psql: error: could not translate host name "db" to address: Name or service not known'
ans relaycast_runtime 2 'psql: error: connection to server at "db" (10.0.0.5), port 5432 failed: FATAL:  password authentication failed for user "relaycast_runtime"'
ans search_consumer_runtime 2 'psql: error: connection to server at "db" (10.0.0.5), port 5432 failed: FATAL:  role "search_consumer_runtime" is not permitted to log in'
ans bulls96_digest_narrative 2 'psql: error: connection to server at "db" (10.0.0.5), port 5432 failed: FATAL:  role "bulls96_digest_narrative" is not permitted to log in'
rm -f "$J/sessions"
set +e; out="$(env PATH="$J/bin:$PATH" J="$J" SECRET_DIR="$J/secret" WORK_DIR="$J/work" sh "$J/run.sh" 2>&1)"; rc=$?; set -e
[[ "$rc" != 0 ]] || fail "rekey job: exit 0 with failed sign-ins"
grep -qx 'AUTH_OK control_owner' <<<"$out" || fail "rekey job: SELECT 1 not AUTH_OK: $out"
grep -q '^AUTH_UNKNOWN bulls96_session_erase_search: sign-in inconclusive' <<<"$out" || fail "rekey job: the NOLOGIN erase login: $out"
grep -q '^AUTH_OK hoopdb_owner (signed in; CONNECT on database postgres refused after authentication)' <<<"$out" || fail "rekey job: CONNECT denial: $out"
grep -q '^AUTH_UNKNOWN bulls96_read_api: sign-in inconclusive' <<<"$out" || fail "rekey job: DNS failure not AUTH_FAIL: $out"
grep -q '^AUTH_FAIL relaycast_runtime: .*password authentication failed' <<<"$out" || fail "rekey job: wrong password not AUTH_FAIL: $out"
grep -qx 'AUTH_UNKNOWN search_consumer_runtime: sign-in inconclusive' <<<"$out" || fail "rekey job: NOLOGIN accepted for a login that must log in: $out"
grep -qx 'AUTH_NOLOGIN bulls96_digest_narrative: the password was accepted, but the role is NOLOGIN' <<<"$out" || fail "rekey job: the digest narrative NOLOGIN is not named: $out"
grep -qx 'ALTER_EXIT 0' <<<"$out" || fail "rekey job: no ALTER_EXIT line"
sql="$(cat "$J/alter.sql")"
[[ "$(head -n2 <<<"$sql")" == $'\\set ON_ERROR_STOP on\nBEGIN;' && "$(tail -n1 <<<"$sql")" == 'COMMIT;' ]] || fail "rekey job: not one transaction: $sql"
[[ "$(grep -c '^ALTER ROLE "[a-z0-9_]*" WITH PASSWORD :.p[0-9]*.;$' <<<"$sql")" == "${#roles[@]}" ]] || fail "rekey job: ALTER ROLE lines: $sql"
grep -q "rolname <> session_user AND rolcanlogin AND rolname <> 'bulls96_session_erase_search' AND NOT rolsuper AND NOT rolcreaterole" <<<"$sql" || fail "rekey job: no in-database guard against the master or a privileged role"
! grep -q 'pw-control_owner-0123' <<<"$sql" || fail "rekey job: a password is inline in the SQL instead of read with \\set from the mounted file"
[[ "$(grep -c '^postgres ' "$J/sessions")" == 1 ]] || fail "rekey job: the master signed in more than once"
[[ -z "$(ls -A "$J/work")" ]] || fail "rekey job: left files in its work dir: $(ls -A "$J/work")"
ALTER_RC=3; export ALTER_RC; for r in "${roles[@]}"; do ans "$r" 0 1; done
set +e; out="$(env PATH="$J/bin:$PATH" J="$J" SECRET_DIR="$J/secret" WORK_DIR="$J/work" sh "$J/run.sh" 2>&1)"; rc=$?; set -e; unset ALTER_RC
[[ "$rc" == 0 ]] && grep -qx 'ALTER_EXIT 3' <<<"$out" || fail "rekey job: an ALTER that failed now (an earlier run committed) must still converge on the sign-ins: $out"
pass "re-key Job: one transaction for every ALTER (passwords from the mounted files), then a strict sign-in each: SELECT 1 and post-auth CONNECT refusal succeed; DNS and NOLOGIN are inconclusive; only wrong passwords authorize re-key"

# --- 5. The setup-key port: one kubectl picked and bound, never a fixed one --------
# A "relay-control" that records what it receives, on a port the OS picks (the
# mocked kubectl port-forward prints it as kubectl does), and the curl stub rejects a fixed-port request.
cat >"$MOCK_STATE/relay.py" <<'PY'
import http.server, os, socket, sys
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self): self.send_response(200); self.end_headers()
    def do_POST(self):
        open(os.environ['MOCK_STATE'] + '/relay-got', 'a').write(self.headers.get('Authorization', '') + '\n')
        self.send_response(201); self.end_headers(); self.wfile.write(b'{"setupKey":"SK-1","expiresAt":"soon"}')
s = http.server.HTTPServer(('127.0.0.1', 0), H)
with open(os.environ['MOCK_STATE'] + '/relay-port', 'w') as f: f.write(str(s.server_address[1]))
print('Forwarding from 127.0.0.1:%d -> 8787' % s.server_address[1], flush=True)
s.serve_forever()
PY
reset_mock; sec agent-relay-secrets selfhost-bootstrap-token=BOOT-TOKEN-0003 >"$tmp/secrets/agent-relay-secrets.json"
code="$(lib 'mint_setup_key agent-relay-relay-control 8787 "$WORK/setup-key.json"')"
[[ "$code" == 201 ]] || fail "setup key: HTTP $code"
target="http://127.0.0.1:$(cat "$MOCK_STATE/relay-port")/"
awk -v target="$target" '$1 == "curl" {seen++; if (index($NF, target) != 1) bad=1} END {exit (!seen || bad)}' "$MOCK_LOG" || fail "setup key: curl left the selected forward"

[[ "$(cat "$MOCK_STATE/relay-got")" == "Bearer BOOT-TOKEN-0003" ]] || fail "setup key: relay-control did not get the token"
grep -q 'port-forward --address 127.0.0.1 svc/agent-relay-relay-control :8787' <<<"$(sed 's/\\//g' "$MOCK_LOG")" || fail "setup key: not a kubectl-picked local port"
! grep -qx fixed-port "$MOCK_LOG" || fail "requested a fixed port"
! grep -q 'BOOT-TOKEN-0003\|Qk9PVC1UT0tFTi0wMDAz' "$MOCK_LOG" || fail "setup key: the token reached argv"
grep -q '^curl .*--max-time 15 .* -H @' "$MOCK_LOG" || fail "setup key: the token was not sent from a header file"
[[ -z "$(ls "$tmp/work" | grep setup-key.hdr)" ]] || fail "setup key: the header file was left behind"
rm -f "$MOCK_STATE/relay-got"; : >"$MOCK_LOG"
code="$(MOCK_PF=fail lib 'mint_setup_key agent-relay-relay-control 8787 "$WORK/setup-key.json"')"
[[ -z "$code" && ! -e "$MOCK_STATE/relay-got"  ]] || fail "setup key: a failed port-forward still sent the token (code '$code')"
! grep -q '^curl .*setup-key' "$MOCK_LOG" || fail "setup key: curl ran without a forward"
! grep -qx fixed-port "$MOCK_LOG" || fail "requested a fixed port"
: >"$MOCK_LOG"
code="$(MOCK_PF=noready lib 'mint_setup_key agent-relay-relay-control 8787 "$WORK/setup-key.json"')"
[[ -z "$code" && ! -e "$MOCK_STATE/relay-got" ]] || fail "setup key: a forward that never answered still got the POST (code '$code')"
! grep -q '^curl .*-X POST' "$MOCK_LOG" || fail "setup key: POST sent without a readiness answer"
pass "setup key: the token goes only to the port our own kubectl bound, from a header file, never argv; no forward or no readiness answer, no request"
