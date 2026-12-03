#!/usr/bin/env bash
# fix.sh: clear the usual 01-preflight FAILs, then install. Run from this
# folder, after env.sh exists (autoenv.sh writes it):
#
#   bash fix.sh
#
# 1. python3 >= 3.10 for this shell (uses one already installed, else Homebrew)
# 2. INDEXER_ROLE_ARN / READER_ROLE_ARN in env.sh from the Pod Identity links
# 3. CERT_ARN in env.sh from an ISSUED ACM certificate covering the site
# 4. the EKS Pod Identity agent add-on (asks before installing it)
# 5. 02-opensearch-roles.sh (if fine-grained access is on), 03-install.sh,
#    05-ingress.sh (if CERT_ARN is set), 07-verify.sh --no-edge
# Every change to the cluster or AWS asks first. Safe to rerun.
set -uo pipefail
KIT="$(cd "$(dirname "$0")" && pwd)"; cd "$KIT" || exit 1
[[ -f env.sh ]] || { echo "No env.sh: run bash autoenv.sh <domain> first."; exit 1; }
say()  { printf '\n\033[1m=== %s\033[0m\n' "$*"; }
ok()   { echo "  OK    $*"; }
warn() { echo "  TODO  $*"; }
yes_() { local a; read -r -p "  $1 Type yes: " a; [[ "$a" == yes ]]; }
setenv() { # KEY VALUE: replace the export line in env.sh (backup kept once per run)
  [[ -f "env.sh.bak.fix.$$" ]] || cp env.sh "env.sh.bak.fix.$$"
  local v; v="$(printf '%s' "$2" | sed -e 's/[#&\\]/\\&/g')"
  sed -i.tmp -e "s#^export $1=.*#export $1='$v'#" env.sh && rm -f env.sh.tmp
}
# shellcheck disable=SC1091
source ./env.sh
REGION="${AWS_REGION:-us-west-2}"; NS="${NAMESPACE:-agent-relay}"; REL="${RELEASE:-agent-relay}"

# 1 python ------------------------------------------------------------------
say "1. Python 3.10+"
pyok() { "$1" -c 'import sys; sys.exit(0 if sys.version_info >= (3,10) else 1)' 2>/dev/null; }
PY=""
for c in python3 python3.13 python3.12 python3.11 python3.10 \
         /opt/homebrew/bin/python3 /usr/local/bin/python3 \
         /Library/Frameworks/Python.framework/Versions/3.1[0-9]/bin/python3; do
  p="$(command -v "$c" 2>/dev/null || true)"; [[ -n "$p" ]] && pyok "$p" && { PY="$p"; break; }
done
if [[ -z "$PY" ]] && command -v brew >/dev/null; then
  echo "  python3 is $(python3 -V 2>&1); installing python@3.12 with Homebrew (no admin rights needed)"
  brew install python@3.12 >/dev/null && PY="$(brew --prefix python@3.12)/libexec/bin/python3"
fi
if [[ -z "$PY" ]] || ! pyok "$PY"; then
  echo "  Need Python 3.10+. Install it from https://www.python.org/downloads/macos/ (or Homebrew), open a new terminal, rerun bash fix.sh."; exit 1
fi
SHIM="$KIT/.py-bin"; mkdir -p "$SHIM"; ln -sf "$PY" "$SHIM/python3"; export PATH="$SHIM:$PATH"
ok "python3 -> $PY ($(python3 -V 2>&1)), used by every step below"

# 2 IAM roles from the Pod Identity links -----------------------------------
say "2. Search IAM roles"
assoc_role() { # serviceaccount -> role ARN of its Pod Identity association, or empty
  local id; id="$(aws eks list-pod-identity-associations --cluster-name "$EKS_CLUSTER" --region "$REGION" \
    --namespace "$NS" --service-account "$1" --query 'associations[0].associationId' --output text 2>/dev/null)"
  [[ -n "$id" && "$id" != None ]] || return 0
  aws eks describe-pod-identity-association --cluster-name "$EKS_CLUSTER" --region "$REGION" \
    --association-id "$id" --query 'association.roleArn' --output text 2>/dev/null
}
for pair in "INDEXER_ROLE_ARN:$REL-search-indexer" "READER_ROLE_ARN:$REL-session-read"; do
  key="${pair%%:*}"; sa="${pair#*:}"; cur="${!key:-}"
  if [[ -n "$cur" && "$cur" != *"<"* ]] && aws iam get-role --role-name "${cur##*/}" >/dev/null 2>&1; then ok "$key $cur exists"; continue; fi
  arn="$(assoc_role "$sa")"
  if [[ "$arn" == arn:* ]]; then setenv "$key" "$arn"; ok "$key set to $arn (the role linked to $sa)"
  else warn "$key: $cur not found and $sa has no Pod Identity link; set it in env.sh"; fi
done

# 3 certificate --------------------------------------------------------------
say "3. Certificate"
covers() { # SANs(lines) host
  grep -qxF "$2" <<<"$1" || grep -qxF "*.${2#*.}" <<<"$1"; }
if [[ -n "${CERT_ARN:-}" && "$CERT_ARN" != *"<"* ]]; then ok "CERT_ARN already set"
else
  found=""
  for arn in $(aws acm list-certificates --region "$REGION" --certificate-statuses ISSUED \
                 --query 'CertificateSummaryList[].CertificateArn' --output text 2>/dev/null); do
    sans="$(aws acm describe-certificate --region "$REGION" --certificate-arn "$arn" \
              --query 'Certificate.SubjectAlternativeNames' --output text 2>/dev/null | tr '\t' '\n')"
    all=1; for h in "$DOMAIN" "api.$DOMAIN" "cast.$DOMAIN" "history.$DOMAIN"; do covers "$sans" "$h" || all=0; done
    (( all )) && { found="$arn"; break; }
  done
  if [[ -n "$found" ]]; then setenv CERT_ARN "$found"; ok "CERT_ARN set to $found"
  else warn "no ISSUED certificate in $REGION covers $DOMAIN, api., cast. and history.: 05-ingress will be skipped; request one in ACM, then rerun"; fi
