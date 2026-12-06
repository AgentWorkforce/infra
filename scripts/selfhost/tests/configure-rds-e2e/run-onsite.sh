#!/usr/bin/env bash
# configure-rds.sh's onsite-rehearsal gaps end to end (kind + an RDS-shaped
# PostgreSQL container), in order:
#   20  the state the rehearsal found: relay-control's migrations ran as the
#       master (relaycontrol's tables are the master's, with the install seed)
#   21  --check-databases (read-only decision), a plain run stopping at the
#       check, then --reown-master-objects: re-owned in place, a healthy install
#   22  a rerun from another STATE_DIR: stops, a re-key the database refuses
#       (journal kept), then --rekey-missing-logins converges; meanwhile another
#       program on 127.0.0.1:18787 receives nothing
#   23  a Secret the identity may not read: the backup fails and nothing changes
# PG_MAJOR (default 17) picks the server. Logs: $W/log-onsite-<step>.txt and
# $W/onsite-*/. Give CLUSTER / PG_CONTAINER / W to keep it apart from another run;
# step 22 binds the host's 127.0.0.1:18787, so two runs on one host must not be
# in step 22 at the same time (the second's precondition fails).
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
export PG_MAJOR="${PG_MAJOR:-17}"
source "$D/env.sh"
if [[ "${FRESH:-1}" == 1 ]]; then
  docker rm -f "$PG_CONTAINER" >/dev/null 2>&1 || true
  kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" >/dev/null 2>&1 || true
  rm -rf "$W/state"* "$W/secretsmanager" "$W/before" "$W/after" "$W/customer" "$W/certs" "$W/pg" "$W"/onsite-*
fi
declare -A result
step() { # name script...
  local name="$1"; shift
  echo; echo "######## $name"
  if "$@" 2>&1 | tee "$W/log-onsite-$name.txt"; then result[$name]=PASS; else result[$name]=FAIL; fi
}
step infra bash "$D/01-infra.sh"
customer_state() {
  bash "$D/02-customer-state.sh" >"$W/log-onsite-customer-state-02.txt" 2>&1 && bash "$D/20-master-owned-state.sh"
}
step customer-state customer_state
for s in infra customer-state; do
  [[ "${result[$s]}" == PASS ]] || { echo "######## stopped: prerequisite $s failed"; exit 1; }
done
step reown bash "$D/21-reown.sh"
step other-state-dir bash "$D/22-other-state-dir.sh"
step backup-failure bash "$D/23-backup-failure.sh"
echo; echo "######## summary (PostgreSQL $PG_MAJOR; logs: $W/log-onsite-<step>.txt and $W/onsite-*/)"
rc=0
for s in infra customer-state reown other-state-dir backup-failure; do
  printf '%-18s %s\n' "$s" "${result[$s]:-SKIPPED}"
  [[ "${result[$s]:-}" == PASS ]] || rc=1
done
exit $rc
