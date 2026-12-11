#!/usr/bin/env bash
# INTERIM MITIGATION for session deletes that fail with erase_step_failed (transcriptObjects or searchDocuments).
# Failed deletes are never retried by the service; only a new delete request restarts them. This loop re-requests
# them from this machine, as the original requester, every INTERVAL_MIN minutes, but only once a receipt has been
# failed for at least MIN_AGE_MIN minutes. That gives the search indexer time to drop the session's search
# documents (its ~5 minute cycle); after that the retry passes even before the permanent fix (erase-fix-v2.sh step 3b).
#   bash erase-retry-loop.sh                      # asks y/N once, then loops until Ctrl-C
#   INTERVAL_MIN=5 MIN_AGE_MIN=7 bash erase-retry-loop.sh
#   RUNS=1 bash erase-retry-loop.sh               # one pass, then exit
# Installs nothing in the cluster: no CronJob, no RBAC, no stored secret. Undo = stop it (Ctrl-C).
# Each pass runs erase-fix-v2.sh --retry-only (same folder): a read-only receipt listing, then the re-requests.
# Output: erase-retry-loop-<time>.txt (session ids and statuses only). Send it back.
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
[ -f "$DIR/erase-fix-v2.sh" ] || { echo "erase-fix-v2.sh must be next to this script"; exit 1; }
INTERVAL_MIN="${INTERVAL_MIN:-5}"; MIN_AGE_MIN="${MIN_AGE_MIN:-7}"; RUNS="${RUNS:-0}"
[[ "$INTERVAL_MIN" =~ ^[1-9][0-9]*$ && "$MIN_AGE_MIN" =~ ^[0-9]+$ && "$RUNS" =~ ^[0-9]+$ ]] || { echo "INTERVAL_MIN, MIN_AGE_MIN and RUNS must be whole numbers"; exit 1; }
OUT="erase-retry-loop-$(date +%Y%m%d-%H%M%S).txt"; exec > >(tee "$OUT") 2>&1
echo "Every $INTERVAL_MIN min: re-request deletes failed for at least $MIN_AGE_MIN min (as the original requester)."
echo "Context: $(kubectl config current-context 2>/dev/null)   AWS: $(aws sts get-caller-identity --query Arn --output text 2>/dev/null)"
if [ "${ASSUME_YES:-}" != 1 ]; then printf 'Start? [y/N] '; a=""; read -r a </dev/tty 2>/dev/null || true; [ "$a" = y ] || [ "$a" = Y ] || { echo "Not started."; exit 0; }; fi
trap 'echo; echo "Stopped. Nothing to undo: this loop installed nothing. Saved $OUT"; exit 0' INT TERM
n=0
while :; do
  n=$((n + 1)); echo; echo "==== pass $n $(date -u +%Y-%m-%dT%H:%M:%SZ) ===="
  W=$(mktemp -d)   # erase-fix-v2.sh writes its own .txt there; this loop's file keeps the lines that matter
  (cd "$W" && ASSUME_YES=1 RETRY_MIN_AGE_MIN="$MIN_AGE_MIN" bash "$DIR/erase-fix-v2.sh" --retry-only 2>&1) \
    | grep -E '^(failed deletes|  session|OK  |FAIL|retried|STOP|Nothing to retry)'
  rm -rf "$W"
  [ "$RUNS" -gt 0 ] && [ "$n" -ge "$RUNS" ] && break
  sleep $((INTERVAL_MIN * 60))
done
echo "Saved $OUT"
