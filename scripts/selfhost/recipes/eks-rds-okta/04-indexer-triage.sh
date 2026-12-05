#!/usr/bin/env bash
# 04  READ-ONLY. Why is the search indexer crash-looping? Reads the indexer's
#     current + previous logs, its init container (wait-for-search-bootstrap),
#     the bootstrap Job, the Pod Identity binding of its ServiceAccount, and
#     the search check, then matches known failure signatures to the fix.
source "$(dirname "$0")/lib.sh"
need kubectl jq
mkdir -p "$EVID"
# Every lookup below may legitimately find nothing (first start, no previous
# container, no matching line): none of that may end the triage early.
D="$(indexer_deploy)"
[[ -n "$D" ]] || die "no search-indexer deployment in $NAMESPACE (did helm install sessions-pipeline?)"
log "Indexer: $D"
k get "$D" -o wide || true
SA="$(k get "$D" -o jsonpath='{.spec.template.spec.serviceAccountName}' 2>/dev/null || true)"
info "ServiceAccount: ${SA:-unknown}"
{ k get pods -o wide 2>/dev/null || true; } | grep -E 'search-indexer' || true

ALL="$EVID/all.txt"; : > "$ALL"
PODS="$({ k get pods -o name 2>/dev/null || true; } | grep -E 'search-indexer' | grep -v bootstrap || true)"
for p in $PODS; do
  { echo "### $p describe"; k describe "$p" 2>&1 | sed -n '/Init Containers:/,/Volumes:/p; /Events:/,$p' || true
    echo "### $p logs"; k logs "$p" --all-containers --tail=300 2>&1 || echo "(no current logs)"
    echo "### $p previous"; k logs "$p" --all-containers --previous --tail=300 2>&1 || echo "(no previous container: first start)"
  } | redact >> "$ALL" || true
done
for j in $(bootstrap_jobs); do
  { echo "### $j"; k describe "$j" 2>&1 | sed -n '/Pods Statuses:/,$p' || true
    k logs "$j" --all-containers --tail=300 2>&1 || echo "(no Job logs)"; } | redact >> "$ALL" || true
done
log "Last indexer lines"
{ grep -vE '^\s*$' "$ALL" | grep -iE 'error|fail|refus|denied|exception|fatal|timeout|wait' | tail -n 25 | sed 's/^/    /'; } || info "(no error-looking lines)"

log "Matching known causes"
hit=0
m() { # pattern  cause  fix
  if grep -qiE "$1" "$ALL"; then hit=1; printf '\n    CAUSE  %s\n    FIX    %s\n' "$2" "$3"; fi
}
m 'must be a base https origin|ENOTFOUND|getaddrinfo' \
  'OpenSearch URL wrong (no https://, or not resolvable from the cluster)' \
  "set search.opensearch.url to https://<vpc endpoint> in VALUES, then 03-install.sh"
m 'ETIMEDOUT|ECONNREFUSED|connect timeout|socket hang up' \
  'Network: indexer pods cannot reach OpenSearch :443 (or RDS :5432)' \
  'security group on the domain/RDS must allow 443/5432 from the node/pod SG; recheck with 01-preflight search section'
m 'security_exception|no permissions for|403|Forbidden' \
  'OpenSearch FGAC: indexer role not mapped, or missing indices:data/read/mget' \
  'bash 02-opensearch-roles.sh (needs their OpenSearch admin login), then k rollout restart the indexer'
m 'Unable to locate credentials|CredentialsProviderError|Could not load credentials|AccessDenied|not authorized to perform|ExpiredToken' \
  "AWS credentials: no/wrong Pod Identity association for ServiceAccount $SA" \
  "set POD_IDENTITY_ROLES=\"$SA=<indexer role arn>\" in env.sh and rerun 03-install.sh (it creates it and restarts)"
m 'malformed-url-or-json|hoopdb_url|consumer secret is not JSON|secret is not JSON' \
  'search-indexer-runtime Secret is a bare URL (hand-written shape); it must be {"hoopdb_url":"..."} JSON' \
  '03-install.sh rewrites it (do NOT reapply the old secret YAML files)'
m 'password authentication failed|role .* does not exist|not a correctly scoped|refusing.*postgres|AR_DB_LOGIN' \
  'Database login wrong (master postgres in the URL, or logins never created)' \
  '03-install.sh (creates dedicated logins and writes every URL)'
m 'relation .* does not exist|bootstrap.*(missing|timed out|not ready)|waiting for search bootstrap|USAGE|permission denied for schema' \
  'Search bootstrap never completed (tables/grants missing): the indexer is waiting on it' \
  'read the bootstrap Job section above; 03-install.sh reruns the bootstrap Job after migrations'
m 'self.signed|certificate|unable to get local issuer|SSL' \
  'TLS to RDS: rds-ca missing or wrong CA pin' \
  '03-install.sh (chart-managed CA in 2026.11.24); remove any hand-made rds-ca ConfigMap only if it says so'
m 'OOMKilled' 'Out of memory' 'raise sessions-pipeline.searchIndexer resources.limits.memory in VALUES'
m 'ImagePullBackOff|ErrImagePull|manifest unknown' 'Image pull (ghcr.io blocked or digest wrong)' \
  'check egress/proxy to ghcr.io; 03-install.sh re-pins digests to the release'
(( hit )) || info "No known signature matched. Send $ALL to the team; also run: python3 vendor/scripts/support/diagnose-install.py --only search"

log "Pod Identity for $SA"
if command -v aws >/dev/null; then
  aws eks list-pod-identity-associations --region "$AWS_REGION" --cluster-name "$EKS_CLUSTER" --namespace "$NAMESPACE" \
    --service-account "$SA" --query 'associations[].associationArn' --output text 2>/dev/null | grep -q 'arn:' \
    && ok "association exists for $SA" || bad "NO Pod Identity association for $SA"
fi
info "full log bundle: $ALL"
finish
