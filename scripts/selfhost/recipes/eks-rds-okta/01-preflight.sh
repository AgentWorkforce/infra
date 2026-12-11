#!/usr/bin/env bash
# 01  READ-ONLY. Every prerequisite, as one PASS/FAIL list, before anything changes.
# Covers: tools, cluster, PostgreSQL version, OpenSearch + FGAC, IAM roles, sessions bucket (WARN only),
# Pod Identity, values file, ALB/ACM/DNS, Okta reachability (laptop and cluster),
# GHCR + GitHub reachability. Any FAIL names the script/step that fixes it.
#   bash 01-preflight.sh          before the repair: Pod Identity / search problems
#                                 that 02/03 fix are TODO, not FAIL
#   bash 01-preflight.sh --final  after the repair: every TODO is a failure
# Exit: 0 ready (maybe with TODOs), 1 any FAIL, 2 TODOs left with --final.
source "$(dirname "$0")/lib.sh"
verify_vendor
DIAG="$KIT/vendor/scripts/support/diagnose-install.py"
FINAL=0; [[ "${1:-}" == --final ]] && FINAL=1
todo() { if (( FINAL )); then bad "$*"; else pend "$*"; fi; }
mkdir -p "$EVID"

log "Tools"
for t in aws kubectl helm jq openssl curl python3; do
  if command -v "$t" >/dev/null; then ok "$t"; else bad "$t missing (install it before anything else)"; fi
done
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3,10) else 1)' && ok "python3 >= 3.10" || bad "python3 < 3.10"

log "Cluster ($KUBE_CONTEXT)"
if kc get ns "$NAMESPACE" -o name >/dev/null 2>&1; then ok "namespace $NAMESPACE reachable"
else bad "cannot reach namespace $NAMESPACE (VPN on? right context?)"; fi
kc auth can-i create deployments -n "$NAMESPACE" >/dev/null 2>&1 && ok "can create deployments" || bad "this login can't create deployments in $NAMESPACE"
kc auth can-i create roles -n "$NAMESPACE" >/dev/null 2>&1 && ok "can create Roles (helm test status)" || warn "can't create Roles: set STATUS_RBAC=0 for 03-install"

log "AWS"
if ID="$(aws sts get-caller-identity --query Arn --output text 2>/dev/null)"; then ok "AWS identity $ID"
else bad "no AWS credentials on this laptop (aws sso login / their usual profile)"; fi
AUTO="$(aws eks describe-cluster --region "$AWS_REGION" --name "$EKS_CLUSTER" --query cluster.computeConfig.enabled --output text 2>/dev/null || true)"
if [[ "$AUTO" == True || "$AUTO" == true ]]; then
  ok "EKS Auto Mode: the Pod Identity agent is built in (no add-on needed)"
elif aws eks describe-addon --region "$AWS_REGION" --cluster-name "$EKS_CLUSTER" --addon-name eks-pod-identity-agent \
       --query addon.status --output text 2>/dev/null | grep -q ACTIVE; then
  ok "eks-pod-identity-agent add-on ACTIVE"
elif kc -n kube-system get ds eks-pod-identity-agent >/dev/null 2>&1; then
  ok "pod identity agent DaemonSet present"
else
  bad "EKS Pod Identity agent not found (not Auto Mode, no eks-pod-identity-agent add-on/DaemonSet): no pod gets AWS credentials"
fi

log "PostgreSQL ($RDS_HOST)"
# Each lookup is its own conditional: a denied or failed API call must not end
# the preflight (set -e), and "denied" is reported apart from "not found".
PGV=""; PGERR=""
if J="$(aws rds describe-db-instances --region "$AWS_REGION" --output json 2>&1)"; then
  PGV="$(jq -r --arg h "$RDS_HOST" '[.DBInstances[] | select(.Endpoint.Address==$h) | .EngineVersion][0] // empty' <<<"$J" 2>/dev/null || true)"
else PGERR="describe-db-instances: $(head -c 160 <<<"$J")"; fi
if [[ -z "$PGV" ]]; then
  if J="$(aws rds describe-db-clusters --region "$AWS_REGION" --output json 2>&1)"; then
    PGV="$(jq -r --arg h "$RDS_HOST" '[.DBClusters[] | select(.Endpoint==$h or .ReaderEndpoint==$h) | .EngineVersion][0] // empty' <<<"$J" 2>/dev/null || true)"
  else PGERR="${PGERR:+$PGERR; }describe-db-clusters: $(head -c 160 <<<"$J")"; fi
