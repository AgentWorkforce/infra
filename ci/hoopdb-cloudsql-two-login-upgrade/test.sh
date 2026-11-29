#!/usr/bin/env bash
# HoopDb Cloud SQL two-login upgrade fixture (AgentWorkforce/infra#578).
#
# Offline only: one disposable PostgreSQL 16 container, no published ports, no
# cloud, cluster or production access. Every password is generated here at
# runtime, kept in a mode-700 temp dir, passed to psql only through the
# environment (\getenv), and never printed or logged.
#
# Starting state, built the way a real Cloud SQL install reaches it
# (docs/gcp-install/cloud-sql-setup.sh "pre", migrate Job, "post"):
#   1. fresh bootstrap: the pinned cloudsql_migration_roles.sql, the guide's
#      HoopDb ownership transaction, and the four pinned role bootstraps, all as
#      the emulated Cloud SQL administrator;
#   2. the pinned migrator (src/hoopdb/migrate.ts) as hoopdb_owner with the GCP
#      chart's migration profile (values-gcp.yaml worker.migrations);
#   3. bulls96_legacy_export_privacy removed, modelling an installation whose
#      bootstrap predates that role (see "Emulated" below);
#   4. the guide's promotion of bulls96_session_ingest and bulls96_read_api to
#      LOGIN NOINHERIT with its exact role settings, then the guide's "post"
#      (filtered role files, CONNECT grants, pinned verifiers) as hoopdb_owner.
# Then, per login separately: baseline (normalized catalog snapshot equal to
# expected/<role>.json, exact settings, invariants, pinned verifier) and
# effective-access probes; refusal and negative cases; and the positive upgrade
# case, which stays PENDING until a supported Pipeline sequence is pinned.
#
# Emulated (vanilla PostgreSQL 16, not Cloud SQL):
#   - cloudsqladmin is the bootstrap superuser (POSTGRES_USER), so PostgreSQL
#     16's automatic creator edges name it as grantor, as on Cloud SQL. On Cloud
#     SQL it is Google-internal; here the fixture logs in as it to set up the
#     cluster, inject drift and read catalogs.
#   - cloudsqlsuperuser is a NOLOGIN CREATEROLE CREATEDB role; the Cloud SQL
#     administrator `postgres` is a non-superuser LOGIN CREATEROLE CREATEDB
#     member of it. Cloud SQL's own extensions to what cloudsqlsuperuser may do
#     are NOT emulated. In particular, on vanilla PostgreSQL 16 the
#     administrator holds no ADMIN option on the trampoline-created roles, so it
#     cannot run the guide's ALTER ROLE ... LOGIN promotion; the fixture records
#     that refusal and runs the guide's exact statements as cloudsqladmin.
#   - bulls96_legacy_export_privacy is removed (DROP OWNED, DROP ROLE) after the
#     pinned migrate, because the pinned bootstrap and migration 062030 both
#     require it. A real older install never had it; its schema would also be
#     an older prefix. No older Pipeline pin is used here.
#   - Not emulated: TLS (verify-full), IAM, the Kubernetes Jobs, the services
#     image, relaycontrol/relaycast databases, the vector extension (no pinned
#     migration needs it), Cloud SQL flags, and Cloud SQL's PostgreSQL 17 pin in
#     the Pipeline proofs (this fixture runs PostgreSQL 16, the supported floor).
#
# Usage:
#   PIPELINE_SRC=<checkout from fetch-pipeline.sh> ci/hoopdb-cloudsql-two-login-upgrade/test.sh
# Optional:
#   PG_CONTAINER   an already running $PG_IMAGE container started with
#                  POSTGRES_HOST_AUTH_METHOD=trust and POSTGRES_USER=cloudsqladmin
#                  (the CI service container); otherwise one is started here
#                  (memory-capped, removed on exit).
#   OUT_DIR        results.json and per-case logs (default: a temp dir).
#   UPDATE_EXPECTED=1  rewrite expected/<role>.json from this run (review the diff).
#   UPGRADE_SEQUENCE   a file of "<admin|owner> <pipeline-relative .sql>" lines:
#                  the supported Pipeline upgrade sequence. Absent at this pin.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$HERE/lib-images.sh"
: "${PIPELINE_SRC:?set PIPELINE_SRC to a checkout made by fetch-pipeline.sh}"
PIPELINE_SRC="$(cd "$PIPELINE_SRC" && pwd)"
"$HERE/verify-pipeline.sh" "$PIPELINE_SRC"
[[ -d "$PIPELINE_SRC/node_modules" ]] || { echo "PIPELINE_SRC has no node_modules: run fetch-pipeline.sh" >&2; exit 1; }

SUPER=cloudsqladmin   # emulated Cloud SQL bootstrap superuser
ADMIN=postgres        # emulated Cloud SQL administrator (non-superuser)
OWNER=hoopdb_owner
DB=hoopdb
INGEST=bulls96_session_ingest
READER=bulls96_read_api
PRIVACY=bulls96_legacy_export_privacy
PENDING_REASON="needs a pinned supported Pipeline upgrade sequence; see #578"

