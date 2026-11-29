#!/usr/bin/env bash
# Effective-privilege test against a disposable PostgreSQL (docker postgres:16). The fixture mirrors the pipeline's
# real columns and RLS (relayhistory-pipeline supabase/migrations: sessions_index, ingest_s3_proof_seed,
# buffered_upload_receipts) and applies this root as a NON-superuser principal with BYPASSRLS, stats visibility and
# SELECT on the tables, like the hosted one must have (README prerequisites). It then proves, as the login, what
# the functions return and that nothing else is reachable, and that a function refuses (instead of returning 0)
# when its owner loses RLS bypass. Usage: tests/effective_acl.sh [terraform|tofu]
set -euo pipefail
TF=${1:-terraform}
HERE=$(cd "$(dirname "$0")/.." && pwd)
command -v docker >/dev/null || { echo "effective_acl: docker not available, skipped"; exit 0; }
NAME=sessions-ro-acl-$$
PORT=$((20000 + RANDOM % 20000))
W=$(mktemp -d); trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$W"' EXIT
docker run -d --rm --name "$NAME" -e POSTGRES_PASSWORD=admin-test -p "127.0.0.1:$PORT:5432" postgres:16 >/dev/null
for _ in $(seq 60); do docker exec "$NAME" pg_isready -U postgres >/dev/null 2>&1 && break; sleep 1; done
sleep 2
su() { docker exec -i "$NAME" psql -v ON_ERROR_STOP=1 -qAt -U postgres -d "${2:-sessions_test}" -c "$1"; }
for db in sessions_test other_db; do docker exec -i "$NAME" psql -v ON_ERROR_STOP=1 -q -U postgres -c "CREATE DATABASE $db"; done
su "
CREATE ROLE app_owner NOLOGIN;
-- The applying principal: not a superuser; BYPASSRLS, stats visibility, CREATEROLE, CREATE on the database.
CREATE ROLE applier LOGIN PASSWORD 'applier-test' CREATEROLE BYPASSRLS IN ROLE pg_read_all_stats;
GRANT CREATE ON DATABASE sessions_test TO applier;
-- Prerequisite 3a: the function owner's creator-wide default revoke (covers replacements and partial applies).
ALTER DEFAULT PRIVILEGES FOR ROLE applier REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
CREATE SCHEMA sessions AUTHORIZATION app_owner;
SET ROLE app_owner;
CREATE TABLE sessions.__96bulls_migrations (name text PRIMARY KEY, sha256 text NOT NULL, applied_at timestamptz DEFAULT now());
CREATE TABLE sessions.session_index (org_id text NOT NULL, workspace_id text NOT NULL, session_id text NOT NULL, user_id text NOT NULL, title text, created_at timestamptz NOT NULL, indexed_at timestamptz DEFAULT now());
CREATE TABLE sessions.ingest_buffer_admission (org_id text PRIMARY KEY, privacy_baseline_sha256 text, retention_contract_sha256 text, schema_generation text, valid_until timestamptz NOT NULL);
CREATE TABLE sessions.ingest_seed_source_epochs (org_id text NOT NULL, workspace_id text NOT NULL, source text NOT NULL, session_id text NOT NULL, epoch bigint NOT NULL);
CREATE TABLE sessions.ingest_batches (org_id text NOT NULL, workspace_id text NOT NULL, batch_id text NOT NULL);
CREATE TABLE sessions.upload_resets (org_id text NOT NULL, reason text);
ALTER TABLE sessions.session_index ENABLE ROW LEVEL SECURITY;
ALTER TABLE sessions.ingest_buffer_admission ENABLE ROW LEVEL SECURITY;
ALTER TABLE sessions.ingest_seed_source_epochs ENABLE ROW LEVEL SECURITY;
ALTER TABLE sessions.ingest_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE sessions.upload_resets ENABLE ROW LEVEL SECURITY;
INSERT INTO sessions.__96bulls_migrations(name, sha256) VALUES ('0001_init', 'aa'), ('0002_next', 'bb');
-- o1 admitted; o2 unadmitted, seed-only; o3 unadmitted, in a gate table; o4 unadmitted, nowhere else.
INSERT INTO sessions.session_index VALUES ('o1','w1','s1','u1','t',now(),now()), ('o2','w2','s2','u2','t',now() - interval '2 days',now()), ('o3','w3','s3','u3','t',now(),NULL), ('o4','w4','s4','u4','t',now(),now());
INSERT INTO sessions.ingest_buffer_admission VALUES ('o1','x','y','z',now());
INSERT INTO sessions.ingest_seed_source_epochs VALUES ('o2','w2','claude','s2',1);
INSERT INTO sessions.ingest_batches VALUES ('o3','w3','b1');
CREATE FUNCTION sessions.owner_capability() RETURNS text LANGUAGE sql SECURITY DEFINER AS \$\$ SELECT 'x' \$\$;
GRANT USAGE ON SCHEMA sessions TO applier;
GRANT SELECT ON ALL TABLES IN SCHEMA sessions TO applier;
RESET ROLE;
-- Prerequisites (README): no PUBLIC TEMP, no PUBLIC CREATE on public, no PUBLIC EXECUTE on app routines (existing,
-- and future via the creator-wide default revoke).
REVOKE TEMPORARY ON DATABASE sessions_test FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA sessions FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
SET ROLE app_owner;
CREATE FUNCTION sessions.created_after_default() RETURNS text LANGUAGE sql SECURITY DEFINER AS \$\$ SELECT 'y' \$\$;
RESET ROLE;
"
cp -R "$HERE"/*.tf "$W"/
printf 'terraform {\n  backend "local" {}\n}\n' > "$W/backend_override.tf"
cat > "$W/test.tfvars" <<V
database      = "sessions_test"
org_id_tables = ["ingest_batches", "upload_resets"]
V
export PGHOST=127.0.0.1 PGPORT=$PORT PGUSER=applier PGPASSWORD=applier-test PGDATABASE=sessions_test PGSSLMODE=disable
export TF_VAR_password_wo=ro-test-password
(cd "$W" && "$TF" init -input=false -no-color >/dev/null && "$TF" apply -input=false -auto-approve -no-color -var-file=test.tfvars >/dev/null)

ro() { docker exec -i -e PGPASSWORD=ro-test-password "$NAME" psql -h 127.0.0.1 -qAt -F'|' -v VERBOSITY=verbose -U sessions_readonly -d sessions_test -c "$1" 2>&1; }
fail=0
eq()   { local out; out=$(ro "$1"); if [ "$out" = "$2" ]; then echo "ok   $1 = $2"; else echo "FAIL $1: want [$2] got [$out]"; fail=1; fi; }
deny() { local out; out=$(ro "$1" || true); if grep -q "ERROR:  42501" <<<"$out"; then echo "ok   denied 42501: $1"; else echo "FAIL expected 42501: $1 -> $out"; fail=1; fi; }
O=sessions_readonly_ops
eq "SELECT * FROM $O.migration_ledger()" $'0001_init|aa\n0002_next|bb'
eq "SELECT * FROM $O.buffer_admission_summary()" "1|1"
eq "SELECT * FROM $O.admission_gap_summary()" "4|3|1|1"
eq "SELECT * FROM $O.admission_gap_by_table() ORDER BY 1" $'ingest_batches|1\ningest_seed_source_epochs|1\nupload_resets|0'
eq "SELECT * FROM $O.orgs_admitted(ARRAY['o1','o2','o9'])" "3|1"
eq "SELECT created FROM $O.session_index_recent(now() - interval '1 day')" "3"
eq "SELECT distinct_orgs, distinct_workspaces FROM $O.session_index_summary()" "4|4"
o=$(ro "SELECT * FROM $O.orgs_admitted(ARRAY(SELECT 'x' || g FROM generate_series(1, 501) AS g))" || true)
grep -q "22023" <<<"$o" && echo "ok   orgs_admitted refuses more than 500 ids" || { echo "FAIL 500 cap: $o"; fail=1; }
# Nothing else: no table, schema or app-routine access.
deny "SELECT count(*) FROM sessions.session_index"
deny "SELECT org_id FROM sessions.ingest_buffer_admission"
deny "SELECT * FROM sessions.__96bulls_migrations"
deny "INSERT INTO sessions.session_index (org_id) VALUES ('x')"
deny "CREATE TEMP TABLE t (x int)"
deny "CREATE TABLE public.t (x int)"
deny "CREATE TABLE $O.t (x int)"
deny "SELECT sessions.owner_capability()"
deny "SELECT sessions.created_after_default()"
deny "SELECT $O._assert_owner_reads(ARRAY['sessions.session_index'::regclass])"
# Activity: no memberships, others' SQL text hidden, this database only.
eq "SELECT count(*) FROM pg_auth_members a JOIN pg_roles u ON u.oid = a.member WHERE u.rolname = current_user" "0"
docker exec -d -e PGPASSWORD=admin-test "$NAME" psql -h 127.0.0.1 -U postgres -d sessions_test -c "BEGIN; SELECT txid_current(); SELECT pg_sleep(25);"
docker exec -d -e PGPASSWORD=admin-test "$NAME" psql -h 127.0.0.1 -U postgres -d other_db -c "SELECT pg_sleep(25)"
sleep 2
eq "SELECT count(*) FROM pg_stat_activity WHERE usename = 'postgres' AND query LIKE '%pg_sleep%'" "0"
# Two active postgres sessions exist (this database and other_db); only this database's is returned.
eq "SELECT count(*) FROM $O.session_activity() WHERE usename = 'postgres' AND state = 'active' AND xact_start IS NOT NULL AND backend_xmin IS NOT NULL" "1"
# PUBLIC EXECUTE is revoked: an outsider with schema USAGE is still refused the function itself.
su "CREATE ROLE other_login LOGIN PASSWORD 'other'; GRANT USAGE ON SCHEMA $O TO other_login"
o=$(docker exec -i -e PGPASSWORD=other "$NAME" psql -h 127.0.0.1 -qAt -v VERBOSITY=verbose -U other_login -d sessions_test -c "SELECT * FROM $O.buffer_admission_summary()" 2>&1 || true)
grep -q "ERROR:  42501" <<<"$o" && echo "ok   denied 42501 to an outsider with schema USAGE" || { echo "FAIL outsider: $o"; fail=1; }
# Every check function pins search_path in its body and runs as definer; none is callable by PUBLIC.
eq "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = '$O' AND (NOT p.prosecdef OR position('set_config(''search_path'', ''pg_catalog, pg_temp'', true)' IN p.prosrc) = 0)" "0"
eq "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = '$O' AND has_function_privilege('public', p.oid, 'EXECUTE')" "0"
# Prerequisite 3a in effect: a function the owner creates later in ops is not PUBLIC-executable at birth.
docker exec -i -e PGPASSWORD=applier-test "$NAME" psql -h 127.0.0.1 -qAt -U applier -d sessions_test -c "CREATE FUNCTION $O.later() RETURNS int LANGUAGE sql AS 'SELECT 1'" >/dev/null
eq "SELECT has_function_privilege('public', '$O.later()', 'EXECUTE')" "f"
# The newly created app routine is denied by its own ACL too (not only by missing schema USAGE).
a=$(su "SELECT has_function_privilege('sessions_readonly', 'sessions.created_after_default()', 'EXECUTE')")
[ "$a" = f ] && echo "ok   the new app routine's own ACL denies the role" || { echo "FAIL app routine ACL: $a"; fail=1; }
# The pin never leaks: the caller's search_path is the same after a call, inside one transaction.
eq "BEGIN; SET LOCAL search_path = public; SELECT FROM $O.buffer_admission_summary(); SHOW search_path; COMMIT" "public"
eq "SHOW statement_timeout" "30s"
eq "SHOW idle_in_transaction_session_timeout" "1min"
# Fail loudly: without RLS bypass the owner would see zero rows; the function must refuse, not report "clear".
su "ALTER ROLE applier NOBYPASSRLS"
o=$(ro "SELECT * FROM $O.buffer_admission_summary()" || true)
grep -q "row-level security" <<<"$o" && echo "ok   refuses when the owner cannot see past RLS" || { echo "FAIL fail-loud: $o"; fail=1; }
[ $fail = 0 ] && echo "effective_acl: all checks passed ($TF)" || { echo "effective_acl: FAILED ($TF)"; exit 1; }
