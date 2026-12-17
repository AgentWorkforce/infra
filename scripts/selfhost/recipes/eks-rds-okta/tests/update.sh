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
  TARGET_VERSION UPGRADE_REPAIR_ROLES UPDATE_ALLOW_STALE_PINS UPDATE_RELEASE_DOWNLOAD UPDATE_PINS_RAW UPDATE_ACCEPT_CHECK UPGRADE_CONFIRM ERASE_CONFIRM UPDATE_KIT_RAW UPDATE_KIT_COMMIT \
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
  "show values "*) echo "$a" >> "$W/show-values.log"; [[ -z "${STUB_FAW:-}" ]] && printf 'global:\n  operatorSessionErase:\n    fenceCapableWorkerDigests: []\n' \
    || printf 'global:\n  operatorSessionErase:\n    fenceCapableWorkerDigests:\n      - ghcr.io/example/worker@sha256:%s\n' "$(printf '0%.0s' {1..64})" ;;
  # the pulled chart's values.yaml carries the same list as show values
  "pull "*) d="${a#*--untardir }"; d="${d%% *}"; mkdir -p "$d/agent-relay"
    [[ -z "${STUB_FAW:-}" ]] || printf 'global:\n  # fenceCapableWorkerDigests: [example.org/not-this@sha256:%s]\n  operatorSessionErase:\n    fenceCapableWorkerDigests:\n      - ghcr.io/example/worker@sha256:%s  # the qualified image\n' "$(printf '9%.0s' {1..64})" "$(printf '0%.0s' {1..64})" > "$d/agent-relay/values.yaml" ;;
  # the rendered ingest edge and referee images: the listed one, or STUB_RENDER_IMAGE (a mirror)
  "template "*) echo "$a" >> "$W/template.log"; [[ -z "${STUB_RENDER_FAIL:-}" ]] || { echo "Error: render failed" >&2; exit 1; }
    i="${STUB_RENDER_IMAGE:-ghcr.io/example/worker@sha256:$(printf '0%.0s' {1..64})}"
    printf -- '---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: agent-relay-ingest-edge\n  labels:\n    app.kubernetes.io/component: ingest-edge\nspec:\n  template:\n    spec:\n      containers:\n        - name: c\n          image: "%s"\n---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: agent-relay-session-status-worker\n  labels:\n    app.kubernetes.io/component: session-status-worker\nspec:\n  template:\n    spec:\n      containers:\n        - name: c\n          image: %s\n' "$i" "$i" ;;
  *) exit 0 ;;
esac
X
# kubectl get pods: the release's running pods, on the stub release's digests unless
# STUB_POD_CTL=<digest> (relay-control's pinned image), STUB_POD_CTL_ID=<digest> (its runtime
# imageID, e.g. a platform/config digest), STUB_POD_INIT=<digest> (its init container) or STUB_PODS_FAIL=1.
cat > "$T/bin/kubectl" <<'X'
#!/usr/bin/env bash
case "$*" in
  *"config get-contexts -o name"*) echo other; echo stub ;;
  *" get pods "*"-o json"*)
    [[ -z "${STUB_PODS_FAIL:-}" ]] || { echo "error: the server has asked for the client to provide credentials" >&2; exit 1; }
    c="${STUB_POD_CTL:-$DCTL}"; cid="${STUB_POD_CTL_ID:-$c}"; ini="${STUB_POD_INIT:-$c}"
    E="123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-control"; e="sha256:$(printf 'e%.0s' {1..64})"; a="sha256:$(printf 'a%.0s' {1..64})"
    cat <<J
{"items":[
 {"metadata":{"name":"relay-control-7d9"},
  "spec":{"containers":[{"name":"relay-control","image":"$E@$c"}],"initContainers":[{"name":"migrate","image":"$E@$ini"}]},
  "status":{"phase":"Running","containerStatuses":[{"name":"relay-control","image":"$E@$c","imageID":"$E@$cid"}],
            "initContainerStatuses":[{"name":"migrate","image":"$E@$ini","imageID":"$E@$ini"}]}},
 {"metadata":{"name":"relay-webapp-5c1"},"status":{"phase":"Running","containerStatuses":[
   {"name":"relay-webapp","image":"ghcr.io/agentworkforce/relay-webapp@$DWEB","imageID":"docker-pullable://ghcr.io/agentworkforce/relay-webapp@$DWEB"},
   {"name":"otel","image":"otel/opentelemetry-collector:0.1","imageID":"otel@$e"}]}},
 {"metadata":{"name":"relay-control-old"},"status":{"phase":"Succeeded","containerStatuses":[{"name":"relay-control","image":"ghcr.io/agentworkforce/relay-control@$a","imageID":"x@$a"}]}}]}
J
    ;;
  # the release's Deployments and StatefulSets: relay-control and relay-webapp on the digests 09
  # last applied ($W/deploy-ctl, $W/deploy-web; the release's when unset), and a database server
  # StatefulSet on an old postgres digest (never compared)
  *" get deployments,statefulsets "*"-o json"*)
    [[ -z "${STUB_DEPLOY_FAIL:-}" ]] || { echo "error: forbidden" >&2; exit 1; }
    c="$(cat "$W/deploy-ctl" 2>/dev/null || echo "$DCTL")"; w="$(cat "$W/deploy-web" 2>/dev/null || echo "$DWEB")"
    cat <<J
{"items":[
 {"kind":"Deployment","metadata":{"name":"relay-control"},"spec":{"template":{"spec":{
   "containers":[{"name":"api","image":"ghcr.io/agentworkforce/relay-control@$c"},{"name":"otel","image":"otel/opentelemetry-collector:0.1"}],
   "initContainers":[{"name":"migrate","image":"ghcr.io/agentworkforce/relay-control@$c"}]}}}},
 {"kind":"Deployment","metadata":{"name":"relay-webapp"},"spec":{"template":{"spec":{"containers":[{"name":"web","image":"ghcr.io/agentworkforce/relay-webapp@$w"}]}}}},
 {"kind":"StatefulSet","metadata":{"name":"sessions-db"},"spec":{"template":{"spec":{"containers":[{"name":"postgres","image":"ghcr.io/cloudnative-pg/postgresql@$DPGOLD"}]}}}}]}
J
    ;;
  *) exit 0 ;;
