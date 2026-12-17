#!/usr/bin/env bash
# Offline tests for this recipe: no cluster, no AWS, no Okta. Stubs stand in
# for kubectl/aws/helm/configure-rds.sh. Run: bash tests/offline.sh
# Set CHART_TGZ_DIR to an untarred chart 0.7.91 (agent-relay/) to include the
# Okta on/off render tests (otherwise they pull it from ghcr.io).
set -uo pipefail
ORIG_PATH="$PATH"   # the suites below bring their own stubs
KIT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$KIT/../../../.." && pwd)"
# The release scripts are fetched on first real use; offline, seed any missing
# one from this checkout (the tests stub or re-hash them anyway).
seed_vendor() { ( cd "$1/vendor" && while read -r _ path; do
    [[ -f "$path" ]] || { mkdir -p "$(dirname "$path")"; cp "$REPO/$path" "$path"; }; done < SHA256SUMS ); }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
t_ok()  { echo "PASS  $*"; PASS=$((PASS+1)); }
t_bad() { echo "FAIL  $*"; FAIL=$((FAIL+1)); }
expect() { if eval "$2"; then t_ok "$1"; else t_bad "$1"; fi; }

# 1 syntax ---------------------------------------------------------------------
for f in "$KIT"/0*.sh "$KIT"/lib.sh "$KIT"/env.example.sh "$KIT"/autoenv.sh "$KIT"/update.sh "$KIT"/refresh-kit.sh; do
  bash -n "$f" && t_ok "bash -n $(basename "$f")" || t_bad "bash -n $(basename "$f")"
done
for b in /bin/bash "$(command -v bash)"; do [[ -x "$b" ]] || continue
  for f in "$KIT"/0*.sh "$KIT"/lib.sh "$KIT"/update.sh "$KIT"/refresh-kit.sh "$KIT"/tests/*.sh; do
    "$b" -n "$f" 2>/dev/null && t_ok "$("$b" -c 'echo $BASH_VERSION' | cut -d. -f1-2) -n $(basename "$f")" || t_bad "$b -n $(basename "$f")"; done; done
python3 -m py_compile "$KIT/redact.py" && t_ok "redact.py compiles" || t_bad "redact.py compiles"

# 2 redactor (H1) ----------------------------------------------------------------
IN="$T/in.txt"; cat > "$IN" <<'X'
SUMMARY_MASTER_KEYS: SYNTHETIC-ENCRYPTION-KEY
SELFHOST_ENCRYPTION_KEY: SYNTHETIC-ENCRYPTION-KEY2
Authorization: Bearer SYNTHETICBEARERTOKEN123
AWS_SECRET_ACCESS_KEY=SYNTHETIC-AWS-SECRET
"selfhost-setup-key": "c2V0dXAta2V5LXN5bnRoZXRpYw=="
url: postgresql://control_api_runtime:SYNTHPW@db.example.org:5432/relaycontrol
header = "Authorization: SSWS 00SYNTHETICOKTATOKENVALUE"
    Setup key (single use, expires 2026-12-04T00:00:00Z):
      a3f9c2e1d4b5a6978877665544332211aabbccddeeff00112233445566778899
client_secret: SYNTHSECRETVALUE
AKIAABCDEFGHIJKLMNOP
-----BEGIN RSA PRIVATE KEY-----
MIIEowIBAAKCAQEAsynthetic
-----END RSA PRIVATE KEY-----
digest: sha256:0e50e62e64880c0798411f792003568be17407959403d9a07f055bf96790b260
      sha256: 733b52e4b589586377e3e00f7c4625b61e14cbf0b5e08cace28b4f8aecc27c66
commit 372186c3d6a0b2c4e5f60718293a4b5c6d7e8f90 tag
url: https://vpc-search.us-west-2.es.amazonaws.com
FAIL search.bootstrap [agent-relay-search-indexer-bootstrap-4f34658d-x9k2l]
X
OUT="$(python3 "$KIT/redact.py" < "$IN")"
for s in SYNTHETIC-ENCRYPTION-KEY SYNTHETIC-ENCRYPTION-KEY2 SYNTHETICBEARERTOKEN123 SYNTHETIC-AWS-SECRET c2V0dXAta2V5 SYNTHPW \
         00SYNTHETICOKTATOKENVALUE a3f9c2e1d4b5a69788776655 SYNTHSECRETVALUE AKIAABCDEFGHIJKLMNOP MIIEowIBAAKCAQEAsynthetic; do
  grep -qF "$s" <<<"$OUT" && t_bad "redact removes $s" || t_ok "redact removes $s"
done
for s in sha256:0e50e62e64880c0798411f792003568be17407959403d9a07f055bf96790b260 733b52e4b589586377e3e00f7c4625b61e14cbf0b5e08cace28b4f8aecc27c66 \
         372186c3d6a0b2c4e5f60718293a4b5c6d7e8f90 https://vpc-search.us-west-2.es.amazonaws.com control_api_runtime agent-relay-search-indexer-bootstrap-4f34658d-x9k2l; do
  grep -qF "$s" <<<"$OUT" && t_ok "redact keeps $s" || t_bad "redact keeps $s"
done

# A stub kit: the real scripts, a stub configure-rds.sh, stub binaries on PATH.
SK="$T/kit"; mkdir -p "$SK"; cp -R "$KIT"/*.sh "$KIT"/redact.py "$KIT"/vendor "$SK"/; seed_vendor "$SK"
mkdir -p "$T/bin" "$T/state"
cat > "$SK/env.sh" <<X
export KUBE_CONTEXT=stub EKS_CLUSTER=stub AWS_REGION=us-west-2 NAMESPACE=agent-relay RELEASE=agent-relay
export RELEASE_VERSION=2026.11.24 HELM_CHART=oci://example/agent-relay CHART_VERSION=0.7.91
export HELM_EXTRA_VALUES="values-eks.yaml values-eks-native.yaml" VALUES=$T/values.yaml ADMIN_EMAIL=admin@example.org
export RDS_HOST=db.example.org RDS_ADMIN_USER=postgres OPENSEARCH_DOMAIN=d INDEXER_ROLE_ARN=arn:aws:iam::1:role/a READER_ROLE_ARN=arn:aws:iam::1:role/b
export POD_IDENTITY_ROLES= DOMAIN=ar.example.org CERT_ARN='<x>' ALB_SCHEME=internal OKTA_ORG='<x>' OKTA_ISSUER= OKTA_GROUP=g ALLOWED_DOMAIN=example.org
export STATE_DIR=$T/state
X
printf 'relay-control:\n  dashboardUrl: https://ar.example.org/\n' > "$T/values.yaml"
cat > "$SK/vendor/scripts/selfhost/configure-rds.sh" <<'X'
[[ -n "${STUB_MARK:-}" ]] && touch "$STUB_MARK"
echo "STUB configure-rds RDS_ADMIN_SECRET_ARN=${RDS_ADMIN_SECRET_ARN:-unset} HELM_CHART_VERSION=${HELM_CHART_VERSION:-unset}"
echo "   Setup key (single use, expires soon):"
echo "     deadbeefdeadbeefdeadbeefdeadbeef00112233"
exit 0
X
( cd "$SK/vendor" && : > SHA256SUMS && for f in scripts/selfhost/configure-rds.sh scripts/selfhost/eks-alb-ingress.sh scripts/support/diagnose-install.py; do
    printf '%s  %s\n' "$( (sha256sum "$f" 2>/dev/null || shasum -a 256 "$f") | cut -d' ' -f1)" "$f" >> SHA256SUMS; done )
# kubectl stub: behaviour chosen by STUB_* variables.
cat > "$T/bin/kubectl" <<'X'
#!/usr/bin/env bash
a="$*"
case "$a" in
  *"get secret agent-relay-secrets -o jsonpath"*) echo -n "eA==" ;;
  *"get secret agent-relay-secrets -o json"*) [[ -n "${STUB_SECRET_DENY:-}" ]] && { echo 'Error from server (Forbidden): secrets "agent-relay-secrets" is forbidden' >&2; exit 1; }
     echo '{"type":"Opaque","metadata":{"name":"agent-relay-secrets","namespace":"agent-relay"},"data":{"selfhost-encryption-key":"eA==","SUMMARY_MASTER_KEYS":"eA=="}}' ;;
  *"get secret "*" -o json"*) n="${a#*get secret }"; echo "Error from server (NotFound): secrets \"${n%% *}\" not found" >&2; exit 1 ;;
  *"apply --dry-run=client"*) exit 0 ;;
  *"get deploy -o name"*) echo deployment.apps/agent-relay-search-indexer ;;
  *"get deployment.apps/agent-relay-search-indexer -o jsonpath"*) echo agent-relay-search-indexer ;;
  *"get deployment.apps/agent-relay-search-indexer"*) echo "NAME READY"; echo "agent-relay-search-indexer 0/1" ;;
  *"get pods -o name"*) echo pod/agent-relay-search-indexer-abc ;;
  *"get pods -o wide"*) echo "agent-relay-search-indexer-abc 0/1 CrashLoopBackOff" ;;
  *"get jobs -o name"*) echo job.batch/agent-relay-search-indexer-bootstrap ;;
  *"describe"*) echo "Events:"; echo "  Back-off restarting failed container" ;;
  *"logs"*"--previous"*) echo "previous terminated container not found" >&2; exit 1 ;;
  *"logs"*) echo "${STUB_LOG:-starting indexer}"; ;;
  *) exit 0 ;;
esac
X
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/aws"; printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/helm"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"

# 3 H2: RDS_ADMIN_SECRET_ARN rerun starts the installer and passes the ARN ------
o="$(cd "$SK" && RDS_ADMIN_SECRET_ARN=arn:aws:secretsmanager:us-west-2:1:secret:x bash 03-install.sh 2>&1)"; rc=$?
expect "03 with RDS_ADMIN_SECRET_ARN exits 0 (H2)" '[[ $rc == 0 ]]'
expect "03 passes RDS_ADMIN_SECRET_ARN to the installer (H2)" 'grep -q "RDS_ADMIN_SECRET_ARN=arn:aws:secretsmanager" <<<"$o"'
expect "03 pins HELM_CHART_VERSION" 'grep -q "HELM_CHART_VERSION=0.7.91" <<<"$o"'
o2="$(cd "$SK" && env -u RDS_ADMIN_SECRET_ARN bash 03-install.sh 2>&1)"; rc=$?
expect "03 without the ARN exits 0" '[[ $rc == 0 ]] && grep -q "RDS_ADMIN_SECRET_ARN=unset" <<<"$o2"'
LOG="$(ls -t "$SK"/evidence/*-03-install-*/install.log 2>/dev/null | head -1)"
expect "03 evidence log exists, is non-empty, holds the installer output and no setup key (H1)" '[[ -n "$LOG" && -s "$LOG" ]] && grep -q "STUB configure-rds" "$LOG" && ! grep -q deadbeefdeadbeef "$LOG"'
expect "03 terminal still shows the setup key" 'grep -q deadbeefdeadbeef <<<"$o"'
expect "03 makes a private backup with the encryption key (H4)" 'ls "$T"/state/backups/*-before-03-*/secrets.json >/dev/null 2>&1 && grep -q "backup has the deployed selfhost-encryption-key" <<<"$o"'
BK="$(ls "$T"/state/backups/*-before-03-*/secrets.json 2>/dev/null | head -1)"
# GNU stat first (-f there means file system), then BSD/macOS.
expect "backup is mode 600 (H4)" '[[ -n "$BK" && "$(stat -c %a "$BK" 2>/dev/null || stat -f %Lp "$BK")" == 600 ]]'
expect "no raw values temp in evidence (H1)" '! ls "$SK"/evidence/*-03-install/*.tmp >/dev/null 2>&1'

# 4 M2: triage survives no previous container and no matching line ------------
o="$(cd "$SK" && STUB_LOG='all quiet' bash 04-indexer-triage.sh 2>&1)"
expect "04 reaches 'Matching known causes' with no previous container (M2)" 'grep -q "Matching known causes" <<<"$o"'
expect "04 reaches the Pod Identity section (M2)" 'grep -q "Pod Identity for" <<<"$o"'
expect "04 says no signature matched" 'grep -q "No known signature matched" <<<"$o"'
o="$(cd "$SK" && STUB_LOG='Error: security_exception no permissions for [indices:data/read/mget]' bash 04-indexer-triage.sh 2>&1)"
expect "04 maps security_exception to 02" 'grep -q "02-opensearch-roles.sh" <<<"$o"'
o="$(cd "$SK" && STUB_LOG='error: pipeline consumer secret is not JSON' bash 04-indexer-triage.sh 2>&1)"
expect "04 maps 'consumer secret is not JSON' (live 11.18 signature) to 03" 'grep -q "bare URL" <<<"$o"'

# 5 M7: private temp files are removed on an error exit and on Ctrl-C --------
cat > "$SK/t-trap.sh" <<'X'
source "$(dirname "$0")/lib.sh"
f="$(private_tmp)"; echo "$f" > "$TMPLIST"; echo secret > "$f"
[[ "${MODE:-}" == int ]] && kill -INT $$
false
X
for mode in err int; do
  ( cd "$SK" && TMPLIST="$T/tmplist" MODE=$mode bash t-trap.sh >/dev/null 2>&1 )
  expect "temp file removed on $mode exit (M7)" '[[ ! -e "$(cat "$T/tmplist")" ]]'
done
cat > "$SK/t-sub.sh" <<'X'
source "$(dirname "$0")/lib.sh"
f="$(private_tmp)"; echo "$f" > "$TMPLIST"; echo secret > "$f"
false
X
( cd "$SK" && TMPLIST="$T/tmplist2" bash t-sub.sh >/dev/null 2>&1 )
expect "temp file made inside \$(private_tmp) is removed too (live leak)" '[[ ! -e "$(cat "$T/tmplist2")" ]]'
expect "06 uses private_tmp for the token and the patch (M7)" '[[ $(grep -c "private_tmp" "$KIT/06-okta.sh") -ge 2 ]] && ! grep -q "mktemp" "$KIT/06-okta.sh"'

# 6 M10: every later upgrade uses the overlay when 03 left one, whatever VALUES says
printf '# rdsLayout belongs in the generated overlay\n' >> "$T/values.yaml"
printf 'sessions-pipeline: {}\n' > "$T/state/hoopdb-layout-values.yaml"
o="$(cd "$SK" && bash -c 'source ./lib.sh; CHART_DIR=/c; helm_args; printf "%s\n" "${HELM_ARGS[@]}"' 2>&1)"
expect "helm args include the overlay despite an rdsLayout comment (M10)" 'grep -q "hoopdb-layout-values.yaml" <<<"$o"'
expect "helm args end with the admin email" '[[ "$(tail -1 <<<"$o")" == relay-control.bootstrap.adminEmail=admin@example.org ]]'
vi="$(grep -nx -- "$T/values.yaml" <<<"$o" | cut -d: -f1)"; oi="$(grep -n "hoopdb-layout-values.yaml" <<<"$o" | cut -d: -f1)"; ei="$(grep -n "values-eks-native.yaml" <<<"$o" | cut -d: -f1)"
expect "helm args order: extra files, VALUES, overlay" '[[ -n "$vi" && -n "$oi" && -n "$ei" ]] && (( ei < vi && vi < oi ))'
expect "no Desktop feed overlay without 10-desktop-updates.sh setup" '! grep -q "desktop-feed/values.json" <<<"$o"'
mkdir -p "$T/state/desktop-feed"; : > "$T/state/desktop-feed/values.json"
o="$(cd "$SK" && bash -c 'source ./lib.sh; CHART_DIR=/c; helm_args; printf "%s\n" "${HELM_ARGS[@]}"' 2>&1)"
expect "an empty Desktop feed overlay is not passed" '! grep -q "desktop-feed/values.json" <<<"$o"'
printf '{"relay-control":{"extraEnv":[]}}\n' > "$T/state/desktop-feed/values.json"
o="$(cd "$SK" && bash -c 'source ./lib.sh; CHART_DIR=/c; helm_args; printf "%s\n" "${HELM_ARGS[@]}"' 2>&1)"
oi="$(grep -n "hoopdb-layout-values.yaml" <<<"$o" | cut -d: -f1)"; fi_="$(grep -n "desktop-feed/values.json" <<<"$o" | cut -d: -f1)"
expect "helm args keep the Desktop feed overlay, after the HoopDb overlay and before the admin email" \
  '[[ -n "$oi" && -n "$fi_" ]] && (( oi < fi_ )) && [[ "$(tail -1 <<<"$o")" == relay-control.bootstrap.adminEmail=admin@example.org ]]'
rm -rf "$T/state/desktop-feed"

# 6b a backgrounded wrapper (k port-forward ... &) is a subshell: cleanup stops its child too
PFS=$(( 4000 + $$ % 900 ))   # a sleep length unique to this run
cat > "$SK/t-pf.sh" <<'X'
source "$(dirname "$0")/lib.sh"
inner() { sleep "$PFS"; true; }; fake_pf() { inner; true; }   # like k() -> kubectl() -> command kubectl
fake_pf & track_pid $!
for _ in $(seq 50); do pgrep -P "$!" >/dev/null && break; sleep 0.1; done   # the child is running
exit 0
X
( cd "$SK" && PFS=$PFS bash t-pf.sh >/dev/null 2>&1 ); sleep 0.5
expect "exit cleanup stops a backgrounded port-forward's child process (no leaked port-forward)" '! pgrep -f "sleep $PFS\$" >/dev/null'
pkill -f "sleep $PFS\$" 2>/dev/null || true

# 6c 10-desktop-updates.sh: no deployment-specific profile or account is built in
o="$(cd "$SK" && bash 10-desktop-updates.sh verify 2>&1)"; rc=$?
expect "10-desktop-updates.sh refuses without DESKTOP_FEED_PROFILE (nothing is called)" '[[ $rc != 0 ]] && grep -q "set DESKTOP_FEED_PROFILE" <<<"$o"'
o="$(cd "$SK" && DESKTOP_FEED_PROFILE=abc123 bash 10-desktop-updates.sh verify 2>&1)"; rc=$?
expect "10-desktop-updates.sh refuses without DESKTOP_FEED_AWS_ACCOUNT_ID" '[[ $rc != 0 ]] && grep -q "set DESKTOP_FEED_AWS_ACCOUNT_ID" <<<"$o"'
expect "10-desktop-updates.sh: public key without openssl pkey (LibreSSL), token file under umask 077, --reuse-values apply" \
  '! grep -v "^[[:space:]]*#" "$KIT/10-desktop-updates.sh" | grep -q "openssl pkey" && grep -q "umask 077; jq" "$KIT/10-desktop-updates.sh" && grep -q -- "--reuse-values -f \"\$VALUES_FILE\"" "$KIT/10-desktop-updates.sh" && grep -q "relay-control image changed" "$KIT/10-desktop-updates.sh"'
expect "10-desktop-updates.sh carries no 12-digit account id" '! grep -qE "[^0-9][0-9]{12}[^0-9]" "$KIT/10-desktop-updates.sh"'

