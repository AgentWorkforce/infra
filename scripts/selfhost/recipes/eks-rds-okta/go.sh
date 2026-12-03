#!/usr/bin/env bash
# go.sh: the whole install, guided. Runs the numbered scripts in order, reads
# their results, asks only the decisions a person must make, and stops at the
# first real problem with what to do next. Each numbered script still works on
# its own; rerun go.sh after fixing something and it starts from the checks.
#
#   bash go.sh
set -uo pipefail
KIT="$(cd "$(dirname "$0")" && pwd)"; cd "$KIT"
[[ -f env.sh ]] || { echo "No env.sh: cp env.example.sh env.sh and fill it in first."; exit 2; }
say()  { printf '\n\033[1m=== %s\033[0m\n' "$*"; }
stop() { printf '\n\033[1mSTOPPED:\033[0m %s\n' "$*"; exit 1; }
ask()  { local a; read -r -p "$1 " a; printf '%s' "$a"; }
umask 077
run()  { # name script args... ; show the output, keep a REDACTED copy, return the script's exit code
  local name="$1"; shift; say "$name"
  bash "$@" 2>&1 | tee >(python3 "$KIT/redact.py" > "$KIT/.go-$name.log"); return "${PIPESTATUS[0]}"
}

# 1. Look first (changes nothing)
run collect 00-collect.sh || stop "00-collect failed; see above."
mark="$KIT/.go-mark"; : > "$mark"; sleep 1
run preflight 01-preflight.sh; pf=$?
run triage 04-indexer-triage.sh || true
# Only a verdict written by THIS run of 01 counts.
dec="$(find "$KIT/evidence" -path '*-01-preflight-*/db-decision.txt' -newer "$mark" 2>/dev/null | head -n1)"
[[ -n "$dec" ]] || stop "01-preflight ended (exit $pf) before its database check; read its output above and fix that first."
dec="$(cat "$dec")"
fails="$(grep -c '^    FAIL ' "$KIT/.go-preflight.log" || true)"
fgac=0; grep -q 'fine-grained access control ON' "$KIT/.go-preflight.log" && fgac=1
fgac_unknown=0; grep -q "FGAC state unknown" "$KIT/.go-preflight.log" && fgac_unknown=1

say "Summary of the checks"
echo "  Preflight FAILs: $fails (exit $pf)"
echo "  Database:        $dec"
echo "  OpenSearch FGAC: $( ((fgac)) && echo on || { ((fgac_unknown)) && echo unknown || echo off; })"
grep -E '^    (FAIL|TODO) ' "$KIT/.go-preflight.log" | sed 's/^    /  /' | grep -v 'reset needed' || true

# A FAIL that is only the database verdict is decided below; any other stops.
other_fails="$(grep '^    FAIL ' "$KIT/.go-preflight.log" | grep -vc 'data present' || true)"
(( other_fails == 0 )) || stop "fix each FAIL above (README 'Known failures'), then rerun bash go.sh."

# 2. Decisions
RESET=()
case "$dec" in
  "in-place OK"*) echo; echo "Database: repair in place (no reset)." ;;
  "reset needed"*)
    echo; echo "Database: tables from an earlier attempt are owned by the master login. A reset drops and"
    echo "recreates ONLY relaycontrol, relaycast and hoopdb, empty. Only do this if nothing real is stored."
    a="$(ask 'Ask out loud: has anyone signed in or stored anything? Type "nothing stored" to reset, anything else to stop:')"
    [[ "$a" == "nothing stored" ]] || stop "no reset. Without it 03 cannot repair these databases; see README decision point 0."
    RESET=(--reset-databases) ;;
  "data present"*) stop "real rows in master-owned tables. Do not reset. New PostgreSQL 16+ instance, or contact Agent Relay support." ;;
  *) stop "the database check was inconclusive ($dec). Read the 'Database' section of 01's output above. (A brand-new namespace with no Secrets yet also lands here: run bash 03-install.sh directly.)" ;;
esac
if (( fgac_unknown )); then
  a="$(ask 'Is OpenSearch fine-grained access control on? (ask their OpenSearch admin) [y/n]:')"
  [[ "$a" == y* ]] && fgac=1
fi
a="$(ask "Ready to change the install (02 if FGAC, 03 ${RESET[*]:-in place}, 05, 07)? Type yes:")"
[[ "$a" == yes ]] || stop "nothing changed."

# 3. Install
if (( fgac )); then
  run opensearch 02-opensearch-roles.sh || stop "02 failed: their OpenSearch admin must be signed in (OS_AUTH=basic for an internal master user). Rerun bash go.sh."
fi
run install 03-install.sh ${RESET[@]+"${RESET[@]}"}; rc=$?
if (( rc != 0 )); then
  echo; echo "03 exited $rc. Read its results table above."
  echo "Expected and fine: every area PASS except UNKNOWN for the IAM simulator and S3 (no sessions yet)."
  a="$(ask 'Is that what the table shows (no FAIL rows, no early stop)? [y/n]:')"
  [[ "$a" == y* ]] || stop "fix what 03 reported (README 'Known failures'), then rerun: RDS_ADMIN_SECRET_ARN=<arn> bash 03-install.sh"
fi
run ingress 05-ingress.sh || stop "05 failed; see above. Common: certificate ARN, subnets tagged kubernetes.io/role/internal-elb=1."
echo; echo ">>> Give the 4 DNS records above to their DNS admin now."
run verify 07-verify.sh --no-edge || stop "07 (cluster checks) failed; see above."

say "Cluster is healthy"
cat <<EOF
Next, in order:
  1. Once DNS resolves:   bash 07-verify.sh
  2. First admin:         the setup key printed by 03 (or the kubectl command 07 prints),
                          https://$(. ./env.sh; echo "$DOMAIN")/login > First-time setup
  3. Okta:                OKTA_MODE=console bash 06-okta.sh, then bash 07-verify.sh --final
  4. Desktop app, then a message showing in Sessions and in search.
EOF
