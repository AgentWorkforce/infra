#!/usr/bin/env bash
# 06  ADDS OKTA SIGN-IN (password sign-in stays on beside it).
#   1 checks the issuer from this laptop AND from the relay-control pod (the
#     token exchange runs in the cluster, so egress to Okta must work)
#   2 gets an Okta app:
#       OKTA_MODE=api      creates it via the Okta API (asks for an API token, silently)
#       OKTA_MODE=console  their admin creates it in the console; you paste the
#                          client ID, and the client secret silently
#   3 stores the client secret as ONE key (oidc-client-secret) in Secret
#     agent-relay-secrets with a merge patch. (The public okta-setup.sh rebuilds
#     the whole Secret from ~/.agent-relay-install and would DROP keys that
#     configure-rds.sh left only in the cluster; never use it on this install.)
#   4 writes relay-control.auth.oidc / autoJoinDomains / secretKeys.oidcClientSecret
#     into VALUES (backup kept), so later 03-install.sh runs keep Okta
#   5 helm upgrade (same chart + files as 03), waits for relay-control, checks login-config
#
#   OKTA_MODE=console bash 06-okta.sh      (default: console)
#   OKTA_MODE=api bash 06-okta.sh          API mode. Options:
#       OKTA_APP_LABEL   app name in Okta (default "Agent Relay")
#       OKTA_EXISTING    r|d|q: answer for an app with that label left by an earlier
#                        run (reuse with a new client secret / delete it / stop)
#       OKTA_API_TOKEN_CMD  command printing the API token (else asked, hidden)
#   A normal run never deletes or deactivates an Okta client secret; retire old ones by hand
#   in the Okta console (README "Okta acceptance", rotation).
#   bash 06-okta.sh --off                  turn Okta off again: clears the whole auth.oidc
#                                          block + secretKeys.oidcClientSecret, render-checks,
#                                          upgrades, and proves login-config has no OIDC
# Every private temp file (API token, Secret patch) is removed on any exit.
# A changed client secret restarts relay-control (it reads the secret only at start).
#
# Okta app settings if created by hand (console): OIDC "Web Application",
#   grant: Authorization Code; sign-in redirect URI: https://$DOMAIN/login/oidc/callback;
#   assignments: the group $OKTA_GROUP. Issuer: the org URL (https://<org>.okta.com).
source "$(dirname "$0")/lib.sh"
need kubectl helm jq curl python3
OFF=0; [[ "${1:-}" == --off ]] && OFF=1
MODE="${OKTA_MODE:-console}"
sum16() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -c1-16; }
placeholder "$OKTA_ORG" && die "set OKTA_ORG in env.sh"
OKTA_ORG="${OKTA_ORG%/}"; ISS="${OKTA_ISSUER:-$OKTA_ORG}"; ISS="${ISS%/}"
REDIRECT="https://$DOMAIN/login/oidc/callback"
mkdir -p "$EVID"
# Backups of VALUES: the first-ever one is kept forever (never overwritten by a
# later or failed run); each run also keeps its own, which its failures restore.
[[ -e "$VALUES.okta.bak" ]] || cp "$VALUES" "$VALUES.okta.bak"
RUNBAK="$VALUES.okta.$RUN_TS-$$.bak"
# The backup appears only when complete (copy to a temp name, verify, rename),
# so the exit handler can never restore a partial copy over VALUES.
make_runbak() {
  cp "$VALUES" "$RUNBAK.part" && cmp -s "$VALUES" "$RUNBAK.part" && mv -f "$RUNBAK.part" "$RUNBAK" \
    || { rm -f "$RUNBAK.part"; die "could not back up $VALUES; nothing changed"; }
}
# Rollback for BOTH flows (on and --off), registered before either edits VALUES:
# any exit before helm upgrade succeeds puts VALUES back from this run's backup;
# once the upgrade succeeded (OKTA_VALUES_APPLIED=1) VALUES is kept.
on_exit '[[ "${OKTA_VALUES_APPLIED:-0}" == 1 || ! -f "$RUNBAK" ]] || cp "$RUNBAK" "$VALUES"'

