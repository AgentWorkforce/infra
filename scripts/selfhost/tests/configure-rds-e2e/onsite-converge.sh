#!/usr/bin/env bash
# A plain configure-rds.sh rerun (no flag) on an install left with migrate Jobs
# that failed under the master login: it deletes them before helm upgrade, Helm
# runs them again with the dedicated logins, and the release is healthy.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"; source "$D/onsite-lib.sh"
OUT="${OUT:-$W/onsite-converge}"; rm -rf "$OUT"; mkdir -p "$OUT"
STATE="${STATE:-$W/state-21}"
failed0="$(k get jobs -o json | jq -r '[.items[] | select((.status.succeeded // 0) == 0 and (.status.failed // 0) > 0) | .metadata.name] | join(" ")')"
echo "failed Jobs before: ${failed0:-none}"
# Precondition: without a failed relay-control-migrate Job this scenario proves nothing.
# The chart names it <fullname>-migrate-<identity> (relay-control-migrate-<hash>).
check "precondition: a relay-control-migrate Job failed before the rerun" 'grep -qE "(^| )relay-control-migrate(-[a-z0-9]+)?( |$)" <<<"$failed0"'
(( fail == 0 )) || { echo "stopped: start from an install whose relay-control-migrate Job failed (e.g. under the master login)"; exit 1; }
cfg "$STATE" "$OUT/run.log"; rc=$?
grep -E "deleted the failed Job|decision:|HEALTHY|UNHEALTHY|INCOMPLETE" "$OUT/run.log" | sed 's/^/    run| /'
check "the in-place rerun reached the verdict (exit $rc)" 'grep -q "==> Result" "$OUT/run.log"'
check "it deleted the failed migrate Jobs before helm upgrade" 'grep -qE "deleted the failed Job relay-control-migrate(-[a-z0-9]+)?( |$|[^-a-z0-9])" "$OUT/run.log"'
release_ok "$OUT"
exit $fail