fi

# 4 Pod Identity agent -------------------------------------------------------
say "4. EKS Pod Identity agent"
st="$(aws eks describe-addon --cluster-name "$EKS_CLUSTER" --region "$REGION" --addon-name eks-pod-identity-agent \
       --query addon.status --output text 2>/dev/null || true)"
auto="$(aws eks describe-cluster --name "$EKS_CLUSTER" --region "$REGION" --query 'cluster.computeConfig.enabled' --output text 2>/dev/null || true)"
ds="$(kubectl --context "$KUBE_CONTEXT" -n kube-system get ds -o name 2>/dev/null | grep -i pod-identity || true)"
if [[ "$st" == ACTIVE || "$auto" == True || -n "$ds" ]]; then ok "present (${st:-${ds:-Auto Mode}})"
else
  echo "  Not installed: without it no Agent Relay pod gets AWS credentials (S3, OpenSearch)."
  if yes_ "Install the eks-pod-identity-agent add-on on $EKS_CLUSTER now (your AWS admin's call)?"; then
    aws eks create-addon --cluster-name "$EKS_CLUSTER" --region "$REGION" --addon-name eks-pod-identity-agent >/dev/null \
      || { echo "  create-addon failed: your AWS admin must install it (EKS console > Add-ons > Pod Identity Agent)"; exit 1; }
    for _ in $(seq 1 40); do
      st="$(aws eks describe-addon --cluster-name "$EKS_CLUSTER" --region "$REGION" --addon-name eks-pod-identity-agent --query addon.status --output text 2>/dev/null)"
      [[ "$st" == ACTIVE ]] && break; sleep 10; done
    [[ "$st" == ACTIVE ]] && ok "add-on ACTIVE" || { echo "  add-on is $st after ~7 min; check it in the EKS console, then rerun"; exit 1; }
  else echo "  Stopped: install the Pod Identity agent, then rerun bash fix.sh."; exit 1; fi
fi

# 5 install ------------------------------------------------------------------
# shellcheck disable=SC1091
source ./env.sh
say "5. OpenSearch roles, install, ingress, verify"
fgac="$(aws opensearch describe-domain --region "$REGION" --domain-name "$OPENSEARCH_DOMAIN" \
         --query 'DomainStatus.AdvancedSecurityOptions.[Enabled,InternalUserDatabaseEnabled]' --output text 2>/dev/null || true)"
if [[ "$fgac" == True* ]]; then
  auth=sigv4; [[ "$fgac" == *True*True* ]] && auth=basic
  echo "  Fine-grained access is on (sign-in: $auth). Your OpenSearch admin signs in next."
  if yes_ "Run 02-opensearch-roles.sh (adds our two roles and mappings, keeps existing ones)?"; then
    a="$(read -r -p "  Sign in as the internal admin user (basic) or with this AWS login (sigv4)? [$auth]: " x; echo "${x:-$auth}")"
    OS_AUTH="$a" bash 02-opensearch-roles.sh || { echo "  02 failed (see above). Fix the sign-in and rerun bash fix.sh."; exit 1; }
  fi
else ok "fine-grained access off or unreadable: skipping 02"; fi

echo
echo "  03 installs release ${RELEASE_VERSION:-} against RDS_HOST=$RDS_HOST: it creates the per-service logins,"
echo "  rewrites every Secret's database URL (this fixes 'Invalid URL'), then runs helm upgrade. 10-15 min."
RESET=()
if [[ "${1:-}" == --reset-databases ]]; then RESET=(--reset-databases); echo "  With --reset-databases: drops and recreates relaycontrol, relaycast and hoopdb, EMPTY."; fi
yes_ "Run 03-install.sh ${RESET[*]:-} now (it asks for the RDS master password)?" || { echo "  Stopped before 03; nothing installed."; exit 0; }
bash 03-install.sh ${RESET[@]+"${RESET[@]}"}; rc=$?
if (( rc != 0 )); then
  echo; echo "  03 exited $rc. Fine if its table shows only UNKNOWN for the IAM simulator and S3 (no sessions yet)."
  echo "  If it refused because of tables owned by the master and nothing is stored: bash fix.sh --reset-databases"
  yes_ "Does the table show no FAIL rows (continue to ingress)?" || exit 1
fi

source ./env.sh
if [[ -n "${CERT_ARN:-}" && "$CERT_ARN" != *"<"* ]]; then
  bash 05-ingress.sh || { echo "  05 failed (see above)."; exit 1; }
  echo; echo ">>> Give the 4 DNS records above to the DNS admin now."
else warn "CERT_ARN not set: skipped 05-ingress. Set it in env.sh, then bash 05-ingress.sh"; fi
bash 07-verify.sh --no-edge || { echo "  07 found problems (see above)."; exit 1; }

say "Done"
cat <<EOF
  python3 for later steps in a new terminal: export PATH="$SHIM:\$PATH"
  Next:
    1. When DNS resolves:  bash 07-verify.sh
    2. First admin:        the setup key 03 printed, https://$DOMAIN/login > First-time setup
    3. Okta:               OKTA_MODE=console bash 06-okta.sh, then bash 07-verify.sh --final
EOF
