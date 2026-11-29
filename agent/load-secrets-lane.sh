#!/bin/bash
# infra-ops' lane step, run as root after the kit writes
# /run/agent-host/secrets.env (boot and every secrets refresh). Idempotent;
# a missing credential is skipped, never fatal, and no value is printed.
#  - GCP: the credential JSON to /run/agent-host/gcp-service-account.json
#    (root:agent 0640), gcloud signed in with it, its project as the default.
#    Either a workload identity config (external_account: keyless, the host
#    role impersonates the service account) or a service-account key.
#  - Aliases in secrets.env for the names other tools read: GOOGLE_APPLICATION_CREDENTIALS,
#    ARM_* (Terraform azurerm), POSTHOG_CLI_TOKEN / POSTHOG_CLI_HOST.
#  - Azure: az signed in as the service principal, its subscription the default.
# No secret is ever passed on a sudo command line (sudo logs it to the journal).
set -uo pipefail
# shellcheck source=/dev/null
. /opt/agent-host/env
out=/run/agent-host/secrets.env
key=/run/agent-host/gcp-service-account.json
val() { sed -n "s/^$1=//p" "$out" | tail -1; }

# Expected WIF metadata is protected operator configuration, never a baked-in
# project/account identity. A missing or unsafe file disables broker hydration.
broker_gcp_dir=/etc/gcp-cred-broker
broker_gcp_file=$broker_gcp_dir/workload-identity.json
if [ -n "$(tr -d '[:space:]' < /opt/agent-host/broker-engine.ref 2>/dev/null || true)" ]; then
  broker_gcp_dir=/etc/layered-credential-broker
  broker_gcp_file=$broker_gcp_dir/gcp-workload-identity.json
fi
broker_gcp_expected=$broker_gcp_dir/gcp-workload-identity.expected.json
protected_root_file() {
  local target=$1 mode
  [ -f "$target" ] && [ ! -L "$target" ] && [ "$(stat -c %u "$target")" = 0 ] || return 1
  mode=$(stat -c %a "$target")
  [ "$((8#$mode & 8#022))" = 0 ]
}
gcp_broker_identity_matches() {
  local mode
  [ -d "$broker_gcp_dir" ] && [ ! -L "$broker_gcp_dir" ] && [ "$(stat -c %u "$broker_gcp_dir")" = 0 ] || return 1
  mode=$(stat -c %a "$broker_gcp_dir")
  [ "$((8#$mode & 8#022))" = 0 ] && protected_root_file "$broker_gcp_expected" || return 1
  jq -e --slurpfile expected "$broker_gcp_expected" '
    ($expected[0].audience | type == "string" and length > 0) and
    ($expected[0].service_account_impersonation_url | type == "string" and length > 0) and
    .type == "external_account" and .audience == $expected[0].audience and
    .service_account_impersonation_url == $expected[0].service_account_impersonation_url
  ' "$key" >/dev/null 2>&1
}
# Revoke both copies before refreshing, including when the selected engine changes.
rm -f /etc/gcp-cred-broker/workload-identity.json /etc/layered-credential-broker/gcp-workload-identity.json

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
if [ -n "${GCP_SA_KEY_PARAM:-}" ] \
  && aws ssm get-parameter --region "$AWS_REGION" --with-decryption --name "$GCP_SA_KEY_PARAM" --query Parameter.Value --output text > "$tmp/gcp" 2>/dev/null \
  && jq -e '.type == "service_account" or .type == "external_account"' "$tmp/gcp" >/dev/null 2>&1; then
  install -m 0640 -o root -g agent "$tmp/gcp" "$key"
  if id credbroker >/dev/null 2>&1 && gcp_broker_identity_matches; then
    install -m 0640 -o root -g credbroker "$key" "$broker_gcp_file"
  fi
  project=$(jq -r '.project_id // .quota_project_id // empty' "$key")
  sudo -H -u agent env KEY="$key" PROJECT="$project" bash -c '
    gcloud auth login --cred-file="$KEY" --quiet >/dev/null 2>&1 || echo "load-secrets-lane: gcloud sign-in failed" >&2
    [ -z "$PROJECT" ] || gcloud config set project "$PROJECT" --quiet >/dev/null 2>&1' || true
else
  echo "load-secrets-lane: no GCP credential config; gcloud not signed in" >&2
fi

{
  [ -f "$key" ] && echo "GOOGLE_APPLICATION_CREDENTIALS=$key"
  [ -n "$(val AZURE_TENANT_ID)" ] && echo "ARM_TENANT_ID=$(val AZURE_TENANT_ID)"
  [ -n "$(val AZURE_CLIENT_ID)" ] && echo "ARM_CLIENT_ID=$(val AZURE_CLIENT_ID)"
  [ -n "$(val AZURE_CLIENT_SECRET)" ] && echo "ARM_CLIENT_SECRET=$(val AZURE_CLIENT_SECRET)"
  [ -n "$(val AZURE_SUBSCRIPTION_ID)" ] && echo "ARM_SUBSCRIPTION_ID=$(val AZURE_SUBSCRIPTION_ID)"
  [ -n "$(val POSTHOG_PERSONAL_API_KEY)" ] && echo "POSTHOG_CLI_TOKEN=$(val POSTHOG_PERSONAL_API_KEY)"
  [ -n "$(val POSTHOG_HOST)" ] && echo "POSTHOG_CLI_HOST=$(val POSTHOG_HOST)"
  true
} > "$tmp/aliases"
grep -v -E '^(GOOGLE_APPLICATION_CREDENTIALS|ARM_(TENANT|CLIENT|SUBSCRIPTION)_[A-Z_]*|POSTHOG_CLI_(TOKEN|HOST))=' "$out" > "$tmp/env" || true
cat "$tmp/aliases" >> "$tmp/env"
install -m 0600 -o agent -g agent "$tmp/env" "$out.new" && mv -f "$out.new" "$out"

if [ -n "$(val AZURE_CLIENT_SECRET)" ] && [ -n "$(val AZURE_TENANT_ID)" ] && [ -n "$(val AZURE_CLIENT_ID)" ]; then
  # The agent's shell reads the values from secrets.env itself: sudo logs its
  # whole command line (env assignments included) to the journal, so no secret
  # may be passed on it. az takes the secret only as an argument, so it is
  # briefly in this host's process list, never in a log.
  sudo -H -u agent bash -c '
    set -a; . /run/agent-host/secrets.env; set +a
    az login --service-principal --tenant "$AZURE_TENANT_ID" --username "$AZURE_CLIENT_ID" --password "$AZURE_CLIENT_SECRET" --output none >/dev/null 2>&1 || { echo "load-secrets-lane: az sign-in failed" >&2; exit 0; }
    [ -z "${AZURE_SUBSCRIPTION_ID:-}" ] || az account set --subscription "$AZURE_SUBSCRIPTION_ID" >/dev/null 2>&1' || true
else
  echo "load-secrets-lane: no Azure service principal; az not signed in" >&2
fi
exit 0
