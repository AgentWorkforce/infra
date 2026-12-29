#!/usr/bin/env bash
# Fixed connection check only; never enter the apply project's default.
set -euo pipefail
if [[ "${1:-}" != prod-connection-preflight || "${MODE:-}" != prod-connection-preflight ]]; then
  echo 'Connection preflight refused: explicit diagnostic mode required.' >&2
  exit 2
fi
exec python3 "$(dirname "$0")/ci_connection_prod.py" run "${2:?diagnostic bundle}"
