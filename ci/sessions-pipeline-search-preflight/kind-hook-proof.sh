#!/usr/bin/env bash
# Hook mechanics of templates/search-preflight.yaml on a real (kind) cluster:
#
#   ci/sessions-pipeline-search-preflight/kind-hook-proof.sh
#
# Needs docker, kind, helm and kubectl (and the chart dependencies built). kind
# has no EKS Pod Identity, so check (a) fails, which is what this exercises.
# The operator's path, with no uninstall anywhere:
#  1. helm upgrade --install (fresh) stops at pre-install; the Job log and the
#     Pod's termination message carry the one-line cause and the
#     create-pod-identity-association line; no workload was created. The
#     hook's temporary ServiceAccount is gone (Helm 4), or, because Helm 3 does
#     not clean up earlier successful hooks when a later one fails, still there
#     with the release's ownership metadata, so the release adopts it.
#  2. The same helm upgrade --install again (a retry of the failed first
#     install runs the pre-upgrade hooks): the release ServiceAccount was never
#     created, so the temporary one is made again and the Job starts and
#     reports the same cause (not "serviceaccount not found").
#  3. "Pod Identity fixed": kind cannot inject it, so searchPreflight.warnOnly
#     stands in for a passing check. The retry succeeds, the release then owns
#     the real ServiceAccount, and the succeeded hook Job and ConfigMap are gone.
#  4. helm upgrade with the ServiceAccount live: the pre-upgrade check runs as
#     it, and it is neither shadowed nor replaced (same UID).
#  5. helm test runs the same check as a test Pod and prints it with --logs.
#  6. searchPreflight.enabled=false renders no preflight object.
#  7. Uninstall, a failed fresh install, uninstall again, then a passing
#     install: a ServiceAccount left by step 7's failed hooks is adopted, not
#     refused as a conflict.
# HELM=<path> selects the Helm binary (run it with 3.10, current 3.x and 4.x).
# The services image is replaced by the public Bun image (the script needs only
# Bun); the workloads themselves are not expected to start.
set -euo pipefail
cd "$(dirname "$0")/../.."
# A path, so the helm() wrapper below never calls itself.
HELM=${HELM:-$(command -v helm)}
helm() { "$HELM" "$@"; }
CLUSTER=${CLUSTER:-spf-hooks}
NS=agent-relay
REL=ar
SA=agent-relay-search-indexer
if [ -z "${BUN_REF:-}" ]; then
  docker pull -q oven/bun:1.2.19 >/dev/null
  BUN_REF=docker.io/oven/bun@$(docker inspect --format '{{index .RepoDigests 0}}' oven/bun:1.2.19 | sed 's/.*@//')
fi
pass=0; fail=0
# absent | adoptable (left by Helm 3 after a failed hook, carries this release's
# ownership metadata) | other
sa_state() {
  local rel
  rel=$(kubectl -n $NS get sa $SA -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}' 2>/dev/null) || { echo absent; return; }
  [ "$rel" = "$REL" ] && echo adoptable || echo other
}
ok() { echo "OK   $*"; pass=$((pass+1)); }
bad() { echo "FAIL $*"; fail=$((fail+1)); }
# Never replace a cluster this script did not create (SPF_REPLACE_CLUSTER=1 to allow).
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  [ "${SPF_REPLACE_CLUSTER:-0}" = 1 ] || { echo "kind cluster $CLUSTER exists; set CLUSTER=<another name> or SPF_REPLACE_CLUSTER=1" >&2; exit 2; }
  kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
fi
export KUBECONFIG; KUBECONFIG=$(mktemp)
trap 'rm -f "$KUBECONFIG"' EXIT
# The cluster is deleted on exit only once this run created it: a run that lost a
# race for the name never removes the winner's cluster.
kind create cluster --name "$CLUSTER" --image kindest/node:v1.33.1 --wait 120s --kubeconfig "$KUBECONFIG" >/dev/null
trap 'kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true; rm -f "$KUBECONFIG"' EXIT
kubectl create namespace $NS >/dev/null

