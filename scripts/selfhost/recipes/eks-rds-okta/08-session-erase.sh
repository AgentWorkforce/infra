#!/usr/bin/env bash
# 08  OPT-IN. Operator session erase (hard delete of sessions) on an EXISTING
#     install, in the stages of docs/operator-session-erase-upgrade.md. Off by
#     default; nothing here runs unless you ask for it.
#
#   bash 08-session-erase.sh --check             READ-ONLY. What is on, what is missing, what is
#                                                half-configured, and the next stage. Run this first,
#                                                and send its output when asking for help.
#   bash 08-session-erase.sh --print-s3-policy   READ-ONLY. The minimal IAM policy for the eraser's
#                                                S3 key (the AWS admin creates the user/key; this
#                                                script never creates IAM).
#   bash 08-session-erase.sh --stage fence       1 the permanent erase fence on the read API, the
#                                                  search consumer and the ingest edge (API and byte
#                                                  deletion stay off)
#   bash 08-session-erase.sh --stage bytes       2 byte + search deletion on the ingest edge, with the
#                                                  dedicated S3 key and search identity Secrets
#   bash 08-session-erase.sh --stage api         3 the ingest erase API and the Control handoff,
#                                                  together (creates the API Secret if missing)
#   bash 08-session-erase.sh --stage api-off     roll back 3 (fence and bytes stay on)
#   bash 08-session-erase.sh --stage bytes-off   roll back 2 (needs api-off first; the fence stays on)
#
# There is no fence-off: once an erase exists, removing the fence can bring
# erased bytes or search rows back. Roll back with api-off, then bytes-off.
#
# One stage per run. Each stage: read-only preflight (refuses on anything
# unmet), a render check of the chart with the deployed values + the new keys
# AND with VALUES + the new keys, a confirmation (ERASE_CONFIRM=yes skips the
# prompt), a private backup of the install Secrets and a record of the Helm
# revision and image digests, then ONE
#   helm upgrade --reuse-values -f <only the erase keys>
# at the deployed chart version, then verification in the documented order
# (read API, consumer, ingest, then Control). The same keys are written into
# VALUES (backup kept) so a later 03/06 run keeps them: a 03 rerun that dropped
# the fence after an erase would be the unsupported rollback above.
#
# Secrets (names in env.sh; none of their values ever go in argv, env.sh,
# values, logs or evidence):
#   ERASE_API_SECRET   the API bearer (64 random hex characters, created by --stage api)
#   ERASE_S3_SECRET    the eraser's static S3 key. The runtime reads only
#                      SESSION_ERASE_S3_ACCESS_KEY_ID/SECRET_ACCESS_KEY (no Pod Identity
#                      or IRSA path), so: an existing Secret, or typed at a hidden prompt
#                      (or two lines on stdin with ERASE_S3_FROM_STDIN=1)
#   ERASE_PG_SECRET    Postgres search eraser URL (bulls96_session_erase_search)
#   ERASE_OPENSEARCH_SECRET  OpenSearch: a dedicated basic-auth user (FGAC internal user
#                      database). An IAM-only domain cannot do byte deletion: bytes refuses.
# Other knobs: ERASE_CONFIRM=yes (no prompt), ERASE_BUCKET_VERSIONED=yes (you confirmed
# versioning when this login can't read it), ERASE_ROLLOUT_TIMEOUT (default 10m).
source "$(dirname "$0")/lib.sh"
usage() { awk 'NR > 1 && /^source / { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//'; }

MODE=""; STAGE=""
while (( $# )); do
  case "$1" in
    --check) [[ -z "$MODE" ]] || die "one action per run"; MODE=check ;;
    --print-s3-policy) [[ -z "$MODE" ]] || die "one action per run"; MODE=policy ;;
    --stage) [[ -z "$MODE" ]] || die "one stage per run"; MODE=stage; STAGE="${2:-}"; [[ $# -lt 2 ]] || shift ;;
    --stage=*) [[ -z "$MODE" ]] || die "one stage per run"; MODE=stage; STAGE="${1#--stage=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option $1 (try --help)" ;;
  esac
  shift
done
[[ -n "$MODE" ]] || { usage; exit 2; }
case "$STAGE" in
  ""|fence|bytes|api|api-off|bytes-off) ;;
  fence-off|off|all) die "no such stage: '$STAGE'. The fence is never removed by this recipe (an erase may exist; removing it can resurrect erased data). Roll back with --stage api-off, then --stage bytes-off" ;;
  *) die "unknown stage '$STAGE' (fence, bytes, api, api-off, bytes-off)" ;;
esac
[[ "$MODE" != stage || -n "$STAGE" ]] || die "--stage needs a name: fence, bytes, api, api-off or bytes-off"
need kubectl helm jq python3
for v in KUBE_CONTEXT NAMESPACE RELEASE; do placeholder "${!v:-}" && die "set $v in env.sh"; done
if [[ "$MODE" == stage ]]; then
  for v in VALUES HELM_CHART CHART_VERSION; do placeholder "${!v:-}" && die "set $v in env.sh"; done
  [[ -f "$VALUES" ]] || die "VALUES $VALUES not found"
fi
verify_vendor
: "${ERASE_API_SECRET:=session-erase-api}" "${ERASE_S3_SECRET:=session-erase-s3}"
: "${ERASE_PG_SECRET:=session-erase-search-runtime}" "${ERASE_OPENSEARCH_SECRET:=}"
for v in ERASE_API_SECRET ERASE_S3_SECRET ERASE_PG_SECRET ERASE_OPENSEARCH_SECRET; do
  [[ -z "${!v}" || "${!v}" =~ ^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$ ]] || die "$v must be a Kubernetes Secret name"
done
mkdir -p "$EVID"
SP='.["sessions-pipeline"]'
RC='.["relay-control"]'

