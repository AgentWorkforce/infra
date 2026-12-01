#!/usr/bin/env bash
# Scenario (c): PostgreSQL 15 is refused in one line, by the repair hook (the
# customer state) and by the db-guard check (dedicated logins on PG15):
#   PostgreSQL 15 found; HoopDb needs 16+; create a PostgreSQL 16/17 instance and point the Secrets at it
# Replaces the fake RDS with a PostgreSQL 15 one (same hostname).
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"
OUT="${OUT:-$W/repair-c}"; rm -rf "$OUT"; mkdir -p "$OUT"
LINE='PostgreSQL 15 found; HoopDb needs 16+; create a PostgreSQL 16/17 instance and point the Secrets at it'
helm --kube-context "$KCTX" uninstall agent-relay -n agent-relay --wait --timeout 5m >/dev/null 2>&1 || true
docker rm -f "$PG_CONTAINER" >/dev/null 2>&1; rm -rf "$W/pg"
PG_MAJOR=15 bash "$D/01-infra.sh" >"$OUT/infra.txt" 2>&1 || { tail -20 "$OUT/infra.txt"; echo "FAIL infra"; exit 1; }
check "the fake RDS now runs PostgreSQL 15" '[[ "$(docker exec "$PG_CONTAINER" psql -X -At -U rdsadmin -d postgres -c "show server_version_num")" == 15* ]]'
bash "$D/reset-customer-state.sh" >/dev/null

# c1: the customer state, the flag on: the repair hook refuses before any change.
snapshot "$OUT/before"
follow_job agent-relay-db-repair "$OUT/repair.log"
helm_ar upgrade --install --set databaseGuard.repair.enabled=true --timeout 10m >"$OUT/helm-repair.txt" 2>&1; rc=$?
sleep 2; k logs job/agent-relay-db-repair >"$OUT/repair.log" 2>&1 || true
cat "$OUT/repair.log"
check "c1: helm upgrade with the flag fails on PostgreSQL 15" '[[ $rc != 0 ]]'
check "c1: the repair hook says it in one line" 'grep -qxF "AR_DB_REPAIR: $LINE" "$OUT/repair.log"'
check "c1: the Pod termination message is that line" \
  'k get pods -l job-name=agent-relay-db-repair -o jsonpath="{.items[0].status.containerStatuses[0].state.terminated.message}" | grep -qF "$LINE"'
check "c1: nothing was created on the server" \
  '[[ "$(docker exec "$PG_CONTAINER" psql -X -At -U rdsadmin -d postgres -c "select count(*) from pg_roles where rolname in ('"'"'hoopdb_owner'"'"','"'"'control_owner'"'"','"'"'relaycast_owner'"'"')")" == 0 ]]'
snapshot "$OUT/after"
python3 "$D/compare.py" "$OUT/before" "$OUT/after" identical; check "c1: no Secret changed (all five: key names and every value)" '[[ $? == 0 ]]'

# c2: dedicated logins (no master) on PostgreSQL 15, the flag off: the db-guard check refuses.
helm --kube-context "$KCTX" uninstall agent-relay -n agent-relay --wait >/dev/null 2>&1 || true
k delete job --all >/dev/null 2>&1 || true
pw="$(openssl rand -hex 24)"
for r in control_owner control_api_runtime relaycast_owner relaycast_runtime hoopdb_owner sessions_pipeline_runtime bulls96_read_api bulls96_session_ingest search_consumer_runtime; do
  docker exec "$PG_CONTAINER" psql -X -q -U rdsadmin -d postgres -c "CREATE ROLE $r LOGIN PASSWORD '$pw'" >/dev/null
