#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034,SC2012  # expect strings are eval'd later; ls -d of known names
# Offline tests for agent-relay-doctor.sh: no cluster, no AWS, no network.
# Stubs stand in for kubectl, helm, aws and curl; the stub kubectl serves
# fixtures per scenario and records every call, so the tests can check what
# the doctor read, which pods it created (and deleted) and what it wrote.
# Run: bash scripts/selfhost/doctor/tests/doctor.sh
#      DOCTOR_TEST_BASH=/bin/bash bash scripts/selfhost/doctor/tests/doctor.sh   (macOS bash 3.2)
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
DOCTOR="$HERE/../agent-relay-doctor.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
t_ok()  { echo "PASS  $*"; PASS=$((PASS+1)); }
t_bad() { echo "FAIL  $*"; FAIL=$((FAIL+1)); }
expect() { if eval "$2"; then t_ok "$1"; else t_bad "$1"; fi; }
B="${DOCTOR_TEST_BASH:-bash}"

OLD_RC=sha256:da548a1be9b4b9116fa9a6a7ef191a1fdf1f1f122f8db925b5b5986b8ca45a03
NEW_RC=sha256:a0d6e0f9fe18e0a51de80522a56c71e13727ffe67428742f86edea5fd32478da
SP=sha256:10848c5ea79c560da22de3a1b381310946f3ac98c8b2c302c54dbe14684c68c8
CAST=sha256:33ada5ffc7984c5d3d145d8b8758f91ef8e126fe76f33d89de21c11775a9bd4d
WEB=sha256:26a88b8645f481874bb93a6bed8d1f05d5713bfb1ee8e02a72d26711256f1996
ACCT=123456789012

mkdir -p "$T/bin"
# ---- stub kubectl: fixtures from $FX, calls logged to $FX/kubectl.log ------------
cat > "$T/bin/kubectl" <<'X'
#!/usr/bin/env bash
a="$*"; printf '%s\n' "$a" >> "$FX/kubectl.log"
[ -e "$FX/unreachable" ] && { echo "Unable to connect to the server: dial tcp: i/o timeout" >&2; exit 1; }
case "$a" in
  "config current-context") echo "arn:aws:eks:us-west-2:123456789012:cluster/stub"; exit 0 ;;
  *"get --raw /version"*) echo '{"major":"1"}' ;;
  *" get namespace "*) echo "namespace/agent-relay" ;;
  *"get deploy -o go-template"*) cat "$FX/deployments.tsv" ;;
  *"get pods -o go-template"*) cat "$FX/pods.tsv" ;;
  *"get jobs -o go-template"*) cat "$FX/jobs.tsv" ;;
  *"get events"*) : ;;
  *"get configmap rds-ca"*) [ -e "$FX/no-ca" ] && exit 1; echo "configmap/rds-ca" ;;
  *"get secret agent-relay-secrets"*) printf 'HOOPDB_MIGRATION_URL\nHOOPDB_URL\ndatabase-migrations-url\ndatabase-url\n' ;;
  *"get ingress"*) printf 'ar.example.org\napi.ar.example.org\ncast.ar.example.org\n' ;;
  *"get svc "*) echo 80 ;;
  *"readinessProbe.httpGet.path"*) echo /healthz ;;
  *"serviceAccountName"*) echo agent-relay-session-ingest-api ;;
  *"spec.selector.matchLabels"*) d="${a#*get deploy }"; echo "app=${d%% *}," ;;
  *"get deploy "*"{{range .spec.template.spec.containers}}{{range .env}}"*)
    d="${a#*get deploy }"; d="${d%% *}"
    for n in SESSION_ERASE_AWS_ROLE_ARN SESSION_ERASE_S3_BUCKET SESSION_ERASE_S3_REGION SESSION_ERASE_KEY_ROOT SESSION_ERASE_WORKER_TRANSITION; do
      case "$a" in *"\"$n\""*) grep "^$d $n=" "$FX/env.txt" 2>/dev/null | head -1 | cut -d= -f2- ;; esac
    done ;;
  *" logs -l app="*) d="${a#* logs -l app=}"; d="${d%% *}"; cat "$FX/logs/$d.log" 2>/dev/null ;;
  *" create -f "*) f="${a##* -f }"; n="$(sed -n 's/.*"name":"\(agent-relay-doctor-[a-z0-9]*-[0-9]*\)".*/\1/p' "$f" | head -1)"
    cp "$f" "$FX/pod-$(echo "$n" | cut -d- -f4).json"; echo "pod/$n created" ;;
  *" get pod agent-relay-doctor-"*)
    [ -e "$FX/pods-hang" ] && { echo "Pending"; exit 0; }; echo "Succeeded" ;;
  *" logs agent-relay-doctor-"*) k="${a#* logs agent-relay-doctor-}"; k="${k%%-*}"; cat "$FX/pod-$k.out" 2>/dev/null ;;
  *" delete pod "*) : ;;
  *) : ;;
