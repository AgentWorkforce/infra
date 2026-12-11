#!/usr/bin/env bash
# Check functions are called by name from the check table, which shellcheck cannot follow.
# shellcheck disable=SC2317
# shellcheck disable=SC2016,SC2329  # go-templates are literal; trap handlers run via trap
# =============================================================================
# agent-relay-doctor.sh: one READ-ONLY diagnostic of a self-hosted Agent Relay
# install on Kubernetes (EKS first). Run it once and send back the .tgz it
# writes. It changes nothing: it reads the cluster, the helm release, logs, the
# two databases (read-only transactions, in short-lived pods that it deletes) and
# the sessions bucket settings (as the eraser role, read calls only).
#
#   bash agent-relay-doctor.sh                       # no flags needed
#   bash agent-relay-doctor.sh --since 6h            # log window (default 3h)
#   bash agent-relay-doctor.sh --workspace <id>      # else discovered from the Control DB
#   bash agent-relay-doctor.sh --namespace agent-relay --release agent-relay --context <ctx> --out <dir>
#
# Output: agent-relay-doctor-<time>/ and agent-relay-doctor-<time>.tgz with
#   summary.txt    one line per check: PASS/FAIL/WARN/N/A, diagnosis, fix
#   results.json   the same, machine-readable (id, status, title, diagnosis, fix, evidence)
#   evidence/      raw evidence (redacted: no secrets, no transcript content,
#                  AWS account ids replaced by <acct>)
# Exit code: 0 when no check FAILs, 1 otherwise, 2 on a usage error.
# Works with macOS bash 3.2 and Linux bash 4/5. Needs kubectl; helm and the aws
# CLI are optional (their checks become N/A).
# =============================================================================

# ---- EXPECTED RELEASE MANIFEST: update this block per release ---------------
EXPECT_RELEASE="2026.12.9 + relay-control include_stale fix + relay-webapp 00d5db54"
EXPECT_CHART="0.7.129"
# <image repository basename> <digest>
EXPECT_IMAGES="
sessions-pipeline    sha256:10848c5ea79c560da22de3a1b381310946f3ac98c8b2c302c54dbe14684c68c8
relaycast-self-host  sha256:33ada5ffc7984c5d3d145d8b8758f91ef8e126fe76f33d89de21c11775a9bd4d
relay-webapp         sha256:26a88b8645f481874bb93a6bed8d1f05d5713bfb1ee8e02a72d26711256f1996
relay-control        sha256:a0d6e0f9fe18e0a51de80522a56c71e13727ffe67428742f86edea5fd32478da
"
# <repository basename>|<digest>|<what is wrong>|<helm values key of its digest>
KNOWN_BAD_IMAGES="
relay-control|sha256:da548a1be9b4b9116fa9a6a7ef191a1fdf1f1f122f8db925b5b5986b8ca45a03|include_stale bug: agent-to-agent list_relay_agents gets 400 'Invalid agent list query' from relaycast|relay-control.image.digest
"
MIN_DESKTOP="2026.12.7"
CHART_OCI="oci://ghcr.io/agentworkforce/charts/agent-relay"
PG_IMAGE="ghcr.io/cloudnative-pg/postgresql:17-standard-trixie@sha256:ed6923f9ba2399cf9070379a353c710c29ced8a294be73986a2c3dae7e599ce3"
AWS_IMAGE="public.ecr.aws/aws-cli/aws-cli:2.22.35"
# ---- end of manifest ---------------------------------------------------------

# No set -e/-u: an unexpected empty value must turn into a check result, not end the run.
# The offline tests run it with -u (DOCTOR_STRICT=1) to catch mistakes.
[ "${DOCTOR_STRICT:-}" = 1 ] && set -u
# Pod wait: the pod's own 60s deadline plus slack for scheduling and image pull.
# DOCTOR_POD_WAIT/DOCTOR_POD_POLL exist only so the offline tests run fast.
POD_WAIT="${DOCTOR_POD_WAIT:-90}"; POD_POLL="${DOCTOR_POD_POLL:-2}"
umask 077
# Settings from an install kit's environment (HELM_CHART may be a local path,
# NAMESPACE/RELEASE another install's) are never used: only the flags below.
unset HELM_CHART CHART_VERSION HELM_EXTRA_VALUES VALUES NAMESPACE RELEASE WS SINCE NS OUT 2>/dev/null || true
export LC_ALL=C

NSP="agent-relay"; REL="agent-relay"; KCTX=""; WSID=""; SINCE_ARG="3h"; OUTDIR=""
usage() { sed -n '3,23p' "$0" | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
  case "$1" in
    --workspace) WSID="${2:-}"; shift 2 ;;
    --since) SINCE_ARG="${2:-}"; shift 2 ;;
    --namespace|-n) NSP="${2:-}"; shift 2 ;;
    --release) REL="${2:-}"; shift 2 ;;
    --context) KCTX="${2:-}"; shift 2 ;;
    --out) OUTDIR="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done
case "$SINCE_ARG" in *[!0-9smh]*|"") echo "--since takes a duration like 30m, 3h or 24h" >&2; exit 2 ;; esac
case "$WSID" in *[!0-9a-fA-F-]*) echo "--workspace takes a workspace id (uuid)" >&2; exit 2 ;; esac
case "$NSP$REL" in *[!a-z0-9.-]*) echo "--namespace/--release take Kubernetes names" >&2; exit 2 ;; esac

STAMP="$(date +%Y%m%d-%H%M%S)"
[ -n "$OUTDIR" ] || OUTDIR="."
B="$OUTDIR/agent-relay-doctor-$STAMP"
EV="$B/evidence"
mkdir -p "$EV" || { echo "cannot create $B" >&2; exit 2; }
TMPD="$(mktemp -d 2>/dev/null || mktemp -d -t ardoctor)"
RUN_ID="$(date +%s)$$"
RUN_ID="${RUN_ID: -10}"
RES="$TMPD/results.tsv"; : > "$RES"
PODS_STARTED=0
FINALIZED=0

say() { printf '%s\n' "$*" >&2; }

# ---- redaction --------------------------------------------------------------
# AWS account ids, credentials in URLs, bearer tokens and key=value secrets.
# A UUID whose last group is 12 digits is not an account id: a marker splits it first.
redact_stream() {
  sed -E \
    -e 's/([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9])([0-9]{11})/\1%UU%\2/g' \
    -e 's/([^0-9]|^)[0-9]{12}([^0-9]|$)/\1<acct>\2/g' \
    -e 's/([^0-9]|^)[0-9]{12}([^0-9]|$)/\1<acct>\2/g' \
    -e 's#([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@[:space:]"]*@#\1<redacted>@#g' \
    -e 's/([Bb]earer )[A-Za-z0-9._~+\/=-]+/\1<redacted>/g' \
    -e 's/(AKIA|ASIA)[A-Z0-9]{16}/<aws-key>/g' \
    -e 's/(([Pp]assword|[Ss]ecret|[Tt]oken|[Aa]pi[_-]?[Kk]ey|authorization|cookie)"?[[:space:]]*[:=][[:space:]]*"?)[^",[:space:]}]+/\1<redacted>/g' \
    -e 's/%UU%//g'
}
redact_file() { [ -f "$1" ] || return 0; redact_stream < "$1" > "$1.r" && mv "$1.r" "$1"; }

# ---- results ----------------------------------------------------------------
oneline() { printf '%s' "$*" | tr '\t\r\n' '   ' | redact_stream; }
# res <id> <PASS|FAIL|WARN|N/A> <title> <diagnosis> [fix] [evidence file]
res() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$(oneline "$3")" "$(oneline "$4")" "$(oneline "${5:-}")" "${6:-}" >> "$RES"
  printf '  %-5s %-24s %s\n' "$2" "$1" "$(oneline "$4")" >&2
}

status_of() { awk -F'\t' -v i="$1" '$1==i {s=$2} END {print s}' "$RES"; }

jesc() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"; s="${s//$'\t'/\\t}"; s="${s//$'\r'/}"
  printf '%s' "$s" | tr -d '\000-\010\013\014\016-\037'
}
# Kubernetes expands $(VAR) in env values and commands; $$ is a literal $.
kesc() { local s="$1"; printf '%s' "${s//\$/\$\$}"; }

# ---- portable time box (macOS has no timeout(1)) ------------------------------
tmo() { # tmo <seconds> <command...>
  local s="$1"; shift
  "$@" & local p=$!
  ( i=0; while [ "$i" -lt "$s" ] && kill -0 "$p" 2>/dev/null; do sleep 1; i=$((i+1)); done
    kill -TERM "$p" 2>/dev/null ) &
  local w=$!
  wait "$p"; local rc=$?
  kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
  return "$rc"
}

kraw() { if [ -n "$KCTX" ]; then kubectl --context="$KCTX" "$@"; else kubectl "$@"; fi; }
kc() { kraw --request-timeout=30s -n "$NSP" "$@"; }
hc() { if [ -n "$KCTX" ]; then helm --kube-context "$KCTX" -n "$NSP" "$@"; else helm -n "$NSP" "$@"; fi; }

# ---- cleanup: every pod this run created goes, even on Ctrl-C ----------------
cleanup_pods() {
  [ "$PODS_STARTED" = 1 ] || return 0
  kc delete pod -l "agent-relay-doctor/run=$RUN_ID" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
on_exit() {
  local rc=$?
  cleanup_pods
  if [ "$FINALIZED" = 0 ]; then   # stopped early: still leave a bundle
    res run.incomplete WARN "Run incomplete" "the doctor stopped early (exit $rc) before every check ran; results are partial" "send this bundle anyway"
    finalize
  fi
  rm -rf "$TMPD"
}
on_signal() {
  say ""; say "interrupted: deleting this run's pods and writing a partial bundle"
  cleanup_pods
  res run.interrupted WARN "Run interrupted" "Ctrl-C/TERM before every check ran; the results below are partial" "rerun: bash agent-relay-doctor.sh"
  finalize
  exit 130
}
trap on_exit EXIT
trap on_signal INT TERM

# ---- pods: short-lived, read-only, time-boxed at 60s -------------------------
# pod_start <name> <image> <profile psql|aws|probe> <serviceAccount or -> <script> <env spec>
# env spec: one per line, NAME=value (literal) or NAME<secret/key (secretKeyRef).
pod_start() {
  local name="$1" img="$2" prof="$3" sa="$4" script="$5" envspec="$6"
  local envj="" line n v sec key sc vol mounts automount cmd
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      *"<"*) n="${line%%<*}"; v="${line#*<}"; sec="${v%%/*}"; key="${v#*/}"
        envj="$envj{\"name\":\"$(jesc "$n")\",\"valueFrom\":{\"secretKeyRef\":{\"name\":\"$(jesc "$sec")\",\"key\":\"$(jesc "$key")\"}}}," ;;
      *) n="${line%%=*}"; v="${line#*=}"
        envj="$envj{\"name\":\"$(jesc "$n")\",\"value\":\"$(jesc "$(kesc "$v")")\"}," ;;
    esac
  done <<EOF
