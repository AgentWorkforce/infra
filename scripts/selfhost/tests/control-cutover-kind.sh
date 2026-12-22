#!/usr/bin/env bash
# Only on a throwaway Kind runner. Real API server, Helm, Jobs, Deployment and endpoints.
# Snapshot and public ALB are simulated. No cloud credentials, database or Control image.
set -euo pipefail
[[ $(kubectl config current-context) == kind-control-rehearsal ]]
[[ $(helm version --short) == v3.* ]]
helm version --short
export HELM_KUBECONTEXT=kind-control-rehearsal
ns=control-rehearsal
kubectl create namespace "$ns"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{env,chart/templates,bin}
cat > "$work/chart/Chart.yaml" <<'CHART'
apiVersion: v2
name: synthetic
version: 1.0.0
CHART
cat > "$work/chart/templates/control.yaml" <<'CHART'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: control
  namespace: {{ .Release.Namespace }}
  labels: &labels
    app.kubernetes.io/instance: rehearsal
    app.kubernetes.io/component: api
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: *labels}
  template:
    metadata: {labels: *labels}
    spec:
      terminationGracePeriodSeconds: 1
      containers:
        - name: api
          image: {{ .Values.image }}
          command: ["sh", "-c", "sleep 900"]
          # Helm 3 diffs a forward repair against the last deployed revision.
          # Own the probe in that revision too, so a failed upgrade cannot
          # leave an untracked, always-failing probe on the live Deployment.
          readinessProbe:
            periodSeconds: 2
            exec: {command: ["sh", "-c", {{ ternary "exit 1" "exit 0" (.Values.neverReady | default false) | quote }}]}
---
apiVersion: v1
kind: Service
metadata:
  name: control
  namespace: {{ .Release.Namespace }}
spec:
  selector:
    app.kubernetes.io/instance: rehearsal
    app.kubernetes.io/component: api
  ports: [{port: 80}]
---
apiVersion: batch/v1
kind: Job
metadata:
  name: control-migrate-{{ .Values.phase }}
  namespace: {{ .Release.Namespace }}
  labels:
    app.kubernetes.io/managed-by: Helm
    app.kubernetes.io/instance: rehearsal
    app.kubernetes.io/component: migration
spec:
  activeDeadlineSeconds: 90
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: migrate
          image: {{ .Values.image }}
          command: ["sh", "-c", "echo synthetic-migration"]
CHART
cat > "$work/env/deploy.json" <<'JSON'
{
  "environment":"synthetic",
  "snapshot":{"type":"rds","instance":"synthetic"},
  "health":["https://synthetic.invalid/cloud/api/health"],
  "releases":[{"name":"rehearsal","namespace":"control-rehearsal","chart":"chart","values":["env/new.yaml"]}],
  "controlCutover":{"release":"rehearsal","deployment":"control","fromRevision":1,
                    "previousJob":"control-migrate-old","owner":"ci","seconds":180}
}
JSON
echo 'resource rehearsal Job/control-rehearsal/control-migrate-old' > "$work/env/allow-drop.txt"
cat > "$work/env/new.yaml" <<'YAML'
phase: new
image: busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
YAML
cat > "$work/bin/aws" <<'SH'
#!/bin/bash
set -eu
[[ $1 == rds ]]
case "$2" in
  create-db-snapshot) ;;
  wait) kubectl -n control-rehearsal get deploy control -o json | jq -e '.status.readyReplicas == 1' ;;
  *) exit 1 ;;
esac
SH
cat > "$work/bin/curl" <<'SH'
#!/bin/bash
set -euo pipefail
[[ ${!#} == https://synthetic.invalid/cloud/api/health ]]
kubectl -n control-rehearsal get endpoints control -o json | jq -e '.subsets[0].addresses[0].ip' >/dev/null
printf 200
SH
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" RUN_ID=rehearsal EXPECT_REVISIONS=rehearsal=1
trap 'kubectl -n "$ns" get pods,jobs,deploy; helm -n "$ns" history rehearsal' ERR
helm -n "$ns" install rehearsal "$work/chart" --wait --wait-for-jobs --set phase=old \
  --set image=public.ecr.aws/docker/library/postgres:17@sha256:ff87138949ad9a46f32ff23bd6852b52ce024a13dffe9b4087be98292cdd3b4f
bash scripts/selfhost/ci-deploy.sh apply "$work"
helm -n "$ns" status rehearsal -o json | jq -e '.version == 2 and .info.status == "deployed"'
helm -n "$ns" get manifest rehearsal | grep 'name: control-migrate-new'
kubectl -n "$ns" get job control-migrate-new -o json |
  jq -e '.status.succeeded == 1 and .metadata.annotations["meta.helm.sh/release-name"] == "rehearsal"'
kubectl -n "$ns" get deploy control -o json |
  jq -e '.spec.replicas == 1 and .status.readyReplicas == 1 and
         .metadata.annotations["agentrelay.com/control-cutover"] == null'
kubectl -n "$ns" get endpoints control -o json | jq -e '.subsets[0].addresses[0].ip'

# A readiness timeout must finalize as failed and permit a subsequent forward upgrade.
PYTHONPATH=scripts/selfhost python3 - "$work" "$ns" <<'PY'
import sys
import time
from pathlib import Path
from ci_control_cutover import helm_upgrade

work = Path(sys.argv[1])
try:
    helm_upgrade(["helm", "upgrade", "rehearsal", str(work / "chart"), "-n", sys.argv[2],
                  "-f", str(work / "env/new.yaml"), "--set", "neverReady=true", "--wait"],
                 time.monotonic() + 36, work / "timeout.txt")
except RuntimeError as error:
    print(error)
    if "context deadline exceeded" not in str(error) and "timed out waiting" not in str(error):
        raise
else:
    sys.exit("expected readiness timeout")
PY
helm -n "$ns" status rehearsal -o json | jq -e '.version == 3 and .info.status == "failed"'
kubectl -n "$ns" get deploy control -o json |
  jq -e '.spec.template.spec.containers[0].readinessProbe.exec.command[-1] == "exit 1"'
helm -n "$ns" upgrade rehearsal "$work/chart" -f "$work/env/new.yaml" --set neverReady=false --wait --timeout 60s
kubectl -n "$ns" get deploy control -o json |
  jq -e '.status.readyReplicas == 1 and .spec.template.spec.containers[0].readinessProbe.exec.command[-1] == "exit 0"'
helm -n "$ns" status rehearsal -o json | jq -e '.version == 4 and .info.status == "deployed"'