# 7 M1 + Okta values on 0.7.91: on renders, --off renders, half-off is refused --
CH="${CHART_TGZ_DIR:-}"
if [[ -z "$CH" ]]; then CH="$T/chart"; mkdir -p "$CH"; PATH="${PATH#$T/bin:}" helm pull oci://ghcr.io/agentworkforce/charts/agent-relay --version 0.7.91 --untar --untardir "$CH" >/dev/null 2>&1 || CH=""; fi
REALHELM="$(PATH="${PATH#$T/bin:}" command -v helm || true)"
if [[ -n "$CH" && -n "$REALHELM" ]]; then
  BASE=(-f "$CH/agent-relay/values-eks.yaml" -f "$CH/agent-relay/values-eks-native.yaml")
  SV="$(sed -n '/^set_values() {/,/^}/p' "$KIT/lib.sh")"
  cp "$CH/agent-relay/values-eks.yaml" "$T/v.yaml"
  r() { "$REALHELM" template t "$CH/agent-relay" "${BASE[@]}" -f "$T/v.yaml" 2>&1; }
  sv() { ( VALUES="$T/v.yaml"; eval "$SV"; set_values "$1" ); }
  sv '[[["relay-control","secretKeys","oidcClientSecret"],"oidc-client-secret",false],[["relay-control","auth","oidc","issuer"],"https://org.okta.com",false],[["relay-control","auth","oidc","clientId"],"0oaX",false],[["relay-control","auth","oidc","displayName"],"Okta",false],[["relay-control","auth","oidc","allowedDomains"],"[example.org]",true],[["relay-control","auth","autoJoinDomains"],"[example.org]",true]]'
  out="$(r)"; expect "Okta on renders on 0.7.91 with SELFHOST_OIDC_ISSUER" 'grep -q SELFHOST_OIDC_ISSUER <<<"$out"'
  cp "$T/v.yaml" "$T/v-on.yaml"
  sv '[[["relay-control","auth","oidc","issuer"],"",false],[["relay-control","auth","oidc","clientId"],"",false]]'
  out="$(r)"; expect "old --off (issuer+clientId only) is refused by the chart (M1 reproduced)" 'grep -q "need auth.oidc.issuer\|oidcClientSecret is set" <<<"$out"'
  cp "$T/v-on.yaml" "$T/v.yaml"
  sv '[[["relay-control","auth","oidc","issuer"],"",false],[["relay-control","auth","oidc","clientId"],"",false],[["relay-control","auth","oidc","displayName"],"",false],[["relay-control","auth","oidc","allowedDomains"],"[]",true],[["relay-control","secretKeys","oidcClientSecret"],"",false]]'
  out="$(r)"; expect "new --off renders on 0.7.91 without OIDC env (M1)" '! grep -q "Error" <<<"$out" && ! grep -q SELFHOST_OIDC_ISSUER <<<"$out"'
  expect "06 --off uses the same five settings" 'grep -q "\"oidcClientSecret\"\],\"\",false" "$KIT/06-okta.sh" && grep -q "\"displayName\"\],\"\",false" "$KIT/06-okta.sh"'
else
  echo "SKIP  Okta render tests (no chart: set CHART_TGZ_DIR)"
fi

# 8 static checks for the review items that need a cluster ---------------------
expect "07 exits through finish (H3)" 'grep -q "^finish" "$KIT/07-verify.sh"'
expect "07 counts the diagnostic FAILs (H3)" 'grep -q "summary.FAIL" "$KIT/07-verify.sh"'
expect "07 --final requires Okta (H3)" 'grep -q "Okta not configured (06-okta.sh)" "$KIT/07-verify.sh"'
expect "07 does not count the history ALB 404 as backend health (M6)" 'grep -q "edge only" "$KIT/07-verify.sh" && grep -q "services/\$s:\$port/proxy" "$KIT/07-verify.sh"'
expect "01 exits through finish (M4)" 'grep -q "finish" "$KIT/01-preflight.sh"'
expect "01 accepts Auto Mode for Pod Identity" 'grep -q computeConfig.enabled "$KIT/01-preflight.sh"'
expect "02 fails on a failed PUT and checks both mappings (M5)" 'grep -q "PUT mapping relayhistory_reader failed" "$KIT/02-opensearch-roles.sh" && grep -q "check_map relayhistory_reader" "$KIT/02-opensearch-roles.sh"'
expect "02 has basic-auth mode" 'grep -q "OS_AUTH=basic" "$KIT/02-opensearch-roles.sh"'

# The shared updater appends a new entry when an existing role needs only the
# analyze grant. The recipe's readback must accept the union of those entries.
eval "$(sed -n '/^IDX_ROLE=/p' "$KIT/02-opensearch-roles.sh")"
SPLIT_ROLE="$(jq -cn --argjson r "$IDX_ROLE" '{relayhistory_indexer: ($r
  | .index_permissions[0].allowed_actions -= ["indices:admin/analyze"]
  | .index_permissions += [{"index_patterns":["relayhistory-*"],"allowed_actions":["indices:admin/analyze"]}])}')"
role_check() ( # role JSON -> check_role output, using the recipe's actual function
  eval "$(sed -n '/^check_role() {/,/^}/p; /^read_ok() {/,/^}/p; /^not_found() {/,/^}/p; /^FILTERED=/p' "$KIT/02-opensearch-roles.sh")"
  ok() { echo "OK $*"; }
  bad() { echo "BAD $*"; }
  info() { echo "INFO $*"; }
  OSOUT="$T/osout"; echo "${ROLE_CODE:-200}" > "$OSOUT.code"
  os() { printf '%s' "$ROLE_BODY"; }
  ROLE_BODY="$1"
  check_role relayhistory_indexer "$IDX_ROLE"
)
o="$(role_check "$SPLIT_ROLE")"
expect "02 readback accepts analyze grant in a separate unrestricted entry" '[[ "$o" == OK* ]]'
MISSING_ANALYZE="$(jq -c '.relayhistory_indexer.index_permissions |= .[:1]' <<<"$SPLIT_ROLE")"
o="$(role_check "$MISSING_ANALYZE")"
expect "02 readback still refuses a missing analyze grant" '[[ "$o" == BAD* ]]'
o="$(ROLE_CODE=404 role_check '{"status":"NOT_FOUND","message":"Resource relayhistory_indexer not found."}')"
expect "02 readback: a Security API NOT_FOUND role is missing (drift)" '[[ "$o" == "BAD role relayhistory_indexer missing" ]]'
o="$(ROLE_CODE=404 role_check '<html>404 Not Found</html>')"
expect "02 readback: a proxy 404 is UNREADABLE, not drift" '[[ "$o" == "BAD role relayhistory_indexer UNREADABLE (HTTP 404, not a Security API answer)" ]]'
o="$(role_check '{"error":"something else"}')"
expect "02 readback: a 200 without the named role is UNREADABLE, not drift" '[[ "$o" == "BAD role relayhistory_indexer UNREADABLE (HTTP 200, not a Security API answer)" ]]'
o="$(ROLE_CODE=403 role_check '{}')"
expect "02 readback: a 403 role is UNREADABLE, not drift" '[[ "$o" == "BAD role relayhistory_indexer UNREADABLE (HTTP 403)" ]]'
# 02 apply ADDS to existing roles and mappings (review #728): other grants, tenant
# permissions, description and and_backend_roles survive; filtered or reserved roles are refused.
merge_fn() ( # fn name body code want -> the recipe function's stdout and exit
  eval "$(sed -n '/^merged_role() {/,/^}/p; /^merged_mapping() {/,/^}/p; /^not_found() {/,/^}/p; /^remember() {/,/^}/p; /^FILTERED=/p' "$KIT/02-opensearch-roles.sh")"
  OSOUT="$T/osout"; echo "$4" > "$OSOUT.code"
  BODY="$3"; os() { printf '%s' "$BODY"; [[ "$(cat "$OSOUT.code")" == 2* ]]; }
  "$1" "$2" "$5"
)
eval "$(sed -n '/^RD_ROLE=/p' "$KIT/02-opensearch-roles.sh")"
OLD_IDX="$(jq -cn --argjson r "$IDX_ROLE" '{relayhistory_indexer: ($r
  | .index_permissions[0].allowed_actions -= ["indices:admin/analyze"]
  | .index_permissions[0].allowed_actions += ["indices:custom/extra"]
  | .cluster_permissions += ["cluster:custom/extra"]
  | .index_permissions += [{"index_patterns":["other-*"],"allowed_actions":["read"]}]
  | .tenant_permissions = [{"tenant_patterns":["t"],"allowed_actions":["kibana_all_read"]}]
  | .description = "kept" | .reserved = false | .hidden = false | .static = false)}')"
o="$(merge_fn merged_role relayhistory_indexer "$OLD_IDX" 200 "$IDX_ROLE")"; rc=$?
expect "02 merged role: adds the missing action, keeps every custom grant, tenant permissions and description" \
  '[[ $rc == 0 ]] && jq -e "(.index_permissions[0].allowed_actions | index(\"indices:admin/analyze\") and index(\"indices:custom/extra\")) and (.cluster_permissions | index(\"cluster:custom/extra\")) and (.index_permissions[1].index_patterns == [\"other-*\"]) and (.tenant_permissions[0].tenant_patterns == [\"t\"]) and .description == \"kept\" and (has(\"reserved\") | not)" <<<"$o" >/dev/null'
expect "02 merged role passes 02's own readback" '[[ "$(role_check "$(jq -c "{relayhistory_indexer: .}" <<<"$o")")" == OK* ]]'
o="$(merge_fn merged_role relayhistory_indexer '{"status":"NOT_FOUND","message":"Resource relayhistory_indexer not found."}' 404 "$IDX_ROLE")"; rc=$?
expect "02 merged role: no role yet (Security API NOT_FOUND) writes the release's role" '[[ $rc == 0 && "$(jq -cS . <<<"$o")" == "$(jq -cS . <<<"$IDX_ROLE")" ]]'
o="$(merge_fn merged_role relayhistory_indexer '<html>Not Found</html>' 404 "$IDX_ROLE" 2>&1)"; rc=$?
expect "02 merged role: a proxy/wrong-route 404 (no NOT_FOUND body) is a failed read, never a replacement" '[[ $rc != 0 ]] && grep -q "not replacing" <<<"$o"'
o="$(merge_fn merged_mapping relayhistory_indexer '{}' 404 '["arn:aws:iam::1:role/idx"]' 2>&1)"; rc=$?
expect "02 merged mapping: a 404 without NOT_FOUND is a failed read" '[[ $rc != 0 ]]'
o="$(merge_fn merged_role relayhistory_indexer "$(jq -c '.relayhistory_indexer.index_permissions[1].index_patterns = ["relay*-private"] | .relayhistory_indexer.index_permissions[1].dls = "{}"' <<<"$OLD_IDX")" 200 "$IDX_ROLE" 2>&1)"; rc=$?
expect "02 merged role: a filter on ANY pattern (relay*-private overlaps relayhistory-*) is refused" '[[ $rc != 0 ]] && grep -q "document or field filter" <<<"$o"'
o="$(role_check "$(jq -c '.relayhistory_indexer.index_permissions[0].fls = ["x"]' <<<"$MISSING_ANALYZE")")"
expect "02 --check marks a filtered role NOREPAIR (09 refuses before its questions)" 'grep -q "INFO NOREPAIR role relayhistory_indexer" <<<"$o"'
# Each write re-reads its object first and stops when an admin changed it since 02 read it.
unchanged_fn() ( # kind name readBody readCode nowBody nowCode -> exit of unchanged
  eval "$(sed -n '/^not_found() {/,/^}/p; /^remember() {/,/^}/p; /^unchanged() {/,/^}/p' "$KIT/02-opensearch-roles.sh")"
  die() { echo "DIE $*"; exit 1; }
  OSOUT="$T/osout-u"; remember "$1" "$2" "$4" "$3"
  echo "$6" > "$OSOUT.code"; NOW="$5"; os() { printf '%s' "$NOW"; }
  unchanged "$1" "$2"
)
o="$(unchanged_fn roles relayhistory_indexer "$OLD_IDX" 200 "$(jq -c . <<<"$OLD_IDX")" 200)"; rc=$?
expect "02 write: an unchanged role (same JSON) is written" '[[ $rc == 0 ]]'
o="$(unchanged_fn roles relayhistory_indexer "$OLD_IDX" 200 "$(jq -c '.relayhistory_indexer.cluster_permissions += ["admin:added"]' <<<"$OLD_IDX")" 200)"; rc=$?
expect "02 write: a role an admin changed since the read is not overwritten" '[[ $rc != 0 ]] && grep -q "changed while 02 ran" <<<"$o"'
o="$(unchanged_fn roles relayhistory_indexer '{"status":"NOT_FOUND"}' 404 "$OLD_IDX" 200)"; rc=$?
expect "02 write: a role created by someone else since the read is not overwritten" '[[ $rc != 0 ]]'
o="$(unchanged_fn rolesmapping relayhistory_indexer '{"relayhistory_indexer":{"backend_roles":["a"]}}' 200 '' 503)"; rc=$?
expect "02 write: a failed re-read stops the write" '[[ $rc != 0 ]] && grep -q "re-reading" <<<"$o"'
for f in dls fls masked_fields; do
  case $f in dls) v='"{\"term\":{\"org\":\"x\"}}"' ;; *) v='["secret"]' ;; esac
  o="$(merge_fn merged_role relayhistory_indexer "$(jq -c --argjson v "$v" ".relayhistory_indexer.index_permissions[0].$f = \$v" <<<"$OLD_IDX")" 200 "$IDX_ROLE" 2>&1)"; rc=$?
  expect "02 merged role: a $f filter on relayhistory-* is refused (never widened)" '[[ $rc != 0 ]] && grep -q "document or field filter" <<<"$o"'
done
o="$(merge_fn merged_role relayhistory_reader "$(jq -cn --argjson r "$RD_ROLE" '{relayhistory_reader: ($r | .index_permissions[0].index_patterns = ["*"] | .index_permissions[0].dls = "{}")}')" 200 "$RD_ROLE" 2>&1)"; rc=$?
expect "02 merged role: a filtered * entry is refused too" '[[ $rc != 0 ]]'
o="$(merge_fn merged_role relayhistory_indexer "$(jq -c '.relayhistory_indexer.reserved = true' <<<"$OLD_IDX")" 200 "$IDX_ROLE" 2>&1)"; rc=$?
expect "02 merged role: a reserved role is refused" '[[ $rc != 0 ]] && grep -q reserved <<<"$o"'
o="$(merge_fn merged_role relayhistory_indexer '' 500 "$IDX_ROLE" 2>&1)"; rc=$?
expect "02 merged role: a failed read (500) is refused, never replaced" '[[ $rc != 0 ]] && grep -q "not replacing" <<<"$o"'
o="$(merge_fn merged_mapping relayhistory_indexer '{"relayhistory_indexer":{"backend_roles":["arn:aws:iam::1:role/other"],"and_backend_roles":["team-a"],"users":["u1"],"hosts":["h1"],"description":"kept","reserved":false}}' 200 '["arn:aws:iam::1:role/idx"]')"; rc=$?
expect "02 merged mapping: only backend_roles gains; and_backend_roles, users, hosts, description kept" \
  '[[ $rc == 0 ]] && jq -e ".backend_roles == [\"arn:aws:iam::1:role/other\",\"arn:aws:iam::1:role/idx\"] and .and_backend_roles == [\"team-a\"] and .users == [\"u1\"] and .hosts == [\"h1\"] and .description == \"kept\" and (has(\"reserved\") | not)" <<<"$o" >/dev/null'
o="$(merge_fn merged_mapping relayhistory_indexer '{"relayhistory_indexer":{"backend_roles":[],"reserved":true}}' 200 '["arn:aws:iam::1:role/idx"]' 2>&1)"; rc=$?
expect "02 merged mapping: a reserved mapping is refused" '[[ $rc != 0 ]]'
# The eraser's FGAC role (role mode of 08): exact, delete-only, identical in 02 and 08.
eval "$(sed -n '/^ER_ROLE=/p' "$KIT/02-opensearch-roles.sh")"
eval "$(sed -n '/^ERASER_FGAC_ROLE=/p' "$KIT/08-session-erase.sh")"
expect "02 and 08 define the same eraser FGAC role" '[[ "$(jq -cS . <<<"$ER_ROLE")" == "$(jq -cS . <<<"${ERASER_FGAC_ROLE//__PREFIX__/relayhistory}")" ]]'
expect "the eraser FGAC role has no write-all, index creation, mapping or admin grant" '! jq -e "[.. | strings] | any(. == \"write\" or . == \"create_index\" or test(\"mapping|admin/(create|delete)|cluster_all|indices_all\"))" <<<"$ER_ROLE" >/dev/null'
expect "the eraser FGAC role grants scroll at cluster level (delete-by-query scrolls once anything matches)" 'jq -e ".cluster_permissions | index(\"indices:data/read/scroll*\")" <<<"$ER_ROLE" >/dev/null'
expect "the eraser FGAC role writes only by delete (delete-by-query, delete, and the bulk it runs them through)" '[[ "$(jq -c "[.. | strings | select(startswith(\"indices:data/write/\"))] | unique - [\"indices:data/write/delete/byquery\", \"indices:data/write/delete\", \"indices:data/write/bulk\", \"indices:data/write/bulk*\"]" <<<"$ER_ROLE")" == "[]" ]]'
eraser_check() ( # role JSON -> check_role_exact output
  eval "$(sed -n '/^check_role_exact() {/,/^}/p' "$KIT/02-opensearch-roles.sh")"
  ok() { echo "OK $*"; }
  bad() { echo "BAD $*"; }
  os() { printf '%s' "$ROLE_BODY"; }
  ROLE_BODY="$1"
  check_role_exact relayhistory_eraser "$ER_ROLE"
)
o="$(eraser_check "$(jq -cn --argjson r "$ER_ROLE" '{relayhistory_eraser: $r}')")"
expect "02 readback accepts the exact eraser role" '[[ "$o" == OK* ]]'
o="$(eraser_check "$(jq -cn --argjson r "$ER_ROLE" '{relayhistory_eraser: ($r | .index_permissions[0].allowed_actions += ["write"])}')")"
expect "02 readback refuses an eraser role with an extra permission" '[[ "$o" == BAD* ]]'
o="$(eraser_check "$(jq -cn --argjson r "$ER_ROLE" '{relayhistory_eraser: ($r | .index_permissions += [{"index_patterns":["*"],"allowed_actions":["indices:data/write/delete/byquery"]}])}')")"
expect "02 readback refuses an eraser role with another index pattern" '[[ "$o" == BAD* ]]'
o="$(eraser_check "$(jq -cn --argjson r "$ER_ROLE" '{relayhistory_eraser: ($r | .index_permissions[0].dls = "{\"term\":{\"org\":\"x\"}}")}')")"
expect "02 readback refuses an eraser role with a document filter (dls)" '[[ "$o" == BAD* ]]'
eraser_map_check() ( # mapping JSON -> check_map_only output
  eval "$(sed -n '/^arns() {/p' "$KIT/02-opensearch-roles.sh")"
  eval "$(sed -n '/^check_map_only() {/,/^}/p' "$KIT/02-opensearch-roles.sh")"
  ok() { echo "OK $*"; }
  bad() { echo "BAD $*"; }
  os() { printf '%s' "$MAP_BODY"; }
  MAP_BODY="$1"
  check_map_only relayhistory_eraser arn:aws:iam::123456789012:role/session-eraser
)
o="$(eraser_map_check '{"relayhistory_eraser":{"backend_roles":["arn:aws:iam::123456789012:role/session-eraser"],"users":[],"hosts":[]}}')"
expect "02 readback accepts a mapping of only the eraser role" '[[ "$o" == OK* ]]'
o="$(eraser_map_check '{"relayhistory_eraser":{"backend_roles":["arn:aws:iam::123456789012:role/session-eraser","arn:aws:iam::123456789012:role/other"],"users":[],"hosts":[]}}')"
expect "02 readback refuses an eraser mapping that also names another role" '[[ "$o" == BAD* ]]'
o="$(eraser_map_check '{"relayhistory_eraser":{"backend_roles":["arn:aws:iam::123456789012:role/session-eraser"],"users":["admin"],"hosts":[]}}')"
expect "02 readback refuses an eraser mapping that also names a user" '[[ "$o" == BAD* ]]'
expect "05 parses inline backends (M9)" 'grep -q "edge-deny" "$KIT/05-ingress.sh" && grep -q "describe-target-health" "$KIT/05-ingress.sh"'
expect "06 restarts relay-control on a changed secret (M8)" 'grep -q "rollout restart" "$KIT/06-okta.sh"'
expect "06 handles an existing app (orphan)" 'grep -q "OKTA_EXISTING" "$KIT/06-okta.sh"'

# 9 05 render (offline) --------------------------------------------------------
o="$(cd "$SK" && sed -i.bak "s#CERT_ARN='<x>'#CERT_ARN=arn:aws:acm:us-west-2:1:certificate/x#" env.sh && bash 05-ingress.sh --render 2>&1)"
expect "05 --render: scheme internal and 4 hosts" 'grep -q "scheme: internal" <<<"$o" && [[ $(grep -c "host: " <<<"$o") -ge 4 ]]'

o="$(cd "$SK" && ALB_SCHEME=internet-facing ALB_INBOUND_CIDRS=10.0.0.0/8 bash 05-ingress.sh --render 2>&1)"
expect "05 --render with ALB_INBOUND_CIDRS adds the annotation" 'grep -q "inbound-cidrs: 10.0.0.0/8" <<<"$o"'
expect "03b refuses without RDS_ADMIN_SECRET_ARN" '! (cd "$SK" && env -u RDS_ADMIN_SECRET_ARN bash 03b-rekey-logins.sh x </dev/null >/dev/null 2>&1)'
o="$(cd "$SK" && RDS_ADMIN_SECRET_ARN=a bash 03b-rekey-logins.sh "x;drop" </dev/null 2>&1)"; expect "03b refuses a bad login name" 'grep -q "not a login name" <<<"$o"'


