#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034  # expect strings are eval'd later (they read these variables)
# Offline tests for the operator support scripts in scripts/selfhost/support/:
# syntax (current bash and macOS bash 3.2), shellcheck, the pins they default to
# match the chart, nothing deployment-specific is built in, and stubbed runs of
# the read-only paths. No cluster, no AWS, no network.
# Run: bash scripts/selfhost/support/tests/support-scripts.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SUP="$(cd "$HERE/.." && pwd)"
REPO="$(cd "$SUP/../../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
t_ok()  { echo "PASS  $*"; PASS=$((PASS+1)); }
t_bad() { echo "FAIL  $*"; FAIL=$((FAIL+1)); }
expect() { if eval "$2"; then t_ok "$1"; else t_bad "$1"; fi; }
SCRIPTS=(erase-fix-v2.sh erase-retry-loop.sh erase-s3-check.sh relay-control-upgrade.sh session-summaries-fix.sh webapp-update.sh)

# ---- syntax and shellcheck ----------------------------------------------------------------
for b in /bin/bash "$(command -v bash)"; do
  [[ -x "$b" ]] || continue
  v="$("$b" -c 'echo ${BASH_VERSION%%.*}')"
  for s in "${SCRIPTS[@]}"; do expect "bash $v -n $s" '"$b" -n "$SUP/$s"'; done
done
if command -v shellcheck >/dev/null 2>&1; then
  for s in "${SCRIPTS[@]}"; do expect "shellcheck $s" 'shellcheck "$SUP/$s"'; done
  expect "shellcheck tests/support-scripts.sh" 'shellcheck "$0"'
fi

# ---- nothing deployment-specific -----------------------------------------------------------
for s in "${SCRIPTS[@]}"; do
  expect "$s: no AWS account id, bucket or host name built in" \
    '! grep -nE "(^|[^0-9a-f])[0-9]{12}([^0-9a-f]|$)|s3://|\.amazonaws\.com|arn:aws[a-z-]*:[a-z0-9-]+:[a-z0-9-]*:[0-9]{12}" "$SUP/$s"'
  expect "$s: names Agent Relay support, never a person" '! grep -qi "khaliq" "$SUP/$s"'
done

# ---- pins match the chart ------------------------------------------------------------------
pin() { awk '/^relay-webapp:/{w=1} w && /digest:/{print $2; exit}' "$1"; }
WEB_DEFAULT="$(sed -n 's/^DEFAULT_DIGEST=//p' "$SUP/webapp-update.sh")"
for p in values-eks.yaml values-eks-rds-native.yaml values-gcp.yaml; do
  expect "webapp-update.sh default digest is the relay-webapp pin in $p" '[[ -n "$WEB_DEFAULT" && "$WEB_DEFAULT" == "$(pin "$REPO/charts/agent-relay/$p")" ]]'
done
RC_DEFAULT="$(sed -n 's/^FIXED=//p' "$SUP/relay-control-upgrade.sh")"
expect "relay-control-upgrade.sh moves to the relay-control chart default" \
  '[[ -n "$RC_DEFAULT" && "$RC_DEFAULT" == "$(awk "/^  digest:/{print \$2; exit}" "$REPO/charts/relay-control/values.yaml")" ]]'

# ---- erase-fix-v2.sh grants what 08-session-erase.sh --print-iam-policy grants --------------
EF="$SUP/erase-fix-v2.sh"; E08="$REPO/scripts/selfhost/recipes/eks-rds-okta/08-session-erase.sh"
expect "erase-fix-v2.sh: conditional sentinel write needs s3:GetObject with s3:PutObject on <root>/*/summary/*.json.enc" \
  'grep -q "\"Action\":\[\"s3:PutObject\",\"s3:GetObject\"\],\"Resource\":\"\$B/\$ROOT/\*/summary/\*.json.enc\"" "$EF"'
expect "08-session-erase.sh grants the same pair" 'grep -q "Action: \[ \"s3:PutObject\", \"s3:GetObject\" \], Resource: \$sum" "$E08"'
for a in s3:ListBucketVersions s3:GetBucketVersioning s3:GetLifecycleConfiguration s3:GetEncryptionConfiguration s3:DeleteObjectVersion es:ESHttpPost; do
  expect "erase-fix-v2.sh policy and diagnosis cover $a" '[[ $(grep -c "$a" "$EF") -ge 2 ]]'
