#!/usr/bin/env bash
# Docker Compose rehearsal of the Render Blueprint (render.yaml): builds the
# render/ images, resolves every service's environment from render.yaml
# (blueprint_env.py), and walks the documented first run on a stand-in for
# Render Postgres whose owner is not a superuser:
#   - the pre-deploy step refuses an owner without CREATEROLE, with guidance;
#   - it creates the runtime login and migrates; refuses a changed password
#     unless re-keying is requested, and then re-keys only after migrating;
#     runs no role statement when nothing changed;
#   - a hostname reference Render leaves empty fails with guidance, and the
#     documented URL override works;
#   - Relaycast chowns its root-owned disk and runs as node;
#   - the edge serves the dashboard, routes Control paths, refuses /v1;
#   - first sign-in with the generated setup key sets a password and creates
#     the organization's Relaycast workspace;
#   - the API runs as the runtime login, which can neither create roles nor
#     objects in schema public.
# Secrets are generated per run and never printed.
#
# Usage: ci/render-blueprint/smoke.sh   (needs docker compose, python3 + PyYAML, curl)
# KEEP_STACK=1 leaves the stack running for inspection. Each run is its own
# Compose project on free host ports, so runs on one Docker daemon never share
# containers.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
HERE="$ROOT/ci/render-blueprint"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/render-smoke.XXXXXX")
chmod 700 "$WORK"
export SMOKE_ENV_DIR="$WORK/env"
free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
SMOKE_EDGE_PORT="${SMOKE_EDGE_PORT:-$(free_port)}"
SMOKE_CAST_PORT="${SMOKE_CAST_PORT:-$(free_port)}"
export SMOKE_EDGE_PORT SMOKE_CAST_PORT
project="render-smoke-$(basename "$WORK" | tr -dc 'a-z0-9' | tail -c 8)$$"

compose() { docker compose -p "$project" -f "$HERE/compose.yaml" "$@"; }
rand() { openssl rand -base64 32; }
fail=0
err() { echo "::error::$*"; fail=1; }
step() { echo "--- $*"; }

cleanup() {
  status=$?
  if [ "$status" -ne 0 ] || [ "$fail" -ne 0 ]; then
    echo "--- compose logs (last 80 lines per service)"
    compose logs --no-color --tail 80 2>&1 | sed -E 's/(rk_live_|ar_)[A-Za-z0-9._-]+/\1<redacted>/g' || true
  fi
  if [ "${KEEP_STACK:-0}" != 1 ]; then
    compose --profile migrate down -v --remove-orphans >/dev/null 2>&1 || true
    rm -rf "$WORK"
  else
    echo "KEEP_STACK=1: project $project left running (edge :$SMOKE_EDGE_PORT); env files in $SMOKE_ENV_DIR"
  fi
}
trap cleanup EXIT

SMOKE_PG_SUPERUSER_PASSWORD=$(rand)
SMOKE_DB_OWNER_PASSWORD=$(rand)
export SMOKE_PG_SUPERUSER_PASSWORD SMOKE_DB_OWNER_PASSWORD
export SMOKE_SELFHOST_BOOTSTRAP_ORG_NAME="Render Smoke"
export SMOKE_SELFHOST_BOOTSTRAP_ADMIN_EMAIL="Owner@render-smoke.agentrelay.com"

step "resolve render.yaml into per-service environments"
python3 "$HERE/blueprint_env.py" "$ROOT/render.yaml" "$SMOKE_ENV_DIR"
envval() { sed -n "s/^$2=//p" "$SMOKE_ENV_DIR/$1.env"; }
owner=$(envval relay-control RENDER_DB_USER)
database=$(envval relay-control RENDER_DB_NAME)
runtime=$(envval relay-control CONTROL_RUNTIME_DB_ROLE)

step "build the render/ images"
compose --profile migrate build --quiet