esac
exit 0
X
cat > "$T/bin/helm" <<'X'
#!/usr/bin/env bash
a="$*"; printf '%s\n' "$a" >> "$FX/helm.log"
case "$a" in
  *" list "*) printf '[{"name":"agent-relay","namespace":"agent-relay","revision":"8","status":"deployed","chart":"agent-relay-%s","app_version":"0.1.0"}]\n' "$(cat "$FX/chart")" ;;
  *" history "*) printf 'REVISION\tSTATUS\n8\tdeployed\n' ;;
  *" upgrade "*"--dry-run=server"*)
    d="${a##*relay-control.image.digest=}"; d="${d%% *}"
    printf 'kind: Secret\nstringData:\n  password: hunter2-rendered-secret\n---\nkind: Deployment\n        image: "ghcr.io/agentworkforce/relay-control@%s"\n' "$d" ;;
esac
X
cat > "$T/bin/aws" <<'X'
#!/usr/bin/env bash
a="$*"; printf '%s\n' "$a" >> "$FX/aws.log"
[ -e "$FX/no-aws-creds" ] && { echo "Unable to locate credentials" >&2; exit 255; }
case "$a" in
  "sts get-caller-identity"*) printf '123456789012\tarn:aws:iam::123456789012:user/op\n' ;;
  *"describe-db-instances"*) echo "agent-relay-control" ;;
  *"describe-db-clusters"*) echo "" ;;
  *"describe-db-snapshots"*) printf 'rds:agent-relay-control-2020-01-01\t2020-01-01T00:00:00.000Z\tavailable\n' ;;
esac
X
cat > "$T/bin/curl" <<'X'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FX/curl.log"
[ -e "$FX/offline" ] && { echo "curl: (6) Could not resolve host" >&2; printf 000; exit 6; }
printf 200
X
chmod +x "$T/bin/"*