$envspec
EOF
  envj="[${envj%,}]"
  vol='[{"name":"tmp","emptyDir":{"sizeLimit":"16Mi"}}]'; mounts='[{"name":"tmp","mountPath":"/tmp"}]'
  automount=false
  case "$prof" in
    psql)
      sc='{"runAsNonRoot":true,"runAsUser":26,"runAsGroup":26,"seccompProfile":{"type":"RuntimeDefault"}}'
      vol='[{"name":"tmp","emptyDir":{"sizeLimit":"16Mi"}},{"name":"ca","configMap":{"name":"rds-ca"}}]'
      mounts='[{"name":"tmp","mountPath":"/tmp"},{"name":"ca","mountPath":"/ca","readOnly":true}]' ;;
    probe) sc='{"runAsNonRoot":true,"runAsUser":26,"runAsGroup":26,"seccompProfile":{"type":"RuntimeDefault"}}' ;;
    aws) sc='{"seccompProfile":{"type":"RuntimeDefault"}}'; automount=true ;;
  esac
  cmd="[\"bash\",\"-c\",\"$(jesc "$(kesc "$script")")\"]"
  local saj=""; [ "$sa" != "-" ] && saj="\"serviceAccountName\":\"$(jesc "$sa")\","
  cat > "$TMPD/$name.json" <<EOF
{"apiVersion":"v1","kind":"Pod","metadata":{"name":"$name","labels":{"app.kubernetes.io/name":"agent-relay-doctor","agent-relay-doctor/run":"$RUN_ID"}},
 "spec":{${saj}"restartPolicy":"Never","activeDeadlineSeconds":60,"terminationGracePeriodSeconds":1,"automountServiceAccountToken":$automount,
  "securityContext":$sc,"volumes":$vol,
  "containers":[{"name":"doctor","image":"$img","command":$cmd,"env":$envj,
   "resources":{"requests":{"cpu":"20m","memory":"64Mi"},"limits":{"memory":"256Mi"}},
   "securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}},
   "volumeMounts":$mounts}]}}
EOF
  PODS_STARTED=1
  if kc create -f "$TMPD/$name.json" >"$TMPD/$name.create" 2>&1; then
    date +%s > "$TMPD/$name.t0"; return 0
  fi
  return 1
}
# pod_collect <name> <outfile>: wait (60s box + pull/schedule slack), save logs, delete.
# Returns 0 when the pod Succeeded; writes the reason to <outfile>.why otherwise.
pod_collect() {
  local name="$1" out="$2" t0 now ph why=""
  t0="$(cat "$TMPD/$name.t0" 2>/dev/null || date +%s)"
  while :; do
    ph="$(kc get pod "$name" -o go-template='{{.status.phase}}{{range .status.containerStatuses}}{{with .state.waiting}} {{.reason}}{{end}}{{end}}' 2>/dev/null)"
    case "$ph" in
      Succeeded*) break ;;
      Failed*) why="pod failed (deadline or error)"; break ;;
      *ErrImagePull*|*ImagePullBackOff*|*InvalidImageName*) why="image $(kc get pod "$name" -o jsonpath='{.spec.containers[0].image}' 2>/dev/null) cannot be pulled (${ph#* })"; break ;;
      *CreateContainerConfigError*) why="container config error (a referenced Secret/key or ConfigMap is missing)"; break ;;
    esac
    now="$(date +%s)"
    if [ $((now - t0)) -ge "$POD_WAIT" ]; then why="no result within the 60s time box (phase ${ph:-unknown})"; break; fi
    sleep "$POD_POLL"
  done
  kc logs "$name" > "$out" 2>/dev/null || true
  kc delete pod "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if [ -n "$why" ]; then printf '%s\n' "$why" > "$out.why"; return 1; fi
  return 0
}
tag() { sed -n "s/^$1|//p" "$2" 2>/dev/null; }   # tag <TAG> <file>: values of TAG|... lines

secret_has_key() { # <secret> <key>
  kc get secret "$1" -o go-template='{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}' 2>/dev/null | grep -qx "$2"
}

finalize() {
  [ "$FINALIZED" = 0 ] || return 0
  FINALIZED=1
  local f n_fail n_warn n_pass n_na
  for f in "$EV"/* "$EV"/*/*; do [ -f "$f" ] && redact_file "$f"; done
  n_fail="$(awk -F'\t' '$2=="FAIL"' "$RES" | wc -l | tr -d ' ')"
  n_warn="$(awk -F'\t' '$2=="WARN"' "$RES" | wc -l | tr -d ' ')"
  n_pass="$(awk -F'\t' '$2=="PASS"' "$RES" | wc -l | tr -d ' ')"
  n_na="$(awk -F'\t' '$2=="N/A"' "$RES" | wc -l | tr -d ' ')"
  {
    echo "Agent Relay doctor  $(date -u +%FT%TZ)  (read-only; nothing was changed)"
    echo "context: $(oneline "${CTX_NAME:-?}")   namespace: $NSP   release: $REL   chart: ${CUR_CHART:-?}   window: $SINCE_ARG   workspace: ${WSID:-?}"
    echo "expected: $EXPECT_RELEASE (chart $EXPECT_CHART)"
    echo "RESULT: $n_fail FAIL, $n_warn WARN, $n_pass PASS, $n_na N/A"
    echo
    printf '%-5s %-24s %s\n' STATUS CHECK "DIAGNOSIS  (fix / next step on the line below)"
    for st in FAIL WARN N/A PASS; do
      awk -F'\t' -v s="$st" '$2==s {
        printf "%-5s %-24s %s: %s\n", $2, $1, $3, $4
        if ($5 != "") printf "      -> %s\n", $5 }' "$RES"
    done
    echo
    echo "Evidence: evidence/ (redacted). Machine-readable: results.json"
  } > "$B/summary.txt"
  {
    printf '{"tool":"agent-relay-doctor","generated":"%s","namespace":"%s","release":"%s","chart":"%s","expected_release":"%s","window":"%s","workspace":"%s",' \
      "$(date -u +%FT%TZ)" "$(jesc "$NSP")" "$(jesc "$REL")" "$(jesc "${CUR_CHART:-}")" "$(jesc "$EXPECT_RELEASE")" "$(jesc "$SINCE_ARG")" "$(jesc "${WSID:-}")"
    printf '"counts":{"FAIL":%s,"WARN":%s,"PASS":%s,"N/A":%s},"checks":[' "$n_fail" "$n_warn" "$n_pass" "$n_na"
    local first=1 id st ti di fx evf
    # \037 is not IFS whitespace, so empty fields do not collapse (tabs would)
    while IFS="$(printf '\037')" read -r id st ti di fx evf; do
      [ $first = 1 ] || printf ','; first=0
      printf '\n{"id":"%s","status":"%s","title":"%s","diagnosis":"%s","fix":"%s","evidence":"%s"}' \
        "$(jesc "$id")" "$(jesc "$st")" "$(jesc "$ti")" "$(jesc "$di")" "$(jesc "$fx")" "$(jesc "$evf")"
    done <<EOF
$(tr '\t' '\037' < "$RES")
EOF
    printf '\n]}\n'
  } > "$B/results.json"
  ( cd "$(dirname "$B")" && tar -czf "$(basename "$B").tgz" "$(basename "$B")" ) 2>/dev/null || true
  say ""
  cat "$B/summary.txt" >&2
  say ""
  say "Bundle: $B.tgz  (send this one file)"
}

# =============================================================================
say "agent-relay-doctor: read-only diagnostic, writing $B"

# ---- prerequisites ------------------------------------------------------------
HAVE_K=0; HAVE_HELM=0; HAVE_AWS=0; HAVE_NS=0; HAVE_REL=0
CTX_NAME=""; CUR_CHART=""; CUR_REV=""
if ! command -v kubectl >/dev/null 2>&1; then
  res pre.kubectl FAIL "kubectl" "kubectl is not installed, so nothing can be checked" "install kubectl and load the cluster's kubeconfig, then rerun"
else
  CTX_NAME="${KCTX:-$(kubectl config current-context 2>/dev/null)}"
  if kc get --raw /version >/dev/null 2>"$TMPD/reach.err" || kraw --request-timeout=30s version >/dev/null 2>>"$TMPD/reach.err"; then
    HAVE_K=1
    res pre.cluster PASS "Kubernetes API" "context $(oneline "$CTX_NAME") is reachable"
  else
    res pre.cluster FAIL "Kubernetes API" "context '$(oneline "$CTX_NAME")' is not reachable: $(head -1 "$TMPD/reach.err" | cut -c1-160)" "load the cluster's credentials (aws eks update-kubeconfig --name <cluster> --region <region>) and rerun"
  fi
fi
if [ "$HAVE_K" = 1 ]; then
  if kc get namespace "$NSP" >/dev/null 2>&1 || kc get deploy >/dev/null 2>&1; then HAVE_NS=1
  else res pre.namespace FAIL "Namespace" "namespace $NSP not found or not readable with this login" "rerun with --namespace <ns> (kubectl get ns)"; fi
fi
if command -v helm >/dev/null 2>&1; then HAVE_HELM=1; else
  res pre.helm N/A "helm" "helm is not installed: chart version and upgrade dry-run are not checked" "install helm 3 for the full check"; fi
if [ "$HAVE_NS" = 1 ] && [ "$HAVE_HELM" = 1 ]; then
  # helm 3 lists only deployed/failed releases without --all; helm 4 has no --all and lists all
  hc list -o json --filter "^$REL\$" > "$TMPD/helm-list.json" 2>/dev/null || true
  grep -q '"name"' "$TMPD/helm-list.json" || hc list --all -o json --filter "^$REL\$" > "$TMPD/helm-list.json" 2>/dev/null || true
  CUR_CHART="$(tr ',' '\n' < "$TMPD/helm-list.json" | sed -n "/\"name\":\"$REL\"/,/\"app_version\"/p" | sed -n 's/.*"chart":"\([^"]*\)".*/\1/p' | head -1)"
  CUR_REV="$(tr ',' '\n' < "$TMPD/helm-list.json" | sed -n "/\"name\":\"$REL\"/,/\"app_version\"/p" | sed -n 's/.*"revision":"*\([0-9]*\)"*.*/\1/p' | head -1)"
  REL_STATUS="$(tr ',' '\n' < "$TMPD/helm-list.json" | sed -n "/\"name\":\"$REL\"/,/\"app_version\"/p" | sed -n 's/.*"status":"\([^"]*\)".*/\1/p' | head -1)"
  hc history "$REL" --max 5 > "$EV/helm-history.txt" 2>&1 || true
  if [ -n "$CUR_CHART" ]; then
    HAVE_REL=1
    CUR_CHART="${CUR_CHART#agent-relay-}"
    if [ "$REL_STATUS" = deployed ]; then res pre.release PASS "Helm release" "$REL revision $CUR_REV is deployed (chart $CUR_CHART)" "" helm-history.txt
    else res pre.release FAIL "Helm release" "$REL revision $CUR_REV is '$REL_STATUS', not deployed" "see helm -n $NSP history $REL; a pending/failed release blocks upgrades: helm -n $NSP rollback $REL <last deployed revision>" helm-history.txt; fi
  else
    res pre.release N/A "Helm release" "no helm release '$REL' in $NSP (or no access to its Secrets)" "rerun with --release <name> (helm -n $NSP list)"
  fi
fi
if command -v aws >/dev/null 2>&1; then
  if tmo 20 aws sts get-caller-identity --output text >/dev/null 2>&1; then HAVE_AWS=1
  else res pre.aws N/A "aws CLI (operator)" "aws CLI present but has no working credentials here: RDS snapshot check skipped" "optional: export AWS_PROFILE=<profile for the install's account> and rerun"; fi