SECRETS="$(mktemp -d)"; chmod 700 "$SECRETS"
OUT_DIR="${OUT_DIR:-$(mktemp -d)}"; mkdir -p "$OUT_DIR/cases"
RESULTS="$OUT_DIR/results.jsonl"; : >"$RESULTS"
OWN_CONTAINER=""
cleanup() {
  rm -rf "$SECRETS"
  if [[ -n "$OWN_CONTAINER" ]]; then docker rm -fv "$OWN_CONTAINER" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT

die() { echo "FATAL: $*" >&2; exit 1; }
log() { echo "== $*"; }

# --- container --------------------------------------------------------------
if [[ -z "${PG_CONTAINER:-}" ]]; then
  OWN_CONTAINER="hoopdb-two-login-$$"
  docker run -d --name "$OWN_CONTAINER" --memory 768m --memory-swap 768m \
    -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_USER="$SUPER" -e POSTGRES_DB=postgres \
    "$PG_IMAGE" >/dev/null
  PG_CONTAINER="$OWN_CONTAINER"
fi
[[ "$(docker inspect -f '{{.Config.Image}}' "$PG_CONTAINER")" == "$PG_IMAGE" ]] \
  || die "PG_CONTAINER does not run $PG_IMAGE (keep lint.yml's service image in sync with lib-images.sh)"
for attempt in $(seq 1 60); do
  # The image's init server listens on a Unix socket only; TCP means final server.
  if docker exec "$PG_CONTAINER" pg_isready -q -h 127.0.0.1 -U "$SUPER" -d postgres; then break; fi
  [[ "$attempt" != 60 ]] || die "PostgreSQL did not become ready"
  sleep 1
done

# --- credentials and psql -----------------------------------------------------
newpw() {
  local raw; raw="$(head -c 600 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"
  [[ ${#raw} -ge 40 ]] || die "could not generate a password"
  printf '%s' "${raw:0:40}" >"$SECRETS/$1"
}
for u in "$SUPER" "$ADMIN" "$OWNER" sessions_pipeline_runtime search_consumer_runtime "$INGEST" "$READER"; do newpw "$u"; done
# psql inside the PostgreSQL container over 127.0.0.1 (scram-sha-256 after setup).
# PGPASSWORD is passed by name only (docker exec -e NAME), never on a command line.
# Extra env names (for \getenv) may be listed in PSQL_ENV.
psql_as() {
  local user="$1" db="$2"; shift 2
  local envs=(-e PGPASSWORD) n
  for n in ${PSQL_ENV:-}; do envs+=(-e "$n"); done
  PGPASSWORD="$(<"$SECRETS/$user")" docker exec -i "${envs[@]}" "$PG_CONTAINER" \
    psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$user" -d "$db" "$@"
}
q() { local user="$1" db="$2"; shift 2; psql_as "$user" "$db" -At "$@"; }
# Run SQL (stdin or args), expect failure with SQLSTATE $1; prints the error line.
expect_sqlstate() {
  local want="$1" user="$2" db="$3"; shift 3
  local out rc
  set +e; out="$(psql_as "$user" "$db" -v VERBOSITY=verbose "$@" 2>&1)"; rc=$?; set -e
  if [[ "$rc" == 0 ]]; then echo "expected SQLSTATE $want, but it succeeded"; return 1; fi
  local got; got="$(sed -n 's/^.*ERROR:  \([0-9A-Z]\{5\}\):.*$/\1/p' <<<"$out" | head -n 1)"
  echo "$(grep -m1 'ERROR:' <<<"$out")"
  [[ "$got" == "$want" ]] || { echo "expected SQLSTATE $want, got ${got:-none}"; return 1; }
}

# --- results ------------------------------------------------------------------
record() { # name status detail
  jq -cn --arg name "$1" --arg status "$2" --arg detail "$3" '{name:$name,status:$status,detail:$detail}' >>"$RESULTS"
  case "$2" in
    pass) echo "ok - $1" ;;
    fail) echo "not ok - $1"; echo "    $3" | head -c 2000; echo ;;
    pending) echo "pending - $1 ($3)"
      [[ -z "${GITHUB_ACTIONS:-}" ]] || echo "::warning title=Pending case::$1: $3" ;;
    observation) echo "observation - $1: $3" ;;
  esac
}
CASE_N=0
run_case() { # name fn [args...]
  local name="$1"; shift
  CASE_N=$((CASE_N + 1))
  local logf; logf="$OUT_DIR/cases/$(printf '%02d' "$CASE_N").log"
  local rc
  set +e; ( set -e; "$@" ) >"$logf" 2>&1; rc=$?; set -e
  if [[ "$rc" == 0 ]]; then record "$name" pass "$(tail -n 3 "$logf" | tr '\n' ' ')"
  else record "$name" fail "$(tail -n 15 "$logf" | tr '\n' ' ')"; fi
}

# --- cluster: authentication and the Cloud SQL role shape ----------------------
log "cluster setup (emulated Cloud SQL shape on $(docker exec "$PG_CONTAINER" postgres --version))"
# Trust is only for this first connection: set the superuser's password, never
# log a failing statement's text, then require scram-sha-256 for every login.
PGHBA_SQL="COPY (SELECT unnest(ARRAY[
  'local all all scram-sha-256',
  'host all all 127.0.0.1/32 scram-sha-256',
  'host all all ::1/128 scram-sha-256'])) TO '/var/lib/postgresql/data/pg_hba.conf';"
FX_PW="$(<"$SECRETS/$SUPER")" docker exec -i -e FX_PW "$PG_CONTAINER" \
  psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$SUPER" -d postgres >/dev/null <<SQL
