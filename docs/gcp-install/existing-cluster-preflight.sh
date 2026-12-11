#!/usr/bin/env bash
# Read-only inventory for the manually provisioned Standard GKE profile.
set -euo pipefail
: "${GCP_PROJECT_ID:?}" "${GCP_PROJECT_NUMBER:?}" "${GCP_REGION:?}" "${GKE_CLUSTER:?}" "${NAMESPACE:?}"
p=$GCP_PROJECT_ID
context="gke_${p}_${GCP_REGION}_${GKE_CLUSTER}"
[[ $(gcloud projects describe "$p" --format='value(projectNumber)') == "$GCP_PROJECT_NUMBER" ]] || exit 1
[[ $(kubectl config current-context) == "$context" ]] || exit 1
cluster=$(gcloud container clusters describe "$GKE_CLUSTER" --location "$GCP_REGION" --project "$p" --format=json)
server=$(kubectl --context "$context" config view --minify -o jsonpath='{.clusters[0].cluster.server}')
jq -e --arg server "$server" '(.autopilot.enabled != true) and
  ([.endpoint,.privateClusterConfig.privateEndpoint,.privateClusterConfig.publicEndpoint,
    .controlPlaneEndpointsConfig.dnsEndpointConfig.endpoint] | any(. != null and ("https://" + .) == $server))' <<<"$cluster" >/dev/null
jq '{network,subnetwork,locations,masterAuthorizedNetworksConfig,nodePools:
  [.nodePools[] | {name,locations,serviceAccount:.config.serviceAccount,machineType:.config.machineType,
  diskSizeGb:.config.diskSizeGb,autoscaling,upgradeSettings}]}' <<<"$cluster"
k=(kubectl --context "$context" --namespace "$NAMESPACE")
gcloud secrets list --project "$p" --format='value(name)'
"${k[@]}" get secrets --no-headers | awk '{print $1}'
"${k[@]}" get deployments,statefulsets,daemonsets,jobs,cronjobs,pods -o json | jq -r '
  .items[] | . as $w | (.spec.jobTemplate.spec.template.spec // .spec.template.spec // .spec) as $s |
  [($s.imagePullSecrets[]?.name), ($s.volumes[]? | .secret.secretName, .projected.sources[]?.secret.name),
   (($s.containers[]?, $s.initContainers[]?, $s.ephemeralContainers[]?) |
      .env[]?.valueFrom.secretKeyRef.name, .envFrom[]?.secretRef.name)] |
  map(select(type == "string")) | unique[] | [$w.kind,$w.metadata.name,.] | @tsv'
"${k[@]}" get pdb
