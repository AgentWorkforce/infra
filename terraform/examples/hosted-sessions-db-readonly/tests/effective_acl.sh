#!/usr/bin/env bash
# Effective-privilege test against a disposable PostgreSQL (docker postgres:16): applies this root, then proves what
# the login can and cannot do, including PUBLIC defaults and an application SECURITY DEFINER routine. It sets up the
# documented prerequisites (README "Prerequisites") the way the hosted database must have them; it does not change
# anything cluster-wide beyond its own throwaway container. Usage: tests/effective_acl.sh [terraform|tofu]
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
admin() { docker exec -i "$NAME" psql -v ON_ERROR_STOP=1 -qAt -U postgres -d "${2:-sessions_test}" -c "$1"; }
docker exec -i "$NAME" psql -v ON_ERROR_STOP=1 -q -U postgres -c "CREATE DATABASE sessions_test"
admin "
CREATE ROLE app_owner NOLOGIN;
CREATE SCHEMA sessions AUTHORIZATION app_owner;
SET ROLE app_owner;
CREATE TABLE sessions.__96bulls_migrations (name text, sha256 text, applied_by text);
CREATE TABLE sessions.session_index (org_id text, created_at timestamptz, indexed_at timestamptz, title text);
CREATE TABLE sessions.ingest_buffer_admission (org_id text, count int, payload text);
CREATE TABLE sessions.ingest_seed_source_epochs (org_id text, token text);
CREATE TABLE sessions.ingest_uploads (org_id text, body text);
CREATE TABLE sessions.not_granted (secret text);
INSERT INTO sessions.session_index VALUES ('o1', now(), now(), 'private title'), ('o2', now(), null, 'x');
CREATE FUNCTION sessions.owner_capability() RETURNS text LANGUAGE sql SECURITY DEFINER AS \$\$ SELECT secret FROM sessions.not_granted LIMIT 1 \$\$;
RESET ROLE;
-- Prerequisites (README): no PUBLIC TEMP on the database, no PUBLIC CREATE on public, no PUBLIC EXECUTE on
-- application routines in sessions (existing and future).
REVOKE TEMPORARY ON DATABASE sessions_test FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA sessions FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner IN SCHEMA sessions REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
"
cp -R "$HERE"/*.tf "$W"/
printf 'terraform {\n  backend "local" {}\n}\n' > "$W/backend_override.tf"
cat > "$W/test.tfvars" <<V
database      = "sessions_test"
org_id_tables = ["ingest_uploads"]
V
export PGHOST=127.0.0.1 PGPORT=$PORT PGUSER=postgres PGPASSWORD=admin-test PGSSLMODE=disable
export TF_VAR_password_wo=ro-test-password
(cd "$W" && "$TF" init -input=false -no-color >/dev/null && "$TF" apply -input=false -auto-approve -no-color -var-file=test.tfvars >/dev/null)

ro() { docker exec -i -e PGPASSWORD=ro-test-password "$NAME" psql -h 127.0.0.1 -qAt -U sessions_readonly -d sessions_test -c "$1" 2>&1; }
fail=0
allow() { local out; if out=$(ro "$1") && ! grep -q ERROR <<<"$out"; then echo "ok   allowed: $1"; else echo "FAIL expected allowed: $1 -> $out"; fail=1; fi; }
deny()  { local out; out=$(ro "$1" || true); if grep -q -E "permission denied|must be owner|ERROR" <<<"$out"; then echo "ok   denied:  $1"; else echo "FAIL expected denied: $1 -> $out"; fail=1; fi; }

allow "SELECT name, sha256 FROM sessions.__96bulls_migrations"
allow "SELECT org_id, count(*) FROM sessions.session_index GROUP BY org_id"
allow "SELECT count(*) FROM sessions.session_index WHERE indexed_at IS NULL"
allow "SELECT org_id, count FROM sessions.ingest_buffer_admission"
allow "SELECT 1 FROM sessions.ingest_uploads WHERE org_id = 'o1'"
allow "SELECT org_id FROM sessions.ingest_seed_source_epochs"
allow "SELECT count(*) FROM pg_locks"
allow "SELECT relname, n_live_tup FROM pg_stat_user_tables"
allow "SELECT to_regclass('sessions.org_s3_cutover')"
deny  "SELECT title FROM sessions.session_index"
deny  "SELECT * FROM sessions.session_index"
deny  "SELECT applied_by FROM sessions.__96bulls_migrations"
deny  "SELECT payload FROM sessions.ingest_buffer_admission"
deny  "SELECT body FROM sessions.ingest_uploads"
deny  "SELECT token FROM sessions.ingest_seed_source_epochs"
deny  "SELECT * FROM sessions.not_granted"
deny  "INSERT INTO sessions.session_index (org_id) VALUES ('x')"
deny  "UPDATE sessions.session_index SET org_id = 'x'"
deny  "DELETE FROM sessions.session_index"
deny  "CREATE TEMP TABLE t (x int)"
deny  "CREATE TABLE sessions.t (x int)"
deny  "CREATE TABLE public.t (x int)"
deny  "SELECT sessions.owner_capability()"
# No memberships; other roles' SQL text stays hidden, yet the activity function shows their state and xmin.
m=$(ro "SELECT count(*) FROM pg_auth_members a JOIN pg_roles u ON u.oid = a.member WHERE u.rolname = current_user")
[ "$m" = 0 ] && echo "ok   no role memberships" || { echo "FAIL memberships: $m"; fail=1; }
docker exec -d -e PGPASSWORD=admin-test "$NAME" psql -h 127.0.0.1 -U postgres -d sessions_test -c "BEGIN; SELECT txid_current(); SELECT pg_sleep(20);"
sleep 2
v=$(ro "SELECT count(*) FROM pg_stat_activity WHERE usename = 'postgres' AND query LIKE '%pg_sleep%'")
[ "$v" = 0 ] && echo "ok   other roles' SQL text is hidden" || { echo "FAIL SQL text visible: $v"; fail=1; }
v=$(ro "SELECT count(*) FROM sessions_readonly_ops.session_activity() WHERE usename = 'postgres' AND state = 'active' AND xact_start IS NOT NULL AND backend_xmin IS NOT NULL")
[ "$v" -ge 1 ] 2>/dev/null && echo "ok   session_activity() shows other roles' state, xact_start and xmin" || { echo "FAIL session_activity: $v"; fail=1; }
admin "CREATE ROLE other_login LOGIN PASSWORD 'other'"
o=$(docker exec -i -e PGPASSWORD=other "$NAME" psql -h 127.0.0.1 -qAt -U other_login -d sessions_test -c "SELECT count(*) FROM sessions_readonly_ops.session_activity()" 2>&1 || true)
grep -q "permission denied" <<<"$o" && echo "ok   denied to other roles (PUBLIC EXECUTE revoked)" || { echo "FAIL other role: $o"; fail=1; }
i=$(ro "SHOW idle_in_transaction_session_timeout"); [ "$i" = 1min ] && echo "ok   idle_in_transaction_session_timeout $i" || { echo "FAIL idle timeout: $i"; fail=1; }
s=$(ro "SHOW statement_timeout"); [ "$s" = 30s ] && echo "ok   statement_timeout default $s" || { echo "FAIL statement_timeout: $s"; fail=1; }
# Negative control: with PostgreSQL's PUBLIC defaults back (the prerequisites unmet), the same role gains TEMP and
# the owner's routine. This is why the README makes them a prerequisite, verified before apply.
admin "GRANT TEMPORARY ON DATABASE sessions_test TO PUBLIC; GRANT EXECUTE ON FUNCTION sessions.owner_capability() TO PUBLIC"
allow "CREATE TEMP TABLE t (x int)"
allow "SELECT sessions.owner_capability()"
[ $fail = 0 ] && echo "effective_acl: all checks passed ($TF)" || { echo "effective_acl: FAILED ($TF)"; exit 1; }
