#!/bin/sh
# Render entrypoint for relay-control (see ../../render.yaml).
#
#   control-entrypoint.sh migrate   the service's preDeployCommand: create or
#                                   re-key the runtime login, then run the
#                                   forward-only migrations as the owner
#   control-entrypoint.sh [serve]   start the API as the runtime login
#
# relay-control reads every secret either from NAME or from NAME_FILE, so the
# Blueprint passes its generated secrets as plain environment variables and
# nothing is written to disk. This script only derives what a Blueprint cannot
# express directly:
#   - the two database URLs (owner for migrations, runtime for the API) from
#     the fromDatabase properties, with the passwords URL-encoded;
#   - the public https://<slug>.onrender.com origins of the edge and Relaycast
#     from their service slugs, unless SELFHOST_PUBLIC_URL / RELAYCAST_PUBLIC_URL
#     name a custom domain;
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

onrender_origin() {
  case "$1" in
    *[!a-z0-9-]* | "") die "service slug '$1' is not a valid onrender.com label" ;;
  esac
  printf 'https://%s.onrender.com' "$1"
}

require RENDER_DB_HOST RENDER_DB_PORT RENDER_DB_NAME RENDER_DB_USER RENDER_DB_PASSWORD CONTROL_RUNTIME_DB_PASSWORD
CONTROL_RUNTIME_DB_ROLE="${CONTROL_RUNTIME_DB_ROLE:-relay_control_runtime}"
export CONTROL_RUNTIME_DB_ROLE

if [ -z "${SELFHOST_PUBLIC_URL:-}" ]; then
  require EDGE_SLUG
  SELFHOST_PUBLIC_URL="$(onrender_origin "$EDGE_SLUG")"
fi
SELFHOST_PUBLIC_URL="${SELFHOST_PUBLIC_URL%/}"
export SELFHOST_PUBLIC_URL
export SELFHOST_DASHBOARD_URL="${SELFHOST_DASHBOARD_URL:-$SELFHOST_PUBLIC_URL/}"

if [ -z "${RELAYCAST_PUBLIC_URL:-}" ]; then
  require RELAYCAST_SLUG
  RELAYCAST_PUBLIC_URL="$(onrender_origin "$RELAYCAST_SLUG")"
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
    node "$here/render-db.mjs" ensure-runtime-role
    DATABASE_MIGRATIONS_URL="$(node "$here/render-db.mjs" url owner)"
    export DATABASE_MIGRATIONS_URL
    export SELFHOST_RUNTIME_DATABASE_ROLE="$CONTROL_RUNTIME_DB_ROLE"
    unset RENDER_DB_PASSWORD CONTROL_RUNTIME_DB_PASSWORD
    exec node "$control/migrate-cli.js"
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
