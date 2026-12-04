#!/usr/bin/env bash
#
# Creates or updates the two OpenSearch fine-grained access control (FGAC)
# roles the search indexer and the session read API sign in to, adds their IAM
# role ARNs to the role mappings, then reads everything back and fails unless
# both roles and both mappings are right.
#
#   INDEXER_ROLE_ARN=arn:aws:iam::<acct>:role/<path>/<indexer> \
#   READER_ROLE_ARN=arn:aws:iam::<acct>:role/<path>/<reader> \
#   OPENSEARCH_DOMAIN=<domain> AWS_REGION=<region> \
#     scripts/selfhost/opensearch-roles.sh            # apply, then verify
#     scripts/selfhost/opensearch-roles.sh --check    # verify only: read-only, exit 1 if not right
#
# Roles (the bodies the search preflight prints, terraform/modules/aws/search/README.md):
#   relayhistory_indexer  write and index bootstrap on <prefix>-*, with the
#                         cluster permissions cluster_monitor,
#                         indices:data/write/bulk and indices:data/read/mget
#                         (#572: the indexer sends _mget after a _bulk version
#                         conflict; without it that stage fails with 403)
#   relayhistory_reader   read on <prefix>-*
# An existing role keeps every permission it already has; the missing ones are
# added. A reserved, static or hidden role is refused, and so is a role with any
# document- or field-level restricted entry whose patterns overlap the release's.
# Existing roles and mappings change only through additive JSON Patch "add"
# operations, so a concurrent change by someone else is never overwritten;
# missing ones are created with PUT. Each object is re-read just before its
# write and the run stops if it changed. OpenSearch's security API offers no
# conditional write, so a change landing in the instant between that re-read
# and the write (only on a create or an empty list, which are set whole) is not
# detectable: run one copy per domain at a time. Grants beyond what the workload needs
# are kept and shown as a WARN.
#
# Mappings: each ARN is added in both forms, with and without its IAM path
# (STS reports the path-less form; FGAC matches backend roles exactly). Every
# existing backend role, user, host and and_backend_role is kept. Only an
# OpenSearch 404 ("not found") means "no mapping yet"; any other failed or
# malformed read (403, 5xx, a timeout, an empty or non-JSON body) stops the
# script before ANY write, so a transient error can never drop existing grants.
# All four reads happen before the first write.
#
# Who signs in (the domain's FGAC admin):
#   OS_AUTH=sigv4 (default)  the AWS credentials of this shell must be the FGAC
#                            master role (or mapped to all_access/security_manager).
#                            The signing keys go from `aws configure
#                            export-credentials` straight into a private 0600
#                            curl config file: never exported, never in argv.
#   OS_AUTH=basic            the FGAC internal master user OS_ADMIN_USER (default
#                            admin). Password from OS_ADMIN_PASSWORD_FILE, the
#                            output of OS_ADMIN_PASSWORD_CMD, or a hidden prompt.
#
# Where OpenSearch is:
#   OPENSEARCH_ENDPOINT      the domain's VPC endpoint host (vpc-....es.amazonaws.com
#                            or https://...); without it, OPENSEARCH_DOMAIN and
#                            AWS_REGION look it up (es:DescribeDomain).
#   A VPC domain has no public endpoint, so by default a temporary relay pod in
#   the cluster (RELAY_IMAGE, default alpine/socat:1.8.0.3; set a mirrored copy
#   if Docker Hub is blocked) forwards TCP to the domain and a port-forward
#   reaches it. TLS and the SigV4 Host stay the real endpoint (curl
#   --connect-to). The pod runs as non-root under the restricted Pod Security
#   profile in RELAY_NAMESPACE (default "default", since the release namespace
#   may not exist yet) with KUBE_CONTEXT (default: the current context), and is
#   deleted on exit.
#   --direct                 no relay pod: this machine reaches the endpoint
#                            (a runner inside the VPC). OPENSEARCH_URL
#                            (https://host[:port]) overrides the endpoint and
#                            implies --direct.
#                            OPENSEARCH_CA_FILE adds a CA bundle;
#                            OPENSEARCH_INSECURE=true skips TLS verification
#                            (test clusters only).
#
# Other settings: INDEX_PREFIX (default relayhistory; the chart's
# searchIndexer/sessionReadApi .search.opensearch.indexPrefix), INDEXER_ROLE_ARN,
# READER_ROLE_ARN (both required). --indexer-only / --reader-only handle one.
#
# Exit: 0 every check passed; 1 a check failed or a write/read failed; 2 usage.
# Docs: docs/self-hosted-eks.md#opensearch-roles.