step "stand-in Render Postgres: non-superuser owner with CREATEROLE, and one without"
compose up -d --wait db
psql_super() { compose exec -T db psql -X -q -v ON_ERROR_STOP=1 -U postgres "$@"; }
psql_super -d postgres -v owner="$owner" -v db="$database" -v pw="$SMOKE_DB_OWNER_PASSWORD" <<'SQL'
CREATE ROLE :"owner" LOGIN CREATEDB CREATEROLE PASSWORD :'pw';
CREATE DATABASE :"db" OWNER :"owner";
CREATE ROLE no_createrole_owner LOGIN PASSWORD :'pw';
CREATE DATABASE no_createrole_db OWNER no_createrole_owner;
SQL

step "pre-deploy refuses an owner without CREATEROLE"
if out=$(compose run --rm --no-deps -e RENDER_DB_USER=no_createrole_owner -e RENDER_DB_NAME=no_createrole_db control-migrate 2>&1); then
  err "migrate succeeded with an owner that cannot create roles"
elif ! grep -q "may not create roles (CREATEROLE)" <<<"$out"; then
  err "migrate failed without the CREATEROLE guidance: $(tail -3 <<<"$out")"
fi

step "an administrator-created runtime login works with an owner that cannot create roles"
psql_super -d no_createrole_db -v pw="$(envval relay-control CONTROL_RUNTIME_DB_PASSWORD)" <<'SQL'
CREATE ROLE manual_runtime LOGIN NOINHERIT PASSWORD :'pw';
GRANT CONNECT ON DATABASE no_createrole_db TO manual_runtime;
SQL
out=$(compose run --rm --no-deps -e RENDER_DB_USER=no_createrole_owner -e RENDER_DB_NAME=no_createrole_db \
  -e CONTROL_RUNTIME_DB_ROLE=manual_runtime control-migrate 2>&1) \
  || err "migrate failed with a pre-created runtime login: $(tail -3 <<<"$out")"
grep -q '"applied"' <<<"$out" || err "migrate with a pre-created runtime login printed no applied list"

step "pre-deploy: create; refuse a changed password; re-key only on request; then a no-op"
migrate_expect() { # <label> <expected render-db outcome> [compose run args]
  local label=$1 outcome=$2 out; shift 2
  if ! out=$(compose run --rm --no-deps "$@" control-migrate 2>&1); then
    err "migrate ($label) failed: $(tail -5 <<<"$out")"
    return
  fi
  grep -q "render-db: runtime login $runtime $outcome" <<<"$out" || err "migrate ($label): runtime login not $outcome"
  grep -q '"applied"' <<<"$out" || err "migrate ($label) printed no applied list"
}
migrate_refuses() { # <label> <expected message> [compose run args]
  local label=$1 expected=$2 out; shift 2
  if out=$(compose run --rm --no-deps "$@" control-migrate 2>&1); then
    err "migrate ($label) succeeded; expected a refusal"
  elif ! grep -qF -- "$expected" <<<"$out"; then
    err "migrate ($label) failed without '$expected': $(tail -3 <<<"$out")"
  elif grep -q '"applied"' <<<"$out"; then
    err "migrate ($label) ran migrations before refusing"
  fi
}
migrate_expect "first deploy" created
rotated=$(rand)
migrate_refuses "changed password, no re-key requested" "set CONTROL_RUNTIME_DB_REKEY=true" \
  -e "CONTROL_RUNTIME_DB_PASSWORD=$rotated"
migrate_expect "changed password, re-key requested" re-keyed \
  -e "CONTROL_RUNTIME_DB_PASSWORD=$rotated" -e CONTROL_RUNTIME_DB_REKEY=true
migrate_expect "back to the Blueprint's password" re-keyed -e CONTROL_RUNTIME_DB_REKEY=true
migrate_expect "unchanged redeploy" ready

step "an empty hostname reference fails with guidance; the URL override works"
migrate_refuses "no edge hostname" "Set SELFHOST_PUBLIC_URL on relay-control" -e EDGE_PUBLIC_HOSTNAME=
migrate_refuses "no Relaycast hostname" "Set RELAYCAST_PUBLIC_URL on relay-control" -e RELAYCAST_PUBLIC_HOSTNAME=
migrate_expect "URL overrides" ready -e EDGE_PUBLIC_HOSTNAME= -e RELAYCAST_PUBLIC_HOSTNAME= \
  -e SELFHOST_PUBLIC_URL=https://agent-relay-smoke.onrender.com -e RELAYCAST_PUBLIC_URL=https://relaycast-smoke.onrender.com
