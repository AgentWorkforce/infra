# Sourced by every step. Everything lives under $W; nothing touches ~/.kube/config.
# CLUSTER / PG_CONTAINER / W let several runs share one Docker host.
E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
W="${W:-$HOME/cfgrds-test}"
INFRA="${INFRA:-$(cd "$E2E_DIR/../../../.." && pwd)}"
export KUBECONFIG="$W/kubeconfig"
export CLUSTER="${CLUSTER:-cfgrds-test}"
export KCTX="kind-$CLUSTER"
export PG_CONTAINER="${PG_CONTAINER:-cfgrds-pg}"
export RDS_HOST=cfgrds-test.cabc123xyz45.us-west-2.rds.amazonaws.com
export AWS_REGION=us-west-2
export PATH="$E2E_DIR/shims:$W/bin:$HOME/.local/bin:$PATH"
# USE_HELM: a directory whose helm runs instead (an older Helm 3 for the compat steps).
if [[ -n "${USE_HELM:-}" ]]; then export PATH="$USE_HELM:$PATH"; fi
export SHIM_DIR="$E2E_DIR/shims" SM_DIR="$W/secretsmanager" TEST_CA="$W/certs/ca.crt"
# Test credentials (the fake master password, Secrets Manager stand-in, state
# dirs) stay private to this user, also on a shared runner.
umask 077
mkdir -p "$W" "$SM_DIR"
chmod 700 "$W" "$SM_DIR"
[[ -s "$W/master.pw" ]] || openssl rand -hex 16 > "$W/master.pw"
chmod 600 "$W/master.pw"
MASTER_PW="$(cat "$W/master.pw")"
k() { kubectl --context "$KCTX" -n agent-relay "$@"; }
# Docker Desktop over SSH: its credential helper needs the keychain; public pulls don't.
if [[ -S "$HOME/.docker/run/docker.sock" ]]; then export DOCKER_HOST="unix://$HOME/.docker/run/docker.sock"; fi
export DOCKER_CONFIG="$W/docker-config"
mkdir -p "$DOCKER_CONFIG"; echo '{"credsStore":"cfgrds"}' > "$DOCKER_CONFIG/config.json"
export PG_MAJOR="${PG_MAJOR:-16}"
# The chart install every scenario uses (examples/aws/README.md).
CUSTOMER_VALUES="${CUSTOMER_VALUES:-$W/customer/values-poc.yaml}"
HELM_VALUES=(-f "$INFRA/charts/agent-relay/values-eks.yaml" -f "$INFRA/charts/agent-relay/values-eks-native.yaml" -f "$W/customer/values-ca.yaml" -f "$CUSTOMER_VALUES")
helm_ar() { # helm <verb> agent-relay with the customer's values; extra args after
  local verb="$1"; shift
  helm --kube-context "$KCTX" "$verb" agent-relay "$INFRA/charts/agent-relay" -n agent-relay "${HELM_VALUES[@]}" "$@"
}
# Database-URL keys of the five install Secrets (examples/aws/secrets 01-05).
DB_KEYS='database-url database-migrations-url HOOPDB_URL HOOPDB_MIGRATION_URL database-owner-url database-runtime-url RELAYHISTORY_READ_API_SECRET RELAYHISTORY_PIPELINE_CONSUMER_SECRET'
SECRETS='agent-relay-secrets agent-relay-read-api agent-relay-ingest-edge-runtime search-indexer-runtime search-indexer-owner'
# snapshot <dir>: per Secret, every key name and a sha256 of every non-database
# value (no value is ever written), plus the login each database URL uses.
snapshot() {
  mkdir -p "$1"
  local s
  for s in $SECRETS; do
    # A Secret that cannot be read is recorded as such; compare.py fails on it.
    if ! k get secret "$s" -o json >"$1/.$s.json" 2>/dev/null; then rm -f "$1/.$s.json"; echo "SNAPSHOT-ERROR could not read Secret $s" >"$1/$s.txt"; continue; fi
    DB_KEYS="$DB_KEYS" python3 "$E2E_DIR/snapshot.py" <"$1/.$s.json" >"$1/$s.txt" || echo "SNAPSHOT-ERROR could not parse Secret $s" >"$1/$s.txt"
    rm -f "$1/.$s.json"
  done
}
