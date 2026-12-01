#!/usr/bin/env bash
# configure-rds.sh's database Jobs, run against real PostgreSQL 16, 17 and 18:
# the read-only check (--check-databases), the re-own (--reown-master-objects)
# and the login re-key (--rekey-missing-logins). The scripts are the ones the
# Jobs run (configure-rds.sh sourced with CONFIGURE_RDS_LIB_ONLY=1); here they
# run inside the server's own container, over TCP with SCRAM passwords.
#
# The server models RDS: the only superuser is rdsadmin; the master login
# "postgres" has CREATEROLE and CREATEDB and is no superuser. The state is the
# one an install reaches when relay-control's migrations ran as the master:
# relaycontrol's schema (tables with serial and identity columns, a partitioned
# table, views, a materialized view, a standalone sequence, enum, domain, range
# and composite types, functions, a procedure, an aggregate, an extension) owned
# by the master, with the install seed (1 user, 1 organization).
#
# Needs Docker. No published ports, no cloud access. PG_IMAGES overrides the list.
set -euo pipefail
TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$(cd -- "${TEST_DIR}/.." && pwd)/configure-rds.sh"
DEFAULT_PG_IMAGES="postgres:16@sha256:07abc3f43c9395b0bdbbab36bc25ddb0e8d83cd4fcafb5fb7d6abe14ff156dd8
  postgres:17@sha256:ff87138949ad9a46f32ff23bd6852b52ce024a13dffe9b4087be98292cdd3b4f
  postgres:18@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328"
tmp="$(mktemp -d)"
CONTAINER=""
cleanup() { [[ -z "$CONTAINER" ]] || docker rm -fv "$CONTAINER" >/dev/null 2>&1 || true; rm -rf "$tmp"; }
trap cleanup EXIT
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$*"; }
umask 077

# The Job scripts, exactly as configure-rds.sh builds them.
mkdir -p "$tmp/t" "$tmp/stub"
for t in aws kubectl curl; do printf '#!/bin/sh\nexit 0\n' >"$tmp/stub/$t"; chmod +x "$tmp/stub/$t"; done
lib() { env PATH="$tmp/stub:$PATH" CONFIGURE_RDS_LIB_ONLY=1 bash -c 'S="$1" C="$2"; set --; source "$S"; eval "$C"' _ "$SCRIPT" "$1"; }
lib dbcheck_job_sh >"$tmp/t/check.sh"
lib reown_sql >"$tmp/t/reown.sql"
lib reown_job_sh >"$tmp/t/reown.sh"
lib rekey_job_sh >"$tmp/t/rekey.sh"
REOWN_TARGETS="$(lib 'printf %s "$REOWN_TARGETS"')"
chmod -R a+rX "$tmp/t"; chmod 755 "$tmp/t"

