#!/bin/sh
# Render entrypoint for relay-control (see ../../render.yaml).
#
#   control-entrypoint.sh migrate   the service's preDeployCommand: create the
#                                   runtime login on first deploy, run the
#                                   forward-only migrations as the owner, and
#                                   re-key the login only when asked to
#                                   (CONTROL_RUNTIME_DB_REKEY=true)
#   control-entrypoint.sh [serve]   start the API as the runtime login
#
# relay-control reads every secret either from NAME or from NAME_FILE, so the
# Blueprint passes its generated secrets as plain environment variables and
# nothing is written to disk. This script only derives what a Blueprint cannot
# express directly:
#   - the two database URLs (owner for migrations, runtime for the API) from
#     the fromDatabase properties, with the passwords URL-encoded;
#   - the public https:// origins of the edge and Relaycast from their
#     onrender.com hostnames (EDGE_PUBLIC_HOSTNAME, RELAYCAST_PUBLIC_HOSTNAME),
#     unless SELFHOST_PUBLIC_URL / RELAYCAST_PUBLIC_URL are set (custom domains,
#     or when Render leaves a hostname reference empty);
#   - the core-only Sessions placeholders (see docs/render-install.md).
# Database passwords are removed from the environment before the API starts.
set -eu

here=/opt/agent-relay-render
control=/app/node_modules/relay-control/dist

die() {
  echo "control-entrypoint: $*" >&2
  exit 64
}

require() {
  for name in "$@"; do
    eval "value=\${$name:-}"
    [ -n "$value" ] || die "$name is required"
  done
}

# public_origin <hostname variable> <URL variable to set instead>
public_origin() {
  host=""
  eval "host=\${$1:-}"
  case "$host" in
    "") die "$1 is empty: Render did not resolve the service's hostname reference. Set $2 on relay-control to the service's https:// URL from the Render Dashboard (docs/render-install.md, Troubleshooting)." ;;
    *[!a-z0-9.-]* | .* | *. | *..*) die "$1 '$host' is not a DNS hostname" ;;
    *.*) printf 'https://%s' "$host" ;;
    *) die "$1 '$host' is not a public multi-label hostname" ;;
  esac
}

require RENDER_DB_HOST RENDER_DB_PORT RENDER_DB_NAME RENDER_DB_USER RENDER_DB_PASSWORD CONTROL_RUNTIME_DB_PASSWORD
CONTROL_RUNTIME_DB_ROLE="${CONTROL_RUNTIME_DB_ROLE:-relay_control_runtime}"
export CONTROL_RUNTIME_DB_ROLE

if [ -z "${SELFHOST_PUBLIC_URL:-}" ]; then
  SELFHOST_PUBLIC_URL="$(public_origin EDGE_PUBLIC_HOSTNAME SELFHOST_PUBLIC_URL)"
fi
SELFHOST_PUBLIC_URL="${SELFHOST_PUBLIC_URL%/}"
export SELFHOST_PUBLIC_URL
export SELFHOST_DASHBOARD_URL="${SELFHOST_DASHBOARD_URL:-$SELFHOST_PUBLIC_URL/}"

if [ -z "${RELAYCAST_PUBLIC_URL:-}" ]; then
  RELAYCAST_PUBLIC_URL="$(public_origin RELAYCAST_PUBLIC_HOSTNAME RELAYCAST_PUBLIC_URL)"
fi
export RELAYCAST_PUBLIC_URL
if [ -z "${RELAYCAST_URL:-}" ]; then
  require RELAYCAST_HOSTPORT
  RELAYCAST_URL="http://$RELAYCAST_HOSTPORT"
fi
export RELAYCAST_URL

# Core tier: no Sessions pipeline. relay-control 0.5.49 refuses to start
# without a read API origin, so the edge origin stands in; the edge answers
# its /v1 paths with 503 sessions_pipeline_not_configured, and the private URL
# is a closed loopback port. The Sessions tier overrides both.
export SESSION_READ_API_PUBLIC_URL="${SESSION_READ_API_PUBLIC_URL:-$SELFHOST_PUBLIC_URL}"
export SESSION_READ_API_URL="${SESSION_READ_API_URL:-http://127.0.0.1:9}"
export RELAYHISTORY_BACKEND="${RELAYHISTORY_BACKEND:-native}"

if [ -n "${SELFHOST_BOOTSTRAP_ADMIN_EMAIL:-}" ]; then
  SELFHOST_BOOTSTRAP_ADMIN_EMAIL="$(printf '%s' "$SELFHOST_BOOTSTRAP_ADMIN_EMAIL" | tr '[:upper:]' '[:lower:]')"
  export SELFHOST_BOOTSTRAP_ADMIN_EMAIL
fi

# Render may run the preDeployCommand either in place of this ENTRYPOINT or as
# its arguments; accept both forms.
if [ "${1:-}" = "$here/control-entrypoint.sh" ]; then
  shift
fi

case "${1:-serve}" in
  migrate)
    # Creates the login on first deploy. If it exists but the configured
    # password no longer works, this fails before migrating unless
    # CONTROL_RUNTIME_DB_REKEY=true: re-keying cuts off the running API.
    node "$here/render-db.mjs" ensure-runtime-role
    owner_url="$(node "$here/render-db.mjs" url owner)"
    env -u RENDER_DB_PASSWORD -u CONTROL_RUNTIME_DB_PASSWORD \
      DATABASE_MIGRATIONS_URL="$owner_url" SELFHOST_RUNTIME_DATABASE_ROLE="$CONTROL_RUNTIME_DB_ROLE" \
      node "$control/migrate-cli.js"
    # Only after the migrations succeeded, so a failed deploy leaves the
    # running API's password valid.
    exec node "$here/render-db.mjs" rekey-runtime-role
    ;;
  serve)
    DATABASE_URL="$(node "$here/render-db.mjs" url runtime)"
    export DATABASE_URL
    unset RENDER_DB_PASSWORD CONTROL_RUNTIME_DB_PASSWORD
    exec node "$control/server.js"
    ;;
  *)
    die "usage: control-entrypoint.sh [serve|migrate]"
    ;;
esac
