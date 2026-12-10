#!/usr/bin/env bash
# Offline tests for how configure-rds.sh picks the chart: the published OCI chart
# is pulled at the release's chart version (from release-manifest.json), with no
# checkout and no dependency build, and HELM_EXTRA_VALUES names resolve inside it.
# curl, helm and kubectl are mocked; the run stops at the namespace check, before
# anything would change.
set -euo pipefail

TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$(cd -- "${TEST_DIR}/.." && pwd)/configure-rds.sh"
TEST_BASH="${TEST_BASH:-bash}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$*"; }

bin="$tmp/bin"; log="$tmp/commands.log"
mkdir -p "$bin" "$tmp/work"
: >"$log"

cat >"$bin/curl" <<'MOCK'
#!/usr/bin/env bash
url="" out="" prev=""
for a in "$@"; do [[ "$a" == http* ]] && url="$a"; [[ "$prev" == -o ]] && out="$a"; prev="$a"; done
printf 'curl %s\n' "$url" >>"$MOCK_LOG"
[[ -n "$out" ]] && exec >"$out"
case "$url" in
  */releases/agent-relay-*/pins.json)
    printf '{"pins":{"sessions-pipeline":{"repository":"ghcr.io/agentworkforce/sessions-pipeline","digest":"sha256:%s"}}}\n' \
      1111111111111111111111111111111111111111111111111111111111111111 ;;
  */scripts/selfhost/rds-setup.sh) cat "$MOCK_RDS_SETUP" ;;
  */scripts/selfhost/rds-session-erase-search.sql) echo 'select 1;' ;;
  */releases/download/agent-relay-2026.11.19/release-manifest.json) printf '{"chart":{"path":"charts/agent-relay","version":"0.7.81"}}\n' ;;
  */charts/agent-relay/Chart.yaml) printf 'name: agent-relay\nversion: 0.7.81\n' ;;
  *) echo "curl: (22) 404 $url" >&2; exit 22 ;;
esac
MOCK
# helm pull <ref> --version V --untar --untardir DIR writes a chart with the
# bundled EKS values files (and MOCK_PULLED_VERSION as its version, if set).
cat >"$bin/helm" <<'MOCK'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >>"$MOCK_LOG"
if [[ "${MOCK_EXEC:-0}" == 1 && "$1" != pull && "$1" != repo && "$1" != dependency ]]; then
  if grep -q "$MOCK_TOKEN" "${KUBECONFIG:-/nonexistent}" 2>/dev/null; then echo 'auth token helm' >>"$MOCK_LOG"; else echo 'auth exec helm' >>"$MOCK_LOG"; fi
fi
if [[ " $* " == *" status "* ]]; then
  [[ "${MOCK_RELEASE_EXISTS:-0}" == 1 ]] && exit 0
  echo "${MOCK_HELM_STATUS_ERROR:-Error: release: not found}" >&2; exit 1
fi
[[ "$1" == pull ]] || exit 0
ref="$2" version="" dir=""
shift 2
while [[ $# -gt 0 ]]; do
  case "$1" in --version) version="$2"; shift 2 ;; --untardir) dir="$2"; shift 2 ;; *) shift ;; esac
done
chart="$dir/${ref##*/}"
mkdir -p "$chart/charts"
printf 'apiVersion: v2\nname: %s\nversion: %s\n' "${ref##*/}" "${MOCK_PULLED_VERSION:-$version}" >"$chart/Chart.yaml"
: >"$chart/values-eks.yaml"; : >"$chart/values-eks-native.yaml"
MOCK
cat >"$bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >>"$MOCK_LOG"
if [[ "${MOCK_EXEC:-0}" == 1 && "$*" != *"config "* ]]; then
  if grep -q "$MOCK_TOKEN" "${KUBECONFIG:-/nonexistent}" 2>/dev/null; then echo 'auth token kubectl' >>"$MOCK_LOG"; else echo 'auth exec kubectl' >>"$MOCK_LOG"; fi
fi
empty_list='{"items":[]}'
# Model the ownership marker and server identity of temporary credential Secrets.
if [[ "$*" =~ create\ secret\ generic\ (agent-relay-(db-admin|verify-logins|rekey-logins))\ --from-file=(.*)$ ]]; then
  n="${BASH_REMATCH[1]}"; dir="${BASH_REMATCH[3]}"
  cp "$dir/CONFIGURE_RDS_ATTEMPT" "$MOCK_LOG.token-$n"
elif [[ "$*" =~ get\ secret\ (agent-relay-(db-admin|verify-logins|rekey-logins))\ --ignore-not-found\ -o\ json ]]; then
  n="${BASH_REMATCH[1]}"; [[ -f "$MOCK_LOG.token-$n" ]] || exit 0
  jq -n --rawfile attempt "$MOCK_LOG.token-$n" '{metadata:{uid:"synthetic",resourceVersion:"7"}, data:{CONFIGURE_RDS_ATTEMPT:($attempt|@base64)}}'
  exit 0
elif [[ "$*" =~ delete\ --raw\ /api/v1/namespaces/[^/]+/secrets/([^[:space:]]+) ]]; then
  n="${BASH_REMATCH[1]}"
  jq -e '.kind=="DeleteOptions" and .preconditions=={uid:"synthetic",resourceVersion:"7"}' >/dev/null || exit 1
  if [[ "$n" == agent-relay-verify-logins && "${MOCK_LOGIN_DELETE_FAIL:-0}" == 1 ]]; then exit 1; fi
  if [[ "$n" == agent-relay-db-admin && "${MOCK_SECRET_DELETE_FAIL:-0}" == 1 ]] && grep -q 'get job agent-relay-db-reset' "$MOCK_LOG"; then exit 1; fi
  rm -f "$MOCK_LOG.token-$n"; exit 0