MASTER_PW="m-$(openssl rand -hex 12)"
run_fixture() {
local image="$1" major
CONTAINER="$(docker run -d -e POSTGRES_USER=rdsadmin -e POSTGRES_PASSWORD="$(openssl rand -hex 12)" \
  -v "$tmp/t:/t:ro" "$image")"
for attempt in $(seq 1 60); do
  docker exec "$CONTAINER" pg_isready -h 127.0.0.1 -U rdsadmin >/dev/null 2>&1 && break
  [[ "$attempt" != 60 ]] || fail "$image did not become ready"
  sleep 1
done
sleep 1
IP="$(docker exec "$CONTAINER" hostname -i | awk '{print $1}')"
su() { docker exec -i "$CONTAINER" psql -X -q -A -t -v ON_ERROR_STOP=1 -U rdsadmin -d "${1:-postgres}"; }
# as <user> <password> <db>: over TCP with SCRAM, as RDS would see it.
as() { docker exec -i -e PGPASSWORD="$2" "$CONTAINER" psql -X -q -A -t -v ON_ERROR_STOP=1 -h "$IP" -U "$1" -d "${3:-postgres}"; }
m() { as postgres "$MASTER_PW" "${1:-postgres}"; }
# job <script> [env...]: a Job script as the master, inside the server container.
job() { local s="$1"; shift; docker exec -i -e PGHOST="$IP" -e PGUSER=postgres -e PGPASSWORD="$MASTER_PW" -e PGDATABASE=postgres \
          -e PGSSLMODE=disable -e PGCONNECT_TIMEOUT=5 -e HOME=/tmp "$@" "$CONTAINER" sh "$s"; }
major="$(docker exec "$CONTAINER" psql -XAt -U rdsadmin -c 'SHOW server_version_num' | cut -c1-2)"

su <<SQL
CREATE ROLE rds_superuser NOLOGIN;
CREATE ROLE postgres LOGIN CREATEROLE CREATEDB PASSWORD '$MASTER_PW';
GRANT rds_superuser TO postgres WITH ADMIN OPTION;
SQL
# The customer's state: the master created the databases, then relay-control's
# migrations ran as the master.
for db in relaycontrol relaycast hoopdb; do m <<<"CREATE DATABASE $db"; done
m relaycontrol <<'SQL'
CREATE EXTENSION pg_trgm;
CREATE SCHEMA drizzle;
CREATE TABLE drizzle.__drizzle_migrations (id serial PRIMARY KEY, hash text NOT NULL);
CREATE TYPE public.member_role AS ENUM ('owner', 'member');
CREATE DOMAIN public.email AS text CHECK (VALUE LIKE '%@%');
CREATE TYPE public.int_span AS RANGE (subtype = int4);
CREATE TYPE public.pair AS (a int, b int);
CREATE TABLE public.organizations (id serial PRIMARY KEY, name text NOT NULL);
CREATE TABLE public.users (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, email public.email NOT NULL,
  role public.member_role NOT NULL DEFAULT 'member', org_id int REFERENCES public.organizations(id), span public.int_span);
CREATE TABLE public.workspaces (id serial PRIMARY KEY, org_id int REFERENCES public.organizations(id), name text);
CREATE INDEX users_email_trgm ON public.users USING gin ((email::text) gin_trgm_ops);
CREATE TABLE public.events (id bigserial, at date NOT NULL, PRIMARY KEY (id, at)) PARTITION BY RANGE (at);
CREATE TABLE public.events_2026 PARTITION OF public.events FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');
CREATE SEQUENCE public.invite_codes;
CREATE VIEW public.user_emails AS SELECT id, email FROM public.users;
CREATE MATERIALIZED VIEW public.org_counts AS SELECT org_id, count(*) AS n FROM public.users GROUP BY org_id;
CREATE FUNCTION public.touch() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RETURN NEW; END$$;
CREATE FUNCTION public.add(a int, b int) RETURNS int LANGUAGE sql IMMUTABLE AS 'SELECT a + b';
CREATE PROCEDURE public.noop() LANGUAGE sql AS 'SELECT 1';
CREATE AGGREGATE public.sum_pairs(int) (SFUNC = public.add, STYPE = int, INITCOND = '0');
CREATE TRIGGER users_touch BEFORE UPDATE ON public.users FOR EACH ROW EXECUTE FUNCTION public.touch();
INSERT INTO public.organizations (name) VALUES ('first');
INSERT INTO public.users (email, role, org_id) VALUES ('admin@corp.test', 'owner', 1);
INSERT INTO drizzle.__drizzle_migrations (hash) VALUES ('h1'), ('h2');
REFRESH MATERIALIZED VIEW public.org_counts;
SQL
# rds-setup.sh pre, as far as it touches these databases: the dedicated owner
# logins, the master's SET on them, and the databases handed over.
CTL_PW="c-$(openssl rand -hex 12)"; CAST_PW="r-$(openssl rand -hex 12)"
m relaycontrol <<SQL
CREATE ROLE control_owner LOGIN PASSWORD '$CTL_PW';
CREATE ROLE control_api_runtime LOGIN PASSWORD 'unused-$(openssl rand -hex 8)';
GRANT control_owner TO CURRENT_USER WITH SET TRUE;
ALTER DATABASE relaycontrol OWNER TO control_owner;
GRANT CONNECT ON DATABASE relaycontrol TO control_api_runtime;
SQL
m relaycast <<SQL
CREATE ROLE relaycast_owner LOGIN PASSWORD '$CAST_PW';
CREATE ROLE relaycast_runtime LOGIN PASSWORD 'unused-$(openssl rand -hex 8)';
GRANT relaycast_owner TO CURRENT_USER WITH SET TRUE;
ALTER SCHEMA public OWNER TO relaycast_owner;
SQL

# --- The read-only check ---------------------------------------------------------
out="$(job /t/check.sh -e PGOPTIONS='-c default_transaction_read_only=on')" || fail "PG$major check: exit $?: $out"
grep -qx 'DONE' <<<"$out" || fail "PG$major check: no DONE: $out"
line="$(grep '^DB relaycontrol ' <<<"$out")"
# 6 tables (incl. the partitioned table and its partition), 2 views, 6 sequences
# (5 owned by columns, 1 standalone), 5 types (a range and its multirange), 3 routines + the aggregate, 1 schema.
[[ "$line" == "DB relaycontrol owner=control_owner master_owned=24 tables=6 views=2 sequences=6 types=5 routines=4 schemas=1 other=0 rows=users:1,organizations:1,workspaces:0" ]] \
  || fail "PG$major check: relaycontrol line: $line"
grep -qx 'DB relaycast owner=postgres master_owned=0 tables=0 views=0 sequences=0 types=0 routines=0 schemas=0 other=0 rows=none' <<<"$out" || fail "PG$major check: relaycast: $out"
grep -qx 'DB hoopdb owner=postgres master_owned=0 tables=0 views=0 sequences=0 types=0 routines=0 schemas=0 other=0 rows=none' <<<"$out" || fail "PG$major check: hoopdb: $out"
d="$(lib db_decision <<<"$out")"
[[ "$d" == "reset needed: 24 master-owned object(s)"*"--reown-master-objects hands them to the dedicated owners in place and keeps every row" ]] || fail "PG$major check: decision: $d"
m relaycontrol <<<"INSERT INTO public.workspaces (org_id, name) VALUES (1, 'w')"
out2="$(job /t/check.sh -e PGOPTIONS='-c default_transaction_read_only=on')"
[[ "$(lib db_decision <<<"$out2")" == "data present: STOP."* ]] || fail "PG$major check: a workspace row is not data: $out2"
m relaycontrol <<<"DELETE FROM public.workspaces"
# Read-only for real: the same session refuses a write, for that reason.
ro="$(docker exec -e PGHOST="$IP" -e PGUSER=postgres -e PGPASSWORD="$MASTER_PW" -e PGSSLMODE=disable -e PGOPTIONS='-c default_transaction_read_only=on' \
     "$CONTAINER" psql -X -q -v ON_ERROR_STOP=1 -d relaycontrol -c "INSERT INTO public.workspaces (name) VALUES ('w')" 2>&1)" \
  && fail "PG$major check: default_transaction_read_only=on did not stop a write"
[[ "$ro" == *"cannot execute INSERT in a read-only transaction"* ]] || fail "PG$major check: the write failed for another reason: $ro"
pass "PG$major check: every master-owned object counted by kind (extension members excluded), the seed read, 'reset needed' then 'data present: STOP'; the session is read-only"

# --- The re-own ----------------------------------------------------------------
# relaycast: two tables the master made (one the migration ledger), with no
# grant to relaycast_runtime: the re-own must also restore its runtime contract.
m relaycast <<'SQL'
CREATE TABLE public.notes (id serial PRIMARY KEY, body text);
CREATE TABLE public._engine_migrations (id int PRIMARY KEY);
INSERT INTO public.notes (body) VALUES ('kept');
SQL
before="$(m relaycontrol <<<"SELECT (SELECT count(*) FROM public.users)||','||(SELECT count(*) FROM public.organizations)||','||(SELECT count(*) FROM drizzle.__drizzle_migrations)||','||(SELECT n FROM public.org_counts)")"
# An object kind the re-own does not move: the whole transaction rolls back.
m relaycontrol <<<"CREATE TEXT SEARCH CONFIGURATION public.plain (COPY = pg_catalog.simple)"
set +e; rout="$(job /t/reown.sh -e REOWN_SQL=/t/reown.sql -e REOWN_TARGETS="$REOWN_TARGETS" 2>&1)"; rc=$?; set -e
[[ "$rc" != 0 ]] && grep -q '^REOWN_FAIL relaycontrol: .*still owns 1 object(s) this re-own does not move (text search configuration [a-z.]*plain).*rolled back' <<<"$rout" \
  || fail "PG$major re-own: an unhandled object did not roll back: $rout"
[[ "$(su relaycontrol <<<"SELECT count(*) FROM pg_class WHERE relowner = 'postgres'::regrole AND relnamespace IN ('public'::regnamespace, 'drizzle'::regnamespace) AND relkind IN ('r','p')" | tail -n1)" == 6 ]] \
  || fail "PG$major re-own: the rolled-back transaction changed an owner"
grep -q '^REOWN relaycast\|^REOWNED relaycast' <<<"$rout" || fail "PG$major re-own: relaycast not handled after relaycontrol failed: $rout"
m relaycontrol <<<"DROP TEXT SEARCH CONFIGURATION public.plain"
# A target that is not a dedicated owner is refused.
set +e; bad="$(job /t/reown.sh -e REOWN_SQL=/t/reown.sql -e REOWN_TARGETS='relaycontrol:postgres' 2>&1)"; brc=$?; set -e
[[ "$brc" != 0 && "$bad" == *"is not a dedicated owner login"* ]] || fail "PG$major re-own: the master as target was not refused: $bad"
rout="$(job /t/reown.sh -e REOWN_SQL=/t/reown.sql -e REOWN_TARGETS="$REOWN_TARGETS" 2>&1)" || fail "PG$major re-own: $rout"
grep -qxE "REOWNED relaycontrol -> control_owner: schemas=1 relations=8 sequences=1 types=(4|5) routines=4" <<<"$rout" || fail "PG$major re-own: counts: $rout"
grep -qx 'REOWNED relaycast -> relaycast_owner: schemas=0 relations=0 sequences=0 types=0 routines=0' <<<"$rout" || fail "PG$major re-own: relaycast (moved by the first run): $rout"
# The relaycast runtime contract the chart's guard checks.
contract="$(su relaycast <<'SQL'
SELECT (SELECT bool_and(has_table_privilege('relaycast_runtime', 'public.notes', p)) FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE']) p)
   AND has_table_privilege('relaycast_runtime', 'public._engine_migrations', 'SELECT')
   AND NOT has_table_privilege('relaycast_runtime', 'public._engine_migrations', 'INSERT,UPDATE,DELETE,TRUNCATE')
   AND (SELECT bool_and(has_sequence_privilege('relaycast_runtime', 'public.notes_id_seq', p)) FROM unnest(ARRAY['SELECT','USAGE','UPDATE']) p)
   AND (SELECT count(*) FROM public.notes) = 1
   AND NOT EXISTS (SELECT 1 FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) a
                   WHERE c.relnamespace = 'public'::regnamespace AND a.grantee = 0)
   AND (SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r','S')
          AND pg_get_userbyid(relowner) <> 'relaycast_owner') = 0
SQL
)"
[[ "$contract" == t ]] || fail "PG$major re-own: relaycast_runtime's contract after the re-own (DML, ledger read-only, sequences, no PUBLIC): $contract"
after="$(m relaycontrol <<<"SELECT (SELECT count(*) FROM public.users)||','||(SELECT count(*) FROM public.organizations)||','||(SELECT count(*) FROM drizzle.__drizzle_migrations)||','||(SELECT n FROM public.org_counts)")"
[[ "$before" == "$after" ]] || fail "PG$major re-own: data changed ($before -> $after)"
left="$(job /t/check.sh -e PGOPTIONS='-c default_transaction_read_only=on')"
grep -q '^DB relaycontrol owner=control_owner master_owned=0 ' <<<"$left" || fail "PG$major re-own: the master still owns something: $left"
[[ "$(lib db_decision <<<"$left")" == "in place OK"* ]] || fail "PG$major re-own: decision after: $left"
# The extension and its members stay with their owner; only the dedicated owner owns the rest.
[[ "$(su relaycontrol <<<"SELECT pg_get_userbyid(extowner) FROM pg_extension WHERE extname = 'pg_trgm'" | tail -n1)" == postgres ]] || fail "PG$major re-own: the extension moved"
# The dedicated owner now runs migrations: change every kind of object it got.
as control_owner "$CTL_PW" relaycontrol >/dev/null <<'SQL' || fail "PG$major re-own: control_owner cannot alter what it now owns"
ALTER TABLE public.users ADD COLUMN migrated boolean DEFAULT true;
INSERT INTO public.users (email, org_id) VALUES ('two@corp.test', 1);
SELECT nextval('public.invite_codes');
ALTER TYPE public.member_role ADD VALUE 'viewer';
ALTER DOMAIN public.email SET NOT NULL;
CREATE OR REPLACE VIEW public.user_emails AS SELECT id, email, migrated FROM public.users;
REFRESH MATERIALIZED VIEW public.org_counts;
CREATE OR REPLACE FUNCTION public.add(a int, b int) RETURNS int LANGUAGE sql IMMUTABLE AS 'SELECT a + b + 0';
ALTER TABLE drizzle.__drizzle_migrations ADD COLUMN created_at timestamptz;
CREATE TABLE drizzle.more (id int);
INSERT INTO public.events (at) VALUES ('2026-06-01');
SQL
again="$(job /t/reown.sh -e REOWN_SQL=/t/reown.sql -e REOWN_TARGETS="$REOWN_TARGETS" 2>&1)" || fail "PG$major re-own rerun: $again"
grep -qx 'REOWNED relaycontrol -> control_owner: schemas=0 relations=0 sequences=0 types=0 routines=0' <<<"$again" || fail "PG$major re-own rerun is not a no-op: $again"
pass "PG$major re-own: an unhandled object rolls the database's transaction back; then every kind moves to control_owner in one transaction, rows unchanged, the extension untouched, control_owner can migrate, a rerun is a no-op; relaycast's re-owned tables get relaycast_runtime's contract (DML, ledger read-only, sequences)"
# A database whose only master-owned object is a standalone composite type
# (no relation of the master's): the check still counts it, and the re-own moves it.
m relaycast <<<"CREATE TYPE public.pair_only AS (a int, b int)"
comp="$(job /t/check.sh -e PGOPTIONS='-c default_transaction_read_only=on')"
grep -qx 'DB relaycast owner=postgres master_owned=1 tables=0 views=0 sequences=0 types=1 routines=0 schemas=0 other=0 rows=none' <<<"$comp" \
  || fail "PG$major composite only: not counted: $comp"