fi
if [[ -n "$PGV" ]]; then
  if (( ${PGV%%.*} >= 16 )); then ok "PostgreSQL $PGV"
  else bad "PostgreSQL $PGV: 16+ required (HoopDb). Plan B in README: a new RDS PostgreSQL 17. Do NOT reset to work around it"; fi
else
  [[ -n "$PGERR" ]] && warn "AWS could not tell the engine version (${PGERR//$'\n'/ })"
  todo "PostgreSQL version unproven: ask for SELECT version(); (03 also checks it with SQL and refuses 15 before changing anything)"
fi
log "Databases: tables owned by the master login (read-only Job in the cluster)"
DBO="$(db_ownership_check 2>&1 || true)"; echo "$DBO" | redact | sed 's/^/    /'
DEC="$(db_ownership_decision <<<"$DBO")"
case "$DEC" in
  "in-place OK"*) ok "$DEC" ;;
  "reset needed"*) todo "$DEC" ;;
  "data present"*) bad "$DEC" ;;
  *) todo "$DEC" ;;
esac
echo "$DEC" > "$EVID/db-decision.txt"

log "OpenSearch ($OPENSEARCH_DOMAIN)"
if D="$(aws opensearch describe-domain --region "$AWS_REGION" --domain-name "$OPENSEARCH_DOMAIN" --output json 2>/dev/null)"; then
  EP="$(jq -r '.DomainStatus.Endpoints.vpc // .DomainStatus.Endpoint // empty' <<<"$D")"
  ok "domain found, endpoint $EP"
  echo "$EP" > "$EVID/opensearch-endpoint.txt"
  [[ "$(jq -r .DomainStatus.AdvancedSecurityOptions.Enabled <<<"$D")" == true ]] \
    && ok "fine-grained access control ON (02-opensearch-roles maps our two roles)" \
    || info "fine-grained access control OFF: IAM policy alone decides (02 not needed)"
  info "FGAC internal user DB: $(jq -r .DomainStatus.AdvancedSecurityOptions.InternalUserDatabaseEnabled <<<"$D")"
  if grep -qE "url:[[:space:]]*\"?$EP" "$VALUES" 2>/dev/null; then bad "VALUES has the OpenSearch URL without https:// (must be https://$EP)"; fi
  grep -qE "https://$EP" "$VALUES" 2>/dev/null && ok "VALUES points search at https://$EP" || warn "VALUES doesn't contain https://$EP: check search.opensearch.url"
elif [[ -n "${OPENSEARCH_ENDPOINT:-}" ]]; then
  todo "can't describe domain $OPENSEARCH_DOMAIN (no es:DescribeDomain for this login): FGAC state unknown; ask their admin. The search section below proves access from the cluster"
  EP="${OPENSEARCH_ENDPOINT#https://}"
  grep -qE "https://$EP" "$VALUES" 2>/dev/null && ok "VALUES points search at https://$EP" || bad "VALUES doesn't contain https://$EP: set search.opensearch.url"
else bad "can't describe domain $OPENSEARCH_DOMAIN (name/region/permissions; or set OPENSEARCH_ENDPOINT in env.sh)"; fi

log "IAM roles"
for arn in "$INDEXER_ROLE_ARN" "$READER_ROLE_ARN"; do
  aws iam get-role --role-name "${arn##*/}" >/dev/null 2>&1 && ok "role ${arn##*/} exists" || bad "role $arn not found"
done

log "Pod Identity associations (read-only)"
set +e
python3 "$DIAG" --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" --release "$RELEASE" \
  --only pod-identity --no-iam-simulate --eks-cluster "$EKS_CLUSTER" --aws-region "$AWS_REGION" > "$EVID/pod-identity.txt" 2>&1
rc=$?; set -e
redact < "$EVID/pod-identity.txt" | sed 's/^/    /'
case $rc in
  0) ok "Pod Identity: every workload that needs AWS has an association" ;;
  1) todo "Pod Identity: missing/wrong association (above). Put sa=roleArn in POD_IDENTITY_ROLES (env.sh); 03 creates it" ;;
  *) todo "Pod Identity: could not be fully checked (exit $rc, above); 03 checks again before changing anything" ;;
esac

log "Search readiness (read-only, from inside the cluster)"
set +e
python3 "$DIAG" --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" --release "$RELEASE" \
  --only search --aws-region "$AWS_REGION" > "$EVID/search.txt" 2>&1
