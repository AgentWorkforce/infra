#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
# Satisfy unrelated required umbrella values while leaving FGAC at its defaults.
render=(helm template proof charts/agent-relay -f charts/agent-relay/values-gcp-proof.yaml
  -f charts/agent-relay/ci/gcp-proof-values.yaml)
out=$("${render[@]}")
if grep -Eq '^# Source: agent-relay/templates/opensearch-fgac.yaml|name: proof-fgac|/var/run/fgac' <<<"$out"; then
  echo "default render contains FGAC resources or credential references" >&2
  exit 1
fi
digest=$(printf '%064d' 0)
out=$("${render[@]}" --show-only templates/opensearch-fgac.yaml --set opensearchFgac.enabled=true \
  --set "opensearchFgac.image=operator@sha256:$digest" --set opensearchFgac.existingAdminSecret=proof-admin \
  --set opensearchFgac.indexerRoleArn=arn:aws:iam::000000000000:role/indexer \
  --set opensearchFgac.readerRoleArn=arn:aws:iam::000000000000:role/reader)
test "$(yq '.kind' <<<"$out")" = Job
test "$(yq '.spec.template.spec.volumes[0].secret.secretName' <<<"$out")" = proof-admin
test "$(yq '.spec.template.spec.automountServiceAccountToken' <<<"$out")" = false
test "$(yq '.spec.template.spec.containers[0].args[2]' <<<"$out")" = --admin-secret
diff -u scripts/selfhost/opensearch-roles.sh <(yq -r '.spec.template.spec.containers[0].args[0]' <<<"$out" | sed '${/^$/d;}')
echo "FGAC default and enabled renders passed"
