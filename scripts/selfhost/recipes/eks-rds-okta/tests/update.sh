#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034  # expect strings (which read o, rc, SD) are eval'd later
# Offline tests for update.sh: no cluster, no AWS, no network. The numbered
# scripts it runs (02, 03, 07, 08, 09) are replaced by stubs that record each
# call and move a stub "cluster" forward; helm, kubectl and aws are stubs too.
# Run on its own (bash tests/update.sh) or through tests/offline.sh.
set -uo pipefail
umask 077   # STATE_DIR must be private, as on the runner
KIT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$KIT/../../../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
t_ok()  { echo "PASS  $*"; PASS=$((PASS+1)); }
t_bad() { echo "FAIL  $*"; FAIL=$((FAIL+1)); }
expect() { if eval "$2"; then t_ok "$1"; else t_bad "$1"; fi; }
B="${UPDATE_TEST_BASH:-bash}"
unset ERASER_ROLE_ARN ERASE_AWS_ROLE_ARN ERASER_ROLE_NAME ERASE_INGEST_ROLE_ARN ERASE_OPENSEARCH_ROLE_MAPPED \
  INDEXER_ROLE_ARN READER_ROLE_ARN RDS_SNAPSHOT_ID RDS_SNAPSHOT_CONFIRMED RDS_INSTANCE_ID RDS_ADMIN_SECRET_ARN \
  TARGET_VERSION UPDATE_ACCEPT_CHECK UPGRADE_CONFIRM ERASE_CONFIRM UPDATE_KIT_RAW UPDATE_KIT_COMMIT \
  UPDATE_KIT_SUMS STATE_DIR SNAPSHOT_POLL SNAPSHOT_WAIT_LOOPS KUBE_CONTEXT EKS_CLUSTER NAMESPACE RELEASE
export TMPDIR="$T/tmp"; mkdir -p "$TMPDIR"

# The operator's folder holds only update.sh and env.sh. The recipe scripts it
# downloads are served by the curl stub from $T/raw (RK: the recipe at commit C),
# with the release scripts lib.sh fetches under $T/raw/vendor.
C=0123456789abcdef0123456789abcdef01234567
SK="$T/kit"; W="$T/w"; RK="$T/raw/AgentWorkforce/infra/$C/scripts/selfhost/recipes/eks-rds-okta"
mkdir -p "$SK" "$W" "$T/bin" "$RK/vendor"
cp "$KIT/update.sh" "$SK/"; cp "$KIT/lib.sh" "$KIT/redact.py" "$RK/"
VR="$T/raw/vendor/agent-relay-2026.11.24"
: > "$RK/vendor/SHA256SUMS"
for f in scripts/selfhost/configure-rds.sh scripts/selfhost/eks-alb-ingress.sh scripts/support/diagnose-install.py; do
  mkdir -p "$VR/$(dirname "$f")"; cp "$REPO/$f" "$VR/$f"
  printf '%s  %s\n' "$( (sha256sum "$VR/$f" 2>/dev/null || shasum -a 256 "$VR/$f") | cut -d' ' -f1)" "$f" >> "$RK/vendor/SHA256SUMS"; done

ER=arn:aws:iam::111122223333:role/agent-relay-session-eraser
IR=arn:aws:iam::111122223333:role/agent-relay-ingest
# An env.sh as an older kit wrote it: ERASE_AWS_ROLE_ARN hard-set empty.
ENV0="# test env
export KUBE_CONTEXT=stub EKS_CLUSTER=stub AWS_REGION=us-west-2 NAMESPACE=agent-relay RELEASE=agent-relay
export RELEASE_VERSION='2026.11.24'
export HELM_CHART='oci://example/charts/agent-relay'
export CHART_VERSION='0.7.91'                     # chart of release 2026.11.24
export VALUES=$T/values.yaml ADMIN_EMAIL=admin@example.org
export RDS_HOST=db1.abc.us-west-2.rds.amazonaws.com DOMAIN=ar.example.org
export OPENSEARCH_DOMAIN=search-test
export ERASE_AWS_ROLE_ARN=''
export STATE_DIR=$T/state"
VALUES0='sessions-pipeline:
  ingestEdge:
    enabled: true
  worker:
    replicas: 1'

cat > "$T/bin/helm" <<'X'
#!/usr/bin/env bash
a="$*"
case "$a" in
  *" history "*) tail -n1 "$W/rel" | awk '{ printf "[{\"revision\":%s,\"status\":\"%s\",\"chart\":\"agent-relay-%s\"}]\n", $1, $2, $3 }' ;;
  *" get values "*) cat "$W/uservals.json" ;;
  # STUB_FAW=1: the target chart lists a fence-capable worker image
  "show values "*) [[ -z "${STUB_FAW:-}" ]] && printf 'global:\n  operatorSessionErase:\n    fenceCapableWorkerDigests: []\n' \
    || printf 'global:\n  operatorSessionErase:\n    fenceCapableWorkerDigests:\n      - ghcr.io/example/worker@sha256:%s\n' "$(printf '0%.0s' {1..64})" ;;
  *) exit 0 ;;
esac
X
cat > "$T/bin/kubectl" <<'X'
#!/usr/bin/env bash
case "$*" in *"config get-contexts -o name"*) echo other; echo stub ;; *) exit 0 ;; esac
X
cat > "$T/bin/aws" <<'X'
#!/usr/bin/env bash
a="$*"; echo "aws $a" >> "$W/aws.log"
role="${a#*--role-name }"; role="${role%% *}"
pol="${a#*--policy-name }"; pol="${pol%% *}"
arg() { local p=""; for w in "$@"; do [[ "$p" == "$K" ]] && { printf '%s' "$w"; return; }; p="$w"; done; }
# STUB_IAM=store: a real-ish IAM kept in $W/iam (roles, their tags and inline policies), for --create-eraser-role.
# tag-<role> holds agent-relay-install, ptag-<role> agent-relay-erase-protocol. STUB_DELETE_FAIL=<role>: delete-role fails.
tags() { # the tag files from the Key=...,Value=... words
  [[ "$a" == *Key=agent-relay-install,Value=* ]] && { t="${a#*Key=agent-relay-install,Value=}"; printf '%s' "${t%% *}" > "$W/iam/tag-$role"; }
  [[ "$a" == *Key=agent-relay-erase-protocol,Value=* ]] && { t="${a#*Key=agent-relay-erase-protocol,Value=}"; printf '%s' "${t%% *}" > "$W/iam/ptag-$role"; }
  return 0
}
if [[ "${STUB_IAM:-}" == store && "$a" == iam\ * ]]; then
  mkdir -p "$W/iam"
  case "$a" in
    "iam get-role "*)
      if [[ -f "$W/iam/role-$role" ]]; then
        jq -c --arg n "$role" --arg p "$(cat "$W/iam/path-$role" 2>/dev/null || echo /)" --arg t "$(cat "$W/iam/tag-$role" 2>/dev/null)" --arg v "$(cat "$W/iam/ptag-$role" 2>/dev/null)" \
          '{Role: {RoleName: $n, Arn: ("arn:aws:iam::111122223333:role" + $p + $n), AssumeRolePolicyDocument: ., Tags: ((if $t == "" then [] else [{Key: "agent-relay-install", Value: $t}] end) + (if $v == "" then [] else [{Key: "agent-relay-erase-protocol", Value: $v}] end))}}' "$W/iam/role-$role"
      elif [[ "$role" == agent-relay-ingest ]]; then echo '{"Role":{"RoleName":"agent-relay-ingest","Arn":"arn:aws:iam::111122223333:role/agent-relay-ingest","AssumeRolePolicyDocument":{}}}'
      else echo "An error occurred (NoSuchEntity) when calling the GetRole operation" >&2; exit 254; fi ;;
    "iam create-role "*) K=--assume-role-policy-document; arg "$@" > "$W/iam/role-$role"
      K=--path; arg "$@" > "$W/iam/path-$role"
      tags; printf '{"Role":{"Arn":"arn:aws:iam::111122223333:role%s%s"}}\n' "$(cat "$W/iam/path-$role")" "$role" ;;
    "iam tag-role "*) tags ;;
    "iam delete-role-policy "*) [[ -f "$W/iam/pol-$role-$pol" ]] || { echo "An error occurred (NoSuchEntity)" >&2; exit 254; }; rm -f "$W/iam/pol-$role-$pol" ;;
    "iam delete-role "*) [[ "${STUB_DELETE_FAIL:-}" != "$role" ]] || { echo "An error occurred (ServiceFailure)" >&2; exit 254; }
      [[ -f "$W/iam/role-$role" ]] || { echo "An error occurred (NoSuchEntity)" >&2; exit 254; }
      ! ls "$W/iam"/pol-"$role"-* >/dev/null 2>&1 || { echo "An error occurred (DeleteConflict): delete its policies first" >&2; exit 254; }
      rm -f "$W/iam/role-$role" "$W/iam/path-$role" "$W/iam/tag-$role" "$W/iam/ptag-$role" ;;
    "iam update-assume-role-policy "*) K=--policy-document; arg "$@" > "$W/iam/role-$role" ;;
    "iam put-role-policy "*) K=--policy-document; arg "$@" > "$W/iam/pol-$role-$pol" ;;
    "iam get-role-policy "*) [[ -f "$W/iam/pol-$role-$pol" ]] || { echo "An error occurred (NoSuchEntity)" >&2; exit 254; }
      jq -c '{PolicyDocument: .}' "$W/iam/pol-$role-$pol" ;;
    "iam list-role-policies "*) ( cd "$W/iam" && ls pol-"$role"-* 2>/dev/null ) | sed "s/^pol-$role-//" | jq -Rsc '{PolicyNames: (split("\n") | map(select(. != "")))}' ;;
    "iam list-attached-role-policies "*) echo '{"AttachedPolicies":[]}' ;;
  esac
  exit 0