# 10 failure modes from the 12-01 re-check (each reproduces Codex's case) ----
B2="$T/bin2"; mkdir -p "$B2"
# kubectl: scenario-driven (STUB_*), records mutations in $T/k.log
cat > "$B2/kubectl" <<'X'
#!/usr/bin/env bash
a="$*"; echo "$a" >> "$T_LOG/k.log"; env | grep -E "^AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY|SESSION_TOKEN)=" >> "$T_LOG/k.env" || true
case "$a" in
  *"get secret agent-relay-secrets -o jsonpath={.metadata.resourceVersion}"*)
     if [[ -e "$T_LOG/rv.first" ]]; then echo -n "${STUB_RV2:-100}"; else : > "$T_LOG/rv.first"; echo -n 100; fi ;;
  *"get deployment.apps/relay-control -o json"*) echo '{"spec":{"selector":{"matchLabels":{"app":"relay-control"}}}}' ;;
  *"get pods -l app=relay-control -o json"*)
     if [[ -n "${STUB_RC_PODS:-}" ]]; then echo "$STUB_RC_PODS"; else echo '{"items":[{"metadata":{"name":"rc-1"},"status":{"startTime":"2099-01-01T00:00:00Z","conditions":[{"type":"Ready","status":"True"}]}},{"metadata":{"name":"rc-2"},"status":{"startTime":"2099-01-01T00:00:01Z","conditions":[{"type":"Ready","status":"True"}]}}]}'; fi ;;
  *"rollout restart"*) [[ -n "${STUB_RESTART_FAIL:-}" ]] && { echo "error: forbidden" >&2; exit 1; }; exit 0 ;;
  *"get secret agent-relay-secrets -o jsonpath={.data.oidc-client-secret}"*)
     [[ -n "${STUB_DEPLOYED_FORBIDDEN:-}" ]] && { echo 'Error from server (Forbidden): secrets "agent-relay-secrets" is forbidden' >&2; exit 1; }
     [[ -n "${STUB_DEPLOYED_SECRET:-}" ]] && { printf '%s' "$STUB_DEPLOYED_SECRET" | base64; exit 0; }; exit 0 ;;
  *"get secret agent-relay-secrets -o jsonpath"*)
     [[ -n "${STUB_JSONPATH_FAIL:-}" ]] && { echo 'Error from server (InternalError): etcdserver: request timed out' >&2; exit 1; }
     [[ -n "${STUB_SECRET_PRESENT:-}" ]] && { printf '%s' "U1lOVEhfRU5DX0tFWV9WQUxVRQ=="; exit 0; }
     echo 'Error from server (NotFound): secrets "agent-relay-secrets" not found' >&2; exit 1 ;;
  *"get secret agent-relay-secrets -o json"*)
     if [[ -n "${STUB_SECRET_PRESENT:-}" ]]; then
       echo '{"type":"Opaque","metadata":{"name":"agent-relay-secrets","namespace":"agent-relay"},"data":{"selfhost-encryption-key":"U1lOVEhfRU5DX0tFWV9WQUxVRQ==","SUMMARY_MASTER_KEYS":"U1lOVEhfRU5DX0tFWV9WQUxVRQ==","database-url":"U1lOVEhfREJfUEFTU1dPUkQ="}}'; exit 0; fi
     echo 'Error from server (NotFound): secrets "agent-relay-secrets" not found' >&2; exit 1 ;;
  *"get secret "*" -o json"*)
     n="${a#*get secret }"; n="${n%% *}"
     if [[ -n "${STUB_SECRET_DENY:-}" ]]; then echo "Error from server (Forbidden): secrets \"$n\" is forbidden" >&2; exit 1; fi
     echo "Error from server (NotFound): secrets \"$n\" not found" >&2; exit 1 ;;
  *"get deploy -o json"*) echo '{"items":[' ; first=1
     for d in relay-control relaycast relay-webapp agent-relay-search-indexer agent-relay-read-api agent-relay-ingest-edge; do
       [[ $first == 1 ]] || echo ,; first=0; echo "{\"metadata\":{\"name\":\"$d\"},\"spec\":{\"replicas\":1},\"status\":{\"readyReplicas\":1}}"; done; echo ']}' ;;
  *"get deploy -o name"*) printf 'deployment.apps/relay-control\n' ;;
  *"get svc -o name"*) printf 'service/relay-control\nservice/relaycast\nservice/agent-relay-read-api\n' ;;
  *"get svc relay-control -o jsonpath"*|*"get svc relaycast -o jsonpath"*|*"get svc agent-relay-read-api -o jsonpath"*) echo 80 ;;
  *"get svc "*" -o json"*) echo '{"spec":{"ports":[{"port":80,"name":"http"},{"port":8080},{"port":8787}]}}' ;;
  *"get --raw"*"login-config"*) if [[ -n "${STUB_LOGIN_CONFIG_FIRST_OFF:-}" && ! -e "$T_LOG/lc.first" ]]; then : > "$T_LOG/lc.first"; echo '{"methods":["password"],"oidc":null}'; exit 0; fi
     if [[ -n "${STUB_LOGIN_CONFIG+set}" ]]; then printf '%s' "$STUB_LOGIN_CONFIG"; else echo '{"methods":["password"],"oidc":{"displayName":"Okta"}}'; fi ;;
  *"get --raw"*) echo ok ;;
  *"exec"*SELFHOST_OIDC*)   # the in-pod Okta probe
     n=$(cat "$T_LOG/probe.n" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "$T_LOG/probe.n"
     if [[ -n "${STUB_PROBE_FIRST:-}" && $n == 1 ]]; then echo "$STUB_PROBE_FIRST"; exit 0; fi
     if [[ -n "${STUB_PROBE_RC2:-}" && "$a" == *"pod/rc-2"* ]]; then echo "$STUB_PROBE_RC2"; exit 0; fi
     if [[ -n "${STUB_PROBE:-}" ]]; then echo "$STUB_PROBE"; exit 0; fi
     h=$(printf '%s' "${STUB_DEPLOYED_SECRET:-x}" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64); echo "OK invalid_grant sha=$h" ;;
  *"exec"*) echo "OK" ;;
  *"get ingress"*"jsonpath"*) echo "internal-alb.example" ;;
  *"get job kit-rekey-logins -o jsonpath"*) echo "${STUB_JOB:-/1}" ;;
  *"get job kit-db-ownership -o jsonpath"*) echo "1/" ;;
  *"logs job/kit-db-ownership"*) printf '%b' "${STUB_DBCHECK_LOG:-}" ;;
  *"logs job/kit-rekey-logins"*) printf '%b' "${STUB_REKEY_LOG:-}" ;;
  *"create secret generic kit-rekey-logins"*) [[ -n "${STUB_SECRET_CREATE_FAIL:-}" ]] && { echo "error: connection refused" >&2; exit 1; }; exit 0 ;;
  *"get cm rds-ca"*) exit 0 ;;
  *"apply -f -"*) cat >/dev/null 2>&1 || true ;;
  *"get pods -o wide"*) echo ok ;;
  *"rollout status"*) [[ -n "${STUB_ROLLOUT_FAIL:-}" ]] && { echo 'error: timed out waiting for the condition' >&2; exit 1; }; exit 0 ;;
  *) exit 0 ;;
esac
X
cat > "$B2/helm" <<'X'
#!/usr/bin/env bash
echo "helm $*" >> "$T_LOG/argv.log"
case "$*" in *" status "*) echo "${STUB_HELM_STATUS:-Error: release: not found}" >&2; exit 1 ;;
  *" upgrade "*) [[ -n "${STUB_HELM_UPGRADE_FAIL:-}" ]] && { echo "Error: UPGRADE FAILED: timed out" >&2; exit 1; }; exit 0 ;; *" test "*) echo "HEALTHY: 30 check(s) ok" ;; *) exit 0 ;; esac
X
cat > "$B2/aws" <<'X'
#!/usr/bin/env bash
case "$*" in
  *"get-secret-value"*) echo '{"username":"postgres","password":"x"}' ;;
  *"describe-domain"*) echo "vpc-os.example" ;;
  *"export-credentials"*) echo '{"Version":1,"AccessKeyId":"AKIASTUBSTUBSTUBSTUB","SecretAccessKey":"SYNTH_SIGNING_SECRET","SessionToken":"SYNTH_SESSION"}' ;;
  *"describe-load-balancers"*) echo "arn:lb" ;;
  *"describe-target-groups"*) printf '%s' "${STUB_TGS:-}" ;;
  *"describe-target-health"*) printf '%s' "${STUB_TG_STATE:-healthy}" ;;
  *"describe-certificate"*) printf '%s' "${STUB_CERT_JSON:-$(printf '{"Certificate":{"Status":"ISSUED","SubjectAlternativeNames":["%s","*.%s"]}}' "$DOMAIN" "$DOMAIN")}" ;;
  *) exit 0 ;;
esac
X
# curl: OpenSearch API (records PUTs) and the public edge
cat > "$B2/curl" <<'X'
#!/usr/bin/env bash
out=""; url=""; m=GET; prev=""; data=""; hdr=""
for x in "$@"; do case "$prev" in -o) out="$x";; -X) m="$x";; --data-binary) data="$x";; -D) hdr="$x";; esac; [[ "$x" == https://* ]] && url="$x"; prev="$x"; done
[[ -n "$hdr" ]] && : > "$hdr"
[[ "$data" == "@-" ]] && cat > /dev/null
SECF="$T_LOG/okta-secrets.json"; [[ -f "$SECF" ]] || echo "${STUB_OKTA_SECRETS:-[]}" > "$SECF"
echo "$m $url $data" >> "$T_LOG/curl.log"
W=0; [[ " $* " == *" -w "* ]] && W=1
w(){ if (( W )); then [[ -n "$out" && "$out" != /dev/null ]] && printf '%s' "$2" > "$out"; printf '%s' "$1"; else printf '%s' "$2"; fi; }
case "$url" in
  *127.0.0.1*) exit 0 ;;
  *authinfo*) w 200 '{"user_name":"admin","backend_roles":[]}' ;;
  *rolesmapping/*) if [[ $m == GET ]]; then c="${STUB_MAP_GET:-200}"; body="${STUB_MAP_BODY:-}"; [[ "$c" != 404 || -n "$body" ]] || body='{"status":"NOT_FOUND","message":"Resource not found"}'; w "$c" "$body"; else w 200 '{}'; fi ;;
  *roles/*) if [[ $m == GET ]]; then w 404 '{"status":"NOT_FOUND","message":"Resource not found"}'; else w 200 '{}'; fi ;;
  *okta.example/.well-known*) w 200 '{"issuer":"https://org.okta.example"}' ;;
  *okta.example/api/v1/users/me*) w 200 '{"id":"admin"}' ;;
  *okta.example/api/v1/groups*) w 200 '[{"id":"g1","profile":{"name":"g"}}]' ;;
  *okta.example/api/v1/apps/app1/credentials/secrets/*/lifecycle*) w 200 '{}' ;;
  *okta.example/api/v1/apps/app1/credentials/secrets/*) if [[ $m == DELETE ]]; then id="${url##*/}"; jq --arg i "$id" '[.[] | select(.id != $i)]' "$SECF" > "$SECF.n" && mv "$SECF.n" "$SECF"; w 204 ''; fi ;;
  *okta.example/api/v1/apps/app1/credentials/secrets*) if [[ $m == POST && -n "${STUB_OKTA_SECRET_POST_FAIL:-}" ]]; then w 429 '{"errorSummary":"rate limit"}'; exit 22; fi; if [[ $m == POST ]]; then jq '. + [{"id":"snew","created":"9","client_secret":"SYNTH_NEW_CLIENT_SECRET"}]' "$SECF" > "$SECF.n" && mv "$SECF.n" "$SECF"; w 200 '{"id":"snew","client_secret":"SYNTH_NEW_CLIENT_SECRET"}'; else w 200 "$(cat "$SECF")"; fi ;;
  *okta.example/api/v1/apps/app1/groups*) G="${STUB_OKTA_APP_GROUPS:-}"; [[ -n "$G" ]] || G='[{"id":"g1"}]'; if [[ $m == PUT ]]; then w 200 '{}'; else w 200 "$G"; fi ;;
  *okta.example/api/v1/apps/app1/users*after=p2*) w 200 "${STUB_OKTA_APP_USERS_P2:-[]}" ;;
  *okta.example/api/v1/apps/app1/users*) [[ -n "${STUB_OKTA_APP_USERS_P2:-}" && -n "$hdr" ]] && printf 'HTTP/1.1 200 OK\r\nlink: <https://org.okta.example/api/v1/apps/app1/users?limit=200>; rel="self"\r\nlink: <https://org.okta.example/api/v1/apps/app1/users?after=p2&limit=200>; rel="next"\r\n\r\n' > "$hdr"
     w 200 "${STUB_OKTA_APP_USERS:-[]}" ;;
  *okta.example/api/v1/apps/app1/lifecycle*) w 200 '{}' ;;
  *okta.example/api/v1/apps*) if [[ $m == POST && -n "${STUB_OKTA_CREATE_FAIL:-}" ]]; then w 500 '{"errorSummary":"boom"}'; exit 22; fi
     if [[ $m == POST ]]; then w 200 '{"id":"app1","credentials":{"oauthClient":{"client_id":"cid1","client_secret":"SYNTH_CREATED_SECRET"}}}'; else w 200 "${STUB_OKTA_APPS:-[]}"; fi ;;
  *history.*) [[ -n "${STUB_HISTORY_DNS:-}" ]] && { printf '000'; exit 6; }; w 404 "" ;;
  *) w 200 '{"methods":["password"],"oidc":{"displayName":"Okta"}}' ;;
