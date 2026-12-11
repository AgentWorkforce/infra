#!/usr/bin/env bash
# Fetch the pinned AgentWorkforce/relayhistory-pipeline commit into a NEW, EMPTY
# directory, verify it against pipeline.pin and pipeline-files.sha256, then
# install its locked dependencies inside the pinned Bun container (no lifecycle
# scripts). The checkout is untrusted input: nothing here executes it on the
# host; test.sh runs only its SQL files (through psql in the PostgreSQL
# container) and its migrator (inside the Bun container).
#
#   ci/hoopdb-cloudsql-two-login-upgrade/fetch-pipeline.sh DIR
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DIR="${1:?usage: fetch-pipeline.sh NEW_EMPTY_DIR}"
# shellcheck source=/dev/null
. "$HERE/lib-images.sh"
pin() { sed -n "s/^$1=//p" "$HERE/pipeline.pin"; }
COMMIT="$(pin commit)"
[[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || { echo "pipeline.pin commit must be a full 40-hex sha" >&2; exit 1; }

if [[ -e "$DIR" ]] && [[ -n "$(ls -A "$DIR")" ]]; then
  echo "refusing: $DIR exists and is not empty (use a new, empty directory)" >&2
  exit 1
fi
mkdir -p "$DIR"
git -C "$DIR" init -q
git -C "$DIR" remote add origin https://github.com/AgentWorkforce/relayhistory-pipeline.git
git -C "$DIR" fetch -q --depth 1 origin "$COMMIT"
git -C "$DIR" -c advice.detachedHead=false checkout -q FETCH_HEAD
"$HERE/verify-pipeline.sh" "$DIR"

# Dependencies for src/hoopdb/migrate.ts, exactly as locked (bun.lock is pinned
# above), installed in the container with lifecycle scripts disabled.
# Runs as the calling user, so no root-owned files are left in the checkout.
docker run --rm --memory 1g --memory-swap 1g --user "$(id -u):$(id -g)" -e HOME=/tmp \
  -e BUN_INSTALL_CACHE_DIR=/tmp/bun-cache -v "$(cd "$DIR" && pwd)":/src -w /src "$BUN_IMAGE" \
  bun install --frozen-lockfile --ignore-scripts >/dev/null
echo "pipeline $COMMIT fetched, verified and installed in $DIR"
