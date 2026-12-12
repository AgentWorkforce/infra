#!/bin/bash
# infra-ops' lane setup, run as root at the end of the kit's setup.sh (first
# boot, and again by every hot update). Idempotent. The kit already installs
# the AWS CLI, Node, gh and Claude Code.
#  - gcloud (with kubectl and the GKE auth plugin) and az, from their vendors'
#    apt repositories.
#  - terraform and helm at the versions this repo's CI pins.
#  - wrangler and posthog-cli from npm, pinned.
#  - The agent user's AWS config: the default profile assumes the admin role
#    (AWS_ADMIN_ROLE_ARN); profile "instance" is the host role alone.
set -euo pipefail
# shellcheck source=/dev/null
. /opt/agent-host/env

TERRAFORM_VERSION=1.16.7
HELM_VERSION=v4.3.1
WRANGLER_VERSION=4.161.0
POSTHOG_CLI_VERSION=0.20.0

export DEBIAN_FRONTEND=noninteractive
install -d -m 0755 /etc/apt/keyrings
add_repo() {
  local name=$1 key_url=$2 line=$3
  [ -f "/etc/apt/sources.list.d/$name.list" ] && return 0
  curl -fsSL "$key_url" | gpg --dearmor --yes -o "/etc/apt/keyrings/$name.gpg"
  echo "deb [signed-by=/etc/apt/keyrings/$name.gpg] $line" > "/etc/apt/sources.list.d/$name.list"
}
add_repo google-cloud-sdk https://packages.cloud.google.com/apt/doc/apt-key.gpg "https://packages.cloud.google.com/apt cloud-sdk main"
# shellcheck source=/dev/null
codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
add_repo azure-cli https://packages.microsoft.com/keys/microsoft.asc "https://packages.microsoft.com/repos/azure-cli/ $codename main"
need=()
for pkg in google-cloud-cli kubectl google-cloud-cli-gke-gcloud-auth-plugin azure-cli; do
  dpkg -s "$pkg" >/dev/null 2>&1 || need+=("$pkg")
