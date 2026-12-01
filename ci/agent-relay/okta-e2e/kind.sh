#!/usr/bin/env bash
# End-to-end test of the customer Okta SSO path (agentrelay.com/docs/self-hosting/okta-sso)
# on kind: the published okta-setup.sh, the guide's console and "turn it off"
# commands, and the values the script prints, rendered through the chart.
#
#   ci/agent-relay/okta-e2e/kind.sh                       # mock + chart phases
#   OKTA_SETUP=path/to/okta-setup.sh ci/agent-relay/okta-e2e/kind.sh
#   OKTA_LIVE_ORG=https://<org>.okta.com \
#   OKTA_TOKEN_CMD='op read --account <acct> "op://<vault>/<item>/password"' \
#     ci/agent-relay/okta-e2e/kind.sh                     # adds the live-Okta phase
#
# Phases:
# OKTA_GUIDE (default: the published okta-sso.md) supplies the console and
# "turn it off" commands, which run exactly as published.
#
#   mock   okta-setup.sh against mock_okta.py (a stateful stand-in for the Okta
#          API). Proves that it writes ONE key, oidc-client-secret, with a merge
#          patch, and keeps every other key, including keys that exist only in
#          the cluster (never in ~/.agent-relay-install). Proves that it refuses before any
#          Okta call when the Secret is missing or kubectl can't patch it, and
#          that it refuses a second run. Also runs the guide's console merge patch
#          and its JSON-patch remove.
#   chart  helm template relay-control with the exact lines okta-setup.sh
#          prints, and with them removed again (turn it off).
#   live   (only with OKTA_LIVE_ORG and OKTA_TOKEN_CMD) okta-setup.sh against a
#          real Okta org with a throwaway group and app label check; verifies the
#          app, its redirect URI and group assignment through the API, then
#          deactivates and deletes everything it created (also on failure).
#
# The token is read by OKTA_TOKEN_CMD into a 0600 curl config in a 0700 work
# dir. It is never printed or put on a command line.
#
# Without OKTA_SETUP, the script fetches okta-setup.sh from agentrelay.com and
# checks it against the published SHA256SUMS (OKTA_SETUP_CLOUD=eks|gke).
# Needs docker, kind, kubectl, helm, jq, curl, python3, shasum or sha256sum.
set -euo pipefail
cd "$(dirname "$0")/../../.."
ROOT="$PWD"
HERE="$ROOT/ci/agent-relay/okta-e2e"
CLUSTER="${CLUSTER:-ar-okta-e2e}"
CTX="kind-$CLUSTER"
NS=agent-relay
SECRET=agent-relay-secrets
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ar-okta-e2e.XXXXXX")"; chmod 700 "$WORK"
export KUBECONFIG="$WORK/kubeconfig"
pass=0
ok() { pass=$((pass + 1)); printf 'ok %d - %s\n' "$pass" "$*"; }
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
k() { kubectl --context "$CTX" -n "$NS" "$@"; }
MOCK_PID=
LIVE_CLEANUP=()
RUN_ID=
CREATED=0   # delete only a cluster this run created
OWNER_MARK=okta-e2e-owner  # ConfigMap in kube-system on clusters this harness created
cleanup() {
  local rc=$? c
  # Every step runs; any failure fails the run (bash 3.2-safe empty expansion).
  for c in ${LIVE_CLEANUP[@]+"${LIVE_CLEANUP[@]}"}; do
    eval "$c" || {
      echo "not ok - live cleanup failed (run ${RUN_ID:-unknown}); remove by hand in Okta: $c" | sed 's/live -X [A-Z]* //g' >&2
      [ "$rc" != 0 ] || rc=1; }
  done
  [ -z "$MOCK_PID" ] || kill "$MOCK_PID" 2>/dev/null || true
  if [[ "$CREATED" == 1 && "${KEEP_CLUSTER:-0}" != 1 ]]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true; fi
  rm -rf "$WORK"
  exit "$rc"
}
trap cleanup EXIT
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# --- the script under test -------------------------------------------------
if [ -n "${OKTA_SETUP:-}" ]; then
  cp "$OKTA_SETUP" "$WORK/okta-setup.sh"
  echo "# okta-setup.sh from $OKTA_SETUP ($(sha256 "$WORK/okta-setup.sh" | cut -c1-12))"