esac
X
cat > "$T/bin/aws" <<'X'
#!/usr/bin/env bash
a="$*"; echo "aws $a" >> "$W/aws.log"
role="${a#*--role-name }"; role="${role%% *}"
pol="${a#*--policy-name }"; pol="${pol%% *}"
arg() { local p=""; for w in "$@"; do [[ "$p" == "$K" ]] && { printf '%s' "$w"; return; }; p="$w"; done; }
# STUB_IAM=store: a real-ish IAM kept in $W/iam (roles and inline policies), for --create-eraser-role
if [[ "${STUB_IAM:-}" == store && "$a" == iam\ * ]]; then
  mkdir -p "$W/iam"
  case "$a" in
    "iam get-role "*)
      if [[ -f "$W/iam/role-$role" ]]; then
        jq -c --arg n "$role" --arg p "$(cat "$W/iam/path-$role" 2>/dev/null || echo /)" --arg t "$(cat "$W/iam/tag-$role" 2>/dev/null)" \
          '{Role: {RoleName: $n, Arn: ("arn:aws:iam::111122223333:role" + $p + $n), AssumeRolePolicyDocument: ., Tags: (if $t == "" then [] else [{Key: "agent-relay-install", Value: $t}] end)}}' "$W/iam/role-$role"
      elif [[ "$role" == agent-relay-ingest ]]; then echo '{"Role":{"RoleName":"agent-relay-ingest","Arn":"arn:aws:iam::111122223333:role/agent-relay-ingest","AssumeRolePolicyDocument":{}}}'
      else echo "An error occurred (NoSuchEntity) when calling the GetRole operation" >&2; exit 254; fi ;;
    "iam create-role "*) K=--assume-role-policy-document; arg "$@" > "$W/iam/role-$role"
      K=--path; arg "$@" > "$W/iam/path-$role"
      t="${a#*Key=agent-relay-install,Value=}"; t="${t%% *}"; printf '%s' "$t" > "$W/iam/tag-$role"
      printf '{"Role":{"Arn":"arn:aws:iam::111122223333:role%s%s"}}\n' "$(cat "$W/iam/path-$role")" "$role" ;;
    "iam tag-role "*) t="${a#*Key=agent-relay-install,Value=}"; t="${t%% *}"; printf '%s' "$t" > "$W/iam/tag-$role" ;;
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
echo "${UPGRADE_REPAIR_ROLES:-unset}" > "$W/09.repair"
[[ "${STUB_09_RC:-0}" == 1 ]] && exit 1
# STUB_09_RC=9: fails with Helm history unreadable afterwards (whether it applied is unknown)
[[ "${STUB_09_RC:-0}" == 9 ]] && { : > "$W/rel"; exit 9; }
e="$(dirname "$0")/env.sh"
# edited through the env.sh link in place, as the real 09 does (python open/write)
python3 -c 'import re,sys; p,v=sys.argv[1:3]; s=open(p).read(); s=re.sub(r"(?m)^export RELEASE_VERSION=.*$", "export RELEASE_VERSION=%r" % v, s); s=re.sub(r"(?m)^export CHART_VERSION=.*$", "export CHART_VERSION=%r" % "0.7.130", s); open(p,"w").write(s)' "$e" "$1"
r="$(tail -n1 "$W/rel" | cut -d' ' -f1)"; echo "$((r + 1)) deployed 0.7.130" >> "$W/rel"
m=enforce; [[ "$*" == *"--capture-policy report"* ]] && m=report
jq --arg m "$m" '.["sessions-pipeline"].ingestEdge.capturePolicyUploads = $m | .["relay-control"].capturePolicyUploads = $m' "$W/uservals.json" > "$W/u.tmp" && mv "$W/u.tmp" "$W/uservals.json"
# the Deployments now run what VALUES pins (03 sets the release's digest on an unquoted GHCR
# relay-control pin itself), else the release's digests
python3 - "$VALUES" "$W" <<'PY'
import os, re, sys, yaml
text = open(sys.argv[1]).read(); v = yaml.safe_load(text) or {}
def pin(k):
    i = ((v.get(k) or {}).get("image") or {})
    return i.get("digest") if isinstance(i, dict) else None
ctl = pin("relay-control")
if re.search(r"(?m)^\s*repository: ghcr\.io/agentworkforce/relay-control\s*$", text): ctl = None
open(sys.argv[2] + "/deploy-ctl", "w").write(ctl or os.environ["DCTL"])
open(sys.argv[2] + "/deploy-web", "w").write(pin("relay-webapp") or os.environ["DWEB"])
PY
# the real 09's last line when 03 and 07 pass (it checks the chart, not the pins VALUES keeps)
[[ "${STUB_09_RC:-0}" == 0 ]] && echo "    RESULT: PASS. $RELEASE runs $1 (chart 0.7.130, revision $((r + 1))) and 07 passed. Evidence: stub"
exit "${STUB_09_RC:-0}"
X
cat > "$RK/08-session-erase.sh" <<'X'
. "$(dirname "$0")/env.sh"
WT_FUNCTION=stub   # with ERASE_FENCE_AWARE_WORKERS below: the markers of a fence-aware 08
WT_FINAL=1         # its worker-transition inputs are final
on() { grep -qx "$1" "$W/erase" 2>/dev/null; }
case "$1" in
  --print-iam-policy)
    echo "08 --print-iam-policy role=${ERASE_AWS_ROLE_ARN:-}${ERASE_KMS_STRICT:+ strict=$ERASE_KMS_STRICT}" >> "$W/calls.log"
    # STUB_08_KMS: cmk (KMS notes on stderr, JSON on stdout) | unknown (strict: refuse; else notes)
    case "${STUB_08_KMS:-}" in
      cmk) echo "NOTE bucket bkt default encryption is SSE-KMS with customer managed key arn:aws:kms:us-west-2:111122223333:key/k1 (key ARN): the eraser permissions include UseSessionBucketKmsKey" >&2 ;;
      unknown) if [[ "${ERASE_KMS_STRICT:-}" == 1 ]]; then echo "the KMS statement of the eraser could not be decided: stub. Refusing to print a policy (ERASE_KMS_STRICT=1)" >&2; exit 1; fi
               echo "NOTE the KMS statement could not be decided: stub. The policy above has none." >&2 ;;
    esac
    e="${ERASE_AWS_ROLE_ARN:-arn:aws:iam::111122223333:role/<eraser role>}"
    # fence-aware workers (ERASE_FENCE_AWARE_WORKERS=1): summary sentinel writes and the bucket settings reads
    faw=""; [[ "${ERASE_FENCE_AWARE_WORKERS:-}" == 1 ]] && faw=',{"Effect":"Allow","Action":"s3:PutObject","Resource":"arn:aws:s3:::bkt/sessions/*/summary/*.json.enc"},{"Effect":"Allow","Action":["s3:GetBucketVersioning","s3:GetLifecycleConfiguration","s3:GetEncryptionConfiguration"],"Resource":"arn:aws:s3:::bkt"}'
    printf '{"eraserRolePermissions":{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"s3:ListBucketVersions","Resource":"arn:aws:s3:::bkt"},{"Effect":"Allow","Action":"s3:DeleteObjectVersion","Resource":"arn:aws:s3:::bkt/sessions/*"},{"Effect":"Allow","Action":"es:ESHttpPost","Resource":"arn:aws:es:us-west-2:111122223333:domain/search-test/relayhistory-*/_delete_by_query"}%s]},"eraserRoleTrust":{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"%s"},"Action":["sts:AssumeRole","sts:TagSession"]}]},"ingestRoleStatement":{"Effect":"Allow","Action":"sts:AssumeRole","Resource":"%s"}}\n' "$faw" "$IR" "$e" ;;
  --check)
    echo "08 --check" >> "$W/calls.log"
    [[ -n "${STUB_CHECK_FAIL:-}" ]] && { echo "    FAIL  the ingest API and the Control handoff disagree"; exit 1; }
    echo "==> Next stage"
    if ! on fence; then echo "    next: bash 08-session-erase.sh --stage fence"
      [[ -e "$W/legacy" ]] && { echo "    TODO  legacy worker Deployments active: $(cat "$W/legacy")"; echo "          fix: set sessions-pipeline.worker.components.<name>.replicas: 0"
        ! grep -qw session-brief "$W/legacy" || echo "    TODO  session-brief is not verified to run beside the erase. Missing: agent-relay-session-brief does not carry SESSION_ERASE_FENCE_ENFORCED=1"; }
    elif ! on bytes; then echo "    next: bash 08-session-erase.sh --stage bytes"
    elif ! on api; then echo "    next: bash 08-session-erase.sh --stage api"
    else echo "    PASS  all three stages are on"; fi
    echo "    RESULT: READY WITH 1 TODO"; exit 0 ;;
  --stage)
    echo "08 --stage $2 role=${ERASE_AWS_ROLE_ARN:-}${ERASE_FENCE_AWARE_WORKERS:+ faw=$ERASE_FENCE_AWARE_WORKERS}${ERASE_RECEIPT_READERS_CONFIRMED:+ readers=$ERASE_RECEIPT_READERS_CONFIRMED}" >> "$W/calls.log"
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
  RELEASE_SCRIPTS_URL=https://raw.test/vendor UPDATE_RELEASE_DOWNLOAD=https://raw.test/releases UPDATE_PINS_RAW=https://raw.test/pins
