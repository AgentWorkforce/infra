#!/usr/bin/env bash
# From 20-master-owned-state.sh: relaycontrol's tables are the master's.
#   1. configure-rds.sh --check-databases: read-only, per database the master's
#      objects and the key-table rows, and the decision (reset needed: only the
#      install seed), exit 2; nothing changes.
#   2. configure-rds.sh in place: stops at the database check, naming
#      --reown-master-objects; no Secret, login or database changes.
#   3. configure-rds.sh --reown-master-objects: the objects become
#      control_owner's in place (every row kept, the seed admin too), then the
#      ordinary install: a healthy release as far as kind allows.
#   4. --check-databases again: in place OK (exit 0).
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"; source "$D/onsite-lib.sh"
OUT="${OUT:-$W/onsite-21}"; rm -rf "$OUT"; mkdir -p "$OUT"
STATE="$W/state-21"; rm -rf "$STATE"
owned0="$(master_owned_rel relaycontrol)"; users0="$(rdsq relaycontrol 'select count(*) from public.users')"
orgs0="$(rdsq relaycontrol 'select count(*) from public.organizations')"; mig0="$(rdsq relaycontrol "select count(*) from drizzle.__drizzle_migrations" 2>/dev/null || echo none)"
# The seed rows themselves (by id), not only how many there are.
seed_ids() { rdsq relaycontrol "select 'u:'||id from public.users union all select 'o:'||id from public.organizations order by 1"; }
seed0="$(seed_ids)"
echo "before: relaycontrol relations owned by the master=$owned0 users=$users0 organizations=$orgs0 migrations=$mig0"
check "precondition: relaycontrol's tables are the master's" '[[ "$owned0" -ge 50 ]]'

# 1. The read-only check.
snapshot "$OUT/s0"; auth_hashes >"$OUT/auth0.txt"
cfg "$STATE" "$OUT/check.log" --check-databases; rc=$?
sed -n '/Database check/,$p' "$OUT/check.log" | sed 's/^/    check| /'
check "--check-databases exits 2 (a decision other than in place OK)" '[[ $rc == 2 ]]'
check "--check-databases: relaycontrol's master-owned objects and the seed rows" 'grep -qE "DB relaycontrol owner=postgres master_owned=[0-9]+ .*rows=users:1,organizations:1" "$OUT/check.log"'
check "--check-databases: reset needed, with the re-own path" 'grep -q "decision: reset needed: .*--reown-master-objects hands them to the dedicated owners in place and keeps every row" "$OUT/check.log"'
snapshot "$OUT/s1"; python3 "$D/compare.py" "$OUT/s0" "$OUT/s1" identical >/dev/null
check "--check-databases changed no Secret" '[[ $? == 0 ]]'
check "--check-databases changed no login" 'diff -q "$OUT/auth0.txt" <(auth_hashes) >/dev/null'
check "--check-databases changed no owner" '[[ "$(master_owned_rel relaycontrol)" == "$owned0" ]]'
# Only an inventory that was read counts.
inv="$(k get job,configmap,secret -o name)"; inv_rc=$?
check "--check-databases left no Job, ConfigMap or master Secret" '[[ "$inv_rc" == 0 && -n "$inv" ]] && ! grep -qE "db-check|db-admin" <<<"$inv"'

# 2. In place without a flag: stops at the check.
cfg "$STATE" "$OUT/plain.log"; rc=$?
grep -E "decision:|ERROR" "$OUT/plain.log" | sed 's/^/    plain| /'
check "in place without a flag: stops (exit $rc)" '[[ $rc != 0 ]]'
check "in place without a flag: the message names --reown-master-objects and --reset-databases" 'grep -q "rerun with --reown-master-objects (keeps every row), or, only if nothing is stored, --reset-databases" "$OUT/plain.log"'
check "in place without a flag: stopped before step 2" '! grep -q "==> 2/8" "$OUT/plain.log"'
snapshot "$OUT/s2"; python3 "$D/compare.py" "$OUT/s0" "$OUT/s2" identical >/dev/null
check "in place without a flag: no Secret changed" '[[ $? == 0 ]]'
check "in place without a flag: no login changed" 'diff -q "$OUT/auth0.txt" <(auth_hashes) >/dev/null'
check "in place without a flag: a verified backup was taken first" 'ls "$STATE"/backups/*-before-*/secrets.json >/dev/null 2>&1'

# 3. --reown-master-objects.
backups0="$(ls -d "$STATE"/backups/*/ 2>/dev/null | sort)"
start=$SECONDS
cfg "$STATE" "$OUT/reown.log" --reown-master-objects; rc=$?
echo "configure-rds.sh --reown-master-objects: exit $rc after $((SECONDS - start))s"
grep -E "REOWN|re-owned|decision:|==> [0-9]/8|HEALTHY|UNHEALTHY|INCOMPLETE" "$OUT/reown.log" | sed 's/^/    reown| /'
check "--reown-master-objects: the re-own Job moved relaycontrol's objects" 'grep -qE "^    REOWNED relaycontrol -> control_owner: schemas=[0-9]+ relations=[1-9][0-9]* " "$OUT/reown.log"'
check "--reown-master-objects: proven by a second check" 'grep -q "re-owned: the master login owns no object in relaycontrol or relaycast any more" "$OUT/reown.log"'
check "--reown-master-objects: the run went on through helm" 'grep -q "==> 6/8" "$OUT/reown.log" && grep -q "post done" "$OUT/reown.log"'
check "relaycontrol: no relation owned by the master" '[[ "$(master_owned_rel relaycontrol)" == 0 ]]'
seed1="$(seed_ids)"; seed1_rc=$?
check "relaycontrol: the seed admin and organization are kept (the same ids)" '[[ "$seed1_rc" == 0 && -n "$seed0" && -z "$(comm -23 <(printf "%s\n" "$seed0" | sort) <(printf "%s\n" "$seed1" | sort))" ]]'
not_control_owned="$(rdsq relaycontrol "select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public' and c.relkind = 'r' and pg_get_userbyid(c.relowner) <> 'control_owner'")"
check "relaycontrol: every public table is control_owner's" '[[ "$not_control_owned" == 0 ]]'
# Backups this --reown-master-objects run made (not the plain run's): one before, one after.
new_backups="$(comm -13 <(printf '%s\n' "$backups0") <(ls -d "$STATE"/backups/*/ 2>/dev/null | sort))"
nb="$(grep -- '-before-' <<<"$new_backups" | tail -n1)"; na="$(grep -- '-after-secrets-' <<<"$new_backups" | tail -n1)"
check "the re-own run took its own before and after Secret backups (0600)" '[[ -n "$nb" && -n "$na" && "$(file_mode "${nb}secrets.json")" == 600 && "$(file_mode "${na}secrets.json")" == 600 ]]'
release_ok "$OUT"
check "no master URL left in the Secrets" 'snapshot "$OUT/s3"; ! grep -q "login=postgres" "$OUT"/s3/*.txt'
check "no generated password or the master password in the output" 'no_secret_output <(grep -v -A1 "Setup key (single use" "$OUT/reown.log")'

# 4. Checked again: in place OK.
cfg "$STATE" "$OUT/check2.log" --check-databases; rc=$?
grep "decision:" "$OUT/check2.log" | sed 's/^/    check| /'
check "--check-databases after the re-own: in place OK, exit 0" '[[ $rc == 0 ]] && grep -q "decision: in place OK" "$OUT/check2.log"'
exit $fail
