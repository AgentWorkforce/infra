#!/usr/bin/env bash
# Real browser sign-in through Okta on the local Kind stack (make local-up).
#
#   OKTA_LIVE_ORG=https://<org>.okta.com \
#   OKTA_TOKEN_CMD='op read --account <acct> "op://<vault>/<item>/password"' \
#   PLAYWRIGHT_PYTHON=/path/to/venv/bin/python \
#     ci/agent-relay/okta-e2e/browser.sh
#
# Creates, in the Okta org, only throwaway objects named okta-e2e-<run>:
#   - a group, and three users with passwords (no email is sent):
#       member     in the group, allowed email domain   -> joins as a member
#       outsider   NOT in the group, allowed domain     -> Okta refuses
#       otherdom   in the group, other email domain     -> Control refuses
#   - an OIDC web app shaped exactly like okta-setup.sh's (label
#     "Agent Relay e2e <run>", so it never collides with a real "Agent Relay"
#     app), redirect https://relay.kind.agentrelay.com/login/oidc/callback;
#   - an authentication policy for that app: password only. New apps
#     otherwise get the org default, which requires two factors and can't run
#     unattended. The guide's note on this is unchanged.
# It points the local stack at that app (make local-oidc), checks login-config,
# and drives "Continue with Okta" in Chromium (browser_signin.py) for each user.
# On exit, also on failure, it deletes the app, policy, users and group, and
# restores the stack's previous OIDC setting (KEEP_OIDC=1 leaves it).
#
# make local-oidc and the restore re-run the stack's "up": export the same
# LOCAL_RELAYCAST_BACKEND the stack was created with (it is not remembered).
#
# The token goes from OKTA_TOKEN_CMD into a 0600 curl config; the client secret
# and user passwords go to 0600 files or stdin. None is printed or put on argv.
set -euo pipefail
cd "$(dirname "$0")/../../.."
ROOT="$PWD"
HERE="$ROOT/ci/agent-relay/okta-e2e"
: "${OKTA_LIVE_ORG:?set OKTA_LIVE_ORG}" "${OKTA_TOKEN_CMD:?set OKTA_TOKEN_CMD}"
PY="${PLAYWRIGHT_PYTHON:-python3}"
ORG="${OKTA_LIVE_ORG%/}"
[[ "$ORG" =~ ^https://[^/?#@]+$ ]] || { echo "OKTA_LIVE_ORG must be https://<org host> (the API token is never sent over plain http)" >&2; exit 1; }
SITE=https://relay.kind.agentrelay.com
DOMAIN="${OKTA_E2E_DOMAIN:-example.com}"
STATE="$ROOT/.kind/local"
[ -f "$STATE/kubeconfig" ] || { echo "no local stack in this checkout: run make local-up first" >&2; exit 1; }
"$PY" -c 'import playwright' 2>/dev/null || { echo "$PY has no playwright (set PLAYWRIGHT_PYTHON)" >&2; exit 1; }
RUN_ID="okta-e2e-$(date +%Y%m%d%H%M%S)-$(openssl rand -hex 3)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ar-okta-browser.XXXXXX")"; chmod 700 "$WORK"
# Screenshots outlive the run (they hold no credentials); $WORK is removed on exit.
EVIDENCE="${EVIDENCE_DIR:-$STATE/okta-e2e-evidence/$RUN_ID}"; mkdir -p "$EVIDENCE"
pass=0
ok() { pass=$((pass + 1)); printf 'ok %d - %s\n' "$pass" "$*"; }
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
CLEANUP=()
OIDC_FILE="$STATE/google-oidc.json"
cleanup() {
  local rc=$? i
  for ((i = ${#CLEANUP[@]} - 1; i >= 0; i--)); do
    eval "${CLEANUP[$i]}" || {
      # The step text holds only URLs and object IDs, never the token.
      echo "not ok - cleanup step failed: ${CLEANUP[$i]} (run $RUN_ID: in $ORG remove any app labelled \"Agent Relay e2e $RUN_ID\", and the group, users and authentication policy named $RUN_ID*)" >&2
      [ "$rc" != 0 ] || rc=1; }
  done
  rm -rf "$WORK"
  exit "$rc"
}
trap cleanup EXIT

CFG="$WORK/curl.cfg"
( umask 077; { printf 'header = "Authorization: SSWS '; eval "$OKTA_TOKEN_CMD" | tr -d '\r\n'; printf '"\n'; } > "$CFG" )
[ "$(wc -c < "$CFG")" -gt 40 ] || fail "OKTA_TOKEN_CMD returned nothing"
okta() { curl -fsS -K "$CFG" -H 'Accept: application/json' -H 'Content-Type: application/json' "$@"; }
okta "$ORG/api/v1/users/me" >/dev/null || fail "the Okta token was refused by $ORG"
ok "token accepted by $ORG (run $RUN_ID)"

# --- Okta objects ---------------------------------------------------------------
GROUP_ID="$(jq -n --arg n "$RUN_ID" '{profile: {name: $n, description: "agent-relay okta-e2e; safe to delete"}}' |
  okta -X POST "$ORG/api/v1/groups" --data-binary @- | jq -r .id)"
CLEANUP+=("okta -X DELETE '$ORG/api/v1/groups/$GROUP_ID' >/dev/null && echo '# cleanup: deleted group $RUN_ID'")

new_user() { # name domain in-group -> user id; password in $WORK/<name>.pw
  local name="$1" email="$RUN_ID-$1@$2" groups=()
  ( umask 077; printf 'Ae2e!%s' "$(openssl rand -hex 16)" > "$WORK/$name.pw" )
  [ "$3" = yes ] && groups=("$GROUP_ID")
  local id
  id="$(jq -n --arg e "$email" --arg n "$name" --rawfile p "$WORK/$name.pw" --args '{
      profile: {firstName: "okta-e2e", lastName: $n, email: $e, login: $e},
      credentials: {password: {value: $p}}, groupIds: $ARGS.positional}' "${groups[@]}" |
    okta -X POST "$ORG/api/v1/users?activate=true" --data-binary @- | jq -r .id)"
  [ -n "$id" ] && [ "$id" != null ] || return 1
  CLEANUP+=("okta -X POST '$ORG/api/v1/users/$id/lifecycle/deactivate' >/dev/null; okta -X DELETE '$ORG/api/v1/users/$id' >/dev/null && echo '# cleanup: deleted user $email'")
  printf '%s %s\n' "$id" "$email" > "$WORK/$name.user"
}
new_user member "$DOMAIN" yes || fail "could not create the member user"
new_user outsider "$DOMAIN" no || fail "could not create the outsider user"
new_user otherdom "other-$DOMAIN" yes || fail "could not create the other-domain user"
ok "created group and 3 users (member, outsider, otherdom)"

# The app, exactly as okta-setup.sh creates it, under a unique label.
APP="$(jq -n --arg d "${SITE#https://}" --arg l "Agent Relay e2e $RUN_ID" '{
  name: "oidc_client", label: $l, signOnMode: "OPENID_CONNECT",
  credentials: {oauthClient: {token_endpoint_auth_method: "client_secret_basic"}},
  settings: {oauthClient: {
    client_uri: ("https://" + $d),
    redirect_uris: [("https://" + $d + "/login/oidc/callback")],
    response_types: ["code"], grant_types: ["authorization_code"],
    application_type: "web", consent_method: "TRUSTED"}}}' |
  okta -X POST "$ORG/api/v1/apps" --data-binary @-)"