fi
case "$*" in
  "config current-context") echo test-ctx ;;
  *"create namespace"*) exit 0 ;;
  *"get namespace"*) [[ "${MOCK_NS_OK:-0}" == 1 ]] && exit 0
    [[ "${MOCK_NS_MISSING:-0}" == 1 ]] && { echo 'Error from server (NotFound): namespaces "agent-relay" not found' >&2; exit 1; }
    echo "Error from server (Forbidden)" >&2; exit 1 ;;
  *"get serviceaccounts default"*) echo '{"kind":"ServiceAccount"}' ;;
  *"config view --minify"*) [[ "${MOCK_EXEC:-0}" == 1 ]] && { printf '{"clusters":[{"name":"arn:aws:eks:us-west-2:123456789012:cluster/demo","cluster":{"server":"https://127.0.0.1:1"}}],"contexts":[{"name":"test-ctx","context":{"cluster":"arn:aws:eks:us-west-2:123456789012:cluster/demo","user":"u"}}],"current-context":"test-ctx","users":[{"name":"u","user":{"exec":{"apiVersion":"client.authentication.k8s.io/v1beta1","command":"%s","args":["eks","get-token","--cluster-name","demo","--region","us-west-2"]}}}]}\n' "$(dirname "$0")/fake-get-token"; exit 0; }
    [[ "${MOCK_EKS:-0}" == 1 ]] && echo '{"clusters":[{"name":"arn:aws:eks:us-west-2:123456789012:cluster/demo"}],"users":[]}' ;;
  *"get secret "*" -o json")
    n="$(sed -E 's/.* get secret ([^ ]+) -o json$/\1/' <<<"$*")"
    if [[ " ${MOCK_SECRET_FORBIDDEN:-} " == *" $n "* ]]; then
      echo "Error from server (Forbidden): secrets \"$n\" is forbidden: User \"u\" cannot get resource \"secrets\"" >&2; exit 1
    fi
    if [[ "$n" == "${MOCK_RACE_SECRET:-agent-relay-secrets}" && "${MOCK_KEY_RACE:-}" == before-read ]] && grep -q '^pre ran' "$MOCK_LOG"; then
      jq '.data["selfhost-bootstrap-token"]="bmV3"' "$MOCK_SECRET_DIR/$n.json"; exit 0
    fi
    if [[ -n "${MOCK_SECRET_DIR:-}" && -f "$MOCK_SECRET_DIR/$n.json" ]]; then cat "$MOCK_SECRET_DIR/$n.json"; exit 0; fi
    if [[ "${MOCK_SECRET_OK:-0}" == 1 && "$n" == agent-relay-secrets ]]; then
      echo '{"kind":"Secret","type":"Opaque","metadata":{"name":"agent-relay-secrets","namespace":"agent-relay","resourceVersion":"1"},"data":{}}'; exit 0
    fi
    echo "Error from server (NotFound): secrets \"$n\" not found" >&2; exit 1 ;;
  *"get secret agent-relay-secrets -o jsonpath={.data."*)
    k="$(sed -E 's/.*jsonpath=\{\.data\.([^}]+)\}.*/\1/' <<<"$*")"
    [[ -n "${MOCK_SECRET_DIR:-}" && -f "$MOCK_SECRET_DIR/agent-relay-secrets.json" ]] || exit 1
    jq -j --arg k "$k" '.data[$k] // empty' "$MOCK_SECRET_DIR/agent-relay-secrets.json" ;;
  *"create secret generic agent-relay-secrets "*" --dry-run=client -o json") echo '{"data":{"database-url":"eA=="}}' ;;
  *"create secret generic agent-relay-ingest-edge-runtime "*" --dry-run=client -o json") echo '{"data":{"introspect-secret":"eA=="}}' ;;
  # MOCK_CREATE_CONFLICT=<name>: another writer created that Secret after the backup.
  *"create secret generic ${MOCK_CREATE_CONFLICT:-none} "*)
    [[ "$*" == *--dry-run* ]] && exit 0
    echo "Error from server (AlreadyExists): secrets \"$MOCK_CREATE_CONFLICT\" already exists" >&2; exit 1 ;;
  *"patch secret ${MOCK_RACE_SECRET:-agent-relay-secrets} "*)
    cat "$STATE_DIR/rekey.lock/owner" >>"$MOCK_LOG.lock-owner" 2>/dev/null || echo none >>"$MOCK_LOG.lock-owner"
    if [[ "${MOCK_KEY_RACE:-}" == at-patch ]]; then
      jq -e '.metadata.resourceVersion == "1"' "${!#}" >/dev/null && exit 1
    fi
    exit 0 ;;
  *"get secret "*) n="$(sed -E 's/.* get secret ([^ ]+).*/\1/' <<<"$*")"; [[ -n "${MOCK_SECRET_DIR:-}" && -f "$MOCK_SECRET_DIR/$n.json" ]] ;;
  *"logs job/agent-relay-db-reown"*) printf '%s\n' "${MOCK_REOWN_LOG:-REOWNED relaycontrol -> control_owner: schemas=0 relations=3 sequences=0 types=0 routines=0}" ;;
  *"get job agent-relay-db-reown -o json"*) [[ "${MOCK_REOWN_FAIL:-0}" == 1 ]] && t=Failed || t=Complete
    echo '{"status":{"conditions":[{"type":"'"$t"'","status":"True"}]}}' ;;
  *"create secret generic agent-relay-verify-logins --from-file="*)
    d="$(sed "s/.*--from-file=//" <<<"$*")"; rm -rf "$MOCK_LOG.verify"; cp -R "$d" "$MOCK_LOG.verify" ;;
  *"logs job/agent-relay-verify-logins"*)
    # MOCK_VERIFY_PARTIAL=1: the Job stopped after three logins.
    n=0; while read -r r; do n=$((n + 1)); [[ "${MOCK_VERIFY_PARTIAL:-0}" == 1 && $n -gt 3 ]] && break
      if [[ "$r" == "${MOCK_UNKNOWN:-}" ]]; then echo "AUTH_UNKNOWN $r: sign-in inconclusive"
      elif [[ "$r" == "${MOCK_NOLOGIN:-}" ]]; then echo "AUTH_NOLOGIN $r: the password was accepted, but the role is NOLOGIN"
      elif [[ " ${MOCK_STALE:-} " == *" $r "* ]]; then echo "AUTH_FAIL $r: password authentication failed"; else echo "AUTH_OK $r"; fi; done <"$MOCK_LOG.verify/roles" ;;
  *"create secret generic agent-relay-rekey-logins --from-file="*)
    d="$(sed "s/.*--from-file=//" <<<"$*")"; n=$(ls -d "$MOCK_LOG".rekey-* 2>/dev/null | wc -l | tr -d ' '); cp -R "$d" "$MOCK_LOG.rekey-$n" ;;
  *"get job agent-relay-rekey-logins -o json"*) [[ "${MOCK_REKEY_OK:-0}" == 1 ]] && t=Complete || t=Failed
    echo '{"status":{"conditions":[{"type":"'"$t"'","status":"True"}]}}' ;;
  *"logs job/agent-relay-rekey-logins"*)
    last="$(ls -d "$MOCK_LOG".rekey-* | sort -t- -k2 -n | tail -n1)"
    echo "ALTER_EXIT 0"
    while read -r r; do [[ "${MOCK_REKEY_OK:-0}" == 1 ]] && echo "AUTH_OK $r" || echo "AUTH_FAIL $r: password authentication failed"; done <"$last/roles" ;;
  *"create --dry-run=client --validate=false -f "*)
    f="$(sed -E 's/.* -f ([^ ]+) -o name$/\1/' <<<"$*")"; jq -r '.items[].metadata.name | "secret/" + .' "$f" ;;
  *"logs job/agent-relay-db-check"*)
    if [[ -n "${MOCK_FINAL_DB:-}" ]] && grep -q "scale deployment -l" "$MOCK_LOG"; then printf '%s\n' "$MOCK_FINAL_DB"; exit 0; fi
    if [[ -n "${MOCK_DBCHECK_LOG_AFTER:-}" ]] && grep -q 'get job agent-relay-db-reown' "$MOCK_LOG"; then printf '%s\n' "$MOCK_DBCHECK_LOG_AFTER"; exit 0; fi
    printf '%s\n' "${MOCK_DBCHECK_LOG:-$'SERVER 170004\nDB relaycontrol absent\nDB relaycast absent\nDB hoopdb absent\nDONE'}" ;;
  *"create -f - -o name"*) cat >/dev/null; echo job.batch/probe ;;
  # --reset-databases: the preflight and reset Jobs, their logs, and scale calls.
  *"apply -f -"*) cat >>"$MOCK_LOG.apply" ;;
  *"get job agent-relay-db-preflight -o json"*) [[ -n "${MOCK_PREFLIGHT_LOG:-}" ]] && t=Failed || t=Complete
    echo '{"status":{"conditions":[{"type":"'"$t"'","status":"True"}]}}' ;;
  *"logs job/agent-relay-db-preflight"*) printf '%s\n' "${MOCK_PREFLIGHT_LOG:-PREFLIGHT_OK}" ;;
  *"get job agent-relay-db-reset -o json"*) [[ -n "${MOCK_RESET_LOG:-}" ]] && t=Failed || t=Complete
    echo '{"status":{"conditions":[{"type":"'"$t"'","status":"True"}]}}' ;;
  *"logs job/agent-relay-db-reset"*) printf '%s\n' "${MOCK_RESET_LOG:-dropped relaycontrol}" ;;
  *"delete job agent-relay-db-reset --ignore-not-found --cascade"*) [[ "${MOCK_JOB_DELETE_FAIL:-0}" == 1 ]] && exit 1; exit 0 ;;
  *"get job agent-relay-db-reset --ignore-not-found -o name"*) [[ "${MOCK_JOB_DELETE_FAIL:-0}" == 1 ]] && echo job.batch/agent-relay-db-reset; exit 0 ;;
  *"get pods -l job-name=agent-relay-db-reset"*) [[ "${MOCK_RESET_POD_STUCK:-0}" == 1 ]] && echo pod/agent-relay-db-reset-x; exit 0 ;;
  *"get pods -l job-name="*) exit 0 ;;
  *"scale deployment -l"*) [[ "${MOCK_SCALE_FAIL:-0}" != 1 ]] ;;
  *"scale deployment/"*) [[ "${MOCK_RESTORE_FAIL:-0}" == 1 ]] && exit 1; exit 0 ;;
  *"get job "*"-o json"*) echo '{"status":{"succeeded":1,"conditions":[{"type":"Complete","status":"True"}]}}' ;;
  *"logs job/agent-relay-diagnose-os-"*) printf 'AR\tOS\t%s\nAR\tDONE\n' "${MOCK_OS_RESULT:-}" ;;
  *"get nodes"*) echo '{"items":[]}' ;;   # every node an Auto Mode node
  *"get deployments"*)
    if [[ -n "${MOCK_DEPLOYMENTS:-}" ]] && grep -q 'scale deployment -l' "$MOCK_LOG"; then
      jq '.items[].spec.replicas = 0' <<<"$MOCK_DEPLOYMENTS"; exit 0
    fi
    none='{"items":[]}'; echo "${MOCK_DEPLOYMENTS:-$none}" ;;
  *"get cronjobs,jobs,"*) printf '%s\n' "${MOCK_CONTROLLERS:-$empty_list}";;
  *"get statefulsets"*|*"get cronjobs"*|*"get persistentvolumeclaims"*) echo '{"items":[]}' ;;
  *"get pods"*) echo '{"items":[]}' ;;
  *"get jobs "*) extra=""
    # MOCK_OLD_JOBS=1: a migrate Job that failed on the master login, one that completed, one still running.
    [[ "${MOCK_OLD_JOBS:-0}" == 1 ]] && extra=',{"metadata":{"name":"relay-control-migrate-4f40"},"status":{"failed":1,"conditions":[{"type":"Failed","status":"True"}]}},{"metadata":{"name":"relaycast-migrate-done"},"status":{"succeeded":1}},{"metadata":{"name":"relaycast-migrate-retrying"},"status":{"failed":1}},{"metadata":{"name":"relaycast-migrate-running"},"status":{"active":1,"failed":1}}'
    echo '{"items":[{"metadata":{"name":"agent-relay-worker-migrate-1","creationTimestamp":"2026-11-26T00:00:00Z"}}'"$extra"']}' ;;
esac
MOCK
# A slow exec credential plugin (aws eks get-token behind a slow credential_process).
cat >"$bin/fake-get-token" <<'MOCK'
#!/usr/bin/env bash
echo 'exec-plugin run' >>"$MOCK_LOG"
sleep "${MOCK_PLUGIN_DELAY:-2}"
# MOCK_PLUGIN_FAIL_AFTER=N: the (N+1)th run fails, like a credential_process that stops working.
if [[ -n "${MOCK_PLUGIN_FAIL_AFTER:-}" ]] && (( $(grep -c '^exec-plugin run' "$MOCK_LOG") > MOCK_PLUGIN_FAIL_AFTER )); then
  echo 'exec-plugin failed' >>"$MOCK_LOG"; exit 1
fi
printf '{"kind":"ExecCredential","apiVersion":"client.authentication.k8s.io/v1beta1","status":{"token":"%s","expirationTimestamp":"%s"}}\n' "$MOCK_TOKEN" "${MOCK_TOKEN_EXPIRES:-2099-01-01T00:00:00Z}"
MOCK
chmod +x "$bin/fake-get-token"
# The pinned rds-setup.sh, as the stub the mocked download serves: pre writes
# one credential file and the HoopDb layout overlay.
cat >"$tmp/rds-setup-stub.sh" <<'STUB'
#!/usr/bin/env bash
PSQL_IMAGE="${PSQL_IMAGE:-docker.io/library/postgres@sha256:2222222222222222222222222222222222222222222222222222222222222222}"
if [[ "$1" == pre ]]; then
  echo "pre ran" >>"$MOCK_LOG"
  if [[ "${MOCK_PRE_MISSING:-0}" == 1 ]]; then
    missing=""
    for p in control_owner hoopdb_owner ${MOCK_MISSING_ERASER:+bulls96_session_erase_search} ${MOCK_MISSING_DIGEST:+bulls96_digest_narrative}; do [[ -s "$STATE_DIR/passwords/$p" ]] || missing+=" $p"; done
    if [[ -n "$missing" ]]; then
      echo "00:00:00Z ERROR: dedicated-owner HoopDb exists but STATE_DIR lacked saved passwords for:${missing}; database and Secrets were left unchanged" >&2; exit 1
    fi
  fi
  mkdir -p "$STATE_DIR/secret-files/agent-relay-secrets"
  printf 'postgresql://u:p@db/x?sslmode=verify-full' >"$STATE_DIR/secret-files/agent-relay-secrets/database-url"
  if [[ "${MOCK_LAYOUT:-}" == dedicated ]]; then
    echo dedicated-owner >"$STATE_DIR/hoopdb-layout"; mkdir -p "$STATE_DIR/passwords"
    for p in control_owner control_api_runtime hoopdb_owner sessions_pipeline_runtime relaycast_owner relaycast_runtime bulls96_read_api \
             bulls96_session_ingest search_consumer_runtime bulls96_session_erase_search buffered_search_feed_runtime bulls96_acquisition_installer \
             bulls96_analysis_admit bulls96_digest_narrative bulls96_legacy_export_privacy bulls96_privacy_eraser bulls96_project_events; do
      [[ -s "$STATE_DIR/passwords/$p" ]] || printf 'saved-%s' "$p" >"$STATE_DIR/passwords/$p"
    done
  fi
  # The layout overlay exactly as rds-setup.sh pre writes it.
  printf '%s\n' 'sessions-pipeline:' '  worker:' '    migrations:' '      hoopdb:' '        existingSecret: agent-relay-secrets' \
    '        key: HOOPDB_MIGRATION_URL' '      rdsLayout: separate-database' '  searchIndexer:' '    bootstrap:' \
    '      existingSecret: search-indexer-owner' '      key: RELAYHISTORY_PIPELINE_CONSUMER_SECRET' >"$STATE_DIR/hoopdb-layout-values.yaml"