# render.yaml's preDeployCommand, passed as arguments to the image ENTRYPOINT.
predeploy=$(python3 -c 'import sys, yaml; print({s["name"]: s for s in yaml.safe_load(open(sys.argv[1]))["services"]}["relay-control"]["preDeployCommand"])' "$ROOT/render.yaml")
read -r -a predeploy_args <<<"$predeploy"
if ! out=$(compose run --rm --no-deps control-migrate "${predeploy_args[@]}" 2>&1) || ! grep -q '"applied"' <<<"$out"; then
  err "preDeployCommand as ENTRYPOINT arguments failed: $(tail -3 <<<"$out")"
fi
if ! out=$(compose run --rm --no-deps --entrypoint "${predeploy_args[0]}" control-migrate "${predeploy_args[@]:1}" 2>&1) \
  || ! grep -q '"applied"' <<<"$out"; then
  err "preDeployCommand in place of the ENTRYPOINT failed: $(tail -3 <<<"$out")"
fi

step "start relaycast, webapp, control and the edge"
compose up -d --wait --wait-timeout 180 relaycast webapp control edge
# The images have no health checks, so --wait only means "running": wait for
# the servers (and Control's first-start bootstrap) before asserting.
wait_for() { # <label> <command...>
  local label=$1; shift
  for _ in $(seq 1 90); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  err "$label did not become ready in 180s"
  return 1
}
wait_for "relaycast" curl -fsS "http://127.0.0.1:$SMOKE_CAST_PORT/health/ready"
wait_for "Control through the edge" curl -fsS -H "Host: agent-relay-smoke.onrender.com" \
  "http://127.0.0.1:$SMOKE_EDGE_PORT/cloud/api/health"
wait_for "the dashboard through the edge" curl -fsS "http://127.0.0.1:$SMOKE_EDGE_PORT/runtime-config.js"
control_bootstrapped() { compose logs --no-color control 2>&1 | grep -q 'bootstrap: default workspace'; }
wait_for "Control's first-start bootstrap" control_bootstrapped

step "relaycast: disk chowned, engine runs as node"
[ "$(compose exec -T relaycast stat -c %U /data)" = node ] || err "/data is not owned by node"
[ "$(compose exec -T relaycast stat -c %U /data/relaycast.db)" = node ] || err "relaycast.db is not owned by node"
uids=$(docker top "$(compose ps -q relaycast)" -o pid,uid,args | awk 'NR > 1 && /entrypoint\.mjs/ { print $2 }' | sort -u)
[ "$uids" = 1000 ] || err "the engine runs as uid '${uids:-none}', expected 1000 (node)"
curl -fsS "http://127.0.0.1:$SMOKE_CAST_PORT/health/ready" | grep -q '"ok":true' || err "relaycast /health/ready"
code=$(curl -s -o /dev/null -w '%{http_code}' -XPOST "http://127.0.0.1:$SMOKE_CAST_PORT/v1/workspaces" \
  -H 'content-type: application/json' -d '{"name":"anonymous"}')
[ "$code" = 404 ] || err "anonymous POST /v1/workspaces answered $code, expected 404"

# Requests as Render's proxy forwards them to the edge.
public="https://agent-relay-smoke.onrender.com"
edge() {
  local path=$1; shift
  curl -sS -H "Host: agent-relay-smoke.onrender.com" -H "X-Forwarded-Proto: https" \
    -H "X-Forwarded-For: 203.0.113.7" "$@" "http://127.0.0.1:$SMOKE_EDGE_PORT$path"
}
expect() { # <label> <expected status> <path> [curl args]
  local label=$1 want=$2 path=$3 got; shift 3
  got=$(edge "$path" -o /dev/null -w '%{http_code}' "$@")
  [ "$got" = "$want" ] || err "$label: $path answered $got, expected $want"
}