else
  res pre.aws N/A "aws CLI (operator)" "aws CLI not installed: RDS snapshot check skipped (the in-cluster S3 checks still run)" "optional: install the aws CLI"
fi

if [ "$HAVE_NS" != 1 ]; then finalize; n="$(awk -F'\t' '$2=="FAIL"' "$RES" | wc -l)"; [ "$n" -eq 0 ]; exit $?; fi

# ---- inventory ------------------------------------------------------------------
say "== inventory and health"
kc get deploy -o go-template='{{range .items}}{{.metadata.name}}{{"\t"}}{{.spec.replicas}}{{"\t"}}{{or .status.readyReplicas 0}}{{"\t"}}{{range .spec.template.spec.containers}}{{.image}} {{end}}{{"\n"}}{{end}}' > "$EV/deployments.tsv" 2>&1
kc get pods -o go-template='{{range .items}}{{.metadata.name}}{{"\t"}}{{.status.phase}}{{"\t"}}{{range .status.containerStatuses}}{{.name}}:ready={{.ready}},restarts={{.restartCount}},imageID={{.imageID}}{{with .state.waiting}},waiting={{.reason}}{{end}}{{with .lastState.terminated}},lastExit={{.reason}}{{end}} {{end}}{{"\n"}}{{end}}' > "$EV/pods.tsv" 2>&1
kc get jobs -o go-template='{{range .items}}{{.metadata.name}}{{"\t"}}active={{or .status.active 0}}{{"\t"}}succeeded={{or .status.succeeded 0}}{{"\t"}}failed={{or .status.failed 0}}{{"\t"}}start={{.status.startTime}}{{"\n"}}{{end}}' > "$EV/jobs.tsv" 2>&1
kc get events --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null | tail -40 > "$EV/warning-events.txt"

if [ "$HAVE_REL" = 1 ]; then
  if [ "$CUR_CHART" = "$EXPECT_CHART" ]; then res inv.chart PASS "Chart version" "agent-relay $CUR_CHART matches the expected release"
  else res inv.chart WARN "Chart version" "agent-relay $CUR_CHART is installed; this doctor expects $EXPECT_CHART ($EXPECT_RELEASE)" "if this is an older install, upgrade with the release's update guide; if newer, use the doctor shipped with that release"; fi
else
  res inv.chart N/A "Chart version" "helm release not readable (see pre.release/pre.helm)"
fi

INV_EV="deployments.tsv"
: > "$TMPD/inv-seen"
while IFS="$(printf '\t')" read -r dname _ _ imgs; do
  [ -n "$dname" ] || continue
  for img in $imgs; do
    repo="${img%%@*}"; repo="${repo%:*}"; base="${repo##*/}"
    dig=""; case "$img" in *@sha256:*) dig="${img#*@}" ;; esac
    exp="$(printf '%s\n' "$EXPECT_IMAGES" | awk -v b="$base" '$1==b {print $2}')"
    [ -n "$exp" ] || continue
    bad="$(printf '%s\n' "$KNOWN_BAD_IMAGES" | awk -F'|' -v b="$base" -v d="$dig" '$1==b && $2==d')"
    id="inv.$dname"
    if [ -n "$bad" ]; then
      why="$(printf '%s' "$bad" | cut -d'|' -f3)"; vkey="$(printf '%s' "$bad" | cut -d'|' -f4)"
      res "$id" FAIL "$dname image" "runs known-bad $base@${dig:7:12} ($why)" \
        "take a Control DB snapshot first, then: helm -n $NSP upgrade $REL $CHART_OCI --version ${CUR_CHART:-$EXPECT_CHART} --reuse-values --set-string $vkey=$exp --wait --timeout 15m   (rollback: helm -n $NSP rollback $REL ${CUR_REV:-<rev>} --wait)" "$INV_EV"
    elif [ -z "$dig" ]; then
      res "$id" WARN "$dname image" "image $img is not pinned by digest; expected $base@${exp:7:12}" "pin it: --set-string <component>.image.digest=$exp (see the release values.yaml)" "$INV_EV"
    elif [ "$dig" = "$exp" ]; then
      res "$id" PASS "$dname image" "$base@${dig:7:12} matches the expected release" "" "$INV_EV"
    else
      res "$id" WARN "$dname image" "$base@${dig:7:12} differs from the expected $base@${exp:7:12}" "if not deliberate, re-apply the release values (update guide); send this bundle if unsure" "$INV_EV"
    fi
    echo "$dname" >> "$TMPD/inv-seen"
  done
done < "$EV/deployments.tsv"
[ -s "$TMPD/inv-seen" ] || res inv.images N/A "Image digests" "no Deployment in $NSP runs an image from the expected manifest" "wrong namespace? rerun with --namespace"

# pods still running an image other than their Deployment's
# (a function, not inline: bash 3.2 can't parse a case statement inside $(...))
stale_pods() {
  local d want
  while IFS="$(printf '\t')" read -r d _ _ want; do
    want="${want%% *}"
    [ -n "$d" ] || continue
    case "$want" in *@sha256:*) ;; *) continue ;; esac
    awk -F'\t' -v d="$d" 'index($1, d"-")==1 && $2=="Running"' "$EV/pods.tsv" | grep -v -F "${want#*@}" | awk -F'\t' '{print $1}'
  done < "$EV/deployments.tsv"
}
STALE="$(stale_pods)"
if [ -n "$STALE" ]; then res inv.rollout WARN "Rollout" "pods still on an older image: $(echo "$STALE" | tr '\n' ' ')" "kubectl -n $NSP get pods; a rollout may be in progress or stuck (kubectl -n $NSP rollout status deploy/<name>)" pods.tsv
else res inv.rollout PASS "Rollout" "every running pod runs its Deployment's image" "" pods.tsv; fi

# ---- health ------------------------------------------------------------------
NOTREADY="$(awk -F'\t' '$2+0>0 && $3+0<$2+0 {printf "%s(%s/%s) ", $1, $3, $2}' "$EV/deployments.tsv")"
ZERO="$(awk -F'\t' '$2!="" && $2+0==0 {printf "%s ", $1}' "$EV/deployments.tsv")"
if [ -n "$NOTREADY" ]; then res health.deployments FAIL "Deployments ready" "not fully ready: $NOTREADY" "kubectl -n $NSP describe deploy <name>; kubectl -n $NSP logs deploy/<name> --tail=100" deployments.tsv
else res health.deployments PASS "Deployments ready" "every Deployment is fully ready${ZERO:+ (scaled to 0 on purpose: $ZERO)}" "" deployments.tsv; fi
CRASH="$(grep -E 'waiting=(CrashLoopBackOff|ImagePullBackOff|ErrImagePull|CreateContainerConfigError|CreateContainerError)' "$EV/pods.tsv" | awk -F'\t' '{print $1}' | grep -v '^agent-relay-doctor' | tr '\n' ' ')"
PENDING="$(awk -F'\t' '$2=="Pending" || $2=="Unknown" {print $1}' "$EV/pods.tsv" | tr '\n' ' ')"
RESTARTS="$(awk -F'\t' '$2=="Running"' "$EV/pods.tsv" | while IFS="$(printf '\t')" read -r p _ cs; do
  n="$(printf '%s' "$cs" | grep -o 'restarts=[0-9]*' | cut -d= -f2 | awk '{s+=$1} END{print s+0}')"
  [ "$n" -ge 3 ] && printf '%s(%s) ' "$p" "$n"; done)"
if [ -n "$CRASH" ]; then res health.pods FAIL "Pod health" "pods failing to start: $CRASH" "kubectl -n $NSP describe pod <name>; kubectl -n $NSP logs <name> --previous" pods.tsv
elif [ -n "$PENDING" ]; then res health.pods FAIL "Pod health" "pods Pending: $PENDING" "kubectl -n $NSP describe pod <name> (scheduling, volumes, image pulls)" pods.tsv
elif [ -n "$RESTARTS" ]; then res health.pods WARN "Pod health" "running, but restarted 3+ times: $RESTARTS" "kubectl -n $NSP logs <pod> --previous --tail=100" pods.tsv
else res health.pods PASS "Pod health" "all pods Running or Completed, no restart loops" "" pods.tsv; fi
NOWS="$(date -u +%s)"
JFAIL="$(awk -F'\t' '$4!="failed=0" && $3=="succeeded=0" && $2=="active=0" {print $1}' "$EV/jobs.tsv" | tr '\n' ' ')"
JSTUCK="$(awk -F'\t' '$2!="active=0" {print $1"\t"$5}' "$EV/jobs.tsv" | while IFS="$(printf '\t')" read -r j st; do
  st="${st#start=}"; t=""
  t="$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$st" +%s 2>/dev/null || date -u -d "$st" +%s 2>/dev/null || echo "")"
  [ -n "$t" ] && [ $((NOWS - t)) -gt 1800 ] && printf '%s ' "$j"; done)"
if [ -n "$JFAIL$JSTUCK" ]; then
  res health.jobs FAIL "Jobs" "${JFAIL:+failed: $JFAIL}${JSTUCK:+ running >30m: $JSTUCK}" "kubectl -n $NSP logs job/<name>; a failed migrate Job blocks the release: send this bundle" jobs.tsv
else res health.jobs PASS "Jobs" "no failed or stuck Jobs" "" jobs.tsv; fi

# ---- discover services, settings and secrets ------------------------------------
dep_named() { awk -F'\t' -v p="$1" '$1 ~ p {print $1; exit}' "$EV/deployments.tsv"; }
dep_by_image() { awk -F'\t' -v p="$1" '$4 ~ p {print $1; exit}' "$EV/deployments.tsv"; }
D_RC="$(dep_by_image '/relay-control[@:]')"; D_CAST="$(dep_by_image '/relaycast-self-host[@:]')"; D_WEB="$(dep_by_image '/relay-webapp[@:]')"
D_INGEST="$(dep_named 'ingest-edge$')"; D_READ="$(dep_named 'read-api$')"; D_SEARCH="$(dep_named 'search-indexer$')"
envval() { # <deploy> <ENV NAME>: a literal env value (never a Secret)
  kc get deploy "$1" -o go-template="{{range .spec.template.spec.containers}}{{range .env}}{{if eq .name \"$2\"}}{{with .value}}{{.}}{{end}}{{end}}{{end}}{{end}}" 2>/dev/null | head -1
}
D_ERASE=""
while IFS="$(printf '\t')" read -r d _; do
  [ -n "$d" ] && [ -n "$(envval "$d" SESSION_ERASE_AWS_ROLE_ARN)" ] && { D_ERASE="$d"; break; }
done < "$EV/deployments.tsv"
HAVE_CA=0; kc get configmap rds-ca >/dev/null 2>&1 && HAVE_CA=1

CDB_SECRET="agent-relay-secrets"; CDB_KEY=""
for k in database-migrations-url database-owner-url; do secret_has_key "$CDB_SECRET" "$k" && { CDB_KEY="$k"; break; }; done
SDB_SECRET="agent-relay-secrets"; SDB_KEY=""
for k in HOOPDB_MIGRATION_URL hoopdb-migration-url HOOPDB_URL; do secret_has_key "$SDB_SECRET" "$k" && { SDB_KEY="$k"; break; }; done

