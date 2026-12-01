#!/usr/bin/env bash
# helm upgrade --wait and --atomic with the flag, from the customer state.
# --wait (and --atomic, which implies it) waits for every Deployment before it
# runs post hooks; the read API and ingest edge become Ready only after the
# activation's grants, so the activation is an ordinary Job, never a post hook:
# these upgrades must finish, not wait on themselves.
# kind has no S3 bucket, Pod Identity or OpenSearch domain, so for this proof
# only: the read API and ingest edge get static (fake) S3 keys so they can
# start (no request reaches S3 here), and the workloads that need S3 or
# OpenSearch to become Ready at all (the search indexer, the S3 workers) are off.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"
OUT="${OUT:-$W/repair-wait}"; rm -rf "$OUT"; mkdir -p "$OUT"
bash "$D/reset-customer-state.sh" || { echo "FAIL could not restore the customer state"; exit 1; }
k create secret generic kind-fake-s3 --from-literal=access-key-id=AKIAKINDFAKE --from-literal=secret-access-key=kind-fake \
  --dry-run=client -o yaml | k apply -f - >/dev/null
yq '{"sessions-pipeline": {
      "sessionReadApi": {"extraEnv": (.["sessions-pipeline"].sessionReadApi.extraEnv + [{"name": "LOCKER_ACCESS_KEY_ID", "valueFrom": {"secretKeyRef": {"name": "kind-fake-s3", "key": "access-key-id"}}}, {"name": "LOCKER_SECRET_ACCESS_KEY", "valueFrom": {"secretKeyRef": {"name": "kind-fake-s3", "key": "secret-access-key"}}}])},
      "ingestEdge": {"locker": {"credentials": {"mode": "secret"}, "existingSecret": "kind-fake-s3", "endpoint": "https://s3.us-east-1.amazonaws.com"}},
      "searchIndexer": {"enabled": false},
      "worker": {"components": {"hoopdb-indexer": {"enabled": false}, "referee": {"enabled": false}, "bob-costas": {"enabled": false}}}}}' \
  "$W/customer/values-poc.yaml" >"$OUT/kind-wait-overlay.yaml"
OVERLAY=(-f "$OUT/kind-wait-overlay.yaml")

start=$SECONDS
helm_ar upgrade --install --set databaseGuard.repair.enabled=true "${OVERLAY[@]}" --wait --timeout 10m >"$OUT/helm-wait.txt" 2>&1; rc=$?
echo "helm upgrade --install --wait took $((SECONDS - start))s (exit $rc)"
check "from the customer state: helm upgrade --install --wait --timeout 10m with the flag succeeds" '[[ $rc == 0 ]]'
[[ $rc == 0 ]] || { tail -5 "$OUT/helm-wait.txt"; k get deploy,jobs; }
k get deploy >"$OUT/deploy-wait.txt"; cat "$OUT/deploy-wait.txt"
check "the read API and ingest edge are Ready" \
  '[[ "$(k get deploy agent-relay-read-api -o jsonpath="{.status.readyReplicas}")" -ge 1 && "$(k get deploy agent-relay-ingest-edge -o jsonpath="{.status.readyReplicas}")" -ge 1 ]]'
check "the activation Job completed" 'wait_activation "$OUT"'

start=$SECONDS
helm_ar upgrade --set databaseGuard.repair.enabled=true "${OVERLAY[@]}" --atomic --timeout 10m >"$OUT/helm-atomic.txt" 2>&1; rc=$?
echo "helm upgrade --atomic took $((SECONDS - start))s (exit $rc)"
# (Helm 4 prints that --atomic is deprecated for --rollback-on-failure; only an
# actual rollback counts.)
check "helm upgrade --atomic --timeout 10m with the flag succeeds (no rollback)" \
  '[[ $rc == 0 ]] && grep -q "^STATUS: deployed" "$OUT/helm-atomic.txt" && ! grep -qiE "rolled back|rollback (succeeded|failed)|UPGRADE FAILED" "$OUT/helm-atomic.txt"'
check "the activation Job of the atomic revision completed" 'wait_activation "$OUT"'
check "the release is deployed at the new revision" '[[ "$(helm --kube-context "$KCTX" status agent-relay -n agent-relay -o json | jq -r .info.status)" == deployed ]]'
check "no URL or password in the output" 'no_secret_logs "$OUT/helm-wait.txt" "$OUT/helm-atomic.txt"'
exit $fail
