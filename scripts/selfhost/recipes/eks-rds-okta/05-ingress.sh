#!/usr/bin/env bash
# 05  CREATES THE ALB INGRESS. Renders the release's EKS ALB Ingress (vendored
#     eks-alb-ingress.sh from 2026.11.24) for DOMAIN + api./cast./history.,
#     switches the scheme to ALB_SCHEME (internal by default), shows it, applies
#     it after you confirm, waits for the ALB, and prints the DNS records their
#     DNS admin must create.
#   bash 05-ingress.sh            # render, confirm, apply
#   bash 05-ingress.sh --render   # print only
source "$(dirname "$0")/lib.sh"
verify_vendor
need kubectl jq python3 aws
placeholder "$CERT_ARN" && die "set CERT_ARN in env.sh"
OUT="$(mktemp)"
EKS_ALB_DOMAIN="$DOMAIN" EKS_ALB_CERT_ARN="$CERT_ARN" \
  bash "$KIT/vendor/scripts/selfhost/eks-alb-ingress.sh" "$NAMESPACE" > "$OUT"
sed -i.bak "s#alb.ingress.kubernetes.io/scheme: internet-facing#alb.ingress.kubernetes.io/scheme: $ALB_SCHEME#" "$OUT"
grep -q "scheme: $ALB_SCHEME" "$OUT" || die "could not set the ALB scheme"
# Optional: only these source CIDRs may reach the ALB (e.g. their VPN ranges).
if [[ -n "${ALB_INBOUND_CIDRS:-}" ]]; then
  sed -i.bak "s#^\([[:space:]]*\)alb.ingress.kubernetes.io/scheme: .*#&\n\1alb.ingress.kubernetes.io/inbound-cidrs: $ALB_INBOUND_CIDRS#" "$OUT"
  grep -q "inbound-cidrs: $ALB_INBOUND_CIDRS" "$OUT" || die "could not set inbound-cidrs"
fi
mkdir -p "$EVID"; cp "$OUT" "$EVID/ingress.yaml"
if [[ "${1:-}" == --render ]]; then cat "$OUT"; exit 0; fi
# The certificate must cover all four hosts. A wildcard on the parent zone
# (*.example.com) covers the dashboard (ar.example.com) but not api./cast./
# history.ar.example.com: the dashboard loads while the desktop app, uploads and
# sign-in fail. Refuse before touching the ALB.
CJ="$(aws acm describe-certificate --region "$AWS_REGION" --certificate-arn "$CERT_ARN" --output json 2>/dev/null)" \
  || die "can't read certificate $CERT_ARN in $AWS_REGION (acm:DescribeCertificate)"
[[ "$(jq -r .Certificate.Status <<<"$CJ")" == ISSUED ]] || die "certificate $CERT_ARN is $(jq -r .Certificate.Status <<<"$CJ"), not ISSUED"
UNCOVERED="$(cert_uncovered "$(jq -r '.Certificate.SubjectAlternativeNames[]?' <<<"$CJ")")"
[[ -z "$UNCOVERED" ]] || die "certificate $CERT_ARN does not cover: $(tr '\n' ' ' <<<"$UNCOVERED")
  A wildcard covers one level only. Request an ACM certificate for $DOMAIN and *.$DOMAIN
  (or the four names), validate it by DNS, set CERT_ARN in env.sh and rerun."
ok "certificate covers $DOMAIN, api., cast., history."
log "Ingress to apply (scheme $ALB_SCHEME, hosts below), saved to $EVID/ingress.yaml"
grep -E '^\s+- host:|scheme:|certificate-arn' "$OUT" | sed 's/^/    /'
# Every backend Service and port must exist, or the ALB gets empty target groups.
BACKENDS="$(python3 - "$OUT" <<'PY2'
import re, sys
seen = set()
for m in re.finditer(r'service:\s*\{\s*name:\s*([^,\s}]+)\s*,\s*port:\s*\{\s*(number|name):\s*([^\s}]+)', open(sys.argv[1]).read()):
    if m.group(1) == 'edge-deny' and m.group(3) == 'use-annotation':
        continue   # the ALB fixed-response action, not a Service
    seen.add((m.group(1), m.group(2), m.group(3)))