# ---- fixtures -------------------------------------------------------------------
# scenario <dir> <relay-control digest>: a healthy install on the expected release.
scenario() {
  local fx="$1" rc="$2"
  mkdir -p "$fx/logs"
  echo 0.7.129 > "$fx/chart"
  printf '%s\t1\t1\tghcr.io/agentworkforce/relay-control@%s \n' relay-control "$rc" > "$fx/deployments.tsv"
  printf '%s\t1\t1\tghcr.io/agentworkforce/relaycast-self-host@%s \n' relaycast "$CAST" >> "$fx/deployments.tsv"
  printf '%s\t1\t1\tghcr.io/agentworkforce/relay-webapp@%s \n' relay-webapp "$WEB" >> "$fx/deployments.tsv"
  for d in agent-relay-ingest-edge agent-relay-read-api agent-relay-search-indexer; do
    printf '%s\t1\t1\tghcr.io/agentworkforce/sessions-pipeline@%s \n' "$d" "$SP" >> "$fx/deployments.tsv"; done
  printf 'agent-relay-worker-session-metadata-indexer\t0\t0\tghcr.io/agentworkforce/sessions-pipeline@%s \n' "$SP" >> "$fx/deployments.tsv"
  awk -F'\t' '$2>0 {split($4, i, "@"); printf "%s-abc-123\tRunning\tc:ready=true,restarts=0,imageID=%s \n", $1, i[2]}' "$fx/deployments.tsv" > "$fx/pods.tsv"
  printf 'relay-control-migrate-1\tactive=0\tsucceeded=1\tfailed=0\tstart=2026-12-10T00:00:00Z\n' > "$fx/jobs.tsv"
  cat > "$fx/env.txt" <<EOF
agent-relay-ingest-edge SESSION_ERASE_AWS_ROLE_ARN=arn:aws:iam::$ACCT:role/eraser
agent-relay-ingest-edge SESSION_ERASE_S3_BUCKET=sessions-$ACCT
agent-relay-ingest-edge SESSION_ERASE_S3_REGION=us-west-2
agent-relay-ingest-edge SESSION_ERASE_KEY_ROOT=96bulls
agent-relay-ingest-edge SESSION_ERASE_WORKER_TRANSITION=1
EOF
  cat > "$fx/pod-cdb.out" <<EOF
HOST|ctl.abc123.us-west-2.rds.amazonaws.com
SERVER|170009
LEDGER|112|0112_password_reset_link_organization.sql
M0113|$([ "$rc" = "$NEW_RC" ] && echo 1 || echo 0)
FLOW|0
CORE|3
WS|11111111-2222-3333-4444-555555555555
DONE
EOF
  cat > "$fx/pod-sdb.out" <<'EOF'
DIGEST_ROLE|nologin
BRIEF_LIVE|0
NARRATIVES|0
COLLISIONS|0
MODE|worker_transition
REC|completed|-|4|2026-12-10T10:00:00Z
RWS|11111111-2222-3333-4444-555555555555|completed|4
DONE
EOF
  cat > "$fx/pod-s3.out" <<EOF
POD_ID|arn:aws:sts::$ACCT:assumed-role/pod/x
ASSUME|PASS
ERASER_ID|arn:aws:sts::$ACCT:assumed-role/eraser/agent-relay-doctor
CHK|PASS|s3:GetBucketVersioning
CHK|PASS|s3:GetLifecycleConfiguration
CHK|PASS|s3:GetEncryptionConfiguration
VERSIONING|Enabled
ENCRYPTION|AES256
OBJECT_LOCK|none
DONE
EOF
  cat > "$fx/pod-http.out" <<'EOF'
HTTP|api|http://relay-control.agent-relay.svc.cluster.local:80/healthz|HTTP/1.1 200 OK
HTTP|site|http://relay-webapp.agent-relay.svc.cluster.local:80/healthz|HTTP/1.1 200 OK
HTTP|cast|http://relaycast.agent-relay.svc.cluster.local:80/healthz|HTTP/1.1 200 OK
DONE
EOF
  cat > "$fx/logs/agent-relay-ingest-edge.log" <<'EOF'
{"ts":"2026-12-10T20:00:00Z","message":"session ingest","route":"delivery.batches","status":202,"outcome":"accepted","client_version":"2026.12.7","client_os":"windows"}
{"ts":"2026-12-10T20:01:00Z","message":"session ingest","route":"operator.session_erase","status":404,"outcome":"erasure_not_found"}
EOF
  cat > "$fx/logs/agent-relay-read-api.log" <<'EOF'
{"ts":"2026-12-10T20:00:00Z","status":200,"reason":"turns_served"}
EOF
  cat > "$fx/logs/relay-control.log" <<'EOF'
[selfhost-api] listening {
  host: '0.0.0.0',
  signIn: {
    smtp: true,
  },
}
[selfhost-mcp] claude attestation handoff take {
  tool: 'send_relay_message',
  outcome: 'hit'
}
EOF
  : > "$fx/logs/relaycast.log"
  echo '{"message":"pipeline consumer tick","failed":0}' > "$fx/logs/agent-relay-search-indexer.log"
}

run_doctor() { # <fx> [args...] -> $FX/out (stderr+stdout), $FX/rc, $FX/bundle
  local fx="$1"; shift
  mkdir -p "$fx/out-dir"
  ( cd "$fx" && FX="$fx" PATH="$T/bin:$PATH" DOCTOR_STRICT=1 DOCTOR_POD_WAIT="${POD_WAIT:-6}" DOCTOR_POD_POLL=1 \
      HELM_CHART=/somewhere/local.tgz NAMESPACE=wrong-ns RELEASE=wrong-rel WS=bogus \
      "$B" "$DOCTOR" --out "$fx/out-dir" "$@" > "$fx/out" 2>&1 ); echo $? > "$fx/rc"
  ls -d "$fx"/out-dir/agent-relay-doctor-*/ 2>/dev/null | head -1 | sed 's#/$##' > "$fx/bundle"
}
st() { awk -F'\t' -v i="$2" '$0 ~ "\"id\":\""i"\"" {print}' "$(cat "$1/bundle")/results.json" | sed -n 's/.*"status":"\([^"]*\)".*/\1/p' | head -1; }
summ() { cat "$(cat "$1/bundle")/summary.txt"; }