args=(-n $NS -f charts/sessions-pipeline/ci/search-indexer-values.yaml --set hoopdb.enabled=false
      --set runtimeRole.bootstrapJob.enabled=false --set functionDefaultRevoke.bootstrapJob.enabled=false
      --set "searchIndexer.image.repository=${BUN_REF%@*}" --set "searchIndexer.image.digest=${BUN_REF#*@}"
      --set worker.acknowledgeWorkloadRename=true --set acknowledgeStorageRename=true
      --set searchPreflight.eksClusterName=proof-eks --timeout 4m)
upgrade() { helm upgrade --install $REL charts/sessions-pipeline "${args[@]}" "$@" 2>&1; }
joblog() { kubectl -n $NS logs job/$REL-search-preflight-indexer 2>&1 || true; }

echo "== 1. fresh helm upgrade --install, Pod Identity missing: the preflight blocks"
if out=$(upgrade); then bad "install should have failed"; else
  echo "$out" | sed 's/^/    helm: /'
  grep -q 'pre-install' <<<"$out" && ok "failed at pre-install" || bad "unexpected helm error"
fi
log=$(joblog); echo "$log" | sed 's/^/    log: /'
grep -q '^FAIL indexer credentials: No EKS Pod Identity association for ServiceAccount agent-relay-search-indexer in agent-relay' <<<"$log" \
  && grep -q 'aws eks create-pod-identity-association --cluster-name proof-eks --region us-west-2 --namespace agent-relay --service-account agent-relay-search-indexer' <<<"$log" \
  && ok "Job log has the cause and the create line" || bad "Job log"
msg=$(kubectl -n $NS get pods -l app.kubernetes.io/name=search-preflight -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.message}' 2>/dev/null || true)
echo "    termination message: $msg"
grep -q 'credentials: No EKS Pod Identity association' <<<"$msg" && ok "termination message" || bad "termination message"
st=$(sa_state); [ "$st" != other ] && ok "temporary ServiceAccount: $st" || bad "temporary ServiceAccount left without release ownership"
kubectl -n $NS get deploy $REL-search-indexer >/dev/null 2>&1 && bad "workloads created despite the failed preflight" || ok "no workload created"
helm status $REL -n $NS 2>/dev/null | grep -q 'STATUS: failed' && ok "the failed release is kept (no uninstall)" || bad "release status"

