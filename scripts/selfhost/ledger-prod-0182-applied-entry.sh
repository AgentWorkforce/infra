#!/usr/bin/env bash
# Fixed ledger check only; never enter the apply project's default.
set -euo pipefail
if [[ "${1:-}" != prod-ledger-0182-applied || "${MODE:-}" != prod-ledger-0182-applied ]]; then
  echo 'Applied ledger verification refused: explicit diagnostic mode required.' >&2
  exit 2
fi
exec python3 "$(dirname "$0")/ci_ledger_prod_0182_applied.py" run "${2:?diagnostic bundle}"
