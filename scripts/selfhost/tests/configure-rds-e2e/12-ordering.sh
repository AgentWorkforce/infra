#!/usr/bin/env bash
# Activation ordering: during an upgrade the activation Job may start before
# this revision's HoopDb migrate Job exists, while an older completed migrate
# Job is still there. It must wait for the exact migrate Job the revision
# renders, never take the newest one that happens to exist.
# Setup: a completed decoy Job labelled as this release's HoopDb migrate Job,
# newer than the real one; the real migrate Job deleted, so Helm creates it
# again in this upgrade.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"
OUT="${OUT:-$W/repair-ordering}"; rm -rf "$OUT"; mkdir -p "$OUT"
real="$(k get job -l app.kubernetes.io/component=hoopdb-migrate -o json | jq -r '[.items[] | select(.metadata.name | test("worker-migrate"))][0].metadata.name')"
echo "real migrate Job: $real"
k delete job agent-relay-worker-migrate-decoy --ignore-not-found >/dev/null
k apply -f - >/dev/null <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: agent-relay-worker-migrate-decoy
  labels: { app.kubernetes.io/instance: agent-relay, app.kubernetes.io/component: hoopdb-migrate }
spec:
  backoffLimit: 0
  template:
    metadata: { labels: { app.kubernetes.io/instance: agent-relay } }
    spec:
      restartPolicy: Never
      containers: [{ name: done, image: busybox:1.36, command: ["true"] }]
YAML
k wait --for=condition=complete job/agent-relay-worker-migrate-decoy --timeout=180s >/dev/null
k delete job "$real" --wait=true >/dev/null
check "precondition: a completed decoy migrate Job exists and the real one does not" \
  '[[ "$(k get job agent-relay-worker-migrate-decoy -o jsonpath="{.status.succeeded}")" == 1 ]] && ! k get job "$real" >/dev/null 2>&1'
helm_ar upgrade --set databaseGuard.repair.enabled=true --timeout 20m >"$OUT/helm.txt" 2>&1; rc=$?
check "helm upgrade succeeds" '[[ $rc == 0 ]]'
check "the activation Job completed" 'wait_activation "$OUT"'
sed 's/^/    activate| /' "$OUT/activate.log"
check "it waited for the real migrate Job by name ($real), not the decoy" \
  'grep -q "HoopDb migrate Job $real: complete" "$OUT/activate.log" && ! grep -q decoy "$OUT/activate.log"'
check "the real migrate Job ran again and completed before the grants" \
  '[[ "$(k get job "$real" -o jsonpath="{.status.succeeded}")" == 1 ]]'
act="$(k get jobs -l app.kubernetes.io/component=db-activate -o json | jq -r '[.items[]] | sort_by(.metadata.creationTimestamp) | last')"
mig="$(k get job "$real" -o json)"
check "the activation finished after the migrate Job finished" \
  '[[ "$(jq -r .status.completionTime <<<"$act")" > "$(jq -r .status.completionTime <<<"$mig")" || "$(jq -r .status.completionTime <<<"$act")" == "$(jq -r .status.completionTime <<<"$mig")" ]]'
k delete job agent-relay-worker-migrate-decoy --ignore-not-found >/dev/null
exit $fail
