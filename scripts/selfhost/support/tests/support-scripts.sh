#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034  # expect strings are eval'd later (they read these variables)
# Offline tests for the operator support scripts in scripts/selfhost/support/:
# syntax (current bash and macOS bash 3.2), shellcheck, the pins they default to
# match the chart, nothing deployment-specific is built in, and stubbed runs of
# the read-only paths. No cluster, no AWS, no network.
# Run: bash scripts/selfhost/support/tests/support-scripts.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SUP="$(cd "$HERE/.." && pwd)"
REPO="$(cd "$SUP/../../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
t_ok()  { echo "PASS  $*"; PASS=$((PASS+1)); }
t_bad() { echo "FAIL  $*"; FAIL=$((FAIL+1)); }
expect() { if eval "$2"; then t_ok "$1"; else t_bad "$1"; fi; }
SCRIPTS=(erase-fix-v2.sh erase-s3-check.sh relay-control-upgrade.sh session-summaries-fix.sh webapp-update.sh)

# ---- syntax and shellcheck ----------------------------------------------------------------
for b in /bin/bash "$(command -v bash)"; do
  [[ -x "$b" ]] || continue
  v="$("$b" -c 'echo ${BASH_VERSION%%.*}')"
  for s in "${SCRIPTS[@]}"; do expect "bash $v -n $s" '"$b" -n "$SUP/$s"'; done
done
if command -v shellcheck >/dev/null 2>&1; then
  for s in "${SCRIPTS[@]}"; do expect "shellcheck $s" 'shellcheck "$SUP/$s"'; done
  expect "shellcheck tests/support-scripts.sh" 'shellcheck "$0"'
fi

# ---- nothing deployment-specific -----------------------------------------------------------
for s in "${SCRIPTS[@]}"; do
  expect "$s: no AWS account id, bucket or host name built in" \
    '! grep -nE "(^|[^0-9a-f])[0-9]{12}([^0-9a-f]|$)|s3://|\.amazonaws\.com|arn:aws[a-z-]*:[a-z0-9-]+:[a-z0-9-]*:[0-9]{12}" "$SUP/$s"'
  expect "$s: names Agent Relay support, never a person" '! grep -qi "khaliq" "$SUP/$s"'
done

# ---- pins match the chart ------------------------------------------------------------------
pin() { awk '/^relay-webapp:/{w=1} w && /digest:/{print $2; exit}' "$1"; }
WEB_DEFAULT="$(sed -n 's/^DEFAULT_DIGEST=//p' "$SUP/webapp-update.sh")"
for p in values-eks.yaml values-eks-rds-native.yaml values-gcp.yaml; do
  expect "webapp-update.sh default digest is the relay-webapp pin in $p" '[[ -n "$WEB_DEFAULT" && "$WEB_DEFAULT" == "$(pin "$REPO/charts/agent-relay/$p")" ]]'
done
RC_DEFAULT="$(sed -n 's/^FIXED=//p' "$SUP/relay-control-upgrade.sh")"
expect "relay-control-upgrade.sh moves to the relay-control chart default" \
  '[[ -n "$RC_DEFAULT" && "$RC_DEFAULT" == "$(awk "/^  digest:/{print \$2; exit}" "$REPO/charts/relay-control/values.yaml")" ]]'

# ---- erase-fix-v2.sh grants what 08-session-erase.sh --print-iam-policy grants --------------
EF="$SUP/erase-fix-v2.sh"; E08="$REPO/scripts/selfhost/recipes/eks-rds-okta/08-session-erase.sh"
expect "erase-fix-v2.sh: conditional sentinel write needs s3:GetObject with s3:PutObject on <root>/*/summary/*.json.enc" \
  'grep -q "\"Action\":\[\"s3:PutObject\",\"s3:GetObject\"\],\"Resource\":\"\$B/\$ROOT/\*/summary/\*.json.enc\"" "$EF"'
expect "08-session-erase.sh grants the same pair" 'grep -q "Action: \[ \"s3:PutObject\", \"s3:GetObject\" \], Resource: \$sum" "$E08"'
for a in s3:ListBucketVersions s3:GetBucketVersioning s3:GetLifecycleConfiguration s3:GetEncryptionConfiguration s3:DeleteObjectVersion es:ESHttpPost; do
  expect "erase-fix-v2.sh policy and diagnosis cover $a" '[[ $(grep -c "$a" "$EF") -ge 2 ]]'
