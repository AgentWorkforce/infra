#!/usr/bin/env bash
# Diagnostic-only replacement for the CodeBuild bundle's ci-deploy.sh.
# The apply project defaults a missing MODE to apply. Never enter deploy logic.
set -euo pipefail
if [[ "${1:-}" != connection-preflight || "${MODE:-}" != connection-preflight ]]; then
  echo 'Connection preflight refused: explicit diagnostic mode required.' >&2
  exit 2
fi
exec python3 "$(dirname "$0")/ci_connection_preflight.py" run "${2:?diagnostic bundle}"