# (relaycontrol holds a second user by now, so: data present, not in place OK.)
[[ "$(lib db_decision <<<"$comp")" == "data present: STOP. 1 master-owned object(s)"*"--reown-master-objects hands them"* ]] || fail "PG$major composite only: decision: $comp"
cout="$(job /t/reown.sh -e REOWN_SQL=/t/reown.sql -e REOWN_TARGETS="$REOWN_TARGETS" 2>&1)" || fail "PG$major composite only: re-own: $cout"
grep -qx 'REOWNED relaycast -> relaycast_owner: schemas=0 relations=0 sequences=0 types=1 routines=0' <<<"$cout" || fail "PG$major composite only: re-own counts: $cout"
grep -q '^DB relaycast owner=postgres master_owned=0 ' <<<"$(job /t/check.sh -e PGOPTIONS='-c default_transaction_read_only=on')" || fail "PG$major composite only: still the master's"
as relaycast_owner "$CAST_PW" relaycast >/dev/null <<<"ALTER TYPE public.pair_only ADD ATTRIBUTE c int" || fail "PG$major composite only: relaycast_owner cannot ALTER TYPE it"
pass "PG$major composite only: a standalone composite type as the master's only object is counted (decision: not in place OK), re-owned, and its owner can ALTER TYPE it"