esac
X
REALJQ="$(command -v jq)"
printf '#!/usr/bin/env bash\necho "jq $*" >> "$T_LOG/argv.log"\n[[ -n "${STUB_JQ_FAIL_MERGE:-}" && "$*" == *"-s .[0] + .[1]"* ]] && exit 7\nexec %s "$@"\n' "$REALJQ" > "$B2/jq"
chmod +x "$B2"/*
export T_LOG="$T"
FK="$T/fk"; mkdir -p "$FK"; cp -R "$KIT"/*.sh "$KIT"/redact.py "$KIT"/vendor "$FK"/; seed_vendor "$FK"; cp "$SK/env.sh" "$FK/env.sh"
cp "$SK/vendor/scripts/selfhost/configure-rds.sh" "$FK/vendor/scripts/selfhost/configure-rds.sh"
# a diagnostic stub (exit + report by scenario), checksums refreshed
cat > "$FK/vendor/scripts/support/diagnose-install.py" <<'X'
import sys, json, os
a = sys.argv
if "--write-token-kubeconfig" in a: sys.exit(4)
out = a[a.index("--output")+1] if "--output" in a else None
mode = os.environ.get("STUB_DIAG", "pass")
if mode == "exists": print("Could not create report file", file=sys.stderr); sys.exit(2)
if out:
    allowed = [{"check":"database","status":"UNKNOWN","detail":"not-requested-cluster-only"},
               {"check":"podidentity.x.s3","status":"UNKNOWN","detail":"S3 read: not simulated (aws-access-denied)."}]
    other = [{"check":"search.opensearch","status":"UNKNOWN","detail":"could not reach the cluster"}]
    checks = {"partial": allowed + [other[0]], "partial_allowed": allowed}.get(mode, [])
    s = {"PASS":50,"FAIL":0,"UNKNOWN":len(checks)}
    json.dump({"summary": s, "checks": checks}, open(out, "x"))
sys.exit({"pass":0,"partial":2,"partial_allowed":2}.get(mode, 0))
X
( cd "$FK/vendor" && : > SHA256SUMS && for f in scripts/selfhost/configure-rds.sh scripts/selfhost/eks-alb-ingress.sh scripts/support/diagnose-install.py; do
    printf '%s  %s\n' "$( (sha256sum "$f" 2>/dev/null || shasum -a 256 "$f") | cut -d' ' -f1)" "$f" >> SHA256SUMS; done )
sed -i.bak "s#CERT_ARN='<x>'#CERT_ARN=arn:aws:acm:us-west-2:1:certificate/x#; s#^export STATE_DIR=.*#export STATE_DIR=$T/fstate#; s#OKTA_ORG='<x>'#OKTA_ORG=https://org.okta.example#" "$FK/env.sh"
fk() { ( cd "$FK" && PATH="$B2:$PATH" "$@" 2>&1 ); }

# H1: 06's render/upgrade error captures and quoted/block YAML values are redacted
o="$(printf '%s\n' 'password: "SYNTH_FIRST SYNTH_SECOND"' 'api_token: |' '  SYNTH_BLOCK_VALUE' 'Error: password=SYNTH_RENDER_CREDENTIAL' 'client_secret=SYNTH_UPGRADE_CREDENTIAL' | python3 "$KIT/redact.py")"
o2="$(printf '%s\n' 'api_token: | # operator note' '  SYNTH_COMMENTED_BLOCK' 'password: >-2' '    SYNTH_CHOMP_BLOCK' 'password: "SYNTH_ML_ONE' '  SYNTH_ML_TWO" # tail' "secret: 'a''b" "  SYNTH_SQ_TWO'" 'after: KEPT_PLAIN' | python3 "$KIT/redact.py")"
for x in SYNTH_COMMENTED_BLOCK SYNTH_CHOMP_BLOCK SYNTH_ML_ONE SYNTH_ML_TWO SYNTH_SQ_TWO; do
  grep -q "$x" <<<"$o2" && t_bad "H1 redact removes $x (block with comment/indicators, multi-line quoted)" || t_ok "H1 redact removes $x (block with comment/indicators, multi-line quoted)"; done
expect "H1 redact resumes after a multi-line quoted value" 'grep -q "after: KEPT_PLAIN" <<<"$o2"'
for x in SYNTH_SECOND SYNTH_FIRST SYNTH_BLOCK_VALUE SYNTH_RENDER_CREDENTIAL SYNTH_UPGRADE_CREDENTIAL; do
  grep -q "$x" <<<"$o" && t_bad "H1 redact removes $x (quoted/block/error forms)" || t_ok "H1 redact removes $x (quoted/block/error forms)"; done
cat > "$FK/t-h1.sh" <<'X'
source "$(dirname "$0")/lib.sh"; mkdir -p "$EVID"; echo "$EVID" > "$T_LOG/evid"
eval "$(sed -n '/^render_or_restore() {/,/^}/p' 06-okta.sh)"
helm_render_release() { echo "Error: render failed password=SYNTH_RENDER_CREDENTIAL" >&2; return 1; }
cp "$VALUES" "$VALUES.okta.bak"; render_or_restore
X
fk bash t-h1.sh >/dev/null
expect "H1 06 render error is redacted in evidence" '! grep -rq SYNTH_RENDER_CREDENTIAL "$(cat "$T/evid")" && grep -q REDACTED "$(cat "$T/evid")/render.err"'
cat > "$FK/t-h1b.sh" <<'X'
source "$(dirname "$0")/lib.sh"; mkdir -p "$EVID"; echo "$EVID" > "$T_LOG/evid"
eval "$(sed -n '/^upgrade_and_check() {/,/^}/p' 06-okta.sh)"
helm_upgrade_release() { echo "Error: UPGRADE FAILED client_secret=SYNTH_UPGRADE_CREDENTIAL"; return 1; }
upgrade_and_check 0
X
fk bash t-h1b.sh >/dev/null
expect "H1 06 helm upgrade output is redacted in evidence" '! grep -rq SYNTH_UPGRADE_CREDENTIAL "$(cat "$T/evid")" && [[ -s "$(cat "$T/evid")/helm-upgrade.txt" ]]'

# H3: 07 --no-edge healthy control passes; history DNS failure and diagnostic exit 2 (report exists) fail
o="$(fk bash 07-verify.sh)"; rc=$?
expect "H3 control: healthy 07 exits 0" '[[ $rc == 0 ]]'
o="$(STUB_HISTORY_DNS=1 fk bash 07-verify.sh)"; rc=$?
expect "H3 history curl exit 6 (000) fails 07, no 000000" '[[ $rc == 1 ]] && grep -q "history.*ERR6" <<<"$o" && ! grep -q 000000 <<<"$o"'
o="$(STUB_DIAG=exists fk bash 07-verify.sh)"; rc=$?
expect "H3 diagnostic exit 2 without a fresh report fails 07" '[[ $rc == 1 ]] && grep -q "did not complete cleanly" <<<"$o"'
o="$(STUB_DIAG=partial fk bash 07-verify.sh)"; rc=$?
expect "H3 diagnostic PARTIAL with a fresh report: 07 passes (UNKNOWN warned)" '[[ $rc == 0 ]] && grep -q "3 UNKNOWN" <<<"$o"'
o="$(STUB_DIAG=partial_allowed fk bash 07-verify.sh --final)"; rc=$?
expect "review: 07 --final passes when the only UNKNOWNs are skipped database rows + IAM simulation" '[[ $rc == 0 ]] && grep -q "2 expected" <<<"$o"'
o="$(STUB_DIAG=partial fk bash 07-verify.sh --final --no-edge)"; rc=$?
expect "H3 PARTIAL fails 07 --final" '[[ $rc == 1 ]]'
a1="$(cd "$FK" && bash -c 'source ./lib.sh; echo $EVID')"; a2="$(cd "$FK" && bash -c 'source ./lib.sh; echo $EVID')"
expect "H3 evidence directories are unique within the same second" '[[ "$a1" != "$a2" ]]'

# H4: Secret reads denied -> 03 stops before the installer; fresh namespace proceeds
rm -f "$T/ran"
o="$(STUB_SECRET_DENY=1 STUB_MARK="$T/ran" RDS_ADMIN_SECRET_ARN=a fk bash 03-install.sh)"; rc=$?
expect "H4 denied Secret reads: 03 exits non-zero and the installer never runs" '[[ $rc != 0 && ! -e "$T/ran" ]] && grep -q "no verified backup" <<<"$o"'
rm -f "$T/ran"
o="$(STUB_MARK="$T/ran" RDS_ADMIN_SECRET_ARN=a fk bash 03-install.sh)"; rc=$?
expect "H4 proven fresh namespace (NotFound + no release): 03 proceeds" '[[ -e "$T/ran" ]] && grep -q "fresh install" <<<"$o"'

# H4: only helm's own "release: not found" means fresh; an unreachable cluster/context stops 03
rm -f "$T/ran"
o="$(STUB_HELM_STATUS='Error: Kubernetes cluster unreachable: context "stub" not found' STUB_MARK="$T/ran" RDS_ADMIN_SECRET_ARN=a fk bash 03-install.sh)"; rc=$?
expect "H4 helm 'context not found' with no Secrets: 03 stops before the installer" '[[ $rc != 0 && ! -e "$T/ran" ]] && grep -q "can.t tell whether" <<<"$o"'
# H4: a failed encryption-key re-read is a hard stop
rm -f "$T/ran"
o="$(STUB_SECRET_PRESENT=1 STUB_JSONPATH_FAIL=1 STUB_MARK="$T/ran" RDS_ADMIN_SECRET_ARN=a fk bash 03-install.sh)"; rc=$?
expect "H4 encryption-key re-read fails: 03 stops before the installer" '[[ $rc != 0 && ! -e "$T/ran" ]] && grep -q "can.t re-read" <<<"$o"'
# H4: Secret values never appear in any process argv (kubectl, jq, helm recorders)
rm -f "$T/ran" "$T/argv.log" "$T/k.log"
o="$(STUB_SECRET_PRESENT=1 STUB_MARK="$T/ran" RDS_ADMIN_SECRET_ARN=a fk bash 03-install.sh)"; rc=$?
expect "H4 control: existing install with a good backup runs the installer" '[[ -e "$T/ran" ]] && grep -q "backup has the deployed selfhost-encryption-key" <<<"$o"'
expect "H4 no Secret value (base64 or decoded) in any recorded argv" '[[ -s "$T/argv.log" ]] && ! cat "$T/argv.log" "$T/k.log" | grep -qE "U1lOVEhf|SYNTH_ENC_KEY_VALUE|SYNTH_DB_PASSWORD"'

# R2: master user and unrelated roles are refused before any file or Job
rm -rf "$T/fstate" "$T/k.log"
o="$(REKEY_CONFIRM=yes RDS_ADMIN_SECRET_ARN=a fk bash 03b-rekey-logins.sh postgres)"; rc=$?
expect "R2 03b refuses the master login 'postgres'" '[[ $rc != 0 ]] && ! grep -q "create secret generic kit-rekey" "$T/k.log" 2>/dev/null && [[ ! -d "$T/fstate/rekey-pending" ]]'
o="$(REKEY_CONFIRM=yes RDS_ADMIN_SECRET_ARN=a fk bash 03b-rekey-logins.sh app_reporting)"; rc=$?
expect "R2 03b refuses a role outside the release's dedicated set" '[[ $rc != 0 ]] && grep -q "not one of the release" <<<"$o"'

# R1: convergent re-key. Wrapper outcomes (job log stubbed):
W03b() { STUB_JOB="$1" STUB_REKEY_LOG="$2" REKEY_POLL=0 REKEY_CONFIRM=yes RDS_ADMIN_SECRET_ARN=a fk bash 03b-rekey-logins.sh ${3:-control_owner hoopdb_owner}; }
JR() { ls "$T"/fstate/rekey-pending/*/journal 2>/dev/null | head -1; }
rm -rf "$T/fstate"
o="$(W03b /1 'ALTER_EXIT 3\nAUTH_FAIL control_owner: password authentication failed\nAUTH_FAIL hoopdb_owner: password authentication failed\n')"; rc=$?
P1="$(cat "$T"/fstate/rekey-pending/*/pw-hoopdb_owner 2>/dev/null)"
expect "R1 ALTER failed: journal + pending passwords kept, nothing published, no Next" '[[ $rc != 0 && -n "$(JR)" && -n "$P1" && ! -e "$T/fstate/passwords/hoopdb_owner" ]] && ! grep -q "Next:" <<<"$o"'
rm -f "$T/ran"; o="$(STUB_MARK="$T/ran" RDS_ADMIN_SECRET_ARN=a fk bash 03-install.sh)"; rc=$?
expect "R1 03 refuses while the journal exists" '[[ $rc != 0 && ! -e "$T/ran" ]] && grep -q "unfinished 03b" <<<"$o"'
o="$(W03b /1 'ALTER_EXIT 2\nAUTH_OK control_owner\nAUTH_FAIL hoopdb_owner: could not translate host name\n' ' ')"; rc=$?
expect "R1 partial (one login proven): journal kept, same passwords (never regenerated), nothing published" '[[ $rc != 0 && "$(cat "$T"/fstate/rekey-pending/*/pw-hoopdb_owner)" == "$P1" && ! -e "$T/fstate/passwords/control_owner" ]]'
o="$(W03b '' '')"; rc=$?
expect "R1 job outcome unknown (no status, no log): journal kept" '[[ $rc != 0 && -n "$(JR)" && ! -e "$T/fstate/passwords/hoopdb_owner" ]]'
o="$(STUB_SECRET_CREATE_FAIL=1 W03b '' '' ' ')"; rc=$?
expect "R1 interrupted before the Job (Secret create fails): journal and passwords kept" '[[ $rc != 0 && "$(cat "$T"/fstate/rekey-pending/*/pw-hoopdb_owner)" == "$P1" ]]'
rm -rf "$T/fstate/passwords"; echo "not a folder" > "$T/fstate/passwords"   # publish cannot write
o="$(W03b 1/ 'ALTER_EXIT 0\nAUTH_OK control_owner\nAUTH_OK hoopdb_owner\n' ' ')"; rc=$?
rm -f "$T/fstate/passwords"
expect "R1 publish interrupted (passwords folder unusable): journal kept even though every sign-in passed" '[[ $rc != 0 && -n "$(JR)" && ! -d "$T/fstate/passwords" ]]'
o="$(W03b 1/ 'ALTER_EXIT 0\nAUTH_OK control_owner\nAUTH_OK hoopdb_owner\n' ' ')"; rc=$?
expect "R1 rerun converges: published (read back) with the original pending passwords, then the journal is gone" '[[ $rc == 0 && "$(cat "$T/fstate/passwords/hoopdb_owner")" == "$P1" && -z "$(JR)" ]] && grep -q "DONE" <<<"$o"'
# bulls96_digest_narrative is NOLOGIN by default: a local password file, never a re-key or sign-in.
rm -f "$T/fstate/passwords/bulls96_digest_narrative"
o="$(W03b 1/ 'ALTER_EXIT 0\nAUTH_OK control_owner\n' 'control_owner bulls96_digest_narrative')"; rc=$?
expect "R1 the NOLOGIN digest narrative role gets a local password file and is not re-keyed" '[[ $rc == 0 && -s "$T/fstate/passwords/bulls96_digest_narrative" && -z "$(JR)" ]] && grep -q "bulls96_digest_narrative: NOLOGIN by default, so not re-keyed" <<<"$o" && grep -q "DONE" <<<"$o"'
: > "$T/k.log"
o="$(W03b 1/ '' 'bulls96_digest_narrative')"; rc=$?
expect "R1 only the digest narrative role listed: nothing to re-key, no Job" '[[ $rc == 0 ]] && grep -q "nothing to re-key" <<<"$o" && ! grep -q "create secret generic kit-rekey" "$T/k.log" && [[ -z "$(JR)" ]]'
o="$(PROVISION_DIGEST_NARRATIVE_LOGIN=1 W03b 1/ 'ALTER_EXIT 0\nAUTH_FAIL bulls96_digest_narrative: password authentication failed\n' 'bulls96_digest_narrative')"; rc=$?
expect "R1 PROVISION_DIGEST_NARRATIVE_LOGIN=1 re-keys the digest narrative login like any other" '[[ $rc != 0 && -n "$(JR)" ]] && ! grep -q "nothing to re-key" <<<"$o"'
rm -rf "$T"/fstate/rekey-pending
o="$(PROVISION_DIGEST_NARRATIVE_LOGIN=1 W03b 1/ 'ALTER_EXIT 0\nAUTH_NOLOGIN bulls96_digest_narrative: the password was accepted, but the role is NOLOGIN\n' 'bulls96_digest_narrative')"; rc=$?
expect "R1 the opt-in re-key of a NOLOGIN digest role names its fix (ALTER ROLE ... LOGIN) and keeps the journal" \
  '[[ $rc != 0 && -n "$(JR)" ]] && grep -q "bulls96_digest_narrative is NOLOGIN (its new password was accepted)" <<<"$o" && grep -q "ALTER ROLE bulls96_digest_narrative LOGIN; then rerun 03b" <<<"$o"'
rm -rf "$T"/fstate/rekey-pending
: > "$T/k.log"
o="$(PROVISION_DIGEST_NARRATIVE_LOGIN=yes W03b 1/ '' 'control_owner bulls96_digest_narrative')"; rc=$?
expect "R1 PROVISION_DIGEST_NARRATIVE_LOGIN other than 0 or 1 refuses before anything is written" \
  '[[ $rc != 0 ]] && grep -q "PROVISION_DIGEST_NARRATIVE_LOGIN must be 0 or 1 (got .yes.)" <<<"$o" && [[ ! -s "$T/k.log" && -z "$(JR)" ]]'

# R1: the embedded Job script against a stateful psql "server"
RJ="$(ls -t "$FK"/evidence/*03b-rekey-logins*/rekey.sh | head -1)"; JD="$T/job"; rm -rf "$JD"; mkdir -p "$JD/s" "$JD/w" "$JD/bin" "$JD/db"
printf 'control_owner\nhoopdb_owner\n' > "$JD/s/roles"; echo pw1 > "$JD/s/pw-control_owner"; echo pw2 > "$JD/s/pw-hoopdb_owner"
echo postgres > "$JD/s/PGUSER"; echo x > "$JD/s/PGPASSWORD"
cat > "$JD/bin/psql" <<'X'
#!/usr/bin/env bash
a="$*"; echo "psql $a" >> "$JD_DB/calls"
user=""; prev=""; for x in "$@"; do [[ "$prev" == -U ]] && user="$x"; prev="$x"; done
if [[ "$a" == *" -f "* ]]; then
  cp "${a##* -f }" "$JD_DB/last.sql"
  case "${PSQL_TX:-ok}" in
    ok) for r in control_owner hoopdb_owner; do cat "$JD_S/pw-$r" > "$JD_DB/pw-$r"; done; exit 0 ;;
    partial) cat "$JD_S/pw-control_owner" > "$JD_DB/pw-control_owner"; echo "server closed the connection" >&2; exit 2 ;;
    drop) for r in control_owner hoopdb_owner; do cat "$JD_S/pw-$r" > "$JD_DB/pw-$r"; done; echo "server closed the connection" >&2; exit 2 ;;
    fail) echo "ERROR: permission denied" >&2; exit 3 ;;
  esac
fi
if [[ "$a" == *"select 1"* ]]; then
  case "${PSQL_LOGIN:-real}" in
    dns) echo 'psql: error: could not translate host name "db" to address' >&2; exit 2 ;;
    connect_denied) echo 'psql: error: connection to server failed: FATAL:  permission denied for database "postgres"' >&2; exit 2 ;;
    # a real remote error: host, address and port come before FATAL (well past 120 characters)
    nologin) echo "psql: error: connection to server at \"agent-relay-db.cluster-abcdefghijkl.us-west-2.rds.amazonaws.com\" (10.0.12.34), port 5432 failed: FATAL:  role \"$user\" is not permitted to log in" >&2; exit 2 ;;
  esac
  [[ "$PGPASSWORD" == "$(cat "$JD_DB/pw-$user" 2>/dev/null)" ]] && { echo 1; exit 0; }
  echo "psql: error: FATAL:  password authentication failed for user \"$user\"" >&2; exit 2
fi
exit 0
X
chmod +x "$JD/bin/psql"
job() { ( cd "$JD" && [[ -n "${KEEPDB:-}" ]] || rm -f "$JD/db/"*; JD_DB="$JD/db" JD_S="$JD/s" SECRET_DIR="$JD/s" WORK_DIR="$JD/w" PATH="$JD/bin:$PATH" "$@" bash "$RJ" 2>&1 ); }
o="$(job env)"; rc=$?
expect "R1 job: one session with BEGIN, both ALTERs, COMMIT; both sign in; no marker/COMMENT/schema" '[[ $rc == 0 && $(grep -c "^AUTH_OK" <<<"$o") == 2 ]] && grep -q "^BEGIN;" "$JD/db/last.sql" && [[ $(grep -c "^ALTER ROLE" "$JD/db/last.sql") == 2 ]] && ! grep -qiE "COMMENT|marker|SCHEMA" "$JD/db/last.sql" "$RJ"'
o="$(job env PSQL_TX=partial)"; rc=$?
expect "R1 job: partial ALTER then a dropped connection: one AUTH_OK, one AUTH_FAIL, exit != 0" '[[ $rc != 0 ]] && grep -q "^AUTH_OK control_owner" <<<"$o" && grep -q "^AUTH_FAIL hoopdb_owner" <<<"$o"'
o="$(KEEPDB=1 job env)"; rc=$?
expect "R1 job: rerun after the partial ALTER converges (both AUTH_OK)" '[[ $rc == 0 && $(grep -c "^AUTH_OK" <<<"$o") == 2 ]]'
printf 'bulls96_digest_narrative\ncontrol_owner\n' > "$JD/s/roles"; echo pw3 > "$JD/s/pw-bulls96_digest_narrative"
o="$(job env PSQL_LOGIN=nologin)"; rc=$?
expect "R1 job: a NOLOGIN refusal after a long remote error prefix is AUTH_NOLOGIN for the digest role only (others fail closed)" \
  '[[ $rc != 0 ]] && grep -qx "AUTH_NOLOGIN bulls96_digest_narrative: the password was accepted, but the role is NOLOGIN" <<<"$o" && grep -q "^AUTH_FAIL control_owner" <<<"$o"'
printf 'control_owner\nhoopdb_owner\n' > "$JD/s/roles"; rm -f "$JD/s/pw-bulls96_digest_narrative"
o="$(job env PSQL_TX=drop)"; rc=$?
expect "R1 job: committed then the connection dropped: proven by sign-in (exit 0)" '[[ $rc == 0 && $(grep -c "^AUTH_OK" <<<"$o") == 2 ]]'
o="$(job env PSQL_TX=fail)"; rc=$?
expect "R1 job: ALTER refused: both AUTH_FAIL, exit != 0" '[[ $rc != 0 && $(grep -c "^AUTH_FAIL" <<<"$o") == 2 ]]'
o="$(job env PSQL_LOGIN=dns)"; rc=$?
expect "R1 job: sign-in fails closed on DNS errors" '[[ $rc != 0 && $(grep -c "^AUTH_FAIL" <<<"$o") == 2 ]] && ! grep -q "^AUTH_OK" <<<"$o"'
o="$(job env PSQL_LOGIN=connect_denied)"; rc=$?
expect "R1 job: the exact post-auth CONNECT denial counts as authenticated" '[[ $rc == 0 && $(grep -c "^AUTH_OK" <<<"$o") == 2 ]]'
rm -rf "$T/fstate"

# M1: custom scopes/redirectUrl/allowHttpIssuer must not survive --off (real chart 0.7.91)
if [[ -n "${CH:-}" && -n "${REALHELM:-}" ]]; then
  cp "$T/v-on.yaml" "$T/v.yaml"
  sv '[[["relay-control","auth","oidc","scopes"],"[openid, email]",true],[["relay-control","auth","oidc","redirectUrl"],"https://ar.example.org/login/oidc/callback",false],[["relay-control","auth","oidc","allowHttpIssuer"],"true",true]]'
  out="$(r)"; expect "M1 setup: Okta on with custom scopes/redirectUrl/allowHttpIssuer renders" '! grep -q "^Error" <<<"$out"'
  OFFS="$(sed -n "/^OFF_SETTINGS='/,/]]'$/p" "$KIT/06-okta.sh" | sed "1s/^OFF_SETTINGS='//; \$s/'\$//")"
  sv "$OFFS"; out="$(r)"
  expect "M1 --off with custom OIDC settings renders on 0.7.91" '! grep -q "Error" <<<"$out" && ! grep -q SELFHOST_OIDC <<<"$out"'
fi

# M5: a failed (non-404) mapping GET aborts with no PUT to that mapping
rm -f "$T/curl.log"
o="$(STUB_MAP_GET=500 OS_AUTH=basic OS_ADMIN_PASSWORD_CMD='echo pw' fk bash 02-opensearch-roles.sh)"; rc=$?
expect "M5 mapping GET 500: 02 aborts, no PUT to any mapping or role" '[[ $rc != 0 ]] && ! grep -q "^PUT" "$T/curl.log"'
rm -f "$T/curl.log"
o="$(STUB_MAP_GET=200 STUB_MAP_BODY='{"relayhistory_indexer":{"backend_roles":["arn:aws:iam::1:role/other"],"users":["u1"],"hosts":[]},"relayhistory_reader":{"backend_roles":[],"users":[],"hosts":[]}}' OS_AUTH=basic OS_ADMIN_PASSWORD_CMD='echo pw' fk bash 02-opensearch-roles.sh)"
expect "M5 a good read keeps existing grants (other role + user) in the PUT" 'grep "^PUT .*rolesmapping/relayhistory_indexer" "$T/curl.log" | grep -q "role/other" && grep "^PUT .*rolesmapping/relayhistory_indexer" "$T/curl.log" | grep -q "\"u1\""'