echo "== 2. retry the same helm upgrade --install (pre-upgrade, release ServiceAccount never created)"
first=$(kubectl -n $NS get job $REL-search-preflight-indexer -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
if out=$(upgrade); then bad "retry should still fail (Pod Identity still missing)"; else
  grep -q 'pre-upgrade' <<<"$out" && ok "failed at pre-upgrade" || bad "unexpected: $out"
  grep -qi 'serviceaccount.*not found' <<<"$out" && bad "Job could not start: $out" || true
fi
log=$(joblog)
again=$(kubectl -n $NS get job $REL-search-preflight-indexer -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
[ -n "$again" ] && [ "$again" != "$first" ] && ok "the retry ran a new preflight Job" || bad "no new preflight Job on the retry"
grep -q '^FAIL indexer credentials: No EKS Pod Identity association' <<<"$log" && ok "the Job started as the ServiceAccount and reported the cause" || bad "retry Job log: $log"
st=$(sa_state); [ "$st" != other ] && ok "temporary ServiceAccount: $st" || bad "temporary ServiceAccount left without release ownership"

echo "== 3. cause fixed (warnOnly stands in for Pod Identity): the same retry succeeds"
if out=$(upgrade --set searchPreflight.warnOnly=true); then ok "helm upgrade --install succeeded"; else bad "retry: $out"; fi
[ "$(sa_state)" = adoptable ] && helm get manifest $REL -n $NS | grep -Eq "^  name: \"?$SA\"?$" \
  && ok "the release owns the ServiceAccount (in its manifest, with its ownership metadata)" || bad "ServiceAccount ownership: state=$(sa_state) in-manifest=$(helm get manifest $REL -n $NS | grep -Ec "^  name: \"?$SA\"?$") sa=$(kubectl -n $NS get sa $SA -o jsonpath="{.metadata.uid} {.metadata.annotations}" 2>&1)"
kubectl -n $NS get deploy $REL-search-indexer >/dev/null 2>&1 && ok "workloads created" || bad "no indexer Deployment"
kubectl -n $NS get job $REL-search-preflight-indexer >/dev/null 2>&1 && bad "succeeded hook Job kept" || ok "succeeded hook Job deleted"
kubectl -n $NS get configmap $REL-search-preflight >/dev/null 2>&1 && bad "hook ConfigMap kept" || ok "hook ConfigMap deleted"

echo "== 4. helm upgrade with the ServiceAccount live"
uid=$(kubectl -n $NS get sa $SA -o jsonpath='{.metadata.uid}')
if out=$(upgrade); then bad "upgrade should fail without warnOnly"; else
  grep -q 'pre-upgrade' <<<"$out" && ok "upgrade stopped at pre-upgrade" || bad "unexpected: $out"
fi
grep -q '^RESULT indexer: FAIL (credentials' <<<"$(joblog)" && ok "pre-upgrade log" || bad "pre-upgrade log"
[ "$(kubectl -n $NS get sa $SA -o jsonpath='{.metadata.uid}')" = "$uid" ] && ok "live ServiceAccount untouched (same UID)" || bad "ServiceAccount replaced"

echo "== 5. helm test"
out=$(helm test $REL -n $NS --logs --filter name=$REL-search-preflight-indexer-test 2>&1 || true)
echo "$out" | cut -c1-200 | sed 's/^/    helm test: /'
grep -q 'Phase: *Failed' <<<"$out" && ok "helm test reports the failed check" || bad "helm test phase"
grep -q 'FAIL indexer credentials' <<<"$out" && echo "    (helm test --logs printed the check)" || echo "    (helm test --logs did not print the failed Pod's log)"
tlog=$(kubectl -n $NS logs $REL-search-preflight-indexer-test 2>&1 || true)
grep -q '^FAIL indexer credentials: No EKS Pod Identity association' <<<"$tlog" && ok "the test Pod log has the cause (kubectl logs $REL-search-preflight-indexer-test)" || bad "test Pod log: $tlog"

echo "== 6. opt-out"
# A failed preflight Job and the test Pod are kept for their logs (Helm does not
# manage hook objects); an operator who opts out deletes them by label.
kubectl -n $NS delete job,pod,configmap -l app.kubernetes.io/name=search-preflight --ignore-not-found >/dev/null
upgrade --set searchPreflight.enabled=false >/dev/null && ok "upgrade without preflight" || bad "opt-out upgrade"
[ -z "$(kubectl -n $NS get job,pod,configmap -l app.kubernetes.io/name=search-preflight -o name)" ] && ok "no preflight object rendered" || bad "preflight objects with enabled=false"
[ "$(kubectl -n $NS get sa $SA -o jsonpath='{.metadata.uid}')" = "$uid" ] && ok "ServiceAccount kept" || bad "ServiceAccount changed"

echo "== 7. uninstall; failed fresh install; uninstall; passing install"
helm uninstall $REL -n $NS >/dev/null 2>&1 || true
kubectl -n $NS delete job,pod,configmap -l app.kubernetes.io/name=search-preflight --ignore-not-found >/dev/null
for _ in $(seq 1 30); do [ "$(sa_state)" = absent ] && break; sleep 2; done
[ "$(sa_state)" = absent ] && ok "uninstall removed the ServiceAccount" || bad "ServiceAccount after uninstall: $(sa_state)"
helm install $REL charts/sessions-pipeline "${args[@]}" >/dev/null 2>&1 && bad "install should fail" || ok "fresh install blocked"
echo "    ServiceAccount after the failed install: $(sa_state)"
helm uninstall $REL -n $NS >/dev/null 2>&1 || true
echo "    ServiceAccount after uninstalling the failed release: $(sa_state)"
if out=$(helm install $REL charts/sessions-pipeline "${args[@]}" --set searchPreflight.warnOnly=true 2>&1); then ok "install after a failed install and uninstall"; else bad "install: $out"; fi
[ "$(sa_state)" = adoptable ] && ok "the release owns the ServiceAccount" || bad "ServiceAccount: $(sa_state)"

echo "RESULT: $pass passed, $fail failed (helm $(helm version --short))"
[ "$fail" = 0 ]