set_values() { # JSON list of [path[], value, raw?]
  SETTINGS="$1" python3 - "$VALUES" <<'PY'
import json, os, re, sys
path = sys.argv[1]; lines = open(path).read().split("\n")
KEY = lambda k: re.compile(r"^(\s*)" + re.escape(k) + r"\s*:(\s|$)")
def scalar(v, raw):
    if raw: return v
    if isinstance(v, bool): return "true" if v else "false"
    return json.dumps(v) if re.search(r"[:#{}\[\],&*!|>'\"%@`]|^\s|\s$", v) or v in ("", "true", "false", "null") else v
def set_path(keys, value, raw):
    start, end, parent = 0, len(lines), -1
    for depth, key in enumerate(keys):
        child, found, i = None, None, start
        while i < end:
            l = lines[i]; st = l.lstrip(" ")
            if not st or st.startswith("#"): i += 1; continue
            ind = len(l) - len(st)
            if ind <= parent: break
            if child is None: child = ind
            if ind == child and KEY(key).match(l): found = i; break
            i += 1
        if found is None:
            indent = child if child is not None else parent + 2
            ins = start if child is None else i
            while ins > start and (not lines[ins-1].strip() or lines[ins-1].lstrip().startswith("#")): ins -= 1
            new = []
            for d, k in enumerate(keys[depth:]):
                pad = " " * (indent + 2*d)
                new.append(pad + k + (": " + scalar(value, raw) if d == len(keys)-depth-1 else ":"))
            lines[ins:ins] = new; return True
        rest = lines[found].split(":", 1)[1].strip()
        if depth == len(keys) - 1:
            # replace the key and any block under it (incl. "- item" lists at the key's indent)
            j = found + 1
            while j < len(lines):
                l = lines[j]; st = l.lstrip(" "); ind = len(l) - len(st)
                if st and not st.startswith("#") and (ind < child or (ind == child and not st.startswith("- "))): break
                j += 1
            while j > found + 1 and (not lines[j-1].strip() or lines[j-1].lstrip().startswith("#")): j -= 1
            m = KEY(key).match(lines[found])
            lines[found:j] = [m.group(1) + key + ": " + scalar(value, raw)]
            return True
        if rest and not rest.startswith("#"):
            if rest in ("{}",):   # empty flow map: turn into a block
                lines[found] = lines[found].split(":", 1)[0] + ":"
            else:
                return False
        start, parent = found + 1, child
        j = start
        while j < len(lines):
            l = lines[j]; st = l.lstrip(" ")
            if st and not st.startswith("#") and len(l) - len(st) <= parent: break
            j += 1
        end = j
    return False
for keys, value, raw in json.loads(os.environ["SETTINGS"]):
    if not set_path(keys, value, raw): sys.exit("could not set " + ".".join(keys) + " (unusual YAML shape); edit VALUES by hand")
open(path, "w").write("\n".join(lines))
PY
}

