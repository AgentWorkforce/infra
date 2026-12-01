#!/usr/bin/env bash
# A repair that stops after its last URL patch, before the restarts, leaves
# the restarts to the next run: running pods keep the credentials they started
# with, so skipping them would leave Control on the master login while the
# db-guard check (which reads the Secrets) passes.
# On the healed install: relay-control's URL is set back to the master (a
# regression), and an admission policy refuses the repair's Deployment
# patches. Run 1 rewrites the URL and fails at the restart; run 2 (policy
# gone) changes no Secret but must still restart relay-control.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"
OUT="${OUT:-$W/repair-restart}"; rm -rf "$OUT"; mkdir -p "$OUT"
ra() { k get deploy relay-control -o jsonpath='{.spec.template.metadata.annotations.kubectl\.kubernetes\.io/restartedAt}'; }
before="$(ra)"
k patch secret agent-relay-secrets --type merge -p "$(jq -n --arg v "postgresql://postgres:$MASTER_PW@$RDS_HOST:5432/relaycontrol?sslmode=verify-full" '{stringData: {"database-url": $v}}')" >/dev/null
SA="system:serviceaccount:agent-relay:agent-relay-db-repair"
kubectl --context "$KCTX" apply -f - >/dev/null <<YAML
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: { name: e2e-db-repair-no-restart, labels: { e2e: db-repair } }
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - { apiGroups: [apps], apiVersions: [v1], operations: [UPDATE], resources: [deployments] }
  validations:
    - expression: "request.userInfo.username != '$SA'"
      message: "e2e: injected failure before the restarts"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: { name: e2e-db-repair-no-restart, labels: { e2e: db-repair } }
spec:
  policyName: e2e-db-repair-no-restart
  validationActions: [Deny]
YAML
sleep 5
follow_job agent-relay-db-repair "$OUT/repair-1.log"
helm_ar upgrade --set databaseGuard.repair.enabled=true --timeout 10m >"$OUT/helm-1.txt" 2>&1; rc=$?
sleep 2; k logs job/agent-relay-db-repair >"$OUT/repair-1.log" 2>&1 || true
sed 's/^/    run 1| /' "$OUT/repair-1.log"
snapshot "$OUT/mid"
check "run 1 fails at the restart, after rewriting the URL" '[[ $rc != 0 ]] && grep -q "restarting the Deployments that read them failed" "$OUT/repair-1.log"'
check "run 1 rewrote database-url (no master left)" 'grep -q "^database-url db-url login=control_api_runtime" "$OUT/mid/agent-relay-secrets.txt"'
check "the pending restarts are kept in the plan" 'grep -q "^db-repair-plan " "$OUT/mid/agent-relay-secrets.txt"'
check "relay-control was not restarted yet" '[[ "$(ra)" == "$before" ]]'

kubectl --context "$KCTX" delete validatingadmissionpolicybinding,validatingadmissionpolicy -l e2e=db-repair >/dev/null
sleep 5
# The failed Job of run 1 stays until Helm recreates the hook: remove it so
# the log followed is run 2's.
k delete job agent-relay-db-repair --ignore-not-found --wait=true >/dev/null
follow_job agent-relay-db-repair "$OUT/repair-2.log"
helm_ar upgrade --set databaseGuard.repair.enabled=true --timeout 20m >"$OUT/helm-2.txt" 2>&1; rc=$?
sleep 3
sed 's/^/    run 2| /' "$OUT/repair-2.log"
snapshot "$OUT/after"
check "run 2 succeeds" '[[ $rc == 0 ]]'
check "run 2 changed no Secret but ran the restarts left by run 1" 'grep -q "restarts left by an earlier run" "$OUT/repair-2.log" && ! grep -q "^  updated " "$OUT/repair-2.log"'
check "relay-control was restarted (new restartedAt)" '[[ -n "$(ra)" && "$(ra)" != "$before" ]]'
check "the plan was removed after the restarts" '! grep -q "^db-repair-plan " "$OUT/after/agent-relay-secrets.txt"'
check "relay-control rolled out and is Ready on its dedicated login" \
  'kubectl --context "$KCTX" -n agent-relay rollout status deploy/relay-control --timeout=300s >/dev/null 2>&1 && [[ "$(k get deploy relay-control -o jsonpath="{.status.readyReplicas}")" -ge 1 ]]'
check "no URL or password in the output" 'no_secret_logs "$OUT/repair-1.log" "$OUT/repair-2.log" "$OUT/helm-1.txt" "$OUT/helm-2.txt"'
exit $fail
