#!/usr/bin/env bash
# autoenv.sh: write env.sh from what the cluster and AWS already know, so
# nobody fills it in by hand. Read-only against the cluster and AWS.
#
#   bash autoenv.sh <app domain, e.g. agent-relay.example.com>
#
# Asks for the first admin's email, and only when discovery is ambiguous: the
# RDS endpoint and master user (not exactly one PostgreSQL 16+ instance) and
# the OpenSearch domain (more than one). Okta values stay for 06-okta.sh.
# NAMESPACE / RELEASE pick a non-default install; both go into env.sh.
# Review what it prints, then: bash go.sh
set -uo pipefail
cd "$(dirname "$0")" || exit 1
[[ -f env.example.sh ]] || { echo "run this from scripts/selfhost/recipes/eks-rds-okta"; exit 1; }
DOMAIN="${1:-}"; [[ -n "$DOMAIN" ]] || read -r -p "App domain (e.g. agent-relay.example.com): " DOMAIN
DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"
[[ -n "$DOMAIN" ]] || { echo "the app domain is required"; exit 1; }
NS="${NAMESPACE:-agent-relay}"; REL="${RELEASE:-agent-relay}"

CTX="$(kubectl config current-context 2>/dev/null)" && [[ -n "$CTX" ]] \
  || { echo "no kubectl context: connect to the cluster first (VPN, aws eks update-kubeconfig)"; exit 1; }
SRV="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)" || SRV=""
CLUSTER="$(kubectl config view --minify -o jsonpath='{.contexts[0].context.cluster}' 2>/dev/null)" || CLUSTER=""
CLUSTER="${CLUSTER##*/}"
[[ -n "$SRV" && -n "$CLUSTER" ]] \
  || { echo "kubectl context '$CTX' has no cluster or server: fix the kubeconfig (aws eks update-kubeconfig) and rerun"; exit 1; }
REGION="$(sed -nE 's#.*\.([a-z]{2}(-gov)?-[a-z]+-[0-9])\.eks\.amazonaws\.com.*#\1#p' <<<"$SRV")"
REGION="${REGION:-${AWS_REGION:-us-west-2}}"
ACCT="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)"
[[ "$ACCT" =~ ^[0-9]{12}$ ]] || { echo "aws CLI not signed in for this account (aws sts get-caller-identity failed)"; exit 1; }

# RDS: the PostgreSQL 16+ instance or Aurora cluster; asks when there is not exactly one.
RDS="$(aws rds describe-db-instances --region "$REGION" \
  --query 'DBInstances[?Engine==`postgres`].[EngineVersion,Endpoint.Address,MasterUsername]' --output text 2>/dev/null)"
AUR="$(aws rds describe-db-clusters --region "$REGION" \
  --query 'DBClusters[?Engine==`aurora-postgresql`].[EngineVersion,Endpoint,MasterUsername]' --output text 2>/dev/null)"
ALLDB="$(printf '%s\n%s\n' "$RDS" "$AUR" | grep . || true)"
PICK="$(awk '$1 ~ /^(1[6-9]|[2-9][0-9])\./' <<<"$ALLDB")"
if [[ -n "$PICK" && "$(grep -c . <<<"$PICK")" == 1 ]]; then read -r RDS_VER RDS_HOST RDS_USER <<<"$PICK"
else
  echo "PostgreSQL instances and Aurora clusters in $REGION (version, endpoint, master user):"; echo "${ALLDB:-  (none readable)}"
  RDS_HOST=""; while [[ -z "$RDS_HOST" ]]; do
    read -r -p "RDS endpoint to use (PostgreSQL 16+): " RDS_HOST || { echo; echo "RDS endpoint is required"; exit 1; }
  done
  read -r -p "Master username [postgres]: " RDS_USER || RDS_USER=""; RDS_VER="?"
fi
RDS_USER="${RDS_USER:-postgres}"

# Values: an existing file, else the live release's values (mode 600), saved
# per install (cluster, namespace, release). An earlier export for the same
# install is reused (it may hold your edits); AUTOENV_REFRESH_VALUES=1 fetches
# it again. A fetch goes to a temp file and replaces nothing on failure.
umask 077; mkdir -p "$HOME/agent-relay"
VALUES="${VALUES_FILE:-}"
if [[ -z "$VALUES" ]]; then
  for f in "$HOME"/agent-relay/values-poc.yaml "$HOME"/agent-relay/values.yaml; do [[ -s "$f" ]] && { VALUES="$f"; break; }; done