# The target release's images (release-manifest.json) and the pins 03 rewrites (pins.json).
DCTL="sha256:$(printf 'c%.0s' {1..64})"; DWEB="sha256:$(printf 'b%.0s' {1..64})"; DOLD="sha256:$(printf '1%.0s' {1..64})"
DPG="sha256:$(printf '2%.0s' {1..64})"; DPGOLD="sha256:$(printf '3%.0s' {1..64})"   # the release's postgres, an older one
export DCTL DWEB DOLD DPG DPGOLD
mkdir -p "$T/raw/releases/agent-relay-2026.12.6" "$T/raw/pins/agent-relay-2026.12.6/releases/agent-relay-2026.12.6"
printf '{"version":"2026.12.6","images":[{"name":"relay-control","ref":"ghcr.io/agentworkforce/relay-control@%s"},{"name":"relay-webapp","ref":"ghcr.io/agentworkforce/relay-webapp@%s"},{"name":"sessions-migration-postgresql","ref":"ghcr.io/cloudnative-pg/postgresql@%s"}]}\n' "$DCTL" "$DWEB" "$DPG" \
  > "$T/raw/releases/agent-relay-2026.12.6/release-manifest.json"
printf '{"pins":{"relay-control":{"repository":"ghcr.io/agentworkforce/relay-control","digest":"%s"}}}\n' "$DCTL" \
  > "$T/raw/pins/agent-relay-2026.12.6/releases/agent-relay-2026.12.6/pins.json"
# C2: a pinned kit whose 08 predates fence-aware workers (no ERASE_FENCE_AWARE_WORKERS, no WT_FUNCTION)
C2=89abcdef0123456789abcdef0123456789abcdef; RK2="$T/raw/AgentWorkforce/infra/$C2/scripts/selfhost/recipes/eks-rds-okta"
mkdir -p "$(dirname "$RK2")"; cp -R "$RK" "$RK2"
sed 's/^WT_FUNCTION=stub.*/: an older 08/; s/ERASE_FENCE_AWARE_WORKERS/ERASE_OLD_KNOB/g' "$RK/08-session-erase.sh" > "$RK2/08-session-erase.sh"
( cd "$RK2" && for f in lib.sh redact.py vendor/SHA256SUMS 02-opensearch-roles.sh 03-install.sh 07-verify.sh 08-session-erase.sh 09-upgrade.sh; do
    printf '%s  %s\n' "$( (sha256sum "$f" 2>/dev/null || shasum -a 256 "$f") | cut -d' ' -f1)" "$f"; done ) > "$T/sums2"
# C3: a pinned kit whose fence-aware 08 still has provisional worker-transition inputs (WT_FINAL=0)
C3=fedcba9876543210fedcba9876543210fedcba98; RK3="$T/raw/AgentWorkforce/infra/$C3/scripts/selfhost/recipes/eks-rds-okta"
mkdir -p "$(dirname "$RK3")"; cp -R "$RK" "$RK3"
sed 's/^WT_FINAL=1 .*/WT_FINAL=0/' "$RK/08-session-erase.sh" > "$RK3/08-session-erase.sh"
( cd "$RK3" && for f in lib.sh redact.py vendor/SHA256SUMS 02-opensearch-roles.sh 03-install.sh 07-verify.sh 08-session-erase.sh 09-upgrade.sh; do
    printf '%s  %s\n' "$( (sha256sum "$f" 2>/dev/null || shasum -a 256 "$f") | cut -d' ' -f1)" "$f"; done ) > "$T/sums3"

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
  'grep -q "Automatically upload new" <<<"$o" && grep -q "Reinstall the desktop app" <<<"$o" && grep -q "RESULT: PASS. agent-relay runs 2026.12.6; session" <<<"$o"'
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
for k in cmk unknown; do
  reset
  o="$(STUB_08_KMS=$k RDS_SNAPSHOT_ID=snap-before run 2026.12.6 </dev/null)"; rc=$?
  expect "no ARN, 08 KMS notes on stderr ($k): the saved policy is only 08's JSON, the notes are shown to the operator" \
    '[[ $rc == 3 ]] && jq -e .eraserRolePermissions "$SK/eraser-iam-policy.json" >/dev/null && ! grep -q NOTE "$SK/eraser-iam-policy.json" && grep -q "08 notes for the AWS admin" <<<"$o" && grep -q "NOTE .*\(UseSessionBucketKmsKey\|could not be decided\)" <<<"$o"'
done
reset
o="$(RDS_SNAPSHOT_ID=snap-before run 2026.12.6 </dev/null)"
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
# OpenSearch roles for the target (2026.12.x added indices:admin/analyze): update.sh asks 09 to
# repair drift (UPGRADE_REPAIR_ROLES=yes: after its questions, additive, indexer/reader only;
# tests/upgrade.sh); update.sh itself never runs 02 before 09.
reset
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "09 runs with UPGRADE_REPAIR_ROLES=yes, and no 02 call comes before it" '[[ $rc == 0 && "$(cat "$W/09.repair")" == yes && "$(calls)" == "09 "* ]]'
reset
o="$(UPGRADE_REPAIR_ROLES=no ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "UPGRADE_REPAIR_ROLES=no reaches 09 (its stop-and-explain)" '[[ "$(cat "$W/09.repair")" == no ]]'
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