# Render first (no cluster change); on any chart validation error put VALUES back.
render_or_restore() {
  local raw; raw="$(private_tmp)"   # raw capture stays private; evidence gets the redacted copy
  if ! helm_render_release 2> "$raw"; then
    redact < "$raw" > "$EVID/render.err"
    cp "$RUNBAK" "$VALUES"
    tail -n 5 "$EVID/render.err" | sed 's/^/    /'
    die "the chart rejects these values; VALUES restored from $RUNBAK, nothing applied"
  fi
  ok "chart $CHART_VERSION renders with the new values"
}
login_config() {
  # Through the Kubernetes API service proxy: no local port to collide with.
  local svc port
  svc="$({ k get svc -o name 2>/dev/null || true; } | sed 's#service/##' | grep -E '^relay-control$' | head -n1 || true)"
  [[ -n "$svc" ]] || die "no relay-control Service"
  port="$(k get svc "$svc" -o jsonpath='{.spec.ports[0].port}')"
  CFG=""
  for _ in $(seq 12); do
    CFG="$(kc get --raw "/api/v1/namespaces/$NAMESPACE/services/$svc:$port/proxy/cloud/api/v1/auth/login-config" 2>/dev/null || true)"
    jq -e '.methods' <<<"$CFG" >/dev/null 2>&1 && break; sleep 5
  done
  echo "$CFG" > "$EVID/login-config.json"
  info "login-config: $(jq -c '{methods, oidc}' <<<"$CFG" 2>/dev/null || echo "${CFG:0:200}")"
  jq -e '.methods | type == "array"' <<<"$CFG" >/dev/null 2>&1 \
    || { [[ "${OKTA_VALUES_APPLIED:-0}" == 1 ]] && verify_failed "no valid login-config from relay-control"; die "no valid login-config from relay-control (nothing can be concluded about Okta)"; }
}
upgrade_and_check() { # restart?  (1 = the client secret changed: relay-control reads it only at start)
  log "helm upgrade (chart $CHART_VERSION, same files as 03-install)"
  local raw urc; raw="$(private_tmp)"
  set +e; helm_upgrade_release > "$raw" 2>&1; urc=$?; set -e
  # The release runs with these values the moment helm returns 0: mark it before
  # anything else (evidence capture, logging) can fail, so VALUES is never restored.
  (( urc != 0 )) || OKTA_VALUES_APPLIED=1
  redact < "$raw" > "$EVID/helm-upgrade.txt" || { (( urc == 0 )) && verify_failed "could not write the upgrade evidence"; }
  (( urc == 0 )) || { tail -n 8 "$EVID/helm-upgrade.txt" | sed 's/^/    /'; die "helm upgrade failed (VALUES backup: $RUNBAK)"; }
  CTRL="$(k get deploy -o name | grep -E 'relay-control$' | head -n1)" || verify_failed "can't find relay-control"
  if [[ "${1:-0}" == 1 ]]; then
    k rollout restart "$CTRL" >/dev/null && info "restarted relay-control (it reads the client secret only at startup)" \
      || verify_failed "could not restart relay-control"
  fi
  k rollout status "$CTRL" --timeout=5m || verify_failed "relay-control did not finish rolling out"
  login_config
}
verify_failed() { die "settings applied (helm upgrade succeeded, VALUES keeps them); verification failed: $1. Rerun 07-verify.sh, or 06 to retry"; }

# Every relay-control auth.oidc field the chart validates without an issuer
# (chart 0.7.91 _helpers.tpl), plus the secret reference: all cleared together.
OFF_SETTINGS='[[["relay-control","auth","oidc","issuer"],"",false],[["relay-control","auth","oidc","clientId"],"",false],
  [["relay-control","auth","oidc","displayName"],"",false],[["relay-control","auth","oidc","allowedDomains"],"[]",true],
  [["relay-control","auth","oidc","scopes"],"[]",true],[["relay-control","auth","oidc","redirectUrl"],"",false],
  [["relay-control","auth","oidc","allowHttpIssuer"],"false",true],[["relay-control","secretKeys","oidcClientSecret"],"",false]]'
