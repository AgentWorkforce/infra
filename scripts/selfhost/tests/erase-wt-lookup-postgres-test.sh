#!/usr/bin/env bash
# The recipe's psql Jobs, as 08-session-erase.sh and lib.sh render them, against a
# real catalog. Most of it is the worker-transition Job: it
# must find the pipeline's function (declared with named parameters) by its
# argument types, and report it missing when it is absent or only a different
# signature exists. Owned disposable PostgreSQL fixture; no published ports.
set -euo pipefail
TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/postgres-image-fallback.sh"
S08="$TEST_DIR/../recipes/eks-rds-okta/08-session-erase.sh"
FIXTURE="erase-wt-lookup-test-$$"
CONTAINER=""
WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; if [[ -n "$CONTAINER" ]]; then docker rm -fv "$CONTAINER" >/dev/null; fi; }
trap cleanup EXIT
DEFAULT_PG_IMAGES="postgres:16@sha256:07abc3f43c9395b0bdbbab36bc25ddb0e8d83cd4fcafb5fb7d6abe14ff156dd8
  postgres:17@sha256:ff87138949ad9a46f32ff23bd6852b52ce024a13dffe9b4087be98292cdd3b4f
  postgres:18@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328"

# The rendered scripts and Jobs (rendered-job.sh), and 08's own WT_* inputs.
# shellcheck source=scripts/selfhost/recipes/eks-rds-okta/tests/rendered-job.sh
source "$TEST_DIR/../recipes/eks-rds-okta/tests/rendered-job.sh"
eval "$(grep -E '^WT_(FUNCTION|FUNCTION_ARGS|MODE_TABLE|MODE_SELECTED)=' "$S08")"

# The pod: the script as a file, and the Job's own env. Every Secret key is the fixture's URL, and the
# fixture has no TLS. Both streams are the pod's log, as kubectl logs shows it; stderr is kept too.
cat > "$WORK/pod.sh" <<'POD'
#!/usr/bin/env bash
set -euo pipefail
docker exec -i "$CONTAINER" sh -c 'cat > /tmp/job.sh' < "$1"
args=()
while IFS= read -r e; do args+=(-e "$e"); done < <(jq -r '.spec.template.spec.containers[0].env[]
  | if .valueFrom then "\(.name)=postgresql://postgres@127.0.0.1/postgres" elif .name == "PGSSLROOTCERT" then empty
    elif .name == "PGSSLMODE" then "PGSSLMODE=disable" else "\(.name)=\(.value)" end' "$2")
docker exec "${args[@]}" "$CONTAINER" bash /tmp/job.sh 2> "$WORK/stderr" || echo "exit $?" >> "$WORK/stderr"
cat "$WORK/stderr"
POD
chmod +x "$WORK/pod.sh"; export WORK CONTAINER
sql() { docker exec -i "$CONTAINER" psql -X -q -v ON_ERROR_STOP=1 -U postgres -d postgres -c "$1" >/dev/null; }
want() { # label, Job, expected lines (all of the output, "|" between them)
  local out; rm -f "$WORK/stderr"
  out="$(rendered_job "$2" "$WORK/job" "$WORK/pod.sh" 2>&1 | tr '\n' '|')" || { echo "FAIL $1: the Job could not be rendered or run: $out" >&2; exit 1; }
  [[ -e "$WORK/stderr" && ! -s "$WORK/stderr" ]] || { echo "FAIL $1: the Job script failed or wrote to stderr: $(cat "$WORK/stderr" 2>&1)" >&2; exit 1; }
  [[ "$out" == "$3|" ]] || { echo "FAIL $1: expected '$3|', got: '$out'" >&2; exit 1; }
  echo "ok - $1"
}

run_fixture() {
  CONTAINER="$(docker run -d --name "$FIXTURE" -e POSTGRES_HOST_AUTH_METHOD=trust "$1")"
  for attempt in {1..30}; do
    if docker exec "$CONTAINER" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1; then break; fi
    [[ "$attempt" != 30 ]] || { echo "fixture did not become ready" >&2; exit 1; }
    sleep 1
  done
  want "$1: erase database check on an empty database" erase-db "DIGEST_ROLE absent|BRIEF_LIVE absent|NARRATIVES absent|COLLISIONS absent|DONE"
  want "$1: ownership check on an empty database" db-ownership "DB relaycontrol master_owned=0 rows=none|DB relaycast master_owned=0 rows=none|DB hoopdb master_owned=0 rows=none"
  sql "CREATE SCHEMA sessions"
  want "$1: no function installed reads as missing" wt-read "FUNC missing|DONE"
  sql "CREATE FUNCTION sessions.$WT_FUNCTION(p_attested boolean, p_attestation_sha256 text) RETURNS jsonb LANGUAGE sql AS 'SELECT ''{}''::jsonb'"
  want "$1: only another signature installed reads as missing" wt-read "FUNC missing|DONE"
  # As the pipeline declares it (20261208030000): named parameters.
  sql "CREATE FUNCTION sessions.$WT_FUNCTION(p_attested boolean, p_attestation_sha256 text, p_eraser_role_arn_sha256 text) RETURNS jsonb LANGUAGE sql AS 'SELECT ''{}''::jsonb'"
  want "$1: the installed function with named parameters is found by its types, and no mode table reads as unknown" wt-read "FUNC sessions|MODE unknown|DONE"
  sql "CREATE TABLE $WT_MODE_TABLE (singleton boolean PRIMARY KEY DEFAULT true, mode text NOT NULL); INSERT INTO $WT_MODE_TABLE(mode) VALUES ('preexisting')"
  want "$1: preexisting mode reads as none" wt-read "FUNC sessions|MODE none|DONE"
  want "$1: the select step calls the function and reports its answer" wt-select "FUNC sessions|SELECTED {} |DONE"
  sql "UPDATE $WT_MODE_TABLE SET mode = '$WT_MODE_SELECTED'"
  want "$1: the selected mode reads as selected" wt-read "FUNC sessions|MODE selected|DONE"
  sql "CREATE SCHEMA other; CREATE FUNCTION other.$WT_FUNCTION(boolean, text, text) RETURNS jsonb LANGUAGE sql AS 'SELECT ''{}''::jsonb'"
  want "$1: the function in two schemas is an error, not missing" wt-read "ERROR $WT_FUNCTION is in more than one schema|DONE"
  sql "CREATE ROLE bulls96_digest_narrative LOGIN; CREATE TABLE sessions.session_brief_document_control (live boolean); INSERT INTO sessions.session_brief_document_control VALUES (true); CREATE TABLE sessions.daily_digest_narratives (id int)"
  want "$1: erase database check counts what it finds" erase-db "DIGEST_ROLE login|BRIEF_LIVE 1|NARRATIVES 0|COLLISIONS absent|DONE"
  sql "CREATE TABLE sessions.session_index (id int)"
  want "$1: a failed query is an error with its SQLSTATE" erase-db "DIGEST_ROLE login|BRIEF_LIVE 1|NARRATIVES 0|ERROR database error (its text is not shown; see the PostgreSQL log), SQLSTATE 42703|DONE"
  docker rm -fv "$CONTAINER" >/dev/null; CONTAINER=""
}
for image in ${PG_IMAGES:-$DEFAULT_PG_IMAGES}; do run_fixture "$image"; done
