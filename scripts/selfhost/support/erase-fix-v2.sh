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
#   Undo: aws iam delete-role-policy --role-name <eraser role> --policy-name agent-relay-session-eraser-fence-v2
# Search step (searchDocuments): with OpenSearch + SigV4 the eraser role signs a _delete_by_query. It needs
# es:ESHttpPost on <domain>/<prefix>-*/_delete_by_query, a domain access policy that admits the role and, with
# fine-grained access control, a security-plugin role mapping for it. Step 2b proves all three LIVE with a
# delete_by_query that matches nothing (random ids), signed by the eraser role from inside the eraser pod.
# Nothing after the search step needs cloud permissions: purge, the not_applicable steps and the unverified
# record are SQL functions whose EXECUTE grants the service checks at startup (it refuses to start without them).
# Step 5 (optional) re-requests the deletes that already failed this way, so nobody has to click them again.
# Failed deletes are NOT retried on their own. Output: erase-fix-v2-<time>.txt (session ids and statuses
# only, never transcript text). Send it back.
set -uo pipefail
NS="${NS:-agent-relay}"
FIXNAME=agent-relay-session-eraser-fence-v2
MODE=fix; [ "${1:-}" = "--check" ] && MODE=check
OUT="erase-fix-v2-$(date +%Y%m%d-%H%M%S).txt"; exec > >(tee "$OUT") 2>&1
die()  { echo; echo "STOP: $*"; echo "Send $OUT back."; exit 1; }
step() { printf '\n==== %s ====\n' "$*"; }
ask()  { [ "$MODE" = check ] && return 1; [ "${ASSUME_YES:-}" = 1 ] && { echo "$1 [auto-yes]"; return 0; }
         printf '%s [y/N] ' "$1"; read -r a </dev/tty; [ "$a" = y ] || [ "$a" = Y ]; }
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

# LIVE search probe: from inside the eraser pod, signed by the eraser role, a _delete_by_query whose filter
# matches nothing (random org/workspace/session ids). Proves IAM, the domain access policy and FGAC mapping.
search_probe() {
  SEARCH_OK=1; [ -n "$ES_ARN" ] || return 0
  cat > "$TMPD/probe.ts" <<'EOF'
import { createOpenSearchSearchIndex } from "/app/packages/pipeline/src/search-index/opensearch.ts";
import { eraserRoleCredentials, sessionEraseRole } from "/app/src/session-erase/aws-role.ts";
const env = process.env, realFetch = globalThis.fetch;
globalThis.fetch = (async (url: any, init?: RequestInit) => {
  const res = await realFetch(url, init); const u = new URL(String(url));
  if (u.host.includes(".es.")) console.log(`  ${init?.method ?? "GET"} ${u.pathname} -> ${res.status} ${res.status >= 300 ? (await res.clone().text()).slice(0, 300).replace(/\s+/g, " ") : ""}`);
  return res; }) as any;
const creds = eraserRoleCredentials(env, sessionEraseRole(env, true)!, { region: env.SESSION_ERASE_S3_REGION!, fetch: globalThis.fetch });
const v = env.SEARCH_INDEX_OPENSEARCH_INDEX_VERSION?.trim();
const os = createOpenSearchSearchIndex({ url: env.SEARCH_INDEX_OPENSEARCH_URL!, indexPrefix: env.SEARCH_INDEX_OPENSEARCH_INDEX_PREFIX, indexVersion: v === "2" ? 2 : 1,
  eraseBothVersions: env.SEARCH_INDEX_OPENSEARCH_ERASE_BOTH_VERSIONS?.trim() === "true",
  auth: { kind: "sigv4", region: env.SEARCH_INDEX_OPENSEARCH_AWS_REGION!, credentials: creds }, requestTimeoutMs: 10_000 });
const id = () => crypto.randomUUID();
try { await os.eraseScope({ orgId: id(), workspaceId: id(), source: "claude", sessionId: id(), sessionIds: [id()] } as any); console.log("SEARCH-PROBE PASS"); }
catch (e: any) { console.log("SEARCH-PROBE FAIL", e?.code ?? "", e?.reason ?? "", String(e?.message ?? e).slice(0, 200)); }
process.exit(0);
EOF
  kubectl -n "$NS" exec -i "deploy/$DEP" -- sh -c 'cat > /tmp/erase-search-probe.ts' < "$TMPD/probe.ts" || { echo "SEARCH-PROBE could not copy into $DEP"; SEARCH_OK=0; return; }
  P=$(kubectl -n "$NS" exec "deploy/$DEP" -- sh -c 'cd /app && bun run /tmp/erase-search-probe.ts; rm -f /tmp/erase-search-probe.ts' 2>&1)
  echo "$P"; echo "$P" | grep -q "SEARCH-PROBE PASS" || SEARCH_OK=0
  if [ "$SEARCH_OK" = 0 ]; then
    if echo "$P" | grep -q "security_exception"; then
      echo "SEARCH DIAGNOSIS: fine-grained access control has no mapping for the eraser role. An OpenSearch admin must map"
      echo "  backend role $ROLE_ARN to a role allowing indices:data/write/delete/byquery and indices:data/read/search on $SPREFIX-*"
      echo "  (Dashboards > Security > Roles, or PUT _plugins/_security/api/rolesmapping/<role>). This script cannot do that."
    elif echo "$P" | grep -qi "not authorized to perform\|explicit deny\|-> 403"; then
      echo "SEARCH DIAGNOSIS: IAM or the domain access policy refuses the eraser role (es:ESHttpPost on $SPREFIX-*/_delete_by_query)."
      echo "  If the IAM check above PASSES, the domain access policy of $ES_DOMAIN must admit $ROLE_ARN."
    elif echo "$P" | grep -q "index_not_found"; then
      echo "SEARCH DIAGNOSIS: index $SPREFIX-transcript-events does not exist; check SEARCH_INDEX_OPENSEARCH_INDEX_PREFIX and the indexer."
    fi
  fi
}

