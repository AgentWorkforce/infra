#!/usr/bin/env bash
# configure-rds.sh run again from another machine: the dedicated logins exist,
# but this STATE_DIR has none of their passwords (another laptop made them).
# Meanwhile another program listens on 127.0.0.1:18787, the port earlier
# versions sent the bootstrap token to.
#   1. plain rerun: stops before writing any Secret, naming --rekey-missing-logins.
#   2. --rekey-missing-logins on plain PostgreSQL: the master may not change the
#      HoopDb logins' passwords there (no ADMIN on them), so the one transaction
#      rolls back: no password changes, nothing saved, the journal is kept, and
#      a plain rerun is refused while it is pending.
#   3. RDS lets its master reset those passwords (proven live on RDS PostgreSQL
#      17.7 in the rehearsal); here the master is made SUPERUSER for the re-key
#      only, standing in for that RDS capability, and made NOSUPERUSER again the
#      moment the journal is gone. --rekey-missing-logins again: it reuses the
#      journal's passwords, every login signs in with its new one, they are
#      saved, every Secret is rewritten, and the install is healthy.
#   4. The program on 18787 received nothing; the setup key went through the
#      port kubectl picked.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"; source "$D/onsite-lib.sh"
OUT="${OUT:-$W/onsite-22}"; rm -rf "$OUT"; mkdir -p "$OUT"
STATE="$W/state-22-other-machine"; rm -rf "$STATE"
check "precondition: an installed release with dedicated logins" '[[ "$(rdsq postgres "select count(*) from pg_roles where rolname in (\$\$control_owner\$\$, \$\$hoopdb_owner\$\$)")" == 2 ]] && helm --kube-context "$KCTX" status agent-relay -n agent-relay >/dev/null'

# Another program on 127.0.0.1:18787 that records whatever reaches it.
python3 - "$OUT/port-18787.bin" >"$OUT/port-18787.out" 2>&1 <<'PY' &
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('127.0.0.1', 18787)); s.listen(8); print('LISTENING', flush=True)
while True:
    c, _ = s.accept(); c.settimeout(3)
    try: data = c.recv(65536)
    except Exception: data = b''
    open(sys.argv[1], 'ab').write(data or b'<connect>'); c.close()
PY
TRAP=$!
WATCHER=""
trap 'kill $TRAP 2>/dev/null; if [[ -n "$WATCHER" ]]; then kill "$WATCHER" 2>/dev/null; wait "$WATCHER" 2>/dev/null; fi; docker exec "$PG_CONTAINER" psql -X -q -U rdsadmin -d postgres -c "ALTER ROLE postgres NOSUPERUSER" >/dev/null 2>&1' EXIT
for _ in $(seq 1 30); do grep -q LISTENING "$OUT/port-18787.out" && break; sleep 0.2; done
check "precondition: another program listens on 127.0.0.1:18787" 'grep -q LISTENING "$OUT/port-18787.out"'

snapshot "$OUT/s0"; auth_hashes >"$OUT/auth0.txt"
# 1. Plain rerun.
cfg "$STATE" "$OUT/plain.log"; rc=$?
grep -E "ERROR|lacked" "$OUT/plain.log" | sed 's/^/    plain| /'
check "plain rerun: stops (exit $rc)" '[[ $rc != 0 ]]'
check "plain rerun: names the missing logins and --rekey-missing-logins" 'grep -q "has no saved password for: .*control_owner.*hoopdb_owner.* (the install ran from another machine)" "$OUT/plain.log" && grep -q "rerun with --rekey-missing-logins" "$OUT/plain.log"'
check "plain rerun: never reached step 4" '! grep -q "==> 4/8" "$OUT/plain.log"'
snapshot "$OUT/s1"; python3 "$D/compare.py" "$OUT/s0" "$OUT/s1" identical >/dev/null
check "plain rerun: no Secret changed" '[[ $? == 0 ]]'
check "plain rerun: no password changed" 'diff -q "$OUT/auth0.txt" <(auth_hashes) >/dev/null'

# 2. --rekey-missing-logins where the master may not change the HoopDb logins.
cfg "$STATE" "$OUT/rekey-refused.log" --rekey-missing-logins; rc=$?
grep -E "Re-keying|pending journal|ALTER_EXIT|AUTH_|ERROR" "$OUT/rekey-refused.log" | head -12 | sed 's/^/    rekey| /'
check "re-key refused by the database: the run stops (exit $rc)" '[[ $rc != 0 ]] && grep -q "not every login proved its new password" "$OUT/rekey-refused.log"'
check "re-key refused: the transaction rolled back (no password changed)" 'diff -q "$OUT/auth0.txt" <(auth_hashes) >/dev/null'
check "re-key refused: the journal is kept, nothing saved" '[[ -n "$(ls -d "$STATE"/rekey-pending/*/journal 2>/dev/null)" && ! -e "$STATE/passwords/control_owner" ]]'
snapshot "$OUT/s2"; python3 "$D/compare.py" "$OUT/s0" "$OUT/s2" identical >/dev/null
check "re-key refused: no Secret changed" '[[ $? == 0 ]]'
left="$(k get secret agent-relay-rekey-logins --ignore-not-found -o name)"; left_rc=$?
check "re-key refused: its Job Secret is gone" '[[ "$left_rc" == 0 && -z "$left" ]]'
pw1="$(cat "$STATE"/rekey-pending/*/pw-control_owner)"
cfg "$STATE" "$OUT/blocked.log"; rc=$?
check "a plain rerun is refused while the re-key is pending" '[[ $rc != 0 ]] && grep -q "an unfinished login re-key is pending" "$OUT/blocked.log"'

