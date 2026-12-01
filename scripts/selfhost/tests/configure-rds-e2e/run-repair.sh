#!/usr/bin/env bash
# databaseGuard.repair end to end (kind + an RDS-shaped PostgreSQL container):
#   (a) 10  the customer state (every Secret URL is the master) refused by the
#           guard with the flag named, then healed by one helm upgrade with
#           --set databaseGuard.repair.enabled=true
#   (b) 11  the same upgrade again: a no-op (identical Secrets, no restart)
#       12  activation waits for this revision's migrate Job, not an older one
#       17  a run stopped before its restarts: the next run restarts
#       13  an interrupted repair (failure after the database work) is
#           finished by the next run from its saved plan, nothing lost
#       18  a migrate Job that failed on the master is run again
#       19  that Job cannot be deleted in time: the run fails, keeps its plan
#       16  helm upgrade --wait and --atomic with the flag (no circular wait)
#   (e) 24  relay-control's migrations ran as the master (relaycontrol's tables
#           are the master's): refused naming reownMasterObjects, then re-owned
#           in place with it (relaycast's runtime grants restored), then a no-op
#   (d) 14  a configure-rds.sh install, then the flag: nothing changes
#   (c) 15  PostgreSQL 15 refused in one line (repair hook and db-guard check)
# USE_HELM: a directory whose helm runs the main path (e.g. Helm 4);
# HELM_COMPAT_DIR: a second Helm (e.g. 3.10.3) for the compat steps.
# Logs: $W/repair-*/ (W default ~/cfgrds-test). Runs on any Docker host; give
# CLUSTER / PG_CONTAINER / W to keep it apart from another run.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
export PG_MAJOR="${PG_MAJOR:-17}"
source "$D/env.sh"
if [[ "${FRESH:-1}" == 1 ]]; then
  docker rm -f "$PG_CONTAINER" >/dev/null 2>&1 || true
  kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" >/dev/null 2>&1 || true
  rm -rf "$W/state" "$W/secretsmanager" "$W/before" "$W/after" "$W/customer" "$W/certs" "$W/pg" "$W"/repair-*
fi
declare -A result
step() { # name script...
  local name="$1"; shift
  echo; echo "######## $name"
  if "$@" 2>&1 | tee "$W/log-$name.txt"; then result[$name]=PASS; else result[$name]=FAIL; fi
}
step infra bash "$D/01-infra.sh"
step a0-customer-state-refused bash "$D/02-customer-state.sh"
step a-repair bash "$D/10-repair.sh"
# Everything after builds on these: stop rather than cascade.
for s in infra a0-customer-state-refused a-repair; do
  [[ "${result[$s]}" == PASS ]] || { echo "######## stopped: prerequisite $s failed"; exit 1; }
done
step b-rerun-noop bash "$D/11-rerun.sh"
step activation-ordering bash "$D/12-ordering.sh"
step restart-pending-finished bash "$D/17-restart-pending.sh"
step wait-atomic bash "$D/16-wait-atomic.sh"
step interrupted-then-finished bash "$D/13-interrupted.sh"
step failed-migration-rerun bash "$D/18-failed-migration.sh"
step delete-timeout-kept-plan bash "$D/19-delete-timeout.sh"
step reown-master-objects bash "$D/24-repair-reown.sh"
# The hooks on an older Helm 3 too (HELM_COMPAT_DIR holds e.g. helm v3.10.3):
# delete policies on the failure path, and the plan, behave the same.
if [[ -n "${HELM_COMPAT_DIR:-}" ]]; then
  MAIN_HELM="${USE_HELM:-}"
  export USE_HELM="$HELM_COMPAT_DIR"
  "$HELM_COMPAT_DIR/helm" version --short
  step compat-helm-a bash -c "bash '$D/reset-customer-state.sh' && OUT='$W/repair-a-compat' bash '$D/10-repair.sh'"
  step compat-helm-interrupted env OUT="$W/repair-interrupted-compat" bash "$D/13-interrupted.sh"
  step compat-helm-restart-pending env OUT="$W/repair-restart-compat" bash "$D/17-restart-pending.sh"
  if [[ -n "$MAIN_HELM" ]]; then export USE_HELM="$MAIN_HELM"; else unset USE_HELM; fi
fi
# configure-rds.sh's own final verdict is UNHEALTHY on kind (no S3, Pod
# Identity or OpenSearch, example values); this step needs only the install it
# makes: helm upgrade done and rds-setup.sh post done.
step d0-configure-rds bash -c "bash '$D/reset-customer-state.sh' && { bash '$D/03-fix.sh'; grep -q '^==> 6/8 Waiting for the HoopDb migration Job' '$W/after/configure-rds.log' && grep -q 'post done' '$W/after/configure-rds.log'; }"
step d-configured-noop bash "$D/14-configured.sh"
step c-pg15-refused bash "$D/15-pg15.sh"
echo; echo "######## summary (logs: $W/log-<step>.txt and $W/repair-*/)"
rc=0
for s in infra a0-customer-state-refused a-repair b-rerun-noop activation-ordering restart-pending-finished wait-atomic interrupted-then-finished failed-migration-rerun delete-timeout-kept-plan reown-master-objects compat-helm-a compat-helm-interrupted compat-helm-restart-pending d0-configure-rds d-configured-noop c-pg15-refused; do
  printf '%-28s %s\n' "$s" "${result[$s]:-SKIPPED}"
  [[ "${result[$s]:-}" == PASS || ( -z "${HELM_COMPAT_DIR:-}" && "$s" == compat-* ) ]] || rc=1
done
exit $rc
