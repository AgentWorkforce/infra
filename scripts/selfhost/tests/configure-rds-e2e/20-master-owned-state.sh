#!/usr/bin/env bash
# The state an onsite rehearsal found (release 2026.11.18 installed with the
# master login in every Secret): relay-control's migrations ran as the master,
# so relaycontrol's tables are the master's, with the install seed (the
# bootstrap admin and one organization). The dedicated owner's migrations then
# cannot change them, and both configure-rds.sh in place and the chart repair
# refused or failed.
#
# Built here the same way: from 02-customer-state.sh / reset-customer-state.sh
# (every Secret logs in as the master), helm installs with the credential guard
# off, relay-control's migrate Job runs as the master, and relay-control seeds
# the first admin. The release stays installed, as the customer's did.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"; source "$D/onsite-lib.sh"
OUT="${OUT:-$W/onsite-20}"; rm -rf "$OUT"; mkdir -p "$OUT"
[[ "${SKIP_RESET:-0}" == 1 ]] || bash "$D/reset-customer-state.sh"
snapshot "$OUT/before"
check "precondition: the Secrets log in as the master" 'grep -q "login=postgres" "$OUT/before/agent-relay-secrets.txt"'
# The customer's values had no HoopDb layout yet (configure-rds.sh writes it).
helm_ar upgrade --install --set databaseGuard.enabled=false --set sessions-pipeline.searchIndexer.bootstrap.existingSecret=search-indexer-owner --timeout 4m >"$OUT/helm.txt" 2>&1; echo "helm (guard off) exit $?"
for _ in $(seq 1 90); do
  n="$(master_owned_rel relaycontrol)"; u="$(rdsq relaycontrol "select count(*) from public.users" 2>/dev/null || echo 0)"
  [[ "${n:-0}" -ge 50 && "${u:-0}" -ge 1 ]] && break
  sleep 10
done
n="$(master_owned_rel relaycontrol)"
echo "relaycontrol: $n relations owned by the master; users=$(rdsq relaycontrol 'select count(*) from public.users' 2>/dev/null) organizations=$(rdsq relaycontrol 'select count(*) from public.organizations' 2>/dev/null) workspaces=$(rdsq relaycontrol 'select count(*) from public.workspaces' 2>/dev/null)"
check "relay-control's migrations ran as the master (relaycontrol tables owned by the master)" '[[ "${n:-0}" -ge 50 ]]'
check "relay-control seeded the first admin as the master" '[[ "$(rdsq relaycontrol "select count(*) from public.users")" -ge 1 ]]'
k get jobs >"$OUT/jobs.txt" 2>&1; k get pods >"$OUT/pods.txt" 2>&1
echo "relaycast: $(master_owned_rel relaycast) relations owned by the master; hoopdb: $(master_owned_rel hoopdb)"
exit $fail