# 3. With RDS's password capability (stand-in: SUPERUSER for the re-key only).
docker exec "$PG_CONTAINER" psql -X -q -U rdsadmin -d postgres -c "ALTER ROLE postgres SUPERUSER" >/dev/null
pend="$(ls -d "$STATE"/rekey-pending/*)"
( for _ in $(seq 1 1800); do [[ -e "$pend" ]] || break; sleep 0.5; done
  docker exec "$PG_CONTAINER" psql -X -q -U rdsadmin -d postgres -c "ALTER ROLE postgres NOSUPERUSER" >/dev/null
  echo "master made NOSUPERUSER again at $(date -u +%T)" >"$OUT/nosuper.txt" ) &
WATCHER=$!
start=$SECONDS
cfg "$STATE" "$OUT/rekey.log" --rekey-missing-logins; rc=$?
echo "configure-rds.sh --rekey-missing-logins: exit $rc after $((SECONDS - start))s"
# The master stops being SUPERUSER now whatever happened (the watcher would wait
# on a journal a failed run kept); then only the watcher is joined.
docker exec "$PG_CONTAINER" psql -X -q -U rdsadmin -d postgres -c "ALTER ROLE postgres NOSUPERUSER" >/dev/null
kill "$WATCHER" 2>/dev/null; wait "$WATCHER" 2>/dev/null
grep -E "resuming|re-keyed|ALTER_EXIT|AUTH_FAIL|==> [0-9]/8|restarted the release|HEALTHY|UNHEALTHY|INCOMPLETE|Setup key|already signed in" "$OUT/rekey.log" | sed 's/^/    rekey| /'
check "the master is no superuser again" '[[ "$(rdsq postgres "select rolsuper from pg_roles where rolname = \$\$postgres\$\$")" == f ]]'
check "re-key: the pending journal was resumed (same passwords)" 'grep -q "resuming the pending re-key" "$OUT/rekey.log" && [[ "$(cat "$STATE/passwords/control_owner")" == "$pw1" ]]'
check "re-key: all 16 password-bearing dedicated logins signed in with their new passwords" '[[ "$(grep "^    AUTH_OK " "$OUT/rekey.log" | sort -u | wc -l | tr -d " ")" == 16 ]] && grep -q "16 login(s) re-keyed" "$OUT/rekey.log"'
check "re-key: the journal is gone" '[[ -z "$(ls -A "$STATE/rekey-pending" 2>/dev/null)" ]]'
# Exactly the logins the run named as re-keyed (passwordless NOLOGIN bulls96_*
# roles it never touches keep their empty verifier and are not counted).
rekeyed="$(grep -m1 -E '^==> Re-keying [0-9]+ dedicated login\(s\) on ' "$OUT/rekey.log" | sed 's/.*: //')"
# Each re-keyed role needs a verifier before and after (a failed or partial
# query proves nothing), and the two must differ.
auth1="$(auth_hashes)"; auth1_rc=$?
same=""
for r in $rekeyed; do
  v0="$(awk -v r="$r" '$1 == r { print $2 }' "$OUT/auth0.txt")"; v1="$(awk -v r="$r" '$1 == r { print $2 }' <<<"$auth1")"
  [[ -n "$v0" && -n "$v1" && "$v0" != "$v1" ]] || same="$same $r"
done
[[ -z "$same" ]] || echo "    unchanged or unread:$same"
check "re-key: every password changed in the database" '[[ "$auth1_rc" == 0 && "$(wc -w <<<"$rekeyed" | tr -d " ")" == 16 && -z "$same" ]]'
eraser=bulls96_session_erase_search
check "re-key: the dormant eraser verifier is preserved" '[[ " $rekeyed " != *" $eraser "* ]] && grep -q "^$eraser " "$OUT/auth0.txt" && diff -q <(grep "^$eraser " "$OUT/auth0.txt") <(auth_hashes | grep "^$eraser ")'
check "re-key: the run went on to helm and the HoopDb activation" 'grep -q "==> 6/8" "$OUT/rekey.log" && grep -q "post done" "$OUT/rekey.log"'
check "the release's Deployments were restarted onto the new passwords" 'grep -q "restarted the release'"'"'s Deployments: this run changed Secret(s)" "$OUT/rekey.log"'
release_ok "$OUT"
check "no generated password or the master password in the output" 'no_secret_output <(grep -v -A1 "Setup key (single use" "$OUT/rekey.log") "$OUT/rekey-refused.log" "$OUT/plain.log"'
# 4. The port.
check "the setup key request was answered (201 minted, or 409: the admin signed in already)" 'grep -qE "Setup key \(single use|the first admin has already signed in" "$OUT/rekey.log"'
check "nothing reached the other program on 127.0.0.1:18787" '[[ ! -s "$OUT/port-18787.bin" ]]'
exit $fail
