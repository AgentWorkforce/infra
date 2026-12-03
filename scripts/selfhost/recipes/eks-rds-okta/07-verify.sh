#!/usr/bin/env bash
# 07  READ-ONLY (except helm test pods). The "is it working" checklist:
#     release deployments present and Ready, helm test, the release's full
#     diagnostic (its FAIL/UNKNOWN counts count here), backend health through
#     the Kubernetes service proxy, the public edge through the ALB, and
#     login-config (password, and Okta for --final).
#   bash 07-verify.sh            after 03 (+05): install + edge
#   bash 07-verify.sh --final    acceptance after 06: also requires Okta configured
#   bash 07-verify.sh --no-edge  skip the public ALB checks (no DNS/cert yet)
# Exit 0 only when every required check passed. Okta configured != Okta proven:
# the real sign-ins (README "Okta acceptance") are still people in a browser.
source "$(dirname "$0")/lib.sh"
verify_vendor
need kubectl helm jq curl python3
FINAL=0; EDGE=1
for a in "$@"; do case "$a" in --final) FINAL=1 ;; --no-edge) EDGE=0 ;; *) die "unknown option $a" ;; esac; done
mkdir -p "$EVID"

log "Deployments"
DEPS="$(k get deploy -o json 2>/dev/null || echo '{"items":[]}')"
for want in relay-control relaycast relay-webapp search-indexer read-api ingest-edge; do
  n="$(jq -r --arg w "$want" '[.items[] | select(.metadata.name | test($w))] | length' <<<"$DEPS")"
  if (( n == 0 )); then bad "no deployment matching '$want' in $NAMESPACE"; continue; fi
  jq -r --arg w "$want" '.items[] | select(.metadata.name | test($w))
    | "\(.metadata.name) \(.status.readyReplicas // 0) \(.spec.replicas // 0)"' <<<"$DEPS" | while read -r name r d; do
    if (( d > 0 && r == d )); then echo "PASS $name $r/$d"; else echo "FAIL $name $r/$d ready"; fi
  done > "$EVID/deploy-$want.txt"
  while read -r v rest; do if [[ "$v" == PASS ]]; then ok "$rest"; else bad "$rest (04-indexer-triage.sh / 00-collect.sh)"; fi; done < "$EVID/deploy-$want.txt"
done
k get pods -o wide > "$EVID/pods.txt" 2>&1 || true

log "helm test"
if helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" test "$RELEASE" --logs --timeout 10m 2>&1 | redact > "$EVID/helm-test.txt"; then
  if grep -q 'UNHEALTHY' "$EVID/helm-test.txt"; then bad "helm test reports UNHEALTHY rows:"; grep -E 'UNHEALTHY|FAIL' "$EVID/helm-test.txt" | tail -n 20 | sed 's/^/    /'
  else ok "helm test passed"; grep -E 'HEALTHY|PASS' "$EVID/helm-test.txt" | tail -n 30 | sed 's/^/    /' || true; fi
else bad "helm test failed:"; tail -n 60 "$EVID/helm-test.txt" | sed 's/^/    /'; fi

log "Release diagnostic (cluster scope)"
# Accept only a completed run of THIS invocation: exit 0 (PASS), or exit 2
# (PARTIAL: UNKNOWN rows) backed by a fresh, valid report with 0 FAIL. Exit 2
# is also "report file already exists", so the report must be new and parse.
REPORT="$EVID/diagnostic.json"
[[ ! -e "$REPORT" ]] || die "$REPORT already exists (evidence directories must be unique per run)"
DSTART=$(date +%s)
set +e
python3 "$KIT/vendor/scripts/support/diagnose-install.py" --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  --release "$RELEASE" --scope cluster --eks-cluster "$EKS_CLUSTER" --aws-region "$AWS_REGION" \
  --values "$VALUES" --output "$REPORT" 2>&1 | redact > "$EVID/diagnostic.txt"
drc=${PIPESTATUS[0]}; set -e
VALID=0
if [[ -s "$REPORT" ]] && (( $(stat -c %Y "$REPORT" 2>/dev/null || stat -f %m "$REPORT") >= DSTART )) \
   && jq -e '(.summary.PASS|type=="number") and (.summary.FAIL|type=="number") and (.summary.UNKNOWN|type=="number")' "$REPORT" >/dev/null 2>&1; then
  VALID=1
