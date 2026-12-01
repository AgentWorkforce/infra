#!/usr/bin/env bash
# Hook mechanics of templates/search-preflight.yaml on a real (kind) cluster:
#
#   ci/sessions-pipeline-search-preflight/kind-hook-proof.sh
#
# Needs docker, kind, helm and kubectl (and the chart dependencies built). kind
# has no EKS Pod Identity, so check (a) fails, which is what this exercises:
#  1. helm install stops at pre-install; the Job log and the Pod's termination
#     message carry the one-line cause and the create-pod-identity-association
#     line; the pre-install ServiceAccount the hook created is gone again.
#  2. With searchPreflight.warnOnly the install goes on; the release then owns
#     the indexer ServiceAccount (the hook's copy did not block its creation);
#     the succeeded hook Job and ConfigMap are deleted.
#  3. helm upgrade runs the pre-upgrade check as the existing ServiceAccount.
#  4. helm test runs the same check as a test Pod and prints it with --logs.
#  5. searchPreflight.enabled=false installs without any preflight object.
# The services image is replaced by the public Bun image (the script needs only Bun);
# the workloads themselves are not expected to start.
set -euo pipefail
cd "$(dirname "$0")/../.."
CLUSTER=${CLUSTER:-spf-hooks}
NS=agent-relay
REL=ar
if [ -z "${BUN_REF:-}" ]; then
  docker pull -q oven/bun:1.2.19 >/dev/null
  BUN_REF=docker.io/oven/bun@$(docker inspect --format '{{index .RepoDigests 0}}' oven/bun:1.2.19 | sed 's/.*@//')
fi
pass=0; fail=0
ok() { echo "OK   $*"; pass=$((pass+1)); }
bad() { echo "FAIL $*"; fail=$((fail+1)); }
kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
kind create cluster --name "$CLUSTER" --image kindest/node:v1.33.1 --wait 120s >/dev/null
trap 'kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true' EXIT
export KUBECONFIG; KUBECONFIG=$(mktemp); kind get kubeconfig --name "$CLUSTER" >"$KUBECONFIG"
kubectl create namespace $NS >/dev/null

args=(-n $NS -f charts/sessions-pipeline/ci/search-indexer-values.yaml --set hoopdb.enabled=false
      --set runtimeRole.bootstrapJob.enabled=false --set functionDefaultRevoke.bootstrapJob.enabled=false
      --set "searchIndexer.image.repository=${BUN_REF%@*}" --set "searchIndexer.image.digest=${BUN_REF#*@}"
      --set searchPreflight.eksClusterName=proof-eks --timeout 4m)

echo "== 1. install, Pod Identity missing: the preflight blocks"
if out=$(helm install $REL charts/sessions-pipeline "${args[@]}" 2>&1); then bad "install should have failed"; else
  echo "$out" | sed 's/^/    helm: /'
  grep -q 'pre-install' <<<"$out" && ok "helm install failed at pre-install" || bad "unexpected helm error"
fi
log=$(kubectl -n $NS logs job/$REL-search-preflight-indexer 2>&1 || true)
echo "$log" | sed 's/^/    log: /'
grep -q '^FAIL indexer credentials: No EKS Pod Identity association for ServiceAccount agent-relay-search-indexer in agent-relay' <<<"$log" \
  && grep -q 'aws eks create-pod-identity-association --cluster-name proof-eks --region us-west-2 --namespace agent-relay --service-account agent-relay-search-indexer' <<<"$log" \
  && ok "Job log has the cause and the create line" || bad "Job log"
msg=$(kubectl -n $NS get pods -l app.kubernetes.io/name=search-preflight -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.message}')
echo "    termination message: $msg"
grep -q 'credentials: No EKS Pod Identity association' <<<"$msg" && ok "termination message" || bad "termination message"
kubectl -n $NS get sa agent-relay-search-indexer >/dev/null 2>&1 && bad "hook ServiceAccount left behind" || ok "hook ServiceAccount deleted after the failed hook"
kubectl -n $NS get deploy $REL-search-indexer >/dev/null 2>&1 && bad "workloads created despite the failed preflight" || ok "no workload created"
helm uninstall $REL -n $NS >/dev/null 2>&1 || true
kubectl -n $NS delete job,configmap -l app.kubernetes.io/name=search-preflight --ignore-not-found >/dev/null

echo "== 2. install with warnOnly: reported, not blocking"
helm install $REL charts/sessions-pipeline "${args[@]}" --set searchPreflight.warnOnly=true >/dev/null && ok "install succeeded" || bad "install"
owner=$(kubectl -n $NS get sa agent-relay-search-indexer -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name} {.metadata.annotations.helm\.sh/hook}')
[ "$owner" = "$REL " ] && ok "the release owns the ServiceAccount (not a hook copy)" || bad "ServiceAccount ownership: '$owner'"
kubectl -n $NS get job $REL-search-preflight-indexer >/dev/null 2>&1 && bad "succeeded hook Job kept" || ok "succeeded hook Job deleted"
kubectl -n $NS get configmap $REL-search-preflight >/dev/null 2>&1 && bad "hook ConfigMap kept" || ok "hook ConfigMap deleted"

echo "== 3. helm upgrade: pre-upgrade as the existing ServiceAccount"
if out=$(helm upgrade $REL charts/sessions-pipeline "${args[@]}" 2>&1); then bad "upgrade should fail without warnOnly"; else
  grep -q 'pre-upgrade' <<<"$out" && ok "upgrade stopped at pre-upgrade" || bad "unexpected: $out"
fi
log=$(kubectl -n $NS logs job/$REL-search-preflight-indexer 2>&1 || true)
grep -q '^RESULT indexer: FAIL (credentials)' <<<"$log" && ok "pre-upgrade log" || bad "pre-upgrade log: $log"
kubectl -n $NS get sa agent-relay-search-indexer >/dev/null && ok "release ServiceAccount untouched by the upgrade hook" || bad "ServiceAccount gone"

echo "== 4. helm test"
out=$(helm test $REL -n $NS --logs --filter name=$REL-search-preflight-indexer-test 2>&1 || true)
echo "$out" | grep -E 'FAIL|RESULT|Phase' | sed 's/^/    /'
grep -q 'FAIL indexer credentials' <<<"$out" && ok "helm test prints the check" || bad "helm test output"
helm uninstall $REL -n $NS >/dev/null

echo "== 5. opt-out"
helm install $REL charts/sessions-pipeline "${args[@]}" --set searchPreflight.enabled=false >/dev/null && ok "install without preflight" || bad "opt-out install"
[ -z "$(kubectl -n $NS get job,pod,configmap -l app.kubernetes.io/name=search-preflight -o name)" ] && ok "no preflight objects" || bad "preflight objects with enabled=false"

echo "RESULT: $pass passed, $fail failed (helm $(helm version --short))"
[ "$fail" = 0 ]
