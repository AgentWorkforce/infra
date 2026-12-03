#!/usr/bin/env bash
# autoenv.sh: write env.sh from what the cluster and AWS already know, so
# nobody fills it in by hand. Read-only against the cluster and AWS.
#
#   bash autoenv.sh <app domain, e.g. agent-relay.example.com>
#
# Asks only for the first admin's email (and the RDS instance if there is more
# than one PostgreSQL 16+). Okta values stay for 06-okta.sh. Review what it
# prints, then: bash go.sh
set -uo pipefail
cd "$(dirname "$0")"
[[ -f env.example.sh ]] || { echo "run this from scripts/selfhost/recipes/eks-rds-okta"; exit 1; }
DOMAIN="${1:-}"; [[ -n "$DOMAIN" ]] || read -r -p "App domain (e.g. agent-relay.example.com): " DOMAIN
DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"
NS="${NAMESPACE:-agent-relay}"; REL="${RELEASE:-agent-relay}"
if [[ -f env.sh ]]; then cp env.sh "env.sh.bak.$(date +%s)"; echo "Kept the old env.sh as a .bak copy."; fi

CTX="$(kubectl config current-context 2>/dev/null)" || { echo "no kubectl context: connect to the cluster first (VPN, aws eks update-kubeconfig)"; exit 1; }
SRV="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
REGION="$(sed -nE 's#.*\.([a-z]{2}(-gov)?-[a-z]+-[0-9])\.eks\.amazonaws\.com.*#\1#p' <<<"$SRV")"
REGION="${REGION:-${AWS_REGION:-us-west-2}}"
CLUSTER="$(kubectl config view --minify -o jsonpath='{.contexts[0].context.cluster}')"; CLUSTER="${CLUSTER##*/}"
ACCT="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)"
[[ "$ACCT" =~ ^[0-9]{12}$ ]] || { echo "aws CLI not signed in for this account (aws sts get-caller-identity failed)"; exit 1; }

# RDS: the PostgreSQL 16+ instance; asks when there is not exactly one.
RDS="$(aws rds describe-db-instances --region "$REGION" \
  --query 'DBInstances[?Engine==`postgres`].[EngineVersion,Endpoint.Address,MasterUsername]' --output text 2>/dev/null)"
PICK="$(awk '$1 ~ /^(1[6-9]|[2-9][0-9])\./' <<<"$RDS")"
if [[ -n "$PICK" && "$(grep -c . <<<"$PICK")" == 1 ]]; then read -r RDS_VER RDS_HOST RDS_USER <<<"$PICK"
else
  echo "PostgreSQL instances in $REGION (version, endpoint, master user):"; echo "${RDS:-  (none readable)}"
  read -r -p "RDS endpoint to use (PostgreSQL 16+): " RDS_HOST; read -r -p "Master username [postgres]: " RDS_USER; RDS_VER="?"
fi
RDS_USER="${RDS_USER:-postgres}"

# Values: an existing file, else the live release's values (mode 600).
umask 077; mkdir -p "$HOME/agent-relay"
VALUES="${VALUES_FILE:-}"
if [[ -z "$VALUES" ]]; then
  for f in "$HOME"/agent-relay/values-poc.yaml "$HOME"/agent-relay/values.yaml; do [[ -s "$f" ]] && { VALUES="$f"; break; }; done
fi
if [[ -z "$VALUES" ]]; then
  VALUES="$HOME/agent-relay/values-current.yaml"
  helm -n "$NS" get values "$REL" -o yaml > "$VALUES" 2>/dev/null && [[ -s "$VALUES" ]] \
    || { rm -f "$VALUES"; echo "No values file found and no '$REL' release to read: put yours at ~/agent-relay/values.yaml (or set VALUES_FILE) and rerun."; exit 1; }
fi

PARENT="${DOMAIN#*.}"
CERT="$(aws acm list-certificates --region "$REGION" --query "CertificateSummaryList[?DomainName=='$DOMAIN' || DomainName=='*.$DOMAIN' || DomainName=='*.$PARENT'].CertificateArn | [0]" --output text 2>/dev/null)"
[[ "$CERT" == arn:* ]] || CERT='<ACM cert ARN covering DOMAIN, api., cast., history.>'
OSD="$(aws opensearch list-domain-names --region "$REGION" --query 'DomainNames[].DomainName' --output text 2>/dev/null)"
[[ -n "$OSD" && "$OSD" != *[[:space:]]* ]] || OSD='<OpenSearch domain name>'
role() { local n; for n in "$@"; do aws iam get-role --role-name "$n" >/dev/null 2>&1 && { echo "arn:aws:iam::$ACCT:role/$n"; return; }; done; echo "arn:aws:iam::$ACCT:role/$1"; }
IDX="$(role agent-relay-search-indexer agent-relay-session-indexer)"
RDR="$(role agent-relay-session-read agent-relay-search-reader agent-relay-session-reader)"

read -r -p "First admin email: " ADMIN
ALLOWED="${ADMIN##*@}"

esc() { printf '%s' "$1" | sed -e 's/[#&\\]/\\&/g' -e "s/'/'\\\\''/g"; }
sed -e "s#^export KUBE_CONTEXT=.*#export KUBE_CONTEXT='$(esc "$CTX")'#" \
    -e "s#^export EKS_CLUSTER=.*#export EKS_CLUSTER='$(esc "$CLUSTER")'#" \
    -e "s#^export AWS_REGION=.*#export AWS_REGION='$REGION'#" \
    -e "s#^export VALUES=.*#export VALUES='$(esc "$VALUES")'#" \
    -e "s#^export ADMIN_EMAIL=.*#export ADMIN_EMAIL='$(esc "$ADMIN")'#" \
    -e "s#^export RDS_HOST=.*#export RDS_HOST='$(esc "$RDS_HOST")'#" \
    -e "s#^export RDS_ADMIN_USER=.*#export RDS_ADMIN_USER='$(esc "$RDS_USER")'#" \
    -e "s#^export OPENSEARCH_DOMAIN=.*#export OPENSEARCH_DOMAIN='$(esc "$OSD")'#" \
    -e "s#^export INDEXER_ROLE_ARN=.*#export INDEXER_ROLE_ARN='$IDX'#" \
    -e "s#^export READER_ROLE_ARN=.*#export READER_ROLE_ARN='$RDR'#" \
    -e "s#^export DOMAIN=.*#export DOMAIN='$(esc "$DOMAIN")'#" \
    -e "s#^export CERT_ARN=.*#export CERT_ARN='$(esc "$CERT")'#" \
    -e "s#^export ALLOWED_DOMAIN=.*#export ALLOWED_DOMAIN='$(esc "$ALLOWED")'#" \
    env.example.sh > env.sh
chmod 600 env.sh

echo; echo "Wrote env.sh (PostgreSQL $RDS_VER at $RDS_HOST):"
grep -E '^export (KUBE_CONTEXT|EKS_CLUSTER|AWS_REGION|VALUES|ADMIN_EMAIL|RDS_HOST|RDS_ADMIN_USER|OPENSEARCH_DOMAIN|INDEXER_ROLE_ARN|READER_ROLE_ARN|DOMAIN|CERT_ARN|ALLOWED_DOMAIN)=' env.sh | sed 's/^export /  /'
left="$(grep -nE "^export [A-Z_]+='[^']*<" env.sh | grep -v OKTA_ || true)"
[[ -z "$left" ]] || { echo; echo "Still to fill in env.sh:"; sed 's/^/  /' <<<"$left"; }
echo; echo "Okta values are filled at step 06. Next: bash go.sh"
