#!/usr/bin/env bash
# Fixed ledger observation only; never enter the apply project's default.
set -euo pipefail
if [[ "${1:-}" != prod-ledger-preflight || "${MODE:-}" != prod-ledger-preflight ]]; then
  echo 'Ledger preflight refused: explicit diagnostic mode required.' >&2
  exit 2
fi
exec python3 "$(dirname "$0")/ci_ledger_preflight.py" run "${2:?diagnostic bundle}"
