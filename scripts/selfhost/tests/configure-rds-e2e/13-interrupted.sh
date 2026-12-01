#!/usr/bin/env bash
# An interrupted repair is finished by the next run, never stranded.
# From the customer state, an admission policy refuses the repair's patches
# of the URL keys (the failure lands after the database work has committed and
# before any URL key is written). The run must fail; the logins exist in the
# database; the generated passwords are kept in the plan. Then the policy goes,
# the same helm upgrade runs again and must finish: every URL rewritten with
# the saved passwords, nothing lost, the plan removed.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"
OUT="${OUT:-$W/repair-interrupted}"; rm -rf "$OUT"; mkdir -p "$OUT"
bash "$D/reset-customer-state.sh"
snapshot "$OUT/before"
SA="system:serviceaccount:agent-relay:agent-relay-db-repair"
kubectl --context "$KCTX" apply -f - >/dev/null <<YAML
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: { name: e2e-db-repair-interrupt, labels: { e2e: db-repair } }
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - { apiGroups: [""], apiVersions: [v1], operations: [UPDATE], resources: [secrets] }
  validations:
    # The plan key in agent-relay-secrets may be written; every other update by
    # the repair (the URL keys) is refused.
    - expression: "request.userInfo.username != '$SA' || (object.metadata.name == 'agent-relay-secrets' && !('database-url' in object.data && object.data['database-url'] != oldObject.data['database-url']))"
      message: "e2e: injected failure before the URL keys"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: { name: e2e-db-repair-interrupt, labels: { e2e: db-repair } }
spec:
  policyName: e2e-db-repair-interrupt
  validationActions: [Deny]
YAML
sleep 5
follow_job agent-relay-db-repair "$OUT/repair-1.log"
helm_ar upgrade --install --set databaseGuard.repair.enabled=true --timeout 10m >"$OUT/helm-1.txt" 2>&1; rc=$?
sleep 2
k logs job/agent-relay-db-repair >"$OUT/repair-1.log" 2>&1 || true
sed 's/^/    run 1| /' "$OUT/repair-1.log"
check "run 1 fails at the injected Secret patch" '[[ $rc != 0 ]] && grep -q "could not update Secret" "$OUT/repair-1.log"'
check "run 1 saved its plan before changing any login (log order: plan, then the databases)" \
  'p=$(grep -n "saved the plan in agent-relay-secrets" "$OUT/repair-1.log" | cut -d: -f1); d=$(grep -nE "relaycontrol: ready|database .*: created" "$OUT/repair-1.log" | head -1 | cut -d: -f1); [[ -n "$p" && -n "$d" && "$p" -lt "$d" ]]'
check "run 1 committed the database work (hoopdb_owner exists)" \
  '[[ "$(docker exec "$PG_CONTAINER" psql -X -At -U rdsadmin -d postgres -c "select count(*) from pg_roles where rolname = '"'"'hoopdb_owner'"'"'")" == 1 ]]'
snapshot "$OUT/mid"
check "run 1 wrote no URL key (they still log in as the master)" 'grep -q "^database-url db-url login=postgres" "$OUT/mid/agent-relay-secrets.txt"'
check "the plan is kept in agent-relay-secrets" 'grep -q "^db-repair-plan " "$OUT/mid/agent-relay-secrets.txt"'

kubectl --context "$KCTX" delete validatingadmissionpolicybinding,validatingadmissionpolicy -l e2e=db-repair >/dev/null
sleep 5
# The failed Job of run 1 stays until Helm recreates the hook: remove it so
# the log followed is run 2's.
k delete job agent-relay-db-repair --ignore-not-found --wait=true >/dev/null
follow_job agent-relay-db-repair "$OUT/repair-2.log"
helm_ar upgrade --install --set databaseGuard.repair.enabled=true --timeout 20m >"$OUT/helm-2.txt" 2>&1; rc=$?
sleep 3
sed 's/^/    run 2| /' "$OUT/repair-2.log"
check "run 2 (the same helm upgrade) succeeds" '[[ $rc == 0 ]]'
[[ $rc == 0 ]] || { cat "$OUT/helm-2.txt"; exit 1; }
check "run 2 finished from the saved plan" 'grep -q "found the saved plan" "$OUT/repair-2.log"'
check "run 2 reset no password: the saved ones work" '! grep -q "password reset" "$OUT/repair-2.log"'
snapshot "$OUT/after"
python3 "$D/compare.py" "$OUT/before" "$OUT/after" repaired; check "Secrets: URL keys rewritten, nothing lost" '[[ $? == 0 ]]'
check "the plan was removed" '! grep -q "^db-repair-plan " "$OUT/after/agent-relay-secrets.txt"'
check "the activation Job completed" 'wait_activation "$OUT"'
status "$OUT"
check "helm test: every database login ok (the search login's sessions USAGE comes from the search bootstrap: no OpenSearch on kind)" 'db_rows_ok "$OUT/status.txt"'
check "no URL or password in the output" 'no_secret_logs "$OUT/repair-1.log" "$OUT/repair-2.log" "$OUT/helm-1.txt" "$OUT/helm-2.txt"'
exit $fail