done
for p in '$ROOT/' '$ROOT/.admission-inbox/' '$ROOT/.upload-inbox/'; do
  expect "erase-fix-v2.sh checks ListBucketVersions on prefix $p" 'grep -qF "s3:ListBucketVersions|\$B|$p" "$EF"'
done
expect "erase-fix-v2.sh: the OpenSearch grant is scoped to <prefix>-*/_delete_by_query" 'grep -qF "\$ES_ARN/\$SPREFIX-*/_delete_by_query" "$EF"'
expect "erase-fix-v2.sh: --check changes nothing (ask refuses in check mode)" 'grep -qF "[ \"\$MODE\" = check ] && return 1" "$EF"'

# ---- erase-fix-v2.sh: the searchDocuments cause (FGAC scroll is a CLUSTER permission) ------
expect "erase-fix-v2.sh probes scroll (an empty delete-by-query alone cannot show it)" 'grep -qF "/_search/scroll" "$EF" && grep -qF "no permissions for \\[indices:data\\/read\\/scroll" "$EF"'
expect "erase-fix-v2.sh step 3b adds indices:data/read/scroll* to cluster_permissions only" \
  'grep -qF "\"op\":\"add\",\"path\":\"/cluster_permissions/-\",\"value\":\"indices:data/read/scroll*\"" "$EF"'
expect "erase-fix-v2.sh step 3b is y/N gated and prints its undo" 'grep -qF "if ask \"Add it now?\"; then fgac fix" "$EF" && grep -qF "Undo: bash erase-fix-v2.sh --undo-fgac-scroll" "$EF"'
expect "erase-fix-v2.sh has --undo-fgac-scroll and --retry-only" 'grep -qF -- "--undo-fgac-scroll\" ] && MODE=undo-fgac" "$EF" && grep -qF -- "--retry-only\" ] && MODE=retry-only" "$EF"'
expect "erase-fix-v2.sh retries searchDocuments failures too" 'grep -qF "IN (\$\$\$\$transcriptObjects\$\$\$\$,\$\$\$\$searchDocuments\$\$\$\$)" "$EF"'
expect "02 and erase-fix-v2.sh agree: the eraser role carries cluster indices:data/read/scroll*" \
  'grep -q "^ER_ROLE=.*\"cluster_permissions\":\[\"indices:data/write/bulk\",\"indices:data/read/scroll\*\"\]" "$REPO/scripts/selfhost/recipes/eks-rds-okta/02-opensearch-roles.sh"'
# The search indexer's _delete_by_query (erased sessions' documents, stale rows) needs the same cluster scroll.
expect "erase-fix-v2.sh probes the indexer's scroll with the indexer pod's own identity" 'grep -qF "INDEXER-PROBE FAIL scroll" "$EF" && grep -qF "kubectl -n \"\$NS\" exec \"deploy/\$IDEP\"" "$EF"'
expect "erase-fix-v2.sh step 3c is y/N gated, targets the indexer role and prints its undo" \
  'grep -qF "if ask \"Add it now?\"; then fgac fix \"\$INDEXER_ARN\"" "$EF" && grep -qF "bash erase-fix-v2.sh --undo-indexer-scroll" "$EF" && grep -qF -- "--undo-indexer-scroll\" ] && MODE=undo-indexer" "$EF"'
expect "erase-fix-v2.sh --undo-indexer-scroll refuses without a role ARN" 'grep -qF "set INDEXER_ROLE_ARN=" "$EF"'
# SSE-KMS (infra#730): erase-fix-v2.sh offers the statement 08 prints (same Sid, actions and ViaService condition)
expect "erase-fix-v2.sh offers UseSessionBucketKmsKey (GenerateDataKey + Decrypt via S3), as 08 does" \
  'grep -qF "{\"Sid\":\"UseSessionBucketKmsKey\",\"Effect\":\"Allow\",\"Action\":[\"kms:GenerateDataKey\",\"kms:Decrypt\"]" "$EF" && grep -qF "\"kms:ViaService\":\"" "$EF" && grep -qF "Sid: \"UseSessionBucketKmsKey\"" "$E08" && grep -qF "Action: [ \"kms:GenerateDataKey\", \"kms:Decrypt\" ]" "$E08"'
