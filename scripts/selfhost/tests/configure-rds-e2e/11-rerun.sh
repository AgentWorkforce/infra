#!/usr/bin/env bash
# Scenario (b): the same helm upgrade --set databaseGuard.repair.enabled=true
# again, on the healed install of (a): a no-op. No key lost, no value changed
# (no password rotated), no Deployment restarted by the repair.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"
OUT="${OUT:-$W/repair-b}"; rm -rf "$OUT"; mkdir -p "$OUT"
snapshot "$OUT/before"
repair_restarts "$OUT/restarts-before.txt"
follow_job agent-relay-db-repair "$OUT/repair.log"
helm_ar upgrade --set databaseGuard.repair.enabled=true --timeout 20m >"$OUT/helm.txt" 2>&1; rc=$?
join_follows
check "the rerun helm upgrade succeeds" '[[ $rc == 0 ]]'
[[ $rc == 0 ]] || { cat "$OUT/helm.txt"; exit 1; }
sed 's/^/    repair| /' "$OUT/repair.log"
check "the repair found nothing to change" 'grep -q "no Secret changed\|nothing to repair" "$OUT/repair.log"'
check "the repair kept every login (no password reset)" '! grep -qE "password reset|created$" "$OUT/repair.log"'
snapshot "$OUT/after"
python3 "$D/compare.py" "$OUT/before" "$OUT/after" identical; check "Secrets identical before and after (key names, every value)" '[[ $? == 0 ]]'
diff <(sed 's/^/  /' "$OUT/before/agent-relay-secrets.txt" | cut -d' ' -f1-3) <(sed 's/^/  /' "$OUT/after/agent-relay-secrets.txt" | cut -d' ' -f1-3) && echo "    (agent-relay-secrets key names identical)"
repair_restarts "$OUT/restarts-after.txt"
check "the repair restarted no Deployment" '! grep -q "restarted" "$OUT/repair.log" && diff -q "$OUT/restarts-before.txt" "$OUT/restarts-after.txt" >/dev/null'
check "the activation Job of this revision completed" 'wait_activation "$OUT"'
check "no URL or password in the output" 'no_secret_logs "$OUT/repair.log" "$OUT/activate.log" "$OUT/helm.txt"'
exit $fail