# review threads: 02 sigv4 keeps the AWS chain intact for later kubectl calls
rm -f "$T/k.env" "$T/curl.log"
o="$(unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN; STUB_MAP_GET=404 OS_AUTH=sigv4 fk bash 02-opensearch-roles.sh)"; rc=$?
expect "review: 02 sigv4 never exports signing keys into later kubectl calls" '[[ -s "$T/k.log" ]] && ! grep -q AWS_ "$T/k.env" 2>/dev/null && grep -q "^PUT" "$T/curl.log"'
# 02 with ERASER_ROLE_ARN: the delete-only eraser role and its mapping, nothing without it
rm -f "$T/curl.log"
o="$(STUB_MAP_GET=404 OS_AUTH=basic OS_ADMIN_PASSWORD_CMD='echo pw' ERASER_ROLE_ARN=arn:aws:iam::123456789012:role/session-eraser fk bash 02-opensearch-roles.sh)"
expect "02 ERASER_ROLE_ARN: PUTs relayhistory_eraser (delete-by-query) and maps the role" 'grep "^PUT .*/roles/relayhistory_eraser" "$T/curl.log" | grep -q "indices:data/write/delete/byquery" && grep "^PUT .*rolesmapping/relayhistory_eraser" "$T/curl.log" | grep -q "role/session-eraser"'
rm -f "$T/curl.log"
o="$(STUB_MAP_GET=404 OS_AUTH=basic OS_ADMIN_PASSWORD_CMD='echo pw' fk bash 02-opensearch-roles.sh)"
expect "02 without ERASER_ROLE_ARN writes no eraser role or mapping" '! grep -q "relayhistory_eraser" "$T/curl.log"'
rm -f "$T/curl.log"
o="$(STUB_MAP_GET=200 STUB_MAP_BODY='{"relayhistory_indexer":{"backend_roles":[],"users":[],"hosts":[]},"relayhistory_reader":{"backend_roles":[],"users":[],"hosts":[]},"relayhistory_eraser":{"backend_roles":["arn:aws:iam::123456789012:role/someone"],"users":[],"hosts":[]}}' OS_AUTH=basic OS_ADMIN_PASSWORD_CMD='echo pw' ERASER_ROLE_ARN=arn:aws:iam::123456789012:role/session-eraser fk bash 02-opensearch-roles.sh 2>&1)"; rc=$?
expect "02 ERASER_ROLE_ARN: an eraser mapping naming another principal is refused before any PUT" '[[ $rc != 0 ]] && grep -q "already names other principals" <<<"$o" && ! grep -q "^PUT" "$T/curl.log"'
cp "$FK/env.sh" "$FK/env.sh.keep"; printf '%s\n' "export ERASER_ROLE_ARN='arn:aws:iam::123456789012:role/saved-eraser'" >> "$FK/env.sh"
rm -f "$T/curl.log"
o="$(STUB_MAP_GET=404 OS_AUTH=basic OS_ADMIN_PASSWORD_CMD='echo pw' fk bash 02-opensearch-roles.sh --no-eraser)"
expect "02 --no-eraser: an eraser ARN saved in env.sh is ignored (no eraser read or write)" '[[ -s "$T/curl.log" ]] && ! grep -q "relayhistory_eraser" "$T/curl.log" && grep -q "^PUT .*/roles/relayhistory_indexer" "$T/curl.log"'
rm -f "$T/curl.log"
o="$(STUB_MAP_GET=404 OS_AUTH=basic OS_ADMIN_PASSWORD_CMD='echo pw' fk bash 02-opensearch-roles.sh --no-eraser --check)"
expect "02 --no-eraser --check: reads no eraser role or mapping, writes nothing" '[[ -s "$T/curl.log" ]] && ! grep -q "relayhistory_eraser" "$T/curl.log" && ! grep -q "^PUT" "$T/curl.log"'
mv "$FK/env.sh.keep" "$FK/env.sh"
o="$(fk bash 02-opensearch-roles.sh --bogus 2>&1)"; rc=$?
expect "02 refuses an unknown option" '[[ $rc != 0 ]] && grep -q "unknown option --bogus" <<<"$o"'
o="$(STUB_MAP_GET=404 OS_AUTH=basic OS_ADMIN_PASSWORD_CMD='echo pw' ERASER_ROLE_ARN=arn:aws:iam::123456789012:user/x fk bash 02-opensearch-roles.sh)"; rc=$?
expect "02 refuses an ERASER_ROLE_ARN that is not a role" '[[ $rc != 0 ]] && grep -q "ERASER_ROLE_ARN must be an IAM role ARN" <<<"$o"'
cp "$FK/env.sh" "$FK/env.sh.keep"; printf '%s\n' 'export INDEXER_ROLE_ARN=arn:aws:iam::123456789012:role/a' >> "$FK/env.sh"
o="$(STUB_MAP_GET=404 OS_AUTH=basic OS_ADMIN_PASSWORD_CMD='echo pw' ERASER_ROLE_ARN=arn:aws:iam::123456789012:role/path/a fk bash 02-opensearch-roles.sh)"; rc=$?
mv "$FK/env.sh.keep" "$FK/env.sh"
expect "02 refuses the indexer role as the eraser (same account and name, any path)" '[[ $rc != 0 ]] && grep -q "must be its own role" <<<"$o"'
rm -f "$T/curl.log"
o="$(STUB_MAP_GET=404 OS_AUTH=basic OS_ADMIN_PASSWORD_CMD='echo pw' ERASER_ROLE_ARN=arn:aws:iam::222222222222:role/a fk bash 02-opensearch-roles.sh 2>&1)"; rc=$?
expect "02 accepts an eraser role with the indexer role's name in another account" '! grep -q "must be its own role" <<<"$o" && grep -q "^PUT .*rolesmapping/relayhistory_eraser" "$T/curl.log"'
# 06: a reused app with extra assignments stops before anything changes in the cluster
APPS='[{"id":"app1","label":"Agent Relay","status":"ACTIVE","created":"x","credentials":{"oauthClient":{"client_id":"cid1"}},"settings":{"oauthClient":{"redirect_uris":["https://ar.example.org/login/oidc/callback"]}}}]'
OK6() { OKTA_MODE=api OKTA_GROUP=g OKTA_API_TOKEN_CMD='echo tok' OKTA_EXISTING=r STUB_OKTA_APPS="$APPS" "$@"; }
rm -f "$T/k.log"; o="$(OK6 env STUB_OKTA_APP_USERS='[{"id":"u9","scope":"USER"}]' bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "review: 06 reuse with a direct user assignment stops; Secret never patched" '[[ $rc != 0 ]] && grep -q "directly to users \[u9\]" <<<"$o" && ! grep -q "patch secret" "$T/k.log"'
rm -f "$T/k.log"; o="$(OK6 env STUB_OKTA_APP_GROUPS='[{"id":"g1"},{"id":"g7"}]' bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "review: 06 reuse with another group assigned stops; Secret never patched" '[[ $rc != 0 ]] && grep -q "other groups \[g7\]" <<<"$o" && ! grep -q "patch secret" "$T/k.log"'
o="$(OK6 env STUB_OKTA_APPS="[${APPS:1:${#APPS}-2},${APPS:1:${#APPS}-2}]" bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "review: 06 refuses when several apps share the label (never deletes or reuses one of many)" '[[ $rc != 0 ]] && grep -q "2 Okta apps are labelled" <<<"$o"'
rm -f "$T/k.log"; o="$(OK6 env STUB_SECRET_PRESENT=1 bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "review: 06 control: render checked before the Secret patch, then an unconditional restart" '[[ $rc == 0 ]] && [[ $(grep -n "patch secret" "$T/k.log" | head -1 | cut -d: -f1) -lt $(grep -n "rollout restart" "$T/k.log" | head -1 | cut -d: -f1) ]] && grep -q "Values (render-checked" <<<"$o"'
o="$(STUB_LOGIN_CONFIG='' fk bash 06-okta.sh --off)"; rc=$?
expect "review: 06 --off without a valid login-config does not claim Okta is off" '[[ $rc != 0 ]] && ! grep -q "Okta off; password" <<<"$o"'
# 06 pagination: 200 group-scoped users on page 1, a direct user on page 2 -> stop
P1U="$(jq -cn '[range(200) | {id: ("ug\(.)"), scope: "GROUP"}]')"
rm -f "$T/k.log" "$T/okta-secrets.json"; o="$(OK6 env STUB_OKTA_APP_USERS="$P1U" STUB_OKTA_APP_USERS_P2='[{"id":"u_page2","scope":"USER"}]' bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "review2: 06 follows Link rel=next: a direct user on page 2 stops it" '[[ $rc != 0 ]] && grep -q "u_page2" <<<"$o" && ! grep -q "patch secret" "$T/k.log"'
# 06 never touches Okta secrets before the read-only checks pass
rm -f "$T/okta-secrets.json" "$T/curl.log"
o="$(OK6 env STUB_SECRET_PRESENT=1 STUB_DEPLOYED_SECRET=LIVE_SECRET STUB_OKTA_SECRETS='[{"id":"s1","created":"1","client_secret":"LIVE_SECRET"},{"id":"s2","created":"2","client_secret":"OTHER"}]' STUB_OKTA_APP_USERS='[{"id":"u9","scope":"USER"}]' bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "review2: assignment refusal happens before any Okta secret change (deployed secret intact)" '[[ $rc != 0 ]] && ! grep -qE "^(DELETE|POST) .*credentials/secrets" "$T/curl.log" && jq -e "any(.[]; .id==\"s1\")" "$T/okta-secrets.json" >/dev/null'
# #94 review: a failed backup copy never becomes a restorable RUNBAK
mkdir -p "$T/badcp"; printf '#!/usr/bin/env bash\necho partial > "${@: -1}"; exit 1\n' > "$T/badcp/cp"; chmod +x "$T/badcp/cp"
cat > "$FK/t-bak.sh" <<'X'
source "$(dirname "$0")/lib.sh"
eval "$(sed -n '/^RUNBAK=/p; /^make_runbak() {/,/^}/p' 06-okta.sh)"
on_exit '[[ ! -f "$RUNBAK" ]] || cp "$RUNBAK" "$VALUES"'
echo "$RUNBAK" > "$T_LOG/runbak.path"
PATH="$BADCP:$PATH" make_runbak
X
printf 'relay-control:\n  dashboardUrl: https://ar.example.org/\n' > "$T/values.yaml"; VB="$(cat "$T/values.yaml")"
o="$(BADCP="$T/badcp" fk bash t-bak.sh)"; rc=$?
expect "#94: a failing (partial) backup copy leaves no RUNBAK and VALUES untouched" '[[ $rc != 0 && "$(cat "$T/values.yaml")" == "$VB" ]] && [[ ! -e "$(cat "$T/runbak.path")" ]]'

# Okta secrets: a normal run NEVER retires; retiring is a separate, explicit step
rst() { rm -f "$T/okta-secrets.json" "$T/curl.log" "$T/probe.n" "$T/rv.first"; }
TWO='[{"id":"s1","created":"1","client_secret":"LIVE_OLD"},{"id":"s2","created":"2","client_secret":"LIVE_NEW"}]'
NEWSHA="$(printf '%s' LIVE_NEW | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64)"
OLDSHA="$(printf '%s' LIVE_OLD | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64)"
R6() { OKTA_MODE=api OKTA_GROUP=g OKTA_API_TOKEN_CMD='echo tok' STUB_OKTA_APPS="$APPS" STUB_SECRET_PRESENT=1 "$@"; }
r6() { bash -c 'cd "$1" && shift && PATH="$B2PATH" bash 06-okta.sh "$@"' _ "$FK" "$@" 2>&1; }
export B2PATH="$B2:$PATH"
rst
o="$(R6 env OKTA_EXISTING=r STUB_DEPLOYED_SECRET=LIVE_OLD STUB_OKTA_SECRETS='[{"id":"s1","created":"1","client_secret":"LIVE_OLD"}]' bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "no-auto-retire: rotation with one secret creates a new one and never deletes or deactivates any" '[[ $rc == 0 ]] && grep -q "^POST .*credentials/secrets " "$T/curl.log" && ! grep -qE "credentials/secrets/[^ ]*(/lifecycle/deactivate)? *$|^DELETE .*credentials/secrets" "$T/curl.log" && ! grep -q "lifecycle/deactivate" "$T/curl.log"'
rst
o="$(R6 env OKTA_EXISTING=r STUB_DEPLOYED_SECRET=LIVE_NEW STUB_OKTA_SECRETS="$TWO" bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "no-auto-retire: two secrets -> refuse with both ids and the console instructions; no Okta secret call at all" '[[ $rc != 0 ]] && grep -q "s1" <<<"$o" && grep -q "s2" <<<"$o" && grep -q "Okta admin console" <<<"$o" && ! grep -qE "^(POST|DELETE) .*credentials/secrets" "$T/curl.log" && [[ $(jq length "$T/okta-secrets.json") == 2 ]]'
# 06 stores the console-pasted secret normalized: one trailing newline stripped; empty refused
rst; rm -f "$T/k.log"
o="$(printf 'cid1\nPASTED_SECRET\n\n' | OKTA_MODE=console OKTA_GROUP=g STUB_SECRET_PRESENT=1 bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
SF="$T/fstate/secret-files/agent-relay-secrets/oidc-client-secret"
expect "06 console: stored secret has no trailing newline" '[[ -f "$SF" ]] && [[ "$(od -An -c "$SF" | tr -d " \n")" == "PASTED_SECRET" ]]'
o="$(printf 'cid1\n\n' | OKTA_MODE=console OKTA_GROUP=g STUB_SECRET_PRESENT=1 bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "06 console: an empty secret is refused" '[[ $rc != 0 ]] && grep -q "client ID / secret empty" <<<"$o"'
printf 'relay-control:\n  dashboardUrl: https://ar.example.org/\n' > "$T/values.yaml"

# the probe hashes the exact buffer it authenticated with (the file changes after the first read)
if command -v node >/dev/null; then
  PJ="$T/probe.js"; sed -n "/^  k exec \"\$ctrl\" -- node -e '/,/^' 2>&1/p" "$KIT/lib.sh" | sed '1d;$d' > "$PJ"
  cat > "$T/hook.js" <<'X'
const fs = require("fs"); const real = fs.readFileSync; let n = 0;
fs.readFileSync = function (p, ...a) { if (p === process.env.SELFHOST_OIDC_CLIENT_SECRET_FILE) { n++; const v = real.call(fs, p, ...a); fs.writeFileSync(p, "S2_AFTER_FIRST_READ"); process.on("exit", () => console.error("READS=" + n)); return v; } return real.call(fs, p, ...a); };
global.fetch = async (u, o) => ({ json: async () => (String(u).includes(".well-known") ? { token_endpoint: "https://x/token" } : { error: "invalid_grant" }), status: 400 });
X
  printf 'S1_USED_FOR_AUTH' > "$T/sec"
  o="$(SELFHOST_OIDC_ISSUER=https://x SELFHOST_OIDC_CLIENT_ID=c SELFHOST_OIDC_CLIENT_SECRET_FILE="$T/sec" node -r "$T/hook.js" "$PJ" 2>&1)"
  S1H="$(printf '%s' S1_USED_FOR_AUTH | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64)"
  expect "probe hashes the exact buffer it authenticated with (one read; later file change ignored)" 'grep -q "sha=$S1H" <<<"$o" && grep -q "READS=1" <<<"$o"'
  printf 'S1_USED_FOR_AUTH\n' > "$T/sec"
  o="$(SELFHOST_OIDC_ISSUER=https://x SELFHOST_OIDC_CLIENT_ID=c SELFHOST_OIDC_CLIENT_SECRET_FILE="$T/sec" node -r "$T/hook.js" "$PJ" 2>&1)"
  expect "probe normalizes one trailing newline before both auth and hash (same sha as without it)" 'grep -q "sha=$S1H" <<<"$o"'
  printf '\n' > "$T/sec"
  o="$(SELFHOST_OIDC_ISSUER=https://x SELFHOST_OIDC_CLIENT_ID=c SELFHOST_OIDC_CLIENT_SECRET_FILE="$T/sec" node -r "$T/hook.js" "$PJ" 2>&1)"
  expect "probe refuses an empty (newline-only) secret" 'grep -q "ERROR empty client secret" <<<"$o"'
else echo "SKIP  probe buffer test (no node)"; fi

# R8: a failing page merge must not turn a direct user into an empty list
rm -f "$T/k.log" "$T/okta-secrets.json"
o="$(OK6 env STUB_JQ_FAIL_MERGE=1 STUB_OKTA_APP_USERS='[{"id":"u_outsider","scope":"USER"}]' bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "R8: okta_all merge failure stops 06 (assignments never silently empty)" '[[ $rc != 0 ]] && ! grep -q "patch secret" "$T/k.log" && ! grep -q "no other groups, no direct users" <<<"$o"'

# greptile: a failed Okta step after the pre-check leaves VALUES exactly as it was
VS1="$( (sha256sum "$T/values.yaml" 2>/dev/null || shasum -a 256 "$T/values.yaml") | cut -c1-64)"
o="$(OKTA_MODE=api OKTA_GROUP=g OKTA_API_TOKEN_CMD='echo tok' STUB_OKTA_APPS='[]' STUB_OKTA_CREATE_FAIL=1 bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
VS2="$( (sha256sum "$T/values.yaml" 2>/dev/null || shasum -a 256 "$T/values.yaml") | cut -c1-64)"
expect "greptile: Okta app creation fails after the pre-check: VALUES unchanged (no placeholder client ID)" '[[ $rc != 0 && "$VS1" == "$VS2" ]] && ! grep -q pending-client-id "$T/values.yaml" && grep -q "pre-check" <<<"$o"'
hb() { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -c1-64; }
B1="$(hb "$T/values.yaml.okta.bak")"
o="$(OKTA_MODE=api OKTA_GROUP=g OKTA_API_TOKEN_CMD='echo tok' STUB_OKTA_APPS='[]' STUB_OKTA_CREATE_FAIL=1 bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "R9: a retried failing 06 keeps VALUES byte-identical and the original backup unchanged" '[[ $rc != 0 && "$(hb "$T/values.yaml")" == "$VS1" && "$(hb "$T/values.yaml.okta.bak")" == "$B1" ]] && ! grep -q pending-client-id "$T/values.yaml.okta.bak"'

# greptile: helm upgrade succeeded but the rollout timed out: VALUES keeps the NEW settings
cp "$T/values.yaml" "$T/values.before-rollout"
printf 'relay-control:\n  dashboardUrl: https://ar.example.org/\n' > "$T/values.yaml"   # no Okta yet
o="$(OKTA_MODE=api OKTA_GROUP=g OKTA_API_TOKEN_CMD='echo tok' STUB_OKTA_APPS='[]' STUB_SECRET_PRESENT=1 STUB_ROLLOUT_FAIL=1 bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
expect "greptile: upgrade OK + rollout timeout: exit != 0, says applied, VALUES keeps the new Okta settings" '[[ $rc != 0 ]] && grep -q "settings applied" <<<"$o" && grep -q "displayName: Okta" "$T/values.yaml" && grep -q "clientId: cid" "$T/values.yaml"'
cp "$T/values.before-rollout" "$T/values.yaml"

# R10: helm upgrade succeeds, then the evidence capture fails (exit 7): VALUES keeps the new settings
cat > "$FK/t-r10.sh" <<'X'
source "$(dirname "$0")/lib.sh"; mkdir -p "$EVID"
eval "$(sed -n '/^upgrade_and_check() {/,/^}/p; /^verify_failed() {/p' 06-okta.sh)"
RUNBAK="$VALUES.r10.bak"; cp "$VALUES" "$RUNBAK"
on_exit '[[ "${OKTA_VALUES_APPLIED:-0}" == 1 || ! -f "$RUNBAK" ]] || cp "$RUNBAK" "$VALUES"'
printf 'relay-control:\n  auth:\n    oidc:\n      clientId: NEW_CLIENT\n' > "$VALUES"
helm_upgrade_release() { echo upgraded; return 0; }
redact() { return 7; }
upgrade_and_check 1
X
printf 'relay-control:\n  auth:\n    oidc:\n      clientId: OLD_CLIENT\n' > "$T/values.yaml"
o="$(fk bash t-r10.sh)"; rc=$?
expect "R10: upgrade OK + evidence capture exits 7: exit != 0, VALUES keeps the new settings" '[[ $rc != 0 ]] && grep -q NEW_CLIENT "$T/values.yaml" && grep -q "settings applied" <<<"$o"'
printf 'relay-control:\n  dashboardUrl: https://ar.example.org/\n' > "$T/values.yaml"

# R11: rollback for BOTH flows. VALUES with Okta on:
OKTA_ON_VALUES='relay-control:
  dashboardUrl: https://ar.example.org/
  secretKeys:
    oidcClientSecret: oidc-client-secret
  auth:
    oidc:
      issuer: https://org.okta.example
      clientId: LIVE_CLIENT
      displayName: Okta
      allowedDomains: [example.org]'
printf '%s\n' "$OKTA_ON_VALUES" > "$T/values.yaml"
o="$(STUB_HELM_UPGRADE_FAIL=1 fk bash 06-okta.sh --off)"; rc=$?
expect "R11: --off + helm fails before applying: VALUES restored (Okta still on, like the release)" '[[ $rc != 0 ]] && grep -q "clientId: LIVE_CLIENT" "$T/values.yaml"'
printf '%s\n' "$OKTA_ON_VALUES" > "$T/values.yaml"
o="$(STUB_ROLLOUT_FAIL=1 fk bash 06-okta.sh --off)"; rc=$?
expect "R11: --off + upgrade OK but verification fails: VALUES stays off (applied)" '[[ $rc != 0 ]] && ! grep -q "LIVE_CLIENT" "$T/values.yaml" && grep -q "settings applied" <<<"$o"'
printf 'relay-control:\n  dashboardUrl: https://ar.example.org/\n' > "$T/values.yaml"
VS0="$( (sha256sum "$T/values.yaml" 2>/dev/null || shasum -a 256 "$T/values.yaml") | cut -c1-64)"
o="$(OKTA_MODE=api OKTA_GROUP=g OKTA_API_TOKEN_CMD='echo tok' STUB_OKTA_APPS='[]' STUB_SECRET_PRESENT=1 STUB_HELM_UPGRADE_FAIL=1 bash -c 'cd "$1" && PATH="$2:$PATH" bash 06-okta.sh' _ "$FK" "$B2" 2>&1)"; rc=$?
VS1="$( (sha256sum "$T/values.yaml" 2>/dev/null || shasum -a 256 "$T/values.yaml") | cut -c1-64)"
expect "R11: on path + helm fails before applying: VALUES restored byte-for-byte" '[[ $rc != 0 && "$VS0" == "$VS1" ]]'

# 03 refuses when something already listens on 127.0.0.1:18787 (bootstrap token)
python3 -c 'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1",18787)); s.listen(1); time.sleep(20)' & LP=$!; sleep 1
rm -f "$T/ran"; o="$(STUB_MARK="$T/ran" RDS_ADMIN_SECRET_ARN=a fk bash 03-install.sh)"; rc=$?; kill $LP 2>/dev/null; wait $LP 2>/dev/null
expect "review: 03 stops when 127.0.0.1:18787 is taken (no bootstrap token to a stranger)" '[[ $rc != 0 && ! -e "$T/ran" ]] && grep -q "18787" <<<"$o"'

# The primary decision: master-owned tables + data (01's database check)
dec() { printf '%b' "$1" | ( cd "$FK" && bash -c 'source ./lib.sh; db_ownership_decision' ); }
expect "db-decision: no master-owned tables -> in-place OK" '[[ "$(dec "DB relaycontrol master_owned=0 rows=users:5\nDB relaycast master_owned=0 rows=none\nDB hoopdb master_owned=0 rows=sessions:9\n")" == "in-place OK"* ]]'
expect "db-decision: master-owned tables, key tables empty -> reset needed" '[[ "$(dec "DB relaycontrol master_owned=112 rows=users:0,workspaces:0\nDB relaycast master_owned=0 rows=none\nDB hoopdb master_owned=0 rows=none\n")" == "reset needed"* ]]'
expect "db-decision: the install seed only (1 bootstrap user, 1 org, 0 workspaces; seen live) -> reset needed" '[[ "$(dec "DB relaycontrol master_owned=110 rows=users:1,workspaces:0,organizations:1\\nDB relaycast master_owned=0 rows=none\\nDB hoopdb master_owned=0 rows=none\\n")" == "reset needed"* ]]'
expect "db-decision: a second user (someone signed up) -> data present: STOP" '[[ "$(dec "DB relaycontrol master_owned=110 rows=users:2,workspaces:0,organizations:1\\nDB relaycast master_owned=0 rows=none\\nDB hoopdb master_owned=0 rows=none\\n")" == "data present: STOP"* ]]'
expect "db-decision: a workspace exists -> data present: STOP" '[[ "$(dec "DB relaycontrol master_owned=110 rows=users:1,workspaces:1,organizations:1\\nDB relaycast master_owned=0 rows=none\\nDB hoopdb master_owned=0 rows=none\\n")" == "data present: STOP"* ]]'
expect "db-decision: master-owned tables with rows -> data present: STOP" '[[ "$(dec "DB relaycontrol master_owned=112 rows=users:3\nDB relaycast master_owned=0 rows=none\nDB hoopdb master_owned=0 rows=none\n")" == "data present: STOP"* ]]'
expect "db-decision: master-owned tables, row counts unreadable -> STOP" '[[ "$(dec "DB relaycontrol master_owned=4 rows=users:unknown\nDB relaycast master_owned=0 rows=none\nDB hoopdb master_owned=0 rows=none\n")" == "data present: STOP"* ]]'
expect "db-decision: a database could not be checked -> UNKNOWN (never in-place OK)" '[[ "$(dec "DB relaycontrol master_owned=0 rows=none\nDB hoopdb ERROR password authentication failed\n")" == "UNKNOWN"* ]]'
dbj() { (cd "$FK" && STUB_DBCHECK_LOG="$1" PATH="$B2:$PATH" bash -c 'source ./lib.sh; db_ownership_check | db_ownership_decision') 2>&1; }
OKH='HOST db.example.org\nDONE\n'
o="$(dbj "DB relaycontrol master_owned=112 rows=users:0\nDB relaycast master_owned=0 rows=none\nDB hoopdb master_owned=0 rows=none\n$OKH")"
expect "db-check Job (mocked cluster) feeds the decision: reset needed" '[[ "$o" == "reset needed"* ]] && grep -q "kit-db-ownership" "$T/k.log"'
o="$(dbj "DB relaycontrol master_owned=0 rows=users:0\n$OKH")"
expect "db-check: only one database reported -> UNKNOWN, never in-place/reset" '[[ "$o" == UNKNOWN* ]]'
o="$(dbj "DB relaycontrol master_owned=112 rows=users:0\n")"
expect "db-check: Job output without DONE (timed out/partial) -> UNKNOWN" '[[ "$o" == UNKNOWN* ]]'
o="$(dbj "DB relaycontrol master_owned=112 rows=users:0\nDB relaycast master_owned=0 rows=none\nDB hoopdb master_owned=0 rows=session_index:42\n$OKH")"
expect "db-check: stored sessions (hoopdb sessions.session_index rows) -> data present: STOP" '[[ "$o" == "data present: STOP"* ]]'
o="$(dbj "DB relaycontrol master_owned=112 rows=users:0\nDB relaycast master_owned=0 rows=none\nDB hoopdb master_owned=0 rows=none\nHOST old-instance.example\nDONE\n")"
expect "db-check: RDS_HOST is another instance (Plan B) -> UNKNOWN with Plan B guidance, never in-place OK" '[[ "$o" == "UNKNOWN (Plan B)"* ]]'
o="$(dbj "DB relaycontrol master_owned=112 rows=users:3\nDB relaycast master_owned=0 rows=none\nDB hoopdb master_owned=0 rows=none\nHOST db.example.org\nHOST old-instance.example\nDONE\n")"
expect "db-check: Secrets on mixed hosts (one = RDS_HOST, with data) -> UNKNOWN, never in-place OK" '[[ "$o" == UNKNOWN:* ]]'
# the in-cluster check script itself: a failed schema lookup is unknown, never "no such table"
# shellcheck source=scripts/selfhost/recipes/eks-rds-okta/tests/rendered-job.sh
source "$KIT/tests/rendered-job.sh"; export ORIG_PATH
rj() { PATH="$ORIG_PATH" rendered_job "$@"; }
rj db-ownership "$T/rj-db-ownership" >/dev/null; JS="$T/rj-db-ownership/script.sh"
# every psql Job, as the cluster gets it: its helpers are defined before anything uses them, and a script
# without them, or a query that answers nothing, is an error: never "missing", "absent" or a clean state
mkdir -p "$T/pnone"; printf '#!/bin/sh\nexit 0\n' > "$T/pnone/psql"; chmod +x "$T/pnone/psql"
for j in wt-read wt-select erase-db db-ownership; do
  rj "$j" "$T/rj-$j" >/dev/null; f="$T/rj-$j/script.sh"
  expect "Job $j as rendered: why and ans are defined once, before their first use, and the script parses" \
    'bash -n "$f" && for h in why ans; do d="$(grep -nE "^$h\(\) \{" "$f" | cut -d: -f1)"; u="$(grep -nE "(\(|[ ;|])$h \"" "$f" | head -n1 | cut -d: -f1)"; [[ "$d" =~ ^[0-9]+$ && "$u" =~ ^[0-9]+$ ]] && (( d < u )) || exit 1; done'
  jenv() { env OWNER_URL=postgresql://u@h/d CONTROL_URL=postgresql://u@h/c CAST_URL=postgresql://u@h/r HOOP_URL=postgresql://u@h/d MASTER=postgres \
    WT_STEP="${j#wt-}" WT_FUNCTION=f WT_FUNCTION_ARGS=a WT_MODE_TABLE=s.t WT_MODE_SELECTED=m WT_RECORD_SHA=a WT_ROLE_SHA=b PATH="$T/pnone:$PATH" bash "$@" 2>&1; }
  o="$(jenv "$f")"
  expect "Job $j: psql that answers nothing (exit 0) is an error, with nothing on stderr" \
    'grep -qE "^(DB [a-z]+ )?ERROR .*no usable answer" <<<"$o" && grep -qx DONE <<<"$o" && ! grep -qE "missing|absent|master_owned=|SELECTED|command not found" <<<"$o"'
  sed '/^ans() {/d' "$f" > "$T/noans.sh"; o="$(jenv "$T/noans.sh")"
  expect "Job $j: without its helper the script refuses; it looks nothing up" \
    'grep -qE "^(DB [a-z]+ )?ERROR the Job script is incomplete" <<<"$o" && grep -qx DONE <<<"$o" && ! grep -qE "FUNC|absent|master_owned=|SELECTED|command not found" <<<"$o"'
done
mkdir -p "$T/pbin"; cat > "$T/pbin/psql" <<'X'
#!/usr/bin/env bash
case "$*" in *"tableowner ="*) echo 3 ;; *"SELECT schemaname"*) echo "connection lost" >&2; exit 2 ;; *) echo 0 ;; esac
X
chmod +x "$T/pbin/psql"
o="$(MASTER=postgres CONTROL_URL=postgresql://u@h/relaycontrol CAST_URL=postgresql://u@h/relaycast HOOP_URL=postgresql://u@h/hoopdb PATH="$T/pbin:$PATH" bash "$JS" 2>&1)"
expect "db-check script: failed schema lookups report unknown (-> STOP), never rows=none" 'grep -q "users:unknown" <<<"$o" && ! grep -q "rows=none" <<<"$o" && [[ "$(printf "%s\n" "$o" | (cd "$FK" && bash -c "source ./lib.sh; db_ownership_decision"))" == "data present: STOP"* ]]'
# a malformed URL with a (fake) password: no part of it is printed
mkdir -p "$T/pbad"
printf '#!/usr/bin/env bash\necho "psql: error: invalid integer value \\"$1\\" for connection option \\"port\\"" >&2; exit 2\n' > "$T/pbad/psql"; chmod +x "$T/pbad/psql"
o="$(MASTER=postgres CONTROL_URL='postgresql://own:fakePw7Zq9/x@h/d' CAST_URL='postgresql://own:a@fakePw7Zq9@h/d' HOOP_URL='own:fakePw7Zq9@h/d' PATH="$T/pbad:$PATH" bash "$JS" 2>&1)"
expect "db-check script: a malformed URL's password never reaches the Job log (errors and HOST lines)" \
  '[[ "$(grep -c "^DB [a-z]* ERROR psql could not use the connection URL" <<<"$o")" == 3 ]] && grep -qx "HOST (unreadable-URL)" <<<"$o" && grep -qx DONE <<<"$o" && ! grep -qE "fakePw7Zq9|own:" <<<"$o"'
o="$(MASTER=postgres CONTROL_URL='postgresql://u:p@db.example.org:5432/c?sslmode=verify-full' CAST_URL='postgres://u@db.example.org/r' HOOP_URL='postgresql://db.example.org' PATH="$T/pbin:$PATH" bash "$JS" 2>&1)"
expect "db-check script: well-formed URLs still name their host" '[[ "$(grep "^HOST" <<<"$o")" == "HOST db.example.org" ]]'
expect "db-check script checks hoopdb sessions.session_index" 'grep -q "session_index" "$JS"'

# M9: empty target groups or a non-healthy state never pass
o="$(TARGET_WAIT=0 STUB_TGS='' KIT_YES=1 fk bash 05-ingress.sh)"; rc=$?
expect "M9 no target groups yet: 05 fails" '[[ $rc == 1 ]] && ! grep -q "every target group has healthy targets" <<<"$o"'
o="$(TARGET_WAIT=0 STUB_TGS='tg1 tg2 tg3 tg4 tg5' STUB_TG_STATE='healthy unavailable' KIT_YES=1 fk bash 05-ingress.sh)"; rc=$?
expect "M9 a non-healthy target state fails 05" '[[ $rc == 1 ]]'
o="$(TARGET_WAIT=0 STUB_TGS='tg1 tg2 tg3 tg4 tg5' STUB_TG_STATE='healthy healthy' KIT_YES=1 fk bash 05-ingress.sh)"; rc=$?
expect "M9 control: all groups present and healthy passes" '[[ $rc == 0 ]] && grep -q "every target group has healthy targets" <<<"$o"'
expect "M9 control: the apply is recorded in k.log (probe for the cert-refusal test)" 'grep -qw apply "$T/k.log"'

# The ALB certificate must cover api./cast./history. (a parent-zone wildcard does not)
rm -f "$T/k.log"
o="$(STUB_CERT_JSON='{"Certificate":{"Status":"ISSUED","SubjectAlternativeNames":["*.example.org"]}}' KIT_YES=1 fk bash 05-ingress.sh)"; rc=$?
expect "05 refuses a parent-zone wildcard that misses api./cast./history." '[[ $rc == 1 ]] && grep -q "does not cover: api.ar.example.org cast.ar.example.org history.ar.example.org" <<<"$o" && ! grep -q "Waiting for the ALB" <<<"$o" && ! grep -qw apply "$T/k.log" 2>/dev/null'
o="$(STUB_CERT_JSON='{"Certificate":{"Status":"PENDING_VALIDATION","SubjectAlternativeNames":["ar.example.org","*.ar.example.org"]}}' KIT_YES=1 fk bash 05-ingress.sh)"; rc=$?
expect "05 refuses a certificate that is not ISSUED" '[[ $rc == 1 ]] && grep -q "not ISSUED" <<<"$o"'
cu() { (cd "$FK" && DOMAIN=ar.example.org bash -c 'source ./lib.sh; cert_uncovered "$1"' _ "$1"); }
expect "cert_uncovered: DOMAIN + *.DOMAIN covers all four" '[[ -z "$(cu "$(printf "ar.example.org\n*.ar.example.org")")" ]]'
expect "cert_uncovered: the four exact names cover all four" '[[ -z "$(cu "$(printf "ar.example.org\napi.ar.example.org\ncast.ar.example.org\nhistory.ar.example.org")")" ]]'
expect "cert_uncovered: a parent wildcard misses three hosts" '[[ "$(cu "*.example.org" | wc -l | tr -d " ")" == 3 ]]'

[[ -n "${KEEP_T:-}" ]] && { trap - EXIT; echo "kept $T"; }
# pod-identity-check.sh: read-only, AWS CLI only (stub aws)
PB="$T/pibin"; mkdir -p "$PB"
cat > "$PB/aws" <<'X'
#!/usr/bin/env bash
case "$*" in
  *describe-addon*) [[ -n "${PI_NOADDON:-}" ]] && exit 254; echo ACTIVE;;
  *describe-cluster*) echo "${PI_AUTOMODE:-False}";;
  *list-pod-identity-associations*) [[ -n "${PI_LISTFAIL:-}" ]] && { echo AccessDenied; exit 254; }; echo "${PI_LIST}";;
  *describe-pod-identity-association*a-ok*) echo arn:aws:iam::1:role/path/ok-role;;
  *describe-pod-identity-association*a-gone*) echo arn:aws:iam::1:role/gone-role;;
  *get-role*gone-role*) exit 254;;
  *get-role*) echo ok;;