expect "erase-fix-v2.sh never edits a key policy" '! grep -qE "aws kms (put-key-policy|create-grant)" "$EF"'
RL="$SUP/erase-retry-loop.sh"
expect "erase-retry-loop.sh installs nothing in the cluster" '! grep -qE "kubectl[^|]*(apply|create|run|patch)" "$RL"'
expect "erase-retry-loop.sh runs erase-fix-v2.sh --retry-only with a minimum receipt age" 'grep -qF "RETRY_MIN_AGE_MIN=\"\$MIN_AGE_MIN\" bash \"\$DIR/erase-fix-v2.sh\" --retry-only" "$RL"'

# ---- stubbed runs --------------------------------------------------------------------------
mkdir -p "$T/bin" "$T/run"
cat > "$T/bin/kubectl" <<'X'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
case "$*" in
  "config current-context") echo stub-context ;;
  *"get deploy relay-control"*) echo "ghcr.io/agentworkforce/relay-control@sha256:aaaa" ;;
  *"get deploy relay-webapp -o jsonpath={.spec.template.spec.containers[0].image}"*) echo "ghcr.io/agentworkforce/relay-webapp@${STUB_WEB:-sha256:bbbb}" ;;
  *"get deploy -o name"*) echo "deployment.apps/agent-relay-session-read-api" ;;
  *"DASHBOARD_SESSION_READ_API_ENABLED"*|*"DASHBOARD_SESSION_SHORT_SUMMARIES_ENABLED"*|*"READ_API_LIST_SHORT_SUMMARY_ENABLED"*) echo true ;;
  *"get deploy "*"-o jsonpath={.spec.template.spec.containers[0].image}"*) echo "img@sha256:cccc" ;;
  *) : ;;
esac
X
cat > "$T/bin/helm" <<'X'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "$STUB_LOG"
case "$*" in
  *" list "*) echo '[{"name":"agent-relay","chart":"agent-relay-0.7.131"}]' ;;
  *) : ;;
esac
X
chmod +x "$T/bin/kubectl" "$T/bin/helm"
run() { ( cd "$T/run" && PATH="$T/bin:$PATH" STUB_LOG="$T/calls.log" "$@" 2>&1 ); }

: > "$T/calls.log"
o="$(run bash "$SUP/webapp-update.sh" --check </dev/null)"; rc=$?
expect "webapp-update.sh --check: reports the move to the chart pin, changes nothing" \
  '[[ $rc == 0 ]] && grep -q "CHECK relay-webapp would move to @$WEB_DEFAULT" <<<"$o" && ! grep -q "helm .*upgrade" "$T/calls.log"'
o="$(STUB_WEB="$WEB_DEFAULT" run bash "$SUP/webapp-update.sh" --check </dev/null)"; rc=$?
expect "webapp-update.sh: already on the pin -> PASS, no upgrade" '[[ $rc == 0 ]] && grep -q "PASS  relay-webapp already on the new image" <<<"$o" && ! grep -q "helm .*upgrade" "$T/calls.log"'
o="$(WEBAPP_DIGEST=latest run bash "$SUP/webapp-update.sh" --check </dev/null)"; rc=$?
expect "webapp-update.sh: a WEBAPP_DIGEST that is not sha256:<64 hex> is refused" '[[ $rc != 0 ]] && grep -q "WEBAPP_DIGEST must be" <<<"$o"'
o="$(WEBAPP_DIGEST=sha256:$(printf 'd%.0s' $(seq 64)) run bash "$SUP/webapp-update.sh" --check </dev/null)"; rc=$?
expect "webapp-update.sh: WEBAPP_DIGEST overrides the default" '[[ $rc == 0 ]] && grep -q "would move to @sha256:dddd" <<<"$o"'
expect "webapp-update.sh writes its log in the working directory" 'ls "$T/run"/webapp-update-*.txt >/dev/null 2>&1'