# verify: the running pods must run the release's digests --------------------------------------
reset
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "verify: pods on the release digests (a mirror keeps the digest; other images and finished pods ignored): PASS" \
  '[[ $rc == 0 ]] && grep -q "every running pod of agent-relay that runs a 2026.12.6 image runs 2026.12.6.s digest" <<<"$o" && grep -q "RESULT: PASS. agent-relay runs 2026.12.6; session" <<<"$o"'
reset
o="$(STUB_POD_CTL=$DOLD ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "verify: a running pod on another digest fails verify (exit 1), names the pod, resume at verify" \
  '[[ $rc == 1 ]] && grep -q "FAIL  relay-control-7d9/relay-control runs relay-control@111111111111, not cccccccccccc" <<<"$o" && grep -q "running pods are not on 2026.12.6.s image digests" <<<"$o" && grep -q -- "--from verify" <<<"$o" && ! grep -q "RESULT: PASS. agent-relay runs 2026.12.6; session" <<<"$o"'
reset
o="$(STUB_PODS_FAIL=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "verify: pods that can't be listed fail verify (never a silent pass)" '[[ $rc == 1 ]] && grep -q "can.t list the release.s pods" <<<"$o"'
o="$(STUB_POD_CTL=$DOLD ERASER_ROLE_ARN=$ER run 2026.12.6 --from verify </dev/null)"; rc=$?
expect "verify: --from verify checks the digests again" '[[ $rc == 1 ]] && grep -q "FAIL  relay-control-7d9" <<<"$o"'
o="$(STUB_POD_CTL_ID=sha256:$(printf 'd%.0s' {1..64}) ERASER_ROLE_ARN=$ER run 2026.12.6 --from verify </dev/null)"; rc=$?
expect "verify: a runtime imageID that is the platform/config digest passes when the pod spec pins the release digest" '[[ $rc == 0 ]] && grep -q "every running pod" <<<"$o"'
o="$(STUB_POD_INIT=$DOLD ERASER_ROLE_ARN=$ER run 2026.12.6 --from verify </dev/null)"; rc=$?
expect "verify: an init container on an old release image fails verify" '[[ $rc == 1 ]] && grep -q "FAIL  relay-control-7d9/migrate runs relay-control@111111111111" <<<"$o"'
printf '%s\nrelay-control:\n  image:\n    repository: 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-control\n    digest: %s\n' "$VALUES0" "$DOLD" > "$T/values.yaml"
o="$(UPDATE_ALLOW_STALE_PINS=yes STUB_POD_CTL=$DOLD STUB_POD_INIT=$DOLD ERASER_ROLE_ARN=$ER run 2026.12.6 --from verify </dev/null)"; rc=$?
expect "verify: with UPDATE_ALLOW_STALE_PINS=yes a digest VALUES keeps is not a failure and not a pass (exit 4; resume too)" '[[ $rc == 4 ]] && grep -q "kept: UPDATE_ALLOW_STALE_PINS=yes" <<<"$o" && ! grep -q "FAIL  relay-control" <<<"$o"'
o="$(STUB_POD_CTL=$DOLD ERASER_ROLE_ARN=$ER run 2026.12.6 --from verify </dev/null)"; rc=$?
expect "verify: without UPDATE_ALLOW_STALE_PINS the same pod fails" '[[ $rc == 1 ]]'
printf '%s\n' "$VALUES0" > "$T/values.yaml"

# stale image pins in VALUES, before 09 --------------------------------------------------------
STALE_VALUES="$VALUES0
relay-control:
  image:
    # mirrored: 03's release-pin rewrite does not touch it
    repository: 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-control
    digest: $DOLD
relay-webapp:
  image: { repository: ghcr.io/agentworkforce/relay-webapp, digest: \"$DWEB\" }
# old: ghcr.io/agentworkforce/relay-webapp@$DOLD (a comment, ignored)"
reset; printf '%s\n' "$STALE_VALUES" > "$T/values.yaml"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "stale pins: a mirrored relay-control pin older than the release stops before 09 (exit 1), line named; nothing else listed" \
  '[[ $rc == 1 && "$(calls)" != *"09 "* ]] && grep -q "VALUES line 10 pins 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-control@111111111111, but 2026.12.6 ships cccccccccccc" <<<"$o" && [[ "$(grep -c "VALUES line" <<<"$o")" == 1 ]] && grep -q "UPDATE_ALLOW_STALE_PINS=yes" <<<"$o" && grep -q -- "--from upgrade" <<<"$o"'
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 --dry-run </dev/null)"; rc=$?
expect "stale pins, --dry-run: reported, not stopped" '[[ $rc == 0 ]] && grep -q "WOULD stop here (stale image pins)" <<<"$o"'
o="$(UPDATE_ALLOW_STALE_PINS=yes ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "stale pins, UPDATE_ALLOW_STALE_PINS=yes: warned, 09 runs" '[[ "$(calls)" == "09 "* ]] && grep -q "keeping the pins above" <<<"$o"'
reset; printf '%s\nrelay-control:\n  image:\n    repository: ghcr.io/agentworkforce/relay-control\n    digest: %s\n' "$VALUES0" "$DOLD" > "$T/values.yaml"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "stale pins: an old GHCR pin that 03 rewrites (pins.json) is reported, not a stop" '[[ "$(calls)" == "09 "* ]] && grep -q "03 sets 2026.12.6.s cccccccccccc there itself" <<<"$o"'
reset; printf '%s\nx:\n  image: 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-webapp:v1@%s\n' "$VALUES0" "$DOLD" > "$T/values.yaml"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "stale pins: an image string (repo:tag@digest) is compared too" '[[ $rc == 1 ]] && grep -q "VALUES line 7 pins 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-webapp:v1@111111111111" <<<"$o"'
reset; printf '%s\nrelay-control:\n  image:\n    repository: "ghcr.io/agentworkforce/relay-control"\n    digest: %s\n' "$VALUES0" "$DOLD" > "$T/values.yaml"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "stale pins: a QUOTED GHCR repository is not rewritten by 03, so its old pin stops" '[[ $rc == 1 && "$(calls)" != *"09 "* ]] && grep -q "VALUES line 9 pins ghcr.io/agentworkforce/relay-control@111111111111" <<<"$o"'
reset; printf '%s\nrelay-control:\n  image:\n    digest: %s\n    # mirrored\n\n    pullPolicy: IfNotPresent\n    repository: 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-control\n' "$VALUES0" "$DOLD" > "$T/values.yaml"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "stale pins: digest before repository, comments and blank lines between, is still found" '[[ $rc == 1 ]] && grep -q "VALUES line 8 pins 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-control@111111111111" <<<"$o"'
reset; printf '%s\nimages:\n  - repository: 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-webapp\n    tag: x\n  - repository: other.example/relay-control\n    digest: %s\n' "$VALUES0" "$DOLD" > "$T/values.yaml"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "stale pins: a digest in the NEXT list item is not attributed to this one" '[[ $rc == 1 ]] && grep -q "other.example/relay-control@111111111111" <<<"$o" && ! grep -q "relay-webapp@" <<<"$o"'
reset
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "stale pins: VALUES with no image pins passes the check" '[[ $rc == 0 ]] && grep -q "VALUES pins no image older than 2026.12.6.s" <<<"$o"'