# ---- 1. healthy install on the expected release ------------------------------------
H="$T/healthy"; scenario "$H" "$NEW_RC"; run_doctor "$H"
expect "healthy: exit 0" '[ "$(cat "$H/rc")" = 0 ]'
expect "healthy: no FAIL in summary" '! grep -q "^FAIL " <(summ "$H")'
expect "healthy: relay-control on the fixed image passes" '[ "$(st "$H" inv.relay-control)" = PASS ]'
expect "healthy: 0113 applied passes" '[ "$(st "$H" cdb.0113)" = PASS ]'
expect "healthy: workspace discovered from the Control DB (all-digit UUID group not taken for an account id)" 'grep -q "workspace: 11111111-2222-3333-4444-555555555555" <(summ "$H")'
expect "healthy: results.json is valid JSON" 'python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$(cat "$H/bundle")/results.json"'
expect "healthy: .tgz written next to the folder" '[ -f "$(cat "$H/bundle").tgz" ]'
expect "healthy: no upgrade dry-run when not needed" '! grep -q "dry-run" "$H/helm.log"'
expect "healthy: inherited NAMESPACE/RELEASE/HELM_CHART ignored" '! grep -q "wrong-ns" "$H/kubectl.log" && ! grep -q "wrong-rel\|/somewhere/local.tgz" "$H/helm.log"'
expect "healthy: every created pod deleted by run label" 'grep -q "delete pod -l agent-relay-doctor/run=" "$H/kubectl.log"'
expect "healthy: pods time-boxed at 60s" 'grep -q "\"activeDeadlineSeconds\":60" "$H/pod-cdb.json"'
expect "healthy: psql pods read-only + verify-full" 'grep -q "default_transaction_read_only=on" "$H/pod-sdb.json" && grep -q "verify-full" "$H/pod-sdb.json"'
expect "healthy: DB URL only via secretKeyRef" 'grep -q "\"secretKeyRef\":{\"name\":\"agent-relay-secrets\",\"key\":\"database-migrations-url\"}" "$H/pod-cdb.json"'
expect "healthy: every \$ in pod scripts escaped as \$\$" '! grep -o "[^$]\$[a-zA-Z({]" "$H/pod-sdb.json" | grep -q .'
expect "healthy: pod specs are valid JSON" 'for f in "$H"/pod-*.json; do python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$f" || exit 1; done'
expect "healthy: kubectl only reads (no apply/patch/edit/scale/rollout)" '! grep -E "(^| )(apply|patch|edit|scale|rollout|annotate|label|exec) " "$H/kubectl.log"'
expect "healthy: helm only reads" '! grep -v -E "^-n agent-relay (list|history) |--dry-run=server" "$H/helm.log" | grep -q .'

