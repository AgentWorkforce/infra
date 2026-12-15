#!/usr/bin/env bash
# Render the GKE proof with the PostgreSQL backend and CA from the GCP guide.
# Retain old workload names so this upgrade needs no unrelated rename cutover.
set -euo pipefail
cd "$(dirname "$0")/../../.."
helm template ci charts/agent-relay --is-upgrade \
  -f charts/agent-relay/values-gcp-proof.yaml \
  -f charts/agent-relay/ci/gcp-proof-values.yaml \
  --set sessions-pipeline.worker.legacyResourceNames=true \
  --set relaycast.runtime.backend=postgres,relaycast.retention.messageTtlDays=null \
  --set relaycast.postgresCa.enabled=true,relaycast.postgresCa.configMap=cloud-sql-ca |
  yq -N -o=json -I=0 'select(.kind == "ConfigMap" or .kind == "Job" or .kind == "Pod")' |
  jq -se '
    any(.[]; .kind == "Job" and .metadata.name == "ci-db-guard" and
        (.metadata.annotations["helm.sh/hook"] | contains("pre-upgrade"))) and
    any(.[]; .kind == "Pod" and .metadata.name == "ci-status" and
        .metadata.annotations["helm.sh/hook"] == "test") and
    ([.[] | select(.kind == "ConfigMap" and .data["targets.json"])] |
      (map(.metadata.name) | sort) == ["ci-db-guard", "ci-status"] and
      all(.[]; .data["targets.json"] | fromjson |
        (map(select(.role == "HoopDb owner").format) | sort) == ["json", "url"] and
        any(.[]; .role == "HoopDb runtime") and
        any(.[]; .role == "search indexer runtime") and
        all(.[]; .allowMaster == (.role == "HoopDb owner"))))
  '