: > "$T/calls.log"
o="$(SKIP_DB=1 run bash "$SUP/session-summaries-fix.sh" </dev/null)"; rc=$?
expect "session-summaries-fix.sh: both flags already on -> PASS, nothing changed" \
  '[[ $rc == 0 ]] && grep -q "PASS: both flags already on" <<<"$o" && ! grep -q "helm .*upgrade" "$T/calls.log"'

o="$(INTERVAL_MIN=0 run bash "$SUP/erase-retry-loop.sh" </dev/null)"; rc=$?
expect "erase-retry-loop.sh: a zero or non-numeric interval is refused before anything runs" '[[ $rc != 0 ]] && grep -q "must be whole numbers" <<<"$o"'
o="$(run bash "$SUP/erase-retry-loop.sh" </dev/null)"; rc=$?
expect "erase-retry-loop.sh: without a y it does not start" '[[ $rc == 0 ]] && grep -q "Not started" <<<"$o"'

# ---- erase-fix-v2.sh --check on an SSE-KMS bucket (stubbed kubectl + aws) ------------------
mkdir -p "$T/efbin" "$T/efrun"
cat > "$T/efbin/kubectl" <<'X'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "$STUB_LOG"
case "$*" in
  *"get deploy -o name"*) echo "deployment.apps/ingest" ;;
  *"env[*].name"*) echo "SESSION_ERASE_AWS_ROLE_ARN SESSION_ERASE_S3_BUCKET" ;;
  *serviceAccountName*) echo ingest ;;
  *"=='SESSION_ERASE_AWS_ROLE_ARN'"*) echo "arn:aws:iam::123456789012:role/eraser" ;;
  *"=='SESSION_ERASE_S3_BUCKET'"*) echo bkt ;;
  *"=='SESSION_ERASE_S3_REGION'"*) echo us-west-2 ;;
  *"=='SESSION_ERASE_KEY_ROOT'"*) echo sessions ;;
  *"=='SESSION_ERASE_WORKER_TRANSITION'"*) echo "${STUB_WT:-}" ;;
  *) : ;;
esac
X
cat > "$T/efbin/aws" <<'X'
#!/usr/bin/env bash
printf 'aws %s\n' "$*" >> "$STUB_LOG"
case "$*" in
  "sts get-caller-identity"*) echo 123456789012 ;;
  *"get-bucket-encryption"*SSEAlgorithm*)
    [ -n "${STUB_ENC_DENY:-}" ] && { echo "An error occurred (AccessDenied) when calling the GetBucketEncryption operation: Access Denied" >&2; exit 254; }
    [ -n "${STUB_ENC_NONE:-}" ] && { echo "An error occurred (ServerSideEncryptionConfigurationNotFoundError) when calling the GetBucketEncryption operation" >&2; exit 254; }
    echo "${STUB_ALG:-aws:kms}" ;;
  *"get-bucket-encryption"*KMSMasterKeyID*) echo "${STUB_KID:-alias/session-key}" ;;
  *get-bucket-versioning*) echo Enabled ;;
  *"kms describe-key"*) printf 'arn:aws:kms:us-west-2:123456789012:key/k1\t%s\n' "${STUB_MGR:-CUSTOMER}" ;;
  *simulate-principal-policy*) case "$*" in *kms:*) echo implicitDeny ;; *) echo allowed ;; esac ;;
  *PermissionsBoundary*) echo None ;;
  *list-role-policies*) echo agent-relay-session-eraser ;;
  *) : ;;
esac
X
chmod +x "$T/efbin/kubectl" "$T/efbin/aws"
efrun() { ( cd "$T/efrun" && PATH="$T/efbin:$PATH" STUB_LOG="$T/ef.log" "$@" 2>&1 ); }
# Exercise runtime expansion too: bash -n cannot catch an empty array under
# nounset on macOS Bash 3.2. Use both the system and the PATH interpreter.
for b in /bin/bash "$(command -v bash)"; do
  [[ -x "$b" ]] || continue
  v="$("$b" -c 'echo ${BASH_VERSION%%.*}')"