rc=$?; set -e
redact < "$EVID/search.txt" | sed 's/^/    /'
case $rc in
  0) ok "search: OpenSearch reachable and authorized from the cluster" ;;
  1) todo "search: failing (above). 403/security_exception -> 02-opensearch-roles.sh; credentials -> Pod Identity; then 03" ;;
  *) todo "search: could not be fully checked (exit $rc, above)" ;;
esac

log "Values file ($VALUES)"
if [[ -f "$VALUES" ]]; then
  ok "found"
  [[ "$VALUES" != *" "* ]] || bad "values path has a space; rename it (values-poc.yaml)"
  # Comments may hold examples; only live lines count.
  PL="$(grep -nE 'example\.com|CHANGE_ME|<[a-z ]+>' "$VALUES" | grep -vE '^[0-9]+:[[:space:]]*#' || true)"
  if [[ -z "$PL" ]]; then ok "no example/placeholder values"
  else bad "$(wc -l <<<"$PL" | tr -d ' ') placeholder line(s) left:"; sed 's/^/      /' <<<"$PL"; fi
  grep -q "$DOMAIN" "$VALUES" && ok "uses $DOMAIN" || bad "values don't mention $DOMAIN"
else bad "values file $VALUES not found"; fi

# Read-only (s3api get-* only). Never a FAIL: the install runs without these settings.
# This is the complete check; 08-session-erase.sh enforces only part of it (see the notes
# below), so an unmet setting can otherwise surface first in the middle of an erase upgrade.
log "Sessions bucket (what operator session erase needs; read-only)"
# The bucket and key root from the same values files the install passes to helm, in order;
# what they can't settle comes from the deployed release's computed values.
sessions_values_files
SB=""; SB_HOW=""; SKR=""; SKR_HOW=""
while read -r what val how; do
  [[ "$val" == - ]] && val=""
  case "$what" in bucket) SB="$val"; SB_HOW="$how" ;; keyroot) SKR="$val"; SKR_HOW="$how" ;; esac
done < <(values_sessions_bucket "${SESSIONS_VALUES_FILES[@]}" 2>/dev/null || true)
if { [[ -z "$SB" ]] || [[ -z "$SKR" ]]; } && J="$(helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" get values "$RELEASE" --all -o json 2>/dev/null)"; then
  if [[ -z "$SB" ]]; then
    SB="$(jq -r '[.site.sessionsBucket, .["sessions-pipeline"].ingestEdge.locker.bucket] | map(select(. != null and . != "")) | first // ""' <<<"$J" 2>/dev/null || true)"
    [[ -n "$SB" ]] && SB_HOW="from the deployed release $RELEASE (the values files: ${SB_HOW:-nothing})"
  fi
  if [[ -z "$SKR" ]]; then
    SKR="$(jq -r '.["sessions-pipeline"].ingestEdge.keyRoot // ""' <<<"$J" 2>/dev/null || true)"
    [[ -n "$SKR" ]] && SKR_HOW="from the deployed release $RELEASE (the values files: $SKR_HOW)"
  fi
fi
if [[ -z "$SB" ]] || placeholder "$SB"; then
  warn "sessions bucket unknown (${SB_HOW:-no answer}): can't check the settings operator session erase needs (docs/self-hosted-eks.md#sessions-bucket-settings)"
else
  info "bucket $SB ($SB_HOW)"
  if [[ -n "$SKR" ]]; then info "key root $SKR/ ($SKR_HOW)"
  else warn "session key root unknown ($SKR_HOW): lifecycle rules are checked over the whole bucket"; fi
  while IFS= read -r line; do
    st="${line%% *}"; line="${line#* }"; chk="${line%% *}"; line="${line#* }"
    case "$chk" in
      versioning) note="08-session-erase.sh refuses it at --stage bytes, and at --stage fence with the fence-aware workers" ;;
      encryption|lifecycle) note="with the fence-aware workers 08-session-erase.sh refuses it at --stage fence and --stage bytes" ;;
      mfa-delete) note="08-session-erase.sh does not check this; the eraser's version deletes fail" ;;
      policy) note="08-session-erase.sh does not check this; without them a writer can still create SSE-KMS or SSE-C objects the fence-aware erase refuses" ;;
      *) note="" ;;
    esac
    case "$st" in
      OK) ok "$line" ;;
      NO) warn "${line%% :: *}${note:+ ($note)}"
          if [[ "$line" == *" :: "* ]]; then info "      fix: ${line#* :: }"; fi ;;
      UNKNOWN) warn "${line%% :: *}"
          if [[ "$line" == *" :: "* ]]; then info "      to do: ${line#* :: }"; fi ;;
    esac
  done < <(sessions_bucket_erase_checks "$SB" "$SKR")