esac
X
chmod +x "$PB/aws"
pic() { PATH="$PB:$PATH" bash "$KIT/pod-identity-check.sh" demo us-west-2 2>&1; }
ALL='{"associations":[{"serviceAccount":"agent-relay-worker","associationId":"a-ok"},{"serviceAccount":"agent-relay-session-ingest-api","associationId":"a-ok"},{"serviceAccount":"agent-relay-search-indexer","associationId":"a-ok"},{"serviceAccount":"agent-relay-session-read","associationId":"a-ok"}]}'
o="$(PI_LIST="$ALL" pic)"; rc=$?
expect "pod-identity-check: all four linked -> exit 0, 4 OK rows" '[[ $rc == 0 && $(grep -c "^OK  *agent-relay-" <<<"$o") == 4 ]]'
o="$(PI_LIST='{"associations":[{"serviceAccount":"agent-relay-worker","associationId":"a-gone"}]}' pic)"; rc=$?
expect "pod-identity-check: missing SAs -> exit 1, MISSING rows + create command" '[[ $rc == 1 ]] && grep -q "^MISSING  *agent-relay-session-read" <<<"$o" && grep -q "create-pod-identity-association" <<<"$o"'
expect "pod-identity-check: linked role that no longer exists -> CHECK" 'grep -q "^CHECK  *agent-relay-worker" <<<"$o"'
GONE='{"associations":[{"serviceAccount":"agent-relay-worker","associationId":"a-gone"},{"serviceAccount":"agent-relay-session-ingest-api","associationId":"a-ok"},{"serviceAccount":"agent-relay-search-indexer","associationId":"a-ok"},{"serviceAccount":"agent-relay-session-read","associationId":"a-ok"}]}'
o="$(PI_LIST="$GONE" pic)"; rc=$?
expect "pod-identity-check: all linked but one role gone -> exit 1, no all-clear" '[[ $rc == 1 ]] && ! grep -q "Every ServiceAccount has a role" <<<"$o"'
o="$(PI_NOADDON=1 PI_AUTOMODE=True PI_LIST="$ALL" pic)"
expect "pod-identity-check: Auto Mode counts as the agent" 'grep -q "EKS Auto Mode" <<<"$o"'
o="$(PI_NOADDON=1 PI_LIST="$ALL" pic)"; rc=$?
expect "pod-identity-check: no add-on, no Auto Mode -> agent MISSING, exit 1" '[[ $rc == 1 ]] && grep -q "MISSING  Pod Identity agent" <<<"$o"'
o="$(PI_LISTFAIL=1 pic)"; rc=$?
expect "pod-identity-check: list denied -> exit 2, never a false OK" '[[ $rc == 2 ]] && ! grep -q "^OK  *agent-relay-" <<<"$o"'

# autoenv.sh ---------------------------------------------------------------------
AE="$T/ae"; mkdir -p "$AE/kit" "$AE/bin" "$AE/home"; cp "$KIT/autoenv.sh" "$KIT/env.example.sh" "$AE/kit/"
cat > "$AE/bin/kubectl" <<'X'
#!/bin/bash
case "$*" in *current-context*) echo arn:aws:eks:us-west-2:111122223333:cluster/demo-eks;; *cluster.server*) echo https://ABC.gr7.us-west-2.eks.amazonaws.com;; *context.cluster*) echo arn:aws:eks:us-west-2:111122223333:cluster/demo-eks;; esac
X
# AE_ASSOC=1: the indexer ServiceAccount is linked (Pod Identity) to a role under a path.
cat > "$AE/bin/aws" <<'X'
#!/bin/bash
case "$*" in *get-caller-identity*) echo 111122223333;;
  *describe-db-instances*) printf '15.8\told.example.rds.amazonaws.com\tpostgres\n17.9\tnew.example.rds.amazonaws.com\tpgadmin\n';;
  *describe-db-clusters*) :;;
  *list-certificates*) [[ "$*" == *ISSUED* ]] && printf 'arn:aws:acm:us-west-2:111122223333:certificate/parent\tarn:aws:acm:us-west-2:111122223333:certificate/abc\n';;
  *describe-certificate*certificate/parent*) printf 'example.com\t*.example.com\n';;
  *describe-certificate*certificate/abc*) printf 'agent-relay.example.com\tagent-relay.example.com\t*.agent-relay.example.com\n';;
  *list-domain-names*) echo demo-os;;
  *list-pod-identity-associations*) [[ -n "${AE_ASSOC:-}" && "$*" == *"--namespace ${AE_NS:-agent-relay}"* ]] && printf '%s-search-indexer\ta-1\n' "${AE_REL:-agent-relay}";;
  *describe-pod-identity-association*a-1*) echo arn:aws:iam::111122223333:role/team/linked-indexer;;
  *get-role*-session-indexer*) while [[ "$1" != --role-name ]]; do shift; done; echo "arn:aws:iam::111122223333:role/ops/$2";;
  *get-role*) exit 254;; esac