PGENV="PGSSLMODE=verify-full
PGSSLROOTCERT=/ca/ca.crt
PGCONNECT_TIMEOUT=15
PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=15000
PGAPPNAME=agent-relay-doctor
HOME=/tmp"

# ---- start every pod now (they run in parallel), collect them below ------------
say "== starting read-only check pods (60s each)"
read -r -d '' CDB_SCRIPT <<'EOS'
set -u
q() { psql "$U" -X -A -t -F '|' -v ON_ERROR_STOP=1 -c "$1" 2>&1; }
echo "HOST|$(printf '%s' "$U" | sed -E 's#^[a-z]+://([^@]*@)?([^:/?]+).*#\2#')"
r="$(q "SELECT current_setting('server_version_num')")" || { echo "ERROR|$(printf '%s' "$r" | head -1 | cut -c1-200)"; echo DONE; exit 0; }
echo "SERVER|$r"
q "SELECT 'LEDGER|' || count(*) || '|' || coalesce(max(name), 'none') FROM control_schema_migrations" | sed 's/^ERROR:/ERROR|/'
q "SELECT 'M0113|' || count(*) FROM control_schema_migrations WHERE name LIKE '0113%'" | sed 's/^ERROR:/ERROR|/'
q "SELECT 'FLOW|' || count(*) FROM (VALUES (to_regclass('public.flow_repository_allowlists')),(to_regclass('public.flow_repository_tokens')),(to_regclass('public.flow_repository_run_revocations'))) t(r) WHERE r IS NOT NULL"
q "SELECT 'CORE|' || count(*) FROM (VALUES (to_regclass('public.workspaces')),(to_regclass('public.users')),(to_regclass('public.integration_connections'))) t(r) WHERE r IS NOT NULL"
q "SELECT 'WS|' || id FROM workspaces ORDER BY 1 LIMIT 50" | grep '^WS|'
echo DONE
EOS
read -r -d '' SDB_SCRIPT <<'EOS'
set -u
q() { psql "$U" -X -A -t -F '|' -v ON_ERROR_STOP=1 -c "$1" 2>&1; }
fail() { echo "ERROR|$(printf '%s' "$1" | tr '\n' ' ' | cut -c1-200)"; echo DONE; exit 0; }
r="$(q "SELECT coalesce((SELECT CASE WHEN rolcanlogin THEN 'login' ELSE 'nologin' END FROM pg_catalog.pg_roles WHERE rolname = 'bulls96_digest_narrative'), 'absent')")" || fail "$r"
echo "DIGEST_ROLE|$r"
count() { e="$(q "SELECT to_regclass('$2') IS NOT NULL")" || { echo "$1|error"; return 0; }
  if [ "$e" != t ]; then echo "$1|absent"; return 0; fi
  n="$(q "$3")" || { echo "$1|error $(printf '%s' "$n" | head -1 | cut -c1-120)"; return 0; }; echo "$1|$n"; }
count BRIEF_LIVE sessions.session_brief_document_control "SELECT count(*) FROM sessions.session_brief_document_control WHERE live"
count NARRATIVES sessions.daily_digest_narratives "SELECT count(*) FROM sessions.daily_digest_narratives"
count COLLISIONS sessions.session_index "SELECT count(*) FROM (SELECT i.org_id, i.workspace_id, i.id FROM (SELECT org_id, workspace_id, harness, session_id AS id FROM sessions.session_index UNION ALL SELECT org_id, workspace_id, harness, canonical_session_id FROM sessions.session_index WHERE canonical_session_id IS NOT NULL) i GROUP BY 1, 2, 3 HAVING count(DISTINCT i.harness) > 1) c"
count MODE sessions.operator_erase_install_mode "SELECT coalesce(string_agg(DISTINCT mode::text, ','), 'none') FROM sessions.operator_erase_install_mode"
e="$(q "SELECT to_regclass('sessions.session_erasure_receipts') IS NOT NULL")"
if [ "$e" = t ]; then
  q "SELECT 'REC|' || status || '|' || coalesce(failure::text, '-') || '|' || count(*) || '|' || coalesce(to_char(max(requested_at) AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"'), '-') FROM sessions.session_erasure_receipts GROUP BY status, failure ORDER BY max(requested_at) DESC NULLS LAST LIMIT 40" | sed 's/^ERROR:/ERROR|/'
  q "SELECT 'RWS|' || workspace_id || '|' || status || '|' || count(*) FROM sessions.session_erasure_receipts GROUP BY workspace_id, status ORDER BY 1 LIMIT 100" | sed 's/^ERROR:/ERROR|/'
else echo "REC_TABLE|absent"; fi
q "SELECT 'SWS|' || workspace_id || '|' || count(*) FROM sessions.session_index GROUP BY workspace_id ORDER BY 2 DESC LIMIT 20" | grep '^SWS|'
echo DONE
EOS
read -r -d '' PROBE_SCRIPT <<'EOS'
set -u
get() { # name host port path (plain HTTP over bash /dev/tcp: no curl in the image)
  r="$(timeout 10 bash -c 'exec 3<>"/dev/tcp/$0/$1" || exit 7; printf "GET %s HTTP/1.0\r\nHost: %s\r\nUser-Agent: agent-relay-doctor\r\nConnection: close\r\n\r\n" "$2" "$0" >&3; head -1 <&3' "$2" "$3" "$4" 2>&1 | tr -d '\r' | head -1)"
  echo "HTTP|$1|http://$2:$3$4|${r:-no answer}"
}
for t in $TARGETS; do IFS=',' read -r n h p path <<<"$t"; get "$n" "$h" "$p" "$path"; done
echo DONE
EOS
read -r -d '' S3_SCRIPT <<'EOS'
set -u
t() { n="$1"; shift; out="$("$@" 2>&1)"; rc=$?
  if [ $rc -eq 0 ]; then echo "CHK|PASS|$n"; else echo "CHK|FAIL|$n|$(printf '%s' "$out" | grep -o -E '\([A-Za-z]+\)[^.]*' | head -1 | cut -c1-160)"; fi; }
echo "POD_ID|$(aws sts get-caller-identity --query Arn --output text 2>&1 | grep . | head -1)"
C="$(aws sts assume-role --role-arn "$ROLE" --role-session-name agent-relay-doctor --duration-seconds 900 --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text 2>&1)" \
  || { echo "ASSUME|FAIL|$(printf '%s' "$C" | tail -1 | cut -c1-200)"; echo DONE; exit 0; }
echo "ASSUME|PASS"
AWS_ACCESS_KEY_ID="$(printf '%s' "$C" | awk '{print $1}')"; AWS_SECRET_ACCESS_KEY="$(printf '%s' "$C" | awk '{print $2}')"; AWS_SESSION_TOKEN="$(printf '%s' "$C" | awk '{print $3}')"
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
unset C AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE AWS_WEB_IDENTITY_TOKEN_FILE AWS_ROLE_ARN
echo "ERASER_ID|$(aws sts get-caller-identity --query Arn --output text 2>&1 | grep . | head -1)"
t "s3:GetBucketVersioning" aws s3api get-bucket-versioning --bucket "$BUCKET" --region "$REGION"
out="$(aws s3api get-bucket-lifecycle-configuration --bucket "$BUCKET" --region "$REGION" --query "Rules[?Status=='Enabled' && (Expiration!=null || NoncurrentVersionExpiration!=null)].[ID, Filter.Prefix || Filter.And.Prefix || Prefix || '']" --output text 2>&1)"; rc=$?
if [ $rc -eq 0 ]; then echo "CHK|PASS|s3:GetLifecycleConfiguration"; printf '%s\n' "$out" | grep -v '^None$' | grep . | sed 's/^/LIFECYCLE_EXPIRING|/' | tr '\t' '|'
elif printf '%s' "$out" | grep -q NoSuchLifecycleConfiguration; then echo "CHK|PASS|s3:GetLifecycleConfiguration"; echo "LIFECYCLE|none"
else echo "CHK|FAIL|s3:GetLifecycleConfiguration|$(printf '%s' "$out" | grep -o -E '\([A-Za-z]+\)[^.]*' | head -1)"; fi
t "s3:GetEncryptionConfiguration" aws s3api get-bucket-encryption --bucket "$BUCKET" --region "$REGION"
for p in "$ROOT/" "$ROOT/.admission-inbox/" "$ROOT/.upload-inbox/"; do
  t "s3:ListBucketVersions prefix=$p" aws s3api list-object-versions --bucket "$BUCKET" --region "$REGION" --prefix "$p" --max-items 1 --query 'length(Versions || `[]`)'
done
echo "VERSIONING|$(aws s3api get-bucket-versioning --bucket "$BUCKET" --region "$REGION" --query Status --output text 2>&1 | grep . | head -1)"
e="$(aws s3api get-bucket-encryption --bucket "$BUCKET" --region "$REGION" --query 'ServerSideEncryptionConfiguration.Rules[].ApplyServerSideEncryptionByDefault.SSEAlgorithm' --output text 2>&1)"
if printf '%s' "$e" | grep -q ServerSideEncryptionConfigurationNotFound; then e=none; fi
echo "ENCRYPTION|$(printf '%s' "$e" | grep . | head -1)"
o="$(aws s3api get-object-lock-configuration --bucket "$BUCKET" --region "$REGION" --query 'ObjectLockConfiguration.[ObjectLockEnabled, Rule.DefaultRetention.Mode, Rule.DefaultRetention.Days, Rule.DefaultRetention.Years]' --output text 2>&1)"
if printf '%s' "$o" | grep -q ObjectLockConfigurationNotFound; then o=none; fi
echo "OBJECT_LOCK|$(printf '%s' "$o" | grep . | head -1 | tr '\t' ' ')"
echo DONE
EOS

POD_CDB=""; POD_SDB=""; POD_PROBE=""; POD_S3=""
CDB_WHY=""; SDB_WHY=""; S3_WHY=""
if [ "$HAVE_CA" != 1 ]; then CDB_WHY="ConfigMap rds-ca is missing (the doctor verifies TLS to the database and never falls back)"; SDB_WHY="$CDB_WHY"; fi
[ -z "$CDB_WHY" ] && [ -z "$CDB_KEY" ] && CDB_WHY="agent-relay-secrets has neither database-migrations-url nor database-owner-url (the runtime login cannot read control_schema_migrations)"
[ -z "$SDB_WHY" ] && [ -z "$SDB_KEY" ] && SDB_WHY="agent-relay-secrets has no HOOPDB_MIGRATION_URL (the sessions database owner login)"
if [ -z "$CDB_WHY" ]; then
  POD_CDB="agent-relay-doctor-cdb-$RUN_ID"
  pod_start "$POD_CDB" "$PG_IMAGE" psql - "$CDB_SCRIPT" "$PGENV
U<$CDB_SECRET/$CDB_KEY" || { CDB_WHY="cannot create a pod: $(head -1 "$TMPD/$POD_CDB.create")"; POD_CDB=""; }
fi
if [ -z "$SDB_WHY" ]; then
  POD_SDB="agent-relay-doctor-sdb-$RUN_ID"
  pod_start "$POD_SDB" "$PG_IMAGE" psql - "$SDB_SCRIPT" "$PGENV