step "edge routing"
expect "edge liveness" 200 /healthz
edge /cloud/api/health | grep -q '"status":"ok"' || err "/cloud/api/health did not reach Control"
edge / | grep -qi '<div id="root"\|<script' || err "/ did not serve the dashboard shell"
edge /runtime-config.js | grep -q '__AGENT_RELAY_DASHBOARD_CONFIG__' || err "/runtime-config.js did not reach the dashboard"
edge /settings/members | grep -qi '<script' || err "a client-side route did not fall back to the dashboard shell"
expect "Control sign-in page" 200 /login
edge /.well-known/oauth-authorization-server -D - -o /dev/null | grep -qi '^content-type: application/json' \
  || err "/.well-known/oauth-authorization-server did not reach Control"
edge /v1/sessions | grep -q sessions_pipeline_not_configured || err "/v1 did not answer sessions_pipeline_not_configured"
expect "sessions refusal status" 503 /v1/sessions
expect "/cloud/apix stays on the dashboard" 200 /cloud/apix
expect "/internal is not routed to Control" 200 /internal/v1/auth/introspect

step "first sign-in with the setup key"
setup_key=$(envval relay-control SELFHOST_SETUP_KEY)
admin_password=$(rand)
form() { edge /login/setup -X POST -H "Origin: $public" -H 'content-type: application/x-www-form-urlencoded' "$@"; }
form --data-urlencode "setup_key=$setup_key" --data-urlencode "next=/" -o "$WORK/setup1.html" -w '%{http_code}' >"$WORK/setup1.code"
[ "$(cat "$WORK/setup1.code")" = 200 ] || err "setup key check answered $(cat "$WORK/setup1.code")"
grep -qi 'password' "$WORK/setup1.html" || err "setup key check did not ask for a password"
form --data-urlencode "setup_key=$setup_key" --data-urlencode "password=$admin_password" --data-urlencode "next=/" \
  -D "$WORK/setup2.headers" -o /dev/null
grep -qi '^HTTP/[0-9.]* 303' "$WORK/setup2.headers" || err "setting the password did not redirect: $(head -1 "$WORK/setup2.headers")"
grep -qi '^set-cookie:' "$WORK/setup2.headers" || err "setting the password set no session cookie"
cookie=$(sed -n 's/^[Ss]et-[Cc]ookie: \([^;]*\).*/\1/p' "$WORK/setup2.headers" | head -1)

step "the session belongs to the bootstrap owner; the default workspace is bound to Relaycast"
edge /cloud/api/auth/session -H "Cookie: $cookie" -o "$WORK/session.json" -w '%{http_code}' >"$WORK/session.code"
[ "$(cat "$WORK/session.code")" = 200 ] || err "/cloud/api/auth/session answered $(cat "$WORK/session.code")"
grep -q 'owner@render-smoke.agentrelay.com' "$WORK/session.json" || err "the session is not the bootstrap owner's"
bound=$(psql_super -d "$database" -At <<'SQL'
SELECT count(*) FROM workspaces
 WHERE relaycast_workspace_id IS NOT NULL AND relaycast_api_key_ciphertext IS NOT NULL;
SQL
)
[ "$bound" -ge 1 ] || err "no workspace is bound to a Relaycast workspace"

step "database roles: the API runs as the runtime login"
# psql interpolates :'r' only in script input, not in -c.
roles=$(psql_super -d "$database" -At -F ' ' -v r="$runtime" <<'SQL'
SELECT rolsuper, rolcreaterole, has_schema_privilege(:'r', 'public', 'CREATE') FROM pg_roles WHERE rolname = :'r';
SQL
)
[ "$roles" = "f f f" ] || err "runtime login (rolsuper rolcreaterole public CREATE): '$roles', expected 'f f f'"
users=$(psql_super -d "$database" -At <<'SQL'
SELECT DISTINCT usename FROM pg_stat_activity
 WHERE datname = current_database() AND pid <> pg_backend_pid() AND backend_type = 'client backend';
SQL
)
[ "$users" = "$runtime" ] || err "API connections use '$users', expected only $runtime"
# The verifier, never the password, reaches the server; nothing logged it.
if compose logs --no-color db 2>&1 | grep -F -- "$(envval relay-control CONTROL_RUNTIME_DB_PASSWORD)" >/dev/null; then
  err "the runtime password appears in the Postgres log"
fi

if [ "$fail" -ne 0 ]; then
  echo "Render Blueprint smoke: FAILED"
  exit 1
fi
echo "Render Blueprint smoke: OK"