# --- What the cluster runs now (read-only) ---------------------------------
VALS_ALL="$(private_tmp)"; VALS_USER="$(private_tmp)"; DSUM="$(private_tmp)"; JSUM="$(private_tmp)"
REV=""; RSTATUS=""; RCHART=""
load_release() {
  local l err; err="$(private_tmp)"
  l="$(helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" list -a -o json --filter "^${RELEASE}\$" 2>"$err")" \
    || die "helm can't list releases in $NAMESPACE ($(head -c 200 "$err"))"
  [[ "$(jq 'length' <<<"$l")" == 1 ]] || die "no Helm release $RELEASE in $NAMESPACE (this script only changes an existing install)"
  REV="$(jq -r '.[0].revision' <<<"$l")"; RSTATUS="$(jq -r '.[0].status' <<<"$l")"
  RCHART="$(jq -r '.[0].chart' <<<"$l")"; RCHART="${RCHART##*-}"
  helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" get values "$RELEASE" --all -o json > "$VALS_ALL" 2>"$err" \
    || die "helm get values --all failed ($(head -c 200 "$err"))"
  helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" get values "$RELEASE" -o json > "$VALS_USER" 2>"$err" \
    || die "helm get values failed ($(head -c 200 "$err"))"
  # helm prints null for a release installed without values
  [[ "$(jq -r 'type' "$VALS_USER")" == object ]] || echo '{}' > "$VALS_USER"
  redact < "$VALS_USER" > "$EVID/values-user.json" || true
}
# One line of JSON per Deployment: role, replicas and which erase settings it carries.
load_live() {
  local raw err; raw="$(private_tmp)"; err="$(private_tmp)"
  k get deploy -o json > "$raw" 2>"$err" || die "can't list Deployments in $NAMESPACE ($(head -c 200 "$err"))"
  jq '[.items[] | . as $d
      | ([$d.spec.template.spec.containers[]?.env[]?]) as $e
      | def val(n): ([$e[] | select(.name == n) | (.value // "secretRef")] | first) // "";
        def ref(n): ([$e[] | select(.name == n) | .valueFrom.secretKeyRef.name // empty] | first) // "";
      ($d.metadata.labels // {}) as $l
      | ($l["app.kubernetes.io/component"] // "") as $c | $d.metadata.name as $n
      | { name: $n, component: $c, app: ($l["app.kubernetes.io/name"] // ""),
          replicas: ($d.spec.replicas // 1), ready: ($d.status.readyReplicas // 0),
          role: (if ($c == "read-api" or ($n | test("read-api$"))) then "reader"
                 elif ($c == "search-indexer" or $c == "native-consumer" or ($n | test("(search-indexer|native-consumer)$"))) then "consumer"
                 elif ($c == "ingest-edge" or ($n | test("ingest-edge$"))) then "ingest"
                 elif ($n | test("(^|-)relay-control$")) then "control"
                 elif ($c == "alleyoop-ingest" or $l["app.kubernetes.io/name"] == "sessions-pipeline-worker") then "legacy"
                 else "" end),
          fence: val("SESSION_ERASE_FENCE_ENFORCED"), api: val("SESSION_ERASE_API_ENABLED"),
          bytes: val("SESSION_ERASE_BYTES_ENABLED"), apiUrl: val("SESSION_ERASE_API_URL"),
          apiSecret: ref("SESSION_ERASE_API_SECRET"), s3Secret: ref("SESSION_ERASE_S3_ACCESS_KEY_ID"),
          pgSecret: ref("SESSION_ERASE_SEARCH_POSTGRES_URL"), osSecret: ref("SESSION_ERASE_OPENSEARCH_USERNAME") }]' \
    "$raw" > "$DSUM" || die "can't read the Deployment list"
  : > "$raw"
  if k get jobs -o json > "$raw" 2>/dev/null; then
    jq '[.items[] | select([.spec.template.spec.containers[]?.env[]? | .name] | index("SESSION_ERASE_FENCE_ENFORCED")) | .metadata.name]' "$raw" > "$JSUM" || echo '[]' > "$JSUM"
  else echo '[]' > "$JSUM"; fi
  cp "$DSUM" "$EVID/deployments.json"
}
v()  { jq -r "$1" "$VALS_ALL"; }               # computed value (chart defaults included)
vt() { [[ "$(jq -r "($1) == true" "$VALS_ALL")" == true ]]; }
live() { jq -r "$1" "$DSUM"; }                 # query the Deployment summary
role_names() { live "[.[] | select(.role == \"$1\") | .name] | join(\" \")"; }
# every Deployment of a role carries setting $2 = "1" (and at least one exists)
role_all() { [[ "$(live "[.[] | select(.role == \"$1\")] | (length > 0 and all(.$2 == \"1\"))")" == true ]]; }
role_none() { [[ "$(live "[.[] | select(.role == \"$1\") | .$2 | select(. != \"\")] | length")" == 0 ]]; }

# Effective settings from the computed values.
derive() {
  FENCE=0; vt '.global.operatorSessionErase.fenceEnforced' && FENCE=1
  BYTES=0; vt "$SP.operatorSessionErase.bytes.enabled" && BYTES=1
  API=0; vt "$SP.operatorSessionErase.api.enabled" && API=1
  HANDOFF=0; vt "$RC.sessionErasureApi.enabled" && HANDOFF=1
  NATIVE=0; vt "$SP.nativeConsumer.enabled" && NATIVE=1
  INDEXER=0; vt "$SP.searchIndexer.enabled" && INDEXER=1
  if (( NATIVE )); then BACKEND=postgres; else BACKEND="$(v "$SP.searchIndexer.search.backend // \"opensearch\"")"; fi
  PROVIDER="$(v "$SP.ingestEdge.locker.provider // \"s3\"")"
  # A site: block names the bucket and region once (the chart fills the component values and
  # refuses a contradiction), and the computed subchart default region would be wrong: site first.
  BUCKET="$(v "[.site.sessionsBucket, $SP.ingestEdge.locker.bucket] | map(select(. != null and . != \"\")) | first // \"\"")"
  LREGION="$(v "[.site.region, $SP.ingestEdge.locker.region] | map(select(. != null and . != \"\")) | first // \"\"")"
  KEYROOT="$(v "$SP.ingestEdge.keyRoot // \"96bulls\"")"
  API_KEY="$(v "$SP.operatorSessionErase.api.secretKey // \"SESSION_ERASE_API_SECRET\"")"
  S3_ID_KEY="$(v "$SP.operatorSessionErase.bytes.s3Credentials.accessKeyIdKey // \"SESSION_ERASE_S3_ACCESS_KEY_ID\"")"
  S3_SK_KEY="$(v "$SP.operatorSessionErase.bytes.s3Credentials.secretAccessKeyKey // \"SESSION_ERASE_S3_SECRET_ACCESS_KEY\"")"
  PG_KEY="$(v "$SP.operatorSessionErase.bytes.postgresSearch.urlKey // \"SESSION_ERASE_SEARCH_POSTGRES_URL\"")"
  OS_USER_KEY="$(v "$SP.operatorSessionErase.bytes.opensearch.usernameKey // \"SESSION_ERASE_OPENSEARCH_USERNAME\"")"
  OS_PASS_KEY="$(v "$SP.operatorSessionErase.bytes.opensearch.passwordKey // \"SESSION_ERASE_OPENSEARCH_PASSWORD\"")"
  local svc; svc="$(v "$SP.ingestEdge.fullnameOverride // \"\"")"; [[ -n "$svc" ]] || svc="$RELEASE-ingest-edge"
  API_URL="http://$svc.$NAMESPACE.svc.cluster.local"
  # The Secret names the release already uses win over env.sh (never two names for one thing).
  local n
  n="$(v "$SP.operatorSessionErase.api.existingSecret // \"\"")"; [[ -z "$n" ]] || ERASE_API_SECRET="$n"
  n="$(v "$SP.operatorSessionErase.bytes.s3Credentials.existingSecret // \"\"")"; [[ -z "$n" ]] || ERASE_S3_SECRET="$n"
  n="$(v "$SP.operatorSessionErase.bytes.postgresSearch.existingSecret // \"\"")"; [[ -z "$n" ]] || ERASE_PG_SECRET="$n"
  n="$(v "$SP.operatorSessionErase.bytes.opensearch.existingSecret // \"\"")"; [[ -z "$n" ]] || ERASE_OPENSEARCH_SECRET="$n"
}

# --- Secrets: names and key lengths only, never values -------------------------
# secret_keys NAME: prints "key length" lines. 0 = read, 1 = NotFound, 2 = other error.
secret_keys() {
  local err; err="$(private_tmp)"
  if k get secret "$1" -o 'go-template={{range $k, $v := .data}}{{$k}} {{len $v}}{{"\n"}}{{end}}' 2>"$err"; then return 0; fi
  grep -q NotFound "$err" && return 1
  return 2
}
# secret_state NAME KEY...: present | missing | incomplete | unreadable
secret_state() {
  local name="$1" out rc key; shift
  set +e; out="$(secret_keys "$name")"; rc=$?; set -e
  case $rc in 1) echo missing; return ;; 2) echo unreadable; return ;; esac
  for key in "$@"; do
    awk -v k="$key" '$1 == k && $2 > 0 { f = 1 } END { exit !f }' <<<"$out" || { echo incomplete; return; }
  done
  echo present
}
# The API bearer must be 32+ characters with no whitespace (the runtime refuses others).
# Its bytes only pass through private 0600 files, never argv or the terminal.
api_secret_ok() {
  local raw dec n; raw="$(private_tmp)"; dec="$(private_tmp)"
  k get secret "$ERASE_API_SECRET" -o "go-template={{index .data \"$API_KEY\"}}" > "$raw" 2>/dev/null || return 1
  { base64 -d < "$raw" > "$dec" || base64 -D < "$raw" > "$dec"; } 2>/dev/null || { : > "$raw"; return 1; }
  : > "$raw"; n="$(wc -c < "$dec" | tr -d ' ')"
  if (( n < 32 )) || LC_ALL=C grep -q '[[:space:]]' "$dec"; then : > "$dec"; return 1; fi
  : > "$dec"; return 0
}

# --- AWS facts (read-only, best effort) ----------------------------------------------
FGAC=unknown; INTERNAL_DB=unknown
opensearch_facts() {
  [[ "$BACKEND" == opensearch ]] || return 0
  command -v aws >/dev/null || return 0
  placeholder "${OPENSEARCH_DOMAIN:-}" && return 0
  local d
  d="$(aws opensearch describe-domain --region "$AWS_REGION" --domain-name "$OPENSEARCH_DOMAIN" --output json 2>/dev/null)" || return 0
  FGAC="$(jq -r '.DomainStatus.AdvancedSecurityOptions.Enabled // false' <<<"$d")"
  INTERNAL_DB="$(jq -r '.DomainStatus.AdvancedSecurityOptions.InternalUserDatabaseEnabled // false' <<<"$d")"
}
VERSIONING=unknown
bucket_versioning() {
  [[ -n "$BUCKET" ]] && command -v aws >/dev/null || return 0
  local s
  s="$(aws s3api get-bucket-versioning --bucket "$BUCKET" --output json 2>/dev/null)" || return 0
  # A bucket that was never versioned answers with no body at all.
  if [[ -z "${s//[[:space:]]/}" ]]; then VERSIONING=Disabled; else VERSIONING="$(jq -r '.Status // "Disabled"' <<<"$s")"; fi
}
partition() { case "${LREGION:-$AWS_REGION}" in us-gov-*) echo aws-us-gov ;; cn-*) echo aws-cn ;; *) echo aws ;; esac; }
print_s3_policy() {
  [[ -n "$BUCKET" ]] || { echo "(sessions-pipeline.ingestEdge.locker.bucket is empty in the release: no bucket to scope a policy to)"; return 1; }
  local p; p="$(partition)"
  jq -n --arg b "arn:$p:s3:::$BUCKET" --arg o "arn:$p:s3:::$BUCKET/$KEYROOT/*" --arg pre "$KEYROOT/*" '
    { Version: "2012-10-17",
      Statement: [
        { Sid: "ListSessionObjectVersions", Effect: "Allow", Action: "s3:ListBucketVersions",
          Resource: $b, Condition: { StringLike: { "s3:prefix": [ $pre ] } } },
        { Sid: "DeleteSessionObjectVersions", Effect: "Allow", Action: "s3:DeleteObjectVersion",
          Resource: $o } ] }'
}
s3_instructions() {
  info "The eraser needs its OWN static S3 key (the runtime reads only SESSION_ERASE_S3_ACCESS_KEY_ID /"
  info "SESSION_ERASE_S3_SECRET_ACCESS_KEY; it has no Pod Identity/IRSA path, and the ingest writer's identity"
  info "must not be reused). The AWS admin creates an IAM user with only this policy and one access key:"
  print_s3_policy | sed 's/^/      /' || true
  info "(also: bash 08-session-erase.sh --print-s3-policy). Then give the key to this script: run"
  info "--stage bytes in a terminal (hidden prompt), or pipe two lines (key id, secret) with ERASE_S3_FROM_STDIN=1,"
  info "or create Secret $ERASE_S3_SECRET (keys $S3_ID_KEY, $S3_SK_KEY) from your secret store."
}

# --- Requirements, one line each: "OK <text>" or "NO <text> :: <fix>" ----------
fence_prereqs() {
  local m comps legacy
  vt "$SP.ingestEdge.enabled" && echo "OK native ingest edge enabled" \
    || echo "NO sessions-pipeline.ingestEdge.enabled is false :: the erase fence needs the native ingest edge (docs/self-hosted-native-ingest.md)"
  vt "$SP.sessionReadApi.enabled" && echo "OK Sessions read API enabled" \
    || echo "NO sessions-pipeline.sessionReadApi.enabled is false :: every read replica must enforce the fence"
  m="$(v "$SP.ingestEdge.admission.mode // \"sync\"")"
  [[ "$m" == sync ]] && echo "OK ingest admission mode sync" \
    || echo "NO ingestEdge.admission.mode is $m :: drain the async admission work first, then set sessions-pipeline.ingestEdge.admission.mode: sync"
  m="$(v "$SP.ingestEdge.uploadDirect.mode // \"off\"")"
  [[ "$m" == off ]] && echo "OK direct upload off" \
    || echo "NO ingestEdge.uploadDirect.mode is $m :: revoke/drain the outstanding direct-upload grants, then set sessions-pipeline.ingestEdge.uploadDirect.mode: \"off\""
  m="$(v "$RC.historyUpload.mode // \"off\"")"
  [[ "$m" == off ]] && echo "OK Control direct-upload grants off (historyUpload.mode off)" \
    || echo "NO relay-control.historyUpload.mode is $m :: set relay-control.historyUpload.mode: \"off\" (no erase writer-drain protocol for grants)"
  if [[ "$(v "($SP.alleyoop.deployment.enabled != false) and (($SP.alleyoop.ingest.replicas // 1) > 0)")" == true ]]; then
    echo "NO the legacy alleyoop ingest Deployment is on :: set sessions-pipeline.alleyoop.deployment.enabled: false (the native ingest edge is the only writer the fence covers)"
  else echo "OK legacy alleyoop ingest off"; fi
  comps="$(v "[($SP.worker.components // {}) | to_entries[] | select(.value.enabled == true and ((.value.replicas // 1) > 0)) | .key] | join(\" \")")"
  if [[ -n "$comps" ]]; then
    echo "NO legacy worker Deployments active: $comps :: set sessions-pipeline.worker.components.<name>.replicas: 0 for each ($(sed 's/ /, /g' <<<"$comps")). They stop running; agree that with the install owner and Agent Relay support first"
  else echo "OK no legacy worker component running"; fi
  vt "$SP.worker.sessionAnalysis.enabled" && echo "NO sessions-pipeline.worker.sessionAnalysis.enabled is true :: set it false (no erase obligation yet)" \
    || echo "OK session analysis off"
  vt "$SP.sessionReadApi.search.clickhouse.enabled" && echo "NO ClickHouse search is on :: set sessions-pipeline.sessionReadApi.search.clickhouse.enabled: false (the eraser covers PostgreSQL or OpenSearch only)" \
    || echo "OK no ClickHouse projection"
  if (( NATIVE + INDEXER == 1 )); then echo "OK exactly one search consumer ($( ((NATIVE)) && echo nativeConsumer || echo searchIndexer), backend $BACKEND)"
  else echo "NO $((NATIVE + INDEXER)) search consumers enabled :: exactly one of sessions-pipeline.nativeConsumer / searchIndexer must be enabled"; fi
  [[ "$PROVIDER" == s3 ]] && echo "OK Locker provider s3" \
    || echo "NO ingestEdge.locker.provider is $PROVIDER :: this recipe's erase path is S3 only"
  legacy="$(live '[.[] | select(.role == "legacy" and .replicas > 0) | .name] | join(" ")')"
  [[ -z "$legacy" ]] && echo "OK no legacy writer Deployment running in the cluster" \
    || echo "NO legacy Deployments still running: $legacy :: they must be scaled to zero through the values above (helm), not by hand"
}
fence_live_ok() { role_all reader fence && role_all consumer fence && role_all ingest fence; }
bytes_prereqs() {
  local st pool
  (( FENCE )) && fence_live_ok && echo "OK fence enforced on every read API, consumer and ingest replica" \
    || echo "NO the fence is not on everywhere yet :: run --stage fence first (and let it verify)"
  pool="$(v "$SP.ingestEdge.postgres.poolMax // 4")"
  (( pool >= 2 )) && echo "OK ingest Postgres poolMax $pool (>= 2)" \
    || echo "NO ingestEdge.postgres.poolMax is $pool :: set sessions-pipeline.ingestEdge.postgres.poolMax: 2 or more"
  if [[ "$VERSIONING" == Enabled ]]; then echo "OK Locker bucket $BUCKET is versioned"
  elif [[ "${ERASE_BUCKET_VERSIONED:-}" == yes ]]; then echo "OK Locker bucket versioning confirmed by the operator (ERASE_BUCKET_VERSIONED=yes; this login could not read it)"
  elif [[ "$VERSIONING" == unknown ]]; then echo "NO can't read versioning of bucket ${BUCKET:-?} with this login :: confirm with the AWS admin, then rerun with ERASE_BUCKET_VERSIONED=yes"
  else echo "NO Locker bucket $BUCKET versioning is $VERSIONING :: the eraser supports versioned buckets only; the AWS admin enables versioning"; fi
  st="$(secret_state "$ERASE_S3_SECRET" "$S3_ID_KEY" "$S3_SK_KEY")"
  case "$st" in
    present) echo "OK S3 eraser Secret $ERASE_S3_SECRET has $S3_ID_KEY and $S3_SK_KEY" ;;
    missing) if [[ -t 0 || "${ERASE_S3_FROM_STDIN:-}" == 1 ]]; then echo "OK S3 eraser Secret $ERASE_S3_SECRET will be created from the key you type (hidden)"
             else echo "NO S3 eraser Secret $ERASE_S3_SECRET does not exist :: see the IAM policy below; run in a terminal or with ERASE_S3_FROM_STDIN=1"; fi ;;
    *) echo "NO S3 eraser Secret $ERASE_S3_SECRET is $st :: it needs non-empty $S3_ID_KEY and $S3_SK_KEY (fix it, or set ERASE_S3_SECRET to a new name)" ;;
  esac
  if [[ "$BACKEND" == postgres ]]; then
    st="$(secret_state "$ERASE_PG_SECRET" "$PG_KEY")"
    local layout="" f="$STATE_DIR/secret-files/session-erase-search-runtime/$PG_KEY"
    [[ -s "$STATE_DIR/hoopdb-layout" ]] && layout="$(cat "$STATE_DIR/hoopdb-layout")"
    if [[ "$st" == present ]]; then echo "OK Postgres search eraser Secret $ERASE_PG_SECRET has $PG_KEY"
    elif [[ "$st" == missing && -s "$f" ]]; then echo "OK Postgres search eraser Secret $ERASE_PG_SECRET will be created from $f (written by rds-setup.sh post)"
    elif [[ "$st" != missing ]]; then echo "NO Postgres search eraser Secret $ERASE_PG_SECRET is $st :: it needs a non-empty $PG_KEY"
    elif [[ "$layout" == legacy-admin ]]; then echo "NO no Postgres search eraser login yet :: provision it with the release's rds-setup.sh: PROVISION_ERASE_SEARCH_LOGIN=1 ... rds-setup.sh post (docs/enterprise-aws-install.md, 'Optional operator eraser role'), then rerun"
    else echo "NO no Postgres search eraser login :: this install's HoopDb layout (${layout:-unknown}) leaves bulls96_session_erase_search NOLOGIN and rds-setup.sh has no reviewed activation path for it; leave byte deletion off and contact Agent Relay support"; fi
  else
    if [[ "$FGAC" == false ]]; then
      echo "NO OpenSearch $OPENSEARCH_DOMAIN has no fine-grained access control (IAM/SigV4 only) :: the eraser needs a dedicated basic-auth user, which an IAM-only domain cannot provide. Leave byte deletion off (a SigV4 eraser is not reviewed yet) or move search to PostgreSQL"
    elif [[ "$INTERNAL_DB" == false ]]; then
      echo "NO OpenSearch FGAC is on but the internal user database is off :: the eraser authenticates with a dedicated username/password; the OpenSearch admin enables the internal user database, or leave byte deletion off"
    elif [[ -z "$ERASE_OPENSEARCH_SECRET" ]]; then
      echo "NO no OpenSearch eraser Secret :: the OpenSearch admin creates a dedicated internal user allowed to delete documents only under the session index prefix; store it in a Secret (keys $OS_USER_KEY, $OS_PASS_KEY) and set ERASE_OPENSEARCH_SECRET in env.sh"
    else
      st="$(secret_state "$ERASE_OPENSEARCH_SECRET" "$OS_USER_KEY" "$OS_PASS_KEY")"
      [[ "$st" == present ]] && echo "OK OpenSearch eraser Secret $ERASE_OPENSEARCH_SECRET has $OS_USER_KEY and $OS_PASS_KEY (FGAC $FGAC, internal user DB $INTERNAL_DB)" \
        || echo "NO OpenSearch eraser Secret $ERASE_OPENSEARCH_SECRET is $st :: it needs non-empty $OS_USER_KEY and $OS_PASS_KEY"
    fi
  fi
  local names; names="$(printf '%s\n' "$ERASE_S3_SECRET" "$( [[ "$BACKEND" == postgres ]] && echo "$ERASE_PG_SECRET" || echo "$ERASE_OPENSEARCH_SECRET")" "$ERASE_API_SECRET" | grep -v '^$' | sort | uniq -d || true)"
  [[ -z "$names" ]] && echo "OK every erase Secret is separate" || echo "NO the same Secret name is used twice: $names :: API, S3 and search credentials need separate Secrets"
}
api_prereqs() {
  local st
  (( FENCE )) && fence_live_ok && echo "OK fence enforced everywhere" || echo "NO the fence is not on everywhere :: --stage fence first"
  (( BYTES )) && role_all ingest bytes && echo "OK byte deletion enabled on the ingest edge" \
    || echo "NO byte deletion is not on :: --stage bytes first (the documented order is fence, bytes, then API)"
  if vt "$SP.ingestEdge.networkPolicy.enabled"; then
    local from='.ingressFrom'; vt '.global.relaygate.gateOnly.enabled' && from='.gateOnlyFrom'
    if [[ "$(v "[($SP.ingestEdge.networkPolicy$from // [])[] | select((.podSelector == {}) or ((.podSelector.matchLabels // {}) | to_entries | any(.value == \"relay-control\")))] | length > 0")" == true ]]; then
      echo "OK the ingest NetworkPolicy admits the relay-control pods"
    else
      echo "NO ingestEdge.networkPolicy is on and ${from#.} has no peer for relay-control :: add to sessions-pipeline.ingestEdge.networkPolicy${from}: - podSelector: { matchLabels: { app.kubernetes.io/name: relay-control } }"
    fi
  else echo "OK no ingest NetworkPolicy to open"; fi
  st="$(secret_state "$ERASE_API_SECRET" "$API_KEY")"
  case "$st" in
    present) if api_secret_ok; then echo "OK API Secret $ERASE_API_SECRET/$API_KEY is 32+ characters without whitespace"
             else echo "NO API Secret $ERASE_API_SECRET/$API_KEY is shorter than 32 characters or has whitespace :: replace it, or set ERASE_API_SECRET to a new name (this script never overwrites a Secret)"; fi ;;
    missing) echo "OK API Secret $ERASE_API_SECRET will be created (64 random hex characters)" ;;
    *) echo "NO API Secret $ERASE_API_SECRET is $st :: it needs a non-empty $API_KEY, or choose another ERASE_API_SECRET" ;;
  esac
}
report() { # bad|pend : print the requirement lines; NO lines count as FAIL/TODO
  local how="$1" line
  while IFS= read -r line; do
    case "$line" in
      OK\ *) ok "${line#OK }" ;;
      NO\ *) line="${line#NO }"; "$how" "${line%% :: *}"
             if [[ "$line" == *" :: "* ]]; then info "      fix: ${line#* :: }"; fi ;;
    esac
  done
  return 0
}

# --- Render (no cluster change) --------------------------------------------------
# summary of every rendered workload: "<Kind> <name> <component> <SESSION_ERASE_* names>"
render_summary() {
  python3 - "$1" <<'PY'
import re, sys
for doc in re.split(r'(?m)^---\s*$', open(sys.argv[1]).read()):
    kind = re.search(r'(?m)^kind:\s*(\S+)', doc)
    if not kind or kind.group(1) not in ("Deployment", "StatefulSet", "Job", "CronJob"):
        continue
    name = re.search(r'(?m)^metadata:\s*\n(?:[ \t]+.*\n)*?[ \t]{2}name:\s*["\']?([^"\'\s]+)', doc)
    comp = re.search(r'app\.kubernetes\.io/component:\s*["\']?([^"\'\s]+)', doc)
    env = sorted(set(re.findall(r'name:\s*["\']?(SESSION_ERASE_[A-Z0-9_]+)', doc)))
    print(kind.group(1), name.group(1) if name else "?", comp.group(1) if comp else "-", ",".join(env) or "-")
PY
}
# The chart the release runs (env.sh must pin the same version), pulled once.
try_pull_chart() {
  [[ -n "$CHART_DIR" ]] && return 0
  [[ "$RCHART" == "${CHART_VERSION:-}" ]] || return 1
  local d; d="$(mktemp -d)"; on_exit "rm -rf '$d'"
  helm pull "$HELM_CHART" --version "$CHART_VERSION" --untar --untardir "$d" >/dev/null 2>&1 || return 1
  CHART_DIR="$d/agent-relay"
}
# render_reuse OVERLAY OUT: what --reuse-values -f OVERLAY would deploy.
render_reuse() {
  helm template "$RELEASE" "$CHART_DIR" -n "$NAMESPACE" -f "$VALS_USER" -f "$1" > "$2" 2> "$2.err"
}
# Expected rendered workloads for the stage that was rendered into $1.
render_expect() { # summary-file stage
  python3 - "$1" "$2" <<'PY'
import re, sys
lines = [l.split(" ") for l in open(sys.argv[1]).read().splitlines() if l.strip()]
stage = sys.argv[2]
def role(kind, name, comp):
    if kind != "Deployment": return ""
    if comp == "read-api" or name.endswith("read-api"): return "reader"
    if comp in ("search-indexer", "native-consumer") or re.search(r"(search-indexer|native-consumer)$", name): return "consumer"
    if comp == "ingest-edge" or name.endswith("ingest-edge"): return "ingest"
    if re.search(r"(^|-)relay-control$", name): return "control"
    return ""
rows = [(k, n, c, set(e.split(",")) - {"-"}, role(k, n, c)) for k, n, c, e in lines]
errs = []
def need(r, var, present=True):
    sel = [x for x in rows if x[4] == r]
    if not sel: errs.append("no rendered %s Deployment" % r); return
    for k, n, c, env, _ in sel:
        if (var in env) != present:
            errs.append("%s %s %s" % (n, "lacks" if present else "still has", var))
for r in ("reader", "consumer", "ingest"):
    need(r, "SESSION_ERASE_FENCE_ENFORCED")
for k, n, c, env, _ in rows:
    if k in ("Job", "CronJob") and "SESSION_ERASE_FENCE_ENFORCED" in env:
        errs.append("%s %s carries the fence (bootstrap/migration Jobs must not)" % (k, n))
if stage in ("bytes", "api"):
    need("ingest", "SESSION_ERASE_BYTES_ENABLED"); need("ingest", "SESSION_ERASE_S3_ACCESS_KEY_ID")
if stage == "api":
    need("ingest", "SESSION_ERASE_API_ENABLED"); need("ingest", "SESSION_ERASE_API_SECRET")
    need("control", "SESSION_ERASE_API_URL"); need("control", "SESSION_ERASE_API_SECRET")
if stage in ("api-off", "bytes-off"):
    need("ingest", "SESSION_ERASE_API_ENABLED", False); need("control", "SESSION_ERASE_API_URL", False)
if stage == "bytes-off":
    need("ingest", "SESSION_ERASE_BYTES_ENABLED", False)
print("\n".join(errs))
sys.exit(1 if errs else 0)
PY
}

# Settings each stage writes (set_values format: [path[], value, raw]).
stage_settings() {
  case "$1" in
    fence) jq -nc '[[["global","operatorSessionErase","fenceEnforced"], true, false]]' ;;
    bytes)
      local search
      if [[ "$BACKEND" == postgres ]]; then search="[[\"sessions-pipeline\",\"operatorSessionErase\",\"bytes\",\"postgresSearch\",\"existingSecret\"], \$pg, false]"
      else search="[[\"sessions-pipeline\",\"operatorSessionErase\",\"bytes\",\"opensearch\",\"existingSecret\"], \$os, false]"; fi
      jq -nc --arg s3 "$ERASE_S3_SECRET" --arg pg "$ERASE_PG_SECRET" --arg os "$ERASE_OPENSEARCH_SECRET" "
        [[[\"sessions-pipeline\",\"operatorSessionErase\",\"bytes\",\"enabled\"], true, false],
         [[\"sessions-pipeline\",\"operatorSessionErase\",\"bytes\",\"s3Credentials\",\"existingSecret\"], \$s3, false],
         $search]" ;;
    api) jq -nc --arg s "$ERASE_API_SECRET" --arg k "$API_KEY" --arg u "$API_URL" '
        [[["sessions-pipeline","operatorSessionErase","api","enabled"], true, false],
         [["sessions-pipeline","operatorSessionErase","api","existingSecret"], $s, false],
         [["sessions-pipeline","operatorSessionErase","api","secretKey"], $k, false],
         [["relay-control","sessionErasureApi","enabled"], true, false],
         [["relay-control","sessionErasureApi","url"], $u, false],
         [["relay-control","sessionErasureApi","existingSecret"], $s, false],
         [["relay-control","sessionErasureApi","secretKey"], $k, false]]' ;;
    api-off) jq -nc '
        [[["sessions-pipeline","operatorSessionErase","api","enabled"], false, false],
         [["relay-control","sessionErasureApi","enabled"], false, false],
         [["relay-control","sessionErasureApi","url"], "", false],
         [["relay-control","sessionErasureApi","existingSecret"], "", false]]' ;;
    bytes-off) jq -nc '[[["sessions-pipeline","operatorSessionErase","bytes","enabled"], false, false]]' ;;
  esac
}
overlay_from() { jq 'reduce .[] as $s ({}; setpath($s[0]; $s[1]))' <<<"$1"; }

# Render both ways; any refusal stops here (nothing changed yet).
render_checks() { # stage settings overlay
  local stage="$1" settings="$2" overlay="$3" out sum bad_ copy
  [[ "$RCHART" == "$CHART_VERSION" ]] || die "the release runs chart $RCHART but env.sh pins CHART_VERSION $CHART_VERSION: finish that upgrade (03-install.sh) first; this script only adds erase keys to the chart that is running"
  try_pull_chart || die "helm pull $HELM_CHART --version $CHART_VERSION failed"
  out="$(private_tmp)"; sum="$(private_tmp)"
  if ! render_reuse "$overlay" "$out"; then
    redact < "$out.err" > "$EVID/render-reuse.err"
    grep -v "^Use --debug" "$EVID/render-reuse.err" | head -n 24 | sed "s/^/    /" || true
    die "the chart refuses the deployed values + the $stage keys (above); nothing changed"
  fi
  render_summary "$out" > "$sum"; cp "$sum" "$EVID/render-$stage.txt"
  if ! bad_="$(render_expect "$sum" "$stage")"; then
    printf '%s\n' "$bad_" | sed 's/^/    /'
    die "the rendered workloads are not what stage $stage needs (above); is chart $RCHART too old for operator session erase? nothing changed"
  fi
  ok "chart $RCHART renders the deployed values + the $stage keys, with the expected erase settings per workload"
  # VALUES + the same keys must render too, or a later 03/06 run would fail or drop them.
  copy="$(private_tmp)"; cp "$VALUES" "$copy"
  ( VALUES="$copy"; set_values "$settings" ) 2>"$out.err" || die "could not write the $stage keys into a copy of VALUES ($(head -c 200 "$out.err")); edit VALUES by hand, nothing changed"
  if ! ( VALUES="$copy"; helm_render_release ) 2>"$out.err"; then
    redact < "$out.err" > "$EVID/render-values.err"; grep -v "^Use --debug" "$EVID/render-values.err" | head -n 24 | sed "s/^/    /" || true
    die "VALUES + the $stage keys does not render (above): VALUES has drifted from the release; a later 03 would fail or undo this. Bring VALUES in line first; nothing changed"
  fi
  ok "VALUES + the $stage keys renders with the same files as 03 (a later 03/06 keeps them)"
}

confirm() { # question
  [[ "${ERASE_CONFIRM:-}" == yes ]] && { info "confirmed by ERASE_CONFIRM=yes: $1"; return 0; }
  [[ -t 0 ]] || die "not a terminal: confirm with ERASE_CONFIRM=yes ($1)"
  local a; read -r -p "    $1 Type yes: " a; [[ "$a" == yes ]] || die "not confirmed; nothing changed"
}

record_before() { # stage : Helm revision, chart and image digests (private + evidence)
  local d="$STATE_DIR/session-erase/$RUN_TS-$1-$$"; mkdir -p "$d"; chmod 700 "$STATE_DIR/session-erase" "$d"
  { echo "release $RELEASE revision $REV chart $RCHART status $RSTATUS"
    k get deploy -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .spec.template.spec.containers[*]}{.image}{" "}{end}{"\n"}{end}' 2>/dev/null || true
  } > "$d/before.txt"
  cp "$d/before.txt" "$EVID/before.txt"
  info "recorded Helm revision $REV and image digests: $d/before.txt"
}

create_api_secret() {
  local f; f="$(private_tmp)"
  openssl rand -hex 32 | tr -d '\n' > "$f"
  [[ "$(wc -c < "$f" | tr -d ' ')" == 64 ]] || die "openssl produced no API secret; nothing created"
  k create secret generic "$ERASE_API_SECRET" --from-file="$API_KEY=$f" >/dev/null || die "could not create Secret $ERASE_API_SECRET"
  : > "$f"
  ok "created Secret $ERASE_API_SECRET ($API_KEY: 64 random hex characters; never printed)"
}
create_s3_secret() {
  local id sk a="" b=""; id="$(private_tmp)"; sk="$(private_tmp)"
  if [[ -t 0 ]]; then
    read -r -p "    Eraser S3 access key ID: " a
    read -r -s -p "    Eraser S3 secret access key (hidden): " b; echo
  else
    IFS= read -r a || true; IFS= read -r b || true
  fi
  [[ "$a" =~ ^[A-Z0-9]{16,128}$ ]] || die "that is not an access key ID; nothing created"
  [[ "$a" == ASIA* ]] && die "that is a temporary (ASIA...) key: it expires and the eraser has no session token. Use the eraser user's long-lived key"
  [[ ${#b} -ge 20 && ! "$b" =~ [[:space:]] ]] || die "the secret access key is empty, too short or has whitespace; nothing created"
  printf '%s' "$a" > "$id"; printf '%s' "$b" > "$sk"; a=""; b=""
  k create secret generic "$ERASE_S3_SECRET" --from-file="$S3_ID_KEY=$id" --from-file="$S3_SK_KEY=$sk" >/dev/null \
    || { : > "$id"; : > "$sk"; die "could not create Secret $ERASE_S3_SECRET"; }
  : > "$id"; : > "$sk"
  ok "created Secret $ERASE_S3_SECRET ($S3_ID_KEY, $S3_SK_KEY; never printed)"
}
create_pg_secret() {
  local f="$STATE_DIR/secret-files/session-erase-search-runtime/$PG_KEY"
  k create secret generic "$ERASE_PG_SECRET" --from-file="$PG_KEY=$f" >/dev/null || die "could not create Secret $ERASE_PG_SECRET"
  ok "created Secret $ERASE_PG_SECRET from $f"
}

# Unauthenticated GET from a Control pod to the ingest erase route: 401 = on and
# authenticating; 501 = the route is off. Proves Control's network path too.
api_probe() {
  local ctrl; ctrl="$(live '[.[] | select(.role == "control") | .name] | first // ""')"
  [[ -n "$ctrl" ]] || { echo "ERROR no relay-control Deployment"; return 0; }
  k exec "deploy/$ctrl" -- node -e '
const u = process.env.SESSION_ERASE_API_URL;
if (!u) { console.log("ERROR no SESSION_ERASE_API_URL in this pod"); process.exit(0); }
fetch(u.replace(/\/$/, "") + "/internal/v1/session-erase/organizations/kit-probe/workspaces/kit-probe/sources/kit-probe/sessions/kit-probe", { signal: AbortSignal.timeout(10000) })
  .then(r => console.log("STATUS " + r.status)).catch(e => console.log("ERROR " + String(e).slice(0, 160)));
' 2>&1 | tail -n1
}

# =============================================================================
if [[ "$MODE" == policy ]]; then
  load_release; derive
  print_s3_policy || exit 1
  exit 0
fi

load_release; load_live; derive
opensearch_facts; bucket_versioning

if [[ "$MODE" == check ]]; then
  log "Release"
  info "$RELEASE in $NAMESPACE: revision $REV, chart $RCHART, status $RSTATUS"
  [[ "$RSTATUS" == deployed ]] && ok "release status deployed" || bad "release status $RSTATUS: finish or roll back that Helm operation first"
  if [[ "$RCHART" == "${CHART_VERSION:-}" ]]; then ok "chart $RCHART is the one env.sh pins"; else warn "release chart $RCHART, env.sh CHART_VERSION ${CHART_VERSION:-unset}: stages refuse until they match"; fi

  log "Switches (Helm values)"
  info "fence: $( ((FENCE)) && echo ON || echo off)   bytes: $( ((BYTES)) && echo ON || echo off)   ingest API: $( ((API)) && echo ON || echo off)   Control handoff: $( ((HANDOFF)) && echo ON || echo off)"
  info "search backend: $BACKEND ($( ((NATIVE)) && echo nativeConsumer || echo searchIndexer))   Locker: $PROVIDER ${BUCKET:-?} key root $KEYROOT"
  (( API == HANDOFF )) || bad "the ingest API and the Control handoff disagree (one on, one off): the chart needs them together; --stage api or --stage api-off"
  if (( API || HANDOFF || BYTES )) && (( ! FENCE )); then bad "API/bytes on without the fence"; fi
  if (( API )) && (( ! BYTES )); then warn "the API is on without byte deletion: erases fence sessions but do not remove bytes"; fi
  if (( HANDOFF )); then
    [[ "$(v "$RC.sessionErasureApi.url")" == "$API_URL" ]] && ok "Control handoff URL is $API_URL" || bad "Control handoff URL is '$(v "$RC.sessionErasureApi.url")', expected $API_URL"
  fi

  log "Runtime Deployments (env as running)"
  live '.[] | select(.role != "") | "\(.role)\t\(.name)\treplicas \(.replicas) ready \(.ready)\tfence=\(.fence // "")\tapi=\(.api)\tbytes=\(.bytes)\tapiUrl=\(if .apiUrl == "" then "" else "set" end)"' \
    | while IFS= read -r l; do info "$l"; done
  for r in reader consumer ingest; do
    n="$(role_names "$r")"
    if [[ -z "$n" ]]; then (( FENCE )) && bad "no $r Deployment found" || pend "no $r Deployment found (the fence needs one)"; continue; fi
    if role_all "$r" fence; then
      (( FENCE )) && ok "$r ($n) carries SESSION_ERASE_FENCE_ENFORCED=1" || bad "$r ($n) has the fence but the values say off: drift; rerun --stage fence"
    else
      (( FENCE )) && bad "$r ($n) lacks SESSION_ERASE_FENCE_ENFORCED=1 although the values enable it (rollout not finished, or drift)" \
                  || info "$r ($n): no fence yet"
    fi
  done
  if (( BYTES )); then role_all ingest bytes && ok "ingest carries SESSION_ERASE_BYTES_ENABLED=1" || bad "ingest lacks SESSION_ERASE_BYTES_ENABLED although the values enable it"
  else role_none ingest bytes && info "ingest: no byte deletion" || bad "ingest has SESSION_ERASE_BYTES_ENABLED but the values say off: drift"; fi
  if (( API )); then role_all ingest api && ok "ingest carries SESSION_ERASE_API_ENABLED=1" || bad "ingest lacks SESSION_ERASE_API_ENABLED although the values enable it"
  else role_none ingest api && info "ingest: erase API off" || bad "ingest has SESSION_ERASE_API_ENABLED but the values say off: drift"; fi
  cu="$(live '[.[] | select(.role == "control") | .apiUrl] | first // ""')"
  if (( HANDOFF )); then [[ -n "$cu" ]] && ok "relay-control carries SESSION_ERASE_API_URL" || bad "relay-control lacks SESSION_ERASE_API_URL although the values enable the handoff"
  else [[ -z "$cu" ]] && info "relay-control: no erase handoff" || bad "relay-control has SESSION_ERASE_API_URL but the values say off: drift"; fi
  jobs="$(jq -r 'join(" ")' "$JSUM")"
  [[ -z "$jobs" ]] && ok "no Job carries the fence" || bad "Jobs carry SESSION_ERASE_FENCE_ENFORCED (bootstrap/migration Jobs must not): $jobs"
  if (( API && HANDOFF )); then
    p="$(api_probe)"
    case "$p" in "STATUS 401") ok "unauthenticated call from Control to the erase route is refused (401)" ;;
      *) bad "erase route probe from Control: $p (want STATUS 401)" ;; esac
  fi

  log "Secrets (names and keys only)"
  for s in "API:$ERASE_API_SECRET:$API_KEY" "S3:$ERASE_S3_SECRET:$S3_ID_KEY $S3_SK_KEY" \
           "$( [[ "$BACKEND" == postgres ]] && echo "Postgres search:$ERASE_PG_SECRET:$PG_KEY" || echo "OpenSearch:${ERASE_OPENSEARCH_SECRET:-<unset>}:$OS_USER_KEY $OS_PASS_KEY")"; do
    what="${s%%:*}"; rest="${s#*:}"; name="${rest%%:*}"; keys="${rest#*:}"
    if [[ "$name" == "<unset>" ]]; then st="unset"; else
      # shellcheck disable=SC2086
      st="$(secret_state "$name" $keys)"; fi
    info "$what Secret $name ($keys): $st"
    case "$what:$st" in
      API:present) api_secret_ok && ok "API Secret value is 32+ characters, no whitespace" || bad "API Secret value is shorter than 32 characters or has whitespace" ;;
      API:missing) if (( API || HANDOFF )); then bad "the API is on but Secret $name is missing"; fi ;;
      S3:missing|S3:incomplete) if (( BYTES )); then bad "byte deletion is on but the S3 eraser Secret is $st"; fi ;;
    esac
  done
  if [[ "$BACKEND" == opensearch ]]; then
    info "OpenSearch FGAC: $FGAC, internal user DB: $INTERNAL_DB"
    if [[ "$FGAC" == false ]]; then warn "IAM/SigV4-only OpenSearch: byte deletion is not possible (no basic-auth eraser user), and the API stage needs bytes: erase stays off on this install"; fi
  fi
  info "Locker bucket versioning: $VERSIONING"

  log "Next stage"
  NEXT=""
  if (( ! FENCE )) || ! fence_live_ok; then NEXT=fence
  elif (( ! BYTES )); then NEXT=bytes
  elif (( ! API || ! HANDOFF )); then NEXT=api; fi
  if [[ -z "$NEXT" ]]; then ok "all three stages are on"
  else
    info "next: bash 08-session-erase.sh --stage $NEXT"
    REQ="$(private_tmp)"
    case "$NEXT" in
      fence) fence_prereqs > "$REQ" ;;
      bytes) bytes_prereqs > "$REQ" ;;
      api)   api_prereqs > "$REQ" ;;
    esac
    report pend < "$REQ"
    if [[ "$NEXT" == bytes && "$(secret_state "$ERASE_S3_SECRET" "$S3_ID_KEY" "$S3_SK_KEY")" != present ]]; then s3_instructions; fi
    if try_pull_chart; then
      ov="$(private_tmp)"; o="$(private_tmp)"
      overlay_from "$(stage_settings "$NEXT")" > "$ov"
      if render_reuse "$ov" "$o"; then ok "the chart accepts the deployed values + the $NEXT keys"
      else pend "the chart refuses the $NEXT keys with the deployed values (it lists every problem):"; redact < "$o.err" | grep -v '^Use --debug' | head -n 24 | sed 's/^/          /' || true; fi
    else warn "render check skipped (chart $CHART_VERSION not pullable, or not the running chart)"; fi
  fi
  info "Rollback: --stage api-off, then --stage bytes-off. Never remove the fence once an erase exists."
  finish
fi

# ============================== stages =======================================
log "Stage $STAGE: preflight (read-only)"
[[ "$RSTATUS" == deployed ]] || die "release $RELEASE is $RSTATUS: finish or roll back that Helm operation first"
# (jq's // treats false as missing, so compare with false explicitly)
[[ "$(v '.components.sessionsPipeline != false')" == true && "$(v '.components.control != false')" == true ]] \
  || die "operator session erase needs components.sessionsPipeline and components.control"
REQ="$(private_tmp)"
case "$STAGE" in
  fence)
    if (( FENCE )) && fence_live_ok; then ok "the fence is already on everywhere; nothing to do"; finish; fi
    (( ! API && ! BYTES && ! HANDOFF )) || die "API or bytes is on without a verified fence: send the output of --check to Agent Relay support"
    fence_prereqs > "$REQ" ;;
  bytes)
    if (( BYTES )) && role_all ingest bytes; then ok "byte deletion is already on; nothing to do"; finish; fi
    bytes_prereqs > "$REQ" ;;
  api)
    if (( API && HANDOFF )) && role_all ingest api; then ok "the API and the Control handoff are already on; nothing to do"; finish; fi
    api_prereqs > "$REQ" ;;
  api-off)
    (( API || HANDOFF )) || role_all ingest api || { ok "the API and the handoff are already off"; finish; }
    echo "OK the fence stays on; byte deletion stays $( ((BYTES)) && echo on || echo off)" > "$REQ" ;;
  bytes-off)
    (( BYTES )) || { ok "byte deletion is already off"; finish; }
    if (( API || HANDOFF )); then echo "NO the API/handoff is still on :: run --stage api-off first (the rollback order is API, then bytes)" > "$REQ"
    else echo "OK the API and the handoff are off; the fence stays on" > "$REQ"; fi ;;
esac
report bad < "$REQ"
if [[ "$STAGE" == bytes ]] && grep -q "^NO S3 eraser Secret" "$REQ"; then s3_instructions; fi
(( FAILS == 0 )) || die "stage $STAGE refused: $FAILS unmet requirement(s) above; nothing changed"

SETTINGS="$(stage_settings "$STAGE")"
OVERLAY="$EVID/erase-$STAGE-values.json"
overlay_from "$SETTINGS" > "$OVERLAY"
info "keys this stage sets (no secret values): $(jq -c . "$OVERLAY")"
render_checks "$STAGE" "$SETTINGS" "$OVERLAY"

case "$STAGE" in
  fence) confirm "PostgreSQL (RDS) has a fresh snapshot, the Locker bucket is versioned, and async admission work and direct-upload grants are drained?" ;;
  bytes) confirm "PostgreSQL has a fresh snapshot? From now on an erase removes Locker object versions and search rows for good." ;;
  api)   confirm "Enable the operator erase API and the Control handoff? Workspace owners can then hard-delete sessions." ;;
  *)     confirm "Roll back ($STAGE)? The fence stays on." ;;