fi
# Helm's export writes every image map as a block with `digest` before
# `repository`, but configure-rds.sh reads them in its own order:
# - its release-pin update looks for each digest on or after the line with
#   the image's `repository:`, so every map gets `repository` moved directly
#   above its `digest` (otherwise an upgrade leaves the workloads on old images);
# - it reads services-image as one flow-style line (repository before digest),
#   so that map is folded back to one line.
normalize_image_maps() {
  python3 - "$1" <<'PY'
import re, sys
p = sys.argv[1]
lines = open(p).read().split('\n')
ind = lambda s: len(s) - len(s.lstrip())
# 1. In each block map, put a `repository:` sibling right above its `digest:`.
i = 0
while i < len(lines):
    d = re.match(r'^(\s*)digest:\s*\S', lines[i])
    if d:
        n, j = len(d.group(1)), i + 1
        while j < len(lines) and (not lines[j].strip() or ind(lines[j]) >= n):
            if ind(lines[j]) == n and re.match(r'^\s*repository:\s*\S', lines[j]):
                lines.insert(i, lines.pop(j)); i += 1
                break
            j += 1
    i += 1
# 2. Fold the services-image map to one flow-style line.
out, i = [], 0
while i < len(lines):
    m = re.match(r'^(\s*)services-image:\s*$', lines[i])
    if m:
        ind, kv, j = len(m.group(1)), {}, i + 1
        while j < len(lines) and lines[j].strip() and len(lines[j]) - len(lines[j].lstrip()) > ind:
            k = re.match(r'^\s*(repository|digest):\s*"?([^"\s]+)"?\s*$', lines[j])
            if k: kv[k.group(1)] = k.group(2)
            j += 1
        if 'repository' in kv and 'digest' in kv:
            out.append('%sservices-image: { repository: %s, digest: "%s" }' % (m.group(1), kv['repository'], kv['digest']))
            i = j
            continue
    out.append(lines[i]); i += 1
open(p, 'w').write('\n'.join(out))
PY
}
services_image_ok() { grep -qE 'services-image:.*repository: *[^ ,}]+.*digest: *"?sha256:[0-9a-f]{64}' "$1"; }
if [[ -z "$VALUES" ]]; then
  # '+' joins the three: no EKS cluster, namespace or release name contains it.
  VALUES="$HOME/agent-relay/values-current-$(printf '%s+%s+%s' "$CLUSTER" "$NS" "$REL" | tr -c 'A-Za-z0-9._+-' '_').yaml"
  if [[ -s "$VALUES" && "${AUTOENV_REFRESH_VALUES:-0}" != 1 ]]; then
    echo "Reusing $VALUES (an earlier export; AUTOENV_REFRESH_VALUES=1 fetches it again)."
  else
    tmp="$(mktemp "$HOME/agent-relay/.values-current.XXXXXX")" || { echo "could not create a temp file in ~/agent-relay"; exit 1; }
    if ! helm --kube-context "$CTX" -n "$NS" get values "$REL" -o yaml > "$tmp" 2>/dev/null || [[ ! -s "$tmp" ]]; then
      rm -f "$tmp"
      echo "No values file found and no '$REL' release in '$NS' to read: put yours at ~/agent-relay/values.yaml (or set VALUES_FILE) and rerun."; exit 1
    fi
    normalize_image_maps "$tmp" || { rm -f "$tmp"; echo "could not rewrite the exported values"; exit 1; }
    if ! services_image_ok "$tmp"; then
      rm -f "$tmp"
      echo "The '$REL' release's values have no services-image repository and digest that the installer can read."
      echo "Put your values file at ~/agent-relay/values.yaml (or set VALUES_FILE) and rerun."; exit 1
    fi
    mv -f "$tmp" "$VALUES" || { rm -f "$tmp"; echo "could not write $VALUES"; exit 1; }
  fi
fi

# Certificate: ISSUED, and its names cover DOMAIN, api., cast. and history.
# (a wildcard covers one level only).
covers() { local h="$1" names="$2"; grep -qxF "$h" <<<"$names" || grep -qxF "*.${h#*.}" <<<"$names"; }
CERT=""
for arn in $(aws acm list-certificates --region "$REGION" --certificate-statuses ISSUED \
               --query 'CertificateSummaryList[].CertificateArn' --output text 2>/dev/null); do
  [[ "$arn" == arn:* ]] || continue
  names="$(aws acm describe-certificate --region "$REGION" --certificate-arn "$arn" \
             --query 'Certificate.[DomainName, SubjectAlternativeNames[]]' --output text 2>/dev/null | tr '\t' '\n')"
  ok=1; for h in "$DOMAIN" "api.$DOMAIN" "cast.$DOMAIN" "history.$DOMAIN"; do covers "$h" "$names" || { ok=0; break; }; done
  (( ok )) && { CERT="$arn"; break; }
done
[[ -n "$CERT" ]] || CERT='<ACM cert ARN covering DOMAIN, api., cast., history.>'

# OpenSearch: the only domain, else ask.
OSD="$(aws opensearch list-domain-names --region "$REGION" --query 'DomainNames[].DomainName' --output text 2>/dev/null | tr '\t' '\n' | grep . || true)"
if [[ -n "$OSD" && "$(grep -c . <<<"$OSD")" == 1 ]]; then :
elif [[ -n "$OSD" ]]; then
  echo "OpenSearch domains in $REGION:"; sed 's/^/  /' <<<"$OSD"
  read -r -p "OpenSearch domain to use (empty: fill it in later): " OSD || OSD=""