done
if [ ${#need[@]} -gt 0 ]; then
  apt-get update -q
  apt-get install -y -q "${need[@]}"
fi

if ! terraform version 2>/dev/null | grep -qx "Terraform v$TERRAFORM_VERSION"; then
  tmp=$(mktemp -d)
  curl -fsSL "https://releases.hashicorp.com/terraform/$TERRAFORM_VERSION/terraform_${TERRAFORM_VERSION}_linux_amd64.zip" -o "$tmp/tf.zip"
  unzip -q -o "$tmp/tf.zip" terraform -d "$tmp" && install -m 0755 "$tmp/terraform" /usr/local/bin/terraform
  rm -rf "$tmp"
fi
if ! helm version --template '{{.Version}}' 2>/dev/null | grep -qx "$HELM_VERSION"; then
  tmp=$(mktemp -d)
  curl -fsSL "https://get.helm.sh/helm-$HELM_VERSION-linux-amd64.tar.gz" | tar -xz -C "$tmp"
  install -m 0755 "$tmp/linux-amd64/helm" /usr/local/bin/helm
  rm -rf "$tmp"
fi
npm_pin() {
  local pkg=$1 version=$2
  [ "$(npm ls -g --depth=0 --json "$pkg" 2>/dev/null | jq -r --arg p "$pkg" '.dependencies[$p].version // empty')" = "$version" ] \
    || npm install -g --no-audit --no-fund "$pkg@$version"
}
npm_pin wrangler "$WRANGLER_VERSION"
npm_pin @posthog/cli "$POSTHOG_CLI_VERSION"
# These CLIs do not log in; Neon/Supabase credentials remain broker-only.
if [ "$(npm ls -g --depth=0 --json neonctl 2>/dev/null | jq -r '.dependencies.neonctl.version // empty')" != 9.10.0 ]; then
  npm install -g --ignore-scripts --no-audit --no-fund neonctl@9.10.0
fi
bash /opt/agent-host/supabase-install.sh

# Written as the agent user: root never writes into a path the agent controls.
if [ -n "${AWS_ADMIN_ROLE_ARN:-}" ]; then
  sudo -H -u agent env ROLE="$AWS_ADMIN_ROLE_ARN" REGION="$AWS_REGION" bash -c '
    umask 077; mkdir -p ~/.aws
    exec 9> ~/.aws/.operator-profiles.lock
    flock -x 9
    printf "[default]\nrole_arn = %s\ncredential_source = Ec2InstanceMetadata\nrole_session_name = layered-infra-ops\nregion = %s\n\n[profile instance]\nregion = %s\n" \
      "$ROLE" "$REGION" "$REGION" > ~/.aws/config.new
    # Profiles the agent added itself (cross-account operator roles) live in
    # config.local, which this script never writes, and are merged on every run.
    if [ -f ~/.aws/config.local ]; then printf "\n" >> ~/.aws/config.new; cat ~/.aws/config.local >> ~/.aws/config.new; fi
    mv -f ~/.aws/config.new ~/.aws/config'
fi

# The AWS credential broker (agent/broker, DESIGN.md), when credentialBroker
# is on. A nonblank broker-engine.ref selects the shared layered-agents engine;
# a blank pin preserves the legacy broker.ref install during migration:
#  - code: an exact commit of the selected fixed repository, fetched by git
#    and checked against its hash, installed root-owned and read-only;
#    /opt/aws-cred-broker/current points at the selected immutable directory;
#  - runs as the system user credbroker. Its home /var/lib/aws-cred-broker
#    (0700) holds the state, the audit log, file deliveries and the only AWS
#    profile for the broker role, so the agent user can't edit the
#    allowlist, claims or audit log;
#  - relay mode: the Relaycast observer token (RELAY_OBSERVER_TOKEN_PARAM,
#    read-only) is written to a credbroker-only file, and the broker
#    verifies every requester and approver against the Relay server itself.
#    The lead passes only a message id (broker/src/relay.ts). Without the
#    token the broker refuses everything (fail closed);
#  - the agent user may run /usr/local/libexec/aws-cred-broker as credbroker
#    (sudoers) only with request, decide, whois (read-only Relay lookup of
#    an agent id), sweep, verify-audit and ship-audit, and nothing else; /usr/local/bin/aws-cred-broker wraps that.
BROKER_HOME=/var/lib/aws-cred-broker
# Must match broker/terraform/sandbox (the group the broker role may write, and
# its region: var.region, not this host's region).
BROKER_AUDIT_LOG_GROUP=/aws-cred-broker/audit
BROKER_AUDIT_LOG_REGION=us-east-1
# The broker's Relaycast follows the lane's Relay profile (RELAY_PROFILE in
# /opt/agent-host/env, from the kit). Each Relaycast has its own observer
# token (its own SSM parameter and credbroker-only file, so the production
# token is never sent to staging), its own state (run claims, pending
# requests, used message ids and the audit chain: Relay names are matched
# only within one Relaycast) and its own audit log stream. Staging also
# requires a broker that pins human approvers to verified Relay agent ids
# (broker/src/policy.ts humanApproverIds). An unknown profile warns and stays
# on production. The staging token file is removed on every run, before any
# gate, and rewritten below only when every staging check passes.
# broker-relay-profile:begin
broker_relay_profile=production
case "${RELAY_PROFILE:-}" in
  "" | production) ;;
  staging) broker_relay_profile=staging ;;
  *) echo "setup-lane: unknown RELAY_PROFILE; the credential broker stays on production Relaycast" >&2 ;;
esac
if [ "$broker_relay_profile" = staging ]; then
  broker_relay_api=https://cast.public-staging.agentrelay.com
  broker_token_param=${RELAY_OBSERVER_TOKEN_STAGING_PARAM:-}
  broker_token_file=$BROKER_HOME/relay-observer-token-staging
  broker_state_dir=$BROKER_HOME/state-staging
  broker_audit_stream=${RELAY_NAME:-layered-infra-ops}-staging
  broker_inactive_state_dir=$BROKER_HOME/state
  broker_inactive_audit_stream=${RELAY_NAME:-layered-infra-ops}
else
  broker_relay_api=https://cast.agentrelay.com
  broker_token_param=${RELAY_OBSERVER_TOKEN_PARAM:-}
  broker_token_file=$BROKER_HOME/relay-observer-token
  broker_state_dir=$BROKER_HOME/state
  broker_audit_stream=${RELAY_NAME:-layered-infra-ops}
  broker_inactive_state_dir=$BROKER_HOME/state-staging
  broker_inactive_audit_stream=${RELAY_NAME:-layered-infra-ops}-staging