esac

log "Backups (private)"
set +e; backup_secrets "before-08-$STAGE"; brc=$?; set -e
(( brc == 0 )) || die "no verified backup of the install Secrets: not changing anything"
record_before "$STAGE"

if [[ "$STAGE" == bytes ]]; then
  [[ "$(secret_state "$ERASE_S3_SECRET" "$S3_ID_KEY" "$S3_SK_KEY")" == present ]] || create_s3_secret
  if [[ "$BACKEND" == postgres && "$(secret_state "$ERASE_PG_SECRET" "$PG_KEY")" == missing ]]; then create_pg_secret; fi
fi
if [[ "$STAGE" == api && "$(secret_state "$ERASE_API_SECRET" "$API_KEY")" == missing ]]; then
  need openssl; create_api_secret
  api_secret_ok || die "the new API Secret does not read back as 32+ characters"
fi

log "helm upgrade --reuse-values (chart $RCHART, only the $STAGE keys)"
RUNBAK="$VALUES.erase.$RUN_TS-$$.bak"
cp "$VALUES" "$RUNBAK.part" && cmp -s "$VALUES" "$RUNBAK.part" && mv -f "$RUNBAK.part" "$RUNBAK" \
  || { rm -f "$RUNBAK.part"; die "could not back up $VALUES; nothing changed"; }