X
cat > "$AE/bin/helm" <<'X'
#!/bin/bash
a64="$(printf 'a%.0s' {1..64})"
printf 'relay-control:\n  image:\n    digest: sha256:%s\n    pullPolicy: IfNotPresent\n    repository: ghcr.io/agentworkforce/relay-webapp\n  replicas: 1\nx-pins:\n  services-image:\n    digest: sha256:%s\n    repository: ghcr.io/agentworkforce/sessions-pipeline\n' "$a64" "$a64"
X
chmod +x "$AE/bin/"*
ae() { (cd "$AE/kit" && printf '%s\n' "${1:-admin@example.com}" | HOME="$AE/home" PATH="$AE/bin:$PATH" bash autoenv.sh agent-relay.example.com 2>&1); }
o="$(ae)"; rc=$?
E="$AE/kit/env.sh"; VC="$AE/home/agent-relay/values-current-demo-eks+agent-relay+agent-relay.yaml"
expect "autoenv: writes env.sh, exit 0" '[[ $rc == 0 && -f $E ]]'
expect "autoenv: picks the only PostgreSQL 16+ instance and its master user" 'grep -q "RDS_HOST='"'"'new.example.rds.amazonaws.com'"'"'" "$E" && grep -q "RDS_ADMIN_USER='"'"'pgadmin'"'"'" "$E"'
expect "autoenv: cluster, region, OpenSearch, allowed domain, default namespace/release" 'grep -q "EKS_CLUSTER='"'"'demo-eks'"'"'" "$E" && grep -q "AWS_REGION='"'"'us-west-2'"'"'" "$E" && grep -q "OPENSEARCH_DOMAIN='"'"'demo-os'"'"'" "$E" && grep -q "ALLOWED_DOMAIN='"'"'example.com'"'"'" "$E" && grep -q "^export NAMESPACE='"'"'agent-relay'"'"'" "$E"'
expect "autoenv: the ISSUED cert covering api./cast./history., not the one-level parent wildcard" 'grep -q "CERT_ARN=.*certificate/abc'"'"'" "$E"'
expect "autoenv: role ARN exactly as IAM shows it (path kept); none found -> placeholder" 'grep -q "INDEXER_ROLE_ARN='"'"'arn:aws:iam::111122223333:role/ops/agent-relay-session-indexer'"'"'" "$E" && grep -q "READER_ROLE_ARN='"'"'<IAM role ARN" "$E" && grep -q "Still to fill in" <<<"$o"'
expect "autoenv: exported services-image folded to the one line configure-rds.sh reads" 'grep -qE "^  services-image: \{ repository: ghcr.io/agentworkforce/sessions-pipeline, digest: \"sha256:a{64}\" \}$" "$VC"'
expect "autoenv: every exported image map has repository right above digest (configure-rds.sh pin update finds it)" 'grep -A1 "^    repository: ghcr.io/agentworkforce/relay-webapp$" "$VC" | grep -qE "^    digest: sha256:a{64}$" && grep -q "^    pullPolicy: IfNotPresent$" "$VC" && grep -q "^  replicas: 1$" "$VC"'
expect "autoenv: env.sh and the values file are mode 600" '[[ "$(stat -c %a "$E" 2>/dev/null || stat -f %Lp "$E")" == 600 && "$(stat -c %a "$VC" 2>/dev/null || stat -f %Lp "$VC")" == 600 ]]'
expect "autoenv: env.sh sources cleanly and only Okta and role placeholders remain" '( set +u; source "$E" ) && ! grep -E "^export [A-Z_]+=.*<" "$E" | grep -v OKTA_ | grep -qv READER_ROLE_ARN'
sed -i.tmp -e "s/^export RELEASE_VERSION=.*/export RELEASE_VERSION='2099.1.1'/" -e "s/^export CHART_VERSION=.*/export CHART_VERSION='9.9.9'  # after 09/" -e "s|^export OKTA_ORG=.*|export OKTA_ORG='https://org.example.okta.com'|" "$E" && rm -f "$E.tmp"
cp "$E" "$T/ae-prev"; echo "# my edit" >> "$VC"
o="$(ae "o'connor@example.org")"; rc=$?
bak="$(ls "$AE/kit"/env.sh.bak.* 2>/dev/null | head -n1)"
expect "autoenv: rerun keeps the previous env.sh byte for byte as a backup" '[[ $rc == 0 && -n "$bak" ]] && cmp -s "$bak" "$T/ae-prev"'
expect "autoenv: rerun reuses the earlier values export (local edits kept)" 'grep -q "^# my edit" "$VC" && grep -q "Reusing" <<<"$o"'
expect "autoenv: rerun keeps settings it does not discover (09's release/chart versions, Okta)" 'grep -qx "export RELEASE_VERSION='"'"'2099.1.1'"'"'" "$E" && grep -qx "export CHART_VERSION='"'"'9.9.9'"'"'  # after 09" "$E" && grep -qx "export OKTA_ORG='"'"'https://org.example.okta.com'"'"'" "$E"'
expect "autoenv: an apostrophe in a value round-trips and later settings survive" '( set +u; source "$E"; [[ "$ADMIN_EMAIL" == "o'"'"'connor@example.org" && "$RDS_HOST" == new.example.rds.amazonaws.com && "$OPENSEARCH_DOMAIN" == demo-os ]] )'
rm -f "$VC"; cp "$E" "$T/ae-prev2"; printf '#!/bin/bash\nexit 1\n' > "$AE/bin/helm"
o="$(ae)"; rc=$?
expect "autoenv: no release to read -> exit 1, no values file left behind, env.sh unchanged" '[[ $rc == 1 && ! -e "$VC" ]] && ! ls "$AE/home/agent-relay"/.values-current.* >/dev/null 2>&1 && cmp -s "$E" "$T/ae-prev2"'
printf '#!/bin/bash\nprintf "relay-control: {}\\n"\n' > "$AE/bin/helm"
o="$(ae)"; rc=$?
expect "autoenv: export without a services-image pin -> exit 1, nothing written" '[[ $rc == 1 && ! -e "$VC" ]] && grep -q "services-image" <<<"$o"'
cat > "$AE/bin/helm" <<'X'
#!/bin/bash
[[ "$*" == *"-n custom-ns get values custom-rel"* ]] || exit 1
printf 'x-pins:\n  services-image: { repository: r.example/s, digest: "sha256:%s" }\n' "$(printf 'b%.0s' {1..64})"
X
o="$(cd "$AE/kit" && echo admin@example.com | AE_ASSOC=1 AE_NS=custom-ns AE_REL=custom-rel NAMESPACE=custom-ns RELEASE=custom-rel HOME="$AE/home" PATH="$AE/bin:$PATH" bash autoenv.sh agent-relay.example.com 2>&1)"; rc=$?
expect "autoenv: NAMESPACE/RELEASE overrides read that release and are written into env.sh" '[[ $rc == 0 ]] && grep -q "^export NAMESPACE='"'"'custom-ns'"'"'" "$E" && grep -q "^export RELEASE='"'"'custom-rel'"'"'" "$E" && VC2="$AE/home/agent-relay/values-current-demo-eks+custom-ns+custom-rel.yaml" && grep -q "b\{64\}" "$VC2" && grep -q "VALUES=.*custom-rel.yaml" "$E"'
expect "autoenv: the role linked to the ServiceAccount wins over a name guess" 'grep -q "INDEXER_ROLE_ARN='"'"'arn:aws:iam::111122223333:role/team/linked-indexer'"'"'" "$E"'

# redactor and a failing log write ------------------------------------------------
# Opt-in (03's tee branch): exits 0 and drains all of stdin, so tee never breaks
# the install. Default (synchronous callers): exits nonzero. Both with and
# without -u. The writer fails if the redactor stops reading early.
cat > "$T/redact-fail.py" <<'X'
import subprocess, os, sys
kit, flags = sys.argv[1], sys.argv[2:]
for unbuf in (['-u'], []):
    r, w = os.pipe(); os.close(r)
    p = subprocess.Popen([sys.executable] + unbuf + [kit] + flags, stdin=subprocess.PIPE, stdout=w, stderr=subprocess.PIPE)
    os.close(w)
    payload = memoryview(b'line\n' * 200000); sent = 0; drained = True
    try:
        while sent < len(payload):
            sent += os.write(p.stdin.fileno(), payload[sent:])
    except OSError:
        drained = False
    try:
        p.stdin.close()
    except OSError:
        pass
    err = p.stderr.read(); p.wait()
    print(p.returncode, drained, b'install continues' in err)
X
o="$(python3 "$T/redact-fail.py" "$KIT/redact.py" --drain-on-write-error)"
expect "redact.py --drain-on-write-error: a failed log write exits 0, warns, drains all input (-u and buffered)" '[[ "$o" == $'"'"'0 True True\n0 True True'"'"' ]]'
teeline="$(grep -F 'tee >(' "$KIT/03-install.sh")"
o="$(seq 1 300000 | tee >({ python3 -u "$KIT/redact.py" --drain-on-write-error > "$T/no-such-dir/install.log" || cat > /dev/null; } 2>/dev/null) | tail -n1; echo "rc=${PIPESTATUS[0]}${PIPESTATUS[1]}")"
expect "03: the install log cannot even be opened -> tee still drains (no SIGPIPE to the installer)" '[[ "$teeline" == *"--drain-on-write-error > \"\$EVID/install.log\" || cat > /dev/null"* && "$o" == $'"'"'300000\nrc=00'"'"' ]]'
o="$(python3 "$T/redact-fail.py" "$KIT/redact.py")"
expect "redact.py default: a failed write exits nonzero (06/07 still see it)" '[[ "$(grep -cE "^[0-9]+ (True|False) (True|False)$" <<<"$o")" == 2 ]] && ! grep -q "^0 " <<<"$o"'

# Sessions bucket settings operator session erase needs (lib.sh, used by 01) ----------
# A stub aws answers get-bucket-versioning / -encryption / -lifecycle-configuration from
# SB_VER / SB_ENC / SB_LC (body) or SB_*_ERR (stderr, exit 254), and logs every call.
# A stub helm answers "get values" from SB_HELM (exit 1 when unset).
mkdir -p "$T/sbbin"
cat > "$T/sbbin/aws" <<'X'
#!/usr/bin/env bash
echo "$*" >> "$SB_LOG"
case "$*" in
  *get-bucket-versioning*) [[ -n "${SB_VER_ERR:-}" ]] && { echo "$SB_VER_ERR" >&2; exit 254; }; printf '%s' "${SB_VER:-}" ;;
  *get-bucket-encryption*) [[ -n "${SB_ENC_ERR:-}" ]] && { echo "$SB_ENC_ERR" >&2; exit 254; }; printf '%s' "${SB_ENC:-}" ;;
  *get-bucket-lifecycle-configuration*) [[ -n "${SB_LC_ERR:-}" ]] && { echo "$SB_LC_ERR" >&2; exit 254; }; printf '%s' "${SB_LC:-}" ;;
  *get-bucket-policy*) [[ -n "${SB_POL_ERR:-}" ]] && { echo "$SB_POL_ERR" >&2; exit 254; }; printf '%s' "${SB_POL:-}" ;;
  *"kms describe-key"*) [[ -n "${SB_KMS_ERR:-}" ]] && { echo "$SB_KMS_ERR" >&2; exit 254; }; printf '%s' "${SB_KMS:-}" ;;
  *) echo "stub aws: unexpected $*" >&2; exit 9 ;;
esac
X
cat > "$T/sbbin/helm" <<'X'
#!/usr/bin/env bash
echo "helm $*" >> "$SB_LOG"
case "$*" in
  *"get values"*) [[ -n "${SB_HELM:-}" ]] || exit 1; printf '%s' "$SB_HELM" ;;
  *) exit 1 ;;
esac
X
chmod +x "$T/sbbin/aws" "$T/sbbin/helm"
export SB_LOG="$T/sb.log"; : > "$SB_LOG"
sbc() { ( cd "$SK" && PATH="$T/sbbin:$PATH" KIT_NO_ENV=1 bash -c 'source ./lib.sh; sessions_bucket_erase_checks "$@"' _ "$@" 2>&1 ); }
NOLC='An error occurred (NoSuchLifecycleConfiguration) when calling the GetBucketLifecycleConfiguration operation'
NOENC='An error occurred (ServerSideEncryptionConfigurationNotFoundError) when calling the GetBucketEncryption operation'
KMS='{"ServerSideEncryptionConfiguration":{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"aws:kms"}}]}}'
S3E='{"ServerSideEncryptionConfiguration":{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}}'
# get-bucket-policy answers {"Policy": "<policy JSON as a string>"}
polj() { jq -cn --argjson s "$1" '{Policy: ({Version: "2012-10-17", Statement: $s} | tojson)}'; }
KMSD='{"Sid":"DenySSEKMSWrites","Effect":"Deny","Principal":"*","Action":"s3:PutObject","Resource":"arn:aws:s3:::bkt/*","Condition":{"StringEquals":{"s3:x-amz-server-side-encryption":["aws:kms","aws:kms:dsse"]}}}'
SSECD='{"Sid":"DenySSECWrites","Effect":"Deny","Principal":"*","Action":"s3:PutObject","Resource":"arn:aws:s3:::bkt/*","Condition":{"Null":{"s3:x-amz-server-side-encryption-customer-algorithm":"false"}}}'
TLSD='{"Sid":"DenyInsecureTransport","Effect":"Deny","Principal":"*","Action":"s3:*","Resource":["arn:aws:s3:::bkt","arn:aws:s3:::bkt/*"],"Condition":{"Bool":{"aws:SecureTransport":"false"}}}'
POL_OK="$(polj "[$TLSD,$KMSD,$SSECD]")"
o="$(SB_VER='' SB_ENC_ERR="$NOENC" SB_LC_ERR="$NOLC" sbc bkt 96bulls)"
expect "bucket check: a never-versioned bucket (empty answer) is NO with the put-bucket-versioning fix" \
  'grep -q "^NO versioning sessions bucket bkt versioning is Disabled :: the eraser supports versioned buckets only; the AWS admin enables it: aws s3api put-bucket-versioning --bucket bkt --versioning-configuration Status=Enabled$" <<<"$o" && grep -q "^OK lifecycle no lifecycle rule on bucket bkt$" <<<"$o" && grep -q "^OK encryption sessions bucket bkt default encryption none$" <<<"$o"'
o="$(SB_VER='{"Status":"Suspended"}' SB_ENC="$S3E" SB_LC_ERR="$NOLC" sbc bkt 96bulls)"
expect "bucket check: Suspended versioning is NO" 'grep -q "^NO versioning sessions bucket bkt versioning is Suspended" <<<"$o"'
o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_POL="$POL_OK" SB_LC_ERR="$NOLC" sbc bkt 96bulls)"
expect "bucket check: Enabled, MFA delete off, SSE-S3 with both policy denies, no lifecycle -> all five OK" '[[ "$(grep -c "^OK " <<<"$o")" == 5 && "$(grep -c -v "^OK " <<<"$o")" == 0 ]] && grep -q "^OK encryption sessions bucket bkt default encryption AES256 (SSE-S3)$" <<<"$o" && grep -q "^OK policy sessions bucket bkt policy denies SSE-KMS/DSSE-KMS and SSE-C writes" <<<"$o"'
# The SSE-S3 policy check: exact statements only (case-sensitive values), read-only, UNKNOWN when unreadable.
o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_POL="$(polj "[{\"Sid\":\"X\",\"Effect\":\"Deny\",\"Principal\":{\"AWS\":\"*\"},\"Action\":[\"s3:PutObject\"],\"Resource\":[\"arn:aws:s3:::bkt/*\"],\"Condition\":{\"StringEquals\":{\"s3:x-amz-server-side-encryption\":[\"aws:kms:dsse\",\"aws:kms\"]}}},{\"Sid\":\"Y\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"s3:PutObject\",\"Resource\":\"arn:aws:s3:::bkt/*\",\"Condition\":{\"Null\":{\"s3:x-amz-server-side-encryption-customer-algorithm\":false}}}]")" SB_LC_ERR="$NOLC" sbc bkt 96bulls)"
expect "bucket policy check: AWS-normalised forms (AWS:* principal, lists, JSON false) are OK" 'grep -q "^OK policy " <<<"$o"'
for c in "kms-missing|[$TLSD,$SSECD]|DenySSEKMSWrites" "ssec-missing|[$TLSD,$KMSD]|DenySSECWrites" \
         "upper-case|[$(sed 's/"aws:kms","aws:kms:dsse"/"AWS:KMS","AWS:KMS:DSSE"/' <<<"$KMSD"),$SSECD]|DenySSEKMSWrites" \
         "mixed-case|[$(sed 's/"aws:kms","aws:kms:dsse"/"Aws:Kms","aws:kms:dsse"/' <<<"$KMSD"),$SSECD]|DenySSEKMSWrites" \
         "narrower|[$(sed 's|bkt/\*|bkt/archive/*|' <<<"$KMSD"),$SSECD]|DenySSEKMSWrites" \
         "one-principal|[$(sed 's|"Principal":"\*"|"Principal":{"AWS":"arn:aws:iam::111111111111:role/w"}|' <<<"$KMSD"),$SSECD]|DenySSEKMSWrites" \
         "inverted-ssec|[$KMSD,$(sed 's/"false"/"true"/' <<<"$SSECD")]|DenySSECWrites"; do
  IFS='|' read -r name stmts miss <<<"$c"
  o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_POL="$(polj "$stmts")" SB_LC_ERR="$NOLC" sbc bkt 96bulls)"
  expect "bucket policy check: $name is NO naming $miss" 'grep -q "^NO policy sessions bucket bkt policy lacks the exact $miss statement(s) :: .*docs/self-hosted-eks.md#sessions-bucket-settings" <<<"$o"'
done
o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_POL_ERR='An error occurred (NoSuchBucketPolicy) when calling the GetBucketPolicy operation' SB_LC_ERR="$NOLC" sbc bkt 96bulls)"
expect "bucket policy check: no bucket policy is NO" 'grep -q "^NO policy sessions bucket bkt has no bucket policy" <<<"$o"'
o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_POL_ERR='An error occurred (AccessDenied) when calling the GetBucketPolicy operation' SB_LC_ERR="$NOLC" sbc bkt 96bulls)"
expect "bucket policy check: a denied policy read is UNKNOWN, never OK or NO" 'grep -q "^UNKNOWN policy can.t read the bucket policy of bkt with this login (AccessDenied; s3:GetBucketPolicy)" <<<"$o" && ! grep -qE "^(OK|NO) policy" <<<"$o"'
o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$KMS" SB_LC_ERR="$NOLC" sbc bkt 96bulls)"
expect "bucket policy check: only for SSE-S3 (an aws:kms bucket reads no policy)" '! grep -qE "^(OK|NO|UNKNOWN) policy " <<<"$o"'
o="$(SB_VER='{"Status":"Enabled","MFADelete":"Enabled"}' SB_ENC="$S3E" SB_LC_ERR="$NOLC" sbc bkt 96bulls)"
expect "bucket check: MFA delete on is NO" 'grep -q "^NO mfa-delete sessions bucket bkt has MFA delete on: .* :: the bucket owner turns it off" <<<"$o" && grep -q "^OK versioning sessions bucket bkt versioning Enabled" <<<"$o"'
o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$KMS" SB_LC_ERR="$NOLC" sbc bkt 96bulls)"
expect "bucket check: aws:kms default encryption (the Terraform module's) is NO with the SSE-S3 fix" 'grep -q "^NO encryption sessions bucket bkt default encryption is aws:kms :: the fence-aware erase supports none or SSE-S3 only; the AWS admin sets SSE-S3: aws s3api put-bucket-encryption" <<<"$o"'
expect "bucket check: the aws:kms fix adds the SSE-S3 bucket-policy denies" 'grep -q "^NO encryption .*adds the DenySSEKMSWrites and DenySSECWrites bucket-policy statements from docs/self-hosted-eks.md#sessions-bucket-settings" <<<"$o"'
expect "bucket check: the aws:kms fix points a Terraform-example bucket to sessions_bucket_encryption and says existing objects stay SSE-KMS" 'grep -q "^NO encryption .*set sessions_bucket_encryption = \"AES256\" and apply instead.*AES256 is refused with history_upload.*Objects already written stay SSE-KMS until rewritten" <<<"$o"'
o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_LC='{"Rules":[{"ID":"abort","Status":"Enabled","Filter":{},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":7}},{"ID":"expire-noncurrent-versions","Status":"Enabled","Filter":{},"NoncurrentVersionExpiration":{"NoncurrentDays":30}}]}' sbc bkt 96bulls)"
expect "bucket check: a whole-bucket noncurrent expiry rule is NO (the abort-multipart rule is not)" \
  'grep -q "^NO lifecycle lifecycle rules on bucket bkt expire objects, versions or delete markers under 96bulls/: expire-noncurrent-versions (NoncurrentVersionExpiration) :: " <<<"$o" && ! grep -q "abort" <<<"$o"'
o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_LC='{"Rules":[{"ID":"logs","Status":"Enabled","Filter":{"Prefix":"logs/"},"Expiration":{"Days":7}},{"ID":"off","Status":"Disabled","Filter":{},"Expiration":{"Days":1}}]}' sbc bkt 96bulls)"
expect "bucket check: expiry outside the key root or disabled is OK" 'grep -q "^OK lifecycle no lifecycle rule expires objects, versions or delete markers under 96bulls/ of bucket bkt$" <<<"$o"'
DM='{"Rules":[{"ID":"r","Status":"Enabled","Filter":{"Prefix":"custom/"},"Expiration":{"ExpiredObjectDeleteMarker":true}}]}'
o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_LC="$DM" sbc bkt custom)"
expect "bucket check: delete-marker expiry under the key root is NO" 'grep -q "under custom/: r (ExpiredObjectDeleteMarker)" <<<"$o"'
o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_LC="$DM" sbc bkt 96bulls)"
expect "bucket check: the same rule under another prefix is OK" 'grep -q "^OK lifecycle no lifecycle rule expires objects, versions or delete markers under 96bulls/" <<<"$o"'
o="$(SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_LC="$DM" sbc bkt)"
expect "bucket check: an unknown key root checks every rule in the bucket (never assumes 96bulls/)" 'grep -q "^NO lifecycle .*anywhere in the bucket (the key root is unknown): r (ExpiredObjectDeleteMarker)" <<<"$o"'
o="$(SB_VER_ERR='An error occurred (AccessDenied) when calling the GetBucketVersioning operation' SB_ENC_ERR='An error occurred (AccessDenied) when calling the GetBucketEncryption operation' SB_LC_ERR='An error occurred (AccessDenied) when calling the GetBucketLifecycleConfiguration operation' sbc bkt 96bulls)"
expect "bucket check: a denied read is UNKNOWN, never OK or NO" '[[ "$(grep -c "^UNKNOWN " <<<"$o")" == 3 && "$(grep -c -E "^(OK|NO) " <<<"$o")" == 0 ]] && grep -q "AccessDenied; s3:GetBucketVersioning" <<<"$o"'
expect "bucket check: only read-only s3api calls" '! grep -vE "^s3api get-bucket-(versioning|encryption|lifecycle-configuration|policy) " "$SB_LOG" | grep -q .'

