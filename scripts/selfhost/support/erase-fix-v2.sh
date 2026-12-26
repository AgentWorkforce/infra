#!/usr/bin/env bash
# shellcheck disable=SC2015  # `a && b || c` lines are intentional: c is a harmless fallback
# shellcheck disable=SC2016  # SQL dollar quotes and in-pod $U/$Q are literal on purpose
# Session delete fails with {"code":"erase_step_failed","step":"transcriptObjects"}: DIAGNOSE -> FIX -> VERIFY -> RETRY.
#   bash erase-fix-v2.sh            # diagnose; asks y/N before each change
#   bash erase-fix-v2.sh --check    # diagnose only, changes nothing
#   ASSUME_YES=1 bash erase-fix-v2.sh   # no prompts
#
# Root cause (found 2026-12-10 by reproducing the delete with the services image): before erasing a session
# directory the delete writes a "summary sentinel" with a CONDITIONAL PutObject (If-Match / If-None-Match).
# S3 requires s3:GetObject as well as s3:PutObject for a conditional write. Without it S3 answers
# 403 AccessDenied "not authorized to perform: s3:GetObject", the delete code reports it only as
# erase_step_failed / transcriptObjects. erase-fix.sh (v1) granted PutObject but not GetObject.
#
# Needs: kubectl context for the cluster; AWS credentials (same account as the eraser role) allowed
# iam:SimulatePrincipalPolicy and iam:PutRolePolicy.
# The fix is ADDITIVE: one inline policy "agent-relay-session-eraser-fence-v2" on the eraser role with
# exactly the S3 calls the delete makes. It removes and edits nothing.
# SSE-KMS bucket with a customer managed key (infra#730): the sentinel PutObject needs kms:GenerateDataKey
# and the eraser's reads kms:Decrypt on that key. Step 2 reads the bucket's key (s3api get-bucket-encryption,
# kms describe-key; read-only), simulates both through S3 (kms:ViaService) and the fix adds
# UseSessionBucketKmsKey, the statement 08-session-erase.sh --print-iam-policy prints. The key's key policy must
# also allow the eraser role unless it delegates to IAM (this script never edits a key policy). AWS managed
# keys (aws/s3) need no grant. With the fence-aware erase (SESSION_ERASE_WORKER_TRANSITION=1) an SSE-KMS bucket
# is still refused by the delete itself: no IAM grant fixes that.
#   Undo: aws iam delete-role-policy --role-name <eraser role> --policy-name agent-relay-session-eraser-fence-v2
# Search step (searchDocuments): with OpenSearch + SigV4 the eraser role signs a _delete_by_query. It needs
# es:ESHttpPost on <domain>/<prefix>-*/_delete_by_query, a domain access policy that admits the role and, with
# fine-grained access control, a security-plugin role mapping for it. Step 2b proves all three LIVE with a
# delete_by_query that matches nothing (random ids), signed by the eraser role from inside the eraser pod.
# Nothing after the search step needs cloud permissions: purge, the not_applicable steps and the unverified
# record are SQL functions whose EXECUTE grants the service checks at startup (it refuses to start without them).
# ROOT CAUSE of searchDocuments failures (found 2026-12-10): the eraser's FGAC role lists indices:data/read/scroll*
# only as an INDEX permission, but OpenSearch checks scroll as a CLUSTER permission. _delete_by_query scrolls as soon
# as any document matches, so every first delete of an indexed session fails; a later re-request passes only because
# the search indexer has removed the documents by then. Step 3b adds the cluster permission (y/N; undo printed).
# Step 5 (optional) re-requests the deletes that already failed this way, so nobody has to click them again.
# Failed deletes are NOT retried on their own. Output: erase-fix-v2-<time>.txt (session ids and statuses
# only, never transcript text). Send it back.
set -uo pipefail
NS="${NS:-agent-relay}"
FIXNAME=agent-relay-session-eraser-fence-v2
MODE=fix; [ "${1:-}" = "--check" ] && MODE=check; [ "${1:-}" = "--undo-fgac-scroll" ] && MODE=undo-fgac; [ "${1:-}" = "--retry-only" ] && MODE=retry-only; [ "${1:-}" = "--undo-indexer-scroll" ] && MODE=undo-indexer
OUT="erase-fix-v2-$(date +%Y%m%d-%H%M%S).txt"; exec > >(tee "$OUT") 2>&1
die()  { echo; echo "STOP: $*"; echo "Send $OUT back."; exit 1; }
step() { printf '\n==== %s ====\n' "$*"; }
ask()  { [ "$MODE" = check ] && return 1; [ "${ASSUME_YES:-}" = 1 ] && { echo "$1 [auto-yes]"; return 0; }
         printf '%s [y/N] ' "$1"; local a=""; read -r a </dev/tty 2>/dev/null || true; [ "$a" = y ] || [ "$a" = Y ]; }
command -v aws >/dev/null || die "aws CLI not installed"
command -v kubectl >/dev/null || die "kubectl not installed"
TMPD=$(mktemp -d); trap 'rm -rf "$TMPD"' EXIT

step "1. FIND the delete setup"
DEP=""; for d in $(kubectl -n "$NS" get deploy -o name 2>/dev/null); do
  kubectl -n "$NS" get "$d" -o jsonpath='{.spec.template.spec.containers[*].env[*].name}' | grep -qw SESSION_ERASE_AWS_ROLE_ARN && { DEP="${d#*/}"; break; }; done