fi
STUB
# sha256sum: report the pinned checksum, so the stub passes as the pinned script.
cat >"$bin/sha256sum" <<MOCK
#!/usr/bin/env bash
if (( \$# == 0 )); then
  python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
else
  printf '%s  %s\n' '$(sed -n 's/^RDS_SETUP_SHA256=\([0-9a-f]*\).*/\1/p' "$SCRIPT")' "\$1"
fi
MOCK
# aws: Secrets Manager calls succeed; EKS Pod Identity answers from MOCK_ASSOCIATIONS
# (a JSON list of ServiceAccounts) or MOCK_AWS_ERROR, and records creates.
cat >"$bin/aws" <<'MOCK'
#!/usr/bin/env bash
printf 'aws %s\n' "$*" >>"$MOCK_LOG"
case "$*" in
  *"eks list-pod-identity-associations"*)
    [[ -n "${MOCK_AWS_ERROR:-}" ]] && { echo "$MOCK_AWS_ERROR" >&2; exit 253; }
    python3 -c 'import json,os;print(json.dumps({"associations":[{"serviceAccount":s,"associationId":"a-"+str(i).zfill(10),"namespace":"agent-relay"} for i,s in enumerate(json.loads(os.environ.get("MOCK_ASSOCIATIONS","[]")))]}))' ;;
  # An EKS Auto Mode cluster: the Pod Identity Agent is built in (no add-on).
  *"eks describe-cluster"*) echo '{"cluster":{"computeConfig":{"enabled":true}}}' ;;
  *"eks describe-pod-identity-association"*) echo '{"association":{"roleArn":"arn:aws:iam::123456789012:role/sessions"}}' ;;
  *"secretsmanager get-secret-value"*) echo '{"username":"postgres","password":"mock-master-password"}' ;;
  *"eks create-pod-identity-association"*) echo '{"association":{"associationId":"a-new0000000"}}' ;;
  *"iam simulate-principal-policy"*)
    acts=(); on=0; for a in "$@"; do [[ "$a" == --resource-arns ]] && on=0; [[ "$on" == 1 ]] && acts+=("$a"); [[ "$a" == --action-names ]] && on=1; done
    python3 -c 'import json,sys;print(json.dumps({"EvaluationResults":[{"EvalActionName":a,"EvalDecision":"allowed"} for a in sys.argv[1:]]}))' "${acts[@]}" ;;
esac
exit 0
MOCK
# configure-rds.sh generates the application keys with openssl rand -hex 32.
printf '#!/usr/bin/env bash\n[[ "$1 $2" == "rand -hex" ]] && { printf %%0*d "$(( $3 * 2 ))" 0; echo; }\nexit 0\n' >"$bin/openssl"
chmod +x "$bin"/*
reset_values() { cp "$tmp/values.orig" "$tmp/work/values.yaml"; rm -f "$tmp/work"/values.yaml.bak-*; }
cat >"$tmp/values.orig" <<'EOF'
services-image: { repository: ghcr.io/agentworkforce/sessions-pipeline, digest: "sha256:0000000000000000000000000000000000000000000000000000000000000000" }
relay-control:
  bootstrap:
    adminEmail: owner@corp.test
EOF
cp "$tmp/values.orig" "$tmp/work/values.yaml"

run() { # run configure-rds.sh from $tmp/work with extra env; output in $tmp/out
  : >"$log"; rm -f "$log.apply"
  (cd "$tmp/work" && env PATH="$bin:$PATH" MOCK_LOG="$log" MOCK_RDS_SETUP="$tmp/rds-setup-stub.sh" RDS_HOST=db.abc.us-west-2.rds.amazonaws.com \
    KUBE_CONTEXT=test-ctx STATE_DIR="$tmp/state" "$@" "$TEST_BASH" "$SCRIPT" ${SCRIPT_ARGS:+"$SCRIPT_ARGS"} <"${RUN_INPUT:-/dev/null}") >"$tmp/out" 2>&1
}
expect_out() { grep -qF -- "$1" "$tmp/out" || { cat "$tmp/out" >&2; fail "$2: output lacks: $1"; }; }

# 1. OCI chart: pulled at the release's chart version, bundled values resolved,
#    reaches the namespace check (the first step that needs the cluster).
if run RELEASE_VERSION=2026.11.19 HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay \
       HELM_EXTRA_VALUES="values-eks.yaml charts/agent-relay/values-eks-native.yaml"; then
  fail "oci: expected to stop at the namespace check"
fi
expect_out "chart: agent-relay 0.7.81 (release 2026.11.19), pulled from the OCI registry" "oci"
expect_out "cannot reach namespace agent-relay" "oci"
grep -qE '^helm pull oci://ghcr.io/agentworkforce/charts/agent-relay --version 0\.7\.81 --untar --untardir ' "$log" \
  || fail "oci: helm pull did not pin --version 0.7.81"
grep -q 'releases/download/agent-relay-2026.11.19/release-manifest.json' "$log" || fail "oci: release manifest not read"
grep -q '^helm dependency' "$log" && fail "oci: ran helm dependency build"
pass "OCI chart is pulled at the release manifest's chart version; bundled values files resolve"

# 2. A HELM_CHART_VERSION that disagrees with the release stops before any pull.
if run RELEASE_VERSION=2026.11.19 HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay HELM_CHART_VERSION=0.7.80; then
  fail "version mismatch: expected failure"
fi
expect_out "HELM_CHART_VERSION is 0.7.80 but release 2026.11.19 ships chart 0.7.81" "version mismatch"
grep -q '^helm pull' "$log" && fail "version mismatch: pulled anyway"
pass "HELM_CHART_VERSION must match the release"

# 3. A tag in the OCI ref is refused: RELEASE_VERSION picks the version.
if run RELEASE_VERSION=2026.11.19 HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay:0.7.80; then
  fail "tagged ref: expected failure"
fi
expect_out "set HELM_CHART without a tag or digest" "tagged ref"
pass "a tagged OCI ref is refused"

# 4. A release with no published manifest stops with the URL it tried.
if run RELEASE_VERSION=2099.1.1 HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay; then
  fail "no manifest: expected failure"
fi
expect_out "could not read the chart version of release 2099.1.1" "no manifest"
pass "a release without release-manifest.json is refused"

# 5. A values file that is neither local nor in the chart stops before the
#    release pins rewrite values.yaml (the pins above would change its digest).
reset_values
if run RELEASE_VERSION=2026.11.19 HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay HELM_EXTRA_VALUES=values-ekss.yaml; then
  fail "missing values: expected failure"
fi
expect_out "values file values-ekss.yaml not found (here or in the chart)" "missing values"
cmp -s "$tmp/work/values.yaml" "$tmp/values.orig" || fail "missing values: values.yaml was rewritten"
compgen -G "$tmp/work/values.yaml.bak-*" >/dev/null && fail "missing values: a pin backup was made"
pass "a missing HELM_EXTRA_VALUES file is refused before values.yaml is touched"

# 6. A pulled chart whose Chart.yaml disagrees is refused.
if run RELEASE_VERSION=2026.11.19 HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay MOCK_PULLED_VERSION=0.7.79; then
  fail "pulled mismatch: expected failure"
fi
expect_out "pulled chart is version 0.7.79, expected 0.7.81" "pulled mismatch"
pass "the pulled chart's own version is checked"

# 7. A local chart directory of another version still points at the OCI chart or the tag.
mkdir -p "$tmp/work/charts/agent-relay"; printf 'name: agent-relay\nversion: 0.7.70\n' >"$tmp/work/charts/agent-relay/Chart.yaml"
if run RELEASE_VERSION=2026.11.19 HELM_CHART=charts/agent-relay; then fail "local mismatch: expected failure"; fi
expect_out "install from oci://ghcr.io/agentworkforce/charts/agent-relay, or in your infra clone run" "local mismatch"
pass "a local chart of the wrong version names both fixes"

# 8. --help prints the whole header, through the last environment variable.
"$TEST_BASH" "$SCRIPT" --help >"$tmp/out"
expect_out "ADMIN_EMAIL" "help"; expect_out "HELM_CHART_VERSION" "help"
grep -q '^set -euo' "$tmp/out" && fail "help: printed code"
pass "--help prints the full header"

# 9. Through step 5: helm upgrade gets the pulled chart, the bundled values files
#    in order, then values.yaml, which now holds the HoopDb layout and first admin
#    (no hidden overlay a later plain upgrade would drop); no dependency build.
reset_values
run RELEASE_VERSION=2026.11.19 HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay MOCK_NS_OK=1 \
    RDS_ADMIN_SECRET_ARN=arn:aws:secretsmanager:us-west-2:111122223333:secret:x \
    HELM_EXTRA_VALUES="values-eks.yaml charts/agent-relay/values-eks-native.yaml" || true
expect_out "==> Result" "step 5: the run did not reach the verdict"
upgrade="$(grep '^helm .*upgrade --install' "$log")" || { cat "$tmp/out" >&2; fail "step 5: no helm upgrade"; }
chart="$(sed -nE 's/^helm pull .* --untardir ([^ ]+).*/\1/p' "$log")/agent-relay"
want="upgrade --install agent-relay $chart -n agent-relay -f $chart/values-eks.yaml -f $chart/values-eks-native.yaml -f values.yaml"
[[ "$upgrade" == *"$want" ]] || fail "step 5: helm got: $upgrade"
[[ "$upgrade" != *hoopdb-layout-values* && "$upgrade" != *--set* ]] || fail "step 5: a hidden overlay is still passed: $upgrade"
for want_line in '      rdsLayout: separate-database' '        key: HOOPDB_MIGRATION_URL' '      existingSecret: search-indexer-owner' 'adminEmail: "owner@corp.test"'; do
  grep -qF -- "$want_line" "$tmp/work/values.yaml" || { cat "$tmp/work/values.yaml" >&2; fail "step 5: values.yaml lacks: $want_line"; }