fi
case "$a" in
  "sts get-caller-identity"*) echo '{"Account":"111122223333","Arn":"arn:aws:iam::111122223333:user/operator"}' ;;
  "rds describe-db-instances"*) echo db1 ;;
  "rds create-db-snapshot"*) echo '{}'; : > "$W/snap-created" ;;
  "rds describe-db-snapshots"*)
    [[ -n "${STUB_SNAP_MISSING:-}" ]] && { echo "An error occurred (DBSnapshotNotFound)" >&2; exit 254; }
    if [[ -e "$W/snap-created" ]]; then n=$(( $(cat "$W/snap-polls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$W/snap-polls"
      st=creating; (( n >= 2 )) && st=available
    else st="${STUB_SNAP_STATUS:-available}"; fi
    printf '%s\t%s\n' "$st" "${STUB_SNAP_SOURCE-db1}" ;;
  "opensearch describe-domain"*) echo "${STUB_FGAC:-True}" ;;
  "iam get-role "*)
    case "${STUB_IAM:-ok}" in
      denied) echo "An error occurred (AccessDenied) when calling the GetRole operation" >&2; exit 254 ;;
      missing) echo "An error occurred (NoSuchEntity) when calling the GetRole operation" >&2; exit 254 ;;
    esac
    p="$IR"; [[ "${STUB_TRUST:-ok}" == wrong ]] && p=arn:aws:iam::111122223333:role/someone-else
    printf '{"Role":{"RoleName":"%s","Arn":"arn:aws:iam::111122223333:role/%s","AssumeRolePolicyDocument":{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"%s"},"Action":["sts:AssumeRole","sts:TagSession"]}]}}}\n' "$role" "$role" "$p" ;;
  "iam list-role-policies"*) echo '{"PolicyNames":["p1"]}' ;;
  "iam list-attached-role-policies"*) echo '{"AttachedPolicies":[]}' ;;
  "iam get-role-policy"*)
    if [[ "$role" == agent-relay-ingest ]]; then
      printf '{"PolicyDocument":{"Statement":[{"Effect":"Allow","Action":"sts:AssumeRole","Resource":"%s"}]}}\n' "$ER"
    else
      del='{"Effect":"Allow","Action":"s3:DeleteObjectVersion","Resource":"arn:aws:s3:::bkt/sessions/*"},'
      [[ "${STUB_PERMS:-ok}" == missing ]] && del=""
      printf '{"PolicyDocument":{"Statement":[%s{"Effect":"Allow","Action":"s3:ListBucketVersions","Resource":"arn:aws:s3:::bkt"},{"Effect":"Allow","Action":"es:ESHttpPost","Resource":"arn:aws:es:us-west-2:111122223333:domain/search-test/relayhistory-*/_delete_by_query"}]}}\n' "$del"
    fi ;;
  *) exit 0 ;;
esac
X
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" W IR ER NO_TOKEN_CACHE=1

# The numbered scripts: each records its call (with what it read from env.sh).
cat > "$RK/09-upgrade.sh" <<'X'
. "$(dirname "$0")/env.sh"
echo "09 $* RDS=${RDS_ADMIN_SECRET_ARN:-}" >> "$W/calls.log"
[[ "${STUB_09_RC:-0}" == 1 ]] && exit 1
e="$(dirname "$0")/env.sh"
# edited through the env.sh link in place, as the real 09 does (python open/write)
python3 -c 'import re,sys; p,v=sys.argv[1:3]; s=open(p).read(); s=re.sub(r"(?m)^export RELEASE_VERSION=.*$", "export RELEASE_VERSION=%r" % v, s); s=re.sub(r"(?m)^export CHART_VERSION=.*$", "export CHART_VERSION=%r" % "0.7.130", s); open(p,"w").write(s)' "$e" "$1"
r="$(tail -n1 "$W/rel" | cut -d' ' -f1)"; echo "$((r + 1)) deployed 0.7.130" >> "$W/rel"
m=enforce; [[ "$*" == *"--capture-policy report"* ]] && m=report
jq --arg m "$m" '.["sessions-pipeline"].ingestEdge.capturePolicyUploads = $m | .["relay-control"].capturePolicyUploads = $m' "$W/uservals.json" > "$W/u.tmp" && mv "$W/u.tmp" "$W/uservals.json"
exit "${STUB_09_RC:-0}"
X
cat > "$RK/08-session-erase.sh" <<'X'
. "$(dirname "$0")/env.sh"
on() { grep -qx "$1" "$W/erase" 2>/dev/null; }
case "$1" in
  --print-iam-policy)
    echo "08 --print-iam-policy role=${ERASE_AWS_ROLE_ARN:-}" >> "$W/calls.log"
    e="${ERASE_AWS_ROLE_ARN:-arn:aws:iam::111122223333:role/<eraser role>}"
    # fence-aware workers (ERASE_FENCE_AWARE_WORKERS=1): summary sentinel writes and the bucket settings reads
    faw=""; [[ "${ERASE_FENCE_AWARE_WORKERS:-}" == 1 ]] && faw=',{"Effect":"Allow","Action":"s3:PutObject","Resource":"arn:aws:s3:::bkt/sessions/*/summary/*.json.enc"},{"Effect":"Allow","Action":["s3:GetBucketVersioning","s3:GetLifecycleConfiguration","s3:GetEncryptionConfiguration"],"Resource":"arn:aws:s3:::bkt"}'
    printf '{"eraserRolePermissions":{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"s3:ListBucketVersions","Resource":"arn:aws:s3:::bkt"},{"Effect":"Allow","Action":"s3:DeleteObjectVersion","Resource":"arn:aws:s3:::bkt/sessions/*"},{"Effect":"Allow","Action":"es:ESHttpPost","Resource":"arn:aws:es:us-west-2:111122223333:domain/search-test/relayhistory-*/_delete_by_query"}%s]},"eraserRoleTrust":{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"%s"},"Action":["sts:AssumeRole","sts:TagSession"]}]},"ingestRoleStatement":{"Effect":"Allow","Action":"sts:AssumeRole","Resource":"%s"}}\n' "$faw" "$IR" "$e" ;;
  --check)
    echo "08 --check" >> "$W/calls.log"
    [[ -n "${STUB_CHECK_FAIL:-}" ]] && { echo "    FAIL  the ingest API and the Control handoff disagree"; exit 1; }
    echo "==> Next stage"
    if ! on fence; then echo "    next: bash 08-session-erase.sh --stage fence"
      [[ -e "$W/legacy" ]] && { echo "    TODO  legacy worker Deployments active: $(cat "$W/legacy")"; echo "          fix: set sessions-pipeline.worker.components.<name>.replicas: 0"; }
    elif ! on bytes; then echo "    next: bash 08-session-erase.sh --stage bytes"
    elif ! on api; then echo "    next: bash 08-session-erase.sh --stage api"
    else echo "    PASS  all three stages are on"; fi
    echo "    RESULT: READY WITH 1 TODO"; exit 0 ;;
  --stage)
    echo "08 --stage $2 role=${ERASE_AWS_ROLE_ARN:-}${ERASE_FENCE_AWARE_WORKERS:+ faw=$ERASE_FENCE_AWARE_WORKERS}" >> "$W/calls.log"
    # (08 with ERASE_FENCE_AWARE_WORKERS=1 accepts running referee and bob-costas, never hoopdb-indexer)
    if [[ "${STUB_REFUSE:-}" == "$2" ]] || { [[ "$2" == fence && -e "$W/legacy" ]] && { [[ "${ERASE_FENCE_AWARE_WORKERS:-}" != 1 ]] || grep -qw hoopdb-indexer "$W/legacy"; }; }; then
      echo "    FAIL  something unmet"; echo "ERROR: stage $2 refused: 1 unmet requirement(s) above; nothing changed" >&2; exit 1; fi
    echo "$2" >> "$W/erase" ;;
