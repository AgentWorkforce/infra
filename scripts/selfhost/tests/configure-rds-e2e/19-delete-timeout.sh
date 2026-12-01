#!/usr/bin/env bash
# A failed migrate Job the repair cannot delete in time (here a finalizer holds
# it) stops the run: never reported as deleted, the plan kept, helm fails. Once
# the Job can go, the next run finishes from the plan and Helm runs the Job again.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"
OUT="${OUT:-$W/repair-delete-timeout}"; rm -rf "$OUT"; mkdir -p "$OUT"
bash "$D/reset-customer-state.sh" || { echo "FAIL could not restore the customer state"; exit 1; }
ONLY=(--set components.sessionsPipeline=false --set components.control=false --set components.webapp=false)
helm_ar upgrade --install "${ONLY[@]}" --set databaseGuard.enabled=false --timeout 5m >"$OUT/helm-broken.txt" 2>&1
job="$(k get job -l app.kubernetes.io/name=relaycast,app.kubernetes.io/component=migration -o jsonpath='{.items[0].metadata.name}')"
for _ in $(seq 1 60); do [[ "$(k get job "$job" -o jsonpath='{.status.failed}' 2>/dev/null)" -ge 1 ]] && break; sleep 5; done
check "precondition: relaycast's migrate Job $job failed on the master login" '[[ "$(k get job "$job" -o jsonpath="{.status.failed}")" -ge 1 ]]'
k patch job "$job" --type merge -p '{"metadata":{"finalizers":["e2e.agentworkforce.dev/hold"]}}' >/dev/null
uid_before="$(k get job "$job" -o jsonpath='{.metadata.uid}')"

follow_job agent-relay-db-repair "$OUT/repair-1.log"
helm_ar upgrade "${ONLY[@]}" --set databaseGuard.repair.enabled=true --timeout 10m >"$OUT/helm-1.txt" 2>&1; rc=$?
join_follows
sed 's/^/    run 1| /' "$OUT/repair-1.log"
snapshot "$OUT/mid"
check "run 1 fails: the Job was still being deleted when the wait ended" '[[ $rc != 0 ]] && grep -q "still being deleted after" "$OUT/repair-1.log"'
check "run 1 never reported the Job deleted" '! grep -q "deleted failed or unfinished Job" "$OUT/repair-1.log"'
check "the plan is kept (pending restarts and Jobs)" 'grep -q "^db-repair-plan " "$OUT/mid/agent-relay-secrets.txt"'

k patch job "$job" --type json -p '[{"op":"remove","path":"/metadata/finalizers"}]' >/dev/null
for _ in $(seq 1 60); do k get job "$job" >/dev/null 2>&1 || break; sleep 2; done
k delete job agent-relay-db-repair --ignore-not-found --wait=true >/dev/null
follow_job agent-relay-db-repair "$OUT/repair-2.log"
helm_ar upgrade "${ONLY[@]}" --set databaseGuard.repair.enabled=true --timeout 10m >"$OUT/helm-2.txt" 2>&1; rc=$?
join_follows
sed 's/^/    run 2| /' "$OUT/repair-2.log"
snapshot "$OUT/after"
check "run 2 succeeds and finishes from the plan" '[[ $rc == 0 ]] && grep -q "restarts left by an earlier run" "$OUT/repair-2.log"'
check "the plan was removed" '! grep -q "^db-repair-plan " "$OUT/after/agent-relay-secrets.txt"'
check "Helm created the migrate Job again (a new Job, same name) and it completed" \
  '[[ "$(k get job "$job" -o jsonpath="{.metadata.uid}")" != "$uid_before" ]] && k wait --for=condition=complete "job/$job" --timeout=300s >/dev/null'
check "relaycast rolled out and is Ready" \
  'kubectl --context "$KCTX" -n agent-relay rollout status deploy/relaycast --timeout=300s >/dev/null 2>&1 && [[ "$(k get deploy relaycast -o jsonpath="{.status.readyReplicas}")" -ge 1 ]]'
check "no URL or password in the output" 'no_secret_logs "$OUT/repair-1.log" "$OUT/repair-2.log" "$OUT/helm-1.txt" "$OUT/helm-2.txt"'
exit $fail