else
  base="https://agentrelay.com/self-hosting/files/${OKTA_SETUP_CLOUD:-eks}"
  curl -fsSL "$base/okta-setup.sh" -o "$WORK/okta-setup.sh"
  curl -fsSL "$base/SHA256SUMS" | grep ' okta-setup.sh$' > "$WORK/okta.sum"
  (cd "$WORK" && sha256 -c okta.sum >/dev/null) || fail "published okta-setup.sh does not match SHA256SUMS"
  echo "# okta-setup.sh from $base (checksum verified)"
fi
grep -q -- '--type merge' "$WORK/okta-setup.sh" ||
  fail "okta-setup.sh does not use a merge patch (published copy predates agentrelay.com#356?)"

# --- the guide's own commands ----------------------------------------------------
# The console and "turn it off" blocks of okta-sso.md, run as published so this
# test can't drift from the docs. OKTA_GUIDE: a URL or a local path.
GUIDE="${OKTA_GUIDE:-https://agentrelay.com/docs/self-hosting/okta-sso.md}"
if [ -f "$GUIDE" ]; then cp "$GUIDE" "$WORK/guide.md"; else curl -fsSL "$GUIDE" -o "$WORK/guide.md"; fi
python3 -I - "$WORK/guide.md" "$WORK" <<'EOF' || fail "could not find the console and turn-off blocks in $GUIDE"
import re, sys
text, out = open(sys.argv[1]).read(), sys.argv[2]
def block_after(marker):
    at = text.index(marker)
    return re.search(r"```sh\n(.*?)```", text[at:], re.S).group(1)
open(out + "/guide-console.sh", "w").write(block_after("Prefer the Okta console?"))
open(out + "/guide-off.sh", "w").write(block_after("To remove the stored secret"))
EOF
grep -q -- '--rawfile' "$WORK/guide-console.sh" || fail "guide console block has no --rawfile (stale guide?)"
# Run only reviewed commands: the blocks must match guide-blocks.sha256. When
# the guide changes, read the new blocks, then update that file
# (cd "$WORK" && sha256sum guide-console.sh guide-off.sh).
# Strict: exactly these two well-formed lines (sha256sum -c only warns about a
# malformed line and still passes on the others).
grep -Eqx '[0-9a-f]{64}  guide-console\.sh' <(sed -n 1p "$HERE/guide-blocks.sha256") &&
  grep -Eqx '[0-9a-f]{64}  guide-off\.sh' <(sed -n 2p "$HERE/guide-blocks.sha256") &&
  [ "$(wc -l < "$HERE/guide-blocks.sha256" | tr -d ' ')" = 2 ] ||
  fail "guide-blocks.sha256 must be exactly two lines: <sha256>  guide-console.sh / <sha256>  guide-off.sh"
[ "$(cd "$WORK" && sha256 guide-console.sh guide-off.sh)" = "$(cat "$HERE/guide-blocks.sha256")" ] || {
  diff <(cd "$WORK" && sha256 guide-console.sh guide-off.sh) "$HERE/guide-blocks.sha256" >&2 || true
  fail "the guide's console/turn-off commands differ from the reviewed ones in guide-blocks.sha256; review them in $GUIDE and update that file"
}
echo "# guide commands from $GUIDE"

# --- cluster ---------------------------------------------------------------
# Reuse only a cluster this harness created (and kept with KEEP_CLUSTER=1):
# the run deletes its agent-relay namespace, and may delete the cluster.
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  kind get kubeconfig --name "$CLUSTER" > "$KUBECONFIG"
  kubectl --context "$CTX" -n kube-system get configmap "$OWNER_MARK" >/dev/null 2>&1 ||
    fail "kind cluster $CLUSTER exists and was not created by this harness; set CLUSTER to another name (nothing was changed)"
else
  kind create cluster --name "$CLUSTER" --wait 120s >/dev/null 2>&1
  CREATED=1
  kind get kubeconfig --name "$CLUSTER" > "$KUBECONFIG"
  kubectl --context "$CTX" -n kube-system create configmap "$OWNER_MARK" --from-literal=by=ci/agent-relay/okta-e2e/kind.sh >/dev/null
