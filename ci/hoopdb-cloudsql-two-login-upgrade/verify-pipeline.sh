#!/usr/bin/env bash
# Refuse a relayhistory-pipeline checkout that is not exactly the pinned input:
# HEAD commit, the supabase/migrations and supabase/bootstrap trees, and the
# sha256 of every file this fixture runs directly (pipeline-files.sha256).
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DIR="${1:?usage: verify-pipeline.sh PIPELINE_CHECKOUT}"
pin() { sed -n "s/^$1=//p" "$HERE/pipeline.pin"; }
fail() { echo "pipeline pin mismatch: $*" >&2; exit 1; }
[[ "$(git -C "$DIR" rev-parse HEAD)" == "$(pin commit)" ]] || fail "HEAD is not $(pin commit)"
[[ "$(git -C "$DIR" rev-parse HEAD:supabase/migrations)" == "$(pin migrations_tree)" ]] || fail "supabase/migrations tree differs"
[[ "$(git -C "$DIR" rev-parse HEAD:supabase/bootstrap)" == "$(pin bootstrap_tree)" ]] || fail "supabase/bootstrap tree differs"
# Tracked files must be unmodified in the working tree (node_modules is untracked).
git -C "$DIR" diff --quiet HEAD -- supabase src bun.lock package.json || fail "working tree modifies tracked pipeline files"
if command -v sha256sum >/dev/null 2>&1; then
  (cd "$DIR" && sha256sum --quiet -c "$HERE/pipeline-files.sha256") || fail "a pinned file hash differs"
else
  (cd "$DIR" && shasum -a 256 --quiet -c "$HERE/pipeline-files.sha256") || fail "a pinned file hash differs"
fi
echo "pipeline checkout matches $(pin commit) (trees and $(wc -l <"$HERE/pipeline-files.sha256" | tr -d ' ') file hashes)"