# pins KEPT on an older release (UPDATE_ALLOW_STALE_PINS=yes): never a PASS; the re-apply path; --fix-pins --
# VALUES as an install had it: a mirrored relay-control and a GHCR relay-webapp (not in pins.json,
# so 03 leaves it) on an older release's digest, an older postgres pin, and a comment naming an old digest.
KEPTV="$VALUES0
relay-control:
  image:
    repository: 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-control
    digest: $DOLD
relay-webapp:
  image: { repository: ghcr.io/agentworkforce/relay-webapp, digest: \"$DOLD\" }
sessions-db:
  image: ghcr.io/cloudnative-pg/postgresql@$DPGOLD
# old: ghcr.io/agentworkforce/relay-webapp@$DOLD (a comment, ignored)"
FIXEDV="$(sed "9s/$DOLD/$DCTL/;11s/$DOLD/$DWEB/" <<<"$KEPTV")"
reset; printf '%s\n' "$KEPTV" > "$T/values.yaml"
o="$(UPDATE_ALLOW_STALE_PINS=yes STUB_POD_CTL=$DOLD STUB_POD_INIT=$DOLD ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "kept pins: the run ends exit 4 (not 0, not a failure), never an unqualified RESULT: PASS" \
  '[[ $rc == 4 ]] && grep -q "RESULT: NOT A PASS: KEPT OLD IMAGES" <<<"$o" && ! grep -q "RESULT: PASS. agent-relay runs 2026.12.6; session" <<<"$o" && grep -q "do not have 2026.12.6.s features" <<<"$o"'
expect "kept pins: verify and the summary never say the pods are on the release's digests; they list the KEPT workloads" \
  '! grep -q "pods on 2026.12.6.s digests" <<<"$o" && ! grep -q "PASS  every running pod" <<<"$o" && grep -qF "verify          07 passed; 2 workload(s) KEPT on older images (UPDATE_ALLOW_STALE_PINS=yes): relay-control-7d9/relay-control (relay-control@111111111111); relay-control-7d9/migrate (relay-control@111111111111)" <<<"$o"'
expect "kept pins: the upgrade summary line says the workloads are KEPT on older images" \
  'grep -qF "upgraded to 2026.12.6 (chart 0.7.130); 3 workload(s) KEPT on older images (UPDATE_ALLOW_STALE_PINS=yes)" <<<"$o"'
expect "kept pins: NEXT names the exact command that moves them (--fix-pins) and dropping UPDATE_ALLOW_STALE_PINS" \
  'grep -q "^NEXT: set 2026.12.6.s digests in VALUES and drop UPDATE_ALLOW_STALE_PINS=yes" <<<"$o" && grep -qE "^      bash update.sh 2026.12.6 --fix-pins$" <<<"$o"'
: > "$W/calls.log"
o="$(UPDATE_ALLOW_STALE_PINS=yes STUB_POD_CTL=$DOLD STUB_POD_INIT=$DOLD ERASER_ROLE_ARN=$ER run 2026.12.6 </dev/null)"; rc=$?
expect "kept pins, rerun with UPDATE_ALLOW_STALE_PINS=yes still set: the upgrade stays skipped, LOUDLY, and the run is not a PASS" \
  '[[ $rc == 4 ]] && ! grep -q "^09" "$W/calls.log" && grep -q "WARN  !!! 3 workload(s) of agent-relay run images OLDER than 2026.12.6.s, kept by UPDATE_ALLOW_STALE_PINS=yes" <<<"$o" && grep -q "Deployment/relay-webapp/web relay-webapp@111111111111 (VALUES pins it)" <<<"$o" && grep -qF "skipped: chart on 2026.12.6, but 3 workload(s) KEPT on older images (UPDATE_ALLOW_STALE_PINS=yes)" <<<"$o" && ! grep -q "postgresql" <<<"$o"'
cp "$T/values.yaml" "$T/values-before"
o="$(UPDATE_ALLOW_STALE_PINS=yes STUB_POD_CTL=$DOLD STUB_POD_INIT=$DOLD ERASER_ROLE_ARN=$ER run 2026.12.6 --fix-pins --dry-run </dev/null)"; rc=$?
expect "--fix-pins --dry-run: prints each digest it would set, the mirror warning; changes nothing, runs nothing" \
  '[[ $rc == 0 ]] && grep -q "WOULD set VALUES line 9: relay-control@111111111111 -> cccccccccccc (--fix-pins)" <<<"$o" && grep -q "WOULD set VALUES line 11: relay-webapp@111111111111 -> bbbbbbbbbbbb (--fix-pins)" <<<"$o" && grep -q "123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-control is a mirror" <<<"$o" && cmp -s "$T/values.yaml" "$T/values-before" && ! ls "$SD"/values.yaml.before-fix-pins* >/dev/null 2>&1 && ! grep -q "^09" "$W/calls.log" && grep -q "would run (re-apply 2026.12.6" <<<"$o"'
: > "$W/calls.log"
o="$(UPDATE_ALLOW_STALE_PINS=yes ERASER_ROLE_ARN=$ER run 2026.12.6 --fix-pins </dev/null)"; rc=$?
expect "--fix-pins: rewrites exactly the stale release digests (mirror repository kept; postgres and the comment untouched)" \
  '[[ "$(cat "$T/values.yaml")" == "$FIXEDV" ]]'
expect "--fix-pins: VALUES backed up under the state folder first, warns the mirror must hold the new digest" \
  'cmp -s "$SD/values.yaml.before-fix-pins" "$T/values-before" && grep -q "The mirror must hold $DCTL" <<<"$o" && grep -q "VALUES: 2 stale digest(s) set to 2026.12.6.s (--fix-pins" <<<"$o"'
expect "--fix-pins with UPDATE_ALLOW_STALE_PINS=yes still set: the upgrade re-applies 2026.12.6 (09 at the same release), then PASS" \
  '[[ $rc == 0 ]] && [[ "$(grep -c "^09 2026.12.6" "$W/calls.log")" == 1 ]] && grep -q "re-applied 2026.12.6 (chart 0.7.130): 3 workload(s) moved to 2026.12.6.s images" <<<"$o" && grep -q "RESULT: PASS. agent-relay runs 2026.12.6; session" <<<"$o"'
# the field case: the chart is already the target's, the Deployments run the older release's
# images, and VALUES has since been fixed by hand (UPDATE_ALLOW_STALE_PINS dropped)
reset; printf '%s\n' "$KEPTV" > "$T/values.yaml"
UPDATE_ALLOW_STALE_PINS=yes STUB_POD_CTL=$DOLD STUB_POD_INIT=$DOLD ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null >/dev/null
printf '%s\n' "$FIXEDV" > "$T/values.yaml"; : > "$W/calls.log"
o="$(ERASER_ROLE_ARN=$ER run 2026.12.6 </dev/null)"; rc=$?
expect "re-apply: Helm on the target chart but Deployments on older release images and VALUES fixed: 09 reruns at the same release" \
  '[[ $rc == 0 ]] && [[ "$(calls)" == "09 2026.12.6 --enforce-capture-policy RDS=|"* ]] && grep -q "Helm runs 2026.12.6.s chart (0.7.130), but 3 workload(s) run images older than 2026.12.6 ships" <<<"$o" && grep -q "Re-applying 2026.12.6: 09 at the same release" <<<"$o" && grep -q "pods on 2026.12.6.s digests" <<<"$o" && grep -q "RESULT: PASS. agent-relay runs 2026.12.6; session" <<<"$o"'
: > "$W/calls.log"
o="$(ERASER_ROLE_ARN=$ER run 2026.12.6 </dev/null)"; rc=$?
expect "re-apply done: the next run skips the upgrade again (the postgres StatefulSet's older digest never counts)" \
  '[[ $rc == 0 ]] && ! grep -q "^09" "$W/calls.log" && grep -q "skipped (already on 2026.12.6)" <<<"$o"'
reset; printf '%s\n' "$KEPTV" > "$T/values.yaml"
UPDATE_ALLOW_STALE_PINS=yes STUB_POD_CTL=$DOLD STUB_POD_INIT=$DOLD ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null >/dev/null
: > "$W/calls.log"
o="$(ERASER_ROLE_ARN=$ER run 2026.12.6 </dev/null)"; rc=$?
expect "UPDATE_ALLOW_STALE_PINS dropped but VALUES still pins the old digests: the upgrade step stops on them and offers --fix-pins" \
  '[[ $rc == 1 ]] && ! grep -q "^09" "$W/calls.log" && grep -q "VALUES line 9 pins" <<<"$o" && grep -q "Or rerun with --fix-pins" <<<"$o" && grep -q "STOPPED: VALUES pins images older than 2026.12.6.s (above); nothing changed. --fix-pins sets" <<<"$o"'
reset; printf '%s\n' "$KEPTV" > "$T/values.yaml"
UPDATE_ALLOW_STALE_PINS=yes STUB_POD_CTL=$DOLD STUB_POD_INIT=$DOLD ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null >/dev/null
printf '%s\n# previous relay-control: 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-control@%s\n' "$FIXEDV" "$DOLD" > "$T/values.yaml"; : > "$W/calls.log"
o="$(UPDATE_ALLOW_STALE_PINS=yes ERASER_ROLE_ARN=$ER run 2026.12.6 </dev/null)"; rc=$?
expect "UPDATE_ALLOW_STALE_PINS=yes but the pin fixed by hand (old digest left in a comment): not KEPT, 09 re-applies" \
  '[[ $rc == 0 ]] && [[ "$(grep -c "^09 2026.12.6" "$W/calls.log")" == 1 ]] && ! grep -q "KEPT" <<<"$o" && grep -q "RESULT: PASS. agent-relay runs 2026.12.6; session" <<<"$o"'
# --fix-pins never edits the fence qualification list, and 09 not finishing puts VALUES back
QV="$KEPTV
global:
  operatorSessionErase:
    fenceCapableWorkerDigests:
      - 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-control@$DOLD"
reset; printf '%s\n' "$QV" > "$T/values.yaml"; cp "$T/values.yaml" "$T/values-before"
o="$(STUB_09_RC=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 --fix-pins </dev/null)"; rc=$?
expect "--fix-pins, then 09 does not finish before Helm applies anything (declined/refused): VALUES restored byte for byte, says so" \
  '[[ $rc == 1 ]] && grep -q "^09 2026.12.6" "$W/calls.log" && cmp -s "$T/values.yaml" "$T/values-before" && grep -q "the --fix-pins change is undone (09 did not finish; Helm still at revision 7)" <<<"$o"'
expect "the fence qualification list is not a stale pin (2 lines reported, not 3)" '[[ "$(grep -c "WARN  VALUES line .* pins .*@111111111111, but" <<<"$o")" == 2 ]] && ! grep -q "VALUES line 18 " <<<"$o"'
o="$(ERASER_ROLE_ARN=$ER run 2026.12.6 --fix-pins </dev/null)"; rc=$?
expect "--fix-pins: the workload pins change, the fenceCapableWorkerDigests entry keeps its qualified digest" \
  '[[ $rc == 0 ]] && [[ "$(cat "$T/values.yaml")" == "$(sed "9s/$DOLD/$DCTL/;11s/$DOLD/$DWEB/" <<<"$QV")" ]]'
QV="${QV/fenceCapableWorkerDigests/fenceCapableBriefDigests}"
reset; printf '%s\n' "$QV" > "$T/values.yaml"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 --fix-pins </dev/null)"; rc=$?
expect "--fix-pins: the fenceCapableBriefDigests entry keeps its qualified digest too" \
  '[[ $rc == 0 ]] && [[ "$(cat "$T/values.yaml")" == "$(sed "9s/$DOLD/$DCTL/;11s/$DOLD/$DWEB/" <<<"$QV")" ]]'