esac
X
cat > "$RK/02-opensearch-roles.sh" <<'X'
. "$(dirname "$0")/env.sh"
# the pinned 02's own ARN check (84136a3c), locale and all: update.sh must run it where it passes
[[ -z "${ERASER_ROLE_ARN:-}" || "$ERASER_ROLE_ARN" =~ ^arn:(aws|aws-us-gov|aws-cn):iam::[0-9]{12}:role/([!-~]+/)?[A-Za-z0-9_+=,.@-]{1,64}$ ]] \
  || { echo "02: ERASER_ROLE_ARN is not an IAM role ARN (LC_ALL=${LC_ALL:-})" >&2; exit 2; }
echo "02 role=${ERASER_ROLE_ARN:-}" >> "$W/calls.log"
[[ "${STUB_02_RC:-0}" == 0 ]] || exit "$STUB_02_RC"
printf '%s %s\n' "$OPENSEARCH_DOMAIN" "$ERASER_ROLE_ARN" > "$STATE_DIR/opensearch-eraser-mapping"
X
cat > "$RK/03-install.sh" <<'X'
. "$(dirname "$0")/env.sh"
echo "03" >> "$W/calls.log"
# each component scaled in VALUES stops; the others keep running
[[ -e "$W/legacy" ]] || exit 0
left=""; for c in $(cat "$W/legacy"); do grep -q "$c:" "$VALUES" || left="$left${left:+ }$c"; done
if [[ -n "$left" ]]; then echo "$left" > "$W/legacy"; else rm -f "$W/legacy"; fi; exit 0
X
cat > "$RK/07-verify.sh" <<'X'
echo "07 $*" >> "$W/calls.log"; exit "${STUB_07_RC:-0}"
X
# curl: https://raw.test/<path> is $T/raw/<path>; STUB_TAMPER=<file> alters that download.
cat > "$T/bin/curl" <<'X'
#!/usr/bin/env bash
url=""; out=""; while (( $# )); do case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; esac; shift; done
echo "$url" >> "$W/curl.log"
f="$RAW_DIR/${url#https://raw.test/}"
[[ -f "$f" ]] || { echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; }
cp "$f" "$out"
[[ -n "${STUB_TAMPER:-}" && "$url" == *"/$STUB_TAMPER" ]] && echo "# changed" >> "$out"
exit 0
X
chmod +x "$T/bin/curl"
( cd "$RK" && for f in lib.sh redact.py vendor/SHA256SUMS 02-opensearch-roles.sh 03-install.sh 07-verify.sh 08-session-erase.sh 09-upgrade.sh; do
    printf '%s  %s\n' "$( (sha256sum "$f" 2>/dev/null || shasum -a 256 "$f") | cut -d' ' -f1)" "$f"; done ) > "$T/sums"
export RAW_DIR="$T/raw" UPDATE_KIT_RAW=https://raw.test/AgentWorkforce/infra UPDATE_KIT_COMMIT=$C UPDATE_KIT_SUMS="$T/sums" \
  RELEASE_SCRIPTS_URL=https://raw.test/vendor

reset() {
  rm -rf "${T:?}/state" "${W:?}"/* "$SK/eraser-iam-policy.json" "$SK/evidence"; mkdir -p "$T/state"; chmod 700 "$T/state"
  printf '%s\n' "$ENV0" > "$SK/env.sh"; printf '%s\n' "$VALUES0" > "$T/values.yaml"
  echo "7 deployed 0.7.91" > "$W/rel"; echo '{"sessions-pipeline":{"ingestEdge":{"enabled":true}}}' > "$W/uservals.json"
  : > "$W/calls.log"
}
run() { ( cd "$SK" && "$B" update.sh "$@" ) 2>&1; }
calls() { tr '\n' '|' < "$W/calls.log"; }
H="$(printf 'stub|agent-relay|agent-relay' | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:8])')"
SD="$T/state/update/agent-relay-agent-relay-$H/2026.12.6"
EN="agent-relay-eraser-$H"; ERD="arn:aws:iam::111122223333:role/$EN"   # --create-eraser-role's default role

# 1 the whole update, in order --------------------------------------------------
reset
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=snap-before RDS_ADMIN_SECRET_ARN=arn:aws:secretsmanager:us-west-2:111122223333:secret:x run 2026.12.6 </dev/null)"; rc=$?
want="09 2026.12.6 --enforce-capture-policy RDS=arn:aws:secretsmanager:us-west-2:111122223333:secret:x|08 --print-iam-policy role=|08 --print-iam-policy role=$ER|02 role=$ER|08 --check|08 --check|08 --stage fence role=$ER|08 --check|08 --stage bytes role=$ER|08 --check|08 --stage api role=$ER|08 --check|07 |"
expect "full run: exit 0" '[[ $rc == 0 ]]'
expect "full run: 09 (capture policy enforced), writer guard, eraser role check, 02, 08 check + fence/bytes/api one per run, 07, in that order" '[[ "$(calls)" == "$want" ]]'
[[ "$(calls)" == "$want" ]] || { echo "   got:  $(calls)"; echo "   want: $want"; }
expect "full run: env.sh records the eraser role once each (the old hard-empty ERASE_AWS_ROLE_ARN replaced), copy kept" \
  '[[ "$(grep -c "ERASE_AWS_ROLE_ARN=" "$SK/env.sh")" == 1 ]] && grep -qx "export ERASE_AWS_ROLE_ARN='"'"'$ER'"'"'" "$SK/env.sh" && grep -q "ERASER_ROLE_ARN='"'"'$ER'"'"'" "$SK/env.sh" && [[ -f "$SD/env.sh.before-update" ]]'
expect "full run: the snapshot identifier, the role and every step are recorded under STATE_DIR/update/<version>" \
  'grep -q "snap-before" "$SD/snapshot.done" && grep -q "$ER" "$SD/eraser-role.done" && for s in snapshot upgrade eraser-role opensearch erase verify; do [[ -f "$SD/$s.done" ]] || exit 1; done'
expect "full run: role checked read-only (get-role, its policies, the ingest role's), never created" \
  'grep -q "iam get-role --role-name agent-relay-session-eraser" "$W/aws.log" && grep -q "iam get-role-policy --role-name agent-relay-ingest" "$W/aws.log" && ! grep -qE "iam (create|put|attach|update)" "$W/aws.log"'
expect "full run: the summary lists the Policies page save and the desktop reinstall" \
  'grep -q "Automatically upload new" <<<"$o" && grep -q "Reinstall the desktop app" <<<"$o" && grep -q "RESULT: PASS" <<<"$o"'
expect "full run: the expected IAM policy is left in the kit for the AWS admin" 'jq -e .eraserRoleTrust "$SK/eraser-iam-policy.json" >/dev/null'

# 2 rerun: everything is done, nothing changes ------------------------------------------
: > "$W/calls.log"
o="$(run 2026.12.6 </dev/null)"; rc=$?
expect "rerun: exit 0 with no 09, no 02, no stage; only the read-only check and 07" '[[ $rc == 0 && "$(calls)" == "08 --print-iam-policy role=$ER|08 --print-iam-policy role=$ER|08 --check|08 --check|07 |" ]]'
[[ "$(calls)" == "08 --print-iam-policy role=$ER|08 --print-iam-policy role=$ER|08 --check|08 --check|07 |" ]] || echo "   got: $(calls)"
expect "rerun: each step says why it is skipped" 'grep -q "skipped (recorded)" <<<"$o" && grep -q "skipped (already on 2026.12.6)" <<<"$o" && grep -q "skipped (mapping recorded)" <<<"$o"'

# 3 pause for the role ARN, then resume ----------------------------------------------------
reset
o="$(RDS_SNAPSHOT_ID=snap-before run 2026.12.6 </dev/null)"; rc=$?
expect "no ARN: pauses (exit 3) after the upgrade, policy written for the AWS admin, 02 not run" \
  '[[ $rc == 3 && "$(calls)" == "09 2026.12.6 --enforce-capture-policy RDS=|08 --print-iam-policy role=|" ]] && jq -e .eraserRolePermissions "$SK/eraser-iam-policy.json" >/dev/null'
expect "no ARN: says what to provide and the exact rerun" 'grep -q "PAUSED: create the eraser role from .*eraser-iam-policy.json (AWS admin), or rerun with --create-eraser-role" <<<"$o" && grep -q "\"eraserRoleTrust\"" <<<"$o" && grep -q "Then rerun: ERASER_ROLE_ARN=<arn> bash update.sh 2026.12.6" <<<"$o"'
: > "$W/calls.log"
o="$(ERASER_ROLE_ARN=$ER run 2026.12.6 </dev/null)"; rc=$?
expect "resume with the ARN: no second 09, carries on to the end" '[[ $rc == 0 ]] && ! grep -q "^09" "$W/calls.log" && grep -q "^02 role=$ER" "$W/calls.log" && grep -q "^08 --stage api" "$W/calls.log"'

# 4 a stage refuses: stop there; resume from erase ------------------------------------------------
reset
o="$(STUB_REFUSE=bytes ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "refusal: exit 1, fence ran, bytes refused, api and 07 not run" '[[ $rc == 1 ]] && grep -q "^08 --stage fence" "$W/calls.log" && grep -q "^08 --stage bytes" "$W/calls.log" && ! grep -qE "^(08 --stage api|07)" "$W/calls.log"'
expect "refusal: the stop names the stage and how to resume" 'grep -q "STOPPED: 08-session-erase.sh --stage bytes refused" <<<"$o" && grep -q "bash update.sh 2026.12.6 --from erase" <<<"$o" && [[ ! -f "$SD/erase.done" ]]'
: > "$W/calls.log"
o="$(run 2026.12.6 --from erase </dev/null)"; rc=$?
expect "resume --from erase: earlier steps not run or checked, fence not rerun, bytes then api" \
  '[[ $rc == 0 && "$(calls)" == "08 --check|08 --stage bytes role=$ER|08 --check|08 --stage api role=$ER|08 --check|07 |" ]] && grep -q "skipped (--from erase)" <<<"$o"'

# 5 legacy workers: stop and explain; --stop-legacy-workers scales them in VALUES via 03 -----------
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "legacy workers: pauses (exit 3) before the fence, VALUES untouched, no 03" \
  '[[ $rc == 3 ]] && ! grep -qE "^(08 --stage|03)" "$W/calls.log" && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]]'
expect "legacy workers: names them, the decision and the flag" 'grep -q "hoopdb-indexer referee bob-costas" <<<"$o" && grep -q "Agent Relay support" <<<"$o" && grep -q "bash update.sh 2026.12.6 --stop-legacy-workers" <<<"$o"'
: > "$W/calls.log"
o="$(run 2026.12.6 --stop-legacy-workers </dev/null)"; rc=$?
expect "--stop-legacy-workers: replicas 0 in VALUES for each (copy kept), 03, then the fence" \
  '[[ $rc == 0 ]] && python3 -c "import sys,yaml; w=yaml.safe_load(open(sys.argv[1]))[\"sessions-pipeline\"][\"worker\"]; assert w[\"replicas\"] == 1 and all(w[\"components\"][c][\"replicas\"] == 0 for c in (\"hoopdb-indexer\",\"referee\",\"bob-costas\"))" "$T/values.yaml" && [[ -f "$SD/values.yaml.before-legacy-workers" ]] && [[ "$(grep -E "^(03|08 --stage fence)" "$W/calls.log" | tr "\n" "|")" == "03|08 --stage fence role=$ER|" ]]'

# 6 dry run: reports only ----------------------------------------------------------------------
reset; cp "$SK/env.sh" "$T/env-before"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 --dry-run </dev/null)"; rc=$?
expect "dry run: exit 0, no numbered script run, no state written, env.sh and VALUES untouched" \
  '[[ $rc == 0 && ! -s "$W/calls.log" && ! -e "$T/state/update" ]] && cmp -s "$SK/env.sh" "$T/env-before" && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]]'
expect "dry run: says what each step would do" 'grep -q "WOULD run: bash 09-upgrade.sh 2026.12.6 --enforce-capture-policy" <<<"$o" && grep -q "WOULD run: ERASER_ROLE_ARN=$ER bash 02-opensearch-roles.sh" <<<"$o" && grep -q "WOULD run 08 --check" <<<"$o" && grep -q "DRY RUN: nothing changed" <<<"$o"'
o="$(run 2026.12.6 --dry-run </dev/null)"; rc=$?
expect "dry run without the ARN or snapshot: reports the pauses, does not pause" '[[ $rc == 0 ]] && grep -q "WOULD ask for the identifier" <<<"$o" && grep -q "pause for the role ARN" <<<"$o"'

# 7 snapshot ---------------------------------------------------------------------------------------
reset
o="$(ERASER_ROLE_ARN=$ER run 2026.12.6 </dev/null)"; rc=$?
expect "no snapshot id and no terminal: pauses (exit 3) before 09" '[[ $rc == 3 && ! -s "$W/calls.log" ]] && grep -q "RDS_SNAPSHOT_ID=<id> bash update.sh 2026.12.6" <<<"$o"'
o="$(STUB_SNAP_STATUS=creating ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "a snapshot that is not available yet: pauses, no 09" '[[ $rc == 3 && ! -s "$W/calls.log" ]] && grep -q "snapshot s1 is creating" <<<"$o"'
o="$(SNAPSHOT_POLL=0 ERASER_ROLE_ARN=$ER run 2026.12.6 --snapshot </dev/null)"; rc=$?
expect "--snapshot: finds the instance by endpoint, creates the snapshot, waits until available, records it, then 09" \
  '[[ $rc == 0 ]] && grep -q "rds create-db-snapshot --region us-west-2 --db-instance-identifier db1 --db-snapshot-identifier agent-relay-before-2026-12-6-" "$W/aws.log" && grep -q "created by update.sh" "$SD/snapshot.done" && grep -q "^09 " "$W/calls.log"'

# 8 the eraser role is checked read-only -----------------------------------------------------------
reset
o="$(STUB_TRUST=wrong ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "role trust not the ingest role: stops (exit 1) before 02" '[[ $rc == 1 ]] && grep -q "trust policy does not let $IR" <<<"$o" && ! grep -q "^02" "$W/calls.log"'
o="$(STUB_PERMS=missing ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "role lacks a permission: stops and names it" '[[ $rc == 1 ]] && grep -q "lack: s3:DeleteObjectVersion" <<<"$o"'
o="$(STUB_IAM=missing ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "role does not exist: stops" '[[ $rc == 1 ]] && grep -q "does not exist" <<<"$o"'
: > "$W/calls.log"
o="$(STUB_IAM=denied ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "IAM not readable with this login: warns and carries on" '[[ $rc == 0 ]] && grep -q "WARN  can.t read role agent-relay-session-eraser" <<<"$o" && grep -q "^02" "$W/calls.log"'
o="$(ERASER_ROLE_ARN=arn:aws:iam::1:role/x RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "an ARN that is not a role ARN is refused" '[[ $rc == 1 ]] && grep -q "is not an IAM role ARN" <<<"$o"'

# 9 failures propagate -------------------------------------------------------------------------------
reset
o="$(STUB_09_RC=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "09 FAIL: exit 1, nothing after it" '[[ $rc == 1 && "$(calls)" == "09 2026.12.6 --enforce-capture-policy RDS=|" ]] && grep -q "bash update.sh 2026.12.6 --from upgrade" <<<"$o"'
reset
o="$(STUB_02_RC=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "02 fails: exit 1, says it needs the OpenSearch FGAC admin, no stage" '[[ $rc == 1 ]] && grep -q "OpenSearch FGAC admin" <<<"$o" && ! grep -q "^08 --stage" "$W/calls.log"'
reset
o="$(STUB_FGAC=False ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "no FGAC on the domain: 02 skipped, the domain access policy named" '[[ $rc == 0 ]] && ! grep -q "^02" "$W/calls.log" && grep -q "no fine-grained access control" <<<"$o"'
reset
o="$(STUB_CHECK_FAIL=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "08 --check FAIL: stop, no stage" '[[ $rc == 1 ]] && ! grep -q "^08 --stage" "$W/calls.log" && grep -q "08 --check reports FAIL" <<<"$o"'
reset
o="$(STUB_07_RC=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "07 fails: exit 1 after the summary, resume at verify" '[[ $rc == 1 ]] && grep -q "Still to do" <<<"$o" && grep -q -- "--from verify" <<<"$o"'

# 10 arguments and an old kit ----------------------------------------------------------------------------
reset
o="$(run 2026.12.6 --from nowhere </dev/null)"; rc=$?
expect "--from an unknown step is refused" '[[ $rc == 1 ]] && grep -q "no step .nowhere." <<<"$o"'
o="$(run 12.6 </dev/null)"; rc=$?
expect "a version that is not a release version is refused" '[[ $rc == 1 ]] && grep -q "is not a release version" <<<"$o"'
reset
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "the operator's folder needs only update.sh and env.sh (scripts come from the pinned commit)" \
  '[[ $rc == 0 && "$(cd "$SK" && ls | tr "\n" " ")" == "env.sh eraser-iam-policy.json evidence update.sh " ]] && grep -q "/$C/scripts/selfhost/recipes/eks-rds-okta/09-upgrade.sh" "$W/curl.log"'
reset
o="$(STUB_TAMPER=08-session-erase.sh ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "a downloaded script that does not match its pin: refused before anything runs" '[[ $rc == 1 && ! -s "$W/calls.log" ]] && grep -q "08-session-erase.sh from $C has SHA-256 .* not the pinned" <<<"$o"'
o="$(UPDATE_KIT_SUMS='' run 2026.12.6 </dev/null)"; rc=$?
expect "a commit override without its checksum file is refused" '[[ $rc == 1 ]] && grep -q "go together" <<<"$o"'
o="$(run 2026.12.6 --reset-databases </dev/null)"; rc=$?
expect "--reset-databases is refused; no step ever passes it" '[[ $rc == 1 ]] && grep -q "never resets databases" <<<"$o" && ! grep -q -- "--reset-databases" "$W/calls.log"'
reset
o="$(TARGET_VERSION=2026.12.6 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run --rds-admin-secret-arn arn:aws:secretsmanager:us-west-2:111122223333:secret:agent-relay/rds-admin-AbCdEf </dev/null)"; rc=$?
expect "version from TARGET_VERSION and the secret ARN from an argument reach 09" '[[ $rc == 0 ]] && grep -q "^09 2026.12.6 --enforce-capture-policy RDS=arn:aws:secretsmanager:us-west-2:111122223333:secret:agent-relay/rds-admin-AbCdEf" "$W/calls.log"'
o="$(RDS_ADMIN_SECRET_ARN=hunter2 run 2026.12.6 </dev/null)"; rc=$?
expect "an RDS_ADMIN_SECRET_ARN that is not a secret ARN (a password) is refused, not echoed" '[[ $rc == 1 ]] && grep -q "must be a Secrets Manager secret ARN" <<<"$o" && ! grep -q hunter2 <<<"$o"'
reset; mkdir -p "$T/elsewhere"; cp "$SK/env.sh" "$T/elsewhere/env.sh"; rm "$SK/env.sh"
o="$( cd "$T" && ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 "$B" "$SK/update.sh" 2026.12.6 --env "$T/elsewhere/env.sh" </dev/null 2>&1)"; rc=$?
expect "--env: that env.sh is used and edited in place, evidence and the policy next to it" \
  '[[ $rc == 0 && -d "$T/elsewhere/evidence" && -f "$T/elsewhere/eraser-iam-policy.json" ]] && grep -q "RELEASE_VERSION=.2026.12.6." "$T/elsewhere/env.sh" && [[ ! -L "$T/elsewhere/env.sh" ]]'
o="$( cd "$T" && "$B" "$SK/update.sh" 2026.12.6 </dev/null 2>&1)"; rc=$?
expect "no env.sh found: refused with what to do" '[[ $rc == 1 ]] && grep -q "no env.sh" <<<"$o"'
expect "no temp folder left behind" '[[ -z "$(ls -A "$TMPDIR")" ]]'

# --create-eraser-role ---------------------------------------------------------------------------------
reset
o="$(STUB_IAM=store RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role: creates the role (trust), its permissions and the ingest assume statement, then uses it to the end" \
  '[[ $rc == 0 ]] && grep -q "CREATED role $ERD with trust policy eraserRoleTrust (tag agent-relay-install=stub/agent-relay/agent-relay)" <<<"$o" && grep -q "CREATED inline policy agent-relay-session-eraser on $EN" <<<"$o" && grep -q "CREATED inline policy agent-relay-assume-session-eraser on agent-relay-ingest" <<<"$o" && grep -q "^02 role=$ERD" "$W/calls.log" && grep -q "^08 --stage bytes role=$ERD" "$W/calls.log"'
expect "--create-eraser-role: the documents are exactly what 08 --print-iam-policy prints" \
  'jq -e --slurpfile w "$SK/eraser-iam-policy.json" ". == \$w[0].eraserRoleTrust" "$W/iam/role-$EN" >/dev/null && jq -e --slurpfile w "$SK/eraser-iam-policy.json" ". == \$w[0].eraserRolePermissions" "$W/iam/pol-$EN-agent-relay-session-eraser" >/dev/null && jq -e --arg e "$ERD" ".Statement[0].Resource == \$e and .Statement[0].Action == \"sts:AssumeRole\"" "$W/iam/pol-agent-relay-ingest-agent-relay-assume-session-eraser" >/dev/null'
expect "--create-eraser-role: no other IAM write (no attach, user, key or managed policy; ingest trust untouched)" \
  '! grep -qE "^aws iam (attach|create-user|create-access-key|update-assume-role-policy --role-name agent-relay-ingest|create-policy)" "$W/aws.log"'
: > "$W/aws.log"; rm -f "$SD/eraser-role.done"
o="$(STUB_IAM=store run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role again: idempotent (everything unchanged, no IAM write)" \
  '[[ $rc == 0 ]] && grep -q "trust policy unchanged" <<<"$o" && [[ "$(grep -c " unchanged" <<<"$o")" -ge 3 ]] && ! grep -qE "^aws iam (create-role|put-role-policy|update-assume-role-policy)" "$W/aws.log"'
echo '{"Version":"2012-10-17","Statement":[]}' > "$W/iam/role-$EN"; rm -f "$SD/eraser-role.done"
o="$(STUB_IAM=store run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role on a drifted role: updates its trust and says so" '[[ $rc == 0 ]] && grep -q "UPDATED its trust policy" <<<"$o"'
reset
o="$(STUB_IAM=store ERASER_ROLE_NAME=agent-relay-ingest RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role never makes the ingest writer's role the eraser; env.sh untouched" '[[ $rc == 1 ]] && grep -q "ingest writer.s own role" <<<"$o" && ! grep -qE "^aws iam (create-role|put-role-policy|tag-role)" "$W/aws.log" && grep -qxF "export ERASE_AWS_ROLE_ARN=$(printf "\\x27\\x27")" "$SK/env.sh" && ! grep -q "ERASER_ROLE_ARN=" "$SK/env.sh"'
reset
o="$(STUB_IAM=store RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role --dry-run </dev/null)"; rc=$?
expect "--create-eraser-role --dry-run: says what it would create, writes nothing" '[[ $rc == 0 ]] && grep -q "WOULD create or update role $ERD" <<<"$o" && ! ls "$W/iam"/* >/dev/null 2>&1'
reset
o="$(STUB_02_RC=1 STUB_IAM=store RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "FGAC mapping not possible with this login: the manual step is printed" '[[ $rc == 1 ]] && grep -q "Manual step if this login is not the OpenSearch FGAC admin" <<<"$o" && grep -q "ERASER_ROLE_ARN=$ERD bash 02-opensearch-roles.sh" <<<"$o"'

# --create-eraser-role: ownership, accounts, paths ----------------------------------------------------
reset; mkdir -p "$W/iam"; echo '{}' > "$W/iam/role-$EN"; printf 'other/agent-relay/agent-relay' > "$W/iam/tag-$EN"
o="$(STUB_IAM=store RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role: a role tagged for another install is refused, nothing written in IAM" \
  '[[ $rc == 1 ]] && grep -q "belongs to another install (other/agent-relay/agent-relay" <<<"$o" && ! grep -qE "^aws iam (create-role|put-role-policy|update-assume-role-policy|tag-role)" "$W/aws.log"'
reset; mkdir -p "$W/iam"; echo '{}' > "$W/iam/role-$EN"
o="$(STUB_IAM=store RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role: an untagged role under the default name is not adopted" \
  '[[ $rc == 1 ]] && grep -q "was not made by update.sh for this install" <<<"$o" && ! grep -qE "^aws iam (put-role-policy|update-assume-role-policy|tag-role)" "$W/aws.log"'
expect "--create-eraser-role: the refused default name is not saved in env.sh" \
  '! grep -q "ERASER_ROLE_ARN=.*$EN" "$SK/env.sh"'
o="$(STUB_IAM=store RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role retry: the refused untagged role is still not adopted" \
  '[[ $rc == 1 ]] && grep -q "was not made by update.sh for this install" <<<"$o" && ! grep -qE "^aws iam (put-role-policy|update-assume-role-policy|tag-role)" "$W/aws.log" && [[ ! -f "$W/iam/tag-$EN" ]]'
reset; mkdir -p "$W/iam"; echo '{}' > "$W/iam/role-$EN"; printf 'stub/agent-relay/agent-relay' > "$W/iam/tag-$EN"; printf '/other/' > "$W/iam/path-$EN"
o="$(STUB_IAM=store RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role: this install's role under another path is refused before env.sh is written" \
  '[[ $rc == 1 ]] && grep -q "already exists as arn:aws:iam::111122223333:role/other/$EN" <<<"$o" && ! grep -q "ERASER_ROLE_ARN=" "$SK/env.sh" && ! grep -qE "^aws iam (create-role|put-role-policy|update-assume-role-policy|tag-role)" "$W/aws.log"'
reset; mkdir -p "$W/iam"; echo '{}' > "$W/iam/role-agent-relay-session-eraser"
o="$(STUB_IAM=store ERASER_ROLE_NAME=agent-relay-session-eraser RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role: an untagged role named explicitly is adopted (tagged) and updated" \
  '[[ $rc == 0 ]] && grep -q "TAGGED agent-relay-install=stub/agent-relay/agent-relay" <<<"$o" && [[ "$(cat "$W/iam/tag-agent-relay-session-eraser")" == stub/agent-relay/agent-relay ]] && grep -q "UPDATED its trust policy" <<<"$o"'
reset
o="$(STUB_IAM=store ERASER_ROLE_ARN=arn:aws:iam::444455556666:role/eraser RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role: a role in another account than the login is refused before any IAM write" \
  '[[ $rc == 1 ]] && grep -q "in another account than this login" <<<"$o" && ! grep -qE "^aws iam (create-role|put-role-policy|update-assume-role-policy|tag-role)" "$W/aws.log"'
reset
o="$(STUB_IAM=store ERASER_ROLE_ARN=arn:aws:iam::111122223333:role/team/ar-eraser RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role: an ARN with a path creates the role under that path" \
  '[[ $rc == 0 ]] && grep -q "iam create-role --role-name ar-eraser --path /team/ " "$W/aws.log" && grep -q "CREATED role arn:aws:iam::111122223333:role/team/ar-eraser" <<<"$o"'

# the same path case under a UTF-8 locale (glibc collation broke a [!-~] range there) ------------------
UL="$(locale -a 2>/dev/null | grep -ixE 'en_US\.utf-?8' | head -1)"; [[ -n "$UL" ]] || UL="$(locale -a 2>/dev/null | grep -ixE 'c\.utf-?8' | head -1)"
if [[ -n "$UL" ]]; then
  reset
  o="$(LC_ALL=$UL LANG=$UL STUB_IAM=store ERASER_ROLE_ARN=arn:aws:iam::111122223333:role/team/sub/ar-eraser RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
  expect "under $UL: an ARN with a (nested) path is accepted and created under that path, and the pinned 02 accepts it" \
    '[[ $rc == 0 ]] && grep -q "iam create-role --role-name ar-eraser --path /team/sub/ " "$W/aws.log" && grep -q "^02 role=arn:aws:iam::111122223333:role/team/sub/ar-eraser" "$W/calls.log"'
  reset
  o="$(LC_ALL=$UL LANG=$UL ERASER_ROLE_ARN="arn:aws:iam::111122223333:role/te'am/ar-eraser" RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
  expect "under $UL: a quote in the role path is refused before env.sh is written" \
    '[[ $rc != 0 ]] && grep -q "is not an IAM role ARN" <<<"$o" && ! grep -q "ERASER_ROLE_ARN=" "$SK/env.sh"'
else echo "SKIP  no UTF-8 locale installed: the locale path case did not run"; fi

# snapshot source and confirmations ---------------------------------------------------------------------
reset
o="$(STUB_SNAP_SOURCE=other-db ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "a snapshot of another database is refused, no 09" '[[ $rc == 1 && ! -s "$W/calls.log" ]] && grep -q "taken of other-db, not of this install.s database db1" <<<"$o"'
o="$(STUB_SNAP_MISSING=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "a snapshot this login can't read, no terminal: pauses for RDS_SNAPSHOT_CONFIRMED, no 09" \
  '[[ $rc == 3 && ! -s "$W/calls.log" ]] && grep -q "RDS_SNAPSHOT_ID=s1 RDS_SNAPSHOT_CONFIRMED=s1 bash update.sh 2026.12.6" <<<"$o"'
o="$(STUB_SNAP_MISSING=1 RDS_SNAPSHOT_CONFIRMED=s1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "RDS_SNAPSHOT_CONFIRMED=<that id>: recorded as confirmed, carries on" '[[ $rc == 0 ]] && grep -q "s1 .*confirmed" "$SD/snapshot.done"'
reset
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"
# a second release in the same namespace, same STATE_DIR, not upgraded yet
printf '%s\n' "${ENV0/RELEASE=agent-relay/RELEASE=agent-relay-b}" > "$SK/env.sh"
echo "7 deployed 0.7.91" > "$W/rel"; echo '{"sessions-pipeline":{"ingestEdge":{"enabled":true}}}' > "$W/uservals.json"
o="$(ERASER_ROLE_ARN=$ER run 2026.12.6 --dry-run </dev/null)"; rc=$?
expect "two installs sharing STATE_DIR do not share the snapshot record" '[[ $rc == 0 ]] && grep -q "WOULD ask for the identifier" <<<"$o" && [[ "$(ls "$T/state/update" | wc -l | tr -d " ")" == 1 ]]'

# 09 CHECK needs acceptance, also on a rerun ----------------------------------------------------------------
reset
o="$(STUB_09_RC=2 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "09 CHECK, no terminal: pauses for UPDATE_ACCEPT_CHECK=yes, nothing after 09" \
  '[[ $rc == 3 && "$(calls)" == "09 2026.12.6 --enforce-capture-policy RDS=|" ]] && grep -q "UPDATE_ACCEPT_CHECK=yes bash update.sh 2026.12.6" <<<"$o" && [[ -f "$SD/upgrade.check" ]]'
: > "$W/calls.log"
o="$(ERASER_ROLE_ARN=$ER run 2026.12.6 </dev/null)"; rc=$?
expect "09 CHECK: a rerun without the acceptance pauses again (Helm already on the version is not enough)" '[[ $rc == 3 ]] && ! grep -q "^02" "$W/calls.log"'
o="$(UPDATE_ACCEPT_CHECK=yes ERASER_ROLE_ARN=$ER run 2026.12.6 --dry-run </dev/null)"; rc=$?
expect "09 CHECK pending, --dry-run (even with UPDATE_ACCEPT_CHECK=yes): reports it, keeps the marker" \
  '[[ $rc == 0 ]] && grep -q "WOULD ask to accept the pending 09 CHECK" <<<"$o" && ! grep -q "09 CHECK accepted" <<<"$o" && [[ -f "$SD/upgrade.check" ]]'
o="$(UPDATE_ACCEPT_CHECK=yes ERASER_ROLE_ARN=$ER run 2026.12.6 </dev/null)"; rc=$?
expect "09 CHECK accepted with UPDATE_ACCEPT_CHECK=yes: carries on, no second 09" '[[ $rc == 0 ]] && grep -q "09 CHECK accepted" <<<"$o" && [[ "$(grep -c "^09" "$W/calls.log")" == 0 && ! -f "$SD/upgrade.check" ]]'

# arguments, the rerun command, the OpenSearch override ---------------------------------------------------------
reset
o="$(run 2026.12.6 --from 'snapshot upgrade' </dev/null)"; rc=$?
expect "--from with two steps is refused" '[[ $rc == 1 ]] && grep -q "no step" <<<"$o"'
reset; mkdir -p "$T/my kit"; cp "$SK/env.sh" "$T/my kit/env.sh"
o="$( cd "$T" && RDS_SNAPSHOT_ID=s1 "$B" "$SK/update.sh" 2026.12.6 --env "$T/my kit/env.sh" --no-edge </dev/null 2>&1)"; rc=$?
expect "the rerun command keeps --env (quoted) and --no-edge" '[[ $rc == 3 ]] && grep -qF "Then rerun: ERASER_ROLE_ARN=<arn> bash $SK/update.sh 2026.12.6 --env $(printf %q "$T/my kit/env.sh") --no-edge" <<<"$o"'
reset
o="$(ERASE_OPENSEARCH_ROLE_MAPPED=yes ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "ERASE_OPENSEARCH_ROLE_MAPPED=yes: 02 not run, the stages carry on" '[[ $rc == 0 ]] && ! grep -q "^02" "$W/calls.log" && grep -q "^08 --stage api" "$W/calls.log"'

# --erase-protocol-v2: a new v2 eraser role, then the v1 role retired ------------------------------------
EN2="agent-relay-eraser-v2-$H"; ERD2="arn:aws:iam::111122223333:role/$EN2"
RF="$T/state/update/retired-eraser-roles"; PF="$T/state/update/agent-relay-agent-relay-$H/eraser-roles-to-retire"
# a test fixture standing in for the v2 document Agent Relay support supplies (not the real list)
V2P="$T/v2-policy.json"
echo '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:ListBucketVersions","s3:GetBucketVersioning"],"Resource":"arn:aws:s3:::bkt"},{"Effect":"Allow","Action":"s3:DeleteObjectVersion","Resource":"arn:aws:s3:::bkt/sessions/*"},{"Effect":"Allow","Action":"es:ESHttpPost","Resource":"arn:aws:es:us-west-2:111122223333:domain/search-test/relayhistory-*/_delete_by_query"}]}' > "$V2P"
iam_writes() { grep -qE "^aws iam (create-role|put-role-policy|update-assume-role-policy|tag-role|delete-role)" "$W/aws.log"; }
line() { grep -nF -- "$1" "$W/aws.log" | head -n1 | cut -d: -f1; }
v1() { # an install whose eraser is the v1 role --create-eraser-role made (env.sh names it)
  reset; STUB_IAM=store RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null >/dev/null
  : > "$W/aws.log"; : > "$W/calls.log"; cp "$SK/env.sh" "$T/env-before"
}
v2() { STUB_IAM=store ERASER_POLICY_V2_FILE="${V2F-$V2P}" run 2026.12.6 --create-eraser-role --erase-protocol-v2 "$@" </dev/null; }

v1; o="$(v2)"; rc=$?
expect "v2: creates the v2 role (both tags) with ERASER_POLICY_V2_FILE's permissions; the ingest statement names it" \
  '[[ $rc == 0 ]] && grep -q "CREATED role $ERD2 with trust policy eraserRoleTrust (tag agent-relay-install=stub/agent-relay/agent-relay, agent-relay-erase-protocol=2)" <<<"$o" && [[ "$(cat "$W/iam/ptag-$EN2")" == 2 ]] && jq -e --slurpfile w "$V2P" ". == \$w[0]" "$W/iam/pol-$EN2-agent-relay-session-eraser" >/dev/null && jq -e --arg e "$ERD2" ".Statement[0].Resource == \$e" "$W/iam/pol-agent-relay-ingest-agent-relay-assume-session-eraser" >/dev/null'
lc="$(line "iam create-role --role-name $EN2")"; lt="$(line "iam update-assume-role-policy --role-name $EN --policy-document {\"Version\":\"2012-10-17\",\"Statement\":[]}")"
lp="$(line "iam delete-role-policy --role-name $EN --policy-name agent-relay-session-eraser")"; lr="$(line "iam delete-role --role-name $EN")"
expect "v2: then the v1 role is retired: trust emptied, inline policies deleted, role deleted, in that order" \
  '[[ -n "$lc" && -n "$lt" && -n "$lp" && -n "$lr" ]] && (( lc < lt && lt < lp && lp < lr )) && [[ ! -e "$W/iam/role-$EN" ]] && grep -q "RETIRED v1 eraser role $ERD" <<<"$o"'
expect "v2: the retired ARN is recorded; env.sh names only the v2 role; the stages run with it" \
  '[[ "$(cut -d" " -f1 "$RF")" == "$ERD" && ! -e "$PF" ]] && grep -qx "export ERASE_AWS_ROLE_ARN='"'"'$ERD2'"'"'" "$SK/env.sh" && grep -q "ERASER_ROLE_ARN='"'"'$ERD2'"'"'" "$SK/env.sh" && ! grep -q "$ERD'"'"'" "$SK/env.sh" && grep -q "^02 role=$ERD2" "$W/calls.log"'
: > "$W/aws.log"
o="$(v2)"; rc=$?
expect "v2 again: idempotent (no IAM write, nothing more retired)" \
  '[[ $rc == 0 ]] && ! iam_writes && grep -q "trust policy unchanged" <<<"$o" && [[ "$(wc -l < "$RF" | tr -d " ")" == 1 ]]'
o="$(STUB_IAM=store RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "after the cutover, --create-eraser-role without --erase-protocol-v2 leaves the v2 role alone" \
  '[[ $rc == 1 ]] && grep -q "rerun with --erase-protocol-v2" <<<"$o" && ! iam_writes'
cp "$SK/env.sh" "$T/env-before"
o="$(STUB_IAM=store ERASER_ROLE_ARN=$ERD run 2026.12.6 </dev/null)"; rc=$?
expect "a retired ARN given as ERASER_ROLE_ARN is refused; env.sh untouched" \
  '[[ $rc == 1 ]] && grep -q "eraser role $ERD was retired" <<<"$o" && cmp -s "$SK/env.sh" "$T/env-before" && ! iam_writes'
o="$(ERASER_ROLE_ARN=$ERD v2)"; rc=$?
expect "a retired ARN is refused as the v2 role too" '[[ $rc == 1 ]] && grep -q "was retired" <<<"$o" && cmp -s "$SK/env.sh" "$T/env-before" && ! iam_writes'

v1; o="$(STUB_DELETE_FAIL=$EN v2)"; rc=$?
expect "v2 interrupted at delete-role: stops; env.sh names v2; the v1 role is listed retired and still to retire" \
  '[[ $rc == 1 ]] && grep -q "delete-role $EN failed" <<<"$o" && grep -q "ERASE_AWS_ROLE_ARN='"'"'$ERD2'"'"'" "$SK/env.sh" && [[ "$(cat "$PF")" == "$ERD" ]] && grep -q "^$ERD " "$RF" && [[ -e "$W/iam/role-$EN" ]]'
o="$(v2 --from eraser-role)"; rc=$?
expect "v2 resumed (--from eraser-role): finishes retiring the v1 role env.sh no longer names" \
  '[[ $rc == 0 ]] && grep -q "trust policy already empty" <<<"$o" && grep -q "RETIRED v1 eraser role $ERD" <<<"$o" && [[ ! -e "$W/iam/role-$EN" && ! -e "$PF" && "$(wc -l < "$RF" | tr -d " ")" == 1 ]]'

v1; o="$(v2 --dry-run)"; rc=$?
expect "v2 --dry-run: WOULD lines for the v2 role and the retirement; nothing written in IAM, env.sh or STATE_DIR" \
  '[[ $rc == 0 ]] && grep -q "WOULD create or update role $ERD2 (tags agent-relay-install=stub/agent-relay/agent-relay, agent-relay-erase-protocol=2)" <<<"$o" && grep -q "WOULD retire v1 eraser role $ERD" <<<"$o" && ! iam_writes && cmp -s "$SK/env.sh" "$T/env-before" && [[ ! -e "$RF" && ! -e "$PF" && -e "$W/iam/role-$EN" && ! -e "$W/iam/role-$EN2" ]]'

v1; o="$(V2F="" v2)"; rc=$?
expect "v2 without ERASER_POLICY_V2_FILE: refused, nothing written" \
  '[[ $rc == 1 ]] && grep -q "needs the v2 eraser permission policy" <<<"$o" && ! iam_writes && cmp -s "$SK/env.sh" "$T/env-before"'
o="$(V2F="$T/nope.json" v2)"; rc=$?
expect "v2 with a missing ERASER_POLICY_V2_FILE: refused, names it" '[[ $rc == 1 ]] && grep -q "$T/nope.json does not exist" <<<"$o" && ! iam_writes'
echo '{"Statement":[]}' > "$T/empty.json"
o="$(V2F="$T/empty.json" v2)"; rc=$?
expect "v2 with an empty permission document: refused" '[[ $rc == 1 ]] && grep -q "is not an eraser permission policy" <<<"$o" && ! iam_writes'
o="$(STUB_IAM=store run 2026.12.6 --erase-protocol-v2 </dev/null)"; rc=$?
expect "--erase-protocol-v2 without --create-eraser-role: refused" '[[ $rc == 1 ]] && grep -q "add --create-eraser-role" <<<"$o"'

reset; mkdir -p "$W/iam"; echo '{}' > "$W/iam/role-old-eraser"; printf 'stub/agent-relay/agent-relay' > "$W/iam/tag-old-eraser"; printf 1 > "$W/iam/ptag-old-eraser"
o="$(ERASER_ROLE_ARN=arn:aws:iam::111122223333:role/old-eraser RDS_SNAPSHOT_ID=s1 v2)"; rc=$?
expect "v2: a role tagged agent-relay-erase-protocol=1 is refused as the v2 role; nothing written" \
  '[[ $rc == 1 ]] && grep -q "tagged agent-relay-erase-protocol=1" <<<"$o" && ! iam_writes && ! grep -q "ERASER_ROLE_ARN=" "$SK/env.sh"'

reset; mkdir -p "$W/iam"; echo '{}' > "$W/iam/role-their-eraser"; printf 'other/agent-relay/agent-relay' > "$W/iam/tag-their-eraser"
sed -i.bak "s#^export ERASE_AWS_ROLE_ARN=''#export ERASE_AWS_ROLE_ARN='arn:aws:iam::111122223333:role/their-eraser'#" "$SK/env.sh"; rm -f "$SK/env.sh.bak"; cp "$SK/env.sh" "$T/env-before"
o="$(v2 --from eraser-role)"; rc=$?
expect "v2: another install's role named in env.sh is never retired; the v2 role not created; nothing written" \
  '[[ $rc == 1 ]] && grep -q "belongs to another install (other/agent-relay/agent-relay" <<<"$o" && [[ -e "$W/iam/role-their-eraser" && ! -e "$RF" ]] && ! iam_writes && cmp -s "$SK/env.sh" "$T/env-before"'
rm -f "$W/iam/tag-their-eraser"
o="$(v2 --from eraser-role)"; rc=$?
expect "v2: an untagged v1 role is not retired; says to tag it or retire it by hand" \
  '[[ $rc == 1 ]] && grep -q "not tagged for any install" <<<"$o" && grep -q "aws iam tag-role --role-name their-eraser --tags Key=agent-relay-install,Value=stub/agent-relay/agent-relay" <<<"$o" && [[ -e "$W/iam/role-their-eraser" ]] && ! iam_writes'

# --stop-legacy-indexer: hoopdb-indexer alone ------------------------------------------------------------
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 --stop-legacy-indexer </dev/null)"; rc=$?
expect "--stop-legacy-indexer: only hoopdb-indexer gets replicas 0, 03 runs; the fence waits for the others (pause, names them)" \
  '[[ $rc == 3 ]] && python3 -c "import sys,yaml; w=yaml.safe_load(open(sys.argv[1]))[\"sessions-pipeline\"][\"worker\"]; assert w[\"replicas\"] == 1 and w[\"components\"] == {\"hoopdb-indexer\": {\"replicas\": 0}}" "$T/values.yaml" && grep -q "^03" "$W/calls.log" && ! grep -q "^08 --stage" "$W/calls.log" && grep -q "still run: referee bob-costas" <<<"$o" && grep -q -- "--stop-legacy-workers" <<<"$o"'
reset; echo "hoopdb-indexer" > "$W/legacy"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 --stop-legacy-indexer </dev/null)"; rc=$?
expect "--stop-legacy-indexer with only hoopdb-indexer running: scaled, 03, then the fence" \
  '[[ $rc == 0 ]] && python3 -c "import sys,yaml; w=yaml.safe_load(open(sys.argv[1]))[\"sessions-pipeline\"][\"worker\"]; assert w[\"components\"] == {\"hoopdb-indexer\": {\"replicas\": 0}}" "$T/values.yaml" && [[ "$(grep -E "^(03|08 --stage fence)" "$W/calls.log" | tr "\n" "|")" == "03|08 --stage fence role=$ER|" ]]'

# fence-capable worker images: erase beside bob-costas and referee, summaries on -----------------------
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
o="$(STUB_FAW=1 STUB_IAM=store RDS_SNAPSHOT_ID=s1 RDS_ADMIN_SECRET_ARN=arn:aws:secretsmanager:us-west-2:111122223333:secret:x run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "fence-capable chart, one command: only hoopdb-indexer scaled, bob-costas and referee keep running, 08 fences fence-aware, no pause, erase on" \
  '[[ $rc == 0 ]] && python3 -c "import sys,yaml; v=yaml.safe_load(open(sys.argv[1])); assert v[\"sessions-pipeline\"][\"worker\"][\"components\"] == {\"hoopdb-indexer\": {\"replicas\": 0}}" "$T/values.yaml" && [[ "$(cat "$W/legacy")" == "referee bob-costas" ]] && grep -q "summaries and status stay on" <<<"$o" && grep -q "^08 --stage fence role=.* faw=1" "$W/calls.log" && grep -q "^08 --stage api" "$W/calls.log" && ! grep -q PAUSED <<<"$o"'
expect "fence-capable chart, --create-eraser-role: the role gets the fence-aware permissions 08 prints (summary sentinel PutObject, bucket settings reads)" \
  'jq -e "[.Statement[] | select(.Action == \"s3:PutObject\" and .Resource == \"arn:aws:s3:::bkt/sessions/*/summary/*.json.enc\")] | length == 1" "$W/iam/pol-$EN-agent-relay-session-eraser" >/dev/null && jq -e "[.Statement[] | select(.Action == [\"s3:GetBucketVersioning\",\"s3:GetLifecycleConfiguration\",\"s3:GetEncryptionConfiguration\"] and .Resource == \"arn:aws:s3:::bkt\")] | length == 1" "$W/iam/pol-$EN-agent-relay-session-eraser" >/dev/null && jq -e --slurpfile w "$SK/eraser-iam-policy.json" ". == \$w[0].eraserRolePermissions" "$W/iam/pol-$EN-agent-relay-session-eraser" >/dev/null'
reset; STUB_IAM=store RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null >/dev/null
expect "older chart, --create-eraser-role: no fence-aware permission on the role" '! grep -q "PutObject\|GetLifecycleConfiguration" "$W/iam/pol-$EN-agent-relay-session-eraser"'
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "older chart (no fence-capable image): today's pause, VALUES untouched, no 03" \
  '[[ $rc == 3 ]] && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]] && ! grep -q "^03" "$W/calls.log" && grep -q -- "--stop-legacy-workers" <<<"$o"'
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
o="$(STUB_FAW=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 --stop-legacy-workers </dev/null)"; rc=$?
expect "fence-capable chart with --stop-legacy-workers: the explicit flag wins (all scaled to zero, no fence-aware)" \
  '[[ $rc == 0 ]] && ! grep -q "faw=1" "$W/calls.log" && python3 -c "import sys,yaml; c=yaml.safe_load(open(sys.argv[1]))[\"sessions-pipeline\"][\"worker\"][\"components\"]; assert all(c[k][\"replicas\"] == 0 for k in (\"hoopdb-indexer\",\"referee\",\"bob-costas\"))" "$T/values.yaml"'

# The pins in update.sh are the files at its pinned commit (needs that commit in
# the checkout: CI fetches all history; a shallow clone skips this).
PC="$(sed -nE 's/^KIT_COMMIT="([0-9a-f]{40})"$/\1/p' "$KIT/update.sh")"
if git -C "$REPO" cat-file -e "$PC^{commit}" 2>/dev/null; then
  bad=""
  while read -r want path; do
    have="$(git -C "$REPO" show "$PC:scripts/selfhost/recipes/eks-rds-okta/$path" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)"
    [[ "$have" == "$want" ]] || bad="$bad $path"
  done < <(sed -n "/^kit_pins() { cat <<'PINS'$/,/^PINS$/p" "$KIT/update.sh" | sed '1d;$d')
  expect "every pin in update.sh is the SHA-256 of that file at commit ${PC:0:12}" '[[ -z "$bad" ]]'
  [[ -z "$bad" ]] || echo "   differ:$bad"
else echo "SKIP  pinned commit ${PC:0:12} not in this checkout (shallow clone): pins not compared"; fi

echo; echo "update tests: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
