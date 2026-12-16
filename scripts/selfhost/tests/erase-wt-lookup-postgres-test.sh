#!/usr/bin/env bash
# 08-session-erase.sh's worker-transition Job script against a real catalog: it
# must find the pipeline's function (declared with named parameters) by its
# argument types, and report it missing when it is absent or only a different
# signature exists. Owned disposable PostgreSQL fixture; no published ports.
set -euo pipefail
TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/postgres-image-fallback.sh"
S08="$TEST_DIR/../recipes/eks-rds-okta/08-session-erase.sh"
FIXTURE="erase-wt-lookup-test-$$"
CONTAINER=""
cleanup() { if [[ -n "$CONTAINER" ]]; then docker rm -fv "$CONTAINER" >/dev/null; fi; }
trap cleanup EXIT
DEFAULT_PG_IMAGES="postgres:16@sha256:07abc3f43c9395b0bdbbab36bc25ddb0e8d83cd4fcafb5fb7d6abe14ff156dd8
  postgres:17@sha256:ff87138949ad9a46f32ff23bd6852b52ce024a13dffe9b4087be98292cdd3b4f
  postgres:18@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328"

# The Job script exactly as 08 ships it, and 08's own WT_* inputs.
JOB="$(awk '/^  cat > "\$script" <<'"'"'SH'"'"'$/ {on=1; next} on && /^SH$/ {exit} on' "$S08")"
grep -q 'oidvectortypes' <<<"$JOB" || { echo "could not extract the worker-transition Job script from 08" >&2; exit 1; }
eval "$(grep -E '^WT_(FUNCTION|FUNCTION_ARGS|MODE_TABLE|MODE_SELECTED)=' "$S08")"

run_job() { # read step only: it never selects
  docker exec -i -e OWNER_URL="postgresql://postgres@127.0.0.1/postgres" -e WT_STEP=read \
    -e WT_FUNCTION="$WT_FUNCTION" -e WT_FUNCTION_ARGS="$WT_FUNCTION_ARGS" \
    -e WT_MODE_TABLE="$WT_MODE_TABLE" -e WT_MODE_SELECTED="$WT_MODE_SELECTED" \
    "$CONTAINER" bash -s <<<"$JOB"
}
sql() { docker exec -i "$CONTAINER" psql -X -q -v ON_ERROR_STOP=1 -U postgres -d postgres -c "$1" >/dev/null; }
want() { # label, expected line
  local out; out="$(run_job)"
  grep -qxF "$2" <<<"$out" || { echo "FAIL $1: expected '$2', got: $(tr '\n' '|' <<<"$out")" >&2; exit 1; }
  echo "ok - $1"
}

run_fixture() {
  local image
  image="$(postgres_test_image "$1")"
  CONTAINER="$(docker run -d --name "$FIXTURE" -e POSTGRES_HOST_AUTH_METHOD=trust "$image")"
  for attempt in {1..30}; do
    if docker exec "$CONTAINER" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1; then break; fi
    [[ "$attempt" != 30 ]] || { echo "fixture did not become ready" >&2; exit 1; }
    sleep 1
  done
  sql "CREATE SCHEMA sessions"
  want "$1: no function installed reads as missing" "FUNC missing"
  sql "CREATE FUNCTION sessions.$WT_FUNCTION(p_attested boolean, p_attestation_sha256 text) RETURNS jsonb LANGUAGE sql AS 'SELECT ''{}''::jsonb'"
  want "$1: only another signature installed reads as missing" "FUNC missing"
  # As the pipeline declares it (20261208030000): named parameters.
  sql "CREATE FUNCTION sessions.$WT_FUNCTION(p_attested boolean, p_attestation_sha256 text, p_eraser_role_arn_sha256 text) RETURNS jsonb LANGUAGE sql AS 'SELECT ''{}''::jsonb'"
  want "$1: the installed function with named parameters is found by its types" "FUNC sessions"
  want "$1: no mode table reads as unknown" "MODE unknown"
  sql "CREATE TABLE $WT_MODE_TABLE (singleton boolean PRIMARY KEY DEFAULT true, mode text NOT NULL); INSERT INTO $WT_MODE_TABLE(mode) VALUES ('preexisting')"
  want "$1: preexisting mode reads as none" "MODE none"
  sql "UPDATE $WT_MODE_TABLE SET mode = '$WT_MODE_SELECTED'"
  want "$1: the selected mode reads as selected" "MODE selected"
  docker rm -fv "$CONTAINER" >/dev/null; CONTAINER=""
}
for image in ${PG_IMAGES:-$DEFAULT_PG_IMAGES}; do run_fixture "$image"; done