reset; printf '%s\n' "$KEPTV" > "$T/values.yaml"
o="$(STUB_09_RC=7 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 --fix-pins </dev/null)"; rc=$?
expect "--fix-pins, then 09 fails AFTER Helm applied a revision: VALUES keeps the new digests (no old pins put back), the original is named for a rollback" \
  '[[ $rc == 1 ]] && [[ "$(cat "$T/values.yaml")" == "$FIXEDV" ]] && grep -q "Helm has a new revision since 09 started (8; was 7)" <<<"$o" && grep -qF "use $SD/values.yaml.before-fix-pins as VALUES" <<<"$o" && ! grep -q "change is undone" <<<"$o"'
reset; printf '%s\n' "$KEPTV" > "$T/values.yaml"
o="$(STUB_09_RC=9 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 --fix-pins </dev/null)"; rc=$?
expect "--fix-pins, then 09 fails and Helm history is unreadable: says it is unknown (not a new revision), VALUES kept, original named" \
  '[[ $rc == 1 ]] && [[ "$(cat "$T/values.yaml")" == "$FIXEDV" ]] && grep -q "Helm history can.t be read now, so whether 09 applied a revision is unknown" <<<"$o" && ! grep -q "Helm has a new revision" <<<"$o" && grep -qF "use $SD/values.yaml.before-fix-pins as VALUES" <<<"$o"'