okta_api_init() {
# The API token lives only in a private curl config file, removed on any exit.
CFGF="$(private_tmp)"
if [[ -n "${OKTA_API_TOKEN_CMD:-}" ]]; then OKTA_TOKEN="$(eval "$OKTA_API_TOKEN_CMD")"
else read -rs -p '    Okta API token (Security > API > Tokens): ' OKTA_TOKEN; echo; fi
[[ -n "$OKTA_TOKEN" ]] || die "empty Okta API token"
printf 'header = "Authorization: SSWS %s"\n' "$OKTA_TOKEN" > "$CFGF"; unset OKTA_TOKEN
okta() { curl -fsS -K "$CFGF" -H 'Accept: application/json' -H 'Content-Type: application/json' "$@"; }
# Every page of a list (Okta paginates with Link: <...>; rel="next").
HDR="$(private_tmp)"; PG="$(private_tmp)"; ACC="$(private_tmp)"
okta_all() { # url -> one JSON array of every page; returns 1 on ANY error (never a partial list)
  local url="$1" n=0
  echo '[]' > "$ACC" || return 1
  while [[ -n "$url" ]]; do
    n=$((n + 1)); (( n <= 200 )) || { echo "too many pages" >&2; return 1; }
    okta -D "$HDR" "$url" > "$PG" || return 1
    jq -e 'type == "array"' "$PG" >/dev/null || return 1
    jq -s '.[0] + .[1]' "$ACC" "$PG" > "$PG.m" || return 1
    mv "$PG.m" "$ACC" || return 1
    url="$(tr -d '\r' < "$HDR" | grep -i '^link:' | tr ',' '\n' | grep 'rel="next"' | sed -E 's/.*<([^>]+)>.*/\1/' | head -n1)" || url=""
  done
  jq -e 'type == "array"' "$ACC" >/dev/null || return 1
  cat "$ACC" || return 1
}
okta "$OKTA_ORG/api/v1/users/me" >/dev/null || die "the Okta API refused the token"
}
if (( OFF )); then
  log "Turning Okta off (the whole auth.oidc block and its secret reference)"
  make_runbak
  set_values "$OFF_SETTINGS"
  redact < "$VALUES" | diff -u <(redact < "$RUNBAK") - | sed 's/^/    /' || true
  render_or_restore
  upgrade_and_check 0
  if jq -e '.oidc.displayName // empty' "$EVID/login-config.json" >/dev/null 2>&1; then die "login-config still shows OIDC"; fi
  ok "Okta off; password sign-in unchanged"
  info "auth.autoJoinDomains was left as it is (an independent policy); the oidc-client-secret Secret key is kept for a rollback"
  exit 0
fi

log "1. Issuer $ISS"
curl -fsS "$ISS/.well-known/openid-configuration" >/dev/null || die "no OpenID configuration at $ISS from this laptop"
ok "reachable from this laptop"
CTRL="$(k get deploy -o name | grep -E 'relay-control$' | head -n1)"
[[ -n "$CTRL" ]] || die "relay-control isn't deployed yet: finish 03-install first"
k exec "$CTRL" -- node -e "fetch(process.argv[1]+'/.well-known/openid-configuration').then(r=>process.exit(r.ok?0:1)).catch(e=>{console.error(String(e));process.exit(2)})" "$ISS" \
  && ok "reachable from relay-control" \
  || die "relay-control can't reach $ISS: sign-in would fail at the callback. Needs egress (NAT/proxy) to *.okta.com first."

log "2. Okta app ($MODE): every read-only check first, then the IdP changes"
make_runbak   # this run's backup, taken before any edit; every failure restores it
# Pre-check on a private COPY of VALUES: the real file is never left with a
# placeholder client ID if a later Okta step fails.
okta_values_precheck() { # clientId
  local real="$VALUES" copy; copy="$(private_tmp)"
  cp "$real" "$copy"; VALUES="$copy"
  if ! ( set_values "$(okta_settings "$1")" && helm_render_release ) 2>/dev/null; then
    VALUES="$real"; die "the chart rejects the Okta settings (pre-check on a copy; VALUES untouched, nothing changed in Okta)"
  fi
  VALUES="$real"; ok "pre-check: chart $CHART_VERSION renders with the Okta settings (copy; VALUES untouched)"
}
okta_settings() { jq -cn --arg iss "$ISS" --arg cid "$1" --arg dom "$ALLOWED_DOMAIN" '[
    [["relay-control","secretKeys","oidcClientSecret"], "oidc-client-secret", false],
    [["relay-control","auth","oidc","issuer"], $iss, false],
    [["relay-control","auth","oidc","clientId"], $cid, false],
    [["relay-control","auth","oidc","displayName"], "Okta", false],
    [["relay-control","auth","oidc","allowedDomains"], ("[" + $dom + "]"), true],
    [["relay-control","auth","autoJoinDomains"], ("[" + $dom + "]"), true] ]'; }