\getenv fx_pw FX_PW
ALTER ROLE $SUPER PASSWORD :'fx_pw';
ALTER SYSTEM SET log_min_error_statement = 'panic';
ALTER SYSTEM SET password_encryption = 'scram-sha-256';
$PGHBA_SQL
SELECT pg_reload_conf();
SQL
sleep 1
[[ "$(q "$SUPER" postgres -c 'select 1')" == 1 ]] || die "superuser cannot log in with its generated password"
set +e; PGPASSWORD=wrong-password docker exec -e PGPASSWORD "$PG_CONTAINER" \
  psql -X -h 127.0.0.1 -U "$SUPER" -d postgres -c 'select 1' >/dev/null 2>&1; wrong=$?; set -e
[[ "$wrong" != 0 ]] || die "password authentication is not enforced"
[[ "$(q "$SUPER" postgres -c 'show server_version_num')" =~ ^16 ]] || die "not PostgreSQL 16"

FX_PW="$(<"$SECRETS/$ADMIN")" PSQL_ENV=FX_PW psql_as "$SUPER" postgres >/dev/null <<SQL
\getenv fx_pw FX_PW
CREATE ROLE cloudsqlsuperuser NOLOGIN CREATEROLE CREATEDB;
CREATE ROLE $ADMIN LOGIN CREATEROLE CREATEDB NOSUPERUSER NOREPLICATION NOBYPASSRLS PASSWORD :'fx_pw';
GRANT cloudsqlsuperuser TO $ADMIN;
SQL
[[ "$(q "$ADMIN" postgres -c "select (select not rolsuper and rolcreaterole and rolcreatedb from pg_roles where rolname=current_user) and pg_has_role(current_user,'cloudsqlsuperuser','MEMBER')")" == t ]] \
  || die "administrator does not have the Cloud SQL migration-owner shape"

# Pinned SQL, read-only, at the guide's /sql path inside the container.
docker exec "$PG_CONTAINER" sh -c 'rm -rf /sql /fixture && mkdir -p /sql /fixture'
docker cp "$PIPELINE_SRC/supabase/bootstrap/." "$PG_CONTAINER:/sql/" >/dev/null
docker cp "$HERE/snapshot.sql" "$PG_CONTAINER:/fixture/snapshot.sql" >/dev/null
docker exec "$PG_CONTAINER" sh -c 'chmod -R a+rX,a-w /sql /fixture'

# --- guide "pre" (HoopDb part), as the Cloud SQL administrator -----------------
log "guide pre: databases, extensions, pinned cloudsql_migration_roles.sql, ownership, role bootstraps"
psql_as "$ADMIN" postgres -c "CREATE DATABASE $DB" >/dev/null
psql_as "$ADMIN" "$DB" -c 'CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA public; CREATE EXTENSION IF NOT EXISTS btree_gin WITH SCHEMA public;' >/dev/null
psql_as "$ADMIN" "$DB" -f /sql/cloudsql_migration_roles.sql >/dev/null
[[ "$(q "$SUPER" postgres -c "select count(*) from pg_roles where rolname='$PRIVACY'")" == 1 ]] || die "fresh bootstrap did not create $PRIVACY"
# The guide's ownership transaction (docs/gcp-install/cloud-sql-setup.sh, fresh
# install branch), with its psql variables read from the environment.
FX_O="$(<"$SECRETS/$OWNER")" FX_R="$(<"$SECRETS/sessions_pipeline_runtime")" FX_S="$(<"$SECRETS/search_consumer_runtime")" \
PSQL_ENV="FX_O FX_R FX_S" psql_as "$ADMIN" "$DB" >/dev/null <<'SQL'
\getenv owner_password FX_O
\getenv runtime_password FX_R
\getenv search_password FX_S
BEGIN;
CREATE ROLE agent_relay_hoopdb_role_creator NOLOGIN NOINHERIT CREATEROLE NOSUPERUSER NOCREATEDB NOREPLICATION NOBYPASSRLS;
GRANT agent_relay_hoopdb_role_creator TO CURRENT_USER WITH INHERIT FALSE, SET TRUE;
SET LOCAL ROLE agent_relay_hoopdb_role_creator;
CREATE ROLE hoopdb_owner LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'owner_password';
CREATE ROLE sessions_pipeline_runtime LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'runtime_password';
CREATE ROLE search_consumer_runtime LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'search_password';
ALTER ROLE search_consumer_runtime SET statement_timeout = '60s';
GRANT hoopdb_owner TO agent_relay_hoopdb_role_creator WITH INHERIT FALSE, SET TRUE;
RESET ROLE;
ALTER DATABASE hoopdb OWNER TO hoopdb_owner;
SET LOCAL ROLE hoopdb_owner;
CREATE SCHEMA sessions;
CREATE SCHEMA search_index;
\i /sql/cloudsql_owner_function_default_revoke.sql
REVOKE TEMPORARY ON DATABASE hoopdb FROM PUBLIC;
GRANT CONNECT ON DATABASE hoopdb TO sessions_pipeline_runtime;
RESET ROLE;
DROP ROLE agent_relay_hoopdb_role_creator;
COMMIT;
SQL
for f in session_directory_search_worker session_token_verifier session_ingest_roles session_read_api_roles; do
  psql_as "$ADMIN" "$DB" -f "/sql/$f.sql" >/dev/null