# ---- 2. the broken install (every known failure) ------------------------------------
X="$T/broken"; scenario "$X" "$OLD_RC"
sed -i.bak 's/^DIGEST_ROLE|nologin/DIGEST_ROLE|login/; s/^NARRATIVES|0/NARRATIVES|3/' "$X/pod-sdb.out"
cat >> "$X/pod-sdb.out" <<'EOF'
REC|failed|{"step": "transcriptObjects", "code": "AccessDenied", "retryable": false}|7|2026-12-10T21:00:00Z
EOF
sed -i.bak 's/^REC|completed.*$//' "$X/pod-sdb.out"; printf 'REC|completed|-|4|2026-12-09T10:00:00Z\n' >> "$X/pod-sdb.out"
# move the failed line first (newest), as the query orders by max(requested_at) desc
{ grep '^REC|failed' "$X/pod-sdb.out"; grep -v '^REC|failed' "$X/pod-sdb.out"; } > "$X/s" && mv "$X/s" "$X/pod-sdb.out"
sed -i.bak 's/^ENCRYPTION|AES256/ENCRYPTION|aws:kms/' "$X/pod-s3.out"
cat > "$X/logs/agent-relay-ingest-edge.log" <<'EOF'
{"ts":"2026-12-10T20:00:00Z","route":"delivery.batches","status":202,"outcome":"accepted","client_version":"2026.12.5","client_os":"windows"}
{"ts":"2026-12-10T20:05:00Z","route":"ingest.auth","status":401,"outcome":"invalid_token","client_version":"2026.12.5","client_os":"windows","note":"Bearer abc.def.ghi"}
EOF
cat > "$X/logs/agent-relay-read-api.log" <<'EOF'
{"status":501,"reason":"agent_filter_not_ready"}
{"status":200,"reason":"turns_served"}
EOF
cat > "$X/logs/relay-control.log" <<'EOF'
[selfhost-mcp] relay operation failed {
  operation: 'list_agents',
  status: 400
}
[selfhost-mcp] claude attestation handoff take {
  tool: 'list_relay_agents',
  outcome: 'unattested'
}
[selfhost-api] smtp send failed Error: Invalid login: 535 5.7.3 Authentication unsuccessful password=hunter2
EOF
echo 'Invalid agent list query' > "$X/logs/relaycast.log"
echo '{"level":"error","message":"opensearch bulk failed","status":403,"error":"security_exception"}' > "$X/logs/agent-relay-search-indexer.log"
run_doctor "$X"
expect "broken: exit 1" '[ "$(cat "$X/rc")" = 1 ]'
expect "broken: old relay-control FAIL with the upgrade command" '[ "$(st "$X" inv.relay-control)" = FAIL ] && grep -q "set-string relay-control.image.digest=$NEW_RC" <(summ "$X")'
expect "broken: digest role LOGIN FAIL with ALTER ROLE fix" '[ "$(st "$X" sdb.digest-role)" = FAIL ] && grep -q "ALTER ROLE bulls96_digest_narrative NOLOGIN" <(summ "$X")'
expect "broken: cached narratives are an erase blocker" '[ "$(st "$X" sdb.erase-blockers)" = FAIL ]'
expect "broken: newest delete failed -> FAIL with reason" '[ "$(st "$X" sdb.receipts)" = FAIL ] && grep -q "transcriptObjects" <(summ "$X")'
expect "broken: aws:kms bucket encryption FAIL" '[ "$(st "$X" s3.encryption)" = FAIL ]'
expect "broken: refused latest upload FAIL" '[ "$(st "$X" ingest.uploads)" = FAIL ]'
expect "broken: desktop below 2026.12.7 WARN" '[ "$(st "$X" desktop.clients)" = WARN ] && grep -q "2026.12.5" <(summ "$X")'
expect "broken: agent_filter_not_ready FAIL" '[ "$(st "$X" readapi.agent-search)" = FAIL ]'
expect "broken: list_agents 400 FAIL" '[ "$(st "$X" rc.list-agents)" = FAIL ]'
expect "broken: unattested-only chat identity FAIL" '[ "$(st "$X" rc.attestation)" = FAIL ]'
expect "broken: SMTP 535 FAIL" '[ "$(st "$X" rc.smtp)" = FAIL ]'
expect "broken: relaycast Invalid agent list query FAIL" '[ "$(st "$X" relaycast.errors)" = FAIL ]'
expect "broken: OpenSearch 403 FAIL" '[ "$(st "$X" search.indexer)" = FAIL ]'
expect "broken: upgrade dry-run renders the fix" '[ "$(st "$X" upgrade.dry-run)" = PASS ]'
expect "broken: stale snapshot WARN with the snapshot command" '[ "$(st "$X" upgrade.backup)" = WARN ] && grep -q "create-db-snapshot" <(summ "$X")'
BX="$(cat "$X/bundle")"
expect "redaction: no AWS account id anywhere in the bundle" '! grep -r "$ACCT" "$BX" "$BX.tgz" >/dev/null 2>&1 && ! tar -xzOf "$BX.tgz" | grep -q "$ACCT"'
expect "redaction: no password or bearer token" '! grep -r -E "hunter2|abc\.def\.ghi" "$BX" >/dev/null'
expect "redaction: the rendered dry-run manifest is not kept" '! grep -r "rendered-secret" "$BX" >/dev/null'
expect "redaction: context ARN account redacted" 'grep -q "eks:us-west-2:<acct>:cluster/stub" <(summ "$X")'

