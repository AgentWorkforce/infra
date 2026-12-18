# Install Agent Relay on an existing EKS cluster with Okta

This fresh-install profile uses release **2026.12.1**, chart **0.7.113**, and the release and namespace name `agent-relay`. Run the commands from the infra checkout containing this example. Keep your edited values and credentials outside the checkout.

**1. Prepare AWS and Okta.** Provide the namespace, encrypted default EBS StorageClass, an ALB controller and matching IngressClass, two ALB subnets, a DNS zone and a regional ACM certificate covering the dashboard domain and its `api`, `cast` and `history` hosts. Provide a reachable PostgreSQL 16+ RDS instance with empty application databases (or space to create them), a sessions S3 bucket, and a reachable HTTPS OpenSearch domain. Allow pod access to RDS, S3, OpenSearch and the Okta issuer. The Helm operator needs namespace RBAC including Secrets, Roles and RoleBindings.

Enable EKS Pod Identity. In this namespace associate `agent-relay-worker` and `agent-relay-session-ingest-api` with S3 read/write, and `agent-relay-search-indexer` and `agent-relay-session-read` with S3 read and their respective OpenSearch writer/reader rights. For FGAC, map both IAM roles before install. The preflight checks each workload identity. Configure an Okta OIDC Web application with authorization code flow, assign the bootstrap administrator (matching the configured admin email), and register `https://<dashboard-domain>/login/oidc/callback`. Copy [values.yaml](values.yaml) to a private file and set `SITE_VALUES` to its path. Replace the example site, subnets, ACM ARN, cluster, roles, issuer, client ID and allowed domains. [AWS permissions and FGAC mappings](../../../docs/self-hosted-eks.md#opensearch-roles)

**2. Create one operator Secret once.** Use Bash with tracing disabled. Supply two protected files containing single values without trailing newlines. Set `RDS_URL_FILE` to the file containing the setup login URI `postgresql://USER:PASSWORD@RDS_ENDPOINT:5432/postgres?sslmode=verify-full` (percent-encode credentials) and `OKTA_SECRET_FILE` to the file containing the Okta client secret. The repair hook replaces the seed URI with a dedicated login and fills the remaining database keys, including the separate search owner and runtime JSON credentials. Preserve the Secret and back up its encryption keys securely. Reuse it across upgrades.

```bash
(
  set -euo pipefail
  umask 077
  seed=$(mktemp -d)
  trap 'rm -rf "$seed"' EXIT
  for key in selfhost-bootstrap-token selfhost-setup-key selfhost-encryption-key \
    relaycast-internal-secret relaycast-workspace-bootstrap-secret \
    relaycontrol-introspect-secret session-read-api-secret; do
    openssl rand -hex 32 | tr -d '\n' > "$seed/$key"
  done
  printf 'k1:%s' "$(openssl rand -hex 32)" > "$seed/SUMMARY_MASTER_KEYS"
  cp "$RDS_URL_FILE" "$seed/database-url"
  cp "$OKTA_SECRET_FILE" "$seed/oidc-client-secret"
  kubectl -n agent-relay create secret generic agent-relay-secrets --from-file="$seed"
)
```

**3. Install or upgrade.** Keep the two platform profiles and the generated release image pins in this order. Helm runs the database repair before the credential guard and the two OpenSearch role checks.

```bash
helm upgrade --install agent-relay oci://ghcr.io/agentworkforce/charts/agent-relay \
  --version 0.7.113 -n agent-relay --wait --wait-for-jobs --timeout 40m \
  -f charts/agent-relay/values-eks.yaml -f charts/agent-relay/values-eks-rds-native.yaml \
  -f releases/agent-relay-2026.12.1/values.yaml -f "$SITE_VALUES"
```

**4. Publish DNS and test.** Read the ALB hostname below. Point the dashboard domain and its three service hosts to it with DNS aliases, wait for resolution and healthy targets, then run the tests and sign in from the dashboard using Okta.

```bash
kubectl -n agent-relay get ingress agent-relay -o jsonpath='{.status.loadBalancer.ingress[0].hostname}{"\n"}'
helm test agent-relay -n agent-relay --logs --timeout 10m
```