done
edges="$(q "$SUPER" "$DB" <<'SQL'
with protected(name) as (values
  ('anon'),('authenticated'),('service_role'),('session_directory_search_worker'),
  ('session_token_verifier'),('bulls96_session_ingest_seeder'),
  ('bulls96_canonical_feature_producer'),('bulls96_babysitter_retention'),
  ('hoopdb_owner'),('sessions_pipeline_runtime'),('search_consumer_runtime'),
  ('bulls96_read_api'),('bulls96_session_ingest'),('buffered_search_feed_runtime'),
  ('bulls96_acquisition_installer'),('bulls96_analysis_admit'),
  ('bulls96_digest_narrative'),('bulls96_legacy_export_privacy'),
  ('bulls96_privacy_eraser'),('bulls96_project_events'))
select count(*) from pg_auth_members m
join pg_roles granted on granted.oid=m.roleid
join pg_roles member on member.oid=m.member
where granted.rolname in (select name from protected)
   or member.rolname in (select name from protected)
SQL
)"
[[ "$edges" == 0 ]] || die "guide pre: protected HoopDb roles have $edges membership edges"

# --- pinned migrator, as hoopdb_owner, GCP chart migration profile --------------
log "pinned migrator (src/hoopdb/migrate.ts) as $OWNER, HOOPDB_DB_MODE=cloudsql"
set +e
PGPASSWORD="$(<"$SECRETS/$OWNER")" docker run --rm --memory 768m --memory-swap 768m \
  --user "$(id -u):$(id -g)" -e HOME=/tmp \
  --network "container:$PG_CONTAINER" -v "$PIPELINE_SRC:/src:ro" -w /src \
  -e PGPASSWORD -e BUN_RUNTIME_TRANSPILER_CACHE_PATH=0 \
  -e HOOPDB_URL="postgres://$OWNER@127.0.0.1:5432/$DB" \
  -e HOOPDB_DB_MODE=cloudsql -e HOOPDB_SUPABASE_SHIM=false -e HOOPDB_ROLE_BOOTSTRAP=false \
  -e HOOPDB_RUNTIME_ROLE=sessions_pipeline_runtime -e HOOPDB_RUNTIME_ROLE_LOGIN=true \
  -e HOOPDB_FUNCTION_BOUNDARY_MODE=global-default-revoke \
  "$BUN_IMAGE" bun src/hoopdb/migrate.ts >"$OUT_DIR/migrate.log" 2>&1
rc=$?; set -e
if [[ "$rc" != 0 ]]; then tail -n 30 "$OUT_DIR/migrate.log" >&2; die "pinned migrator failed (exit $rc)"; fi
tail -n 1 "$OUT_DIR/migrate.log"

# --- model the older installation: the newly required role is absent ------------
psql_as "$SUPER" "$DB" -c "DROP OWNED BY $PRIVACY; DROP ROLE $PRIVACY;" >/dev/null
privacy_absent() { [[ "$(q "$SUPER" postgres -c "select count(*) from pg_roles where rolname='$PRIVACY'")" == 0 ]]; }
privacy_absent || die "$PRIVACY still exists"

# --- guide "post-roles": promote both logins with the exact settings -----------
log "guide post-roles: $READER and $INGEST to LOGIN NOINHERIT with role settings"
PROMOTE_READER="ALTER ROLE bulls96_read_api LOGIN NOINHERIT PASSWORD :'p1'; ALTER ROLE bulls96_read_api SET statement_timeout='2s'; ALTER ROLE bulls96_read_api SET default_transaction_read_only=on;"
PROMOTE_INGEST="ALTER ROLE bulls96_session_ingest LOGIN NOINHERIT PASSWORD :'p1'; ALTER ROLE bulls96_session_ingest SET statement_timeout='5s'; ALTER ROLE bulls96_session_ingest SET lock_timeout='2s'; ALTER ROLE bulls96_session_ingest SET idle_in_transaction_session_timeout='10s';"
promote() { # runas role statements
  FX_P1="$(<"$SECRETS/$2")" PSQL_ENV=FX_P1 psql_as "$1" "$DB" -v VERBOSITY=verbose >/dev/null 2>"$OUT_DIR/promote.err" <<SQL
\getenv p1 FX_P1
$3
SQL
}
set +e; promote "$ADMIN" "$READER" "$PROMOTE_READER"; admin_rc=$?; set -e
admin_err="$(sed -n 's/^.*ERROR:  \([0-9A-Z]\{5\}\): \(.*\)$/\1 \2/p' "$OUT_DIR/promote.err" | head -n 1)"
if [[ "$admin_rc" == 0 ]]; then
  promote "$ADMIN" "$INGEST" "$PROMOTE_INGEST"
  record "guide promotion runs as the Cloud SQL administrator" observation "accepted on this server"
else
  [[ "$(q "$SUPER" postgres -c "select rolcanlogin from pg_roles where rolname='$READER'")" == f ]] || die "refused promotion changed $READER"
  record "guide promotion runs as the Cloud SQL administrator" observation \
    "vanilla PostgreSQL 16 refuses it ($admin_err); Cloud SQL's cloudsqlsuperuser extensions are not emulated, so the guide's exact statements run as $SUPER"
  promote "$SUPER" "$READER" "$PROMOTE_READER"
  promote "$SUPER" "$INGEST" "$PROMOTE_INGEST"
fi
rm -f "$OUT_DIR/promote.err"