# a trailing comment repeating the old digest: the pin is fixed, the comment is kept as it is
reset; printf '%s\nrelay-control:\n  image:\n    repository: 123456789012.dkr.ecr.us-west-2.amazonaws.com/agentworkforce/relay-control\n    digest: %s  # was %s before\n' "$VALUES0" "$DOLD" "$DOLD" > "$T/values.yaml"
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 --fix-pins </dev/null)"; rc=$?
expect "--fix-pins: a trailing comment that repeats the old digest does not block the fix and is kept" \
  '[[ $rc == 0 ]] && [[ "$(sed -n 9p "$T/values.yaml")" == "    digest: $DCTL  # was $DOLD before" ]]'
# 09 prints its own RESULT: PASS (chart and 07); with kept pins update.sh qualifies it right after
reset; printf '%s\n' "$KEPTV" > "$T/values.yaml"
o="$(UPDATE_ALLOW_STALE_PINS=yes STUB_POD_CTL=$DOLD STUB_POD_INIT=$DOLD ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "kept pins: 09's streamed RESULT: PASS is qualified right after it as NOT a pass for the images" \
  '[[ $rc == 4 ]] && p="$(grep -n "RESULT: PASS. agent-relay runs 2026.12.6 (chart" <<<"$o" | cut -d: -f1)" && q="$(grep -n "!!! 09.s RESULT above covers the chart and 07 only: it is NOT a pass for the images" <<<"$o" | cut -d: -f1)" && [[ -n "$p" && -n "$q" ]] && (( q > p )) && grep -q "a RESULT: PASS from 09 below covers the chart only" <<<"$o"'
reset
o="$(STUB_DEPLOY_FAIL=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "Deployments unreadable: said once, the upgrade is not looped, verify still compares the pods" \
  '[[ $rc == 0 ]] && [[ "$(grep -c "can.t list the release.s Deployments" <<<"$o")" == 1 ]] && [[ "$(grep -c "^09" "$W/calls.log")" == 1 ]] && grep -q "pods on 2026.12.6.s digests" <<<"$o"'

# the dated script --------------------------------------------------------------------------------
o="$(cd "$T" && "$B" "$SK/update.sh" --version 2>&1)"; rc=$?
expect "--version: the dated name, its date and the kit commit, no env.sh needed" '[[ $rc == 0 && "$(tail -n1 <<<"$o")" == "update-12-12-26.sh (2026-12-12), recipe kit ${C:0:12}" ]]'
expect "the start banner names the dated script and the kit commit" 'grep -q "^==> update-12-12-26.sh (2026-12-12), recipe kit ${C:0:12}$" <<<"$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 --dry-run </dev/null)"'
expect "UPDATE_SCRIPT_DATE is a real date in update.sh" 'd="$(sed -nE "s/^UPDATE_SCRIPT_DATE=\"([0-9]{4}-[0-9]{2}-[0-9]{2})\"$/\1/p" "$KIT/update.sh")"; python3 -c "import datetime,sys; datetime.date.fromisoformat(sys.argv[1])" "$d"'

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
reset
o="$(ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 RDS_ADMIN_SECRET_ARN='arn:aws:secretsmanager:us-west-2:111122223333:secret:rds!db-0a1b2c3d-4e5f-6789-abcd-ef0123456789-AbCdEf' run 2026.12.6 </dev/null)"; rc=$?
expect "an RDS-managed master secret (rds!db-...) is a valid secret ARN and reaches 09" '[[ $rc == 0 ]] && grep -qF "09 2026.12.6 --enforce-capture-policy RDS=arn:aws:secretsmanager:us-west-2:111122223333:secret:rds!db-0a1b2c3d-4e5f-6789-abcd-ef0123456789-AbCdEf" "$W/calls.log"'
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
rm -f "$SD/eraser-role.done"; : > "$W/aws.log"
o="$(STUB_08_KMS=unknown STUB_IAM=store run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role with the bucket's KMS key undecided: 08 runs strict and the step stops before any IAM write (an existing KMS grant is never dropped)" \
  '[[ $rc == 1 ]] && grep -q "08 --print-iam-policy role=$ERD strict=1" "$W/calls.log" && grep -q "could not be decided" <<<"$o" && grep -q "nothing changed in IAM" <<<"$o" && ! grep -qE "^aws iam (create-role|put-role-policy|update-assume-role-policy|tag-role)" "$W/aws.log"'
rm -f "$SD/eraser-role.done"
o="$(STUB_08_KMS=cmk STUB_IAM=store run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "--create-eraser-role on a customer managed key: proceeds, and 08's KMS note reaches the operator" \
  '[[ $rc == 0 ]] && grep -q "NOTE bucket bkt default encryption is SSE-KMS" <<<"$o"'
reset
o="$(STUB_08_KMS=unknown ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "role check with the bucket's KMS key undecided: says KMS was NOT checked (never a silent pass)" \
  '[[ $rc == 0 ]] && grep -q "WARN.*KMS key could not be decided with this login (stub): kms:GenerateDataKey/kms:Decrypt NOT checked on agent-relay-session-eraser" <<<"$o"'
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
expect "fence-capable chart: helm show values read once for the chart version, reused by every step" '[[ "$(wc -l < "$W/show-values.log" | tr -d " ")" == 1 && "$(wc -l < "$W/template.log" | tr -d " ")" == 1 ]]'
expect "fence-capable chart, --create-eraser-role: the role gets the fence-aware permissions 08 prints (summary sentinel PutObject, bucket settings reads)" \
  'jq -e "[.Statement[] | select(.Action == \"s3:PutObject\" and .Resource == \"arn:aws:s3:::bkt/sessions/*/summary/*.json.enc\")] | length == 1" "$W/iam/pol-$EN-agent-relay-session-eraser" >/dev/null && jq -e "[.Statement[] | select(.Action == [\"s3:GetBucketVersioning\",\"s3:GetLifecycleConfiguration\",\"s3:GetEncryptionConfiguration\"] and .Resource == \"arn:aws:s3:::bkt\")] | length == 1" "$W/iam/pol-$EN-agent-relay-session-eraser" >/dev/null && jq -e --slurpfile w "$SK/eraser-iam-policy.json" ". == \$w[0].eraserRolePermissions" "$W/iam/pol-$EN-agent-relay-session-eraser" >/dev/null'
# session-brief: 08 lists it only when it is not verified; it is never reported as a fence-aware worker that keeps running
reset; echo "hoopdb-indexer referee session-brief" > "$W/legacy"
o="$(STUB_FAW=1 STUB_IAM=store RDS_SNAPSHOT_ID=s1 RDS_ADMIN_SECRET_ARN=arn:aws:secretsmanager:us-west-2:111122223333:secret:x run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "fence-capable chart, an unverified session-brief: pauses before any change, names what is missing, no fence" \
  '[[ $rc == 3 ]] && grep -q "PAUSED: session-brief must be verified by 08 --check or scaled to zero" <<<"$o" && grep -q "does not carry SESSION_ERASE_FENCE_ENFORCED=1" <<<"$o" && ! grep -q "fence-aware workers keep running" <<<"$o" && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]] && ! grep -qE "^(03|08 --stage)" "$W/calls.log"'
M="123456789012.dkr.ecr.us-west-2.amazonaws.com/ghcr.io/example/worker@sha256:$(printf '0%.0s' {1..64})"
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
o="$(STUB_FAW=1 STUB_RENDER_IMAGE=$M ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "fence-capable chart, but the install renders a mirrored image not in the list: the old path, said once, no fence-aware 08" \
  '[[ $rc == 3 ]] && [[ "$(grep -c "fence-aware workers not used: the ingest edge and fence-aware workers would run $M, which is not in global.operatorSessionErase.fenceCapableWorkerDigests" <<<"$o")" == 1 ]] && grep -q -- "--stop-legacy-workers" <<<"$o" && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]] && ! grep -q "faw=1" "$W/calls.log"'
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
printf '%s\nglobal:\n  operatorSessionErase:\n    fenceCapableWorkerDigests:\n      - %s\n' "$VALUES0" "$M" > "$T/values.yaml"
o="$(STUB_FAW=1 STUB_RENDER_IMAGE=$M STUB_IAM=store RDS_SNAPSHOT_ID=s1 RDS_ADMIN_SECRET_ARN=arn:aws:secretsmanager:us-west-2:111122223333:secret:x run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "the mirrored reference listed in VALUES' fenceCapableWorkerDigests: fence-aware" '[[ $rc == 0 ]] && grep -q "^08 --stage fence role=.* faw=1" "$W/calls.log" && ! grep -q "fence-aware workers not used" <<<"$o"'
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
printf '%s\nglobal:\n  operatorSessionErase:\n    # fenceCapableWorkerDigests:\n    #   - %s\n' "$VALUES0" "$M" > "$T/values.yaml"
o="$(STUB_FAW=1 STUB_RENDER_IMAGE=$M ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "a commented-out fenceCapableWorkerDigests in VALUES does not count: the mirrored image is not listed, the old path" \
  '[[ $rc == 3 ]] && grep -q "fence-aware workers not used: the ingest edge and fence-aware workers would run $M" <<<"$o" && ! grep -q "faw=1" "$W/calls.log"'
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
printf 'global:\n  operatorSessionErase:\n    fenceCapableWorkerDigests:\n      - %s\n' "$M" > "$T/mirror-values.yaml"
o="$(HELM_EXTRA_VALUES="$T/mirror-values.yaml" STUB_FAW=1 STUB_RENDER_IMAGE=$M STUB_IAM=store RDS_SNAPSHOT_ID=s1 RDS_ADMIN_SECRET_ARN=arn:aws:secretsmanager:us-west-2:111122223333:secret:x run 2026.12.6 --create-eraser-role </dev/null)"; rc=$?
expect "the mirrored reference listed in an extra values file (merged as the render merges it): fence-aware" \
  '[[ $rc == 0 ]] && grep -q "^08 --stage fence role=.* faw=1" "$W/calls.log" && ! grep -q "fence-aware workers not used" <<<"$o" && grep -q -- "-f $T/mirror-values.yaml" "$W/template.log"'
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
o="$(STUB_FAW=1 STUB_RENDER_FAIL=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "the target chart can't be rendered to compare images: the old path, with the reason" '[[ $rc == 3 ]] && grep -q "fence-aware workers not used: can.t render chart" <<<"$o" && ! grep -q "faw=1" "$W/calls.log"'
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
o="$(UPDATE_KIT_COMMIT=$C2 UPDATE_KIT_SUMS="$T/sums2" STUB_FAW=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "fence-capable chart, but the pinned kit's 08 has no fence-aware workers: the existing pause, said once, no render" \
  '[[ $rc == 3 ]] && [[ "$(grep -c "fence-aware workers not used: the pinned recipe kit.s 08-session-erase.sh (commit 89abcdef0123) has no fence-aware workers or worker transition" <<<"$o")" == 1 ]] && grep -q -- "--stop-legacy-workers" <<<"$o" && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]] && [[ ! -s "$W/template.log" ]] && ! grep -q "faw=1" "$W/calls.log"'