fi
[[ -n "$OSD" ]] || OSD='<OpenSearch domain name>'

# Roles: the role linked to the ServiceAccount (Pod Identity), else an existing
# role by name; the ARN exactly as IAM shows it. Nothing found: a placeholder.
ASSOC="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER" --region "$REGION" --namespace "$NS" \
           --query 'associations[].[serviceAccount,associationId]' --output text 2>/dev/null || true)"
role() { # ServiceAccount, then candidate role names
  local sa="$1" id a n; shift
  id="$(awk -v s="$sa" '$1==s {print $2; exit}' <<<"$ASSOC")"
  if [[ -n "$id" ]]; then
    a="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER" --region "$REGION" --association-id "$id" \
           --query 'association.roleArn' --output text 2>/dev/null)" && [[ "$a" == arn:* ]] && { echo "$a"; return; }
  fi
  for n in "$@"; do
    a="$(aws iam get-role --role-name "$n" --query Role.Arn --output text 2>/dev/null)" && [[ "$a" == arn:* ]] && { echo "$a"; return; }
  done
  echo "<IAM role ARN for $sa>"
}
IDX="$(role "$REL-search-indexer" "$REL-search-indexer" "$REL-session-indexer")"
RDR="$(role "$REL-session-read" "$REL-session-read" "$REL-search-reader" "$REL-session-reader")"

read -r -p "First admin email: " ADMIN || ADMIN=""
[[ "$ADMIN" == *@*.* ]] || { echo "a real admin email is required"; exit 1; }
ALLOWED="${ADMIN##*@}"

# Write: each line of env.example.sh, with the discovered exports replaced.
# Every other setting already in env.sh (RELEASE_VERSION / CHART_VERSION after
# 09-upgrade, Okta, Pod Identity, ...) is kept as it is: a rerun must never
# roll a release back to the template's versions.
# Values are single-quoted in bash, never passed through a sed replacement.
q() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
val() {
  case "$1" in
    KUBE_CONTEXT) q "$CTX";; EKS_CLUSTER) q "$CLUSTER";; AWS_REGION) q "$REGION";;
    NAMESPACE) q "$NS";; RELEASE) q "$REL";; VALUES) q "$VALUES";; ADMIN_EMAIL) q "$ADMIN";;
    RDS_HOST) q "$RDS_HOST";; RDS_ADMIN_USER) q "$RDS_USER";; OPENSEARCH_DOMAIN) q "$OSD";;
    INDEXER_ROLE_ARN) q "$IDX";; READER_ROLE_ARN) q "$RDR";; DOMAIN) q "$DOMAIN";;
    CERT_ARN) q "$CERT";; ALLOWED_DOMAIN) q "$ALLOWED";; *) return 1;;
  esac
}
NEW="$(mktemp env.sh.new.XXXXXX)" || { echo "could not create a temp file here"; exit 1; }
trap 'rm -f "$NEW"' EXIT
while IFS= read -r line || [[ -n "$line" ]]; do
  if [[ "$line" =~ ^export\ ([A-Z_]+)= ]]; then
    key="${BASH_REMATCH[1]}"
    if v="$(val "$key")"; then printf 'export %s=%s\n' "$key" "$v"; continue; fi
    if [[ -f env.sh ]] && old="$(grep -m1 "^export $key=" env.sh)"; then printf '%s\n' "$old"; continue; fi
  fi
  printf '%s\n' "$line"
done < env.example.sh > "$NEW" || { echo "could not write env.sh"; exit 1; }
{ chmod 600 "$NEW" && bash -n "$NEW"; } || { echo "the generated env.sh does not parse; nothing changed"; exit 1; }
if [[ -f env.sh ]]; then
  bak="env.sh.bak.$(date +%Y%m%d-%H%M%S).$$"
  cp -p env.sh "$bak" || { echo "could not back up env.sh; nothing changed"; exit 1; }
  echo "Kept the old env.sh as $bak."
fi
mv -f "$NEW" env.sh || { echo "could not write env.sh"; exit 1; }
trap - EXIT

echo; echo "Wrote env.sh (PostgreSQL $RDS_VER at $RDS_HOST):"
grep -E '^export (KUBE_CONTEXT|EKS_CLUSTER|AWS_REGION|NAMESPACE|RELEASE|VALUES|ADMIN_EMAIL|RDS_HOST|RDS_ADMIN_USER|OPENSEARCH_DOMAIN|INDEXER_ROLE_ARN|READER_ROLE_ARN|DOMAIN|CERT_ARN|ALLOWED_DOMAIN)=' env.sh | sed 's/^export /  /'
left="$(grep -nE "^export [A-Z_]+='[^']*<" env.sh | grep -v OKTA_ || true)"
[[ -z "$left" ]] || { echo; echo "Still to fill in env.sh:"; sed 's/^/  /' <<<"$left"; }
echo; echo "Okta values are filled at step 06. Next: bash go.sh"