[ -n "$DEP" ] || die "no deployment has SESSION_ERASE_AWS_ROLE_ARN (wrong kube context, or delete not configured)"
envv() { kubectl -n "$NS" get deploy "$DEP" -o jsonpath="{.spec.template.spec.containers[0].env[?(@.name=='$1')].value}"; }
SA=$(kubectl -n "$NS" get deploy "$DEP" -o jsonpath='{.spec.template.spec.serviceAccountName}')
ROLE_ARN=$(envv SESSION_ERASE_AWS_ROLE_ARN); BUCKET=$(envv SESSION_ERASE_S3_BUCKET)
REGION=$(envv SESSION_ERASE_S3_REGION); ROOT=$(envv SESSION_ERASE_KEY_ROOT)
SBACKEND=$(envv SEARCH_INDEX_BACKEND); SAUTH=$(envv SESSION_ERASE_OPENSEARCH_AUTH); SURL=$(envv SEARCH_INDEX_OPENSEARCH_URL)
SREGION=$(envv SEARCH_INDEX_OPENSEARCH_AWS_REGION); SPREFIX=$(envv SEARCH_INDEX_OPENSEARCH_INDEX_PREFIX); SPREFIX=${SPREFIX:-relayhistory}
DECISIONS=$(envv SUMMARY_DECISION_RECORDS_ENABLED)
WORKER_TRANSITION=$(envv SESSION_ERASE_WORKER_TRANSITION)
ROLE_NAME="${ROLE_ARN##*/}"; ACCT=$(echo "$ROLE_ARN" | cut -d: -f5)
echo "delete runs in: $DEP (service account $SA)"
echo "eraser role: $ROLE_NAME   bucket: $BUCKET   key root: $ROOT   region: $REGION"
[ -n "$ROLE_ARN" ] && [ -n "$BUCKET" ] && [ -n "$ROOT" ] || die "eraser role, bucket or key root missing in $DEP env"
ME=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) || die "no AWS credentials (set AWS_PROFILE)"
[ "$ME" = "$ACCT" ] || die "your AWS credentials are for a different account than the eraser role; switch AWS_PROFILE"
aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1 || die "cannot read IAM role $ROLE_NAME with your credentials"
echo "search backend: ${SBACKEND:-postgres}   eraser search auth: ${SAUTH:-basic}   decision records: ${DECISIONS:-off}"
ES_ARN=""
if [ "$SBACKEND" = opensearch ] && [ "$SAUTH" = sigv4 ]; then
  SHOST=$(echo "$SURL" | sed -E 's#^https?://##; s#[:/].*$##')
  for dn in $(aws opensearch list-domain-names --region "$SREGION" --query 'DomainNames[].DomainName' --output text 2>/dev/null); do
    eps=$(aws opensearch describe-domain --region "$SREGION" --domain-name "$dn" --query 'DomainStatus.[Endpoint,Endpoints.vpc]' --output text 2>/dev/null)
    echo "$eps" | tr '\t' '\n' | grep -qx "$SHOST" && { ES_DOMAIN=$dn; break; }; done
  [ -n "${ES_DOMAIN:-}" ] || die "could not find the OpenSearch domain for $SHOST in $SREGION with your credentials"
  ES_ARN="arn:aws:es:$SREGION:$ACCT:domain/$ES_DOMAIN"
  FGAC=$(aws opensearch describe-domain --region "$SREGION" --domain-name "$ES_DOMAIN" --query 'DomainStatus.AdvancedSecurityOptions.Enabled' --output text 2>/dev/null)
  echo "OpenSearch domain: $ES_DOMAIN   index prefix: $SPREFIX   fine-grained access control: $FGAC"
fi
echo "inline policies on $ROLE_NAME: $(aws iam list-role-policies --role-name "$ROLE_NAME" --query PolicyNames --output text 2>&1)"

B="arn:aws:s3:::$BUCKET"
SUMKEY="$B/$ROOT/o/v1/ws=w/m=m/h=claude/d=2026/01/01/s=s/summary/long.json.enc"
# action|resource|condition-prefix (every S3 call the delete makes, per the services release)
NEED="s3:ListBucketVersions|$B|$ROOT/
s3:ListBucketVersions|$B|$ROOT/.admission-inbox/
s3:ListBucketVersions|$B|$ROOT/.upload-inbox/
s3:GetBucketVersioning|$B|
s3:GetLifecycleConfiguration|$B|
s3:GetEncryptionConfiguration|$B|
s3:PutObject|$SUMKEY|
s3:GetObject|$SUMKEY|
s3:DeleteObjectVersion|$B/$ROOT/o/v1/ws=w/m=m/h=claude/d=2026/01/01/s=s/transcript.jsonl|"
[ -n "$ES_ARN" ] && NEED="$NEED
es:ESHttpPost|$ES_ARN/$SPREFIX-transcript-events/_delete_by_query|"

