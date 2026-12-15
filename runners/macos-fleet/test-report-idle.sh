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
chmod +x "$d/gh"
./report-idle.sh >"$d/dry"
if grep -q '^variable ' "$d/dry"; then exit 1; fi
./report-idle.sh --publish >"$d/log"
grep -Eq '^variable set CI_MINI_IDLE_AT --repo AgentWorkforce/relay-app --body [0-9]{10}$' "$d/log"
grep -qx 'variable delete CI_MINI_IDLE_AT --repo AgentWorkforce/cloud' "$d/log"
echo "idle report checks passed"
if FAIL_SF=1 ./report-idle.sh --publish >"$d/partial"; then exit 1; fi
grep -qx 'variable delete CI_MINI_IDLE_AT --repo AgentWorkforce/cloud' "$d/partial"