okta_values_render() { # clientId: write the Okta settings into VALUES and render-check them
  set_values "$(okta_settings "$1")"
  render_or_restore
}
if [[ "$MODE" == api ]]; then
  okta_api_init
  if [[ "$ISS" != "$OKTA_ORG" ]]; then
    [[ "$(okta "$OKTA_ORG/api/v1/authorizationServers/${ISS##*/oauth2/}/policies" 2>/dev/null || echo unknown)" != "[]" ]] \
      || die "authorization server has no access policy: every sign-in would fail (unset OKTA_ISSUER to use the org issuer)"
  fi
  GROUP_ID="$(okta -G "$OKTA_ORG/api/v1/groups" --data-urlencode "q=$OKTA_GROUP" | jq -r --arg n "$OKTA_GROUP" '[.[]|select(.profile.name==$n)][0].id // empty')"
  [[ -n "$GROUP_ID" ]] || die "Okta group '$OKTA_GROUP' not found"
  # An app with our label may be left by an earlier (partial) run, in any state.
  EXIST="$(okta_all "$OKTA_ORG/api/v1/apps?q=$(jq -rn --arg q "$OKTA_APP_LABEL" '$q|@uri')&limit=200" \
    | jq -c --arg l "$OKTA_APP_LABEL" '[.[] | select(.label==$l) | {id, status, created, client_id: .credentials.oauthClient.client_id, redirects: .settings.oauthClient.redirect_uris}]')" \
    || die "could not list Okta apps"
  if [[ "$(jq length <<<"$EXIST")" -gt 1 ]]; then
    jq -r '.[] | "      \(.id)  \(.status)  client \(.client_id)"' <<<"$EXIST"
    die "$(jq length <<<"$EXIST") Okta apps are labelled '$OKTA_APP_LABEL': remove the extras in the Okta console (06 reuses or deletes exactly one, never several)"
  fi
  APP_ID=""; ACTION=create
  if [[ "$(jq length <<<"$EXIST")" == 1 ]]; then
    FIRST="$(jq -r '.[0].id' <<<"$EXIST")"
    warn "Okta already has an app labelled '$OKTA_APP_LABEL' (an earlier run?): $FIRST $(jq -r '.[0].status' <<<"$EXIST")"
    if [[ -n "${OKTA_EXISTING:-}" ]]; then a="$OKTA_EXISTING"
    else read -r -p "    [r]euse $FIRST (new client secret), [d]elete it and create a new one, [q]uit? " a; fi
    case "$a" in
      r|reuse) ACTION=reuse; APP_ID="$FIRST"; CLIENT_ID="$(jq -r '.[0].client_id' <<<"$EXIST")"
        jq -e --arg r "$REDIRECT" '.[0].redirects | index($r)' <<<"$EXIST" >/dev/null \
          || die "app $APP_ID's redirect URIs don't include $REDIRECT: fix it in the Okta console, or choose delete" ;;
      d|delete) ACTION=delete ;;
      *) die "stopped; nothing changed in Okta or the cluster" ;;
    esac
  fi
  # Read-only: only OKTA_GROUP may reach the app (every page of groups and users).
  check_assignments() { # appId
    local og du
    og="$(okta_all "$OKTA_ORG/api/v1/apps/$1/groups?limit=200" | jq -r --arg g "$GROUP_ID" '[.[].id | select(. != $g)] | join(",")')" \
      || die "could not list the app's group assignments"
    du="$(okta_all "$OKTA_ORG/api/v1/apps/$1/users?limit=200" | jq -r '[.[] | select(.scope == "USER") | .id] | join(",")')" \
      || die "could not list the app's user assignments"
    [[ -z "$og" && -z "$du" ]] \
      || die "app $1 is also assigned to other groups [$og] or directly to users [$du]: remove those in Okta, then rerun (nothing changed in Okta or the cluster)"
  }
  if [[ "$ACTION" == reuse ]]; then check_assignments "$APP_ID"; ok "app $APP_ID: no other groups, no direct users"; fi
  # Read-only: a normal run never deletes or deactivates a client secret. Okta
  # keeps at most two, so with two already there the operator retires one first.
  if [[ "$ACTION" == reuse ]]; then
    SECS="$(okta_all "$OKTA_ORG/api/v1/apps/$APP_ID/credentials/secrets")" || die "could not list the app's client secrets"
    if [[ "$(jq length <<<"$SECS")" -ge 2 ]]; then
      jq -r '.[] | "      \(.id)  \(.status)  created \(.created)"' <<<"$SECS"
      die "app $APP_ID already has two client secrets (above), Okta's limit: nothing changed. Retire the old one by hand in the Okta admin console first (README 'Okta acceptance', rotation), then rerun"
    fi
  fi
  # Read-only: the values render with these settings (a placeholder client ID
  # until a new app exists; the real one is written and checked again below).
  okta_values_precheck "${CLIENT_ID:-pending-client-id}"

  # Only now change Okta.
  if [[ "$ACTION" == delete ]]; then
    okta -X POST "$OKTA_ORG/api/v1/apps/$FIRST/lifecycle/deactivate" >/dev/null 2>&1 || true
    okta -X DELETE "$OKTA_ORG/api/v1/apps/$FIRST" >/dev/null && ok "deleted Okta app $FIRST" || die "could not delete $FIRST: delete it in the Okta console"
  fi
  if [[ "$ACTION" == reuse ]]; then
    [[ "$(jq -r '.[0].status' <<<"$EXIST")" == ACTIVE ]] || { okta -X POST "$OKTA_ORG/api/v1/apps/$APP_ID/lifecycle/activate" >/dev/null; info "activated $APP_ID"; }
    NEWSEC="$(okta -X POST "$OKTA_ORG/api/v1/apps/$APP_ID/credentials/secrets" --data-binary '{}')" || die "could not add a client secret to $APP_ID"
    CLIENT_SECRET="$(jq -jr .client_secret <<<"$NEWSEC")"; unset NEWSEC
    ok "reusing app $APP_ID with a NEW client secret (the old one stays valid in Okta until you retire it in the console)"
  else
    APP="$(jq -n --arg d "$DOMAIN" --arg r "$REDIRECT" --arg l "$OKTA_APP_LABEL" '{name:"oidc_client",label:$l,signOnMode:"OPENID_CONNECT",
      credentials:{oauthClient:{token_endpoint_auth_method:"client_secret_basic"}},
      settings:{oauthClient:{client_uri:("https://"+$d),redirect_uris:[$r],response_types:["code"],
        grant_types:["authorization_code"],application_type:"web",consent_method:"TRUSTED"}}}' \
      | okta -X POST "$OKTA_ORG/api/v1/apps" --data-binary @-)" || die "could not create the Okta app"
    APP_ID="$(jq -r .id <<<"$APP")"; CLIENT_ID="$(jq -r .credentials.oauthClient.client_id <<<"$APP")"
    CLIENT_SECRET="$(jq -jr .credentials.oauthClient.client_secret <<<"$APP")"; unset APP
    ok "app $APP_ID created ('$OKTA_APP_LABEL')"
  fi
  okta -X PUT "$OKTA_ORG/api/v1/apps/$APP_ID/groups/$GROUP_ID" --data-binary '{}' >/dev/null || die "could not assign group '$OKTA_GROUP' to $APP_ID"
  check_assignments "$APP_ID"
  ok "group '$OKTA_GROUP' assigned; the app is assigned only to it"
  echo "$APP_ID" > "$EVID/okta-app-id.txt"
