#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
export PATH="$d:$PATH"
cat > "$d/gh" <<'MOCK'
#!/bin/bash
set -eu
if [[ ${FAIL_SF:-} == 1 && "$*" == "variable set "* ]]; then exit 1; fi
case "$*" in
  'api repos/AgentWorkforce/cloud/'*) echo 0 ;;
  'api repos/AgentWorkforce/relay-app/'*) echo 1 ;;
  'variable list '*) echo CI_MINI_IDLE_AT ;;
  'variable set '*|'variable delete '*) echo "$*" ;;
  *) exit 1 ;;
esac
MOCK
cat > "$d/python3" <<'MOCK'
#!/bin/bash
set -eu
[[ $1 == */sf-ready.py ]]
read -r fixture
[[ $fixture == 1 ]]
echo "${READY:-1}"
MOCK
chmod +x "$d/gh" "$d/python3"
./report-idle.sh >"$d/dry"
if grep -q '^variable ' "$d/dry"; then exit 1; fi
./report-idle.sh --publish >"$d/log"
grep -Eq '^variable set CI_MINI_IDLE_AT --repo AgentWorkforce/relay-app --body [0-9]{10}$' "$d/log"
if grep -q 'AgentWorkforce/cloud' "$d/log"; then exit 1; fi
if FAIL_SF=1 ./report-idle.sh --publish >"$d/partial"; then exit 1; fi
if grep -q 'AgentWorkforce/cloud' "$d/partial"; then exit 1; fi
READY=0 ./report-idle.sh --publish >"$d/busy"
grep -Fxq 'variable delete CI_MINI_IDLE_AT --repo AgentWorkforce/relay-app' "$d/busy"
if grep -q '^variable set ' "$d/busy"; then exit 1; fi
echo "idle report checks passed"