reset; echo "hoopdb-indexer referee bob-costas" > "$W/legacy"
o="$(UPDATE_KIT_COMMIT=$C3 UPDATE_KIT_SUMS="$T/sums3" STUB_FAW=1 ERASER_ROLE_ARN=$ER RDS_SNAPSHOT_ID=s1 run 2026.12.6 </dev/null)"; rc=$?
expect "fence-capable chart, but the pinned kit's worker-transition inputs are provisional (WT_FINAL=0): the existing pause, said once, hoopdb-indexer untouched" \
  '[[ $rc == 3 ]] && [[ "$(grep -c "fence-aware workers not used: the pinned recipe kit.s 08-session-erase.sh (commit fedcba987654) has provisional worker-transition inputs" <<<"$o")" == 1 ]] && [[ "$(cat "$T/values.yaml")" == "$VALUES0" ]] && ! grep -q "^03" "$W/calls.log" && ! grep -q "faw=1" "$W/calls.log"'
# compatibleReceiptReaders: update.sh never answers 08's question (08 proves it from the deployed digests or asks)
FAWRUN() { echo "hoopdb-indexer referee bob-costas" > "$W/legacy"; STUB_FAW=1 STUB_IAM=store RDS_SNAPSHOT_ID=s1 RDS_ADMIN_SECRET_ARN=arn:aws:secretsmanager:us-west-2:111122223333:secret:x run 2026.12.6 --create-eraser-role </dev/null; }
reset; o="$(FAWRUN)"; rc=$?
expect "fence-aware: update.sh does not answer 08's compatibleReceiptReaders question (no readers=, whatever the target version)" '[[ $rc == 0 ]] && grep -q "^08 --stage fence role=.* faw=1$" "$W/calls.log" && ! grep -q "readers=" "$W/calls.log"'
if grep -q 'export ERASE_RECEIPT_READERS_CONFIRMED' "$SK/update.sh"; then t_bad "update.sh has no version-based receipt-reader answer"
else t_ok "update.sh has no version-based receipt-reader answer"; fi
reset; STUB_IAM=store RDS_SNAPSHOT_ID=s1 run 2026.12.6 --create-eraser-role </dev/null >/dev/null
expect "older chart, --create-eraser-role: no fence-aware permission on the role" '[[ -f "$W/iam/pol-$EN-agent-relay-session-eraser" ]] && ! grep -q "PutObject\|GetLifecycleConfiguration" "$W/iam/pol-$EN-agent-relay-session-eraser"'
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