done
grep -q '^helm dependency' "$log" && fail "step 5: ran helm dependency build"
grep -q 'sha256:1111111111111111111111111111111111111111111111111111111111111111' "$tmp/work/values.yaml" || fail "step 5: pins not applied"
[[ ! -e "$chart" ]] || fail "step 5: the pulled chart was not cleaned up"
pass "helm upgrade installs the pulled chart with its bundled values files in order, the layout written into values.yaml, no dependency build"

# A release's workloads, as kubectl get deployments returns them: the worker
# (S3) and the search indexer (S3 + OpenSearch, SigV4).
DEPLOYMENTS='{"items":[
 {"metadata":{"name":"agent-relay-worker-session-summary-worker"},"spec":{"template":{"spec":{"serviceAccountName":"agent-relay-worker","containers":[{"name":"w","image":"img@sha256:'"$(printf 1%.0s {1..64})"'","env":[{"name":"LOCKER_BUCKET","value":"acme-sessions"}]}]}}}},
 {"metadata":{"name":"agent-relay-search-indexer"},"spec":{"template":{"spec":{"serviceAccountName":"agent-relay-search-indexer","containers":[{"name":"s","image":"img@sha256:'"$(printf 1%.0s {1..64})"'","env":[{"name":"LOCKER_BUCKET","value":"acme-sessions"},{"name":"SEARCH_INDEX_OPENSEARCH_AUTH","value":"sigv4"},{"name":"SEARCH_INDEX_OPENSEARCH_URL","value":"https://vpc-relay-search-abcdefghijklmnopqrstuvwxyz.us-west-2.es.amazonaws.com"},{"name":"SEARCH_INDEX_OPENSEARCH_AWS_REGION","value":"us-west-2"}]}]}}}}]}'
pi_run() { reset_values; run RELEASE_VERSION=2026.11.19 HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay MOCK_NS_OK=1 \
  MOCK_SECRET_OK=1 MOCK_EKS=1 MOCK_DEPLOYMENTS="$DEPLOYMENTS" RDS_ADMIN_SECRET_ARN=arn:aws:secretsmanager:us-west-2:111122223333:secret:x \
  HELM_EXTRA_VALUES="values-eks.yaml values-eks-native.yaml" "$@"; }

# 10. A missing association stops the run before anything changes (no Secrets
#     Manager write, no rds-setup.sh, no helm), with the exact create line.
if pi_run MOCK_ASSOCIATIONS='["agent-relay-search-indexer"]'; then fail "missing association: the run went on"; fi
expect_out "Pod Identity associations are missing (before any change). Nothing has been changed yet." "missing association"
expect_out "aws eks create-pod-identity-association --cluster-name demo --region us-west-2 --namespace agent-relay --service-account agent-relay-worker" "missing association"
! grep -qE '^aws secretsmanager|^helm .*upgrade' "$log" || fail "missing association: something changed before the stop"
! grep -q '1/8' "$tmp/out" || fail "missing association: reached step 1"
pass "a missing Pod Identity association stops the run before any change, with the exact create line"

# 11. POD_IDENTITY_ROLES creates it (opt-in) and the run goes on.
pi_run MOCK_ASSOCIATIONS='["agent-relay-search-indexer"]' POD_IDENTITY_ROLES="agent-relay-worker=arn:aws:iam::123456789012:role/sessions" || true
grep -q '^aws eks create-pod-identity-association .*--service-account agent-relay-worker --role-arn arn:aws:iam::123456789012:role/sessions' "$log" \
  || { cat "$tmp/out" >&2; fail "POD_IDENTITY_ROLES: no create call"; }
expect_out "created the Pod Identity association for agent-relay-worker" "POD_IDENTITY_ROLES"
expect_out "==> 1/8" "POD_IDENTITY_ROLES: the run did not go on"
pass "POD_IDENTITY_ROLES creates the missing association and the run goes on"

# 12. No AWS credentials: UNKNOWN with the manual command, the run goes on;
#     POD_IDENTITY_STRICT=1 stops it.
pi_run MOCK_AWS_ERROR='Unable to locate credentials.' || true
expect_out "Pod Identity: could not be checked (before any change)" "no credentials"
expect_out "==> 1/8" "no credentials: the run did not go on"
if pi_run MOCK_AWS_ERROR='Unable to locate credentials.' POD_IDENTITY_STRICT=1; then fail "POD_IDENTITY_STRICT: went on"; fi
expect_out "POD_IDENTITY_STRICT=1" "POD_IDENTITY_STRICT"
pass "unverifiable Pod Identity is reported and only stops the run with POD_IDENTITY_STRICT=1"

# 13-15. The final table classifies the in-cluster OpenSearch probe, and the run
#        exits non-zero unless every row passes.
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
ALL='["agent-relay-worker","agent-relay-search-indexer"]'
if pi_run MOCK_ASSOCIATIONS="$ALL" MOCK_OS_RESULT="$(b64 '{"kind":"http","status":403,"body":"{\"error\":{\"type\":\"security_exception\",\"reason\":\"no permissions for [cluster:monitor/health]\"}}","who":{"user":"arn:aws:sts::123456789012:assumed-role/sessions/x"}}')"; then
  fail "FGAC 403: exit 0"; fi
grep -E '^    OpenSearch auth +FAIL +.*fine-grained access control' "$tmp/out" >/dev/null || { cat "$tmp/out" >&2; fail "FGAC 403: no table row"; }
expect_out 'PUT _plugins/_security/api/rolesmapping/relayhistory_indexer {"backend_roles":["arn:aws:iam::123456789012:role/sessions"]}' "FGAC 403"
pass "an FGAC 403 is a FAIL row with the exact rolesmapping body, and a non-zero exit"
if pi_run MOCK_ASSOCIATIONS="$ALL" MOCK_OS_RESULT="$(b64 '{"kind":"network","detail":"ENOTFOUND"}')"; then fail "unreachable: exit 0"; fi
grep -E '^    OpenSearch auth +FAIL +.*unreachable from the cluster \(ENOTFOUND\)' "$tmp/out" >/dev/null || { cat "$tmp/out" >&2; fail "unreachable: no table row"; }
pass "an unreachable OpenSearch is a FAIL row"
pi_run MOCK_ASSOCIATIONS="$ALL" MOCK_OS_RESULT="$(b64 '{"kind":"http","status":200,"body":"{}"}')" || true
grep -E '^    OpenSearch auth +PASS ' "$tmp/out" >/dev/null || { cat "$tmp/out" >&2; fail "success: no PASS row"; }
grep -E '^    Pod Identity +PASS ' "$tmp/out" >/dev/null || { cat "$tmp/out" >&2; fail "success: Pod Identity not PASS"; }
pass "a signed request that OpenSearch accepts is a PASS row"

# 16. A fresh install: the cluster answers but the namespace doesn't exist yet.
reset_values
run RELEASE_VERSION=2026.11.19 HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay MOCK_NS_MISSING=1 MOCK_SECRET_OK=1 \
  RDS_ADMIN_SECRET_ARN=arn:aws:secretsmanager:us-west-2:111122223333:secret:x HELM_EXTRA_VALUES="values-eks.yaml values-eks-native.yaml" || true
grep -q '^kubectl --context test-ctx create namespace agent-relay' "$log" || { cat "$tmp/out" >&2; fail "fresh namespace: not created"; }
expect_out "created namespace agent-relay" "fresh namespace"
pass "a fresh install creates the namespace instead of stopping"

# 17. Partial POD_IDENTITY_ROLES: what was created is restarted before the stop,
#     and the message says what changed.
if pi_run MOCK_ASSOCIATIONS='[]' POD_IDENTITY_ROLES="agent-relay-search-indexer=arn:aws:iam::123456789012:role/indexer"; then fail "partial roles: went on"; fi
grep -q 'rollout restart deployment/agent-relay-search-indexer' "$log" || { cat "$tmp/out" >&2; fail "partial roles: created association's pods not restarted"; }
expect_out "Only Pod Identity associations have been created so far: agent-relay-search-indexer." "partial roles"
! grep -q "Nothing has been changed yet" "$tmp/out" || fail "partial roles: claims nothing changed after creating an association"
pass "a partial POD_IDENTITY_ROLES restarts what it created, then stops naming it"

# 18. A restart that failed is retried on the next run (kept in STATE_DIR) and
#     fails the table until it succeeds.
mkdir -p "$tmp/state"; printf ' agent-relay-worker-session-summary-worker\n' >"$tmp/state/pending-pod-identity-restarts"
pi_run MOCK_ASSOCIATIONS='["agent-relay-worker","agent-relay-search-indexer"]' MOCK_OS_RESULT="$(b64 '{"kind":"http","status":200,"body":"{}"}')" || true
grep -q 'rollout restart deployment/agent-relay-worker-session-summary-worker' "$log" || { cat "$tmp/out" >&2; fail "pending restart: not retried"; }
[[ ! -e "$tmp/state/pending-pod-identity-restarts" ]] || fail "pending restart: not cleared after it succeeded"
pass "a pending restart from an earlier run is retried and cleared once it succeeds"


# 19. An exec credential plugin runs once for the script's own kubectl/helm calls
#     (each diagnostic run fetches its own): every call uses the cached token,
#     and the token is never printed.
pi_run MOCK_EXEC=1 MOCK_TOKEN=k8s-aws-v1.SECRET-TOKEN-VALUE MOCK_ASSOCIATIONS="$ALL" \
  MOCK_OS_RESULT="$(b64 '{"kind":"http","status":200,"body":"{}"}')" || true
# Only the long waits (rollout status, helm test) keep the exec plugin.
short_exec="$(grep -B1 '^auth exec' "$log" | grep -E '^(kubectl|helm) ' | grep -vE 'rollout status| test ' || true)"
[[ -z "$short_exec" ]] || { printf '%s\n' "$short_exec" >&2; fail "token cache: a short kubectl/helm call ran the exec plugin"; }
grep -q '^auth token helm' "$log" || fail "token cache: helm did not use the cached token"
grep -q '^auth token kubectl' "$log" || fail "token cache: kubectl did not use the cached token"
! grep -q 'SECRET-TOKEN-VALUE' "$tmp/out" || fail "token cache: the token was printed"
! grep -q 'SECRET-TOKEN-VALUE' "$log" || fail "token cache: the token reached a command line"
expect_out "using one cached cluster token for kubectl and helm (exec credential plugin)" "token cache"
runs=$(grep -c '^exec-plugin run' "$log"); calls=$(grep -c '^auth token' "$log")
(( runs < calls / 4 )) || fail "token cache: $runs plugin runs for $calls calls"
grep -A1 -E '^kubectl .*rollout status|^helm .* test ' "$log" | grep -q '^auth token' && fail "token cache: a long wait (rollout status / helm test) used the cached token"
pass "an exec credential plugin runs once per process, not once per kubectl call ($runs runs, $calls calls), and the token is never printed"

