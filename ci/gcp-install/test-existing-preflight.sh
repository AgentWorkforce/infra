#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
export PATH="$fixture:$PATH" GCP_PROJECT_ID=fixture GCP_PROJECT_NUMBER=123 GCP_REGION=region GKE_CLUSTER=cluster NAMESPACE=app
export INVENTORY_MARKER="$fixture/inventory-started"
cat > "$fixture/gcloud" <<'MOCK'
#!/bin/sh
case "$1 $2" in
  'projects describe') echo 123 ;;
  'container clusters') echo '{"endpoint":"192.0.2.1","nodePools":[]}' ;;
  'secrets list') touch "$INVENTORY_MARKER"; echo manager-secret ;;
  *) exit 2 ;;
esac
MOCK
cat > "$fixture/kubectl" <<'MOCK'
#!/bin/sh
case "$*" in
  'config current-context') echo "${TEST_CONTEXT:-gke_fixture_region_cluster}" ;;
  *'config view'*) echo "${TEST_SERVER:-https://192.0.2.1}" ;;
  *'get secrets'*) echo 'projected-secret Opaque 1 1d' ;;
  *'get deployments,'*) cat <<'JSON'
{"items":[{"kind":"CronJob","metadata":{"name":"rotate"},"spec":{"jobTemplate":{"spec":{"template":{"spec":{"imagePullSecrets":[{"name":"pull"}],"volumes":[{"projected":{"sources":[{"secret":{"name":"projected-secret"}}]}}],"containers":[{"envFrom":[{"secretRef":{"name":"env-secret"}}]}],"initContainers":[{"env":[{"valueFrom":{"secretKeyRef":{"name":"init-secret"}}}]}]}}}}}},{"kind":"Pod","metadata":{"name":"ordinary"},"spec":{"containers":[{"name":"app"}]}}]}
JSON
  ;;
  *'get pdb') exit 0 ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$fixture/gcloud" "$fixture/kubectl"
preflight=docs/gcp-install/existing-cluster-preflight.sh
for mismatch in GCP_PROJECT_NUMBER=999 TEST_CONTEXT=other TEST_SERVER=https://192.0.2.2; do
  if env "$mismatch" "$preflight" > "$fixture/output"; then
    echo "Preflight accepted $mismatch" >&2
    exit 1
  fi
  test ! -e "$INVENTORY_MARKER"
done
"$preflight" > "$fixture/output"
test -e "$INVENTORY_MARKER"
printf 'CronJob\trotate\t%s\n' env-secret init-secret projected-secret pull > "$fixture/expected"
grep '^CronJob' "$fixture/output" | diff -u "$fixture/expected" -
grep -Fxq manager-secret "$fixture/output"
grep -Fxq projected-secret "$fixture/output"