fi
kubectl --context "$CTX" delete namespace "$NS" --ignore-not-found --wait=true >/dev/null
kubectl --context "$CTX" create namespace "$NS" >/dev/null
ok "kind cluster $CLUSTER ready"

# An install's Secret. selfhost-encryption-key and SUMMARY_MASTER_KEYS exist
# ONLY in the cluster here: the local secret-files folder is absent, as on a
# second admin's machine.
seed_secret() {
  k delete secret "$SECRET" --ignore-not-found >/dev/null
  k create secret generic "$SECRET" \
    --from-literal=selfhost-encryption-key="$(openssl rand -hex 32)" \
    --from-literal=SUMMARY_MASTER_KEYS="k1:$(openssl rand -hex 32)" \
    --from-literal=selfhost-bootstrap-token="$(openssl rand -hex 32)" \
    --from-literal=database-url='postgres://x:y@db/relaycontrol?sslmode=verify-full' >/dev/null
  k get secret "$SECRET" -o json | jq -S '.data' > "$WORK/seed.json"
}
others() { k get secret "$SECRET" -o json | jq -S '.data | del(.["oidc-client-secret"])'; }
key_value() { k get secret "$SECRET" -o json | jq -r --arg k "$1" '.data[$k] // empty | @base64d'; }

# --- mock Okta ---------------------------------------------------------------
REAL_HOME="$HOME"
export HOME="$WORK/home"; mkdir -p "$HOME"   # okta-setup.sh writes ~/.agent-relay-install
MOCK_TOKEN="mock-$(openssl rand -hex 8)"
MOCK_SECRET="mock-client-$(openssl rand -hex 16)"
MOCK_GROUP="Agent Relay Users"
MOCK_TOKEN="$MOCK_TOKEN" MOCK_CLIENT_SECRET="$MOCK_SECRET" MOCK_GROUP="$MOCK_GROUP" \
  python3 -I "$HERE/mock_okta.py" "$WORK/mock.port" "$WORK/mock.log" & MOCK_PID=$!
for _ in $(seq 50); do [ -s "$WORK/mock.port" ] && break; sleep 0.1; done
MOCK="http://127.0.0.1:$(cat "$WORK/mock.port")"
mock_calls() { [ -f "$WORK/mock.log" ] && wc -l < "$WORK/mock.log" | tr -d ' ' || echo 0; }

run_setup() { # token kubeconfig-context -> output in $WORK/setup.out, exit status returned
  local token="$1"; shift
  printf '%s\n' "$token" | env OKTA_ORG="$MOCK" APP_DOMAIN=relay.okta-e2e.example \
    OKTA_GROUP="$MOCK_GROUP" ALLOWED_DOMAIN=okta-e2e.example "$@" \
    bash "$WORK/okta-setup.sh" > "$WORK/setup.out" 2>&1
}

# 1. Missing Secret: refuses before reading the token, nothing reaches Okta.
k delete secret "$SECRET" --ignore-not-found >/dev/null
if run_setup "$MOCK_TOKEN"; then fail "okta-setup.sh ran without the Secret"; fi
grep -q "no Secret $SECRET" "$WORK/setup.out" || fail "missing-Secret message: $(tail -2 "$WORK/setup.out")"
[ "$(mock_calls)" = 0 ] || fail "okta-setup.sh called Okta although the Secret is missing"
ok "missing Secret: refused before any Okta call"

# 2. kubectl can read but not patch the Secret: the server dry run refuses,
# still before any Okta call.
seed_secret
k create serviceaccount okta-e2e-reader >/dev/null
k create role secret-reader --verb=get,list --resource=secrets >/dev/null
k create rolebinding okta-e2e-reader --role=secret-reader --serviceaccount="$NS:okta-e2e-reader" >/dev/null
RO_TOKEN="$(k create token okta-e2e-reader)"
kubectl config set-credentials okta-e2e-reader --token="$RO_TOKEN" >/dev/null
kubectl config set-context okta-e2e-ro --cluster="kind-$CLUSTER" --user=okta-e2e-reader >/dev/null
kubectl config use-context okta-e2e-ro >/dev/null
if run_setup "$MOCK_TOKEN"; then fail "okta-setup.sh ran without patch rights"; fi
grep -q "dry run failed" "$WORK/setup.out" || fail "read-only message: $(tail -2 "$WORK/setup.out")"
[ "$(mock_calls)" = 0 ] || fail "okta-setup.sh called Okta without patch rights"
kubectl config use-context "$CTX" >/dev/null
ok "read-only kubectl: server dry run refused before any Okta call"