fi
DF="$(jq -r '.summary.FAIL' "$REPORT" 2>/dev/null || echo '?')"
DU="$(jq -r '.summary.UNKNOWN' "$REPORT" 2>/dev/null || echo '?')"
DP="$(jq -r '.summary.PASS' "$REPORT" 2>/dev/null || echo '?')"
info "diagnostic exit $drc: PASS $DP, FAIL $DF, UNKNOWN $DU (fresh valid report: $([[ $VALID == 1 ]] && echo yes || echo NO))"
if (( VALID == 1 )) && [[ "$DF" == 0 ]] && { (( drc == 0 )) && [[ "$DU" == 0 ]] || { (( drc == 2 )) && [[ "$DU" != 0 ]]; }; }; then
  ok "diagnostic: no FAIL"
  if [[ "$DU" != 0 ]]; then
    # Two kinds of UNKNOWN are expected and covered elsewhere: the database rows
    # --scope cluster skips on purpose (helm test checks every login in-cluster),
    # and IAM policy simulation this login may not run (helm test proves the pods
    # get AWS credentials; the search/OpenSearch rows prove the access works).
    UO="$(jq '[.checks[] | select(.status=="UNKNOWN")
             | select(((.detail // "") == "not-requested-cluster-only" or ((.detail // "") | test("not simulated \\(aws-access-denied\\)"))) | not)] | length' "$REPORT")"
    if (( FINAL )) && [[ "$UO" != 0 ]]; then bad "diagnostic: $UO UNKNOWN check(s) that could not run (not just skipped database rows / IAM simulation)"
    else warn "diagnostic: $DU UNKNOWN ($((DU - UO)) expected: skipped database rows / IAM simulation; $UO other)"; fi
    grep -E '^\s*UNKNOWN' "$EVID/diagnostic.txt" | head -n 10 | sed 's/^/    /' || true
  fi
else
  bad "diagnostic did not complete cleanly (exit $drc, FAIL $DF, report valid: $VALID):"
  { grep -E '^\s*FAIL' "$EVID/diagnostic.txt" | head -n 20 || tail -n 15 "$EVID/diagnostic.txt"; } | sed 's/^/    /'
fi

log "Backend health (in-cluster, through the Kubernetes service proxy)"
svc_health() { # service-name-regex path label
  local s port body
  s="$({ k get svc -o name 2>/dev/null || true; } | sed 's#service/##' | grep -E "$1" | head -n1 || true)"
  [[ -n "$s" ]] || { bad "$3: no Service matching $1"; return; }
  port="$(k get svc "$s" -o jsonpath='{.spec.ports[0].port}')"
  if body="$(kc get --raw "/api/v1/namespaces/$NAMESPACE/services/$s:$port/proxy$2" 2>&1)"; then ok "$3: $s:$port$2 answers"
  else bad "$3: $s:$port$2 -> $(head -c 160 <<<"$body" | redact)"; fi
}
svc_health '^relay-control$' /healthz 'control API'
svc_health '^relaycast$' /health 'relaycast'
svc_health 'read-api$' /healthz 'history read API'

CFG=""
if (( EDGE )); then
  log "Public edge (through the ALB, from this laptop)"
  # curl's exit status and the HTTP code kept apart: a failed curl is "ERR<exit>",
  # never a code (curl -w prints 000 on failure; "|| echo 000" made it 000000).
  http_code() { local c rc; c="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$1" 2>/dev/null)" && rc=0 || rc=$?
    if (( rc != 0 )) || ! [[ "$c" =~ ^[1-5][0-9][0-9]$ ]]; then echo "ERR${rc}"; else echo "$c"; fi; }
  chk() { # url  -> must answer 2xx/3xx through DNS + TLS + ALB + backend
    local code; code="$(http_code "$1")"
    if [[ "$code" =~ ^[23] ]]; then ok "$1 -> $code"; else bad "$1 -> $code (ERR<n> = curl failed: DNS/TLS/VPN; 502/503 = backend unhealthy)"; fi; }
  chk "https://$DOMAIN/login"
  chk "https://$DOMAIN/cloud/api/v1/auth/login-config"
  chk "https://api.$DOMAIN/healthz"
  chk "https://cast.$DOMAIN/health"
  # history.* denies every unrouted path at the ALB (probes included): a 404
  # from it proves DNS + TLS + ALB only. Backend health is the proxy check above.
  code="$(http_code "https://history.$DOMAIN/")"
  [[ "$code" =~ ^[1-4][0-9][0-9]$ ]] && ok "history.$DOMAIN edge answers ($code; edge only)" || bad "history.$DOMAIN: no valid HTTP answer ($code: DNS/TLS/VPN, or a 5xx from the ALB)"
  CFG="$(curl -fsS --max-time 15 "https://$DOMAIN/cloud/api/v1/auth/login-config" 2>/dev/null || true)"
else
  warn "public edge not checked (--no-edge)"
  (( FINAL )) && bad "--final needs the public edge"
fi
if [[ -z "$CFG" ]]; then
  # Fall back to the service proxy for the sign-in settings.
  s="$({ k get svc -o name 2>/dev/null || true; } | sed 's#service/##' | grep -E '^relay-control$' | head -n1 || true)"
  [[ -n "$s" ]] && CFG="$(kc get --raw "/api/v1/namespaces/$NAMESPACE/services/$s:$(k get svc "$s" -o jsonpath='{.spec.ports[0].port}')/proxy/cloud/api/v1/auth/login-config" 2>/dev/null || true)"
fi
echo "$CFG" > "$EVID/login-config.json"
log "Sign-in methods"
info "login-config: $(jq -c '{methods, oidc}' <<<"$CFG" 2>/dev/null || echo unavailable)"
jq -e '.methods | index("password")' <<<"$CFG" >/dev/null 2>&1 && ok "password sign-in on" || bad "password sign-in not listed"
if jq -e '.oidc.displayName' <<<"$CFG" >/dev/null 2>&1; then ok "Okta configured ($(jq -r .oidc.displayName <<<"$CFG"))"
elif (( FINAL )); then bad "Okta not configured (06-okta.sh)"
else info "Okta not configured yet (06-okta.sh)"; fi
if jq -e '.oidc.displayName' <<<"$CFG" >/dev/null 2>&1; then
  P7="$(okta_secret_probe || true)"
  case "$P7" in OK*) ok "Okta accepts relay-control's client secret (token endpoint probe)";; *) bad "Okta secret probe: $P7";; esac
fi
(( FINAL )) && info "Configured is not proven: README 'Okta acceptance' (in-group sign-in works, out-of-group refused) is still required."

log "Result"
(( FAILS == 0 )) && info "Next: first admin signs in with the setup key (below), then the desktop app."
info "Setup key (single use) if the first admin hasn't signed in (prints to the terminal only):"
info "  kubectl --context $KUBE_CONTEXT -n $NAMESPACE get secret agent-relay-secrets -o jsonpath='{.data.selfhost-setup-key}' | base64 -d"
finish
