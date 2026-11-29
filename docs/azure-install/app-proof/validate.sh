#!/usr/bin/env bash
set -euo pipefail
: "${SUBSCRIPTION_ID:?}" "${APP_GROUP:?}" "${RUN_ID:?}" "${CLUSTER_NAME:?}" "${NODE_GROUP:?}" "${REGISTRY_NAME:?}" "${PUBLISHER_OBJECT_ID:?}"
umask 077
template=$(mktemp --suffix=.json)
trap 'rm -f "$template"' EXIT
python3 "$(dirname "$0")/bind_template.py" > "$template"
sha256sum "$template"
az deployment group validate --subscription "$SUBSCRIPTION_ID" --resource-group "$APP_GROUP" \
  --validation-level ProviderNoRbac --template-file "$template" --parameters \
  runId="$RUN_ID" clusterName="$CLUSTER_NAME" nodeGroup="$NODE_GROUP" \
  registryName="$REGISTRY_NAME" publisherObjectId="$PUBLISHER_OBJECT_ID"