# Until helm succeeds, any exit puts VALUES back; afterwards VALUES keeps the keys.
on_exit '[[ "${ERASE_APPLIED:-0}" == 1 || ! -f "$RUNBAK" ]] || cp "$RUNBAK" "$VALUES"'
set_values "$SETTINGS" || die "could not write the keys into VALUES; nothing changed"
RAW="$(private_tmp)"
set +e
helm --kube-context "$KUBE_CONTEXT" upgrade "$RELEASE" "$CHART_DIR" -n "$NAMESPACE" --reuse-values -f "$OVERLAY" > "$RAW" 2>&1; urc=$?
set -e
# shellcheck disable=SC2034  # read by the on_exit handler above
(( urc != 0 )) || ERASE_APPLIED=1
redact < "$RAW" > "$EVID/helm-upgrade.txt" || true
if (( urc != 0 )); then tail -n 8 "$EVID/helm-upgrade.txt" | sed 's/^/    /'; die "helm upgrade failed; VALUES restored from $RUNBAK"; fi
ok "helm upgrade done (was revision $REV; VALUES keeps the keys, backup $RUNBAK)"

log "Verify"
TIMEOUT="${ERASE_ROLLOUT_TIMEOUT:-10m}"
ORDER="reader consumer ingest"
case "$STAGE" in api|api-off) ORDER="$ORDER control" ;; esac
for r in $ORDER; do
  for d in $(role_names "$r"); do
    if k rollout status "deploy/$d" --timeout="$TIMEOUT" >/dev/null 2>&1; then ok "$r $d rolled out"
    else bad "$r $d did not finish rolling out in $TIMEOUT (kubectl -n $NAMESPACE describe deploy/$d)"; fi
  done
