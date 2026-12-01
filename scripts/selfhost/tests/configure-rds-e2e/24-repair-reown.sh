#!/usr/bin/env bash
# databaseGuard.repair.reownMasterObjects end to end. The state an onsite
# rehearsal found: release 2026.11.18 installed with the master login in every
# Secret, so relay-control's migrations ran as the master and relaycontrol's
# tables (and the seed: the bootstrap admin, one organization) are the
# master's. Built here the same way: from the customer state (every Secret
# logs in as the master), helm installs with the credential guard off.
#   1. helm upgrade --set databaseGuard.repair.enabled=true: the repair refuses
#      before changing anything, naming reownMasterObjects (no Secret, login or
#      owner changes).
#   2. ... --set databaseGuard.repair.reownMasterObjects=true: the master's
#      objects become control_owner's in place (every row kept), the guard
#      passes, the migrations and activation complete, the release is healthy
#      as far as kind allows.
#   3. The same upgrade again: a no-op.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"
OUT="${OUT:-$W/repair-reown}"; rm -rf "$OUT"; mkdir -p "$OUT"
rdsq() { docker exec -i "$PG_CONTAINER" psql -X -A -t -q -U rdsadmin -d "$1" -c "$2"; }
master_owned_rel() { rdsq "$1" "select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace where pg_get_userbyid(c.relowner) = 'postgres' and n.nspname not in ('pg_catalog','information_schema') and n.nspname not like 'pg_toast%' and c.relkind in ('r','p','v','m','S','f')"; }
auth_hashes() { rdsq postgres "select rolname || ' ' || md5(coalesce(rolpassword, '')) from pg_authid where rolcanlogin order by 1"; }

# 0. The state: relay-control's migrations as the master.
[[ "${SKIP_RESET:-0}" == 1 ]] || bash "$D/reset-customer-state.sh"
helm_ar upgrade --install --set databaseGuard.enabled=false --set sessions-pipeline.searchIndexer.bootstrap.existingSecret=search-indexer-owner \
  --timeout 4m >"$OUT/helm-guard-off.txt" 2>&1 || true
for _ in $(seq 1 90); do
  n="$(master_owned_rel relaycontrol)"; u="$(rdsq relaycontrol "select count(*) from public.users" 2>/dev/null || echo 0)"
  [[ "${n:-0}" -ge 50 && "${u:-0}" -ge 1 ]] && break
  sleep 10
done
# relaycast's own migrations refuse the master, so its tables stay clean; one
# table the master made there covers the relaycast runtime grants the re-own
# must restore (DML for relaycast_runtime, checked by the guard).
docker exec -i "$PG_CONTAINER" psql -X -q -v ON_ERROR_STOP=1 -U postgres -d relaycast \
  -c "CREATE TABLE IF NOT EXISTS public.legacy_notes (id serial PRIMARY KEY, body text); INSERT INTO public.legacy_notes (body) VALUES ('kept')" >/dev/null
owned0="$(master_owned_rel relaycontrol)"; users0="$(rdsq relaycontrol 'select count(*) from public.users')"; orgs0="$(rdsq relaycontrol 'select count(*) from public.organizations')"
echo "state: relaycontrol relations owned by the master=$owned0 users=$users0 organizations=$orgs0; relaycast=$(master_owned_rel relaycast) hoopdb=$(master_owned_rel hoopdb)"
check "precondition: relay-control's migrations ran as the master (its tables are the master's)" '[[ "$owned0" -ge 50 && "$users0" -ge 1 ]]'
check "precondition: a master-owned relaycast table" '[[ "$(master_owned_rel relaycast)" == 2 ]]'
check "precondition: HoopDb holds nothing of the master's (as in the rehearsal)" '[[ "$(master_owned_rel hoopdb)" == 0 ]]'

# 1. The repair without the flag refuses, naming it.
snapshot "$OUT/s0"; auth_hashes >"$OUT/auth0.txt"
follow_job agent-relay-db-repair "$OUT/repair-refused.log"
helm_ar upgrade --install --set databaseGuard.repair.enabled=true --timeout 10m >"$OUT/helm-refused.txt" 2>&1; rc=$?
join_follows
grep -h AR_DB_REPAIR "$OUT/repair-refused.log" "$OUT/helm-refused.txt" | head -2 | cut -c1-400 | sed 's/^/    /'
check "the repair refuses (helm exit $rc)" '[[ $rc != 0 ]]'
check "the refusal names --set databaseGuard.repair.reownMasterObjects=true" 'grep -q "run helm again with --set databaseGuard.repair.reownMasterObjects=true" "$OUT/repair-refused.log"'
snapshot "$OUT/s1"; python3 "$D/compare.py" "$OUT/s0" "$OUT/s1" identical >/dev/null
check "refused: no Secret changed" '[[ $? == 0 ]]'
check "refused: no login created or changed" 'diff -q "$OUT/auth0.txt" <(auth_hashes) >/dev/null'
check "refused: no owner changed" '[[ "$(master_owned_rel relaycontrol)" == "$owned0" && "$(master_owned_rel relaycast)" == 2 ]]'

