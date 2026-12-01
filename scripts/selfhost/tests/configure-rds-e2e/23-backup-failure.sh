#!/usr/bin/env bash
# A Secret the operator's identity may not read: configure-rds.sh must stop
# before it changes anything (no verified backup, no change). Real RBAC on
# kind: a ServiceAccount that can do everything configure-rds.sh does in the
# namespace except read search-indexer-owner, used through its own kubeconfig.
# Before and after: every Secret, every login's password, the Helm revision,
# the Jobs, ConfigMaps and Secrets in the namespace, and the database owners.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"; source "$D/onsite-lib.sh"
OUT="${OUT:-$W/onsite-23}"; rm -rf "$OUT"; mkdir -p "$OUT"
STATE="$W/state-23"; rm -rf "$STATE"
check "precondition: search-indexer-owner exists" 'k get secret search-indexer-owner >/dev/null'
k apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: { name: cfgrds-no-secret-read, namespace: agent-relay }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: cfgrds-no-secret-read, namespace: agent-relay }
rules:
- apiGroups: ["", "apps", "batch", "rbac.authorization.k8s.io", "policy", "networking.k8s.io", "admissionregistration.k8s.io"]
  resources: [configmaps, services, pods, pods/log, pods/portforward, serviceaccounts, persistentvolumeclaims, deployments, statefulsets, jobs, cronjobs, roles, rolebindings, poddisruptionbudgets, networkpolicies, endpoints, events]
  verbs: ["*"]
- apiGroups: [""]
  resources: [secrets]
  verbs: [create]
- apiGroups: [""]
  resources: [secrets]
  resourceNames: [agent-relay-secrets, agent-relay-read-api, agent-relay-ingest-edge-runtime, search-indexer-runtime, agent-relay-db-admin, agent-relay-rekey-logins]
  verbs: [get, update, patch, delete]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: cfgrds-no-secret-read, namespace: agent-relay }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: cfgrds-no-secret-read }
subjects: [ { kind: ServiceAccount, name: cfgrds-no-secret-read, namespace: agent-relay } ]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: cfgrds-no-secret-read-ns }
rules: [ { apiGroups: [""], resources: [namespaces], verbs: [get, list] } ]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: cfgrds-no-secret-read-ns }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: cfgrds-no-secret-read-ns }
subjects: [ { kind: ServiceAccount, name: cfgrds-no-secret-read, namespace: agent-relay } ]
YAML
token="$(k create token cfgrds-no-secret-read --duration=1h)"
server="$(kubectl --context "$KCTX" config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
ca="$OUT/ca.crt"; kubectl --context "$KCTX" config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d >"$ca"
LIMITED="$OUT/kubeconfig-limited"
KUBECONFIG="$LIMITED" kubectl config set-cluster kind --server="$server" --certificate-authority="$ca" --embed-certs >/dev/null
printf '%s' "$token" >"$OUT/token"
KUBECONFIG="$LIMITED" kubectl config set-credentials limited --token="$(cat "$OUT/token")" >/dev/null
KUBECONFIG="$LIMITED" kubectl config set-context limited --cluster=kind --user=limited --namespace=agent-relay >/dev/null
rm -f "$OUT/token"
check "precondition: the limited identity cannot read search-indexer-owner (Forbidden)" '! KUBECONFIG="$LIMITED" kubectl --context limited -n agent-relay get secret search-indexer-owner 2>&1 | grep -q "^NAME" && KUBECONFIG="$LIMITED" kubectl --context limited -n agent-relay get secret search-indexer-owner 2>&1 | grep -q Forbidden'
check "precondition: it can read the other four" 'KUBECONFIG="$LIMITED" kubectl --context limited -n agent-relay get secret agent-relay-secrets -o name >/dev/null'

inventory() { # what configure-rds.sh could change in the cluster and the database
  k get secret,configmap,job -o name | sort
  helm --kube-context "$KCTX" status agent-relay -n agent-relay -o json | jq -r '"helm revision \(.version)"'
  auth_hashes
  rdsq postgres "select datname || ' ' || pg_get_userbyid(datdba) from pg_database order by 1"
  echo "relaycontrol master-owned $(master_owned_rel relaycontrol)"
}
snapshot "$OUT/s0"; inventory >"$OUT/inv0.txt"
start=$SECONDS
( export KUBECONFIG="$LIMITED"; CFG_CONTEXT=limited cfg "$STATE" "$OUT/run.log" ); rc=$?
echo "configure-rds.sh with the limited identity: exit $rc after $((SECONDS - start))s"
sed -n '/Backing up/,$p' "$OUT/run.log" | head -8 | sed 's/^/    run| /'
check "the run stops (exit $rc)" '[[ $rc != 0 ]]'
check "it names the Secret it could not read, and that nothing changed" 'grep -q "could not read Secret search-indexer-owner for the backup" "$OUT/run.log" && grep -q "no verified backup of the install Secrets (above), so nothing was changed" "$OUT/run.log"'
check "it stopped before step 0" '! grep -q "==> 0/8" "$OUT/run.log"'
snapshot "$OUT/s1"; python3 "$D/compare.py" "$OUT/s0" "$OUT/s1" identical >/dev/null
check "every Secret identical (every key, every value)" '[[ $? == 0 ]]'
inventory >"$OUT/inv1.txt"
check "no Secret, ConfigMap or Job added or removed; same Helm revision; no password, database owner or table owner changed" 'diff "$OUT/inv0.txt" "$OUT/inv1.txt"'
check "no backup file was left that could pass for one" '[[ -z "$(find "$STATE/backups" -name secrets.json 2>/dev/null)" ]]'
k delete rolebinding,role,serviceaccount cfgrds-no-secret-read --ignore-not-found >/dev/null
kubectl --context "$KCTX" delete clusterrolebinding,clusterrole cfgrds-no-secret-read-ns --ignore-not-found >/dev/null
exit $fail