done
load_live
for r in reader consumer ingest; do
  role_all "$r" fence && ok "$r carries SESSION_ERASE_FENCE_ENFORCED=1" || bad "$r lacks SESSION_ERASE_FENCE_ENFORCED=1"
done
[[ "$(jq 'length' "$JSUM")" == 0 ]] && ok "no Job carries the fence" || bad "Jobs carry the fence: $(jq -r 'join(" ")' "$JSUM")"
case "$STAGE" in
  bytes)
    role_all ingest bytes && ok "ingest carries SESSION_ERASE_BYTES_ENABLED=1" || bad "ingest lacks SESSION_ERASE_BYTES_ENABLED=1"
    [[ "$(live '[.[] | select(.role == "ingest") | .s3Secret] | unique | join(" ")')" == "$ERASE_S3_SECRET" ]] \
      && ok "ingest reads the S3 key from Secret $ERASE_S3_SECRET" || bad "ingest does not reference Secret $ERASE_S3_SECRET for the S3 key"
    info "Prove it on a test session: erase one through the API (after --stage api) and check its Locker versions"
    info "and search rows are gone while the erase receipt stays (docs/operator-session-erase-upgrade.md, Roll out 4)." ;;
  api)
    role_all ingest api && ok "ingest carries SESSION_ERASE_API_ENABLED=1" || bad "ingest lacks SESSION_ERASE_API_ENABLED=1"
    [[ "$(live '[.[] | select(.role == "control") | .apiUrl] | first // ""')" == "$API_URL" ]] \
      && ok "relay-control calls $API_URL" || bad "relay-control does not carry SESSION_ERASE_API_URL=$API_URL"
    p="$(api_probe)"
    [[ "$p" == "STATUS 401" ]] && ok "an unauthenticated erase call from Control is refused (401): the route is on and authenticating" \
      || bad "erase route probe from Control: $p (want STATUS 401)" ;;
  api-off)
    role_none ingest api && ok "ingest: erase API off" || bad "ingest still carries SESSION_ERASE_API_ENABLED"
    [[ -z "$(live '[.[] | select(.role == "control") | .apiUrl] | first // ""')" ]] && ok "relay-control: handoff off" || bad "relay-control still carries SESSION_ERASE_API_URL" ;;
  bytes-off)
    role_none ingest bytes && ok "ingest: byte deletion off" || bad "ingest still carries SESSION_ERASE_BYTES_ENABLED" ;;
esac
case "$STAGE" in
  fence) info "Next (when ready): bash 08-session-erase.sh --stage bytes" ;;
  bytes) info "Next (when ready): bash 08-session-erase.sh --stage api" ;;
  api) info "Done. Rollback order if ever needed: --stage api-off, then --stage bytes-off (the fence stays)." ;;
esac
finish