for s in sorted(seen): print(*s)
PY2
)"
[[ -n "$BACKENDS" ]] || die "could not read any backend from the rendered Ingress"
MISSING=0
while read -r svc kind port; do
  if ! J="$(k get svc "$svc" -o json 2>/dev/null)"; then bad "backend Service $svc is missing"; MISSING=1; continue; fi
  if [[ "$kind" == number ]]; then q='[.spec.ports[] | select(.port == ($p|tonumber))] | length'; else q='[.spec.ports[] | select(.name == $p)] | length'; fi
  if [[ "$(jq -r --arg p "$port" "$q" <<<"$J")" -gt 0 ]]; then ok "backend $svc:$port"
  else bad "Service $svc has no port $port"; MISSING=1; fi
done <<<"$BACKENDS"
(( MISSING == 0 )) || die "fix the missing backends (03-install) before creating the ALB"
k diff -f "$OUT" >/dev/null 2>&1 && info "no change vs. the live Ingress" || true
if [[ "${KIT_YES:-}" == 1 ]]; then a=y; else read -r -p "    Apply this Ingress to $NAMESPACE? [y/N] " a; fi
[[ "$a" == y || "$a" == Y ]] || die "not applied"
k apply -f "$OUT"
log "Waiting for the ALB address (up to 5 min)"
NAME="$(grep -m1 -E '^  name:' "$OUT" | awk '{print $2}')"
for _ in $(seq 60); do
  H="$(k get ingress "$NAME" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
  [[ -n "$H" ]] && break; sleep 5
done
if [[ -z "${H:-}" ]]; then
  bad "no ALB address yet. Controller events:"; k describe ingress "$NAME" | sed -n '/Events:/,$p' | sed 's/^/    /'
  exit 1
fi
ok "ALB: $H"
log "Target health (up to 5 min)"
LB_ARN="$(aws elbv2 describe-load-balancers --region "$AWS_REGION" --query "LoadBalancers[?DNSName=='$H'].LoadBalancerArn | [0]" --output text 2>/dev/null || true)"
if [[ -z "$LB_ARN" || "$LB_ARN" == None ]]; then
  warn "can't read the load balancer from AWS (elasticloadbalancing:Describe* denied?): check target groups in the console"
else
  END=$(( $(date +%s) + ${TARGET_WAIT:-300} ))   # a deadline, not a count: each AWS call can be slow
  # Healthy means: target groups exist (one per backend Service at least), every
  # group has targets, and every target is exactly "healthy". An ALB address can
  # appear before the controller has made its groups: keep waiting, never pass.
  NEED="$(wc -l <<<"$BACKENDS" | tr -d ' ')"
  while :; do
    UNHEALTHY=0; SUMMARY=""
    TGS="$(aws elbv2 describe-target-groups --region "$AWS_REGION" --load-balancer-arn "$LB_ARN" --query 'TargetGroups[].TargetGroupArn' --output text 2>/dev/null || true)"
    [[ "$TGS" == None ]] && TGS=""
    NTG="$(wc -w <<<"$TGS" | tr -d ' ')"
    if (( NTG < NEED )); then UNHEALTHY=1; SUMMARY="target groups: $NTG of at least $NEED backends"$'\n'; fi
    for tg in $TGS; do
      st="$(aws elbv2 describe-target-health --region "$AWS_REGION" --target-group-arn "$tg" --query 'TargetHealthDescriptions[].TargetHealth.State' --output text 2>/dev/null || echo ERR)"
      [[ "$st" == None ]] && st=""
      SUMMARY+="${tg##*/targetgroup/}: ${st:-no targets}"$'\n'
      [[ -n "$st" ]] || UNHEALTHY=1
      for x in $st; do [[ "$x" == healthy ]] || UNHEALTHY=1; done
    done
    (( UNHEALTHY == 0 )) && break
    (( $(date +%s) >= END )) && break
    info "waiting for healthy targets: $(tr '\n' ' ' <<<"$SUMMARY" | head -c 300)"; sleep 15
  done
  sed 's/^/    /' <<<"$SUMMARY"
  (( UNHEALTHY == 0 )) && ok "every target group has healthy targets" || bad "some target groups are not healthy (above): k describe ingress $NAME"
fi
log "DNS records for their DNS admin (CNAME, or Route 53 alias A to the ALB)"
for h in "$DOMAIN" "api.$DOMAIN" "cast.$DOMAIN" "history.$DOMAIN"; do printf '    %-40s CNAME  %s\n' "$h" "$H"; done
info "Then: bash 07-verify.sh"
finish