U<$SDB_SECRET/$SDB_KEY" || { SDB_WHY="cannot create a pod: $(head -1 "$TMPD/$POD_SDB.create")"; POD_SDB=""; }
fi
TARGETS=""
svc_port() { kc get svc "$1" -o jsonpath='{.spec.ports[0].port}' 2>/dev/null; }
probe_path() { kc get deploy "$1" -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.httpGet.path}' 2>/dev/null; }
for pair in "api:$D_RC:/readyz" "site:$D_WEB:/healthz" "cast:$D_CAST:/health" "ingest:$D_INGEST:/readyz"; do
  n="${pair%%:*}"; rest="${pair#*:}"; d="${rest%%:*}"; dp="${rest#*:}"
  [ -n "$d" ] || continue
  p="$(svc_port "$d")"; [ -n "$p" ] || continue
  pp="$(probe_path "$d")"; [ -n "$pp" ] || pp="$dp"
  TARGETS="$TARGETS $n,$d.$NSP.svc.cluster.local,$p,$pp"
done
if [ -n "$TARGETS" ]; then
  POD_PROBE="agent-relay-doctor-http-$RUN_ID"
  pod_start "$POD_PROBE" "$PG_IMAGE" probe - "$PROBE_SCRIPT" "TARGETS=$TARGETS" || POD_PROBE=""
fi
if [ -n "$D_ERASE" ]; then
  E_SA="$(kc get deploy "$D_ERASE" -o jsonpath='{.spec.template.spec.serviceAccountName}' 2>/dev/null)"
  E_ROLE="$(envval "$D_ERASE" SESSION_ERASE_AWS_ROLE_ARN)"; E_BUCKET="$(envval "$D_ERASE" SESSION_ERASE_S3_BUCKET)"
  E_REGION="$(envval "$D_ERASE" SESSION_ERASE_S3_REGION)"; E_ROOT="$(envval "$D_ERASE" SESSION_ERASE_KEY_ROOT)"
  if [ -z "$E_ROLE" ] || [ -z "$E_BUCKET" ] || [ -z "$E_REGION" ]; then
    S3_WHY="$D_ERASE has SESSION_ERASE_AWS_ROLE_ARN but no literal bucket/region env"
  else
    POD_S3="agent-relay-doctor-s3-$RUN_ID"
    pod_start "$POD_S3" "$AWS_IMAGE" aws "${E_SA:-default}" "$S3_SCRIPT" "ROLE=$E_ROLE
BUCKET=$E_BUCKET
REGION=$E_REGION
ROOT=${E_ROOT:-96bulls}
AWS_PAGER=
HOME=/tmp" || { S3_WHY="cannot create a pod: $(head -1 "$TMPD/$POD_S3.create")"; POD_S3=""; }
  fi
else
  S3_WHY="no Deployment carries SESSION_ERASE_AWS_ROLE_ARN: byte erase (S3 as the eraser role) is not configured"
fi

# ---- logs (while the pods run) -------------------------------------------------
say "== reading logs (last $SINCE_ARG)"
mkdir -p "$EV/logs"
dep_selector() { kc get deploy "$1" -o go-template='{{range $k, $v := .spec.selector.matchLabels}}{{$k}}={{$v}},{{end}}' 2>/dev/null | sed 's/,$//'; }
fetch_logs() { # <deploy> -> $TMPD/logs-<deploy>.txt (raw, never copied to the bundle whole)
  local d="$1" sel f="$TMPD/logs-$1.txt"
  : > "$f"; [ -n "$d" ] || return 1
  sel="$(dep_selector "$d")"
  if [ -n "$sel" ]; then
    tmo 60 kraw --request-timeout=60s -n "$NSP" logs -l "$sel" --all-containers --since="$SINCE_ARG" --tail=-1 --max-log-requests=10 > "$f" 2>/dev/null || true
  else
    tmo 60 kraw --request-timeout=60s -n "$NSP" logs "deploy/$d" --all-containers --since="$SINCE_ARG" > "$f" 2>/dev/null || true
  fi
  # Node prints objects over several lines: join continuation lines into one record.
  awk '/^[[:space:]}\]]/ { r = r " " $0; next } { if (r != "") print r; r = $0 } END { if (r != "") print r }' "$f" > "$f.j" && mv "$f.j" "$f"
  return 0
}
cnt() { local n; n="$(grep -c -E "$1" "$2" 2>/dev/null)"; echo "${n:-0}"; }
keep() { # keep <pattern> <src> <evidence name>: matched lines, cut to 400 chars, last 200
  grep -E "$1" "$2" 2>/dev/null | cut -c1-400 | tail -200 > "$EV/logs/$3"
}
for d in "$D_RC" "$D_CAST" "$D_INGEST" "$D_READ" "$D_SEARCH"; do [ -n "$d" ] && fetch_logs "$d"; done

# -- ingest (uploads) and desktop clients
if [ -z "$D_INGEST" ]; then
  res ingest.uploads N/A "Uploads (ingest)" "no ingest-edge Deployment found"
  res desktop.clients N/A "Desktop clients seen" "no ingest-edge Deployment found"