# --- guide "post" (dedicated-owner layout), as hoopdb_owner ----------------------
log "guide post: filtered role files, CONNECT, pinned verifiers"
for pair in "$READER:session_read_api_role" "$INGEST:session_ingest_role"; do
  role="${pair%%:*}"; file="${pair#*:}"
  sed "/^ALTER ROLE $role /d" "$PIPELINE_SRC/supabase/bootstrap/$file.sql" >"$SECRETS/$file.filtered.sql"
  if grep -Eq '^(ALTER|CREATE)[[:space:]]+ROLE([[:space:]]|$)' "$SECRETS/$file.filtered.sql"; then die "filtered $file.sql still has a top-level ROLE statement"; fi
  docker cp "$SECRETS/$file.filtered.sql" "$PG_CONTAINER:/fixture/$file.sql" >/dev/null
  psql_as "$OWNER" "$DB" -f "/fixture/$file.sql" >/dev/null
  psql_as "$OWNER" "$DB" -c "GRANT CONNECT ON DATABASE $DB TO $role" >/dev/null
done
psql_as "$OWNER" "$DB" -f /sql/session_read_api_role_verify.sql >/dev/null
psql_as "$OWNER" "$DB" -f /sql/session_ingest_role_verify.sql >/dev/null
psql_as "$OWNER" "$DB" -f /sql/session_ingest_verify.sql >/dev/null
[[ "$(q "$SUPER" "$DB" -c "select 1 from pg_roles where rolname='search_consumer_runtime' and rolcanlogin and not rolsuper and not rolcreaterole and not rolcreatedb")" == 1 ]] \
  || die "dedicated search consumer role has drifted"
for role in "$READER" "$INGEST" search_consumer_runtime; do
  [[ "$(q "$role" "$DB" -c 'select session_user')" == "$role" ]] || die "$role cannot log in"
done
privacy_absent || die "$PRIVACY appeared during post"

# Synthetic tenants for the reader's RLS probes (inserted by the superuser).
psql_as "$SUPER" "$DB" >/dev/null <<'SQL'
INSERT INTO sessions.session_index
  (org_id, workspace_id, harness, session_id, machine_id, user_id, title, created_at, last_activity_at,
   storage_provider, bucket, manifest_key, trace_id)
SELECT t.org, t.ws, 'claude', t.sid, 'fixture-machine', 'fixture-user', 'synthetic title ' || t.sid,
       '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', 'gcs', 'fixture-bucket', 'm/' || t.sid,
       '00000000-0000-4000-8000-000000000000'::uuid
  FROM (VALUES ('org_fixture_a', 'ws_fixture_a', 'fixture-a-1'), ('org_fixture_a', 'ws_fixture_a', 'fixture-a-2'),
               ('org_fixture_b', 'ws_fixture_b', 'fixture-b-1')) AS t(org, ws, sid);
SQL
echo "activated two-login baseline built: $INGEST and $READER LOGIN, $PRIVACY absent"