# --- The re-key ------------------------------------------------------------------
# Dedicated logins the master created (it holds ADMIN on them, PG16+), the
# dormant eraser (NOLOGIN on the dedicated layout), and one the master may not alter.
m <<<"CREATE ROLE bulls96_session_erase_search NOLOGIN PASSWORD 'old-$(openssl rand -hex 8)'"
su <<<"CREATE ROLE hoopdb_owner LOGIN PASSWORD 'hoop-old-pw'"
rk() { # <roles...>: runs the re-key Job with fresh passwords; echoes its output; sets RK_RC and RK_DIR
  RK_DIR="$(docker exec "$CONTAINER" mktemp -d)"
  docker exec "$CONTAINER" chmod 700 "$RK_DIR"
  printf '%s\n' "$@" | docker exec -i "$CONTAINER" sh -c "cat >$RK_DIR/roles"
  local r
  for r in "$@"; do openssl rand -hex 24 | tr -d '\n' | docker exec -i "$CONTAINER" sh -c "cat >$RK_DIR/pw-$r"; done
  docker exec "$CONTAINER" sh -c "mkdir $RK_DIR/w"
  set +e
  RK_OUT="$(docker exec -e PGHOST="${RK_HOST:-$IP}" -e PGSSLMODE=disable -e PGCONNECT_TIMEOUT=5 -e SECRET_DIR="$RK_DIR" -e WORK_DIR="$RK_DIR/w" \
      "$CONTAINER" sh -c "printf postgres >$RK_DIR/PGUSER; printf '%s' '$MASTER_PW' >$RK_DIR/PGPASSWORD; sh /t/rekey.sh" 2>&1)"
  RK_RC=$?
  set -e
}
pw_of() { docker exec "$CONTAINER" cat "$RK_DIR/pw-$1"; }
rk control_owner relaycast_runtime bulls96_session_erase_search
[[ "$RK_RC" == 0 ]] || fail "PG$major re-key: exit $RK_RC: $RK_OUT"
grep -qx 'ALTER_EXIT 0' <<<"$RK_OUT" && grep -qx 'AUTH_OK control_owner' <<<"$RK_OUT" && grep -qx 'AUTH_OK relaycast_runtime' <<<"$RK_OUT" \
  && grep -qx 'AUTH_OK bulls96_session_erase_search (signed in; NOLOGIN refused after authentication)' <<<"$RK_OUT" || fail "PG$major re-key: $RK_OUT"