set -euo pipefail
umask 077

usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; }

SECRET_MODE=0
CHECK=0; DIRECT=0; DO_INDEXER=1; DO_READER=1
while (($#)); do
  case "$1" in
    --check) CHECK=1 ;;
    --admin-secret)
      # The mounted Secret binds the credentials to their intended domain.
      # Keep raw server responses and credential parsing errors out of pod logs.
      exec 3>&2 >/dev/null 2>&1
      trap 'rc=$?; if ((rc)); then echo "FGAC reconciliation failed; check the admin Secret, connectivity and role configuration before retrying" >&3; fi' EXIT
      SECRET_MODE=1
      dir="${FGAC_SECRET_DIR:-/var/run/fgac}"
      OPENSEARCH_URL="$(cat "$dir/endpoint")"
      [[ "$OPENSEARCH_URL" =~ ^https://(vpc|search)-[a-z0-9-]+\.[a-z0-9-]+\.es\.amazonaws\.com(\.cn)?$ ]] || exit 2
      OS_ADMIN_USER="$(cat "$dir/username")"
      [[ -n "$OS_ADMIN_USER" && "$OS_ADMIN_USER" != *:* && ! "$OS_ADMIN_USER" =~ [[:cntrl:]] ]] || exit 2
      OS_ADMIN_PASSWORD_FILE="$dir/password"
      OS_AUTH=basic
      OPENSEARCH_INSECURE=false
      unset OPENSEARCH_CA_FILE CURL_CA_BUNDLE SSL_CERT_FILE SSL_CERT_DIR
      export NO_PROXY='*' no_proxy='*'
      DIRECT=1
      ;;
    --direct) DIRECT=1 ;;
    --indexer-only) DO_READER=0 ;;
    --reader-only) DO_INDEXER=0 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'unknown option %s (see --help)\n' "$1" >&2; exit 2 ;;
  esac
  shift
done
((DO_INDEXER || DO_READER)) || { echo '--indexer-only and --reader-only exclude each other' >&2; exit 2; }