APP_ID="$(jq -r .id <<<"$APP")"
CLIENT_ID="$(jq -r .credentials.oauthClient.client_id <<<"$APP")"
( umask 077; jq -jr .credentials.oauthClient.client_secret <<<"$APP" > "$WORK/client-secret" ); unset APP
POLICY_ID=
delete_app_and_policy() { # the policy can only go once no app uses it; fails if either remains
  okta -X POST "$ORG/api/v1/apps/$APP_ID/lifecycle/deactivate" >/dev/null || true
  okta -X DELETE "$ORG/api/v1/apps/$APP_ID" >/dev/null ||
    { echo "not ok - could not delete Okta app $APP_ID (policy ${POLICY_ID:-none} left with it)" >&2; return 1; }
  echo "# cleanup: deleted app $APP_ID"
  [ -n "$POLICY_ID" ] || return 0
  okta -X DELETE "$ORG/api/v1/policies/$POLICY_ID" >/dev/null ||
    { echo "not ok - could not delete Okta policy $POLICY_ID" >&2; return 1; }
  echo "# cleanup: deleted policy $RUN_ID"
}
CLEANUP+=("delete_app_and_policy")
okta -X PUT "$ORG/api/v1/apps/$APP_ID/groups/$GROUP_ID" --data-binary '{}' >/dev/null
ok "created app $APP_ID (as okta-setup.sh does) and assigned the group"

POLICY_ID="$(jq -n --arg n "$RUN_ID" '{type: "ACCESS_POLICY", name: $n, description: "agent-relay okta-e2e; safe to delete", status: "ACTIVE"}' |
  okta -X POST "$ORG/api/v1/policies" --data-binary @- | jq -r .id)"
jq -n '{name: "password only", type: "ACCESS_POLICY", priority: 1, actions: {appSignOn: {access: "ALLOW",
    verificationMethod: {type: "ASSURANCE", factorMode: "1FA", reauthenticateIn: "PT0S",
      constraints: [{knowledge: {types: ["password"]}}]}}}}' |
  okta -X POST "$ORG/api/v1/policies/$POLICY_ID/rules" --data-binary @- >/dev/null
okta -X PUT "$ORG/api/v1/apps/$APP_ID/policies/$POLICY_ID" >/dev/null
ok "app uses a password-only authentication policy (test users have no second factor)"