# 3. The real run: one key added, every other key byte-for-byte unchanged.
run_setup "$MOCK_TOKEN" || fail "okta-setup.sh failed: $(tail -5 "$WORK/setup.out")"
grep -q "client secret stored in Secret $SECRET" "$WORK/setup.out" || fail "no success line: $(tail -3 "$WORK/setup.out")"
grep -q 'Then run the helm upgrade' "$WORK/setup.out" || fail "the values for step 2 were not printed"
cp "$WORK/setup.out" "$WORK/setup.first.out"
[ "$(others)" = "$(cat "$WORK/seed.json")" ] || fail "other keys changed"
[ "$(key_value oidc-client-secret)" = "$MOCK_SECRET" ] || fail "oidc-client-secret is not the app's secret"
ok "merge patch set oidc-client-secret; the 4 cluster-only keys are unchanged"
if grep -q -e "$MOCK_SECRET" -e "$MOCK_TOKEN" "$WORK/setup.out"; then fail "token or client secret printed"; fi
ok "neither the token nor the client secret was printed"
[ "$(stat -c %a "$HOME/.agent-relay-install/secret-files/$SECRET/oidc-client-secret" 2>/dev/null ||
     stat -f %Lp "$HOME/.agent-relay-install/secret-files/$SECRET/oidc-client-secret")" = 600 ] || fail "backup copy is not 0600"
ok "backup copy written 0600"
curl -fsS -H "Authorization: SSWS $MOCK_TOKEN" "$MOCK/state" > "$WORK/state.json"  # mock-only token
jq -e '.apps | length == 1' "$WORK/state.json" >/dev/null || fail "expected one app"
jq -e '.apps[0].settings.oauthClient.redirect_uris == ["https://relay.okta-e2e.example/login/oidc/callback"]' \
  "$WORK/state.json" >/dev/null || fail "wrong redirect URI"
jq -e '.assigned == [{"app": .apps[0].id, "group": "00gmockgroup"}]' "$WORK/state.json" >/dev/null || fail "group not assigned"
jq -e 'map(select(.path != "/.well-known/openid-configuration")) | all(.auth)' -s "$WORK/mock.log" >/dev/null || fail "an Okta call went without the token"
ok "app created with the callback redirect and the group assigned"