fi

log "Edge: ALB, certificate, DNS"
kc get ingressclass alb >/dev/null 2>&1 && ok "IngressClass alb present" || bad "no IngressClass 'alb' (AWS Load Balancer Controller or Auto Mode needed for 05-ingress)"
if [[ "$ALB_SCHEME" == internal ]]; then
  VPC="$(aws eks describe-cluster --region "$AWS_REGION" --name "$EKS_CLUSTER" --query cluster.resourcesVpcConfig.vpcId --output text 2>/dev/null || true)"
  n="$(aws ec2 describe-subnets --region "$AWS_REGION" --filters "Name=vpc-id,Values=$VPC" "Name=tag-key,Values=kubernetes.io/role/internal-elb" --query 'length(Subnets)' --output text 2>/dev/null || echo 0)"
  (( n >= 2 )) && ok "$n subnets tagged kubernetes.io/role/internal-elb" || bad "internal ALB needs >=2 subnets tagged kubernetes.io/role/internal-elb=1 in $VPC (found $n)"
fi
if placeholder "$CERT_ARN"; then todo "CERT_ARN not set (needed by 05) (ACM cert for $DOMAIN, api., cast., history.)"
elif C="$(aws acm describe-certificate --region "$AWS_REGION" --certificate-arn "$CERT_ARN" --output json 2>/dev/null)"; then
  [[ "$(jq -r .Certificate.Status <<<"$C")" == ISSUED ]] && ok "certificate ISSUED" || bad "certificate status $(jq -r .Certificate.Status <<<"$C")"
  names="$(jq -r '.Certificate.SubjectAlternativeNames[]' <<<"$C")"
  miss="$(cert_uncovered "$names")"
  for h in "$DOMAIN" "api.$DOMAIN" "cast.$DOMAIN" "history.$DOMAIN"; do
    if grep -qxF "$h" <<<"$miss"; then bad "cert does not cover $h (a wildcard covers one level: request $DOMAIN + *.$DOMAIN)"; else ok "cert covers $h"; fi
  done
else bad "can't read certificate $CERT_ARN"; fi
for h in "$DOMAIN" "api.$DOMAIN" "cast.$DOMAIN" "history.$DOMAIN"; do
  ip="$(python3 -c 'import socket,sys; print(socket.gethostbyname(sys.argv[1]))' "$h" 2>/dev/null || true)"
  [[ -n "$ip" ]] && ok "$h resolves ($ip)" || todo "$h doesn't resolve yet (05-ingress + their DNS record)"
done

log "Okta"
ISS="${OKTA_ISSUER:-$OKTA_ORG}"
if placeholder "$OKTA_ORG"; then todo "OKTA_ORG not set yet (06)"
else
  curl -fsS "$ISS/.well-known/openid-configuration" >/dev/null 2>&1 && ok "issuer $ISS answers from this laptop" || bad "issuer $ISS unreachable from this laptop"
  CTRL="$(k get deploy -o name 2>/dev/null | grep -E 'relay-control$' | head -n1 || true)"
  if [[ -n "$CTRL" ]]; then
    if k exec "$CTRL" -- node -e "fetch(process.argv[1]+'/.well-known/openid-configuration').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(2))" "$ISS" >/dev/null 2>&1; then
      ok "relay-control pod reaches $ISS (token exchange will work)"
    else bad "relay-control pod can't reach $ISS: Okta sign-in will fail at the callback (egress/proxy to *.okta.com)"; fi
  else todo "relay-control not running yet: rerun after 03-install for the in-cluster Okta check"; fi
fi

log "Downloads the installer needs"
helm show chart "$HELM_CHART" --version "$CHART_VERSION" >/dev/null 2>&1 && ok "ghcr.io chart $CHART_VERSION pullable" || bad "can't pull $HELM_CHART $CHART_VERSION (ghcr.io blocked by proxy?)"
curl -fsS -o /dev/null "https://raw.githubusercontent.com/AgentWorkforce/infra/agent-relay-$RELEASE_VERSION/README.md" && ok "raw.githubusercontent.com reachable" || bad "raw.githubusercontent.com blocked (configure-rds.sh downloads rds-setup.sh from it)"

log "Result"
if (( FAILS == 0 && ! FINAL )); then info "Next: 02-opensearch-roles.sh (if FGAC), then 03-install.sh"; fi
(( FAILS == 0 )) || info "Fix each FAIL first; README 'Known failures' has the fix."
if (( FINAL )); then finish strict; else finish; fi