[[ "$(as control_owner "$(pw_of control_owner)" <<<'SELECT 1')" == 1 ]] || fail "PG$major re-key: the new password does not work"
if as control_owner "$CTL_PW" <<<'SELECT 1' >/dev/null 2>&1; then fail "PG$major re-key: the old password still works"; fi
NEW_CTL="$(pw_of control_owner)"
# NOLOGIN is only accepted after the password was: a wrong one fails.
set +e
nl="$(docker exec -e PGHOST="$IP" -e PGSSLMODE=disable -e PGCONNECT_TIMEOUT=5 "$CONTAINER" sh -c \
  "PGUSER=bulls96_session_erase_search PGPASSWORD=wrong-password-0000000000000000000000000000000000 psql -X -A -t -d postgres -c 'select 1' 2>&1")"
set -e
[[ "$nl" == *'password authentication failed for user "bulls96_session_erase_search"'* ]] \
  || fail "PG$major re-key: a wrong password for a NOLOGIN role did not fail authentication first: $nl"
# One login the master may not alter: the transaction rolls back; nothing changed, every sign-in fails.
rk control_owner hoopdb_owner
[[ "$RK_RC" != 0 ]] && ! grep -qx 'ALTER_EXIT 0' <<<"$RK_OUT" && grep -q '^AUTH_FAIL control_owner' <<<"$RK_OUT" && grep -q '^AUTH_FAIL hoopdb_owner' <<<"$RK_OUT" \
  || fail "PG$major re-key: a refused ALTER: $RK_OUT"