else
  info "In Okta Admin > Applications > Create App Integration: OIDC, Web Application."
  info "  Grant type: Authorization Code.   Sign-in redirect URI: $REDIRECT"
  info "  Sign-out redirect: none.          Assignments: group '$OKTA_GROUP'."
  read -r -p '    Client ID: ' CLIENT_ID
  read -rs -p '    Client secret (hidden): ' CLIENT_SECRET; echo
fi
# One normalization everywhere an Okta secret is stored or compared: strip ONE
# trailing newline (as a paste or a file may add), nothing else; refuse empty.
CLIENT_SECRET="${CLIENT_SECRET%$'\n'}"
[[ -n "$CLIENT_ID" && -n "$CLIENT_SECRET" ]] || die "client ID / secret empty"
info "client ID $CLIENT_ID"

log "3. Values (render-checked before anything changes in the cluster)"
okta_values_render "$CLIENT_ID"
redact < "$VALUES" | diff -u <(redact < "$RUNBAK") - | sed 's/^/    /' || true

log "4. Store the client secret (one key, merge patch)"
F="$STATE_DIR/secret-files/agent-relay-secrets/oidc-client-secret"
mkdir -p "$(dirname "$F")"; printf '%s' "$CLIENT_SECRET" > "$F"; chmod 600 "$F"
OLDSUM="$(k get secret agent-relay-secrets -o jsonpath='{.data.oidc-client-secret}' 2>/dev/null | sum16 || true)"
P="$(private_tmp)"; jq -n --rawfile s "$F" '{data:{"oidc-client-secret":($s|@base64)}}' > "$P"; unset CLIENT_SECRET
k patch secret agent-relay-secrets --type merge --patch-file "$P" >/dev/null || die "could not patch Secret agent-relay-secrets"
rm -f "$P"
NEWSUM="$(k get secret agent-relay-secrets -o jsonpath='{.data.oidc-client-secret}' | sum16)"
CHANGED=0; [[ "$OLDSUM" == "$NEWSUM" ]] || CHANGED=1
n="$(k get secret agent-relay-secrets -o json | jq '.data | length')"
ok "stored (agent-relay-secrets now has $n keys; backup copy $F)"