# --- baseline ---------------------------------------------------------------------
snapshot() { q "$SUPER" "$DB" -v role="$1" -f /fixture/snapshot.sql; }
# Exact role settings (read indirectly as EXPECTED_SETTINGS_<role>).
# shellcheck disable=SC2034
EXPECTED_SETTINGS_bulls96_session_ingest='[{"database":"*","config":["idle_in_transaction_session_timeout=10s","lock_timeout=2s","statement_timeout=5s"]}]'
# shellcheck disable=SC2034
EXPECTED_SETTINGS_bulls96_read_api='[{"database":"*","config":["default_transaction_read_only=on","statement_timeout=2s"]}]'
verifier_for() {
  case "$1" in
    "$INGEST") psql_as "$OWNER" "$DB" -f /sql/session_ingest_role_verify.sql ;;
    "$READER") psql_as "$OWNER" "$DB" -f /sql/session_read_api_role_verify.sql ;;
  esac
}
# The v_allowed list of the pinned session_ingest_verify.sql, sorted.
ingest_allowlist() {
  sed -n '/v_allowed text\[\] := ARRAY\[/,/\]::text\[\];/p' "$PIPELINE_SRC/supabase/bootstrap/session_ingest_verify.sql" \
    | grep -o "'sessions\.[^']*'" | tr -d "'" | LC_ALL=C sort
}
[[ "$(ingest_allowlist | wc -l | tr -d ' ')" -gt 50 ]] || die "could not read the ingest allowlist from the pinned verifier"
# Prints one line per layer; sets BASELINE_FAILED to the failing layers.
baseline_check() {
  local role="$1" snap expected_settings fails=()
  snap="$(snapshot "$role")" || { BASELINE_FAILED="snapshot-error"; echo "$role: snapshot query failed"; return 1; }
  [[ -n "$snap" ]] || { BASELINE_FAILED="missing-role"; echo "$role: role missing"; return 1; }
  # Invariants: LOGIN NOINHERIT, every privilege-bearing flag false, no edges,
  # no ownership, no grant option anywhere.
  if ! jq -e '.attributes == {"login":true,"inherit":false,"superuser":false,"createrole":false,"createdb":false,"replication":false,"bypassrls":false,"connlimit":-1,"valid_until":null}
      and .member_of == [] and .members == [] and (.owns | all(. == 0)) and .default_acl_entries == 0
      and .functions_execute_grantable == [] and ([.explicit_grants[] | select(.grantable)] == [])
      and ([.databases[].grantable[]] == []) and ([.relations[] | select(has("table_grantable") or has("columns_grantable"))] == [])' \
      <<<"$snap" >/dev/null; then fails+=(invariants); fi
  local var="EXPECTED_SETTINGS_$role"; expected_settings="${!var}"
  if ! jq -e --argjson want "$expected_settings" '.settings == $want' <<<"$snap" >/dev/null; then fails+=(exact-settings); fi
  if [[ "${WRITE_EXPECTED:-0}" == 1 ]]; then jq -S . <<<"$snap" >"$HERE/expected/$role.json"; fi
  if ! diff -u "$HERE/expected/$role.json" <(jq -S . <<<"$snap") >"$OUT_DIR/$role.snapshot.diff"; then fails+=(snapshot); fi
  # EXECUTE: only SECURITY DEFINER functions; for ingest exactly the pinned
  # verifier's allowlist (every entry exists at this pin, so none is filtered).
  if ! jq -e '[.functions_execute[] | select(.security_definer | not)] == []' <<<"$snap" >/dev/null; then fails+=(definer-execute); fi
  if [[ "$role" == "$INGEST" ]] && ! diff <(ingest_allowlist) <(jq -r '.functions_execute[].function' <<<"$snap" | LC_ALL=C sort) >/dev/null; then
    fails+=(definer-execute-allowlist)
  fi
  if ! verifier_for "$role" >"$OUT_DIR/$role.verifier.log" 2>&1; then fails+=(pinned-verifier); fi
  BASELINE_FAILED="${fails[*]:-}"
  echo "$role baseline layers failed: ${BASELINE_FAILED:-none}"
  [[ ${#fails[@]} == 0 ]] || { head -n 40 "$OUT_DIR/$role.snapshot.diff"; grep -m1 ERROR "$OUT_DIR/$role.verifier.log" || true; }
  [[ ${#fails[@]} == 0 ]]
}
# UPDATE_EXPECTED=1 rewrites expected/<role>.json here only, never during drift cases.
case_baseline() { WRITE_EXPECTED="${UPDATE_EXPECTED:-0}" baseline_check "$1"; }

# --- effective-access probes --------------------------------------------------
probe_ingest() {
  [[ "$(q "$INGEST" "$DB" -c 'select current_setting($$statement_timeout$$), current_setting($$lock_timeout$$), current_setting($$idle_in_transaction_session_timeout$$), current_setting($$transaction_read_only$$)')" == '5s|2s|10s|off' ]] \
    || { echo "ingest session settings differ"; return 1; }
  local cap; cap="$(q "$INGEST" "$DB" -c "select sessions.ingest_turn_capability('{}'::jsonb)->>'turnFence'")"
  [[ "$cap" == registered-v1 ]] || { echo "turn capability returned '$cap'"; return 1; }
  echo "turn capability: $cap"
  expect_sqlstate 42501 "$INGEST" "$DB" -c 'SELECT session_id FROM sessions.session_index LIMIT 1'
  expect_sqlstate 42501 "$INGEST" "$DB" -c "INSERT INTO sessions.session_index (org_id) VALUES ('x')"
}
reader_ids() { # org ws (empty = unset)
  q "$READER" "$DB" <<SQL
BEGIN;
$( [[ -n "$1" ]] && echo "SELECT set_config('bulls96_read.org_id', '$1', true), set_config('bulls96_read.workspace_id', '$2', true) \\g /dev/null" )
SELECT coalesce(string_agg(session_id, ',' ORDER BY session_id), '') FROM sessions.session_index;
COMMIT;
SQL
}
probe_reader() {
  [[ "$(q "$READER" "$DB" -c 'select current_setting($$statement_timeout$$), current_setting($$default_transaction_read_only$$), current_setting($$transaction_read_only$$)')" == '2s|on|on' ]] \
    || { echo "reader session settings differ"; return 1; }
  local a b none
  a="$(reader_ids org_fixture_a ws_fixture_a)"; b="$(reader_ids org_fixture_b ws_fixture_b)"; none="$(reader_ids '' '')"
  echo "tenant a sees [$a], tenant b sees [$b], unbound sees [$none]"
  [[ "$a" == 'fixture-a-1,fixture-a-2' && "$b" == 'fixture-b-1' && -z "$none" ]] || { echo "tenant RLS does not hold"; return 1; }
  [[ "$(reader_ids org_fixture_a ws_fixture_b)" == '' ]] || { echo "mixed tenant settings see rows"; return 1; }
  expect_sqlstate 42501 "$READER" "$DB" -c 'SELECT title FROM sessions.session_index LIMIT 1'
  expect_sqlstate 25006 "$READER" "$DB" -c "UPDATE sessions.session_index SET deleted_at = now()"
}

# --- refusal: rerun the full bootstrap on the activated baseline ---------------
case_rerun_bootstrap() {
  local before_i before_r out
  before_i="$(snapshot "$INGEST")"; before_r="$(snapshot "$READER")"
  out="$(expect_sqlstate 55000 "$ADMIN" "$DB" -f /sql/cloudsql_migration_roles.sql)" || { echo "$out"; return 1; }
  echo "$out"
  local p
  for p in "bulls96_session_ingest has LOGIN" "bulls96_session_ingest has role settings" \
           "bulls96_read_api has LOGIN" "bulls96_read_api has role settings"; do
    grep -qF "$p" <<<"$out" || { echo "refusal does not name: $p"; return 1; }
  done
  # Only the two activated logins are named (ignoring the message prefix).
  local others; others="$(sed 's/^.*nothing changed): //' <<<"$out" | tr ';' '\n' | grep -vE 'bulls96_(session_ingest|read_api) has (LOGIN|role settings)' | grep -c . || true)"
  [[ "$others" == 0 ]] || { echo "refusal names other problems"; return 1; }
  privacy_absent || { echo "$PRIVACY was created"; return 1; }
  [[ "$(q "$SUPER" postgres -c "select count(*) from pg_roles where rolname='bulls96_cloudsql_role_seed'")" == 0 ]] || { echo "trampoline left behind"; return 1; }
  [[ "$(snapshot "$INGEST")" == "$before_i" && "$(snapshot "$READER")" == "$before_r" ]] || { echo "a login changed"; return 1; }
  echo "refused 55000 before creating $PRIVACY; both logins unchanged"
}
case_privacy_script() {
  local out
  out="$(expect_sqlstate 42501 "$ADMIN" "$DB" -f /sql/legacy_export_privacy_roles.sql)" || { echo "$out"; return 1; }
  echo "$out"
  privacy_absent || { echo "$PRIVACY was created"; return 1; }
  echo "standalone privacy-role script refused for the non-superuser Cloud SQL administrator; $PRIVACY still absent"
}

# --- negative: drift must make the baseline FAIL --------------------------------
# inject/revert run as $3 (owner or superuser). The bootstrap rerun in between is
# the only "upgrade" available at this pin: it must refuse and preserve the drift,
# and the baseline must still fail afterwards.
case_drift() { # role runas inject revert required-layer [owner file re-applied after revert]
  local role="$1" runas="$2" inject="$3" revert="$4" need="$5" reapply="${6:-}"
  psql_as "$runas" "$DB" -c "$inject" >/dev/null
  if baseline_check "$role"; then echo "baseline accepted drift: $inject"; psql_as "$runas" "$DB" -c "$revert" >/dev/null; return 1; fi
  local first="$BASELINE_FAILED"
  grep -qw "$need" <<<"$first" || { echo "layer '$need' did not catch it (failed: $first)"; psql_as "$runas" "$DB" -c "$revert" >/dev/null; return 1; }
  expect_sqlstate 55000 "$ADMIN" "$DB" -f /sql/cloudsql_migration_roles.sql >/dev/null || { psql_as "$runas" "$DB" -c "$revert" >/dev/null; return 1; }
  if baseline_check "$role" >/dev/null; then echo "drift vanished after the rerun"; return 1; fi
  privacy_absent
  psql_as "$runas" "$DB" -c "$revert" >/dev/null
  if [[ -n "$reapply" ]]; then psql_as "$OWNER" "$DB" -f "$reapply" >/dev/null; fi
  baseline_check "$role" >/dev/null || { echo "baseline does not recover after revert"; return 1; }
  echo "drift refused by layers [$first], still refused after the bootstrap rerun; baseline restored"
}

# --- positive upgrade (pending at this pin) -------------------------------------
case_positive_upgrade() {
  local runas file
  while read -r runas file; do
    [[ -z "$runas" || "$runas" == \#* ]] && continue
    case "$runas" in admin) runas="$ADMIN" ;; owner) runas="$OWNER" ;; *) echo "bad runas $runas"; return 1 ;; esac
    docker cp "$PIPELINE_SRC/$file" "$PG_CONTAINER:/fixture/upgrade-step.sql" >/dev/null
    psql_as "$runas" "$DB" -f /fixture/upgrade-step.sql
  done <"$UPGRADE_SEQUENCE"
  [[ "$(q "$SUPER" postgres <<SQL
select not rolcanlogin and not rolinherit and not rolsuper and not rolcreaterole and not rolcreatedb
   and not rolreplication and not rolbypassrls
   and not exists (select 1 from pg_db_role_setting s where s.setrole = r.oid)
   and not exists (select 1 from pg_auth_members m where m.member = r.oid or m.roleid = r.oid)
  from pg_roles r where rolname = '$PRIVACY'
SQL
)" == t ]] || { echo "$PRIVACY missing or not NOLOGIN NOINHERIT and bare"; return 1; }
  baseline_check "$INGEST"; baseline_check "$READER"; probe_ingest; probe_reader
}

# Without an upgrade sequence the privacy role must still be absent; after a
# supported sequence it must still exist (case_positive_upgrade checked its shape).
case_final() {
  baseline_check "$INGEST"; baseline_check "$READER"; probe_ingest; probe_reader
  if [[ -n "${UPGRADE_SEQUENCE:-}" ]]; then
    if privacy_absent; then echo "$PRIVACY is absent after the upgrade"; return 1; fi
  else
    privacy_absent || { echo "$PRIVACY appeared"; return 1; }
  fi
}

# --- run ------------------------------------------------------------------------
log "cases"
run_case "baseline: $INGEST (attributes, exact settings, memberships, effective privileges, definer EXECUTE allowlist, pinned verifier)" case_baseline "$INGEST"
run_case "baseline: $READER (attributes, exact settings, memberships, column grants, RLS policy, pinned verifier)" case_baseline "$READER"
run_case "probe: $INGEST turn capability returns registered-v1; SELECT session_index.session_id is 42501" probe_ingest
run_case "probe: $READER sees only its synthetic tenant's session_id; SELECT title is 42501; read-only" probe_reader
run_case "refusal (a): full bootstrap rerun on the activated baseline raises 55000 before creating $PRIVACY" case_rerun_bootstrap
run_case "refusal: pinned legacy_export_privacy_roles.sql as the non-superuser Cloud SQL administrator is refused (42501)" case_privacy_script
run_case "negative (b): whole-table SELECT on sessions.session_index granted to $READER fails the baseline" \
  case_drift "$READER" "$OWNER" "GRANT SELECT ON sessions.session_index TO $READER" "REVOKE SELECT ON sessions.session_index FROM $READER" snapshot /fixture/session_read_api_role.sql
run_case "negative (c): $INGEST with CREATEROLE fails the baseline, preserved through the rerun" \
  case_drift "$INGEST" "$SUPER" "ALTER ROLE $INGEST CREATEROLE" "ALTER ROLE $INGEST NOCREATEROLE" invariants
run_case "negative (c): $READER with CREATEROLE fails the baseline, preserved through the rerun" \
  case_drift "$READER" "$SUPER" "ALTER ROLE $READER CREATEROLE" "ALTER ROLE $READER NOCREATEROLE" invariants
run_case "negative (c): $INGEST as a member of cloudsqlsuperuser fails the baseline, preserved through the rerun" \
  case_drift "$INGEST" "$SUPER" "GRANT cloudsqlsuperuser TO $INGEST" "REVOKE cloudsqlsuperuser FROM $INGEST" invariants
run_case "negative (c): $READER as a member of cloudsqlsuperuser fails the baseline, preserved through the rerun" \
  case_drift "$READER" "$SUPER" "GRANT cloudsqlsuperuser TO $READER" "REVOKE cloudsqlsuperuser FROM $READER" invariants
run_case "negative: an extra per-database setting on $READER fails the baseline (exact, not containment)" \
  case_drift "$READER" "$SUPER" "ALTER ROLE $READER IN DATABASE $DB SET work_mem = '64MB'" "ALTER ROLE $READER IN DATABASE $DB RESET work_mem" exact-settings
run_case "negative: an extra role-wide setting on $INGEST fails the baseline (exact)" \
  case_drift "$INGEST" "$SUPER" "ALTER ROLE $INGEST SET search_path = public" "ALTER ROLE $INGEST RESET search_path" exact-settings
run_case "negative: EXECUTE on a definer function outside the pinned allowlist (sessions.digest_narrative_read) fails the $INGEST baseline" \
  case_drift "$INGEST" "$OWNER" "GRANT EXECUTE ON FUNCTION sessions.digest_narrative_read(text,date,text,text) TO $INGEST" \
  "REVOKE EXECUTE ON FUNCTION sessions.digest_narrative_read(text,date,text,text) FROM $INGEST" definer-execute-allowlist
run_case "negative: a PUBLIC-derived SELECT (sessions.turn_writers TO PUBLIC) fails the $INGEST baseline" \
  case_drift "$INGEST" "$OWNER" "GRANT SELECT ON sessions.turn_writers TO PUBLIC" "REVOKE SELECT ON sessions.turn_writers FROM PUBLIC" snapshot
POSITIVE="positive upgrade: supported Pipeline sequence creates $PRIVACY NOLOGIN NOINHERIT (no flags, settings or memberships); both logins keep baseline and probes"
if [[ -n "${UPGRADE_SEQUENCE:-}" ]]; then
  run_case "$POSITIVE" case_positive_upgrade
else
  record "$POSITIVE" pending "$PENDING_REASON"
fi
run_case "final: both baselines and probes still hold after every case; $PRIVACY $( [[ -n "${UPGRADE_SEQUENCE:-}" ]] && echo present || echo 'still absent' )" case_final

# --- no password material in any artifact or server log ------------------------
docker logs "$PG_CONTAINER" >"$SECRETS/server.log" 2>&1 || true
for f in "$SECRETS"/*; do
  case "$f" in *.sql|*.log) continue ;; esac
  if grep -rqF -- "$(<"$f")" "$OUT_DIR" "$SECRETS/server.log"; then die "a generated password appears in an artifact or the server log"; fi
done
rm -f "$SECRETS/server.log"
echo "no generated password appears in $OUT_DIR or the server log"

# --- summary ------------------------------------------------------------------
pin_commit="$(sed -n 's/^commit=//p' "$HERE/pipeline.pin")"
jq -s --arg commit "$pin_commit" --arg server "$(q "$SUPER" postgres -c 'show server_version')" \
  '{pipeline_commit:$commit, server_version:$server, cases:., passed:(map(select(.status=="pass"))|length),
    failed:(map(select(.status=="fail"))|length), pending:(map(select(.status=="pending"))|length),
    observations:(map(select(.status=="observation"))|length)}' "$RESULTS" >"$OUT_DIR/results.json"
jq -r '"\(.passed) passed, \(.failed) failed, \(.pending) pending, \(.observations) observations (PostgreSQL \(.server_version), Pipeline \(.pipeline_commit))"' "$OUT_DIR/results.json"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "### HoopDb Cloud SQL two-login upgrade fixture"
    echo
    echo "| Status | Case | Detail |"; echo "|---|---|---|"
    jq -r '.cases[] | "| \(.status) | \(.name) | \(if .status == "pass" then "" else (.detail | gsub("\\|"; "/") | .[0:300]) end) |"' "$OUT_DIR/results.json"
    echo
    jq -r '"\(.passed) passed, \(.failed) failed, \(.pending) pending (PostgreSQL \(.server_version), Pipeline \(.pipeline_commit))"' "$OUT_DIR/results.json"
  } >>"$GITHUB_STEP_SUMMARY"
fi
failed="$(jq .failed "$OUT_DIR/results.json")"
pending="$(jq .pending "$OUT_DIR/results.json")"
[[ "$failed" == 0 ]] || exit 1
# The pending case is explicit and counted; it can never turn into a silent pass.
if [[ -z "${UPGRADE_SEQUENCE:-}" ]]; then [[ "$pending" == 1 ]] || exit 1; fi
