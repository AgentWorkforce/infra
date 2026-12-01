# Sourced by the databaseGuard.repair scenarios (10-14). Needs env.sh first.
fail=0
# The customer's values without the HoopDb layout configure-rds.sh would write
# (rdsLayout, the migration owner Secret, the search bootstrap Secret): with
# databaseGuard.repair the chart sets them itself.
if [[ -z "${KEEP_CUSTOMER_VALUES:-}" ]]; then
  SOURCE_VALUES="$CUSTOMER_VALUES"   # the selected fixture (env.sh default: values-poc.yaml)
  CUSTOMER_VALUES="$W/customer/values-poc-bare.yaml"
  yq 'del(.["sessions-pipeline"].worker.migrations.rdsLayout) | del(.["sessions-pipeline"].worker.migrations.hoopdb) | del(.["sessions-pipeline"].searchIndexer.bootstrap.existingSecret)' \
    "$SOURCE_VALUES" >"$CUSTOMER_VALUES"
  HELM_VALUES=(-f "$INFRA/charts/agent-relay/values-eks.yaml" -f "$INFRA/charts/agent-relay/values-eks-native.yaml" -f "$W/customer/values-ca.yaml" -f "$CUSTOMER_VALUES")
fi
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

# follow_job <job> <file>: streams the Job's log to <file> in the background
# (a succeeded hook Job is deleted at once, so its log is kept this way).
FOLLOW_PIDS=()
follow_job() {
  # A Job of that name left by an earlier run (a failed hook stays) would be
  # followed instead of this run's: remove it first (Helm deletes it anyway).
  k delete job "$1" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  : >"$2"
  ( for _ in $(seq 1 600); do
      if k get job "$1" >/dev/null 2>&1 && k logs "job/$1" -f >"$2" 2>/dev/null; then break; fi
      sleep 1
    done ) &
  FOLLOW_PIDS+=($!)
}
# join_follows: wait for every follower to have its Job's whole log (its
# `kubectl logs -f` ends with the Pod); after 10 minutes, fail loudly.
join_follows() {
  local p rc=0 done
  for p in "${FOLLOW_PIDS[@]}"; do
    done=0
    for _ in $(seq 1 600); do kill -0 "$p" 2>/dev/null || { done=1; break; }; sleep 1; done
    [[ "$done" == 1 ]] || { echo "FAIL a hook log follower did not finish in 10 minutes"; fail=1; rc=1; }
  done
  FOLLOW_PIDS=()
  return $rc
}

# wait_activation <out-dir>: the activation Job of the release's current
# revision (agent-relay-db-activate-r<revision>) completes; its log kept.
wait_activation() {
  local rev job
  rev="$(helm --kube-context "$KCTX" status agent-relay -n agent-relay -o json | jq -r .version)"
  job="agent-relay-db-activate-r$rev"
  for _ in $(seq 1 120); do
    k get job "$job" >/dev/null 2>&1 && break; sleep 5
  done
  k get job "$job" >/dev/null 2>&1 || job=""
  [[ -n "$job" ]] || { echo "no db-activate Job"; return 1; }
  local state=""
  for _ in $(seq 1 360); do
    state="$(k get job "$job" -o json | jq -r '[.status.conditions[]? | select(.status == "True") | .type] | map(select(. == "Complete" or . == "Failed")) | first // empty')"
    [[ -n "$state" ]] && break; sleep 5
  done
  k logs "job/$job" >"$1/activate.log" 2>&1 || true
  echo "$job: ${state:-timeout}"
  [[ "$state" == Complete ]]
}

# status <out-dir>: rollouts, then helm test; the table goes to <out-dir>/status.txt.
status() {
  kubectl --context "$KCTX" -n agent-relay rollout status deployment -l app.kubernetes.io/instance=agent-relay --timeout=420s >/dev/null 2>&1 || true
  k get deploy >"$1/deploy.txt"; k get jobs >"$1/jobs.txt"; k get pods >"$1/pods.txt"
  helm --kube-context "$KCTX" test agent-relay -n agent-relay --logs --timeout 5m >"$1/helm-test.txt" 2>&1 || true
  sed -n '/^Agent Relay install status/,/^\(HEALTHY\|UNHEALTHY\)/p' "$1/helm-test.txt" >"$1/status.txt"
  cat "$1/deploy.txt"; cat "$1/status.txt"
}

# The rows kind cannot make healthy: no S3 bucket or OpenSearch domain exists
# here, so what reads them (search bootstrap, search indexer, workers that load
# S3 objects, their reachability rows) stays red. The search indexer's login
# gets USAGE on schema sessions from the search bootstrap, which needs
# OpenSearch, so its database row is red here too. Every other row must be ok.
KIND_EXPECTED_RED='(s3|search) |search-indexer|worker-session-|read-api|ingest-edge|pod identity'

# db_rows_ok <status.txt>: every database row ok, but the search indexer's
# "no USAGE on schema sessions" (granted by the search bootstrap; no OpenSearch here).
db_rows_ok() {
  grep -qE "^  database  " "$1" && ! grep -E "^  database  " "$1" | grep -v "  ok  " | grep -qv "search-indexer-runtime: .*no USAGE on schema sessions"
}
# jobs_ok: every Job of the release completed, but the search bootstrap (no OpenSearch here).
jobs_ok() {
  local json bad
  json="$(k get jobs -l app.kubernetes.io/instance=agent-relay -o json)" || return 1
  bad="$(jq -er '[.items[] | select(.metadata.name | test("search-indexer-bootstrap") | not) | select((.status.succeeded // 0) < 1) | .metadata.name] | join(" ")' <<<"$json")" || return 1
  [[ -z "$bad" ]]
}
# repair_restarts <file>: the Deployments the repair hook itself restarted (by annotation).
repair_restarts() {
  k get deploy -o json | jq -r '.items[] | "\(.metadata.name) \(.spec.template.metadata.annotations["agentworkforce.dev/db-repair-restart"] // "-") \(.spec.template.metadata.annotations["kubectl.kubernetes.io/restartedAt"] // "-")"' | grep " db-repair revision" | sort >"$1" || true
}

no_secret_logs() { # <file>...: each exists, and no URL, generated (48-hex) password or the master password reached it
  local f
  for f in "$@"; do [[ -r "$f" ]] || { echo "    (missing log: $f)"; return 1; }; done
  ! grep -Eq 'postgres(ql)?://|(^|[^0-9a-f])[0-9a-f]{48}([^0-9a-f]|$)' "$@" && ! grep -qF "$MASTER_PW" "$@"
}
