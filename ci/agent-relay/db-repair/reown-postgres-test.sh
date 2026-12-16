#!/usr/bin/env bash
# databaseGuard.repair.reownMasterObjects against real PostgreSQL 16, 17 and 18:
# the decision's discovery queries and the re-own transaction
# (charts/agent-relay/files/db-repair/reown.mjs), exactly as repair.mjs runs
# them, on a database whose only master-owned object is a standalone composite
# type (CREATE TYPE ... AS (...)). It must read as "re-own", be moved to the
# dedicated owner, and that owner's later ALTER TYPE must work.
#
# The server models RDS: the only superuser is rdsadmin; the master login
# "postgres" has CREATEROLE and CREATEDB and is no superuser.
# Needs Docker and node. No published ports, no cloud access. PG_IMAGES overrides the list.
set -euo pipefail
TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../../../scripts/selfhost/tests/postgres-image-fallback.sh"
REOWN="$(cd -- "${TEST_DIR}/../../.." && pwd)/charts/agent-relay/files/db-repair/reown.mjs"
DEFAULT_PG_IMAGES="postgres:16@sha256:07abc3f43c9395b0bdbbab36bc25ddb0e8d83cd4fcafb5fb7d6abe14ff156dd8
  postgres:17@sha256:ff87138949ad9a46f32ff23bd6852b52ce024a13dffe9b4087be98292cdd3b4f
  postgres:18@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328"
tmp="$(mktemp -d)"
CONTAINER=""
cleanup() { [[ -z "$CONTAINER" ]] || docker rm -fv "$CONTAINER" >/dev/null 2>&1 || true; rm -rf "$tmp"; }
trap cleanup EXIT
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$*"; }

# The SQL repair.mjs runs, as prepared statements ($1 bound by EXECUTE).
node --input-type=module -e '
import { writeFileSync } from "node:fs";
const m = await import(process.argv[1]);
const dir = process.argv[2];
writeFileSync(`${dir}/relations.sql`, `PREPARE q(text) AS ${m.FOREIGN_OWNED_RELATIONS_SQL};\nEXECUTE q(:'"'"'owner'"'"');\n`);
writeFileSync(`${dir}/other.sql`, `PREPARE q(text) AS ${m.MASTER_OTHER_OBJECTS_SQL};\nEXECUTE q(:'"'"'master'"'"');\n`);
writeFileSync(`${dir}/reown.sql`, `BEGIN;\nSET LOCAL lock_timeout = '"'"'30s'"'"';\nSELECT pg_catalog.set_config('"'"'agent_relay.reown_owner'"'"', :'"'"'owner'"'"', true);\n${m.REOWN_DO};\nCOMMIT;\n`);
' "$REOWN" "$tmp"
chmod 755 "$tmp"; chmod 644 "$tmp"/*.sql

MASTER_PW="m-$(openssl rand -hex 12)"
OWNER_PW="o-$(openssl rand -hex 12)"
run_fixture() {
  local image="$1" ip rel other out decision
  image="$(postgres_test_image "$image")"
  CONTAINER="$(docker run -d -e POSTGRES_USER=rdsadmin -e POSTGRES_PASSWORD="$(openssl rand -hex 12)" -v "$tmp:/t:ro" "$image")"
  for attempt in $(seq 1 60); do
    docker exec "$CONTAINER" pg_isready -h 127.0.0.1 -U rdsadmin >/dev/null 2>&1 && break
    [[ "$attempt" != 60 ]] || fail "$image did not become ready"
    sleep 1
  done
  sleep 1
  ip="$(docker exec "$CONTAINER" hostname -i | awk '{print $1}')"
  su() { docker exec -i "$CONTAINER" psql -X -q -A -t -v ON_ERROR_STOP=1 -U rdsadmin -d "${1:-postgres}"; }
  # as <user> <password> <db> [psql args]: over TCP with SCRAM, as RDS would see it.
  as() { local u="$1" p="$2" d="$3"; shift 3; docker exec -i -e PGPASSWORD="$p" "$CONTAINER" psql -X -q -A -t -v ON_ERROR_STOP=1 -h "$ip" -U "$u" -d "$d" "$@"; }
  m() { as postgres "$MASTER_PW" "$@"; }

  su <<SQL
CREATE ROLE postgres LOGIN CREATEROLE CREATEDB PASSWORD '$MASTER_PW';
SQL
  m postgres <<<"CREATE DATABASE relaycontrol"
  # The master's only object there: a standalone composite type.
  m relaycontrol <<<"CREATE TYPE public.pair AS (a int, b int)"
  # What repair.mjs does before the re-own: create the dedicated owner, grant
  # itself SET on it, and hand it the database (so public, owned by
  # pg_database_owner, is the owner's to create in).
  m postgres <<SQL
CREATE ROLE control_owner LOGIN PASSWORD '$OWNER_PW';
GRANT control_owner TO CURRENT_USER WITH SET TRUE;
ALTER DATABASE relaycontrol OWNER TO control_owner;
SQL

  rel="$(m relaycontrol -v owner=control_owner -f /t/relations.sql)"
  [[ -z "$rel" ]] || fail "$image: a composite type counted as a relation: $rel"
  other="$(m relaycontrol -v master=postgres -f /t/other.sql)"
  [[ "$other" == 1 ]] || fail "$image: the master-owned composite type not counted (other=$other)"
  decision="$(node --input-type=module -e '
const { ownershipDecision } = await import(process.argv[1]);
const n = Number(process.argv[2]);
const rows = n > 0 ? [{ owner: "postgres", n, kind: "schema/type/routine object(s)" }] : [];
console.log(ownershipDecision({ db: "relaycontrol", owner: "control_owner", master: "postgres", rows, reown: true }).action);
' "$REOWN" "$other")"
  [[ "$decision" == reown ]] || fail "$image: decision $decision, not reown"
  pass "$image: a composite-only database is found (0 relations, 1 type) and the decision is reown"

  out="$(m relaycontrol -v owner=control_owner -f /t/reown.sql 2>&1)" || fail "$image: the re-own failed: $out"
  grep -q 'REOWNED schemas=0 relations=0 sequences=0 types=1 routines=0' <<<"$out" || fail "$image: the re-own reported: $out"
  [[ "$(su relaycontrol <<<"SELECT pg_catalog.pg_get_userbyid(typowner) FROM pg_catalog.pg_type WHERE oid = 'public.pair'::regtype")" == control_owner ]] \
    || fail "$image: public.pair is not control_owner's"
  [[ "$(m relaycontrol -v master=postgres -f /t/other.sql)" == 0 ]] || fail "$image: the master still owns a counted object"
  as control_owner "$OWNER_PW" relaycontrol <<<"ALTER TYPE public.pair ADD ATTRIBUTE c int" || fail "$image: control_owner cannot ALTER TYPE public.pair"
  pass "$image: the composite type is re-owned in one transaction, nothing is left counted, and control_owner can ALTER TYPE it"

  docker rm -fv "$CONTAINER" >/dev/null 2>&1 || true
  CONTAINER=""
}

for image in ${PG_IMAGES:-$DEFAULT_PG_IMAGES}; do run_fixture "$image"; done