# 20. A refresh that fails (here inside a $(...) subshell, with a token that is
#     always due) falls back to kubectl's own auth for every later call: no call
#     keeps using the stale cached token.
pi_run MOCK_EXEC=1 MOCK_TOKEN=k8s-aws-v1.SECRET-TOKEN-VALUE MOCK_PLUGIN_DELAY=0 MOCK_PLUGIN_FAIL_AFTER=1 \
  MOCK_TOKEN_EXPIRES=2000-01-01T00:00:00Z MOCK_ASSOCIATIONS="$ALL" MOCK_OS_RESULT="$(b64 '{"kind":"http","status":200,"body":"{}"}')" || true
grep -q '^exec-plugin failed' "$log" || fail "refresh failure: the plugin never failed"
first_fail=$(grep -n '^exec-plugin failed' "$log" | head -n1 | cut -d: -f1)
! tail -n +"$first_fail" "$log" | grep -q '^auth token' || { tail -n +"$first_fail" "$log" | grep -n '^auth token' -B1 | head >&2; fail "refresh failure: a later call still used the cached token"; }
tail -n +"$first_fail" "$log" | grep -q '^auth exec' || fail "refresh failure: no later call ran"
pass "a failed token refresh falls back to kubectl's own auth for every later call"

# 21-25. --reset-databases: a read-only preflight Job checks the PostgreSQL
#        version and database ownership before any deployment is scaled down;
#        a reset Job that fails after the scale-down puts the replicas back.
printf 'RESET\n' >"$tmp/reset-answer"
RESET_DEPLOYMENTS='{"items":[{"metadata":{"name":"agent-relay-relay-control"},"spec":{"replicas":2}},{"metadata":{"name":"agent-relay-search-indexer"},"spec":{"replicas":1}}]}'
reset_run() { RUN_INPUT="$tmp/reset-answer" SCRIPT_ARGS=--reset-databases pi_run MOCK_ASSOCIATIONS="$ALL" \
  MOCK_DEPLOYMENTS="$RESET_DEPLOYMENTS" MOCK_OS_RESULT="$(b64 '{"kind":"http","status":200,"body":"{}"}')" "$@"; }
no_reset_job() { # $1: case name. The drop Job was neither submitted nor polled.
  ! grep -q 'get job agent-relay-db-reset' "$log" || fail "$1: drop Job ran"
  if [[ -s "$log.apply" ]]; then
    # Only a log that parses can show the Job is absent.
    jq -se . "$log.apply" >/dev/null || fail "$1: the applied manifests do not parse"
    ! jq -se 'map(select(.metadata.name == "agent-relay-db-reset")) | length > 0' "$log.apply" >/dev/null || fail "$1: the drop Job was submitted"
  fi
}
no_change() { # $1: case name. Nothing scaled, no reset Job, no helm upgrade.
  ! grep -q ' scale ' "$log" || { grep ' scale ' "$log" >&2; fail "$1: a deployment was scaled"; }
  ! grep -q 'get job agent-relay-db-reset' "$log" || fail "$1: the reset Job ran"
  ! jq -se 'map(select(.metadata.name == "agent-relay-db-reset")) | length > 0' "$log.apply" >/dev/null || fail "$1: the reset Job was applied"
  ! grep -qE '^helm .*upgrade' "$log" || fail "$1: helm upgrade ran"
}
for resource in '{"kind":"CronJob","spec":{"suspend":false}}' '{"kind":"Job","status":{"failed":1}}'; do
  inventory="$(jq -nc --argjson item "$resource" '{items:[$item + {metadata:{labels:{"app.kubernetes.io/instance":"agent-relay"}}}]}')"
  if reset_run MOCK_CONTROLLERS="$inventory"; then fail "unfenced writer: reset proceeded"; fi
  expect_out "release has an unfenced controller or pending work" "unfenced writer"
  grep -q 'scale deployment/agent-relay-relay-control --replicas=2' "$log" || fail "unfenced writer: did not restore replicas"
  no_reset_job "unfenced writer"
done
pass "an unsuspended CronJob and a pending Job with no active pod both block the reset"
for late_count in 1 unknown; do
  final_db="$(printf 'DB relaycontrol owner=postgres master_owned=0 rows=workspaces:%s\nDB relaycast absent\nDB hoopdb absent\nDONE' "$late_count")"
  if reset_run MOCK_FINAL_DB="$final_db"; then fail "late data: reset succeeded"; fi
  expect_out "final database check found data or unreadable counts" "late data"
  grep -q 'scale deployment/agent-relay-relay-control --replicas=2' "$log" || fail "late data: replicas not restored"
  no_reset_job "late data"
done
if reset_run MOCK_SCALE_FAIL=1; then fail "scale failure: reset succeeded"; fi
expect_out "scale-down failed" "scale failure"
no_reset_job "scale failure"
pass "data added during confirmation, an unknown final count and failed scale-down each prevent the drop"

if reset_run MOCK_PREFLIGHT_LOG='NOT_OWNER hoopdb'; then fail "preflight NOT_OWNER: went on"; fi
expect_out "database hoopdb is owned by a login the RDS master cannot act as" "preflight NOT_OWNER"
expect_out "Nothing was dropped and no deployment was scaled down." "preflight NOT_OWNER"
no_change "preflight NOT_OWNER"
jq -se 'map(select(.metadata.name == "agent-relay-db-preflight"))[0].spec.template.spec.containers[0]
  | (.env[] | select(.name == "PGOPTIONS") | .value == "-c default_transaction_read_only=on")
    and (.command[2] | contains("NOT_OWNER") and contains("PG_TOO_OLD") and (contains("DROP") | not))' "$log.apply" >/dev/null \
  || { cat "$log.apply" >&2; fail "preflight NOT_OWNER: the preflight Job is not a read-only version and ownership check"; }
pass "--reset-databases: a NOT_OWNER preflight refusal scales nothing down and runs no drop"

if reset_run MOCK_PREFLIGHT_LOG='PG_TOO_OLD 15'; then fail "preflight PG_TOO_OLD: went on"; fi
expect_out "the RDS instance runs PostgreSQL 15; Agent Relay needs PostgreSQL 16 or later. Nothing was dropped and no deployment was scaled down." "preflight PG_TOO_OLD"
no_change "preflight PG_TOO_OLD"
pass "--reset-databases: a PostgreSQL 15 preflight refusal scales nothing down and runs no drop"

if reset_run MOCK_PREFLIGHT_LOG='psql: error: connection refused'; then fail "preflight error: went on"; fi
expect_out "the database preflight failed; nothing was dropped and no deployment was scaled down" "preflight error"
no_change "preflight error"
pass "--reset-databases: a preflight that cannot connect scales nothing down"

if reset_run MOCK_RESET_LOG=$'dropped relaycontrol\nERROR:  database "relaycast" is being accessed by other users'; then fail "reset failure: went on"; fi
expect_out "database reset failed; the databases listed as 'dropped' above are gone" "reset failure"
expect_out "restored the release's deployments to their earlier replica counts" "reset failure"
down=$(grep -n 'scale deployment -l app.kubernetes.io/instance=agent-relay --replicas=0' "$log" | cut -d: -f1)
pre=$(grep -n 'get job agent-relay-db-preflight' "$log" | head -n1 | cut -d: -f1)
[[ -n "$down" && -n "$pre" && "$pre" -lt "$down" ]] || fail "reset failure: the preflight did not run before the scale-down"
tail -n +"$down" "$log" | grep -q 'scale deployment/agent-relay-relay-control --replicas=2' || fail "reset failure: relay-control not restored to 2"
tail -n +"$down" "$log" | grep -q 'scale deployment/agent-relay-search-indexer --replicas=1' || fail "reset failure: search-indexer not restored to 1"
! grep -qE '^helm .*upgrade' "$log" || fail "reset failure: helm upgrade ran"
pass "--reset-databases: a reset Job that fails after the scale-down restores each deployment's replicas, then stops"

if reset_run MOCK_RESET_LOG='NOT_OWNER relaycast' MOCK_RESTORE_FAIL=1; then fail "restore failure: went on"; fi
expect_out "could not restore agent-relay-relay-control: kubectl --context test-ctx -n agent-relay scale deployment/agent-relay-relay-control --replicas=2" "restore failure"
expect_out "Nothing was dropped; some deployments are still at 0: run each 'could not restore' command above." "restore failure"
! grep -q "scaled back up" "$tmp/out" || fail "restore failure: claims the deployments were scaled back up"
pass "--reset-databases: a replica restore that fails prints the exact scale command and says so"

if reset_run MOCK_RESET_LOG='dropped relaycontrol' MOCK_SECRET_DELETE_FAIL=1; then fail "secret cleanup failure: went on"; fi
grep -q 'scale deployment/agent-relay-relay-control --replicas=2' "$log" || { cat "$tmp/out" >&2; fail "secret cleanup failure: replicas not restored"; }
expect_out "could not remove Secret agent-relay-db-admin" "secret cleanup failure"
pass "--reset-databases: a failed Secret cleanup does not skip the replica restore"

if reset_run MOCK_RESET_LOG='dropped relaycontrol' MOCK_RESET_POD_STUCK=1; then fail "stuck reset pod: went on"; fi
grep -q 'delete job agent-relay-db-reset .*--cascade=foreground --wait=true' "$log" || fail "stuck reset pod: the Job was not stopped"
! grep -q 'scale deployment/' "$log" || fail "stuck reset pod: deployments were restored while the reset may still run"
expect_out "to restore agent-relay-relay-control: kubectl --context test-ctx -n agent-relay scale deployment/agent-relay-relay-control --replicas=2" "stuck reset pod"
expect_out "the reset Job could not be confirmed stopped, so the deployments were left at 0" "stuck reset pod"
pass "--reset-databases: a reset Job that cannot be confirmed stopped leaves the replicas at 0 and prints the restore commands"

if reset_run MOCK_RESET_LOG='dropped relaycontrol' MOCK_JOB_DELETE_FAIL=1; then fail "job delete failure: went on"; fi
! grep -q 'scale deployment/' "$log" || fail "job delete failure: deployments were restored with the reset Job still there"
expect_out "the reset Job could not be confirmed stopped, so the deployments were left at 0" "job delete failure"
expect_out "delete job agent-relay-db-reset --cascade=foreground --wait" "job delete failure"
pass "--reset-databases: a failed reset Job delete (with no pod listed) still leaves the replicas at 0"