# The bucket's default encryption; on SSE-KMS with a customer managed key, KMS_ARN and the two KMS needs.
# Read-only. Sets ENC, VER, KMS_ARN.
# kms:ViaService names S3 as s3.<region>.<suffix> with the amazonaws.com suffix in every partition (China included)
SVC_SUFFIX=amazonaws.com; KMS_ARN=""; KMS_VIA="s3.$REGION.$SVC_SUFFIX"
bucket_encryption() {
  local kid kreg meta mgr
  # an unreadable encryption must stop: a repair without the KMS statement would replace a policy that has it
  if ! ENC=$(aws s3api get-bucket-encryption --bucket "$BUCKET" ${REGION:+--region "$REGION"} --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm' --output text 2>&1); then
    echo "$ENC" | grep -q ServerSideEncryptionConfigurationNotFound \
      && ENC=none \
      || die "cannot read the default encryption of bucket $BUCKET with your credentials (s3:GetEncryptionConfiguration): $(echo "$ENC" | tail -1). Without it the KMS grant can't be decided"
  fi
  VER=$(aws s3api get-bucket-versioning --bucket "$BUCKET" ${REGION:+--region "$REGION"} --query Status --output text 2>&1)
  echo "bucket versioning: $VER   default encryption: $ENC"
  [[ "$ENC" == aws:kms* ]] || return 0
  [ "$WORKER_TRANSITION" = 1 ] && die "bucket default encryption is SSE-KMS and this install runs the fence-aware erase (SESSION_ERASE_WORKER_TRANSITION=1), which refuses KMS buckets (infra#730); IAM grants will NOT fix it"
  kid=$(aws s3api get-bucket-encryption --bucket "$BUCKET" ${REGION:+--region "$REGION"} --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.KMSMasterKeyID' --output text 2>&1) \
    || die "cannot read the bucket's KMS key id: $kid"
  if [ -z "$kid" ] || [ "$kid" = None ] || [[ "$kid" =~ (^|:)alias/aws/s3$ ]]; then
    echo "KMS key: the AWS managed key aws/s3 (its key policy admits the account through S3): no KMS grant needed"; return 0; fi
  kreg="$REGION"; [[ "$kid" == arn:* ]] && kreg=$(echo "$kid" | cut -d: -f4)
  if meta=$(aws kms describe-key --key-id "$kid" ${kreg:+--region "$kreg"} --query 'KeyMetadata.[Arn,KeyManager]' --output text 2>&1); then
    read -r KMS_ARN mgr <<<"$meta"
    [ "$mgr" = AWS ] && { echo "KMS key: $KMS_ARN is AWS managed: no KMS grant needed"; KMS_ARN=""; return 0; }
  elif [[ "$kid" == arn:*:kms:*:key/* ]]; then KMS_ARN="$kid"; echo "NOTE: kms:DescribeKey not allowed for your credentials; using the key ARN the bucket names"
  else die "the bucket encrypts with KMS key $kid, which your credentials cannot resolve to a key ARN (kms:DescribeKey): $(echo "$meta" | tail -1)"; fi
  echo "KMS key: customer managed $KMS_ARN (from $kid): the delete needs kms:GenerateDataKey (sentinel write) and kms:Decrypt (reads) on it, through S3"
  NEED="$NEED
kms:GenerateDataKey|$KMS_ARN|
kms:Decrypt|$KMS_ARN|"
}
key_policy_note() {
  [ -n "$KMS_ARN" ] || return 0
  echo "NOTE: IAM simulation does not read key policies. The key policy of $KMS_ARN must also allow $ROLE_ARN"
  echo "  kms:GenerateDataKey and kms:Decrypt, unless it delegates to IAM (the default statement allowing kms:* to"
  echo "  arn:aws:iam::<account>:root). Read it: aws kms get-key-policy --key-id $KMS_ARN --policy-name default"
  echo "  This script never changes a key policy; the key's administrator does."
}

# LIVE search probe: from inside the eraser pod, signed by the eraser role, a _delete_by_query whose filter
# matches nothing (random org/workspace/session ids). Proves IAM, the domain access policy and FGAC mapping.
search_probe() {
  SEARCH_OK=1; SCROLL_MISSING=0; [ -n "$ES_ARN" ] || return 0
  cat > "$TMPD/probe.ts" <<'EOF'
// Two probes signed by the eraser role, from inside the eraser pod. Neither can delete or read any document.
// 1) the eraser's own _delete_by_query with random ids (matches nothing): IAM, domain access policy, FGAC byquery.
// 2) a _search/scroll with an invalid scroll id: FGAC checks indices:data/read/scroll (a CLUSTER permission) before
//    parsing the id. delete_by_query needs it as soon as any document matches; probe 1 alone cannot show it.
import { createOpenSearchSearchIndex } from "/app/packages/pipeline/src/search-index/opensearch.ts";
import { eraserRoleCredentials, sessionEraseRole } from "/app/src/session-erase/aws-role.ts";
import { signRequest } from "/app/packages/object-store/src/sigv4.ts";
const env = process.env, realFetch = globalThis.fetch;
globalThis.fetch = (async (url: any, init?: RequestInit) => {
  const res = await realFetch(url, init); const u = new URL(String(url));
  if (u.host.includes(".es.")) console.log(`  ${init?.method ?? "GET"} ${u.pathname} -> ${res.status} ${res.status >= 300 ? (await res.clone().text()).slice(0, 300).replace(/\s+/g, " ") : ""}`);
  return res; }) as any;
const creds = eraserRoleCredentials(env, sessionEraseRole(env, true)!, { region: env.SESSION_ERASE_S3_REGION!, fetch: realFetch });
const v = env.SEARCH_INDEX_OPENSEARCH_INDEX_VERSION?.trim();
const os = createOpenSearchSearchIndex({ url: env.SEARCH_INDEX_OPENSEARCH_URL!, indexPrefix: env.SEARCH_INDEX_OPENSEARCH_INDEX_PREFIX, indexVersion: v === "2" ? 2 : 1,
  eraseBothVersions: env.SEARCH_INDEX_OPENSEARCH_ERASE_BOTH_VERSIONS?.trim() === "true",
  auth: { kind: "sigv4", region: env.SEARCH_INDEX_OPENSEARCH_AWS_REGION!, credentials: creds }, requestTimeoutMs: 10_000 });
const id = () => crypto.randomUUID();
try { await os.eraseScope({ orgId: id(), workspaceId: id(), source: "claude", sessionId: id(), sessionIds: [id()] } as any); console.log("SEARCH-PROBE PASS delete_by_query"); }
catch (e: any) { console.log("SEARCH-PROBE FAIL delete_by_query", e?.code ?? "", String(e?.message ?? e).slice(0, 200)); }
const body = JSON.stringify({ scroll: "1m", scroll_id: "DXF1ZXJ5QW5kRmV0Y2gBAAAAAAAAAAEWZXJhc2VfcHJvYmVfbm90X2Ffc2Nyb2xs" });
const url = new URL(`${env.SEARCH_INDEX_OPENSEARCH_URL!.replace(/\/$/, "")}/_search/scroll`);
const headers = new Headers({ "content-type": "application/json" });
const sha = Buffer.from(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(body))).toString("hex");
await signRequest({ method: "POST", url, headers, payloadSha256: sha, region: env.SEARCH_INDEX_OPENSEARCH_AWS_REGION!, credentials: await creds(), service: "es" });
const r = await realFetch(url, { method: "POST", headers, body }); const t = (await r.text()).replace(/\s+/g, " ");
if (/no permissions for \[indices:data\/read\/scroll/.test(t)) console.log("SEARCH-PROBE FAIL scroll (FGAC role lacks cluster permission indices:data/read/scroll)");
else if (r.status === 400 || r.status === 404) console.log("SEARCH-PROBE PASS scroll");
else console.log(`SEARCH-PROBE UNKNOWN scroll ${r.status} ${t.slice(0, 200)}`);
process.exit(0);
EOF
  kubectl -n "$NS" exec -i "deploy/$DEP" -- sh -c 'cat > /tmp/erase-search-probe.ts' < "$TMPD/probe.ts" || { echo "SEARCH-PROBE could not copy into $DEP"; SEARCH_OK=0; return; }
  P=$(kubectl -n "$NS" exec "deploy/$DEP" -- sh -c 'cd /app && bun run /tmp/erase-search-probe.ts; rm -f /tmp/erase-search-probe.ts' 2>&1)
  echo "$P"
  DBQ_OK=1; echo "$P" | grep -q "SEARCH-PROBE PASS delete_by_query" || { SEARCH_OK=0; DBQ_OK=0; }
  echo "$P" | grep -q "SEARCH-PROBE FAIL scroll" && { SEARCH_OK=0; SCROLL_MISSING=1; }
  echo "$P" | grep -q "SEARCH-PROBE UNKNOWN scroll" && echo "NOTE: the scroll probe was refused before fine-grained access control (IAM/domain policy on /_search/scroll); scroll permission not proven either way."
  if echo "$P" | grep -q "SEARCH-PROBE FAIL delete_by_query"; then
    if echo "$P" | grep -q "security_exception"; then
      echo "SEARCH DIAGNOSIS: fine-grained access control has no usable mapping for the eraser role ($ROLE_ARN)."
      echo "  An OpenSearch admin must map it to a role allowing indices:data/write/delete/byquery, indices:data/write/delete,"
      echo "  indices:data/write/bulk*, indices:data/read/search* on $SPREFIX-*, and CLUSTER permissions indices:data/write/bulk, indices:data/read/scroll*."
    elif echo "$P" | grep -qi "not authorized to perform\|explicit deny\|-> 403"; then
      echo "SEARCH DIAGNOSIS: IAM or the domain access policy refuses the eraser role (es:ESHttpPost on $SPREFIX-*/_delete_by_query)."
      echo "  If the IAM check above PASSES, the domain access policy of $ES_DOMAIN must admit $ROLE_ARN."
    elif echo "$P" | grep -q "index_not_found"; then
      echo "SEARCH DIAGNOSIS: index $SPREFIX-transcript-events does not exist; check SEARCH_INDEX_OPENSEARCH_INDEX_PREFIX and the indexer."
    fi
  fi
  [ "$SCROLL_MISSING" = 1 ] && echo "SEARCH DIAGNOSIS: THIS is the searchDocuments failure. The eraser's FGAC role has indices:data/read/scroll* only as an
  index permission; OpenSearch checks scroll as a CLUSTER permission. Empty deletes pass, any real delete fails. Step 3b adds it."
  return 0
}

# FGAC fix: add the cluster permission indices:data/read/scroll* to the role(s) the eraser IAM role is mapped to.
# Signs with YOUR AWS credentials (they must be the domain's FGAC master or mapped to all_access), through a short-lived
# socat relay pod in the cluster (same method as 02-opensearch-roles.sh). Undo: bash erase-fix-v2.sh --undo-fgac-scroll
fgac() { # mode: fix|undo   [target IAM role ARN; default the eraser role]
  local T_ARN="${2:-$ROLE_ARN}"
  command -v curl >/dev/null && command -v jq >/dev/null || die "the FGAC step needs curl (7.75+) and jq on this machine"
  local EP POD PORT CFG OUTF code ROLES r before idx
  EP=$(echo "$SURL" | sed -E 's#^https?://##; s#[:/].*$##'); POD="erase-os-relay-$RANDOM"; PORT=19443; CFG="$TMPD/curl.cfg"; OUTF="$TMPD/os.out"
  aws configure export-credentials --format process 2>/dev/null | jq -er '"user = \"\(.AccessKeyId):\(.SecretAccessKey)\"", (if .SessionToken then "header = \"x-amz-security-token: \(.SessionToken)\"" else empty end)' > "$CFG" \
    || die "no AWS credentials to sign OpenSearch requests (aws configure export-credentials)"; chmod 600 "$CFG"
  kubectl -n "$NS" run "$POD" --image="${RELAY_IMAGE:-alpine/socat:1.8.0.3}" --restart=Never -- TCP-LISTEN:9443,fork,reuseaddr "TCP:$EP:443" >/dev/null || die "could not start relay pod"
  trap 'kubectl -n '"$NS"' delete pod '"$POD"' --ignore-not-found --wait=false >/dev/null 2>&1; kill ${PFPID:-} 2>/dev/null; rm -rf "$TMPD"' EXIT
  kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout=3m >/dev/null || die "relay pod did not start (image pull? set RELAY_IMAGE)"
  kubectl -n "$NS" port-forward "pod/$POD" "$PORT:9443" >/dev/null 2>&1 & PFPID=$!
  for _ in $(seq 20); do curl -sk -o /dev/null --max-time 2 "https://127.0.0.1:$PORT/" && break; sleep 1; done
  os() { code=$(curl -sS -o "$OUTF" -w '%{http_code}' --aws-sigv4 "aws:amz:$SREGION:es" -K "$CFG" --connect-to "$EP:443:127.0.0.1:$PORT" \
      -H 'Content-Type: application/json' -X "$1" "https://$EP$2" ${3:+--data-binary "$3"} 2>/dev/null) || code=ERR; cat "$OUTF"; [[ "$code" =~ ^2 ]]; }
  os GET /_plugins/_security/api/rolesmapping > "$TMPD/maps.json" || die "cannot read FGAC role mappings with your AWS credentials (HTTP $code): they must be the FGAC master. Ask the OpenSearch admin to add CLUSTER permission indices:data/read/scroll* to the role mapped to $T_ARN"
  ROLES=$(jq -r --arg a "$T_ARN" 'to_entries[] | select((.value.backend_roles // []) | index($a)) | .key' "$TMPD/maps.json")
  [ -n "$ROLES" ] || die "no FGAC role is mapped to $T_ARN; map it first (see 02-opensearch-roles.sh)"
  for r in $ROLES; do
    os GET "/_plugins/_security/api/roles/$r" > "$TMPD/role.json" || die "cannot read FGAC role $r (HTTP $code)"
    before=$(jq -c --arg r "$r" '.[$r].cluster_permissions // []' "$TMPD/role.json"); echo "FGAC role $r cluster_permissions before: $before"
    [ "$(jq -r --arg r "$r" '.[$r].reserved // false' "$TMPD/role.json")" = true ] && { echo "  $r is a reserved role; not changed (an OpenSearch admin must do it)"; continue; }
    idx=$(jq -r --arg r "$r" '(.[$r].cluster_permissions // []) | index("indices:data/read/scroll*") // empty' "$TMPD/role.json")
    if [ "$1" = fix ]; then
      [ -n "$idx" ] && { echo "  already has indices:data/read/scroll*"; continue; }
      os PATCH "/_plugins/_security/api/roles/$r" '[{"op":"add","path":"/cluster_permissions/-","value":"indices:data/read/scroll*"}]' >/dev/null || die "PATCH of $r failed (HTTP $code)"
    else
      [ -n "$idx" ] || { echo "  nothing to undo"; continue; }
      os PATCH "/_plugins/_security/api/roles/$r" "[{\"op\":\"remove\",\"path\":\"/cluster_permissions/$idx\"}]" >/dev/null || die "PATCH of $r failed (HTTP $code)"
    fi
    os GET "/_plugins/_security/api/roles/$r" > "$TMPD/role.json"; echo "FGAC role $r cluster_permissions after:  $(jq -c --arg r "$r" '.[$r].cluster_permissions' "$TMPD/role.json")"
  done
  kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=false >/dev/null 2>&1; kill ${PFPID:-} 2>/dev/null; trap 'rm -rf "$TMPD"' EXIT
}

# The search indexer's own delete paths (erase of a deleted session's documents, removal of stale rows on
# reindex) run _delete_by_query too, so its FGAC role needs the same CLUSTER scroll permission. Indexing and
# search reads do not. Probe: a _search/scroll with an invalid id, signed by the indexer pod's own identity.
INDEXER_ARN=""; INDEXER_SCROLL_MISSING=0
indexer_probe() {
  INDEXER_SCROLL_MISSING=0; [ -n "$ES_ARN" ] || return 0
  IDEP=$({ kubectl -n "$NS" get deploy -o name 2>/dev/null || true; } | grep -E 'search-indexer' | grep -v bootstrap | head -n1); IDEP="${IDEP#*/}"
  [ -n "$IDEP" ] || { echo "INDEXER-PROBE SKIP: no search-indexer deployment"; return 0; }
  [ "$(kubectl -n "$NS" get deploy "$IDEP" -o jsonpath="{.spec.template.spec.containers[0].env[?(@.name=='SEARCH_INDEX_OPENSEARCH_AUTH')].value}")" = sigv4 ] \
    || { echo "INDEXER-PROBE SKIP: $IDEP does not sign OpenSearch requests with SigV4"; return 0; }
  cat > "$TMPD/iprobe.ts" <<'EOF'
import { signRequest } from "/app/packages/object-store/src/sigv4.ts";
import { ambientCredentials } from "/app/src/session-erase/aws-role.ts";
const env = process.env;
const creds = await ambientCredentials(env, fetch)();
const body = JSON.stringify({ scroll: "1m", scroll_id: "DXF1ZXJ5QW5kRmV0Y2gBAAAAAAAAAAEWZXJhc2VfcHJvYmVfbm90X2Ffc2Nyb2xs" });
const url = new URL(`${env.SEARCH_INDEX_OPENSEARCH_URL!.replace(/\/$/, "")}/_search/scroll`);
const headers = new Headers({ "content-type": "application/json" });
const sha = Buffer.from(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(body))).toString("hex");
await signRequest({ method: "POST", url, headers, payloadSha256: sha, region: env.SEARCH_INDEX_OPENSEARCH_AWS_REGION!, credentials: creds, service: "es" });
const r = await fetch(url, { method: "POST", headers, body }); const t = (await r.text()).replace(/\s+/g, " ");
const who = /User \[name=(arn:aws[a-z-]*:iam::[0-9]{12}:role\/[^,\]]+)/.exec(t)?.[1] ?? "";
if (/no permissions for \[indices:data\/read\/scroll/.test(t)) console.log(`INDEXER-PROBE FAIL scroll ${who}`);
else if (r.status === 400 || r.status === 404) console.log("INDEXER-PROBE PASS scroll");
else console.log(`INDEXER-PROBE UNKNOWN scroll ${r.status} ${t.slice(0, 200)}`);
process.exit(0);
EOF
  kubectl -n "$NS" exec -i "deploy/$IDEP" -- sh -c 'cat > /tmp/erase-indexer-probe.ts' < "$TMPD/iprobe.ts" || { echo "INDEXER-PROBE could not copy into $IDEP"; return 0; }
  P=$(kubectl -n "$NS" exec "deploy/$IDEP" -- sh -c 'cd /app && bun run /tmp/erase-indexer-probe.ts; rm -f /tmp/erase-indexer-probe.ts' 2>&1)
  echo "$P" | grep "INDEXER-PROBE" || echo "$P" | tail -3
  if echo "$P" | grep -q "INDEXER-PROBE FAIL scroll"; then
    INDEXER_SCROLL_MISSING=1; INDEXER_ARN=$(echo "$P" | sed -n 's/.*INDEXER-PROBE FAIL scroll \(arn:[^ ]*\).*/\1/p' | head -n1)
    N403=$(kubectl -n "$NS" logs "deploy/$IDEP" --since=168h 2>/dev/null | grep -c 'search index failed.*http_403:security_exception' || true)
    echo "INDEXER DIAGNOSIS: the indexer's FGAC role lacks CLUSTER indices:data/read/scroll*. Indexing and search are unaffected;"
    echo "  its deletes of erased sessions' documents and of stale rows fail with 403 while documents match ($N403 such failures in its last 7 days of logs)."
  fi
}

simulate() { # one line per need: PASS/FAIL action resource
  MISSING=""
  while IFS='|' read -r act res pfx; do
    [ -n "$act" ] || continue
    ctx=(); [ -n "$pfx" ] && ctx=(--context-entries "ContextKeyName=s3:prefix,ContextKeyValues=$pfx,ContextKeyType=string")
    [[ "$act" == kms:* ]] && ctx=(--context-entries "ContextKeyName=kms:ViaService,ContextKeyValues=$KMS_VIA,ContextKeyType=string")
    # Bash 3.2 treats an empty array as unset under nounset (macOS's /bin/bash).
    d=$(aws iam simulate-principal-policy --policy-source-arn "$ROLE_ARN" --action-names "$act" --resource-arns "$res" ${ctx[@]+"${ctx[@]}"} \
         --query 'EvaluationResults[0].EvalDecision' --output text 2>&1) || { echo "SIM-ERROR $act :: $(echo "$d" | tail -1)"; SIMFAIL=1; continue; }
    note=""; [ "$act" = s3:GetObject ] && note="  (needed by the conditional sentinel write)"
    [[ "$act" == kms:* ]] && note="  (via $KMS_VIA; the bucket's SSE-KMS key)"
    if [ "$act" = es:ESHttpPost ]; then # the domain access policy can grant this too: the live probe decides
      ES_SIM=$d; echo "INFO  $act  $res  [$d]  (identity policy only; the live search probe below is authoritative)"; continue; fi
    if [ "$d" = allowed ]; then echo "PASS  $act  ${res#arn:aws:s3:::}${pfx:+ (prefix $pfx)}$note"
    else echo "FAIL  $act  ${res#arn:aws:s3:::}${pfx:+ (prefix $pfx)}  [$d]$note"; MISSING="$MISSING $act"; fi
  done <<< "$NEED"
}

if [ "$MODE" = undo-indexer ]; then [ -n "$ES_ARN" ] || die "no OpenSearch SigV4 here"
  [[ "${INDEXER_ROLE_ARN:-}" =~ ^arn:aws[a-z-]*:iam::[0-9]{12}:role/ ]] || die "set INDEXER_ROLE_ARN=<the indexer IAM role ARN printed by the fix run>"
  step "UNDO: remove indices:data/read/scroll* from the indexer FGAC role"; fgac undo "$INDEXER_ROLE_ARN"; echo "Saved $OUT"; exit 0; fi
if [ "$MODE" = undo-fgac ]; then [ -n "$ES_ARN" ] || die "no OpenSearch SigV4 eraser here"; step "UNDO: remove indices:data/read/scroll* from the eraser FGAC role"
  fgac undo; echo "Saved $OUT"; exit 0; fi
if [ "$MODE" = retry-only ]; then RETRY_ONLY=1; MODE=fix; else RETRY_ONLY=0; fi
[ "$RETRY_ONLY" = 1 ] || {
step "2. DIAGNOSE: does the eraser role allow every S3 call the delete makes? (IAM simulation; no changes)"
bucket_encryption
[ "$VER" = Enabled ] || die "bucket versioning is '$VER', the delete needs Enabled"
SIMFAIL=0; simulate
[ "$SIMFAIL" = 1 ] && die "IAM simulation is not allowed for your credentials (needs iam:SimulatePrincipalPolicy)"
key_policy_note
if [ -n "$ES_ARN" ]; then step "2b. DIAGNOSE search (live probe, matches nothing)"; search_probe
  echo "indexer, live:"; indexer_probe
  [ "${DBQ_OK:-1}" = 0 ] && [ "${ES_SIM:-}" != allowed ] && MISSING="$MISSING es:ESHttpPost"; fi
PB=$(aws iam get-role --role-name "$ROLE_NAME" --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text 2>/dev/null)
[ -n "$PB" ] && [ "$PB" != None ] && echo "NOTE: $ROLE_NAME has permissions boundary $PB. Grants added below only work for actions that boundary also allows."

if [ -z "$MISSING" ]; then
  echo; echo "RESULT: the eraser role already allows every delete call."
else
  echo; echo "DIAGNOSIS: the eraser role is missing:$MISSING"
  step "3. FIX: add the missing S3$( [ -n "$KMS_ARN" ] && echo " and KMS") permissions (additive inline policy $FIXNAME)"
  KMS_STMT=""; [ -n "$KMS_ARN" ] && KMS_STMT=',
 {"Sid":"UseSessionBucketKmsKey","Effect":"Allow","Action":["kms:GenerateDataKey","kms:Decrypt"],"Resource":"'"$KMS_ARN"'","Condition":{"StringEquals":{"kms:ViaService":"'"$KMS_VIA"'"}}}'
  ES_STMT=""; [ -n "$ES_ARN" ] && ES_STMT=',
 {"Sid":"DeleteSessionSearchDocuments","Effect":"Allow","Action":"es:ESHttpPost","Resource":"'"$ES_ARN/$SPREFIX-*/_delete_by_query"'"}'
  cat > "$TMPD/policy.json" <<EOF
{"Version":"2012-10-17","Statement":[
 {"Sid":"ListSessionObjectVersions","Effect":"Allow","Action":"s3:ListBucketVersions","Resource":"$B","Condition":{"StringLike":{"s3:prefix":["$ROOT/*"]}}},
 {"Sid":"ReadBucketEraseSettings","Effect":"Allow","Action":["s3:GetBucketVersioning","s3:GetLifecycleConfiguration","s3:GetEncryptionConfiguration"],"Resource":"$B"},
 {"Sid":"WriteSummaryEraseSentinelsConditional","Effect":"Allow","Action":["s3:PutObject","s3:GetObject"],"Resource":"$B/$ROOT/*/summary/*.json.enc"},
 {"Sid":"DeleteSessionObjectVersions","Effect":"Allow","Action":"s3:DeleteObjectVersion","Resource":"$B/$ROOT/*"}$KMS_STMT$ES_STMT]}
EOF
  echo "Policy to add to role $ROLE_NAME:"; sed 's/^/  /' "$TMPD/policy.json"
  if ask "Add this inline policy to $ROLE_NAME now?"; then
    aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name "$FIXNAME" --policy-document "file://$TMPD/policy.json" || die "put-role-policy failed"
    echo "Added. Undo: aws iam delete-role-policy --role-name $ROLE_NAME --policy-name $FIXNAME"
    echo "Waiting 20s for IAM to propagate..."; sleep 20
  else
    echo "Not changed (--check or declined)."; exit 1
  fi
  step "4. VERIFY the grants"
  SIMFAIL=0; simulate
  [ -z "$MISSING" ] || die "still missing:$MISSING (IAM can take a minute; re-run bash erase-fix-v2.sh)"
  if [ -n "$ES_ARN" ]; then echo "search, live:"; search_probe; fi
  [ "${DBQ_OK:-1}" = 1 ] || die "IAM now allows the search delete but the live probe still fails: see SEARCH DIAGNOSIS (domain access policy, FGAC mapping or boundary)"
  echo "RESULT: delete permissions FIXED and verified."
  key_policy_note
fi

if [ "${SCROLL_MISSING:-0}" = 1 ]; then
  step "3b. FIX search: add CLUSTER permission indices:data/read/scroll* to the eraser's OpenSearch FGAC role"
  echo "Signs with your AWS credentials (must be the OpenSearch FGAC master) through a temporary relay pod; changes only that one permission."
  echo "Undo: bash erase-fix-v2.sh --undo-fgac-scroll"
  if ask "Add it now?"; then fgac fix; sleep 3; echo "search, live:"; search_probe; else echo "Not changed."; fi
fi
if [ "${INDEXER_SCROLL_MISSING:-0}" = 1 ]; then
  step "3c. FIX search indexer: add CLUSTER permission indices:data/read/scroll* to the indexer's OpenSearch FGAC role"
  if [ -z "$INDEXER_ARN" ]; then echo "Could not read the indexer's IAM role from the probe; ask the OpenSearch admin to add it to the role mapped to the indexer."
  else
    echo "Indexer IAM role: $INDEXER_ARN. Same signing and relay as 3b; changes only that one permission."
    echo "Undo: INDEXER_ROLE_ARN=$INDEXER_ARN bash erase-fix-v2.sh --undo-indexer-scroll"
    if ask "Add it now?"; then fgac fix "$INDEXER_ARN"; sleep 3; echo "indexer, live:"; indexer_probe; else echo "Not changed."; fi
  fi
fi
}
[ "${SEARCH_OK:-1}" = 1 ] || die "the search probe still fails (see SEARCH DIAGNOSIS above); fix that first, then re-run"

step "5. RETRY the deletes that already failed this way (they are not retried on their own)"
# Read-only listing of failed receipts (ids only), same DB access pattern as erase-receipts.sh.
PGIMG=ghcr.io/cloudnative-pg/postgresql:17-standard-trixie@sha256:ed6923f9ba2399cf9070379a353c710c29ced8a294be73986a2c3dae7e599ce3
Q='BEGIN READ ONLY; SET LOCAL statement_timeout = $$$$10s$$$$; SELECT $$$$R|$$$$||org_id||$$$$|$$$$||workspace_id||$$$$|$$$$||source||$$$$|$$$$||session_id||$$$$|$$$$||actor_kind||$$$$|$$$$||actor_id FROM sessions.session_erasure_receipts WHERE status = $$$$failed$$$$ AND failure->>$$$$code$$$$ = $$$$erase_step_failed$$$$ AND failure->>$$$$step$$$$ IN ($$$$transcriptObjects$$$$,$$$$searchDocuments$$$$) AND updated_at < now() - interval $$$$'"${RETRY_MIN_AGE_MIN:-0}"' minutes$$$$ ORDER BY requested_at; COMMIT;'
kubectl -n "$NS" run erase-failed-list --rm -i --restart=Never --image=$PGIMG --overrides='{"spec":{"restartPolicy":"Never","automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":26,"runAsGroup":26,"seccompProfile":{"type":"RuntimeDefault"}},"volumes":[{"name":"ca","configMap":{"name":"rds-ca"}}],"containers":[{"name":"erase-failed-list","image":"'"$PGIMG"'","stdin":true,"command":["bash","-c","psql \"$U\" -X -At -v ON_ERROR_STOP=1 -c \"$Q\""],"env":[{"name":"Q","value":"'"$Q"'"},{"name":"PGSSLMODE","value":"verify-full"},{"name":"PGSSLROOTCERT","value":"/ca/ca.crt"},{"name":"PGCONNECT_TIMEOUT","value":"15"},{"name":"U","valueFrom":{"secretKeyRef":{"name":"agent-relay-secrets","key":"HOOPDB_MIGRATION_URL"}}}],"securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}},"volumeMounts":[{"name":"ca","mountPath":"/ca","readOnly":true}]}]}}' 2>/dev/null \
  | grep -E '^R\|[A-Za-z0-9._|-]+$' > "$TMPD/failed.txt"
N=$(wc -l < "$TMPD/failed.txt" | tr -d ' ')
echo "failed deletes (erase_step_failed at transcriptObjects or searchDocuments): $N"
[ "$N" -gt 0 ] || { echo "Nothing to retry. New deletes from the web app should now complete."; echo "Saved $OUT"; exit 0; }
cut -d'|' -f5 "$TMPD/failed.txt" | sed 's/^/  session /'
ask "Re-request these $N deletes now (same as clicking Delete again, as the original requester)?" || { echo "Not retried. Delete them again from the web app, or re-run this script."; echo "Saved $OUT"; exit 0; }

cat > "$TMPD/redelete.ts" <<'EOF'
// Re-POSTs each failed delete to the in-pod erase API (new request id, original actor) and waits for the receipt.
const port = process.env.RELAYHISTORY_INGEST_PORT || "8081";
const h = { authorization: "Bearer " + process.env.SESSION_ERASE_API_SECRET, "content-type": "application/json" };
const lines = (await Bun.stdin.text()).split("\n").filter(Boolean);
let ok = 0, bad = 0;
for (const line of lines) {
  const [, org, ws, src, sid, kind, actor] = line.split("|");
  const url = `http://127.0.0.1:${port}/internal/v1/session-erase/organizations/${org}/workspaces/${ws}/sources/${src}/sessions/${sid}`;
  let status = "post_failed", failure = null;
  try {
    const r = await fetch(url, { method: "POST", headers: h, body: JSON.stringify({ requestId: crypto.randomUUID(), actor: { kind, id: actor } }) });
    const b = await r.json().catch(() => ({}));
    status = b.status ?? `http_${r.status}`;
    for (let i = 0; i < 40 && status === "in_progress"; i++) {
      await Bun.sleep(3000);
      const g = await (await fetch(url, { headers: h })).json().catch(() => ({}));
      status = g.status ?? status; failure = g.failure ?? null;
    }
  } catch (e) { status = "error_" + (e?.code ?? "request"); }
  const good = status === "completed" || status === "verified" || status === "erased_unverified";
  good ? ok++ : bad++;
  console.log(`${good ? "OK  " : "FAIL"} session ${sid}: ${status}${failure ? " " + JSON.stringify(failure) : ""}`);
}
console.log(`retried ${lines.length}: ${ok} done, ${bad} not done`);
EOF
kubectl -n "$NS" exec -i "deploy/$DEP" -- sh -c 'cat > /tmp/erase-redelete.ts' < "$TMPD/redelete.ts" || die "could not copy the retry script into $DEP"
kubectl -n "$NS" exec -i "deploy/$DEP" -- sh -c 'bun run /tmp/erase-redelete.ts; rm -f /tmp/erase-redelete.ts' < "$TMPD/failed.txt"
echo
echo "erased_unverified is the expected success status on this release (bytes erased; a background re-check runs later)."
echo "Any FAIL line: send $OUT back."
echo "Saved $OUT"