# --- the local stack ---------------------------------------------------------------
if [ -f "$OIDC_FILE" ]; then cp -p "$OIDC_FILE" "$WORK/oidc.prev"; fi
restore_oidc() {
  [ "${KEEP_OIDC:-0}" = 1 ] && { echo "# KEEP_OIDC=1: the stack still points at the deleted app"; return 0; }
  if [ -f "$WORK/oidc.prev" ]; then cp -p "$WORK/oidc.prev" "$OIDC_FILE"; else rm -f "$OIDC_FILE"; fi
  local log="$STATE/okta-e2e-restore.log"
  if make -s local-up > "$log" 2>&1; then
    echo "# cleanup: local stack OIDC setting restored"; rm -f "$log"
  else
    # The stack may still point at the test app, which is deleted next: fail
    # the run and keep the log (outside $WORK, which is removed).
    echo "not ok - restoring the stack's OIDC setting failed; log kept at $log; rerun make local-up" >&2
    tail -5 "$log" >&2
    return 1
  fi
}
CLEANUP+=("restore_oidc")
jq -n --arg i "$ORG" --arg c "$CLIENT_ID" --rawfile s "$WORK/client-secret" \
  '{issuer: $i, client_id: $c, client_secret: $s, display_name: "Okta"}' |
  LOCAL_OIDC_ALLOWED_DOMAINS="$DOMAIN" make -s local-oidc > "$WORK/oidc.log" 2>&1 ||
  fail "make local-oidc failed: $(tail -5 "$WORK/oidc.log")"
rm -f "$WORK/client-secret"
if grep -q -F -f <(jq -r .client_secret "$OIDC_FILE") "$WORK/oidc.log"; then fail "client secret printed by local-oidc"; fi
ok "local stack reconciled with the Okta app (allowed domain $DOMAIN)"

EDGE="${LOCAL_EDGE:-127.0.0.1}"
KCTL=(kubectl --kubeconfig "$STATE/kubeconfig" -n agent-relay)
cfg=
for _ in $(seq 36); do  # Control may still be rolling out (or serving the previous provider)
  cfg="$(curl -fsS -k --resolve "relay.kind.agentrelay.com:443:$EDGE" "$SITE/cloud/api/v1/auth/login-config" 2>/dev/null)" &&
    jq -e '.oidc.displayName == "Okta"' <<<"$cfg" >/dev/null && break
  sleep 5
done
if ! jq -e '.oidc.displayName == "Okta"' <<<"${cfg:-null}" >/dev/null 2>&1; then
  "${KCTL[@]}" get pods -l app.kubernetes.io/name=relay-control -o wide >&2 || true
  "${KCTL[@]}" logs deployment/relay-control --tail=25 2>&1 | grep -v -i -e secret -e token >&2 || true
  fail "login-config never offered Okta: ${cfg:-no response}"
fi
# Control answering is not the whole site: the dashboard may still be rolling
# out after the reconcile.
# One name at a time: older kubectl clients need a resource name.
for d in $("${KCTL[@]}" get deployments -o name); do
  "${KCTL[@]}" rollout status "$d" --timeout=300s >/dev/null || {
    "${KCTL[@]}" get deployments,pods -o wide >&2 || true
    fail "$d in agent-relay did not finish rolling out"; }
done
ok "login-config offers Okta ($(jq -c '{methods, oidc}' <<<"$cfg"))"

# --- browser -------------------------------------------------------------------------
# Chromium skips certificate checks only for the local edge's own keys (the
# Kind CA and its leaf); Okta and every other host keep full TLS checks.
spki() { openssl x509 -in "$1" -noout -pubkey | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64; }
PINS="$(spki "$STATE/ca.crt"),$(spki "$STATE/tls.crt")"
( umask 077
  jq -n --arg site "$SITE" --arg edge "$EDGE" --arg pins "$PINS" --arg allowed "$DOMAIN" \
    --arg me "$(cut -d' ' -f2 "$WORK/member.user")" --rawfile mp "$WORK/member.pw" \
    --arg oe "$(cut -d' ' -f2 "$WORK/outsider.user")" --rawfile op "$WORK/outsider.pw" \
    --arg de "$(cut -d' ' -f2 "$WORK/otherdom.user")" --rawfile dp "$WORK/otherdom.pw" \
    '{site: $site, edge: $edge, spki: $pins, allowedDomain: $allowed, cases: [
       {name: "member", email: $me, password: $mp, expect: "member"},
       {name: "outsider", email: $oe, password: $op, expect: "okta_refused"},
       {name: "otherdom", email: $de, password: $dp, expect: "control_refused"}]}' > "$WORK/cases.json" )
set +e
"$PY" -I "$HERE/browser_signin.py" "$WORK/cases.json" "$EVIDENCE" > "$WORK/browser.out" 2> "$WORK/browser.err"
brc=$?
set -e
rm -f "$WORK/cases.json" "$WORK"/*.pw
while read -r line; do
  name="$(jq -r .case <<<"$line")"
  if jq -e .pass <<<"$line" >/dev/null; then ok "browser: $name -> $(jq -c 'del(.case, .pass)' <<<"$line")"
  else echo "not ok - browser: $name -> $(jq -c 'del(.case, .pass)' <<<"$line")" >&2; fi
done < "$WORK/browser.out"
[ "$brc" = 0 ] || fail "browser cases failed (screenshots: $EVIDENCE) $(tail -3 "$WORK/browser.err")"
echo "# screenshots: $EVIDENCE"
echo "1..$pass"