# sessions_bucket_kms_key BUCKET REGION (lib.sh, used by 08 for the eraser's KMS statement)
sbk() { ( cd "$SK" && PATH="$T/sbbin:$PATH" KIT_NO_ENV=1 bash -c 'source ./lib.sh; sessions_bucket_kms_key "$@"' _ "$@" 2>&1 ); }
KARN=arn:aws:kms:us-west-2:123456789012:key/1111aaaa-2222-3333-4444-555566667777
kmsenc() { printf '{"ServerSideEncryptionConfiguration":{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"%s"%s}}]}}' "$1" "${2:+,\"KMSMasterKeyID\":\"$2\"}"; }
: > "$SB_LOG"
o="$(SB_ENC="$(kmsenc aws:kms "$KARN")" SB_KMS="$KARN"$'\t'CUSTOMER sbk bkt us-west-2)"
expect "kms key: SSE-KMS by key ARN -> CMK with that ARN (describe-key in the key's region)" '[[ "$o" == "CMK $KARN key ARN" ]] && grep -q "^kms describe-key --key-id $KARN --region us-west-2 " "$SB_LOG"'
o="$(SB_ENC="$(kmsenc aws:kms alias/session-key)" SB_KMS="$KARN"$'\t'CUSTOMER sbk bkt eu-west-1)"
expect "kms key: SSE-KMS by alias -> resolved to its key ARN in the bucket region" '[[ "$o" == "CMK $KARN resolved from alias/session-key" ]] && grep -q "^kms describe-key --key-id alias/session-key --region eu-west-1 " "$SB_LOG"'
expect "kms key: the encryption is read in the bucket region (not the CLI default)" 'grep -q "^s3api get-bucket-encryption --bucket bkt --region eu-west-1 " "$SB_LOG"'
o="$(SB_ENC="$(kmsenc aws:kms:dsse arn:aws:kms:us-west-2:123456789012:alias/session-key)" SB_KMS="$KARN"$'\t'CUSTOMER sbk bkt us-west-2)"
expect "kms key: DSSE-KMS with an alias ARN -> CMK" '[[ "$o" == "CMK $KARN resolved from arn:aws:kms:us-west-2:123456789012:alias/session-key" ]]'
: > "$SB_LOG"
o="$(SB_ENC="$(kmsenc aws:kms)" sbk bkt us-west-2)"
expect "kms key: SSE-KMS with no key id (the aws/s3 managed key) -> NONE, no describe-key" '[[ "$o" == "NONE SSE-KMS with the AWS managed key aws/s3" ]] && ! grep -q describe-key "$SB_LOG"'
o="$(SB_ENC="$(kmsenc aws:kms alias/aws/s3)" sbk bkt us-west-2)"
expect "kms key: SSE-KMS with alias/aws/s3 -> NONE" '[[ "$o" == "NONE SSE-KMS with the AWS managed key aws/s3" ]] && ! grep -q describe-key "$SB_LOG"'
o="$(SB_ENC="$(kmsenc aws:kms "$KARN")" SB_KMS="$KARN"$'\t'AWS sbk bkt us-west-2)"
expect "kms key: a key ARN that DescribeKey reports AWS managed -> NONE" '[[ "$o" == "NONE SSE-KMS with an AWS managed key ($KARN)" ]]'
o="$(SB_ENC="$S3E" sbk bkt us-west-2)"
expect "kms key: SSE-S3 (AES256) -> NONE" '[[ "$o" == "NONE SSE-S3 (AES256)" ]]'
o="$(SB_ENC_ERR="$NOENC" sbk bkt us-west-2)"
expect "kms key: no default encryption -> NONE" '[[ "$o" == "NONE no default encryption" ]]'
o="$(SB_ENC_ERR='An error occurred (AccessDenied) when calling the GetBucketEncryption operation: Access Denied' sbk bkt us-west-2)"
expect "kms key: encryption unreadable (AccessDenied) -> UNKNOWN naming the permission" '[[ "$o" == "UNKNOWN can'"'"'t read default encryption of bucket bkt with this login (AccessDenied; s3:GetEncryptionConfiguration)" ]]'
o="$(SB_ENC="$(kmsenc aws:kms alias/session-key)" SB_KMS_ERR='An error occurred (AccessDeniedException) when calling the DescribeKey operation' sbk bkt us-west-2)"
expect "kms key: an alias DescribeKey can't resolve -> UNKNOWN" '[[ "$o" == "UNKNOWN bucket bkt encrypts with KMS key alias/session-key, which could not be resolved to a key ARN (AccessDeniedException; kms:DescribeKey)" ]]'
o="$(SB_ENC="$(kmsenc aws:kms "$KARN")" SB_KMS_ERR='An error occurred (AccessDeniedException) when calling the DescribeKey operation' sbk bkt us-west-2)"
expect "kms key: a key ARN DescribeKey can't read -> CMK with the bucket's ARN" '[[ "$o" == "CMK $KARN key ARN (kms:DescribeKey not readable with this login)" ]]'
expect "kms key: only read-only calls (s3api get-bucket-encryption, kms describe-key)" '! grep -vE "^(s3api get-bucket-encryption|kms describe-key) " "$SB_LOG" | grep -q .'

# values_sessions_bucket: the merged values files (later wins), PyYAML or the scanner
vsb() { ( cd "$SK" && KIT_NO_ENV=1 bash -c 'source ./lib.sh; values_sessions_bucket "$@"' _ "$@" 2>&1 ); }
SBD="$T/sbv"; mkdir -p "$SBD"
printf 'site:\n  domain: ar.example.org\n  sessionsBucket: "site-bkt"  # note\nsessions-pipeline:\n  ingestEdge:\n    keyRoot: kr\n    locker:\n      bucket: locker-bkt\n' > "$SBD/both.yaml"
printf 'sessions-pipeline:\n  worker:\n    extraEnv: []\n  ingestEdge:\n    locker:\n      bucket: locker-bkt\nother:\n  sessionsBucket: nope\n' > "$SBD/locker.yaml"
printf 'site:\n  sessionsBucket: site-bkt\n' > "$SBD/site.yaml"
printf 'sessions-pipeline:\n  ingestEdge:\n    keyRoot: extra\n' > "$SBD/extra-kr.yaml"
printf 'sessions-pipeline: {ingestEdge: {keyRoot: custom}}\n' > "$SBD/flow.yaml"
printf 'base: &b\n  keyRoot: anchored\nsessions-pipeline:\n  ingestEdge:\n    <<: *b\n' > "$SBD/merge.yaml"
printf '# empty overlay\n{}\n' > "$SBD/empty.yaml"
printf 'site:\n  sessionsBucket: ""\nsessions-pipeline:\n  ingestEdge:\n    locker:\n      bucket: locker-bkt\n' > "$SBD/site-empty.yaml"
printf "sessions-pipeline:\n  ingestEdge:\n    keyRoot: ''\n" > "$SBD/kr-empty.yaml"
printf 'site:\n  sessionsBucket: null  # cleared\n' > "$SBD/site-null.yaml"
printf 'site:\n  sessionsBucket:\nother: 1\n' > "$SBD/site-noval.yaml"
printf 'sessions-pipeline:\n  ingestEdge:\n    keyRoot: ~\n' > "$SBD/kr-null.yaml"
printf 'sessions-pipeline:\n' > "$SBD/sp-null.yaml"
printf 'site:\n  sessionsBucket:\n  - a\n' > "$SBD/site-list.yaml"
for eng in yaml scanner; do
  [[ "$eng" == scanner ]] && export SESSIONS_VALUES_SCANNER=1
  if [[ "$eng" == yaml ]] && ! python3 -c 'import yaml' 2>/dev/null; then t_ok "values_sessions_bucket [$eng]: PyYAML not installed, covered by the scanner run"; continue; fi
  o="$(vsb "$SBD/both.yaml")"
  expect "values_sessions_bucket [$eng]: site.sessionsBucket first, keyRoot read" 'grep -qx "bucket site-bkt from $SBD/both.yaml" <<<"$o" && grep -qx "keyroot kr from $SBD/both.yaml" <<<"$o"'
  o="$(vsb "$SBD/locker.yaml")"
  expect "values_sessions_bucket [$eng]: ingestEdge.locker.bucket fallback; no keyRoot anywhere is the labelled chart default" 'grep -qx "bucket locker-bkt from $SBD/locker.yaml" <<<"$o" && grep -qx "keyroot 96bulls chart default" <<<"$o"'
  o="$(vsb "$SBD/extra-kr.yaml" "$SBD/empty.yaml" "$SBD/site.yaml")"
  expect "values_sessions_bucket [$eng]: a key root set only in an extra (HELM_EXTRA_VALUES) file is used" 'grep -qx "keyroot extra from $SBD/extra-kr.yaml" <<<"$o" && grep -qx "bucket site-bkt from $SBD/site.yaml" <<<"$o"'
  o="$(vsb "$SBD/extra-kr.yaml" "$SBD/both.yaml")"
  expect "values_sessions_bucket [$eng]: a later file wins" 'grep -qx "keyroot kr from $SBD/both.yaml" <<<"$o"'
  o="$(vsb "MISSING:values-eks.yaml" "$SBD/site.yaml")"
  expect "values_sessions_bucket [$eng]: an extra file that can't be found makes the key root unknown, never 96bulls" 'grep -qx "keyroot - unknown: values-eks.yaml: not found" <<<"$o" && grep -qx "bucket site-bkt from $SBD/site.yaml" <<<"$o"'
  o="$(vsb "$SBD/site-empty.yaml")"
  expect "values_sessions_bucket [$eng]: an empty site.sessionsBucket falls back to the Locker bucket" 'grep -qx "bucket locker-bkt from $SBD/site-empty.yaml" <<<"$o"'
  o="$(vsb "$SBD/site.yaml" "$SBD/site-empty.yaml")"
  expect "values_sessions_bucket [$eng]: a later empty site.sessionsBucket clears an earlier one" 'grep -qx "bucket locker-bkt from $SBD/site-empty.yaml" <<<"$o"'
  o="$(vsb "$SBD/both.yaml" "$SBD/kr-empty.yaml")"
  expect "values_sessions_bucket [$eng]: a later empty keyRoot is unknown, never the earlier one or 96bulls" 'grep -qx "keyroot - unknown: $SBD/kr-empty.yaml sets sessions-pipeline.ingestEdge.keyRoot empty (the chart rejects it)" <<<"$o" && grep -qx "bucket site-bkt from $SBD/both.yaml" <<<"$o"'
  o="$(vsb "$SBD/site.yaml" "$SBD/locker.yaml" "$SBD/site-null.yaml")"
  expect "values_sessions_bucket [$eng]: a later null site.sessionsBucket removes an earlier one (Locker bucket used)" 'grep -qx "bucket locker-bkt from $SBD/locker.yaml" <<<"$o"'
  o="$(vsb "$SBD/site.yaml" "$SBD/site-noval.yaml")"
  expect "values_sessions_bucket [$eng]: a later valueless site.sessionsBucket is null, never the earlier bucket or the string null" 'grep -qx "bucket - unset" <<<"$o"'
  o="$(vsb "$SBD/both.yaml" "$SBD/kr-null.yaml")"
  expect "values_sessions_bucket [$eng]: a later keyRoot ~ removes an earlier one -> labelled chart default" 'grep -qx "keyroot 96bulls chart default (null in $SBD/kr-null.yaml)" <<<"$o" && grep -qx "bucket site-bkt from $SBD/both.yaml" <<<"$o"'
  o="$(vsb "$SBD/both.yaml" "$SBD/sp-null.yaml")"
  expect "values_sessions_bucket [$eng]: a null sessions-pipeline removes keyRoot and the Locker bucket under it" 'grep -qx "keyroot 96bulls chart default (null in $SBD/sp-null.yaml)" <<<"$o" && grep -qx "bucket site-bkt from $SBD/both.yaml" <<<"$o"'
  o="$(vsb "$SBD/locker.yaml" "$SBD/sp-null.yaml")"
  expect "values_sessions_bucket [$eng]: a nulled Locker bucket is unset, labelled with the file" 'grep -qx "bucket - unset (null in $SBD/sp-null.yaml)" <<<"$o"'
  o="$(vsb "$SBD/site.yaml" "$SBD/site-list.yaml")"
  expect "values_sessions_bucket [$eng]: a list on site.sessionsBucket is unknown, never the earlier bucket" 'grep -q "^bucket - unknown: $SBD/site-list.yaml: .*site.sessionsBucket is a mapping or list" <<<"$o"'
  o="$(vsb "$T/no-such-values.yaml")"
  expect "values_sessions_bucket [$eng]: an unreadable file is unknown" 'grep -q "^bucket - unknown: " <<<"$o" && grep -q "^keyroot - unknown: " <<<"$o"'
done
unset SESSIONS_VALUES_SCANNER
o="$(SESSIONS_VALUES_SCANNER=1 vsb "$SBD/flow.yaml" "$SBD/site.yaml")"
expect "values_sessions_bucket [scanner]: an inline map over the key root is unknown, never a silent 96bulls" 'grep -q "^keyroot - unknown: $SBD/flow.yaml: line 1: flow map" <<<"$o" && grep -qx "bucket site-bkt from $SBD/site.yaml" <<<"$o"'
o="$(SESSIONS_VALUES_SCANNER=1 vsb "$SBD/merge.yaml")"
expect "values_sessions_bucket [scanner]: a merge key on the key root path is unknown" 'grep -q "^keyroot - unknown: .*merge key" <<<"$o"'
if python3 -c 'import yaml' 2>/dev/null; then
  o="$(vsb "$SBD/flow.yaml")"; expect "values_sessions_bucket [yaml]: PyYAML reads the inline map" 'grep -qx "keyroot custom from $SBD/flow.yaml" <<<"$o"'
fi
o="$(SESSIONS_VALUES_SCANNER=1 vsb "$REPO/charts/agent-relay/values-eks.yaml" "$REPO/charts/agent-relay/values-eks-native.yaml" "$REPO/charts/agent-relay/values-eks-rds-native.yaml" "$REPO/examples/aws/values.yaml")"
expect "values_sessions_bucket [scanner]: the shipped EKS overlays and example values resolve" 'grep -qx "bucket example-agent-relay-sessions from $REPO/examples/aws/values.yaml" <<<"$o" && grep -qx "keyroot 96bulls chart default" <<<"$o"'

# 01's section, run against the stubs: the merged files, the release fallback, the notes.
sed -n '/^log "Sessions bucket/,/^log "Edge/p' "$KIT/01-preflight.sh" | sed '$d' > "$T/01-bucket.sh"
p01() { ( cd "$SK" && PATH="$T/sbbin:$PATH" KIT_NO_ENV=1 KUBE_CONTEXT=stub NAMESPACE=agent-relay RELEASE=agent-relay \
          HELM_CHART=oci://example/agent-relay CHART_VERSION=0.0.0 STATE_DIR="$T/state" env "$@" bash -c 'source ./lib.sh; source "$1"; echo "FAILS=$FAILS"' _ "$T/01-bucket.sh" 2>&1 ); }
o="$(p01 HELM_EXTRA_VALUES="$SBD/extra-kr.yaml" VALUES="$SBD/site.yaml" SB_VER='{"Status":"Enabled","MFADelete":"Enabled"}' SB_ENC="$KMS" SB_LC="$DM")"
expect "01: bucket from VALUES, key root from the extra file, every unmet setting a WARN with what 08 enforces, no FAIL" \
  'grep -q "bucket site-bkt (from $SBD/site.yaml)" <<<"$o" && grep -q "key root extra/ (from $SBD/extra-kr.yaml)" <<<"$o" \
   && grep -q "WARN  sessions bucket site-bkt has MFA delete on: .* (08-session-erase.sh does not check this; the eraser.s version deletes fail)" <<<"$o" \
   && grep -q "WARN  sessions bucket site-bkt default encryption is aws:kms (with the fence-aware workers 08-session-erase.sh refuses it at --stage fence and --stage bytes)" <<<"$o" \
   && grep -q "fix: .*aws s3api put-bucket-encryption" <<<"$o" && grep -q "PASS  no lifecycle rule expires objects, versions or delete markers under extra/" <<<"$o" && grep -qx "FAILS=0" <<<"$o"'
o="$(p01 HELM_EXTRA_VALUES="not-local.yaml" VALUES="$SBD/site.yaml" SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_LC="$DM" SB_HELM='{"sessions-pipeline":{"ingestEdge":{"keyRoot":"custom"}}}')"
expect "01: a key root the files can't settle comes from the deployed release" 'grep -q "key root custom/ (from the deployed release agent-relay" <<<"$o" && grep -q "WARN  lifecycle rules on bucket site-bkt expire objects, versions or delete markers under custom/" <<<"$o"'
o="$(p01 HELM_EXTRA_VALUES="not-local.yaml" VALUES="$SBD/site.yaml" SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_LC="$DM")"
expect "01: no release either -> key root unknown (WARN), lifecycle checked over the whole bucket" 'grep -q "WARN  session key root unknown (unknown: not-local.yaml: not found)" <<<"$o" && grep -q "anywhere in the bucket (the key root is unknown)" <<<"$o" && grep -qx "FAILS=0" <<<"$o"'
o="$(p01 HELM_EXTRA_VALUES="" VALUES="$SBD/site-empty.yaml" SB_VER='{"Status":"Enabled"}' SB_ENC="$S3E" SB_LC_ERR="$NOLC")"
expect "01: an empty site.sessionsBucket checks the Locker bucket" 'grep -q "bucket locker-bkt (from $SBD/site-empty.yaml)" <<<"$o" && grep -q "sessions bucket locker-bkt versioning Enabled" <<<"$o" && grep -qx "FAILS=0" <<<"$o"'
n0="$(grep -c "^s3api " "$SB_LOG" || true)"
o="$(p01 HELM_EXTRA_VALUES="" VALUES="$SBD/empty.yaml" SB_VER='{"Status":"Disabled"}')"
expect "01: no bucket anywhere -> one WARN, no s3 call" 'grep -q "WARN  sessions bucket unknown (unset)" <<<"$o" && grep -qx "FAILS=0" <<<"$o" && [[ "$(grep -c "^s3api " "$SB_LOG" || true)" == "$n0" ]]'
expect "01 and lib make only read-only AWS calls" '! grep -qE "put-bucket|delete-bucket|s3api (put|delete)" "$KIT/01-preflight.sh" && ! grep -E "^s3api " "$SB_LOG" | grep -qvE "^s3api get-bucket-(versioning|encryption|lifecycle-configuration|policy) "'
expect "01 never FAILs on the sessions bucket" '! grep -qE "(^|[^a-z_])bad " "$T/01-bucket.sh"'

# 08-session-erase.sh: its own stubbed suite (tests/session-erase.sh), run with
# /bin/bash like customers do (3.2 on macOS) for both the suite and 08 itself.
EB=/bin/bash; [[ -x "$EB" ]] || EB="$(command -v bash)"
if ERASE_TEST_BASH="$EB" "$EB" "$KIT/tests/session-erase.sh" > "$T/erase.log" 2>&1; then
  t_ok "08-session-erase suite under $("$EB" -c 'echo $BASH_VERSION' | cut -d. -f1-2): $(tail -1 "$T/erase.log")"
else grep -E '^FAIL' "$T/erase.log"; tail -1 "$T/erase.log"; t_bad "08-session-erase suite (tests/session-erase.sh)"; fi
# 09-upgrade.sh: its own stubbed suite (tests/upgrade.sh), the same way.
if PATH="$ORIG_PATH" UPGRADE_TEST_BASH="$EB" "$EB" "$KIT/tests/upgrade.sh" > "$T/upgrade.log" 2>&1; then
  t_ok "09-upgrade suite under $("$EB" -c 'echo $BASH_VERSION' | cut -d. -f1-2): $(tail -1 "$T/upgrade.log")"
else grep -E '^FAIL' "$T/upgrade.log"; tail -1 "$T/upgrade.log"; t_bad "09-upgrade suite (tests/upgrade.sh)"; fi
# update.sh (the one-file upgrade) and refresh-kit.sh: their own stubbed suites, the same way.
if PATH="$ORIG_PATH" UPDATE_TEST_BASH="$EB" "$EB" "$KIT/tests/update.sh" > "$T/update.log" 2>&1; then
  t_ok "update suite under $("$EB" -c 'echo $BASH_VERSION' | cut -d. -f1-2): $(tail -1 "$T/update.log")"
else grep -E '^FAIL' "$T/update.log"; tail -1 "$T/update.log"; t_bad "update suite (tests/update.sh)"; fi
if PATH="$ORIG_PATH" REFRESH_TEST_BASH="$EB" "$EB" "$KIT/tests/refresh-kit.sh" > "$T/refresh.log" 2>&1; then
  t_ok "refresh-kit suite under $("$EB" -c 'echo $BASH_VERSION' | cut -d. -f1-2): $(tail -1 "$T/refresh.log")"
else grep -E '^FAIL' "$T/refresh.log"; tail -1 "$T/refresh.log"; t_bad "refresh-kit suite (tests/refresh-kit.sh)"; fi
if command -v shellcheck >/dev/null; then
  if shellcheck -x "$KIT/update.sh" "$KIT/refresh-kit.sh" "$KIT/tests/update.sh" "$KIT/tests/refresh-kit.sh" > "$T/sc.log" 2>&1; then t_ok "shellcheck update.sh, refresh-kit.sh and their tests"
  else cat "$T/sc.log"; t_bad "shellcheck update.sh, refresh-kit.sh and their tests"; fi
  if shellcheck -x -P SCRIPTDIR -e SC2015 "$KIT/10-desktop-updates.sh" > "$T/sc.log" 2>&1; then t_ok "shellcheck 10-desktop-updates.sh (with lib.sh)"
  else cat "$T/sc.log"; t_bad "shellcheck 10-desktop-updates.sh (with lib.sh)"; fi
fi

echo; echo "offline tests: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