reset_run || true
expect_out "==> 3/8" "reset success: the run did not go on"
pre=$(grep -n 'get job agent-relay-db-preflight' "$log" | head -n1 | cut -d: -f1)
down=$(grep -n 'scale deployment -l app.kubernetes.io/instance=agent-relay --replicas=0' "$log" | cut -d: -f1)
drop=$(grep -n 'get job agent-relay-db-reset' "$log" | head -n1 | cut -d: -f1)
[[ -n "$pre" && -n "$down" && -n "$drop" && "$pre" -lt "$down" && "$down" -lt "$drop" ]] || fail "reset success: order is not preflight, scale-down, drop"
! grep -q 'scale deployment/' "$log" || fail "reset success: replicas were restored after a successful reset"
pass "--reset-databases: preflight, then scale-down, then drop; the run goes on"


# 26-37. The guarded steps, through the whole script.
# What changes a cluster, a database or Secrets Manager: none of it may run
# before a verified backup.
mutations() { grep -E '^kubectl .* (create|apply|patch|delete|scale|rollout restart|port-forward) |^aws secretsmanager (put|create)|^helm .*(upgrade|install)|^pre ran' "$log" | grep -v -- '--dry-run=client' || true; }
sec() { # name key=value...: a Secret JSON in $tmp/secrets (values base64-encoded)
  local n="$1"; shift
  local data='{}' kv
  for kv in "$@"; do data="$(jq -c --arg k "${kv%%=*}" --arg v "$(printf '%s' "${kv#*=}" | base64 | tr -d '\n')" '. + {($k): $v}' <<<"$data")"; done
  mkdir -p "$tmp/secrets"
  jq -n --arg n "$n" --argjson d "$data" '{kind: "Secret", type: "Opaque", metadata: {name: $n, namespace: "agent-relay",resourceVersion:"1"}, data: $d}' >"$tmp/secrets/$n.json"
}
rm -rf "$tmp/secrets" "$tmp/state"
sec agent-relay-secrets selfhost-encryption-key=deployed-encryption-key SUMMARY_MASTER_KEYS=k1:deployed relaycontrol-introspect-secret=deployed-introspect
sec agent-relay-read-api RELAYHISTORY_READ_API_SECRET='{"supabase_url":"postgresql://x"}'
guard_run() { pi_run MOCK_SECRET_DIR="$tmp/secrets" MOCK_SECRET_OK=0 MOCK_ASSOCIATIONS="$ALL" MOCK_OS_RESULT="$(b64 '{"kind":"http","status":200,"body":"{}"}')" "$@"; }

# 26. A Secret that cannot be read (Forbidden): no backup, so nothing changes.
if guard_run MOCK_SECRET_FORBIDDEN=search-indexer-owner; then fail "forbidden read: went on"; fi
expect_out "could not read Secret search-indexer-owner for the backup" "forbidden read"
expect_out "no verified backup of the install Secrets (above), so nothing was changed" "forbidden read"
[[ -z "$(mutations)" ]] || { mutations >&2; fail "forbidden read: something changed before the stop"; }
! grep -q '0/8' "$tmp/out" || fail "forbidden read: reached step 0"
pass "a backup that cannot read every install Secret stops before any change (no namespace, Secrets Manager, Job or helm call)"

# 27-28. No install Secret: fresh only when helm itself says the release does not exist.
rm -rf "$tmp/secrets.keep"; mv "$tmp/secrets" "$tmp/secrets.keep"; mkdir -p "$tmp/secrets"
if guard_run MOCK_HELM_STATUS_ERROR='Error: Kubernetes cluster unreachable: context "test-ctx" does not exist'; then fail "unreachable: went on"; fi
expect_out "that is not proof of a fresh install (helm status agent-relay: Error: Kubernetes cluster unreachable" "unreachable"
[[ -z "$(mutations)" ]] || { mutations >&2; fail "unreachable: something changed"; }
if guard_run MOCK_RELEASE_EXISTS=1; then fail "release exists, no Secrets: went on"; fi
expect_out "helm status agent-relay: the release exists" "release exists"
[[ -z "$(mutations)" ]] || { mutations >&2; fail "release exists: something changed"; }
guard_run || true
expect_out "fresh install: no install Secret exists and helm says release agent-relay does not exist" "fresh"
expect_out "==> 0/8" "fresh: did not go on"
rm -rf "$tmp/secrets"; mv "$tmp/secrets.keep" "$tmp/secrets"
pass "no install Secret counts as fresh only on helm's own 'release: not found'; an unreachable cluster or an existing release stops"

# 29. A verified backup: private, every key, and the run goes on.
rm -rf "$tmp/state"
guard_run || true
bk="$(ls "$tmp"/state/backups/*-before-*/secrets.json)" || fail "backup: no file"
mode() { if stat -c %a "$1" >/dev/null 2>&1; then stat -c %a "$1"; else stat -f %Lp "$1"; fi; }
[[ "$(mode "$bk")" == 600 ]] || fail "backup: not mode 0600 ($(mode "$bk"))"
[[ "$(mode "$(dirname "$bk")")" == 700 ]] || fail "backup: folder not 0700"
[[ "$(jq -r '.items[] | select(.metadata.name == "agent-relay-secrets") | .data["selfhost-encryption-key"]' "$bk" | base64 -d)" == deployed-encryption-key ]] || fail "backup: lacks the encryption key"
[[ "$(jq '.items | length' "$bk")" == 2 ]] || fail "backup: not exactly the two Secrets that exist"
expect_out "holds the deployed selfhost-encryption-key (byte for byte)" "backup"
expect_out "holds the deployed SUMMARY_MASTER_KEYS (byte for byte)" "backup"
! grep -q 'deployed-encryption-key\|ZGVwbG95ZWQtZW5jcnlwdGlvbi1rZXk' "$log" "$tmp/out" || fail "backup: a key value reached argv or the output"
pass "the backup is 0600 in a 0700 folder, holds every Secret that exists with every key, and no value reaches argv or the output"

# 30. Application keys the cluster holds are never written, and a local copy is never deleted.
f="$tmp/state/secret-files/agent-relay-secrets/selfhost-encryption-key"
mkdir -p "$(dirname "$f")"; printf 'a-different-local-key' >"$f"
guard_run || true
[[ "$(cat "$f")" == a-different-local-key ]] || fail "keys: the local copy was changed or deleted"
expect_out "is not the deployed selfhost-encryption-key: the deployed key is kept" "keys"
grep -q 'patch secret agent-relay-secrets' "$log" || fail "keys: agent-relay-secrets was not patched at all"
grep -q -- '--from-file=selfhost-encryption-key=' "$log" && fail "keys: the deployed encryption key was in the patch"
grep -q -- '--from-file=selfhost-bootstrap-token=' "$log" || fail "keys: a missing key was not written"
pass "a key the cluster holds is never written (its differing local copy is kept and reported); missing keys are"

for race in before-read at-patch; do
  if guard_run MOCK_KEY_RACE="$race"; then fail "key race: went on"; fi
  case "$race" in
    before-read) expect_out "changed after backup" "$race" ;;
    at-patch) expect_out "conditional update" "$race" ;;
  esac
  ! grep -q '^helm .*upgrade' "$log" || fail "key race: reached helm"
done
pass "a key added before the live reread or during the conditional patch prevents overwriting it"
# Every install Secret the backup holds is written the same way (here the ingest
# edge's, which this run writes); one absent from it is created, never patched.
sec agent-relay-ingest-edge-runtime database-url=postgresql://ingest
for race in before-read at-patch; do
  if guard_run MOCK_KEY_RACE="$race" MOCK_RACE_SECRET=agent-relay-ingest-edge-runtime; then fail "ingest race: went on"; fi
  case "$race" in
    before-read) expect_out "agent-relay-ingest-edge-runtime changed after backup" "ingest $race" ;;
    at-patch) expect_out "conditional update of agent-relay-ingest-edge-runtime failed" "ingest $race" ;;
  esac
  ! grep -q '^helm .*upgrade' "$log" || fail "ingest race: reached helm"
done
# Back to the fixture every other case here uses (no ingest-edge Secret in the
# backup), and the create path for that Secret.
rm -f "$tmp/secrets/agent-relay-ingest-edge-runtime.json"
if guard_run MOCK_CREATE_CONFLICT=agent-relay-ingest-edge-runtime; then fail "create conflict: went on"; fi
expect_out "could not create agent-relay-ingest-edge-runtime (it appeared after the backup?)" "create conflict"
! grep -q 'patch secret agent-relay-ingest-edge-runtime' "$log" || fail "create conflict: the Secret was patched instead"
! grep -q '^helm .*upgrade' "$log" || fail "create conflict: reached helm"
pass "any install Secret that changed after the backup, or during its conditional patch, is not overwritten; one created after the backup stops the run"
# Another run on the same STATE_DIR holds the lock: this run stops before the
# saved-login check, any re-key or Secret write.
sleep 60 & lock_pid=$!
mkdir -p "$tmp/state/rekey.lock"; printf '%s %s other-run\n' "$lock_pid" "$(uname -n)" >"$tmp/state/rekey.lock/owner"
if guard_run; then fail "run lock: went on"; fi
expect_out "another configure-rds.sh run on this STATE_DIR holds the re-key lock" "run lock"
! grep -qE 'patch secret|create secret generic agent-relay-secrets|verify-logins|rekey-logins|^helm .*upgrade' "$log" || fail "run lock: checked, re-keyed or wrote while another run held the lock"
[[ "$(cat "$tmp/state/rekey.lock/owner")" == "$lock_pid $(uname -n) other-run" ]] || fail "run lock: the other run's lock was changed"
# --reset-databases too: nothing is scaled or dropped while another run holds the lock.
if RUN_INPUT="$tmp/reset-answer" SCRIPT_ARGS=--reset-databases guard_run MOCK_DEPLOYMENTS="$RESET_DEPLOYMENTS"; then fail "run lock: the reset went on"; fi
expect_out "another configure-rds.sh run on this STATE_DIR holds the re-key lock" "run lock reset"
! grep -qE ' scale |agent-relay-db-reset|Type RESET' "$log" "$tmp/out" || fail "run lock: the reset scaled, prompted or dropped while another run held the lock"
kill "$lock_pid" 2>/dev/null; wait "$lock_pid" 2>/dev/null || true; rm -rf "$tmp/state/rekey.lock"
# Each run holds the lock with its own token while it writes, and releases it:
# two runs in a row both get it (two different tokens), and none is left.
rm -f "$log.lock-owner"
guard_run >/dev/null 2>&1 || true; cp "$log.lock-owner" "$tmp/lock-owner-1" 2>/dev/null || :
[[ ! -e "$tmp/state/rekey.lock" ]] || fail "run lock: the first run left its lock"
rm -f "$log.lock-owner"
guard_run >/dev/null 2>&1 || true; cp "$log.lock-owner" "$tmp/lock-owner-2" 2>/dev/null || :
[[ ! -e "$tmp/state/rekey.lock" ]] || fail "run lock: the second run left its lock"
t1="$(head -n1 "$tmp/lock-owner-1" 2>/dev/null)"; t2="$(head -n1 "$tmp/lock-owner-2" 2>/dev/null)"
[[ "$t1" =~ ^[0-9]+\ [^\ ]+\ [0-9a-f]{32}$ && "$t2" =~ ^[0-9]+\ [^\ ]+\ [0-9a-f]{32}$ && "$t1" != "$t2" ]] \
  || fail "run lock: the runs did not each hold the lock with their own token while writing ('$t1' / '$t2')"