done
u() { printf 'postgresql://%s:%s@%s:5432/%s?sslmode=verify-full' "$1" "$pw" "$RDS_HOST" "$2"; }
j() { printf '{"%s":"%s"}' "$1" "$2"; }
patch() { k patch secret "$1" --type merge -p "$(jq -n --arg k "$2" --arg v "$3" '{stringData: {($k): $v}}')" >/dev/null; }
patch agent-relay-secrets database-url "$(u control_api_runtime relaycontrol)"
patch agent-relay-secrets database-migrations-url "$(u control_owner relaycontrol)"
patch agent-relay-secrets HOOPDB_URL "$(u sessions_pipeline_runtime hoopdb)"
patch agent-relay-secrets HOOPDB_MIGRATION_URL "$(u hoopdb_owner hoopdb)"
patch agent-relay-secrets database-owner-url "$(u relaycast_owner relaycast)"
patch agent-relay-secrets database-runtime-url "$(u relaycast_runtime relaycast)"
patch agent-relay-read-api RELAYHISTORY_READ_API_SECRET "$(j supabase_url "$(u bulls96_read_api hoopdb)")"
patch agent-relay-ingest-edge-runtime database-url "$(u bulls96_session_ingest hoopdb)"
patch search-indexer-runtime RELAYHISTORY_PIPELINE_CONSUMER_SECRET "$(j hoopdb_url "$(u search_consumer_runtime hoopdb)")"
patch search-indexer-owner RELAYHISTORY_PIPELINE_CONSUMER_SECRET "$(j hoopdb_url "$(u hoopdb_owner hoopdb)")"
check "c2: precondition: every Secret URL logs in as its dedicated login (none as the master)" \
  'snapshot "$OUT/c2"; ! grep -q "login=postgres" "$OUT"/c2/*.txt && grep -q "login=hoopdb_owner" "$OUT/c2/agent-relay-secrets.txt"'
KEEP_CUSTOMER_VALUES=1 CUSTOMER_VALUES="$W/customer/values-poc.yaml" helm --kube-context "$KCTX" upgrade --install agent-relay "$INFRA/charts/agent-relay" -n agent-relay \
  -f "$INFRA/charts/agent-relay/values-eks.yaml" -f "$INFRA/charts/agent-relay/values-eks-native.yaml" -f "$W/customer/values-ca.yaml" -f "$W/customer/values-poc.yaml" --timeout 5m >"$OUT/helm-guard.txt" 2>&1; rc=$?
k logs job/agent-relay-db-guard >"$OUT/db-guard.log" 2>&1 || true
cat "$OUT/db-guard.log"
check "c2: helm upgrade fails at the db-guard hook" '[[ $rc != 0 ]] && grep -q "pre-install\|pre-upgrade" "$OUT/helm-guard.txt"'
check "c2: the db-guard check says it in one line" 'grep -qxF "$LINE" "$OUT/db-guard.log"'
check "c2: nothing was deployed" '[[ -z "$(k get deploy -o name 2>/dev/null)" ]]'

# c3: an existing PostgreSQL 15 install on the legacy administrator-owned HoopDb
# layout (rdsLayout master-owner, which rds-setup.sh still supports) with the
# flag off: the 16+ refusal does not apply, the check goes on to the logins.
helm --kube-context "$KCTX" uninstall agent-relay -n agent-relay --wait >/dev/null 2>&1 || true
k delete job --all >/dev/null 2>&1 || true
follow_job agent-relay-db-guard "$OUT/db-guard-legacy.log"
helm --kube-context "$KCTX" upgrade --install agent-relay "$INFRA/charts/agent-relay" -n agent-relay \
  -f "$INFRA/charts/agent-relay/values-eks.yaml" -f "$INFRA/charts/agent-relay/values-eks-native.yaml" -f "$W/customer/values-ca.yaml" -f "$W/customer/values-poc.yaml" \
  --set sessions-pipeline.worker.migrations.rdsLayout=master-owner --timeout 5m >"$OUT/helm-legacy.txt" 2>&1; lrc=$?
sleep 2; [[ -s "$OUT/db-guard-legacy.log" ]] || k logs job/agent-relay-db-guard >"$OUT/db-guard-legacy.log" 2>&1 || true
echo "c3: helm exit $lrc"; sed 's/^/    guard| /' "$OUT/db-guard-legacy.log" | head -20
check "c3: legacy master-owner layout, flag off: no PostgreSQL 16 refusal" '! grep -qF "HoopDb needs 16+" "$OUT/db-guard-legacy.log" "$OUT/helm-legacy.txt"'
check "c3: the db-guard hook ran and judged each login (its table), as before this change" \
  'grep -q "^Agent Relay database privilege check" "$OUT/db-guard-legacy.log" && grep -qE "^  (ok|FAIL|skip) " "$OUT/db-guard-legacy.log"'
check "no URL or password in the output" 'no_secret_logs "$OUT/repair.log" "$OUT/db-guard.log" "$OUT/helm-repair.txt" "$OUT/helm-guard.txt" "$OUT/db-guard-legacy.log" "$OUT/helm-legacy.txt"'
exit $fail