[[ "$(as control_owner "$NEW_CTL" <<<'SELECT 1')" == 1 ]] || fail "PG$major re-key: a rolled-back re-key changed control_owner's password"
# The master itself, inside the database too.
rk control_owner postgres
[[ "$RK_RC" != 0 ]] && grep -q 'REKEY: not every login exists as a plain login' <<<"$RK_OUT" || fail "PG$major re-key: the master was re-keyed: $RK_OUT"
[[ "$(as postgres "$MASTER_PW" <<<'SELECT 1')" == 1 ]] || fail "PG$major re-key: the master's password changed"
# CONNECT on postgres refused after authentication: accepted; a DNS failure is not.
su <<<"REVOKE CONNECT ON DATABASE postgres FROM PUBLIC; GRANT CONNECT ON DATABASE postgres TO postgres"
rk control_owner
[[ "$RK_RC" == 0 ]] && grep -qx 'AUTH_OK control_owner (signed in; CONNECT on database postgres refused after authentication)' <<<"$RK_OUT" \
  || fail "PG$major re-key: the post-auth CONNECT refusal: $RK_OUT"
RK_HOST=no-such-host.invalid rk control_owner
[[ "$RK_RC" != 0 ]] && grep -q '^AUTH_FAIL control_owner: ' <<<"$RK_OUT" || fail "PG$major re-key: a DNS failure passed: $RK_OUT"
su <<<"GRANT CONNECT ON DATABASE postgres TO PUBLIC"
pass "PG$major re-key: one transaction (all or nothing, never the master), new passwords proven by a fresh sign-in; NOLOGIN and CONNECT refusals count only after the password; DNS fails closed"

docker rm -fv "$CONTAINER" >/dev/null; CONTAINER=""
}

for image in ${PG_IMAGES:-$DEFAULT_PG_IMAGES}; do run_fixture "$image"; done