pass "one run per STATE_DIR: a run (a --reset-databases one too) stops before any check, drop, re-key or Secret write while another holds the lock; each run holds it with its own token while writing and releases it, so the next run gets it"

# 31. Master-owned tables in relaycontrol stop the run before step 2, naming the flags.
OWNED=$'SERVER 170007\nDB relaycontrol owner=postgres master_owned=110 tables=104 views=0 sequences=6 types=0 routines=0 schemas=0 other=0 rows=users:1,organizations:1,workspaces:0\nDB relaycast owner=postgres master_owned=0 tables=0 views=0 sequences=0 types=0 routines=0 schemas=0 other=0 rows=none\nDB hoopdb owner=postgres master_owned=0 tables=0 views=0 sequences=0 types=0 routines=0 schemas=0 other=0 rows=none\nDONE'
CLEAN=$'SERVER 170007\nDB relaycontrol owner=control_owner master_owned=0 tables=0 views=0 sequences=0 types=0 routines=0 schemas=0 other=0 rows=users:1,organizations:1\nDB relaycast owner=postgres master_owned=0 tables=0 views=0 sequences=0 types=0 routines=0 schemas=0 other=0 rows=none\nDB hoopdb owner=hoopdb_owner master_owned=0 tables=0 views=0 sequences=0 types=0 routines=0 schemas=0 other=0 rows=none\nDONE'
if guard_run MOCK_DBCHECK_LOG="$OWNED"; then fail "master-owned: went on"; fi
expect_out "decision: reset needed: 110 master-owned object(s)" "master-owned"
expect_out "rerun with --reown-master-objects (keeps every row)" "master-owned"
! grep -q '2/8' "$tmp/out" || fail "master-owned: reached step 2"
! grep -q '^pre ran' "$log" || fail "master-owned: rds-setup.sh pre ran"
jq -se 'map(select(.metadata.name == "agent-relay-db-check"))[0].spec.template.spec.containers[0]
  | (.env[] | select(.name == "PGOPTIONS") | .value == "-c default_transaction_read_only=on") and (.command[2] | contains("ALTER") | not)' "$log.apply" >/dev/null \
  || fail "master-owned: the check Job is not read-only"
pass "master-owned tables stop the run before any database change, with the decision and both flags; the check Job is read-only"

# 32. --reown-master-objects: after pre, before the Secrets; then checked again.
SCRIPT_ARGS=--reown-master-objects guard_run MOCK_DBCHECK_LOG="$OWNED" MOCK_DBCHECK_LOG_AFTER="$CLEAN" || true
expect_out "REOWNED relaycontrol -> control_owner" "reown"
expect_out "re-owned: the master login owns no object in relaycontrol or relaycast any more" "reown"
pre=$(grep -n '^pre ran' "$log" | head -n1 | cut -d: -f1); ro=$(grep -n 'get job agent-relay-db-reown' "$log" | head -n1 | cut -d: -f1)
sw=$(grep -n 'patch secret agent-relay-secrets' "$log" | head -n1 | cut -d: -f1)
[[ -n "$pre" && -n "$ro" && -n "$sw" && "$pre" -lt "$ro" && "$ro" -lt "$sw" ]] || fail "reown: order is not pre, re-own, Secrets"
jq -se 'map(select(.metadata.name == "agent-relay-db-reown"))[0].spec.template.spec | (.volumes | any(.configMap.name == "agent-relay-db-reown")) and (.containers[0].command[2] | contains("REOWN_TARGETS=") and contains("relaycontrol:control_owner relaycast:relaycast_owner"))' "$log.apply" >/dev/null \
  || fail "reown: the Job does not run reown.sql for relaycontrol and relaycast"
expect_out "==> 5/8" "reown: the run did not go on"
pass "--reown-master-objects re-owns after rds-setup.sh pre and before any Secret is written, then proves the master owns nothing"

# 33. A failed re-own (rolled back) stops before the Secrets and helm.
if SCRIPT_ARGS=--reown-master-objects guard_run MOCK_DBCHECK_LOG="$OWNED" MOCK_REOWN_FAIL=1 \
     MOCK_REOWN_LOG="REOWN_FAIL relaycontrol: ERROR:  REOWN: the master login still owns 1 object(s) this re-own does not move (operator +(integer,integer))"; then
  fail "reown failure: went on"; fi
expect_out "the re-own did not complete (above): a failed database's transaction was rolled back" "reown failure"
! grep -qE 'patch secret|create secret generic agent-relay-secrets|^helm .*upgrade' "$log" || fail "reown failure: Secrets or helm changed"
pass "a re-own that fails stops before any Secret or helm change"

# 34. Data in master-owned tables: --reset-databases is refused; a HoopDb the master owns objects in refuses --reown-master-objects.
DATA="${OWNED/workspaces:0/workspaces:3}"
if RUN_INPUT="$tmp/reset-answer" SCRIPT_ARGS=--reset-databases guard_run MOCK_DBCHECK_LOG="$DATA"; then fail "data + reset: went on"; fi
expect_out "decision: data present: STOP." "data + reset"
expect_out "--reset-databases would drop data: key tables hold rows beyond an install seed (above). Nothing was changed. --reown-master-objects keeps every row;" "data + reset"
! grep -q ' scale \|get job agent-relay-db-reset' "$log" || fail "data + reset: scaled or dropped"
# Data in tables the dedicated owners already own: in place OK, but still no reset.
if RUN_INPUT="$tmp/reset-answer" SCRIPT_ARGS=--reset-databases guard_run MOCK_DBCHECK_LOG="${CLEAN/users:1,organizations:1/users:7,organizations:2,workspaces:5}"; then fail "dedicated data + reset: went on"; fi
expect_out "decision: in place OK" "dedicated data + reset"
expect_out "--reset-databases would drop data: key tables hold rows beyond an install seed (above). Nothing was changed. use a new" "dedicated data + reset"
! grep -q ' scale \|get job agent-relay-db-reset\|Type RESET' "$log" "$tmp/out" || fail "dedicated data + reset: scaled, prompted or dropped"
HOOP="${CLEAN/DB hoopdb owner=hoopdb_owner master_owned=0/DB hoopdb owner=postgres master_owned=4}"
if SCRIPT_ARGS=--reown-master-objects guard_run MOCK_DBCHECK_LOG="$HOOP"; then fail "hoopdb + reown: went on"; fi
expect_out "hoopdb holds 4 object(s) owned by the master" "hoopdb + reown"
! grep -q '^pre ran' "$log" || fail "hoopdb + reown: pre ran"
pass "rows beyond the install seed refuse --reset-databases (master-owned or not); master-owned HoopDb objects refuse --reown-master-objects"

# 35. Passwords saved on another machine: the run stops naming the three ways out, nothing written.
rm -rf "$tmp/state" "$log".rekey-*
if guard_run MOCK_PRE_MISSING=1; then fail "missing passwords: went on"; fi
expect_out "has no saved password for: control_owner hoopdb_owner (the install ran from another machine)" "missing passwords"
expect_out "--rekey-missing-logins" "missing passwords"
! grep -qE 'patch secret|create secret generic agent-relay-secrets|rekey' "$log" || fail "missing passwords: Secrets written or a re-key ran"
pass "missing saved passwords stop the run before any Secret is written, naming --rekey-missing-logins"

# 36. --rekey-missing-logins whose sign-ins fail: journal kept, nothing saved; the rerun reuses the passwords and converges.
if SCRIPT_ARGS=--rekey-missing-logins guard_run MOCK_PRE_MISSING=1 MOCK_REKEY_OK=0; then fail "rekey fail: went on"; fi
expect_out "not every login proved its new password" "rekey fail"
j="$(ls -d "$tmp"/state/rekey-pending/*)" || fail "rekey fail: no journal"
[[ ! -e "$tmp/state/passwords/control_owner" ]] || fail "rekey fail: a password was saved"
! grep -qE 'patch secret|create secret generic agent-relay-secrets' "$log" || fail "rekey fail: Secrets written"
cp "$j/pw-control_owner" "$tmp/pw1"
# A plain rerun is refused while the journal is pending.
if guard_run MOCK_PRE_MISSING=1; then fail "pending journal: went on"; fi
expect_out "an unfinished login re-key is pending" "pending journal"
SCRIPT_ARGS=--rekey-missing-logins guard_run MOCK_PRE_MISSING=1 MOCK_REKEY_OK=1 || true
expect_out "2 login(s) re-keyed" "rekey converge"
[[ ! -e "$j" ]] || fail "rekey converge: the journal was not removed"
cmp -s "$tmp/pw1" "$tmp/state/passwords/control_owner" || fail "rekey converge: the rerun did not reuse the journal's password"
last="$(ls -d "$log".rekey-* | sort -t- -k2 -n | tail -n1)"
cmp -s "$tmp/pw1" "$last/pw-control_owner" || fail "rekey converge: the Job did not get the journal's password"
[[ "$(cat "$last/roles")" == $'control_owner\nhoopdb_owner' ]] || fail "rekey converge: wrong logins"
expect_out "==> 4/8" "rekey converge: the run did not go on"
! grep -q "$(cat "$tmp/pw1")" "$log" "$tmp/out" || fail "rekey: a password reached argv or the output"
pass "--rekey-missing-logins: a failed sign-in keeps the journal and blocks plain reruns; the rerun reuses the same passwords, saves them and goes on"