fi
rm -f "$BROKER_HOME/relay-observer-token-staging"
# broker-relay-profile:end
broker_engine_ref=$(tr -d '[:space:]' < /opt/agent-host/broker-engine.ref 2>/dev/null || true)
broker_ref=$(tr -d '[:space:]' < /opt/agent-host/broker.ref 2>/dev/null || true)
broker_dest="/opt/aws-cred-broker/$broker_ref"
broker_cli="$broker_dest/src/cli.ts"
broker_shared=false
broker_pin_valid=false
if [ -n "$broker_engine_ref" ]; then
  broker_shared=true
  broker_dest="/opt/layered-credential-broker/$broker_engine_ref"
  broker_cli="$broker_dest/src/broker/cli.ts"
  if printf '%s' "$broker_engine_ref" | grep -qxE '[0-9a-f]{40}'; then broker_pin_valid=true; fi
elif printf '%s' "$broker_ref" | grep -qxE '[0-9a-f]{40}'; then
  broker_pin_valid=true
fi
broker_install_ok=false
if [ -n "${CRED_BROKER_ROLE_ARN:-}" ] && [ "$broker_pin_valid" = true ]; then
  id credbroker >/dev/null 2>&1 || useradd --system --home-dir "$BROKER_HOME" --create-home --shell /usr/sbin/nologin credbroker
  install -d -m 0700 -o credbroker -g credbroker "$BROKER_HOME" "$broker_state_dir" "$BROKER_HOME/creds" "$BROKER_HOME/.aws"
  # Keep gcloud's source-token cache on tmpfs, outside persistent HOME.
  printf 'd /run/gcp-cred-broker 0700 credbroker credbroker -\n' > /etc/tmpfiles.d/gcp-cred-broker.conf
  systemd-tmpfiles --create /etc/tmpfiles.d/gcp-cred-broker.conf
  # A failed fetch (GitHub down, a bad ref) never fails the rest of the lane
  # setup: it is reported, and broker access is disabled below until success.
  install_broker() {
    local ref=$1 tmp dest="/opt/aws-cred-broker/$1"
    [ -f "$dest/src/cli.ts" ] && return 0
    tmp=$(mktemp -d)
    git -c init.defaultBranch=main init -q "$tmp/repo" || { rm -rf "$tmp"; return 1; }
    git -C "$tmp/repo" fetch -q --depth 1 https://github.com/AgentWorkforce/infra.git "$ref" || { rm -rf "$tmp"; return 1; }
    [ "$(git -C "$tmp/repo" rev-parse FETCH_HEAD)" = "$ref" ] || { rm -rf "$tmp"; return 1; }
    mkdir -p "$tmp/out"
    git -C "$tmp/repo" archive FETCH_HEAD agent/broker | tar -x -C "$tmp/out" || { rm -rf "$tmp"; return 1; }
    if ! { install -d -m 0755 -o root -g root /opt/aws-cred-broker "$dest.new" "$dest.new/src" &&
      install -m 0644 -o root -g root "$tmp/out/agent/broker/allowlist.json" "$dest.new/allowlist.json" &&
      install -m 0644 -o root -g root "$tmp/out/agent/broker/src/"*.ts "$dest.new/src/" &&
      rm -rf "$dest" && mv -T "$dest.new" "$dest"; }; then
      rm -rf "$tmp" "$dest.new"
      return 1
    fi
    rm -rf "$tmp"
  }
  install_shared_broker() {
    local ref=$1 tmp dest="/opt/layered-credential-broker/$1"
    if [ -f "$dest/.installed" ] && [ -f "$dest/src/broker/cli.ts" ]; then
      # Repair installations made under a restrictive umask before reuse.
      chown -R root:root "$dest" && chmod -R a+rX,go-w "$dest" || return 1
      return 0
    fi
    tmp=$(mktemp -d)
    git -c init.defaultBranch=main init -q "$tmp/repo" || { rm -rf "$tmp"; return 1; }
    git -C "$tmp/repo" fetch -q --depth 1 https://github.com/AgentWorkforce/layered-agents.git "$ref" || { rm -rf "$tmp"; return 1; }
    [ "$(git -C "$tmp/repo" rev-parse FETCH_HEAD)" = "$ref" ] || { rm -rf "$tmp"; return 1; }
    mkdir -p "$tmp/out"
    git -C "$tmp/repo" archive FETCH_HEAD src/broker package.json package-lock.json | tar -x -C "$tmp/out" || { rm -rf "$tmp"; return 1; }
    # Install only the pinned runtime dependency closure; never execute package hooks.
    if ! (cd "$tmp/out" && npm ci --omit=dev --omit=peer --ignore-scripts --no-audit --no-fund >/dev/null 2>&1); then
      rm -rf "$tmp"; return 1
    fi
    [ -f "$tmp/out/src/broker/cli.ts" ] || { rm -rf "$tmp"; return 1; }
    if ! { install -d -m 0755 -o root -g root /opt/layered-credential-broker &&
      touch "$tmp/out/.installed" && chown -R root:root "$tmp/out" && chmod -R a+rX,go-w "$tmp/out" &&
      rm -rf "$dest" && mv -T "$tmp/out" "$dest"; }; then
      rm -rf "$tmp"; return 1
    fi
    rm -rf "$tmp"
  }
  if [ "$broker_shared" = true ]; then
    if install_shared_broker "$broker_engine_ref"; then broker_install_ok=true; fi
  elif install_broker "$broker_ref"; then
    broker_install_ok=true
    grant_installer="$broker_dest/src/temporary-grants.ts"
    if [ -f "$grant_installer" ]; then
      previous_broker=$(readlink /opt/aws-cred-broker/current 2>/dev/null || true)
      previous_allowlist=
      if [[ "$previous_broker" =~ ^/opt/aws-cred-broker/[0-9a-f]{40}$ ]]; then
        previous_allowlist="$previous_broker/allowlist.json"
      fi
      if ! node --experimental-strip-types --no-warnings "$grant_installer" "$broker_dest/allowlist.json" "$previous_allowlist"; then
        echo "setup-lane: could not record temporary broker grant activation" >&2
        broker_install_ok=false
      fi
    fi
  fi
  if [ "$broker_install_ok" = true ]; then
    install -d -m 0755 -o root -g root /opt/aws-cred-broker
    ln -sfn "$broker_dest" /opt/aws-cred-broker/current.new && mv -Tf /opt/aws-cred-broker/current.new /opt/aws-cred-broker/current
  fi