else
  L="$TMPD/logs-$D_INGEST.txt"
  grep -F '"route":' "$L" | grep -v -F '"route":"operator.session_erase"' > "$TMPD/up.txt"
  awk '{ r=""; s=""; o=""
    if (match($0, /"route":"[^"]*"/)) r=substr($0, RSTART+9, RLENGTH-10)
    if (match($0, /"status":[0-9]+/)) s=substr($0, RSTART+9, RLENGTH-9)
    if (match($0, /"outcome":"[^"]*"/)) o=substr($0, RSTART+11, RLENGTH-12)
    print r" "s" "o }' "$TMPD/up.txt" | sort | uniq -c | sort -rn > "$EV/ingest-outcomes.txt"
  grep -o -E '"client_version":"[^"]*"|"client_os":"[^"]*"' "$TMPD/up.txt" | paste - - 2>/dev/null | sed -E 's/"client_(version|os)"://g; s/"//g' | sort | uniq -c | sort -rn > "$EV/desktop-clients.txt"
  NUP="$(wc -l < "$TMPD/up.txt" | tr -d ' ')"
  NACC="$(cnt '"outcome":"accepted"' "$TMPD/up.txt")"
  NREF="$(grep -c -E '"status":4[0-9][0-9]' "$TMPD/up.txt" 2>/dev/null)"; NREF="${NREF:-0}"
  LAST="$(grep -E '"outcome":"accepted"|"status":4[0-9][0-9]' "$TMPD/up.txt" | tail -1)"
  TOPREF="$(grep -E '"status":4[0-9][0-9]' "$TMPD/up.txt" | grep -o '"outcome":"[^"]*"' | sort | uniq -c | sort -rn | head -3 | awk '{gsub(/"outcome":|"/, "", $2); printf "%s x%s ", $2, $1}')"
  if [ "$NUP" -eq 0 ]; then res ingest.uploads N/A "Uploads (ingest)" "no uploads in the last $SINCE_ARG" "upload a session from Agent Relay Desktop, then rerun" ingest-outcomes.txt
  elif printf '%s' "$LAST" | grep -q '"status":4'; then
    res ingest.uploads FAIL "Uploads (ingest)" "latest upload refused; accepted=$NACC refused=$NREF ($TOPREF)" \
      "invalid_token: on that computer, Agent Relay Desktop > sign out, sign in, Settings > Retry uploads; other reasons: send this bundle" ingest-outcomes.txt
  elif [ "$NREF" -gt 0 ]; then res ingest.uploads WARN "Uploads (ingest)" "latest upload accepted; earlier refusals: $NREF ($TOPREF), accepted=$NACC" "none if the refusing computer has since re-signed in" ingest-outcomes.txt
  else res ingest.uploads PASS "Uploads (ingest)" "accepted=$NACC, no refusals" "" ingest-outcomes.txt; fi
  if [ ! -s "$EV/desktop-clients.txt" ]; then res desktop.clients N/A "Desktop clients seen" "no client_version in ingest logs in the last $SINCE_ARG" "" desktop-clients.txt
  else
    OLD="$(awk -v min="$MIN_DESKTOP" '
      function lt(a, b,   x, y, i, n) { n = split(a, x, /[.-]/); split(b, y, /[.-]/)
        for (i = 1; i <= 3; i++) { if (x[i]+0 < y[i]+0) return 1; if (x[i]+0 > y[i]+0) return 0 } return 0 }
      { if (lt($2, min)) printf "%s(%s, x%s) ", $2, $3, $1 }' "$EV/desktop-clients.txt")"
    SEEN="$(awk '{printf "%s/%s x%s ", $2, $3, $1}' "$EV/desktop-clients.txt" | cut -c1-200)"
    if [ -n "$OLD" ]; then res desktop.clients WARN "Desktop clients seen" "below $MIN_DESKTOP: $OLD" "update Agent Relay Desktop on those computers to $MIN_DESKTOP or later (Settings > Check for updates)" desktop-clients.txt
    else res desktop.clients PASS "Desktop clients seen" "all at $MIN_DESKTOP or later: $SEEN" "" desktop-clients.txt; fi
  fi
fi

# -- read API 501s
if [ -z "$D_READ" ]; then
  res readapi.agent-search N/A "Session reads: agent search" "no read-api Deployment found"
else
  L="$TMPD/logs-$D_READ.txt"
  {
    for r in agent_filter_not_ready turns_canonical_deadline catalog_canonical_deadline timing_canonical_deadline output_backfill_incomplete; do
      printf '%-30s %s\n' "$r" "$(cnt "\"reason\":\"$r\"" "$L")"; done
    printf '%-30s %s\n' "served (turns/catalog/timing)" "$(cnt '"reason":"(turns|catalog|timing)_served"' "$L")"
    echo "--- all 501 reasons"
    grep -E '"status":501' "$L" | grep -o '"reason":"[^"]*"' | sort | uniq -c | sort -rn
  } > "$EV/read-api-reasons.txt"
  NREAD="$(cnt '"reason":"[a-z_]+"' "$L")"; A="$(cnt '"reason":"agent_filter_not_ready"' "$L")"
  DL="$(cnt '_canonical_deadline' "$L")"; SV="$(cnt '"reason":"(turns|catalog|timing)_served"' "$L")"; O="$(cnt '"reason":"output_backfill_incomplete"' "$L")"
  if [ "$NREAD" -eq 0 ]; then
    for c in agent-search deadlines backfill; do res "readapi.$c" N/A "Session reads: $c" "no session reads in the last $SINCE_ARG" "open a few sessions in the web app, then rerun" read-api-reasons.txt; done
  else
    if [ "$A" -gt 0 ]; then res readapi.agent-search FAIL "Session reads: agent search" "$A refusals 501 agent_filter_not_ready: agent search was never activated" "run the one-time agent search activation (install guide: 'Turn on agent search', native-agent-catalog-activation --plan, then --apply)" read-api-reasons.txt
    else res readapi.agent-search PASS "Session reads: agent search" "no agent_filter_not_ready; served=$SV" "" read-api-reasons.txt; fi
    if [ "$DL" -gt 0 ]; then res readapi.deadlines WARN "Session reads: deadlines" "read deadlines=$DL, served=$SV (slow first reads; a retry works)" "if it persists, send this bundle (canonical read scope/latency)" read-api-reasons.txt
    else res readapi.deadlines PASS "Session reads: deadlines" "no canonical read deadlines; served=$SV" "" read-api-reasons.txt; fi
    if [ "$O" -gt 0 ]; then res readapi.backfill WARN "Session reads: output backfill" "output_backfill_incomplete x$O (finishes on its own)" "rerun later; if it does not clear in a day, send this bundle" read-api-reasons.txt
    else res readapi.backfill PASS "Session reads: output backfill" "output views served" "" read-api-reasons.txt; fi
  fi
fi

# -- relay-control
if [ -z "$D_RC" ]; then
  for c in list-agents attestation smtp oidc; do res "rc.$c" N/A "relay-control: $c" "no relay-control Deployment found"; done
else
  L="$TMPD/logs-$D_RC.txt"
  L400="$(grep -E 'relay operation failed' "$L" | grep -c -E "list_agents.*400|400.*list_agents")"
  INV="$(cnt 'Invalid agent list query' "$L")"
  keep 'relay operation failed|relay tool failed|Invalid agent list query' "$L" relay-control-relay-failures.txt
  RC_IMG_BAD=0; [ "$(status_of "inv.$D_RC")" = FAIL ] && RC_IMG_BAD=1
  if [ "$L400" -gt 0 ] || [ "$INV" -gt 0 ]; then
    res rc.list-agents FAIL "relay-control: agent list" "list_agents 400 x$L400, 'Invalid agent list query' x$INV in $SINCE_ARG: agent-to-agent lookups fail" \
      "$( [ $RC_IMG_BAD = 1 ] && echo "upgrade relay-control to the fixed image (see inv.$D_RC)" || echo "send this bundle (relay-control is on the expected image)")" logs/relay-control-relay-failures.txt
  elif [ $RC_IMG_BAD = 1 ]; then
    res rc.list-agents WARN "relay-control: agent list" "no list_agents 400 in $SINCE_ARG, but the image has the include_stale bug: it fails as soon as an agent lists the roster" "upgrade relay-control (see inv.$D_RC)" logs/relay-control-relay-failures.txt
  else res rc.list-agents PASS "relay-control: agent list" "no list_agents 400 / 'Invalid agent list query' in $SINCE_ARG" "" logs/relay-control-relay-failures.txt; fi
  grep -F 'attestation handoff take' "$L" | grep -o -E "outcome: '[a-z_]+'|tool: '[a-z_]+'|\"outcome\":\"[a-z_]+\"" | paste - - 2>/dev/null | sort | uniq -c | sort -rn > "$EV/relay-control-attestation.txt"
  AH="$(grep -F 'attestation handoff take' "$L" | grep -c -E "outcome: 'hit'|\"outcome\":\"hit\"")"
  AM="$(grep -F 'attestation handoff take' "$L" | grep -c -E "outcome: '(miss|miss_after_wait|unattested|verify_failed|error|unbound)'|\"outcome\":\"(miss|miss_after_wait|unattested|verify_failed|error|unbound)\"")"
  if [ $((AH + AM)) -eq 0 ]; then res rc.attestation N/A "relay-control: chat identity" "no attested chat tool calls in $SINCE_ARG" "send one agent-to-agent message from a new Claude chat, then rerun" relay-control-attestation.txt
  elif [ "$AM" -eq 0 ]; then res rc.attestation PASS "relay-control: chat identity" "identity proven on every call (hit x$AH)" "" relay-control-attestation.txt
  elif [ "$AH" -gt 0 ]; then res rc.attestation WARN "relay-control: chat identity" "hit x$AH, miss/unattested x$AM" "on the computers that miss: update Agent Relay Desktop, keep its background service on, open a new chat" relay-control-attestation.txt
  else res rc.attestation FAIL "relay-control: chat identity" "every attested call missed its proof (miss/unattested x$AM): 'can't verify this chat's identity'" "on that computer: Agent Relay Desktop $MIN_DESKTOP+, background service ON, then a NEW Claude chat" relay-control-attestation.txt; fi
  S535="$(cnt '535[ -]5\.7|535 Authentication|Invalid login: 535' "$L")"
  keep '535[ -]5\.7|535 Authentication|smtp|SMTP' "$L" relay-control-smtp.txt
  SMTPON="$(grep -o -E 'smtp: (true|false)' "$L" | tail -1)"
  if [ "$S535" -gt 0 ]; then res rc.smtp FAIL "relay-control: email (SMTP)" "SMTP login rejected (535) x$S535" "update the SMTP password in relay-control's Secret (helm values relay-control.smtp), then kubectl -n $NSP rollout restart deploy/$D_RC" logs/relay-control-smtp.txt
  elif [ "$SMTPON" = "smtp: false" ]; then res rc.smtp N/A "relay-control: email (SMTP)" "SMTP is not configured (email sign-in links and invites are off)" "" logs/relay-control-smtp.txt
  else res rc.smtp PASS "relay-control: email (SMTP)" "no SMTP login failures in $SINCE_ARG" "" logs/relay-control-smtp.txt; fi
  grep -i -E 'oidc|openid|id_token|issuer' "$L" | grep -i -E 'error|fail|invalid|denied|mismatch|expired' > "$TMPD/oidc.txt"
  cut -c1-400 "$TMPD/oidc.txt" | tail -100 > "$EV/logs/relay-control-oidc.txt"
  NO="$(wc -l < "$TMPD/oidc.txt" | tr -d ' ')"
  if [ "$NO" -gt 0 ]; then res rc.oidc WARN "relay-control: OIDC sign-in" "$NO OIDC error lines in $SINCE_ARG" "read evidence/logs/relay-control-oidc.txt; check the IdP app's redirect URI, client secret and issuer" logs/relay-control-oidc.txt
  else res rc.oidc PASS "relay-control: OIDC sign-in" "no OIDC errors in $SINCE_ARG" "" logs/relay-control-oidc.txt; fi
fi

# -- relaycast
if [ -z "$D_CAST" ]; then res relaycast.errors N/A "relaycast" "no relaycast Deployment found"
else
  L="$TMPD/logs-$D_CAST.txt"
  RNF="$(cnt 'Route not found' "$L")"; IAL="$(cnt 'Invalid agent list query' "$L")"
  R4="$(grep -c -E '"status":4[0-9][0-9]|status[=: ]4[0-9][0-9]| 4[0-9][0-9] ' "$L" 2>/dev/null)"; R4="${R4:-0}"
  MIGF="$(grep -c -E '^database is not migrated' "$L" 2>/dev/null)"; MIGF="${MIGF:-0}"
  keep 'Route not found|Invalid agent list query|"status":4[0-9][0-9]|status[=: ]4[0-9][0-9]|FAIL |not migrated|error' "$L" relaycast-4xx.txt
  if [ "$IAL" -gt 0 ]; then res relaycast.errors FAIL "relaycast: 4xx" "'Invalid agent list query' x$IAL (relay-control sends include_stale)" "upgrade relay-control (see inv.$D_RC)" logs/relaycast-4xx.txt
  elif [ "$RNF" -gt 0 ] || [ "$R4" -gt 20 ]; then res relaycast.errors WARN "relaycast: 4xx" "route not found x$RNF, 4xx lines x$R4" "read evidence/logs/relaycast-4xx.txt (a client on an older or newer API)" logs/relaycast-4xx.txt
  else res relaycast.errors PASS "relaycast: 4xx" "no route-not-found or agent-list refusals (4xx lines: $R4; startup migration waits: $MIGF)" "" logs/relaycast-4xx.txt; fi
fi

# -- search indexer
if [ -z "$D_SEARCH" ]; then res search.indexer N/A "Search indexer" "no search-indexer Deployment found"
else
  L="$TMPD/logs-$D_SEARCH.txt"
  S403="$(cnt 'security_exception|"status":403|403 Forbidden|no permissions for' "$L")"
  SERR="$(cnt '"level":"error"|opensearch.*(error|fail)|"failed":[1-9]' "$L")"
  keep 'security_exception|"status":403|403 Forbidden|no permissions for|"level":"(error|warn)"|"failed":[1-9]' "$L" search-indexer-errors.txt
  if [ "$S403" -gt 0 ]; then res search.indexer FAIL "Search indexer" "OpenSearch refused the indexer (403/security_exception x$S403)" "map the indexer's IAM role to its OpenSearch role (scripts/selfhost/opensearch-roles.sh), then rerun" logs/search-indexer-errors.txt
  elif [ "$SERR" -gt 0 ]; then res search.indexer WARN "Search indexer" "$SERR error lines / failed ticks in $SINCE_ARG" "read evidence/logs/search-indexer-errors.txt" logs/search-indexer-errors.txt
  else res search.indexer PASS "Search indexer" "no OpenSearch errors or 403s in $SINCE_ARG" "" logs/search-indexer-errors.txt; fi
fi

# ---- collect the pods ------------------------------------------------------------
say "== collecting check pods"
# Control DB
if [ -n "$POD_CDB" ]; then pod_collect "$POD_CDB" "$EV/control-db.txt" || CDB_WHY="$(cat "$EV/control-db.txt.why")"; rm -f "$EV/control-db.txt.why"; fi
CDB_ERR="$(tag ERROR "$EV/control-db.txt" | head -1)"
DBHOST="$(tag HOST "$EV/control-db.txt" | head -1)"
if [ -n "$CDB_WHY" ]; then
  res cdb.reach N/A "Control DB" "not checked: $CDB_WHY" "send this bundle" control-db.txt
elif [ -n "$CDB_ERR" ] || ! grep -q '^SERVER|' "$EV/control-db.txt"; then
  res cdb.reach FAIL "Control DB" "cannot query with secret key $CDB_KEY: ${CDB_ERR:-no answer}" "check the database host, security group and the $CDB_KEY login (value never printed)" control-db.txt
else
  SVN="$(tag SERVER "$EV/control-db.txt")"; LED="$(tag LEDGER "$EV/control-db.txt")"; M13="$(tag M0113 "$EV/control-db.txt")"
  FLOW="$(tag FLOW "$EV/control-db.txt")"; CORE="$(tag CORE "$EV/control-db.txt")"
  NMIG="${LED%%|*}"; LATEST="${LED#*|}"
  if [ "$CORE" = 3 ]; then res cdb.reach PASS "Control DB" "Postgres $SVN reachable over verify-full TLS (login $CDB_KEY), core tables present" "" control-db.txt
  else res cdb.reach FAIL "Control DB" "core tables missing ($CORE of 3): wrong database?" "check database-url / $CDB_KEY point at the Control DB" control-db.txt; fi
  res cdb.ledger PASS "Control DB migrations" "$NMIG migrations recorded, newest $LATEST" "" control-db.txt
  RC_FIXED=0; [ -n "$D_RC" ] && [ "$(status_of "inv.$D_RC")" = PASS ] && RC_FIXED=1
  if [ "$RC_FIXED" = 1 ]; then
    if [ "$M13" = 1 ]; then res cdb.0113 PASS "Control DB 0113" "migration 0113 applied (fixed relay-control)" "" control-db.txt
    else res cdb.0113 FAIL "Control DB 0113" "relay-control is on the fixed image but migration 0113 is not recorded" "kubectl -n $NSP logs job -l app.kubernetes.io/component=migration --tail=100; send this bundle" control-db.txt; fi
  else
    if [ "$M13" = 0 ] && [ "$FLOW" = 0 ]; then res cdb.0113 PASS "Control DB 0113" "0113 not applied yet and flow_repository_* tables absent: the relay-control upgrade can migrate cleanly" "" control-db.txt
    elif [ "$M13" != 0 ]; then res cdb.0113 FAIL "Control DB 0113" "0113 is recorded but relay-control is not on the fixed image" "send this bundle before changing relay-control" control-db.txt
    else res cdb.0113 FAIL "Control DB 0113" "flow_repository_* tables exist ($FLOW of 3) without 0113: the upgrade migration would fail" "send this bundle before upgrading relay-control" control-db.txt; fi
  fi
  WSLIST="$(tag WS "$EV/control-db.txt" | tr '\n' ' ')"
  if [ -z "$WSID" ]; then
    NWS="$(tag WS "$EV/control-db.txt" | grep -c .)"
    [ "$NWS" = 1 ] && WSID="$(tag WS "$EV/control-db.txt")"
  fi
  printf 'workspaces in the Control DB: %s\n' "$WSLIST" > "$EV/workspaces.txt"
fi

# Sessions DB
if [ -n "$POD_SDB" ]; then pod_collect "$POD_SDB" "$EV/sessions-db.txt" || SDB_WHY="$(cat "$EV/sessions-db.txt.why")"; rm -f "$EV/sessions-db.txt.why"; fi
SDB_ERR="$(tag ERROR "$EV/sessions-db.txt" | head -1)"
if [ -n "$SDB_WHY" ]; then
  for c in reach digest-role erase-blockers install-mode receipts; do res "sdb.$c" N/A "Sessions DB: $c" "not checked: $SDB_WHY" "send this bundle" sessions-db.txt; done
elif [ -n "$SDB_ERR" ] || ! grep -q '^DIGEST_ROLE|' "$EV/sessions-db.txt"; then
  res sdb.reach FAIL "Sessions DB" "cannot query with secret key $SDB_KEY: ${SDB_ERR:-no answer}" "check the HoopDb host, security group and the $SDB_KEY login (value never printed)" sessions-db.txt
else
  res sdb.reach PASS "Sessions DB" "reachable over verify-full TLS (login $SDB_KEY, read-only transactions)" "" sessions-db.txt
  DR="$(tag DIGEST_ROLE "$EV/sessions-db.txt")"
  case "$DR" in
    login) res sdb.digest-role FAIL "Sessions DB: digest role" "bulls96_digest_narrative can LOG IN: the erase runtime refuses every delete (503 unsupported_storage)" "as the RDS master user: ALTER ROLE bulls96_digest_narrative NOLOGIN;  (and keep sessions-pipeline.sessionReadApi.digest.narrative.model empty)" sessions-db.txt ;;
    nologin|absent) res sdb.digest-role PASS "Sessions DB: digest role" "bulls96_digest_narrative is $DR" "" sessions-db.txt ;;
    *) res sdb.digest-role WARN "Sessions DB: digest role" "unexpected answer '$DR'" "send this bundle" sessions-db.txt ;;
  esac
  BL="$(tag BRIEF_LIVE "$EV/sessions-db.txt")"; NR="$(tag NARRATIVES "$EV/sessions-db.txt")"; CO="$(tag COLLISIONS "$EV/sessions-db.txt")"
  BLK=""; FIX=""
  case "$BL" in absent|0) ;; *) BLK="$BLK brief writer live ($BL);"; FIX="$FIX as the HoopDb migration owner: SELECT sessions.set_session_brief_documents_live(false);" ;; esac
  case "$NR" in absent|0) ;; *) BLK="$BLK $NR cached digest narratives;"; FIX="$FIX as the HoopDb migration owner (narrative writer off): DELETE FROM sessions.daily_digest_narratives;" ;; esac
  case "$CO" in absent|0) ;; *) BLK="$BLK $CO session ids under more than one harness (those sessions are refused);" ;; esac
  if [ -n "$BLK" ]; then
    if [ -n "$FIX" ]; then res sdb.erase-blockers FAIL "Sessions DB: erase blockers" "$BLK" "$FIX" sessions-db.txt
    else res sdb.erase-blockers WARN "Sessions DB: erase blockers" "$BLK" "only those sessions are refused; others erase (08-session-erase.sh ERASE_ACCEPT_SOURCE_COLLISIONS=yes)" sessions-db.txt; fi
  else res sdb.erase-blockers PASS "Sessions DB: erase blockers" "no live brief writer, no cached narratives, no id collisions" "" sessions-db.txt; fi
  MODE="$(tag MODE "$EV/sessions-db.txt")"
  case "$MODE" in
    *worker_transition*) res sdb.install-mode PASS "Sessions DB: erase install mode" "worker_transition selected (fence-aware workers)" "" sessions-db.txt ;;
    absent) res sdb.install-mode N/A "Sessions DB: erase install mode" "sessions.operator_erase_install_mode does not exist (pipeline older than the fence-aware erase)" "" sessions-db.txt ;;
    *) FEN="$( [ -n "$D_INGEST" ] && envval "$D_INGEST" SESSION_ERASE_WORKER_TRANSITION)"
       if [ "$FEN" = 1 ]; then res sdb.install-mode FAIL "Sessions DB: erase install mode" "ingest edge expects the worker transition but the database shows '$MODE'" "run the fence stage: bash 08-session-erase.sh --stage fence (selects the worker transition once)" sessions-db.txt
       else res sdb.install-mode WARN "Sessions DB: erase install mode" "mode '$MODE' (worker transition not selected)" "only needed for fence-aware erase: 08-session-erase.sh --stage fence" sessions-db.txt; fi ;;
  esac
  if grep -q '^REC_TABLE|absent' "$EV/sessions-db.txt"; then res sdb.receipts N/A "Session deletes (receipts)" "sessions.session_erasure_receipts does not exist (erase not installed)" "" sessions-db.txt
  else
    NFAIL="$(tag REC "$EV/sessions-db.txt" | awk -F'|' '$1=="failed" {s+=$3} END{print s+0}')"
    NALL="$(tag REC "$EV/sessions-db.txt" | awk -F'|' '{s+=$3} END{print s+0}')"
    TOPF="$(tag REC "$EV/sessions-db.txt" | awk -F'|' '$1=="failed" {print $2" x"$3}' | head -2 | tr '\n' ';' | cut -c1-200)"
    LASTST="$(tag REC "$EV/sessions-db.txt" | head -1 | cut -d'|' -f1)"
    WSF=""; [ -n "$WSID" ] && WSF="; workspace ${WSID:0:8}: $(tag RWS "$EV/sessions-db.txt" | awk -F'|' -v w="$WSID" '$1==w {printf "%s=%s ", $2, $3}')"
    if [ "$NALL" -eq 0 ]; then res sdb.receipts N/A "Session deletes (receipts)" "no deletes requested yet" "delete a test session in the web app, then rerun" sessions-db.txt
    elif [ "$LASTST" = failed ]; then res sdb.receipts FAIL "Session deletes (receipts)" "newest delete failed; failed=$NFAIL of $NALL: $TOPF$WSF" "the failure is {step,code,retryable}: transcriptObjects -> see the s3.* checks; RH013 -> see sdb.digest-role/sdb.erase-blockers; otherwise send this bundle. Do not click delete repeatedly." sessions-db.txt
    elif [ "$NFAIL" -gt 0 ]; then res sdb.receipts WARN "Session deletes (receipts)" "newest delete is $LASTST; older failures=$NFAIL of $NALL: $TOPF$WSF" "retry the failed deletes once the cause is fixed" sessions-db.txt
    else res sdb.receipts PASS "Session deletes (receipts)" "$NALL receipts, none failed$WSF" "" sessions-db.txt; fi
  fi
  if [ -z "$WSID" ]; then WSID="$(tag SWS "$EV/sessions-db.txt" | head -1 | cut -d'|' -f1)"; fi
