#!/usr/bin/env bash
# shellcheck disable=SC2015  # `a && b || c` lines are intentional: c is a harmless fallback
# shellcheck disable=SC2016  # the in-pod command expands in the pod
# webapp-update.sh: swap the dashboard (relay-webapp) image on a running install, on the
# chart version already deployed (helm --reuse-values). The default is the image the
# agent-relay customer profiles pin (relay-web 00d5db54): on self-host it hides Operator and
# Needs your input by default, closes the delete dialog after an accepted erase, and Sessions
# search also matches transcript text.
# Keeps every other Helm value and the relay-control image. Output: webapp-update-<time>.txt
#   bash webapp-update.sh            # asks y/N
#   bash webapp-update.sh --check    # shows what would change, changes nothing
# Env: WEBAPP_DIGEST=sha256:<64 hex> (another relay-webapp digest), NS / RELEASE (default
#      agent-relay), ASSUME_YES=1 (no prompt).
set -euo pipefail
unset HELM_CHART
NS="${NS:-agent-relay}" REL="${RELEASE:-agent-relay}"
# Keep in step with relay-webapp.image.digest in charts/agent-relay/values-eks.yaml (tests check it).
DEFAULT_DIGEST=sha256:26a88b8645f481874bb93a6bed8d1f05d5713bfb1ee8e02a72d26711256f1996
DIGEST="${WEBAPP_DIGEST:-$DEFAULT_DIGEST}"
[[ $DIGEST =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "FAIL: WEBAPP_DIGEST must be sha256:<64 hex>"; exit 1; }
CHART_OCI=oci://ghcr.io/agentworkforce/charts/agent-relay
LOG="$PWD/webapp-update-$(date -u +%Y%m%dT%H%M%SZ).txt"; exec > >(tee "$LOG") 2>&1
die() { echo "FAIL: $*"; echo "Send back: $LOG"; exit 1; }
echo "context: $(kubectl config current-context)"
CH=$(helm -n "$NS" list -f "^$REL\$" -o json | jq -r '.[0].chart // empty'); [[ $CH == agent-relay-* ]] || die "release $REL not found"
VER=${CH#agent-relay-}
CTL=$(kubectl -n "$NS" get deploy relay-control -o jsonpath='{.spec.template.spec.containers[0].image}')
WEB=$(kubectl -n "$NS" get deploy relay-webapp -o jsonpath='{.spec.template.spec.containers[0].image}')
echo "chart $VER"; echo "relay-control $CTL"; echo "relay-webapp  $WEB"
if [[ $WEB == *"$DIGEST" ]]; then echo "PASS  relay-webapp already on the new image"; else
  [[ ${1:-} == --check ]] && { echo "CHECK relay-webapp would move to @$DIGEST"; exit 0; }
  if [[ ${ASSUME_YES:-} != 1 ]]; then read -r -p "Update relay-webapp now (about 1 minute, dashboard reloads)? [y/N] " a; [[ $a == [yY] ]] || die "not confirmed"; fi
  helm -n "$NS" upgrade "$REL" $CHART_OCI --version "$VER" --reuse-values --set-string relay-webapp.image.digest="$DIGEST" --wait --timeout 10m \
    || die "helm upgrade failed (undo: helm -n $NS rollback $REL)"
  kubectl -n "$NS" rollout status deploy/relay-webapp --timeout=5m
fi
NEWCTL=$(kubectl -n "$NS" get deploy relay-control -o jsonpath='{.spec.template.spec.containers[0].image}')
[[ $NEWCTL == "$CTL" ]] || die "relay-control image changed ($CTL -> $NEWCTL); run: helm -n $NS rollback $REL"
POD=$(kubectl -n "$NS" get pod -l app.kubernetes.io/name=relay-webapp -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
[[ -n $POD ]] && kubectl -n "$NS" exec "$POD" -- sh -c 'cat $(find / -name runtime-config.js -path "*" 2>/dev/null | head -1)' 2>/dev/null | grep -o -E "(operatorView|approvalsView|coordinationOverlaps): [a-z]+" || true
echo "PASS  relay-webapp on @$DIGEST, relay-control unchanged. Undo: helm -n $NS rollback $REL"