: > "$T/ef.log"
o="$(efrun "$b" "$SUP/erase-fix-v2.sh" --check </dev/null)"; rc=$?
expect "bash $v erase-fix-v2.sh --check, SSE-KMS customer key by alias: resolves the key in the bucket region, simulates kms via S3, offers UseSessionBucketKmsKey, changes nothing" \
  '[[ $rc == 1 ]] && grep -q "aws kms describe-key --key-id alias/session-key --region us-west-2" "$T/ef.log" && grep -q "ContextKeyName=kms:ViaService,ContextKeyValues=s3.us-west-2.amazonaws.com" "$T/ef.log" && grep -q "FAIL  kms:GenerateDataKey" <<<"$o" && grep -qF "\"Sid\":\"UseSessionBucketKmsKey\",\"Effect\":\"Allow\",\"Action\":[\"kms:GenerateDataKey\",\"kms:Decrypt\"],\"Resource\":\"arn:aws:kms:us-west-2:123456789012:key/k1\",\"Condition\":{\"StringEquals\":{\"kms:ViaService\":\"s3.us-west-2.amazonaws.com\"}}" <<<"$o" && grep -q "key policy of arn:aws:kms:us-west-2:123456789012:key/k1 must also allow" <<<"$o" && grep -q "Not changed" <<<"$o" && ! grep -qE "aws iam put-role-policy|aws kms (put|create)" "$T/ef.log"'
: > "$T/ef.log"
o="$(STUB_KID=alias/aws/s3 efrun "$b" "$SUP/erase-fix-v2.sh" --check </dev/null)"; rc=$?
expect "bash $v erase-fix-v2.sh --check, SSE-KMS with aws/s3: no KMS need, no describe-key" \
  '[[ $rc == 0 ]] && grep -q "AWS managed key aws/s3" <<<"$o" && ! grep -q "kms describe-key" "$T/ef.log" && ! grep -q UseSessionBucketKmsKey <<<"$o"'
o="$(STUB_MGR=AWS efrun "$b" "$SUP/erase-fix-v2.sh" --check </dev/null)"; rc=$?
expect "bash $v erase-fix-v2.sh --check, an alias of an AWS managed key: no KMS grant" '[[ $rc == 0 ]] && grep -q "is AWS managed: no KMS grant needed" <<<"$o" && ! grep -q UseSessionBucketKmsKey <<<"$o"'
o="$(STUB_ALG=AES256 efrun "$b" "$SUP/erase-fix-v2.sh" --check </dev/null)"; rc=$?
expect "bash $v erase-fix-v2.sh --check, SSE-S3: no KMS read or grant" '[[ $rc == 0 ]] && ! grep -q UseSessionBucketKmsKey <<<"$o" && grep -q "RESULT: the eraser role already allows every delete call" <<<"$o"'
o="$(STUB_ENC_DENY=1 efrun "$b" "$SUP/erase-fix-v2.sh" --check </dev/null)"; rc=$?
expect "bash $v erase-fix-v2.sh --check, encryption unreadable (AccessDenied): stops, never offers a policy without a KMS decision" '[[ $rc == 1 ]] && grep -q "STOP: cannot read the default encryption of bucket bkt" <<<"$o" && ! grep -q "Policy to add" <<<"$o"'
o="$(STUB_ENC_NONE=1 efrun "$b" "$SUP/erase-fix-v2.sh" --check </dev/null)"; rc=$?
expect "bash $v erase-fix-v2.sh --check, no default encryption: supported, no KMS grant" '[[ $rc == 0 ]] && grep -q "default encryption: none" <<<"$o" && ! grep -q UseSessionBucketKmsKey <<<"$o"'
o="$(STUB_WT=1 efrun "$b" "$SUP/erase-fix-v2.sh" --check </dev/null)"; rc=$?
expect "bash $v erase-fix-v2.sh --check, fence-aware erase on SSE-KMS: stops (no IAM grant fixes the refusal)" '[[ $rc == 1 ]] && grep -q "STOP: bucket default encryption is SSE-KMS and this install runs the fence-aware erase" <<<"$o"'
done

echo; echo "support script tests: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