fi

# Erase S3
if [ -n "$POD_S3" ]; then pod_collect "$POD_S3" "$EV/erase-s3.txt" || S3_WHY="$(cat "$EV/erase-s3.txt.why")"; rm -f "$EV/erase-s3.txt.why"; fi
if [ -n "$S3_WHY" ]; then
  for c in eraser-role reads versioning encryption object-lock lifecycle; do res "s3.$c" N/A "Erase S3: $c" "not checked: $S3_WHY" "" erase-s3.txt; done
else
  F="$EV/erase-s3.txt"
  AS="$(tag ASSUME "$F")"
  case "$AS" in
    PASS) res s3.eraser-role PASS "Erase S3: eraser role" "the $D_ERASE service account can assume the eraser role" "" erase-s3.txt ;;
    *) res s3.eraser-role FAIL "Erase S3: eraser role" "the $D_ERASE pod identity cannot assume the eraser role: ${AS#FAIL|}" "the pod role needs sts:AssumeRole on the eraser role, and the eraser role's trust policy must trust the pod role (update.sh / Terraform eraser role)" erase-s3.txt ;;
  esac
  if [ "${AS%%|*}" = PASS ]; then
    RF="$(grep '^CHK|FAIL|' "$F" | cut -d'|' -f3- | tr '\n' ';')"
    if [ -n "$RF" ]; then res s3.reads FAIL "Erase S3: eraser reads" "as the eraser role, failed: $RF" "add the missing actions to the eraser role policy (s3:GetBucketVersioning, s3:GetLifecycleConfiguration, s3:GetEncryptionConfiguration, s3:ListBucketVersions on the bucket)" erase-s3.txt
    else res s3.reads PASS "Erase S3: eraser reads" "every read the delete makes first succeeds as the eraser role" "" erase-s3.txt; fi
    VS="$(tag VERSIONING "$F")"
    case "$VS" in
      Enabled) res s3.versioning PASS "Erase S3: bucket versioning" "Enabled" "" erase-s3.txt ;;
      *AccessDenied*|*rror*) res s3.versioning N/A "Erase S3: bucket versioning" "not readable as the eraser role" "" erase-s3.txt ;;
      *) res s3.versioning FAIL "Erase S3: bucket versioning" "versioning is '$VS'; erase needs a versioned bucket" "AWS admin: aws s3api put-bucket-versioning --bucket $E_BUCKET --versioning-configuration Status=Enabled" erase-s3.txt ;;
    esac
    EN="$(tag ENCRYPTION "$F")"
    case "$EN" in
      *aws:kms*) res s3.encryption FAIL "Erase S3: bucket encryption" "default encryption is $EN; the fence-aware erase supports none or SSE-S3 only" "AWS admin: aws s3api put-bucket-encryption --bucket $E_BUCKET --server-side-encryption-configuration '{\"Rules\":[{\"ApplyServerSideEncryptionByDefault\":{\"SSEAlgorithm\":\"AES256\"}}]}'" erase-s3.txt ;;
      AES256|none) res s3.encryption PASS "Erase S3: bucket encryption" "default encryption $EN" "" erase-s3.txt ;;
      *) res s3.encryption N/A "Erase S3: bucket encryption" "not readable: $EN" "confirm with the AWS admin it is none or SSE-S3 (AES256), never aws:kms" erase-s3.txt ;;
    esac
    OL="$(tag OBJECT_LOCK "$F")"
    case "$OL" in
      none) res s3.object-lock PASS "Erase S3: object lock" "no Object Lock on the bucket" "" erase-s3.txt ;;
      Enabled*None*|"Enabled") res s3.object-lock WARN "Erase S3: object lock" "Object Lock enabled with no default retention" "objects written with a retention cannot be erased until it expires; confirm no retention is set" erase-s3.txt ;;
      Enabled*) res s3.object-lock FAIL "Erase S3: object lock" "Object Lock default retention ($OL) blocks deleting object versions" "AWS admin: remove the default retention rule (aws s3api put-object-lock-configuration) or use a bucket without Object Lock" erase-s3.txt ;;
      *AccessDenied*) res s3.object-lock N/A "Erase S3: object lock" "not readable: the eraser role has no s3:GetBucketObjectLockConfiguration (erase does not need it)" "ask the AWS admin to run: aws s3api get-object-lock-configuration --bucket $E_BUCKET (no Object Lock, or no default retention, is required)" erase-s3.txt ;;
      *) res s3.object-lock N/A "Erase S3: object lock" "not readable as the eraser role: ${OL:-no answer}" "ask the AWS admin to run: aws s3api get-object-lock-configuration --bucket $E_BUCKET (no Object Lock, or no default retention, is required)" erase-s3.txt ;;
    esac
    LCX="$(tag LIFECYCLE_EXPIRING "$F")"
    if grep -q '^CHK|FAIL|s3:GetLifecycleConfiguration' "$F"; then res s3.lifecycle N/A "Erase S3: lifecycle" "not readable as the eraser role" "" erase-s3.txt
    elif [ -z "$LCX" ]; then res s3.lifecycle PASS "Erase S3: lifecycle" "no enabled rule expires objects or versions" "" erase-s3.txt
    else
      HIT="$(printf '%s\n' "$LCX" | awk -F'|' -v k="${E_ROOT:-96bulls}/" '{p=$2; if (p=="" || index(k,p)==1 || index(p,k)==1) printf "%s(prefix %s) ", $1, (p==""?"*":p)}')"
      if [ -n "$HIT" ]; then res s3.lifecycle FAIL "Erase S3: lifecycle" "rules expire objects/versions under ${E_ROOT:-96bulls}/: $HIT" "AWS admin: remove Expiration/NoncurrentVersionExpiration from those rules or scope them outside ${E_ROOT:-96bulls}/" erase-s3.txt
      else res s3.lifecycle PASS "Erase S3: lifecycle" "expiring rules exist but none under ${E_ROOT:-96bulls}/" "" erase-s3.txt; fi
    fi
  else
    for c in reads versioning encryption object-lock lifecycle; do res "s3.$c" N/A "Erase S3: $c" "skipped: the eraser role could not be assumed" "" erase-s3.txt; done
  fi
