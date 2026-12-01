#!/usr/bin/env bash
# Scenario (d): an install made correctly by configure-rds.sh (03-fix.sh), then
# helm upgrade with --set databaseGuard.repair.enabled=true: nothing changes.
# No Secret value changes, no Deployment restarts, no login is touched.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
export KEEP_CUSTOMER_VALUES=1   # configure-rds.sh wrote the layout into values-poc.yaml
source "$D/env.sh"; source "$D/repair-lib.sh"
OUT="${OUT:-$W/repair-d}"; rm -rf "$OUT"; mkdir -p "$OUT"
snapshot "$OUT/before"
check "precondition: configure-rds.sh made the install (no master URL)" '! grep -q "login=postgres" "$OUT"/before/*.txt && grep -q "login=hoopdb_owner" "$OUT/before/agent-relay-secrets.txt"'
repair_restarts "$OUT/restarts-before.txt"
follow_job agent-relay-db-repair "$OUT/repair.log"
follow_job agent-relay-db-guard "$OUT/db-guard.log"
helm_ar upgrade --set databaseGuard.repair.enabled=true --timeout 20m >"$OUT/helm.txt" 2>&1; rc=$?
join_follows
sed 's/^/    repair| /' "$OUT/repair.log"
check "helm upgrade with the flag on a configured install succeeds" '[[ $rc == 0 ]]'
[[ $rc == 0 ]] || { cat "$OUT/helm.txt"; exit 1; }
check "the repair found nothing to repair" 'grep -q "nothing to repair, nothing changed\|no Secret changed" "$OUT/repair.log"'
check "the db-guard check passed every login" 'grep -q "^ok: .* database login(s) verified" "$OUT/db-guard.log"'
snapshot "$OUT/after"
python3 "$D/compare.py" "$OUT/before" "$OUT/after" identical; check "Secrets identical (key names and every value)" '[[ $? == 0 ]]'
repair_restarts "$OUT/restarts-after.txt"
check "no Deployment restarted by the repair" '! grep -q "restarted" "$OUT/repair.log" && diff -q "$OUT/restarts-before.txt" "$OUT/restarts-after.txt" >/dev/null'
check "the activation Job completed" 'wait_activation "$OUT"'
status "$OUT"
check "helm test: every database login ok (the search login's sessions USAGE comes from the search bootstrap: no OpenSearch on kind)" 'db_rows_ok "$OUT/status.txt"'
exit $fail