log "5. Apply"
upgrade_and_check 1   # always restart: relay-control reads the secret only at startup, and a
                      # retried run may store an unchanged Secret after a failed earlier restart
jq -e '.oidc.displayName == "Okta"' "$EVID/login-config.json" >/dev/null 2>&1 \
  && ok "login-config shows Okta" || die "login-config doesn't show Okta: k logs $CTRL | grep -i oidc"
log "6. Prove the client secret against Okta (from relay-control, secret stays in the pod)"
P6="$(okta_secret_probe || true)"
case "$P6" in
  OK*) ok "Okta accepted relay-control's client ID + secret (token endpoint: invalid_grant for a fake code, as expected)" ;;
  BADSECRET*) die "Okta rejected the client ID/secret (invalid_client): wrong secret pasted, or the app's secret was rotated" ;;
  *) die "could not prove the secret: $P6 (egress to Okta from the pod? env not rendered?)" ;;
esac
[[ "$MODE" == api ]] || info "Console mode: in Okta, check the app's Assignments tab lists only '$OKTA_GROUP' (no other groups, no individual people)."
cat <<EOF

    Now with real people (on their network/VPN):
      1. https://$DOMAIN/login shows "Continue with Okta" beside the password form
      2. someone in '$OKTA_GROUP' signs in and lands in the org as a member
      3. someone outside the group is refused by Okta
    Sign-in fails? Okta Admin > Reports > System Log names the reason:
      no_matching_policy        -> custom auth server needs an access policy (use the org issuer)
      User is not assigned      -> person isn't in '$OKTA_GROUP'
      redirect_uri mismatch     -> app's redirect must be exactly $REDIRECT
    Then: bash 07-verify.sh
EOF