simulate() { # one line per need: PASS/FAIL action resource
  MISSING=""
  while IFS='|' read -r act res pfx; do
    [ -n "$act" ] || continue
    ctx=(); [ -n "$pfx" ] && ctx=(--context-entries "ContextKeyName=s3:prefix,ContextKeyValues=$pfx,ContextKeyType=string")
    d=$(aws iam simulate-principal-policy --policy-source-arn "$ROLE_ARN" --action-names "$act" --resource-arns "$res" "${ctx[@]}" \
         --query 'EvaluationResults[0].EvalDecision' --output text 2>&1) || { echo "SIM-ERROR $act :: $(echo "$d" | tail -1)"; SIMFAIL=1; continue; }
    note=""; [ "$act" = s3:GetObject ] && note="  (needed by the conditional sentinel write)"
    if [ "$act" = es:ESHttpPost ]; then # the domain access policy can grant this too: the live probe decides
      ES_SIM=$d; echo "INFO  $act  $res  [$d]  (identity policy only; the live search probe below is authoritative)"; continue; fi
    if [ "$d" = allowed ]; then echo "PASS  $act  ${res#arn:aws:s3:::}${pfx:+ (prefix $pfx)}$note"
    else echo "FAIL  $act  ${res#arn:aws:s3:::}${pfx:+ (prefix $pfx)}  [$d]$note"; MISSING="$MISSING $act"; fi
  done <<< "$NEED"
}