# 38. A Job that failed on the old credentials is deleted before helm upgrade
#     (Helm never reruns a Job whose name still exists); a completed or running one is kept.
guard_run MOCK_OLD_JOBS=1 || true
del=$(grep -n 'delete job relay-control-migrate-4f40' "$log" | head -n1 | cut -d: -f1)
up=$(grep -n '^helm .*upgrade --install' "$log" | head -n1 | cut -d: -f1)
[[ -n "$del" && -n "$up" && "$del" -lt "$up" ]] || { cat "$tmp/out" >&2; fail "failed Job: not deleted before helm upgrade"; }
! grep -q 'delete job relaycast-migrate-done\|delete job relaycast-migrate-running\|delete job relaycast-migrate-retrying' "$log" || fail "failed Job: a completed or running Job was deleted"
expect_out "deleted the failed Job relay-control-migrate-4f40: helm runs it again with the Secrets above" "failed Job"
pass "a Job that failed on the old credentials is deleted before helm upgrade, so Helm runs it again; completed and running Jobs are kept"

# 39. Unreadable key-table counts refuse --reset-databases (treated as data).
if RUN_INPUT="$tmp/reset-answer" SCRIPT_ARGS=--reset-databases guard_run MOCK_DBCHECK_LOG="${CLEAN/users:1,organizations:1/users:unknown}"; then fail "unknown + reset: went on"; fi
expect_out "--reset-databases refused: some key-table row counts could not be read (above)" "unknown + reset"
! grep -q ' scale \|get job agent-relay-db-reset\|Type RESET' "$log" "$tmp/out" || fail "unknown + reset: scaled, prompted or dropped"
pass "unreadable key-table counts refuse --reset-databases before the prompt"

# 40. A re-own whose second check cannot decide is not proven: stop before the Secrets.
if SCRIPT_ARGS=--reown-master-objects guard_run MOCK_DBCHECK_LOG="$OWNED" MOCK_DBCHECK_LOG_AFTER="${CLEAN/DB relaycast owner=postgres master_owned=0 tables=0 views=0 sequences=0 types=0 routines=0 schemas=0 other=0 rows=none/DB relaycast ERROR timeout}"; then
  fail "unproven re-own: went on"; fi
expect_out "the database check after the re-own could not decide (above), so the re-own is not proven" "unproven re-own"
! grep -qE 'patch secret|create secret generic agent-relay-secrets|^helm .*upgrade' "$log" || fail "unproven re-own: Secrets or helm changed"
pass "a re-own whose second check cannot decide stops before any Secret or helm change"

# 41. A restart owed by an earlier run that stopped after writing Secrets is done
#     now, and only then cleared; with nothing changed and nothing owed, none.
rm -rf "$tmp/state"; mkdir -p "$tmp/state"; printf 'release=agent-relay namespace=agent-relay\n' >"$tmp/state/pending-secret-restart"
foreign_marker="$tmp/state/pending-secret-restart-$(printf '%s\n' test-ctx agent-relay second-release | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')"
printf 'release=second-release namespace=agent-relay\n' >"$foreign_marker"
guard_run || true
[[ -s "$foreign_marker" ]] || fail "cleared another release's marker"
grep -q 'rollout restart deployment -l app.kubernetes.io/instance=agent-relay' "$log" || { cat "$tmp/out" >&2; fail "owed restart: not done"; }
expect_out "an earlier run changed Secrets and stopped before restarting them" "owed restart"
[[ -e "$tmp/state/pending-secret-restart" ]] || fail "owed restart: not cleared after it succeeded"
guard_run || true
! grep -q 'rollout restart deployment -l app.kubernetes.io/instance=agent-relay' "$log" || fail "no change: restarted anyway"
[[ -e "$tmp/state/pending-secret-restart" ]] || fail "no change: a restart left owed"
pass "a restart an earlier run owed (Secrets written, then stopped) is done by the next run and cleared only then; none when nothing changed"

# 42. Saved passwords another machine has since re-keyed: every saved dedicated
#     login must sign in before step 4 writes any Secret.
rm -rf "$tmp/state" "$log".rekey-*
if guard_run MOCK_LAYOUT=dedicated MOCK_STALE="control_owner relaycast_runtime"; then fail "stale passwords: went on"; fi
expect_out "the saved passwords of these logins no longer sign in: control_owner relaycast_runtime" "stale passwords"
! grep -qE 'patch secret|create secret generic agent-relay-secrets|^helm .*upgrade' "$log" || fail "stale passwords: a Secret or helm changed"
[[ "$(wc -l <"$log.verify/roles" | tr -d ' ')" == 15 && ! -e "$log.verify/PGPASSWORD" ]] || fail "stale passwords: the sign-in Job did not check the 15 password logins, or got the master login"
! grep -qx bulls96_session_erase_search "$log.verify/roles" || fail "stale passwords: checked the passwordless NOLOGIN eraser"
! grep -qx bulls96_digest_narrative "$log.verify/roles" || fail "stale passwords: signed in as the NOLOGIN-by-default digest narrative role"
SCRIPT_ARGS=--rekey-missing-logins guard_run MOCK_LAYOUT=dedicated MOCK_STALE="control_owner relaycast_runtime" MOCK_REKEY_OK=1 || true
last="$(ls -d "$log".rekey-* | sort -t- -k2 -n | tail -n1)"
[[ "$(cat "$last/roles")" == $'control_owner\nrelaycast_runtime' ]] || fail "stale passwords + flag: re-keyed other logins than the stale ones"
expect_out "2 login(s) re-keyed" "stale passwords + flag"
expect_out "==> 4/8" "stale passwords + flag: did not go on"
guard_run MOCK_LAYOUT=dedicated || true
expect_out "every saved dedicated-login password signs in" "fresh passwords"
expect_out "==> 4/8" "fresh passwords: did not go on"
pass "saved passwords that no longer sign in (re-keyed from another machine) stop the run before any Secret; --rekey-missing-logins re-keys exactly those"

# 43. A verification Job that stopped part way checked nothing: stop, and re-key nobody.
rm -rf "$tmp/state" "$log".rekey-*
if SCRIPT_ARGS=--rekey-missing-logins guard_run MOCK_LAYOUT=dedicated MOCK_VERIFY_PARTIAL=1 MOCK_REKEY_OK=1; then fail "partial verify: went on"; fi
expect_out "could not check the saved passwords" "partial verify"
! ls "$log".rekey-* >/dev/null 2>&1 || fail "partial verify: re-keyed logins that were never checked"
pass "a sign-in check that did not report every login stops the run and re-keys nobody"


if SCRIPT_ARGS=--rekey-missing-logins guard_run MOCK_LAYOUT=dedicated MOCK_STALE=control_owner MOCK_UNKNOWN=relaycast_runtime; then fail "inconclusive login: went on"; fi
expect_out "could not check the saved passwords" "inconclusive login"
! ls "$log".rekey-* >/dev/null 2>&1 || fail "inconclusive login: rekey ran"
if guard_run MOCK_LAYOUT=dedicated MOCK_LOGIN_DELETE_FAIL=1; then fail "cleanup failure: continued"; fi
[[ "$(grep -c 'delete --raw /api/v1/namespaces/agent-relay/secrets/agent-relay-verify-logins' "$log")" == 2 ]] || fail "verify cleanup: parent did not retry"
expect_out "kubectl --context test-ctx delete --raw" "verify cleanup"
pass "an inconclusive result blocks all rotations and the parent retries and reports verify Secret deletion"

rm -rf "$tmp/state" "$log".rekey-*
SCRIPT_ARGS=--rekey-missing-logins guard_run MOCK_PRE_MISSING=1 MOCK_MISSING_ERASER=1 MOCK_REKEY_OK=1 || true
[[ -s "$tmp/state/passwords/bulls96_session_erase_search" ]] || fail "missing eraser placeholder"
[[ -s "$log.rekey-0/roles" ]] && ! grep -qx bulls96_session_erase_search "$log.rekey-0/roles" || fail "NOLOGIN eraser sent to ALTER"
expect_out "2 login(s) re-keyed" "missing eraser"
pass "the pinned helper receives its required local eraser file while only login roles are re-keyed"

# The digest narrative role: NOLOGIN by default (operator erase refuses every
# delete while it can log in), so it is neither signed in with nor re-keyed;
# PROVISION_DIGEST_NARRATIVE_LOGIN=1 (the narrative writer) checks it like any login.
rm -rf "$tmp/state" "$log".rekey-* "$log.verify"
SCRIPT_ARGS=--rekey-missing-logins guard_run MOCK_PRE_MISSING=1 MOCK_MISSING_DIGEST=1 MOCK_REKEY_OK=1 || true
[[ -s "$tmp/state/passwords/bulls96_digest_narrative" ]] || fail "missing digest narrative placeholder"
[[ -s "$log.rekey-0/roles" ]] && ! grep -qx bulls96_digest_narrative "$log.rekey-0/roles" || fail "NOLOGIN digest narrative role sent to ALTER"
expect_out "2 login(s) re-keyed" "missing digest narrative"
rm -rf "$tmp/state" "$log".rekey-* "$log.verify"
guard_run MOCK_LAYOUT=dedicated PROVISION_DIGEST_NARRATIVE_LOGIN=1 || true
[[ "$(wc -l <"$log.verify/roles" | tr -d ' ')" == 16 ]] && grep -qx bulls96_digest_narrative "$log.verify/roles" \
  || fail "PROVISION_DIGEST_NARRATIVE_LOGIN=1: the digest narrative login was not signed in with"
rm -rf "$tmp/state" "$log".rekey-* "$log.verify"
if guard_run MOCK_LAYOUT=dedicated PROVISION_DIGEST_NARRATIVE_LOGIN=1 MOCK_NOLOGIN=bulls96_digest_narrative; then
  fail "PROVISION_DIGEST_NARRATIVE_LOGIN=1 with a NOLOGIN role: went on"
fi
expect_out "bulls96_digest_narrative is NOLOGIN in the database (its saved password is accepted)" "digest narrative NOLOGIN"
expect_out "ALTER ROLE bulls96_digest_narrative LOGIN;" "digest narrative NOLOGIN remedy"
! grep -qE 'patch secret|create secret generic agent-relay-secrets|^helm .*upgrade' "$log" || fail "digest narrative NOLOGIN: wrote a Secret or ran helm"
if guard_run PROVISION_DIGEST_NARRATIVE_LOGIN=yes; then fail "PROVISION_DIGEST_NARRATIVE_LOGIN=yes: went on"; fi
expect_out "PROVISION_DIGEST_NARRATIVE_LOGIN must be 0 or 1" "digest narrative flag"
pass "the digest narrative role is left out of the sign-in check and re-key unless PROVISION_DIGEST_NARRATIVE_LOGIN=1"