# ---- 3. unreachable cluster: still a bundle, never a crash ----------------------------
U="$T/unreach"; scenario "$U" "$NEW_RC"; touch "$U/unreachable"; run_doctor "$U"
expect "unreachable: exit 1 with pre.cluster FAIL" '[ "$(cat "$U/rc")" = 1 ] && [ "$(st "$U" pre.cluster)" = FAIL ]'
expect "unreachable: summary still written" 'grep -q "RESULT: " <(summ "$U")'
expect "unreachable: no pods created" '! grep -q " create -f " "$U/kubectl.log"'

# ---- 4. missing prerequisites become N/A with a reason ---------------------------------
N="$T/noprereq"; scenario "$N" "$NEW_RC"; touch "$N/no-ca" "$N/no-aws-creds" "$N/offline"; run_doctor "$N"
expect "no rds-ca: DB checks N/A with the reason" '[ "$(st "$N" cdb.reach)" = "N/A" ] && grep -q "rds-ca is missing" <(summ "$N")'
expect "no aws creds: pre.aws N/A" '[ "$(st "$N" pre.aws)" = "N/A" ]'
expect "site unreachable from this machine: WARN, not FAIL" '[ "$(st "$N" probe.external.site)" = WARN ]'
expect "no prerequisites: exit 0 (N/A is not a failure)" '[ "$(cat "$N/rc")" = 0 ]'

# ---- 5. a pod that never finishes is time-boxed and deleted ------------------------------
P="$T/hang"; scenario "$P" "$NEW_RC"; touch "$P/pods-hang"; POD_WAIT=2 run_doctor "$P"
expect "hung pod: N/A with time-box reason" '[ "$(st "$P" cdb.reach)" = "N/A" ] && grep -q "60s time box" <(summ "$P")'
expect "hung pod: deleted by name" 'grep -q "delete pod agent-relay-doctor-cdb-" "$P/kubectl.log"'

# ---- 6. TERM mid-run: pods deleted, partial bundle written -------------------------------
I="$T/interrupt"; scenario "$I" "$NEW_RC"; touch "$I/pods-hang"; mkdir -p "$I/out-dir"
( cd "$I" && FX="$I" PATH="$T/bin:$PATH" DOCTOR_POD_WAIT=60 DOCTOR_POD_POLL=1 exec "$B" "$DOCTOR" --out "$I/out-dir" > "$I/out" 2>&1 ) &
DP=$!
for _ in $(seq 40); do grep -q " create -f " "$I/kubectl.log" 2>/dev/null && break; sleep 0.5; done
sleep 1; kill -TERM "$DP" 2>/dev/null; wait "$DP"; echo $? > "$I/rc"
ls -d "$I"/out-dir/agent-relay-doctor-*/ 2>/dev/null | head -1 | sed 's#/$##' > "$I/bundle"
expect "TERM: exit 130" '[ "$(cat "$I/rc")" = 130 ]'
expect "TERM: pods deleted by run label" 'grep -q "delete pod -l agent-relay-doctor/run=" "$I/kubectl.log"'
expect "TERM: partial bundle says interrupted" 'grep -q "run.interrupted" <(summ "$I")'

# ---- 7. usage errors --------------------------------------------------------------------
expect "bad --since is a usage error (exit 2)" '"$B" "$DOCTOR" --since "3h; rm -rf /" >/dev/null 2>&1; [ $? = 2 ]'
expect "bad --workspace is a usage error (exit 2)" '"$B" "$DOCTOR" --workspace "x\$(id)" >/dev/null 2>&1; [ $? = 2 ]'

# ---- shellcheck --------------------------------------------------------------------------
if command -v shellcheck >/dev/null 2>&1; then
  expect "shellcheck agent-relay-doctor.sh" 'shellcheck "$DOCTOR"'
  expect "shellcheck tests/doctor.sh" 'shellcheck "$0"'
fi

echo; echo "doctor tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
