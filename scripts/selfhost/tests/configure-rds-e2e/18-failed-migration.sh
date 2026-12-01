#!/usr/bin/env bash
# A migrate Job that already failed on the master login keeps its name, so a
# later helm upgrade would leave it failed even with repaired credentials. The
# repair deletes the release's failed Jobs that read a Secret it changed, and
# Helm creates them again in the same upgrade.
# Setup (relaycast only, so nothing else migrates as the master): an install
# made with databaseGuard off and the master URLs; relaycast's migrate Job
# fails its identity check. Then the same release with the flag on.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"
OUT="${OUT:-$W/repair-failed-migration}"; rm -rf "$OUT"; mkdir -p "$OUT"
bash "$D/reset-customer-state.sh"
ONLY=(--set components.sessionsPipeline=false --set components.control=false --set components.webapp=false)
helm_ar upgrade --install "${ONLY[@]}" --set databaseGuard.enabled=false --timeout 5m >"$OUT/helm-broken.txt" 2>&1
job="$(k get job -l app.kubernetes.io/name=relaycast,app.kubernetes.io/component=migration -o jsonpath='{.items[0].metadata.name}')"
for _ in $(seq 1 60); do [[ "$(k get job "$job" -o jsonpath='{.status.failed}' 2>/dev/null)" -ge 1 ]] && break; sleep 5; done
check "precondition: relaycast's migrate Job $job failed on the master login" '[[ "$(k get job "$job" -o jsonpath="{.status.failed}")" -ge 1 ]]'
uid_before="$(k get job "$job" -o jsonpath='{.metadata.uid}')"

follow_job agent-relay-db-repair "$OUT/repair.log"
helm_ar upgrade "${ONLY[@]}" --set databaseGuard.repair.enabled=true --timeout 10m >"$OUT/helm.txt" 2>&1; rc=$?
join_follows
sed 's/^/    repair| /' "$OUT/repair.log"
check "helm upgrade with the flag succeeds" '[[ $rc == 0 ]]'
check "the repair deleted the failed migrate Job" 'grep -q "deleted failed or unfinished Job(s) .*$job" "$OUT/repair.log"'
check "Helm created it again (a new Job, same name)" '[[ "$(k get job "$job" -o jsonpath="{.metadata.uid}")" != "$uid_before" ]]'
check "the new migrate Job succeeded with the repaired login" 'k wait --for=condition=complete "job/$job" --timeout=300s >/dev/null'
check "relaycast rolled out and is Ready" \
  'kubectl --context "$KCTX" -n agent-relay rollout status deploy/relaycast --timeout=300s >/dev/null 2>&1 && [[ "$(k get deploy relaycast -o jsonpath="{.status.readyReplicas}")" -ge 1 ]]'
check "no URL or password in the output" 'no_secret_logs "$OUT/repair.log" "$OUT/helm.txt"'
exit $fail
