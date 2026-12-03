#!/usr/bin/env bash
# 00  READ-ONLY. Snapshot the install as it is right now, before we touch it.
# Writes evidence/<time>-00-collect/ (credentials redacted; Secret VALUES are
# never read, only their key names). Run first thing, and again whenever
# something surprises us.
source "$(dirname "$0")/lib.sh"
need kubectl helm jq
mkdir -p "$EVID"; cd "$EVID"
log "Collecting into $EVID"

kc config current-context > context.txt 2>&1 || true
kc version -o json 2>/dev/null | jq '{client: .clientVersion.gitVersion, server: .serverVersion.gitVersion}' > versions.json || true
helm version --short > helm-version.txt 2>&1 || true

k get pods -o wide > pods.txt 2>&1 || true
k get deploy,sts,jobs,svc,ingress,cm,sa -o wide > objects.txt 2>&1 || true
k get events --sort-by=.lastTimestamp > events.txt 2>&1 || true
kc get ingressclass > ingressclass.txt 2>&1 || true
kc get nodes -o wide > nodes.txt 2>&1 || true

helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" list -a > helm-list.txt 2>&1 || true
helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" history "$RELEASE" > helm-history.txt 2>&1 || true
helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" get values "$RELEASE" -o yaml 2>&1 | redact > helm-values.yaml || true

# Secret key names only (never values).
k get secrets -o json 2>/dev/null \
  | jq -r '.items[] | select(.type=="Opaque") | "\(.metadata.name): \((.data // {}) | keys | join(", "))"' > secret-keys.txt || true

# Every container image actually running (to compare against the release pins).
k get pods -o json 2>/dev/null \
  | jq -r '.items[] | .metadata.name as $p | (.status.containerStatuses // [])[] | "\($p)  \(.name)  \(.imageID)"' > running-images.txt || true

# Logs: every pod that isn't Ready, current and previous, plus every Job.
mkdir -p logs describe
for p in $(k get pods -o json | jq -r '.items[] | select([.status.containerStatuses[]?.ready] | all | not) | .metadata.name'); do
  k describe pod "$p" 2>&1 | redact > "describe/$p.txt" || true
  k logs "$p" --all-containers --tail=300 2>&1 | redact > "logs/$p.txt" || true
  k logs "$p" --all-containers --previous --tail=300 2>&1 | redact > "logs/$p.previous.txt" || true
done
for j in $(k get jobs -o name 2>/dev/null); do
  n="${j#job.batch/}"
  k logs "$j" --all-containers --tail=300 2>&1 | redact > "logs/job-$n.txt" || true
done
# The indexer always, Ready or not.
if d="$(indexer_deploy)" && [[ -n "$d" ]]; then
  k logs "$d" --all-containers --tail=500 2>&1 | redact > logs/search-indexer.txt || true
  k logs "$d" --all-containers --previous --tail=500 2>&1 | redact > logs/search-indexer.previous.txt || true
fi

# AWS side (read-only), if credentials are on this laptop.
if command -v aws >/dev/null && aws sts get-caller-identity >/dev/null 2>&1; then
  aws sts get-caller-identity --query Arn --output text > aws-identity.txt 2>&1 || true
  aws eks list-pod-identity-associations --region "$AWS_REGION" --cluster-name "$EKS_CLUSTER" --namespace "$NAMESPACE" \
    --output json > pod-identity-associations.json 2>&1 || true
  for id in $(jq -r '.associations[]?.associationId' pod-identity-associations.json 2>/dev/null); do
    aws eks describe-pod-identity-association --region "$AWS_REGION" --cluster-name "$EKS_CLUSTER" --association-id "$id" \
      --query 'association.{sa:serviceAccount,role:roleArn}' --output text
  done > pod-identity-roles.txt 2>&1 || true
else
  echo "no AWS credentials on this laptop" > aws-identity.txt
fi

log "Summary"
info "pods not Ready:"
k get pods --no-headers 2>/dev/null | awk '{split($2,a,"/"); if (a[1]!=a[2] && $3!="Completed") print "      " $0}'
info "failed jobs:"
k get jobs -o json 2>/dev/null | jq -r '.items[] | select(.status.failed // 0 > 0) | "      \(.metadata.name) failed=\(.status.failed)"'
cd "$KIT"
tar czf "$EVID.tgz" -C "$(dirname "$EVID")" "$(basename "$EVID")"
info "evidence: $EVID  (tarball: $EVID.tgz)"
info "Next: bash 01-preflight.sh"