# 2. With reownMasterObjects.
follow_job agent-relay-db-repair "$OUT/repair.log"
follow_job agent-relay-db-guard "$OUT/db-guard.log"
start=$SECONDS
helm_ar upgrade --install --set databaseGuard.repair.enabled=true --set databaseGuard.repair.reownMasterObjects=true --timeout 20m >"$OUT/helm.txt" 2>&1; rc=$?
echo "helm upgrade (reownMasterObjects) took $((SECONDS - start))s (exit $rc)"; join_follows
sed 's/^/    repair| /' "$OUT/repair.log"
check "helm upgrade with reownMasterObjects succeeds" '[[ $rc == 0 ]]'
[[ $rc == 0 ]] || { tail -20 "$OUT/helm.txt"; exit 1; }
check "the repair re-owned relaycontrol to control_owner" 'grep -qE "relaycontrol: re-owned to control_owner: schemas=[0-9]+ relations=[1-9]" "$OUT/repair.log"'
check "the db-guard check then passed every login" 'grep -q "^ok: .* database login(s) verified" "$OUT/db-guard.log"'
check "relaycontrol: no relation owned by the master" '[[ "$(master_owned_rel relaycontrol)" == 0 ]]'
check "the repair re-owned relaycast to relaycast_owner" 'grep -qE "relaycast: re-owned to relaycast_owner: schemas=0 relations=1 " "$OUT/repair.log" && [[ "$(master_owned_rel relaycast)" == 0 ]]'
check "relaycast: the runtime contract on the re-owned table (DML, its sequence), row kept" '[[ "$(rdsq relaycast "select has_table_privilege(\$\$relaycast_runtime\$\$, \$\$public.legacy_notes\$\$, \$\$SELECT,INSERT,UPDATE,DELETE\$\$) and has_sequence_privilege(\$\$relaycast_runtime\$\$, \$\$public.legacy_notes_id_seq\$\$, \$\$USAGE\$\$) and (select count(*) from public.legacy_notes) = 1")" == t ]]'
check "relaycontrol: the seed admin and organization are kept" '[[ "$(rdsq relaycontrol "select count(*) from public.users")" -ge "$users0" && "$(rdsq relaycontrol "select count(*) from public.organizations")" -ge "$orgs0" ]]'
check "the activation Job completed" 'wait_activation "$OUT"'
status "$OUT" >/dev/null
check "helm test: every database login ok" 'db_rows_ok "$OUT/status.txt"'
check "every migration Job completed but the search bootstrap (no OpenSearch on kind)" 'jobs_ok'
for d in relaycast relay-control relay-webapp; do
  n="$(k get deploy "$d" -o json | jq -r '"\(.status.readyReplicas//0)/\(.spec.replicas)"')"
  check "deployment $d ready ($n)" '[[ "${n%/*}" -ge 1 && "${n%/*}" == "${n#*/}" ]]'
done
unexpected="$(grep -E "  FAIL  " "$OUT/status.txt" | grep -vE "$KIND_EXPECTED_RED" || true)"
check "helm test: no FAIL row beyond what kind cannot provide" '[[ -z "$unexpected" ]]'
[[ -z "$unexpected" ]] || echo "$unexpected"
check "no URL or password in the repair, guard or helm output" 'no_secret_logs "$OUT/repair.log" "$OUT/db-guard.log" "$OUT/helm.txt" "$OUT/repair-refused.log" "$OUT/helm-refused.txt"'

# 3. Again: nothing to do.
snapshot "$OUT/s2"
follow_job agent-relay-db-repair "$OUT/repair-rerun.log"
helm_ar upgrade --install --set databaseGuard.repair.enabled=true --set databaseGuard.repair.reownMasterObjects=true --timeout 20m >"$OUT/helm-rerun.txt" 2>&1; rc=$?
join_follows
check "the rerun succeeds" '[[ $rc == 0 ]]'
check "the rerun re-owns nothing and changes no Secret" '! grep -q "re-owned to" "$OUT/repair-rerun.log" && grep -q "no Secret changed" "$OUT/repair-rerun.log"'
snapshot "$OUT/s3"; python3 "$D/compare.py" "$OUT/s2" "$OUT/s3" identical >/dev/null
check "the rerun: Secrets identical" '[[ $? == 0 ]]'
exit $fail