fi

# In-cluster HTTP probes
if [ -n "$POD_PROBE" ]; then
  if pod_collect "$POD_PROBE" "$EV/probes-in-cluster.txt"; then
    tag HTTP "$EV/probes-in-cluster.txt" | while IFS='|' read -r n url st; do
      case "$st" in
        "HTTP/"*" 2"[0-9][0-9]*) res "probe.cluster.$n" PASS "In-cluster $n health" "$url -> ${st#HTTP/1.? }" "" probes-in-cluster.txt ;;
        *) res "probe.cluster.$n" FAIL "In-cluster $n health" "$url -> ${st:-no answer}" "kubectl -n $NSP logs deploy/<that service> --tail=100; check its NetworkPolicy" probes-in-cluster.txt ;;
      esac
    done
  else res probe.cluster N/A "In-cluster health" "probe pod: $(cat "$EV/probes-in-cluster.txt.why")" "" probes-in-cluster.txt; fi
  rm -f "$EV/probes-in-cluster.txt.why"
else
  res probe.cluster N/A "In-cluster health" "no relay-control/webapp/relaycast Service found to probe"
fi

# Operator-machine HTTPS probes (hosts from the Ingress)
HOSTS="$(kc get ingress -o go-template='{{range .items}}{{range .spec.rules}}{{.host}}{{"\n"}}{{end}}{{end}}' 2>/dev/null | grep . | sort -u)"
if [ -z "$HOSTS" ]; then res probe.external N/A "External HTTPS" "no Ingress host in $NSP (exposed another way?)" "curl -sS https://<site>/healthz from a user's network"
elif ! command -v curl >/dev/null 2>&1; then res probe.external N/A "External HTTPS" "curl not installed on this machine"
else
  SITE="$(printf '%s\n' "$HOSTS" | awk '{print length, $0}' | sort -n | head -1 | cut -d' ' -f2)"
  : > "$EV/probes-external.txt"
  for pair in "site:$SITE:/healthz" "api:api.$SITE:/readyz" "cast:cast.$SITE:/health"; do
    n="${pair%%:*}"; rest="${pair#*:}"; h="${rest%%:*}"; pth="${rest#*:}"
    printf '%s\n' "$HOSTS" | grep -qx "$h" || continue
    code="$(curl -sS -o /dev/null -m 15 -w '%{http_code}' "https://$h$pth" 2>"$TMPD/curl.err")"
    echo "$n https://$h$pth -> ${code:-000} $(head -1 "$TMPD/curl.err")" >> "$EV/probes-external.txt"
    case "$code" in
      2??) res "probe.external.$n" PASS "From this machine: $n" "https://$h$pth -> $code" "" probes-external.txt ;;
      000|"") res "probe.external.$n" WARN "From this machine: $n" "https://$h$pth unreachable: $(head -1 "$TMPD/curl.err" | cut -c1-120)" "fine if this machine is outside the users' network/VPN; otherwise check DNS, the load balancer and the TLS certificate" probes-external.txt ;;
      *) res "probe.external.$n" FAIL "From this machine: $n" "https://$h$pth -> HTTP $code" "check the Ingress/ALB target health for that service" probes-external.txt ;;
    esac
  done
fi

# Live agent-list probe: not possible without a credential the operator holds.
res rc.agent-list-live N/A "relay-control: live agent list" "not probed: relaycast's GET /v1/agents needs a workspace key, which relay-control keeps encrypted in the Control DB; the doctor never decrypts credentials" "covered instead by inv.relay-control (image), rc.list-agents and relaycast.errors (logs)"

# ---- upgrade readiness (only when relay-control needs the fix) -----------------------
if [ -n "$D_RC" ] && [ "$(status_of "inv.$D_RC")" = FAIL ]; then
  FIXD="$(printf '%s\n' "$EXPECT_IMAGES" | awk '$1=="relay-control" {print $2}')"
  if [ "$HAVE_REL" = 1 ]; then
    say "== helm upgrade --dry-run=server (renders the fix; changes nothing)"
    if tmo 120 hc upgrade "$REL" "$CHART_OCI" --version "$CUR_CHART" --reuse-values --set-string "relay-control.image.digest=$FIXD" --dry-run=server > "$TMPD/dry.txt" 2>&1; then
      # never keep the rendered manifest (it holds Secrets): only the image lines
      grep -o -E 'image: *"?[^" ]+' "$TMPD/dry.txt" | sort | uniq -c > "$EV/helm-dry-run-images.txt"
      if grep -q "relay-control@$FIXD" "$TMPD/dry.txt"; then res upgrade.dry-run PASS "Upgrade dry-run" "helm --dry-run=server renders relay-control@${FIXD:7:12} with the release's values" "" helm-dry-run-images.txt
      else res upgrade.dry-run FAIL "Upgrade dry-run" "dry-run did not render the fixed relay-control digest" "send this bundle" helm-dry-run-images.txt; fi
    else
      tail -3 "$TMPD/dry.txt" | cut -c1-300 > "$EV/helm-dry-run-error.txt"
      res upgrade.dry-run WARN "Upgrade dry-run" "helm dry-run failed: $(tail -1 "$TMPD/dry.txt" | cut -c1-160)" "if the chart can't be pulled here, use the offline kit's agent-relay-$CUR_CHART.tgz; send this bundle" helm-dry-run-error.txt
    fi
  fi
  if [ "$HAVE_AWS" = 1 ] && [ -n "$DBHOST" ]; then
    RG="$(printf '%s' "$DBHOST" | sed -n -E 's/.*\.([a-z]{2}(-gov)?-[a-z]+-[0-9])\.rds\.amazonaws\.com$/\1/p')"
    if [ -z "$RG" ]; then res upgrade.backup N/A "Control DB backup" "the Control DB host is not an RDS endpoint" "take a pg_dump of the Control DB before upgrading relay-control"
    else
      INST="$(tmo 30 aws rds describe-db-instances --region "$RG" --query "DBInstances[?Endpoint.Address=='$DBHOST'].DBInstanceIdentifier" --output text 2>/dev/null)"
      CLU="$(tmo 30 aws rds describe-db-clusters --region "$RG" --query "DBClusters[?Endpoint=='$DBHOST' || ReaderEndpoint=='$DBHOST'].DBClusterIdentifier" --output text 2>/dev/null)"
      SNAP=""
      if [ -n "$INST" ] && [ "$INST" != None ]; then
        SNAP="$(tmo 30 aws rds describe-db-snapshots --region "$RG" --db-instance-identifier "$INST" --query 'reverse(sort_by(DBSnapshots,&SnapshotCreateTime))[0].[DBSnapshotIdentifier,SnapshotCreateTime,Status]' --output text 2>/dev/null)"
        SCMD="aws rds create-db-snapshot --region $RG --db-instance-identifier $INST --db-snapshot-identifier agent-relay-control-before-0113-\$(date -u +%Y%m%d%H%M)"
      elif [ -n "$CLU" ] && [ "$CLU" != None ]; then
        SNAP="$(tmo 30 aws rds describe-db-cluster-snapshots --region "$RG" --db-cluster-identifier "$CLU" --query 'reverse(sort_by(DBClusterSnapshots,&SnapshotCreateTime))[0].[DBClusterSnapshotIdentifier,SnapshotCreateTime,Status]' --output text 2>/dev/null)"
        SCMD="aws rds create-db-cluster-snapshot --region $RG --db-cluster-identifier $CLU --db-cluster-snapshot-identifier agent-relay-control-before-0113-\$(date -u +%Y%m%d%H%M)"
      fi
      if [ -z "$INST$CLU" ] || [ "$INST$CLU" = NoneNone ]; then res upgrade.backup N/A "Control DB backup" "no RDS instance/cluster for the Control DB host is visible with this machine's AWS credentials" "set AWS_PROFILE for the install's account and rerun, or take the snapshot in the console"
      elif [ -z "$SNAP" ] || [ "$SNAP" = None ]; then res upgrade.backup WARN "Control DB backup" "no manual or automated snapshot found" "before the relay-control upgrade: $SCMD"
      else
        ST="$(printf '%s' "$SNAP" | awk '{print $2}')"; T="$(date -u -j -f '%Y-%m-%dT%H:%M:%S' "${ST%%.*}" +%s 2>/dev/null || date -u -d "$ST" +%s 2>/dev/null || echo 0)"
        AGE=$(( ( $(date -u +%s) - T ) / 3600 ))
        if [ "$AGE" -le 24 ]; then res upgrade.backup PASS "Control DB backup" "latest snapshot ${AGE}h old ($(printf '%s' "$SNAP" | awk '{print $1", "$3}'))"
        else res upgrade.backup WARN "Control DB backup" "latest snapshot is ${AGE}h old" "before the relay-control upgrade: $SCMD"; fi
      fi
    fi
  fi
fi

finalize
NF="$(awk -F'\t' '$2=="FAIL"' "$RES" | wc -l | tr -d ' ')"
[ "$NF" -eq 0 ] && exit 0
exit 1