FAILS=0
log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    PASS  %s\n' "$*"; }
bad()  { printf '    FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
need() { local t; for t in "$@"; do command -v "$t" >/dev/null || die "$t is not installed"; done; }

OS_AUTH="${OS_AUTH:-sigv4}"
[[ "$OS_AUTH" == sigv4 || "$OS_AUTH" == basic ]] || { echo 'OS_AUTH must be sigv4 or basic' >&2; exit 2; }
INDEX_PREFIX="${INDEX_PREFIX:-relayhistory}"
[[ "$INDEX_PREFIX" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || { echo 'INDEX_PREFIX must be a lowercase index name prefix' >&2; exit 2; }
ARN_RE='^arn:aws[a-z-]*:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$'
if ((DO_INDEXER)); then [[ "${INDEXER_ROLE_ARN:-}" =~ $ARN_RE ]] || { echo 'INDEXER_ROLE_ARN must be an IAM role ARN' >&2; exit 2; }; fi
if ((DO_READER)); then [[ "${READER_ROLE_ARN:-}" =~ $ARN_RE ]] || { echo 'READER_ROLE_ARN must be an IAM role ARN' >&2; exit 2; }; fi
need curl jq

# Every private file lives in one 0700 directory the exit trap removes (also
# files made inside $(...), whose own cleanup lists would be lost).
PRIV="$(mktemp -d "${TMPDIR:-/tmp}/opensearch-roles.XXXXXX")"; chmod 700 "$PRIV"
CLEANUPS=()
cleanup() {
  local rc=$? c
  for c in ${CLEANUPS[@]+"${CLEANUPS[@]}"}; do eval "$c" >/dev/null 2>&1 || true; done
  if ((rc && SECRET_MODE)); then
    # os() records only a numeric HTTP code or ERR here, never response text.
    printf 'FGAC reconciliation failed (last HTTP status %s); check admin access, connectivity and role configuration before retrying\n' \
      "$(cat "$PRIV/code" 2>/dev/null || echo unavailable)" >&3
  fi
  rm -rf "$PRIV"
  return $rc
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---- where OpenSearch is ----------------------------------------------------
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
EP="${OPENSEARCH_URL:-${OPENSEARCH_ENDPOINT:-}}"
[[ -z "${OPENSEARCH_URL:-}" ]] || DIRECT=1   # a URL this machine reaches itself
if [[ -z "$EP" ]]; then
  [[ -n "${OPENSEARCH_DOMAIN:-}" && -n "$REGION" ]] ||
    { echo 'set OPENSEARCH_ENDPOINT (the VPC endpoint host), or OPENSEARCH_DOMAIN and AWS_REGION' >&2; exit 2; }
  need aws
  EP="$(aws opensearch describe-domain --region "$REGION" --domain-name "$OPENSEARCH_DOMAIN" \
    --query 'DomainStatus.[Endpoints.vpc, Endpoint]' --output text 2>/dev/null | tr '\t' '\n' | grep -v '^None$' | head -n1 || true)"
  [[ -n "$EP" ]] || die "no endpoint for $OPENSEARCH_DOMAIN (es:DescribeDomain denied? set OPENSEARCH_ENDPOINT=vpc-....es.amazonaws.com)"
fi
EP="${EP#https://}"; EP="${EP%/}"
HOST="${EP%%:*}"; PORT=443
[[ "$EP" == *:* ]] && PORT="${EP##*:}"
[[ "$HOST" =~ ^[A-Za-z0-9.-]+$ && "$PORT" =~ ^[0-9]{1,5}$ ]] || { echo "not an OpenSearch endpoint: $EP" >&2; exit 2; }
if [[ "$OS_AUTH" == sigv4 && -z "$REGION" ]]; then
  # The domain's region is in its endpoint: vpc-<name>-<id>.<region>.es.amazonaws.com
  [[ "$HOST" =~ \.([a-z]{2}(-[a-z]+)+-[0-9])\.es\.amazonaws\.com$ ]] && REGION="${BASH_REMATCH[1]}"
  [[ -n "$REGION" ]] || { echo 'OS_AUTH=sigv4 needs AWS_REGION (the domain region)' >&2; exit 2; }
fi

# ---- credentials: only ever in a private curl config file --------------------
CFG="$PRIV/curl.cfg"; : >"$CFG"; chmod 600 "$CFG"
curl_quote() { local s="${1//\\/\\\\}"; printf '"%s"' "${s//\"/\\\"}"; }
if [[ "$OS_AUTH" == basic ]]; then
  if [[ -n "${OS_ADMIN_PASSWORD_FILE:-}" ]]; then OSPW="$(cat "$OS_ADMIN_PASSWORD_FILE")"
  elif [[ -n "${OS_ADMIN_PASSWORD_CMD:-}" ]]; then OSPW="$(eval "$OS_ADMIN_PASSWORD_CMD")"
  else read -rs -p "    OpenSearch password for ${OS_ADMIN_USER:-admin} (hidden): " OSPW; echo; fi
  [[ -n "$OSPW" ]] || die "empty OpenSearch password"
  [[ ! "$OSPW" =~ [[:cntrl:]] ]] || die "OpenSearch password contains control characters"
  printf 'user = %s\n' "$(curl_quote "${OS_ADMIN_USER:-admin}:$OSPW")" >"$CFG"; unset OSPW
else
  need aws
  # The keys never enter this shell's environment, so later kubectl calls
  # (aws eks get-token) keep the operator's own credential chain.
  aws configure export-credentials --format process 2>/dev/null |
    jq -er '"user = \"\(.AccessKeyId):\(.SecretAccessKey)\"",
            (if .SessionToken then "header = \"x-amz-security-token: \(.SessionToken)\"" else empty end)' \
      >"$CFG" || die "no AWS credentials to sign with (aws configure export-credentials failed)"
fi
TLS=()
[[ -n "${OPENSEARCH_CA_FILE:-}" ]] && TLS+=(--cacert "$OPENSEARCH_CA_FILE")
[[ "${OPENSEARCH_INSECURE:-false}" == true ]] && TLS+=(-k)

# ---- the relay pod (unless --direct) ----------------------------------------
CONNECT=()
if ((DIRECT)); then
  log "OpenSearch $HOST:$PORT directly ($OS_AUTH)"
else
  need kubectl
  RELAY_IMAGE="${RELAY_IMAGE:-alpine/socat:1.8.0.3}"
  RELAY_NAMESPACE="${RELAY_NAMESPACE:-default}"
  LPORT="${OS_RELAY_PORT:-19443}"
  POD="opensearch-roles-relay-$$-$RANDOM"
  KC=(kubectl); [[ -n "${KUBE_CONTEXT:-}" ]] && KC+=(--context "$KUBE_CONTEXT")
  KC+=(-n "$RELAY_NAMESPACE")
  log "OpenSearch $HOST:$PORT through relay pod $RELAY_NAMESPACE/$POD ($OS_AUTH)"
  CLEANUPS+=("$(printf '%q ' "${KC[@]}") delete pod $POD --ignore-not-found --wait=false")
  OVERRIDES="$(jq -cn --arg img "$RELAY_IMAGE" --arg n "$POD" --arg t "TCP:$HOST:$PORT" '{spec:{
    automountServiceAccountToken:false,
    securityContext:{runAsNonRoot:true,runAsUser:65534,runAsGroup:65534,seccompProfile:{type:"RuntimeDefault"}},
    containers:[{name:$n,image:$img,args:["TCP-LISTEN:9443,fork,reuseaddr",$t],
      resources:{requests:{cpu:"10m",memory:"16Mi"},limits:{memory:"64Mi"}},
      securityContext:{allowPrivilegeEscalation:false,readOnlyRootFilesystem:true,capabilities:{drop:["ALL"]}}}]}}')"
  "${KC[@]}" run "$POD" --image="$RELAY_IMAGE" --restart=Never --overrides="$OVERRIDES" >/dev/null ||
    die "could not create the relay pod in $RELAY_NAMESPACE"
  "${KC[@]}" wait --for=condition=Ready "pod/$POD" --timeout="${RELAY_WAIT:-180s}" >/dev/null ||
    die "relay pod did not start (image pull? kubectl -n $RELAY_NAMESPACE describe pod $POD)"
  # Something already listening there would receive the admin credentials.
  ! curl -sk --noproxy '*' -o /dev/null --max-time 2 "https://127.0.0.1:$LPORT/" ||
    die "local port $LPORT is already in use; set OS_RELAY_PORT to a free port"
  "${KC[@]}" port-forward "pod/$POD" "$LPORT:9443" >"$PRIV/pf.log" 2>&1 &
  PF_PID=$!
  CLEANUPS+=("kill $PF_PID")
  pf_up=0
  for _ in $(seq 30); do
    kill -0 "$PF_PID" 2>/dev/null || die "kubectl port-forward exited: $(head -c 300 "$PRIV/pf.log")"
    if curl -sk --noproxy '*' -o /dev/null --max-time 2 "https://127.0.0.1:$LPORT/"; then pf_up=1; break; fi
    sleep 1
  done
  ((pf_up)) || die "the port-forward to $POD never answered on 127.0.0.1:$LPORT: $(head -c 300 "$PRIV/pf.log")"
  # The TCP connection must go to the local port-forward, never to an HTTPS proxy.
  CONNECT=(--noproxy '*' --connect-to "$HOST:$PORT:127.0.0.1:$LPORT")
fi

# os METHOD PATH [JSON]: writes the body to $PRIV/body and the HTTP status (or
# ERR) to $PRIV/code, prints the body; returns nonzero unless 2xx.
os() {
  local auth=() code
  [[ -z "${PF_PID:-}" ]] || kill -0 "$PF_PID" 2>/dev/null || die "kubectl port-forward exited; stopping before another request"
  [[ "$OS_AUTH" == sigv4 ]] && auth=(--aws-sigv4 "aws:amz:$REGION:es")
  : >"$PRIV/body"
  code="$(curl -q -sS -o "$PRIV/body" -w '%{http_code}' --max-time "${OS_TIMEOUT:-30}" \
    ${auth[@]+"${auth[@]}"} -K "$CFG" ${CONNECT[@]+"${CONNECT[@]}"} ${TLS[@]+"${TLS[@]}"} \
    -H 'Content-Type: application/json' -X "$1" "https://$HOST:$PORT$2" ${3:+--data-binary "$3"} 2>"$PRIV/curl.err")" || code=ERR
  [[ "$code" =~ ^[0-9]{3}$ && "$code" != 000 ]] || code=ERR
  printf '%s' "$code" >"$PRIV/code"
  cat "$PRIV/body"
  [[ "$code" == 2* ]]
}
code() { cat "$PRIV/code"; }

# ---- what is wanted ---------------------------------------------------------
PATTERN="$INDEX_PREFIX-*"
IDX_ROLE="$(jq -cn --arg p "$PATTERN" '{cluster_permissions:["cluster_monitor","indices:data/write/bulk","indices:data/read/mget"],
  index_permissions:[{index_patterns:[$p],allowed_actions:["write","create_index","indices:data/write/bulk*","indices:monitor/settings/get",
    "indices:admin/mapping/put","indices:data/read/search*","indices:data/read/scroll*","indices:data/read/mget*",
    "indices:data/write/delete/byquery","indices:admin/refresh*","indices:admin/get"]}]}')"
RD_ROLE="$(jq -cn --arg p "$PATTERN" '{index_permissions:[{index_patterns:[$p],allowed_actions:["read"]}]}')"
# The ARN as given and the path-less form STS reports.
arn_forms() { jq -cn --arg a "$1" '[$a, ($a | sub(":role/.*/(?<n>[^/]+)$"; ":role/\(.n)"))] | if .[0] == .[1] then [.[0]] else . end'; }

# The current object of a role or mapping in $PRIV/cur-<kind>-<name>, or the
# marker $PRIV/absent-<kind>-<name> when OpenSearch's security API says it does
# not exist (404 with its own {"status":"NOT_FOUND"} body). Any other answer
# (another status, an empty or non-JSON body, a proxy's 404, a wrong shape)
# returns 1 so nothing is written. -s: an empty body is zero documents, never a
# pass (jq 1.6 exits 0 on empty input without -s).
read_current() { # kind(roles|rolesmapping) name
  local body c
  body="$(os GET "/_plugins/_security/api/$1/$2" 2>/dev/null)" || true
  c="$(code)"
  rm -f "$PRIV/cur-$1-$2" "$PRIV/absent-$1-$2"
  if [[ "$c" == 404 ]] && jq -se 'length == 1 and (.[0] | type == "object" and .status == "NOT_FOUND")' <<<"$body" >/dev/null 2>&1; then
    : >"$PRIV/absent-$1-$2"
  elif [[ "$c" == 200 ]] && jq -se --arg n "$2" 'length == 1 and (.[0][$n] | type == "object")' <<<"$body" >/dev/null 2>&1; then
    jq -c --arg n "$2" '.[$n]' <<<"$body" >"$PRIV/cur-$1-$2"
  else
    printf '    reading %s %s failed (HTTP %s%s); not changing it\n' "$1" "$2" "$c" \
      "$( [[ "$c" == ERR ]] && printf ': %s' "$(head -c 200 "$PRIV/curl.err" | tr '\n' ' ')" || printf ': %s' "$(head -c 200 <<<"$body" | tr '\n' ' ')")" >&2
    return 1
  fi
}

# An existing role or mapping is changed only with additive JSON Patch "add"
# operations (PATCH applies them to the security config as it is then), so a
# grant someone else adds between this script's read and its write is never
# overwritten, and nothing it already has is resent or dropped. A role or
# mapping that does not exist is created with PUT.
#
# Role: the missing cluster permissions, and for each wanted index entry one
# appended entry with the same patterns and only the actions no unrestricted
# entry for those patterns has yet (OpenSearch grants the union of a role's
# entries). Nothing is addressed by position, so another admin reordering the
# entries meanwhile cannot redirect an action. A role with any document- or
# field-level restricted entry whose patterns are not proven disjoint from the
# pattern is refused: an unrestricted entry would widen access for every other
# principal mapped to the role.
# shellcheck disable=SC2016 # jq variables, not shell
ROLE_PATCH='
  def restricted: ((.dls // "") != "") or ((.fls // []) != []) or ((.masked_fields // []) != []);
  # Two pattern lists overlap unless every pair is proven disjoint (or the
  # release index, <prefix>-transcript-events, which $idx names, is covered).
  # Proof: two literals differ; a literal is not matched by a plain glob (only
  # * and ?, as an exact regex); otherwise the literal prefixes before the first
  # wildcard or other special syntax (comma, /regex/, <date math>, ${var},
  # backslash) diverge, since every match of a pattern starts with its prefix.
  # Anything else counts as an overlap: refusing is safe, appending is not.
  def rx: "^" + (gsub("(?<c>[.+()\\[\\]{}^$|\\\\])"; "\\\(.c)") | gsub("\\*"; ".*") | gsub("\\?"; ".")) + "$";
  def lead: [match("[*?,/<\\\\]|\\$\\{"; "g").offset] | first;
  def literal: lead == null;
  def plainglob: test("[,/<\\\\]|\\$\\{") | not;
  def disjoint($q): . as $p
    | if ($p | literal) and ($q | literal) then $p != $q
      elif ($p | literal) and ($q | plainglob) then $p | test($q | rx) | not
      elif ($q | literal) and ($p | plainglob) then $q | test($p | rx) | not
      else ($p[0:($p | lead)]) as $a | ($q[0:($q | lead)]) as $b
        | (($a | startswith($b)) or ($b | startswith($a))) | not end;
  def overlaps($w): any(.[]; . as $p | any(($w + [$idx])[]; . as $q | $p | disjoint($q) | not));
  . as $cur
  | if ($cur.reserved == true or $cur.static == true or $cur.hidden == true)
    then error("is reserved, static or hidden, which OpenSearch does not let change") else . end
  | ($cur.index_permissions // []) as $ip
  | (($want.cluster_permissions // []) - ($cur.cluster_permissions // [])) as $cp
  | (if ($cp | length) == 0 then []
     elif (($cur.cluster_permissions // []) | length) > 0 then [$cp[] | {op: "add", path: "/cluster_permissions/-", value: .}]
     else [{op: "add", path: "/cluster_permissions", value: $cp}] end)
  + (if ($ip | length) == 0 then [{op: "add", path: "/index_permissions", value: $want.index_permissions}]
     else [$want.index_permissions[] as $w
       | [$ip[] | select((.index_patterns // []) == $w.index_patterns)] as $hits
       | [$hits[] | select(restricted | not)] as $open
       | [$ip[] | select(restricted and ((.index_patterns // []) | overlaps($w.index_patterns)))] as $fenced
       | if ($fenced | length) > 0 then
           error("has a document- or field-level restricted entry covering \($w.index_patterns | join(",")) or not provably disjoint from it (\($fenced | map(tojson) | join("; "))); an unrestricted entry would widen access for everyone else mapped to this role (DLS does not stop writes). Remove the restriction or map the workload to a dedicated role, then rerun")
         else ($w.allowed_actions - [$open[] | (.allowed_actions // [])[]]) as $a
           | if ($a | length) == 0 then empty
             else {op: "add", path: "/index_permissions/-", value: {index_patterns: $w.index_patterns, allowed_actions: $a}} end end]
     end)'
# Mapping: the missing backend roles, appended.
# shellcheck disable=SC2016
MAP_PATCH='
  . as $cur
  | if ($cur.reserved == true or $cur.hidden == true) then error("is reserved or hidden, which OpenSearch does not let change") else . end
  | if (($cur.backend_roles // []) | length) > 0 then [($want - $cur.backend_roles)[] | {op: "add", path: "/backend_roles/-", value: .}]
    else [{op: "add", path: "/backend_roles", value: $want}] end'
# (OpenSearch stores an empty list as an absent field, so "/-" has nothing to
# append to there: an empty list is set whole. Only that case could race with
# another admin adding the first entry at the same moment.)

# Roles this run handles: name, wanted role body, ARN.
NAMES=(); BODIES=(); ARNS=()
((DO_INDEXER)) && { NAMES+=(relayhistory_indexer); BODIES+=("$IDX_ROLE"); ARNS+=("$INDEXER_ROLE_ARN"); }
((DO_READER)) && { NAMES+=(relayhistory_reader); BODIES+=("$RD_ROLE"); ARNS+=("$READER_ROLE_ARN"); }

who="$(os GET /_plugins/_security/authinfo 2>/dev/null)" ||
  die "OpenSearch refused this login on $HOST (HTTP $(code)): not the FGAC admin, the domain access policy denies it, or it is unreachable$( [[ "$(code)" == ERR ]] && printf ' (%s)' "$(head -c 200 "$PRIV/curl.err" | tr '\n' ' ')")"
info "signed in as $(jq -r '.user_name // "?"' <<<"$who" 2>/dev/null) (backend roles: $(jq -c '.backend_roles // []' <<<"$who" 2>/dev/null))"

# plan kind name wantJSON program: writes $PRIV/req-<kind>-<name> as "PUT <body>",
# "PATCH <ops>" or nothing (already right); returns 1 on a refusal.
plan() {
  local kind=$1 n=$2 want=$3 prog=$4 ops
  if [[ -e "$PRIV/absent-$kind-$n" ]]; then
    if [[ "$kind" == roles ]]; then printf 'PUT %s' "$want" >"$PRIV/req-$kind-$n"
    else printf 'PUT %s' "$(jq -cn --argjson w "$want" '{backend_roles: $w}')" >"$PRIV/req-$kind-$n"; fi
    return 0
  fi
  ops="$(jq -c --argjson want "$want" --arg idx "$INDEX_PREFIX-transcript-events" "$prog" "$PRIV/cur-$kind-$n" 2>"$PRIV/jq.err")" || {
    sed -E 's/^jq: error \(at [^)]*\): //' "$PRIV/jq.err" >&2; return 1; }
  [[ "$ops" =~ ^\[.*\]$ ]] || { echo "could not build the change" >&2; return 1; }
  if [[ "$ops" == '[]' ]]; then : >"$PRIV/req-$kind-$n"; else printf 'PATCH %s' "$ops" >"$PRIV/req-$kind-$n"; fi
}

if ((CHECK == 0)); then
  log "Reading the current roles and mappings (nothing is written unless every read is safe)"
  for i in "${!NAMES[@]}"; do
    n="${NAMES[$i]}"
    read_current roles "$n" || die "could not read role $n safely; nothing written"
    read_current rolesmapping "$n" || die "could not read mapping $n safely; nothing written"
    plan roles "$n" "${BODIES[$i]}" "$ROLE_PATCH" 2>"$PRIV/plan.err" || die "role $n $(cat "$PRIV/plan.err"); nothing written"
    plan rolesmapping "$n" "$(arn_forms "${ARNS[$i]}")" "$MAP_PATCH" 2>"$PRIV/plan.err" || die "mapping $n $(cat "$PRIV/plan.err"); nothing written"
  done
  log "Writing roles and mappings"
  for n in "${NAMES[@]}"; do
    for kind in roles rolesmapping; do
      what="$([[ "$kind" == roles ]] && echo role || echo mapping) $n"
      req="$(cat "$PRIV/req-$kind-$n")"
      if [[ -z "$req" ]]; then ok "$what already has everything; not written"; continue; fi
      # The security API has no conditional write (no JSON Patch "test", no
      # if_seq_no, PUT is create-or-replace): re-read just before the write and
      # stop if the object changed since the plan was made.
      cp "$PRIV/cur-$kind-$n" "$PRIV/plan-$kind-$n" 2>/dev/null || rm -f "$PRIV/plan-$kind-$n"
      read_current "$kind" "$n" 2>"$PRIV/reread.err" || die "could not re-read $what before writing: $(cat "$PRIV/reread.err")"
      if [[ -e "$PRIV/plan-$kind-$n" ]]; then
        if ! { [[ -e "$PRIV/cur-$kind-$n" ]] && jq -e --slurpfile a "$PRIV/plan-$kind-$n" '. == $a[0]' "$PRIV/cur-$kind-$n" >/dev/null; }; then
          die "$what changed since it was read (another admin?); nothing more written, rerun"
        fi
      else
        [[ -e "$PRIV/absent-$kind-$n" ]] || die "$what was created by someone else since it was read; nothing more written, rerun"
      fi
      os "${req%% *}" "/_plugins/_security/api/$kind/$n" "${req#* }" >/dev/null ||
        die "${req%% *} $what failed (HTTP $(code)): $(head -c 300 "$PRIV/body")"
      if [[ "${req%% *}" == PUT ]]; then ok "$what created"
      else ok "$what updated (added: $(jq -r '[.[] | .value | if type == "string" then . else ((.index_patterns // .) | tostring) end] | join(", ")' <<<"${req#* }"))"; fi
    done
  done
fi

log "Reading back"
# Every wanted cluster permission, and for every wanted index entry every wanted
# action in the union of the unrestricted entries (no DLS/FLS/masking) with the
# same patterns, as OpenSearch grants it (literal names: a broader grant such as
# indices_all is not credited).
# shellcheck disable=SC2016
ROLE_OK='.[$n] as $h
  | (($w.cluster_permissions // []) - ($h.cluster_permissions // []) | length == 0)
    and ([$w.index_permissions[] as $wp
          | [($h.index_permissions // [])[] | select(.index_patterns == $wp.index_patterns
                and ((.dls // "") == "") and ((.fls // []) == []) and ((.masked_fields // []) == []))
             | (.allowed_actions // [])[]] as $have
          | ($wp.allowed_actions - $have) | length == 0] | all)'
# Grants beyond what the workload needs, shown so the operator sees what the
# mapped workload also gets (kept: the role may carry the operator's additions).
# shellcheck disable=SC2016
ROLE_EXTRA='.[$n] as $h
  | (($h.cluster_permissions // []) - ($w.cluster_permissions // [])) as $c
  | [($h.index_permissions // [])[] as $e
     | ($w.index_permissions | map(select(.index_patterns == $e.index_patterns)) | .[0]) as $m
     | (($e.allowed_actions // []) - ($m.allowed_actions // [])) as $x
     | select(($x | length) > 0) | "\($e.index_patterns | join(",")): \($x | join(","))"] as $i
  | ([if ($c | length) > 0 then "cluster: \($c | join(","))" else empty end] + $i) | join("; ")'
# body_has <name> <<<body: exactly one JSON document with an object under <name>.
body_has() { jq -se --arg n "$1" 'length == 1 and (.[0][$n] | type == "object")' >/dev/null 2>&1; }
for i in "${!NAMES[@]}"; do
  n="${NAMES[$i]}"
  if ! r="$(os GET "/_plugins/_security/api/roles/$n" 2>/dev/null)" || ! body_has "$n" <<<"$r"; then
    bad "role $n missing or unreadable (HTTP $(code))"
  elif jq -e --arg n "$n" --argjson w "${BODIES[$i]}" "$ROLE_OK" <<<"$r" >/dev/null 2>&1; then
    ok "role $n has every required permission"
    extra="$(jq -r --arg n "$n" --argjson w "${BODIES[$i]}" "$ROLE_EXTRA" <<<"$r" 2>/dev/null || true)"
    [[ -z "$extra" ]] || info "WARN  role $n also grants more than the workload needs ($extra); kept, review it"
  else
    bad "role $n lacks required permissions (or has them only under a document/field restriction); has $(jq -c --arg n "$n" '.[$n] | {cluster_permissions, index_permissions}' <<<"$r" 2>/dev/null); needs ${BODIES[$i]}"
  fi
  want="$(arn_forms "${ARNS[$i]}")"
  if ! m="$(os GET "/_plugins/_security/api/rolesmapping/$n" 2>/dev/null)" || ! body_has "$n" <<<"$m"; then
    bad "mapping $n missing or unreadable (HTTP $(code))"
    continue
  fi
  if jq -e --arg n "$n" --argjson w "$want" '($w - (.[$n].backend_roles // [])) | length == 0' <<<"$m" >/dev/null 2>&1; then
    ok "mapping $n has $(jq -r 'join(" and ")' <<<"$want")"
  else
    bad "mapping $n lacks $(jq -r --arg n "$n" --argjson w "$want" '$w - (.[$n].backend_roles // []) | join(", ")' <<<"$m" 2>/dev/null) (has $(jq -c --arg n "$n" '.[$n].backend_roles' <<<"$m" 2>/dev/null))"
  fi
  # A write must not have dropped anything the mapping had before.
  if ((CHECK == 0)) && [[ -e "$PRIV/cur-rolesmapping-$n" ]]; then
    if jq -e --arg n "$n" --slurpfile c "$PRIV/cur-rolesmapping-$n" '
        .[$n] as $m | $c[0] as $c
        | all(["backend_roles","users","hosts","and_backend_roles"][]; . as $k | (($c[$k] // []) - ($m[$k] // [])) | length == 0)' \
        <<<"$m" >/dev/null 2>&1; then
      ok "mapping $n kept every entry it had before"
    else
      bad "mapping $n lost entries it had before: was $(cat "$PRIV/cur-rolesmapping-$n"), now $(jq -c --arg n "$n" '.[$n]' <<<"$m" 2>/dev/null)"
    fi
  fi
done

if ((FAILS > 0)); then
  info "RESULT: FAIL ($FAILS)$( ((CHECK)) && printf '; run without --check to fix')"
  exit 1
fi
info "RESULT: PASS"
((CHECK)) || info "Pods pick this up without a restart; a crash-looping search indexer restarts on its own (or: kubectl rollout restart the search indexer)."