# 4. A second run refuses (active "Agent Relay" app exists), and changes nothing.
before_calls=$(mock_calls)
if run_setup "$MOCK_TOKEN"; then fail "second run succeeded"; fi
grep -q 'already exists' "$WORK/setup.out" || fail "second-run message: $(tail -2 "$WORK/setup.out")"
[ "$(jq -s "[.[$before_calls:][] | select(.method != \"GET\")] | length" "$WORK/mock.log")" = 0 ] || fail "second run wrote to Okta"
[ "$(key_value oidc-client-secret)" = "$MOCK_SECRET" ] || fail "second run changed the stored secret"
ok "second run refused; nothing written"

# 5. The guide's console steps (okta-sso.md step 1, "Prefer the Okta console?"),
# run exactly as published (extracted above), from a folder with a settings.sh.
seed_secret
mkdir -p "$HOME/.agent-relay-install/secret-files/$SECRET" "$WORK/install"
: > "$WORK/install/settings.sh"
CONSOLE_SECRET="console-$(openssl rand -hex 16)"
( cd "$WORK/install" && printf '%s\n' "$CONSOLE_SECRET" | env -u NAMESPACE bash "$WORK/guide-console.sh" ) > "$WORK/console.out" 2>&1 ||
  fail "console steps failed: $(tail -3 "$WORK/console.out")"
[ "$(others)" = "$(cat "$WORK/seed.json")" ] || fail "console steps changed other keys"
[ "$(key_value oidc-client-secret)" = "$CONSOLE_SECRET" ] || fail "console steps stored the wrong value"
if grep -q "$CONSOLE_SECRET" "$WORK/console.out"; then fail "console steps printed the secret"; fi
grep -q '"oidc-client-secret"' "$WORK/console.out" || fail "console steps did not list the new key"
[ -z "$(find "${TMPDIR:-/tmp}" -maxdepth 1 -newer "$WORK/guide-console.sh" -name 'tmp.*' -user "$(id -u)" -exec grep -l "$(printf '%s' "$CONSOLE_SECRET" | base64)" {} + 2>/dev/null)" ] ||
  fail "console steps left the patch file behind"
ok "guide console steps (as published): one-key merge patch, other keys unchanged, nothing printed or left behind"

# 6. The guide's "turn it off", as published: JSON-patch remove of just that
# key, then the backup copy.
( cd "$WORK/install" && env -u NAMESPACE bash "$WORK/guide-off.sh" ) > "$WORK/off.out" 2>&1 ||
  fail "turn-off steps failed: $(tail -3 "$WORK/off.out")"
[ -z "$(key_value oidc-client-secret)" ] || fail "key still present"
[ "$(k get secret "$SECRET" -o json | jq -S .data)" = "$(cat "$WORK/seed.json")" ] || fail "remove changed other keys"
[ ! -e "$HOME/.agent-relay-install/secret-files/$SECRET/oidc-client-secret" ] || fail "backup copy not deleted"
ok "guide turn-off (as published): JSON-patch remove dropped only oidc-client-secret, then the backup"

# --- chart -------------------------------------------------------------------
# The exact lines okta-setup.sh printed, applied as the guide's step 2 says, on
# top of the chart's minimal CI values (password sign-in on).
values_from_output() { # setup output -> JSON values overlay
  python3 -I - "$1" <<'EOF'
import json, re, sys
out = open(sys.argv[1]).read()
get = lambda k: re.search(r"^\s+" + k + r": (.+?)\s*(#.*)?$", out, re.M).group(1)
lst = lambda v: [x.strip() for x in v.strip("[]").split(",") if x.strip()]
print(json.dumps({
  "dashboardUrl": "https://relay.okta-e2e.example/",
  "secretKeys": {"oidcClientSecret": get("oidcClientSecret")},
  "auth": {"password": {"enabled": True},
           "oidc": {"issuer": get("issuer"), "clientId": get("clientId"),
                    "allowedDomains": lst(get("allowedDomains")), "displayName": get("displayName"),
                    # Only the mock's issuer is http; the chart allows that for tests only.
                    **({"allowHttpIssuer": True} if get("issuer").startswith("http://") else {})},
           "autoJoinDomains": lst(get("autoJoinDomains"))}}))
EOF
}
values_from_output "$WORK/setup.first.out" > "$WORK/okta-values.json"
printf '%s\n' '{"dashboardUrl": "https://relay.okta-e2e.example/", "auth": {"password": {"enabled": true}}}' > "$WORK/off-values.json"
CHART=charts/relay-control
helm dependency build "$CHART" >/dev/null 2>&1 || true
helm template t "$CHART" -f "$CHART/ci/default-values.yaml" -f "$WORK/okta-values.json" > "$WORK/on.yaml" 2> "$WORK/on.err" ||
  fail "chart refused the printed values: $(tail -3 "$WORK/on.err")"
for want in "SELFHOST_OIDC_ISSUER" "SELFHOST_OIDC_CLIENT_ID" "SELFHOST_OIDC_DISPLAY_NAME" "SELFHOST_OIDC_CLIENT_SECRET_FILE"; do
  grep -q "$want" "$WORK/on.yaml" || fail "rendered chart lacks $want"
done
grep -q "\"$MOCK\"" "$WORK/on.yaml" || fail "rendered issuer is not the one okta-setup.sh printed"
grep -q 'okta-e2e.example' "$WORK/on.yaml" || fail "allowed/auto-join domain not rendered"
grep -q 'key: "oidc-client-secret"' "$WORK/on.yaml" || fail "client secret not mounted from key oidc-client-secret"
ok "chart: the printed values render OIDC env and mount oidc-client-secret"
helm template t "$CHART" -f "$CHART/ci/default-values.yaml" -f "$WORK/off-values.json" > "$WORK/off.yaml" 2> "$WORK/off.err" ||
  fail "chart refused the turn-off values: $(tail -3 "$WORK/off.err")"
if grep -q -e SELFHOST_OIDC -e oidc-client-secret "$WORK/off.yaml"; then fail "turn-off values still render OIDC"; fi
ok "chart: with oidc, autoJoinDomains and oidcClientSecret removed, nothing OIDC renders"
jq '.secretKeys = {"oidcClientSecret": "oidc-client-secret"} | del(.auth.oidc)' "$WORK/okta-values.json" > "$WORK/half.json"
if half_out="$(helm template t "$CHART" -f "$CHART/ci/default-values.yaml" -f "$WORK/half.json" 2>&1)"; then
  fail "chart accepted oidcClientSecret without auth.oidc (the guide says to remove both)"
fi
grep -q 'secretKeys.oidcClientSecret is set but auth.oidc.issuer is empty' <<<"$half_out" ||
  fail "chart refused for another reason: $(tail -2 <<<"$half_out")"
ok "chart: oidcClientSecret left behind without oidc: is refused, as the guide warns"

# --- live Okta -----------------------------------------------------------------
if [ -z "${OKTA_LIVE_ORG:-}" ] || [ -z "${OKTA_TOKEN_CMD:-}" ]; then
  echo "# live phase skipped (set OKTA_LIVE_ORG and OKTA_TOKEN_CMD)"
  echo "1..$pass"; exit 0
fi
ORG="${OKTA_LIVE_ORG%/}"
[[ "$ORG" =~ ^https://[^/?#@]+$ ]] || fail "OKTA_LIVE_ORG must be https://<org host> (the API token is never sent over plain http)"
RUN_ID="okta-e2e-$(date +%Y%m%d%H%M%S)-$(openssl rand -hex 3)"
LCFG="$WORK/live-curl.cfg"
( umask 077
  { printf 'header = "Authorization: SSWS '; HOME="$REAL_HOME" eval "$OKTA_TOKEN_CMD" | tr -d '\r\n'; printf '"\n'; } > "$LCFG" )
[ "$(wc -c < "$LCFG")" -gt 40 ] || fail "OKTA_TOKEN_CMD returned nothing"
live() { curl -fsS -K "$LCFG" -H 'Accept: application/json' -H 'Content-Type: application/json' "$@"; }
live "$ORG/api/v1/users/me" >/dev/null || fail "the Okta token was refused by $ORG"
ok "live: token accepted by $ORG"

# okta-setup.sh refuses while ANY active "Agent Relay" app exists; never touch one we did not create.
pre="$(live -G "$ORG/api/v1/apps" --data-urlencode 'q=Agent Relay' --data-urlencode limit=200 |
  jq -r '[.[] | select(.label == "Agent Relay" and .status == "ACTIVE")] | map(.id) | join(" ")')"
[ -z "$pre" ] || fail "an active Okta app labelled \"Agent Relay\" already exists in $ORG ($pre); okta-setup.sh would refuse. Not touching it."

GROUP_JSON="$(jq -n --arg n "$RUN_ID" '{profile: {name: $n, description: "agent-relay okta-e2e; safe to delete"}}' |
  live -X POST "$ORG/api/v1/groups" --data-binary @-)"
LGROUP_ID="$(jq -r .id <<<"$GROUP_JSON")"
LIVE_CLEANUP+=("live -X DELETE '$ORG/api/v1/groups/$LGROUP_ID' >/dev/null && echo '# live cleanup: deleted group $RUN_ID'")
ok "live: created throwaway group $RUN_ID"

seed_secret
rm -rf "$HOME/.agent-relay-install"
LIVE_DOMAIN="$RUN_ID.okta-e2e.invalid"
set +e
sed -n 's/^header = "Authorization: SSWS \(.*\)"$/\1/p' "$LCFG" | env OKTA_ORG="$ORG" APP_DOMAIN="$LIVE_DOMAIN" \
  OKTA_GROUP="$RUN_ID" ALLOWED_DOMAIN=okta-e2e.invalid bash "$WORK/okta-setup.sh" > "$WORK/live.out" 2>&1
rc=$?
set -e
LAPP_ID="$(sed -n 's/^app created: \([^ ]*\) .*/\1/p' "$WORK/live.out")"
if [ -n "$LAPP_ID" ]; then
  LIVE_CLEANUP=("live -X POST '$ORG/api/v1/apps/$LAPP_ID/lifecycle/deactivate' >/dev/null && live -X DELETE '$ORG/api/v1/apps/$LAPP_ID' >/dev/null && echo '# live cleanup: deactivated and deleted app $LAPP_ID'" ${LIVE_CLEANUP[@]+"${LIVE_CLEANUP[@]}"})
fi
[ "$rc" = 0 ] || fail "okta-setup.sh failed against $ORG: $(tail -4 "$WORK/live.out")"
[ -n "$LAPP_ID" ] || fail "no app id in the output"
if grep -q -F -f <(sed -n 's/^header = "Authorization: SSWS \(.*\)"$/\1/p' "$LCFG") "$WORK/live.out"; then fail "token printed"; fi
ok "live: okta-setup.sh created app $LAPP_ID and stored the secret"

[ "$(others)" = "$(cat "$WORK/seed.json")" ] || fail "live run changed other keys"
ok "live: the 4 cluster-only keys are unchanged"
app="$(live "$ORG/api/v1/apps/$LAPP_ID")"
jq -e --arg r "https://$LIVE_DOMAIN/login/oidc/callback" '.settings.oauthClient.redirect_uris == [$r]
  and .settings.oauthClient.grant_types == ["authorization_code"] and .signOnMode == "OPENID_CONNECT"
  and .status == "ACTIVE"' <<<"$app" >/dev/null || fail "app settings differ from the guide"
ok "live: app is an active OIDC web app with only the callback redirect"
live "$ORG/api/v1/apps/$LAPP_ID/groups" | jq -e --arg g "$LGROUP_ID" 'map(.id) == [$g]' >/dev/null ||
  fail "group not (only) assigned"
ok "live: exactly the throwaway group is assigned"
live "$ORG/api/v1/apps/$LAPP_ID/credentials/secrets" |
  jq -jr '[.[] | select(.status == "ACTIVE")][0].client_secret' > "$WORK/okta-secret"
cmp -s <(key_value oidc-client-secret | tr -d '\n') <(tr -d '\n' < "$WORK/okta-secret") ||
  fail "the Secret does not hold the app's active client secret"
rm -f "$WORK/okta-secret"
ok "live: Secret oidc-client-secret equals the app's active client secret (compared, not printed)"
cid="$(jq -r .credentials.oauthClient.client_id <<<"$app")"
issuer="$(sed -n 's/^      issuer: //p' "$WORK/live.out")"
[ "$issuer" = "$ORG" ] || fail "printed issuer $issuer is not the org issuer"
curl -fsS "$issuer/.well-known/openid-configuration" | jq -e --arg i "$issuer" '.issuer == $i' >/dev/null ||
  fail "issuer discovery mismatch"
auth_code() { curl -s -o /dev/null -w '%{http_code}' -G "$issuer/oauth2/v1/authorize" --data-urlencode "client_id=$cid" \
  --data-urlencode "redirect_uri=$1" --data-urlencode response_type=code --data-urlencode 'scope=openid email profile' \
  --data-urlencode state=s --data-urlencode nonce=n; }
good="$(auth_code "https://$LIVE_DOMAIN/login/oidc/callback")"; bad="$(auth_code "https://evil.invalid/login/oidc/callback")"
[ "$good" = 200 ] && [ "$bad" = 400 ] || fail "authorize: registered redirect $good (want 200), other redirect $bad (want 400)"
ok "live: issuer discovery matches; authorize accepts only the registered redirect"
values_from_output "$WORK/live.out" | sed "s#relay.okta-e2e.example#$LIVE_DOMAIN#" > "$WORK/live-values.json"
helm template t "$CHART" -f "$CHART/ci/default-values.yaml" -f "$WORK/live-values.json" > "$WORK/live.yaml" ||
  fail "chart refused the live values"
grep -q "\"$cid\"" "$WORK/live.yaml" || fail "live client id not rendered"
ok "live: chart renders the printed live values"
echo "1..$pass"