done
for p in '$ROOT/' '$ROOT/.admission-inbox/' '$ROOT/.upload-inbox/'; do
  expect "erase-fix-v2.sh checks ListBucketVersions on prefix $p" 'grep -qF "s3:ListBucketVersions|\$B|$p" "$EF"'
done
expect "erase-fix-v2.sh: the OpenSearch grant is scoped to <prefix>-*/_delete_by_query" 'grep -qF "\$ES_ARN/\$SPREFIX-*/_delete_by_query" "$EF"'
expect "erase-fix-v2.sh: --check changes nothing (ask refuses in check mode)" 'grep -qF "[ \"\$MODE\" = check ] && return 1" "$EF"'

# ---- stubbed runs --------------------------------------------------------------------------
mkdir -p "$T/bin" "$T/run"
cat > "$T/bin/kubectl" <<'X'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
case "$*" in
  "config current-context") echo stub-context ;;
  *"get deploy relay-control"*) echo "ghcr.io/agentworkforce/relay-control@sha256:aaaa" ;;
  *"get deploy relay-webapp -o jsonpath={.spec.template.spec.containers[0].image}"*) echo "ghcr.io/agentworkforce/relay-webapp@${STUB_WEB:-sha256:bbbb}" ;;
  *"get deploy -o name"*) echo "deployment.apps/agent-relay-session-read-api" ;;
  *"DASHBOARD_SESSION_READ_API_ENABLED"*|*"DASHBOARD_SESSION_SHORT_SUMMARIES_ENABLED"*|*"READ_API_LIST_SHORT_SUMMARY_ENABLED"*) echo true ;;
  *"get deploy "*"-o jsonpath={.spec.template.spec.containers[0].image}"*) echo "img@sha256:cccc" ;;
  *) : ;;
esac
X
cat > "$T/bin/helm" <<'X'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "$STUB_LOG"
case "$*" in
  *" list "*) echo '[{"name":"agent-relay","chart":"agent-relay-0.7.131"}]' ;;
  *) : ;;
esac
X
chmod +x "$T/bin/kubectl" "$T/bin/helm"
run() { ( cd "$T/run" && PATH="$T/bin:$PATH" STUB_LOG="$T/calls.log" "$@" 2>&1 ); }

: > "$T/calls.log"
o="$(run bash "$SUP/webapp-update.sh" --check </dev/null)"; rc=$?
expect "webapp-update.sh --check: reports the move to the chart pin, changes nothing" \
  '[[ $rc == 0 ]] && grep -q "CHECK relay-webapp would move to @$WEB_DEFAULT" <<<"$o" && ! grep -q "helm .*upgrade" "$T/calls.log"'
o="$(STUB_WEB="$WEB_DEFAULT" run bash "$SUP/webapp-update.sh" --check </dev/null)"; rc=$?
expect "webapp-update.sh: already on the pin -> PASS, no upgrade" '[[ $rc == 0 ]] && grep -q "PASS  relay-webapp already on the new image" <<<"$o" && ! grep -q "helm .*upgrade" "$T/calls.log"'
o="$(WEBAPP_DIGEST=latest run bash "$SUP/webapp-update.sh" --check </dev/null)"; rc=$?
expect "webapp-update.sh: a WEBAPP_DIGEST that is not sha256:<64 hex> is refused" '[[ $rc != 0 ]] && grep -q "WEBAPP_DIGEST must be" <<<"$o"'
o="$(WEBAPP_DIGEST=sha256:$(printf 'd%.0s' $(seq 64)) run bash "$SUP/webapp-update.sh" --check </dev/null)"; rc=$?
expect "webapp-update.sh: WEBAPP_DIGEST overrides the default" '[[ $rc == 0 ]] && grep -q "would move to @sha256:dddd" <<<"$o"'
expect "webapp-update.sh writes its log in the working directory" 'ls "$T/run"/webapp-update-*.txt >/dev/null 2>&1'

: > "$T/calls.log"
o="$(SKIP_DB=1 run bash "$SUP/session-summaries-fix.sh" </dev/null)"; rc=$?
expect "session-summaries-fix.sh: both flags already on -> PASS, nothing changed" \
  '[[ $rc == 0 ]] && grep -q "PASS: both flags already on" <<<"$o" && ! grep -q "helm .*upgrade" "$T/calls.log"'

echo; echo "support script tests: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