step "2. DIAGNOSE: does the eraser role allow every S3 call the delete makes? (IAM simulation; no changes)"
SIMFAIL=0; simulate
[ "$SIMFAIL" = 1 ] && die "IAM simulation is not allowed for your credentials (needs iam:SimulatePrincipalPolicy)"
ENC=$(aws s3api get-bucket-encryption --bucket "$BUCKET" --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm' --output text 2>&1)
VER=$(aws s3api get-bucket-versioning --bucket "$BUCKET" --query Status --output text 2>&1)
echo "bucket versioning: $VER   default encryption: $ENC"
[[ "$ENC" == aws:kms* ]] && die "bucket default encryption is SSE-KMS; the delete refuses KMS buckets and IAM grants will NOT fix it"
[ "$VER" = Enabled ] || die "bucket versioning is '$VER', the delete needs Enabled"
if [ -n "$ES_ARN" ]; then step "2b. DIAGNOSE search (live probe, matches nothing)"; search_probe
  [ "$SEARCH_OK" = 0 ] && [ "${ES_SIM:-}" != allowed ] && MISSING="$MISSING es:ESHttpPost"; fi
PB=$(aws iam get-role --role-name "$ROLE_NAME" --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text 2>/dev/null)
[ -n "$PB" ] && [ "$PB" != None ] && echo "NOTE: $ROLE_NAME has permissions boundary $PB. Grants added below only work for actions that boundary also allows."

if [ -z "$MISSING" ]; then
  echo; echo "RESULT: the eraser role already allows every delete call."
else
  echo; echo "DIAGNOSIS: the eraser role is missing:$MISSING"
  step "3. FIX: add the missing S3 permissions (additive inline policy $FIXNAME)"
  ES_STMT=""; [ -n "$ES_ARN" ] && ES_STMT=',
 {"Sid":"DeleteSessionSearchDocuments","Effect":"Allow","Action":"es:ESHttpPost","Resource":"'"$ES_ARN/$SPREFIX-*/_delete_by_query"'"}'
  cat > "$TMPD/policy.json" <<EOF
{"Version":"2012-10-17","Statement":[
 {"Sid":"ListSessionObjectVersions","Effect":"Allow","Action":"s3:ListBucketVersions","Resource":"$B","Condition":{"StringLike":{"s3:prefix":["$ROOT/*"]}}},
 {"Sid":"ReadBucketEraseSettings","Effect":"Allow","Action":["s3:GetBucketVersioning","s3:GetLifecycleConfiguration","s3:GetEncryptionConfiguration"],"Resource":"$B"},
 {"Sid":"WriteSummaryEraseSentinelsConditional","Effect":"Allow","Action":["s3:PutObject","s3:GetObject"],"Resource":"$B/$ROOT/*/summary/*.json.enc"},
 {"Sid":"DeleteSessionObjectVersions","Effect":"Allow","Action":"s3:DeleteObjectVersion","Resource":"$B/$ROOT/*"}$ES_STMT]}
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
  [ "${SEARCH_OK:-1}" = 1 ] || die "IAM now allows the search delete but the live probe still fails: see SEARCH DIAGNOSIS (domain access policy, FGAC mapping or boundary)"
  echo "RESULT: delete permissions FIXED and verified."
fi

[ "${SEARCH_OK:-1}" = 1 ] || die "the search probe still fails (see SEARCH DIAGNOSIS above); fix that first, then re-run"

step "5. RETRY the deletes that already failed this way (they are not retried on their own)"
# Read-only listing of failed receipts (ids only), same DB access pattern as erase-receipts.sh.
PGIMG=ghcr.io/cloudnative-pg/postgresql:17-standard-trixie@sha256:ed6923f9ba2399cf9070379a353c710c29ced8a294be73986a2c3dae7e599ce3
Q='BEGIN READ ONLY; SET LOCAL statement_timeout = $$$$10s$$$$; SELECT $$$$R|$$$$||org_id||$$$$|$$$$||workspace_id||$$$$|$$$$||source||$$$$|$$$$||session_id||$$$$|$$$$||actor_kind||$$$$|$$$$||actor_id FROM sessions.session_erasure_receipts WHERE status = $$$$failed$$$$ AND failure->>$$$$code$$$$ = $$$$erase_step_failed$$$$ AND failure->>$$$$step$$$$ IN ($$$$transcriptObjects$$$$,$$$$searchDocuments$$$$) ORDER BY requested_at; COMMIT;'
kubectl -n "$NS" run erase-failed-list --rm -i --restart=Never --image="$PGIMG" --overrides='{"spec":{"restartPolicy":"Never","automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":26,"runAsGroup":26,"seccompProfile":{"type":"RuntimeDefault"}},"volumes":[{"name":"ca","configMap":{"name":"rds-ca"}}],"containers":[{"name":"erase-failed-list","image":"'"$PGIMG"'","stdin":true,"command":["bash","-c","psql \"$U\" -X -At -v ON_ERROR_STOP=1 -c \"$Q\""],"env":[{"name":"Q","value":"'"$Q"'"},{"name":"PGSSLMODE","value":"verify-full"},{"name":"PGSSLROOTCERT","value":"/ca/ca.crt"},{"name":"PGCONNECT_TIMEOUT","value":"15"},{"name":"U","valueFrom":{"secretKeyRef":{"name":"agent-relay-secrets","key":"HOOPDB_MIGRATION_URL"}}}],"securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}},"volumeMounts":[{"name":"ca","mountPath":"/ca","readOnly":true}]}]}}' 2>/dev/null \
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