fi
# Fail closed: the wrapper, the token and the sudo rule are installed only
# when "current" is exactly the pinned commit. If the pinned version couldn't
# be installed (e.g. a fetch failed during an upgrade), an older broker that
# predates Relay verification must not be reachable through the new
# interface: the sudo rule is removed until a later lane setup succeeds.
if [ -n "${CRED_BROKER_ROLE_ARN:-}" ] && { [ "$broker_install_ok" != true ] || [ "$(readlink /opt/aws-cred-broker/current 2>/dev/null)" != "$broker_dest" ]; }; then
  rm -f /etc/sudoers.d/aws-cred-broker
  systemctl disable --now aws-cred-broker-ship-audit.timer >/dev/null 2>&1 || true
  echo "setup-lane: credential broker pin unavailable; broker access is off until it installs" >&2
elif [ -n "${CRED_BROKER_ROLE_ARN:-}" ] && [ "$broker_install_ok" = true ]; then
  if [ "$broker_shared" = true ]; then
    install -d -m 0750 -o root -g credbroker /etc/layered-credential-broker
    printf 'd /run/layered-credential-broker 0700 credbroker credbroker -\nd /run/layered-credential-broker/gcp-cache 0700 credbroker credbroker -\n' > /etc/tmpfiles.d/layered-credential-broker.conf
    systemd-tmpfiles --create /etc/tmpfiles.d/layered-credential-broker.conf
  fi
  # The observer token, from SSM straight into a credbroker-only file: never
  # printed, never on a command line, never in secrets.env. Refreshed on
  # every lane setup (boot and each hot update).
  # broker-relay-token:begin
  if [ "$broker_relay_profile" = staging ]; then
    # Staging: this run's token or none (removed above), and only for a broker
    # whose installed policy actually refuses an unpinned human approver when
    # a pin is required (run, not grepped: an older approverCounts ignores the
    # argument and says yes). Root runs the pinned, root-owned source, as the
    # grant installer above does.
    pin_probe="import('$broker_dest/src/policy.ts').then((m) => process.exit(typeof m.approverCounts === 'function' && m.approverCounts({ name: 'probe', address: 'probe', kind: 'human' }, { humanApprovers: ['probe'] }, true) === false && m.approverCounts({ name: 'probe', address: 'probe', kind: 'human' }, { humanApprovers: ['probe'] }) === true ? 0 : 1), () => process.exit(1))"
    if [ "$broker_shared" = true ] || ! node --experimental-strip-types --no-warnings --input-type=module -e "$pin_probe" >/dev/null 2>&1; then
      echo "setup-lane: the pinned credential broker can't pin human approvers; no staging Relay token, so it refuses requests" >&2
      broker_token_param=
    elif [ -z "$broker_token_param" ]; then
      echo "setup-lane: no staging Relay observer token parameter; the credential broker refuses requests" >&2
    fi
  fi
  if [ -n "$broker_token_param" ]; then
    tok_tmp=$(mktemp)
    if aws ssm get-parameter --region "$AWS_REGION" --with-decryption --name "$broker_token_param" --query Parameter.Value --output text > "$tok_tmp" 2>/dev/null && [ -s "$tok_tmp" ]; then
      install -m 0600 -o credbroker -g credbroker "$tok_tmp" "$broker_token_file"
    else
      echo "setup-lane: no Relay observer token; the credential broker refuses requests until it is set" >&2
    fi
    rm -f "$tok_tmp"
  fi
  # broker-relay-token:end
  install -d -m 0755 -o root -g root /usr/local/libexec
  node_bin=$(command -v node)
  {
    printf '#!/bin/bash\n# Runs the AWS credential broker as credbroker (setup-lane.sh). Generated; do not edit.\nset -euo pipefail\n'
    printf 'export HOME=%s AWS_CONFIG_FILE=%s/.aws/config AWS_REGION=%s AWS_PAGER=\n' "$BROKER_HOME" "$BROKER_HOME" "$AWS_REGION"
    printf 'export BROKER_STATE_DIR=%s BROKER_DELIVERY_DIR=%s/creds BROKER_AWS_PROFILE=aws-cred-broker\n' "$broker_state_dir" "$BROKER_HOME"
    printf 'export BROKER_RELAY_TOKEN_FILE=%s BROKER_RELAY_API=%s BROKER_RELAY_NAME=%s\n' "$broker_token_file" "$broker_relay_api" "${RELAY_NAME:-layered-infra-ops}"
    printf 'export BROKER_AUDIT_LOG_GROUP=%s BROKER_AUDIT_LOG_REGION=%s BROKER_AUDIT_LOG_STREAM=%s\n' "$BROKER_AUDIT_LOG_GROUP" "$BROKER_AUDIT_LOG_REGION" "$broker_audit_stream"
    if [ "$broker_shared" = true ]; then
      printf 'export BROKER_ALLOWLIST=/etc/layered-credential-broker/aws-allowlist.json BROKER_CONFIG_DIR=/etc/layered-credential-broker BROKER_RUNTIME_DIR=/run/layered-credential-broker\n'
      printf 'export BROKER_GCP_CACHE_DIR=/run/layered-credential-broker/gcp-cache BROKER_AZURE_STATUS_FILE=/run/agent-host/azure-agentrelay-status.json\n'
    else
      printf 'export BROKER_ALLOWLIST=/opt/aws-cred-broker/current/allowlist.json\n'
    fi
    printf 'exec %q --experimental-strip-types --no-warnings %q "$@"\n' "$node_bin" "$broker_cli"
  } > /usr/local/libexec/aws-cred-broker.new
  install -m 0755 -o root -g root /usr/local/libexec/aws-cred-broker.new /usr/local/libexec/aws-cred-broker && rm -f /usr/local/libexec/aws-cred-broker.new
  # The other Relaycast's state, left by a profile switch, is still maintained:
  # expired deliveries swept and pending audit lines shipped (to its own
  # stream), by the timer below. Only sweep and ship-audit, no Relay token, and
  # nothing at all until that state exists. Not in sudoers.
  {
    printf '#!/bin/bash\n# Maintains the inactive Relay profile'"'"'s broker state (setup-lane.sh). Generated; do not edit.\nset -euo pipefail\n'
    # shellcheck disable=SC2016 # expanded by the generated script
    printf 'case "${1:-}" in sweep | ship-audit) ;; *) echo "only sweep and ship-audit" >&2; exit 2 ;; esac\n[ "$#" = 1 ] || exit 2\n'
    printf '[ -d %q ] || exit 0\n' "$broker_inactive_state_dir"
    printf 'export HOME=%s AWS_CONFIG_FILE=%s/.aws/config AWS_REGION=%s AWS_PAGER=\n' "$BROKER_HOME" "$BROKER_HOME" "$AWS_REGION"
    printf 'export BROKER_STATE_DIR=%s BROKER_DELIVERY_DIR=%s/creds BROKER_AWS_PROFILE=aws-cred-broker\n' "$broker_inactive_state_dir" "$BROKER_HOME"
    printf 'export BROKER_AUDIT_LOG_GROUP=%s BROKER_AUDIT_LOG_REGION=%s BROKER_AUDIT_LOG_STREAM=%s\n' "$BROKER_AUDIT_LOG_GROUP" "$BROKER_AUDIT_LOG_REGION" "$broker_inactive_audit_stream"
    printf 'unset BROKER_RELAY_TOKEN_FILE BROKER_RELAY_API\n'
    if [ "$broker_shared" = true ]; then
      printf 'export BROKER_ALLOWLIST=/etc/layered-credential-broker/aws-allowlist.json BROKER_CONFIG_DIR=/etc/layered-credential-broker BROKER_RUNTIME_DIR=/run/layered-credential-broker\n'
    else
      printf 'export BROKER_ALLOWLIST=/opt/aws-cred-broker/current/allowlist.json\n'
    fi
    # shellcheck disable=SC2016 # expanded by the generated script
    printf 'exec %q --experimental-strip-types --no-warnings %q "$1"\n' "$node_bin" "$broker_cli"
  } > /usr/local/libexec/aws-cred-broker-inactive.new
  install -m 0755 -o root -g root /usr/local/libexec/aws-cred-broker-inactive.new /usr/local/libexec/aws-cred-broker-inactive && rm -f /usr/local/libexec/aws-cred-broker-inactive.new
  printf '#!/bin/bash\nexec sudo -n -u credbroker /usr/local/libexec/aws-cred-broker "$@"\n' > /usr/local/bin/aws-cred-broker.new
  install -m 0755 -o root -g root /usr/local/bin/aws-cred-broker.new /usr/local/bin/aws-cred-broker && rm -f /usr/local/bin/aws-cred-broker.new
  b=/usr/local/libexec/aws-cred-broker
  printf 'agent ALL=(credbroker) NOPASSWD: %s request *, %s decide *, %s whois *, %s sweep, %s verify-audit, %s ship-audit, %s gcp-request *, %s azure-request *, %s neon-request *, %s service-status\n' "$b" "$b" "$b" "$b" "$b" "$b" "$b" "$b" "$b" "$b" > /etc/sudoers.d/aws-cred-broker.new
  if visudo -cf /etc/sudoers.d/aws-cred-broker.new >/dev/null; then
    install -m 0440 -o root -g root /etc/sudoers.d/aws-cred-broker.new /etc/sudoers.d/aws-cred-broker
  fi
  rm -f /etc/sudoers.d/aws-cred-broker.new
  # Azure operator hydration is installed explicitly by infrastructure operators
  # (broker/AZURE.md). Neither broker pin selects or upgrades that root-only helper.
  sudo -H -u credbroker env ROLE="$CRED_BROKER_ROLE_ARN" REGION="$AWS_REGION" bash -c '
    umask 077
    printf "[profile aws-cred-broker]\nrole_arn = %s\ncredential_source = Ec2InstanceMetadata\nrole_session_name = layered-infra-ops-cred-broker\nregion = %s\n" \
      "$ROLE" "$REGION" > ~/.aws/config.new && mv -f ~/.aws/config.new ~/.aws/config'
  # Audit shipping (broker/src/ship.ts): every minute, as credbroker, new audit
  # lines go to CloudWatch Logs $BROKER_AUDIT_LOG_GROUP. Until the broker role
  # may write there (broker/terraform/sandbox, applied with Khaliq's OK), a run
  # fails with AccessDenied in the journal and ships nothing; requests are
  # unaffected.
  printf '[Unit]\nDescription=Ship the AWS credential broker audit log to CloudWatch\n\n[Service]\nType=oneshot\nUser=credbroker\nGroup=credbroker\nExecStart=/usr/local/libexec/aws-cred-broker ship-audit\nExecStart=-/usr/local/libexec/aws-cred-broker-inactive ship-audit\nExecStart=-/usr/local/libexec/aws-cred-broker-inactive sweep\nTimeoutStartSec=300\nNoNewPrivileges=yes\n' > /etc/systemd/system/aws-cred-broker-ship-audit.service
  printf '[Unit]\nDescription=Ship the AWS credential broker audit log every minute\n\n[Timer]\nOnBootSec=2min\nOnUnitActiveSec=1min\nAccuracySec=10s\n\n[Install]\nWantedBy=timers.target\n' > /etc/systemd/system/aws-cred-broker-ship-audit.timer
  systemctl daemon-reload
  systemctl enable --now aws-cred-broker-ship-audit.timer >/dev/null 2>&1 || echo "setup-lane: could not start the audit shipping timer" >&2
fi
