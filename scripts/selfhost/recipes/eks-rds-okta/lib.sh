# shellcheck shell=bash
# Shared helpers for this recipe. Sourced by every numbered script.
# Run the scripts with bash (bash 0X-....sh), not zsh.
# Kept bash 3.2 safe (stock macOS /bin/bash); tests/offline.sh runs under 3.2 and 5.
if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 3 ] || { [ "${BASH_VERSINFO[0]}" -eq 3 ] && [ "${BASH_VERSINFO[1]}" -lt 2 ]; }; then
  echo "ERROR: run these scripts with bash 3.2 or newer: bash <script>.sh (not sh or zsh)" >&2; exit 1
fi
set -euo pipefail
umask 077
KIT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${KIT_NO_ENV:-}" ]]; then
  [[ -f "$KIT/env.sh" ]] || { echo "ERROR: copy env.example.sh to env.sh and fill it in" >&2; exit 1; }
  # shellcheck disable=SC1091
  source "$KIT/env.sh"
fi
: "${NAMESPACE:=agent-relay}" "${RELEASE:=agent-relay}" "${STATE_DIR:=$HOME/.agent-relay-install}"
: "${OKTA_APP_LABEL:=Agent Relay}"

RUN_TS="$(date -u +%Y%m%dT%H%M%SZ)"
# Unique per run (two runs in the same second must never share a directory:
# the diagnostic refuses to overwrite a report and exits 2).
EVID="$KIT/evidence/$RUN_TS-$(basename "$0" .sh)-$$-$RANDOM"
FAILS=0; PENDING=0

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    PASS  %s\n' "$*"; }
bad()  { printf '    FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
pend() { printf '    TODO  %s\n' "$*"; PENDING=$((PENDING + 1)); }
warn() { printf '    WARN  %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
placeholder() { [[ -z "${1:-}" || "$1" == *"<"* ]]; }
need() { for t in "$@"; do command -v "$t" >/dev/null || die "$t is not installed"; done; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

# One bearer token for every kubectl/helm call, the way configure-rds.sh does
# it. With an exec credential plugin (aws eks get-token behind SSO or a slow
# credential_process) every kubectl call runs the plugin (~14 s a call in the
# rehearsal). The release diagnostic runs the plugin once and writes a 0600
# kubeconfig holding the token in a private temp dir (removed at exit, never
# printed); it is refreshed before it expires. No exec plugin, or
# NO_TOKEN_CACHE=1: kubectl keeps its own auth. State lives in files so a
# fallback decided inside $(...) sticks.
_KT="$(mktemp -d "${TMPDIR:-/tmp}/kit-kube.XXXXXX")"; chmod 700 "$_KT"
_refresh_token() {
  [[ -e "$_KT/off" || "${NO_TOKEN_CACHE:-0}" == 1 || -z "${KUBE_CONTEXT:-}" ]] && return 0
  local due out
  due="$(cat "$_KT/due" 2>/dev/null || echo 0)"
  (( $(date +%s) < due )) && return 0
  if out="$(python3 "$KIT/vendor/scripts/support/diagnose-install.py" --context "$KUBE_CONTEXT" \
        --write-token-kubeconfig "$_KT/kubeconfig" 2>/dev/null)" && [[ "$out" =~ ^TOKEN_KUBECONFIG\ ([0-9]+)$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}" > "$_KT/due"; : > "$_KT/on"
  else : > "$_KT/off"; fi
}
_with_kube_auth() {
  _refresh_token
  if [[ -e "$_KT/on" && ! -e "$_KT/off" ]]; then KUBECONFIG="$_KT/kubeconfig" "$@"; else "$@"; fi
}
kubectl() { _with_kube_auth command kubectl "$@"; }
helm() { _with_kube_auth command helm "$@"; }

k()  { kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" "$@"; }
kc() { kubectl --context "$KUBE_CONTEXT" "$@"; }

# Credential stripping for anything that reaches evidence/ (best effort; see
# redact.py). Evidence still holds hostnames: it stays with us.
redact() { python3 -u "$KIT/redact.py" "$@"; }

# One cleanup for every script: private temp files are removed and background
# processes (port-forwards) stopped on any exit, including errors and Ctrl-C.
_TMPS=(); _PIDS=(); _CLEANUPS=()
# Every private temp file lives in one 0700 directory that the exit trap
# removes, so files created inside $(...) (a subshell, whose array updates are
# lost) are cleaned up too. Seen live: the per-file list leaked token files.
_PRIV="$(mktemp -d "${TMPDIR:-/tmp}/kit-priv.XXXXXX")"; chmod 700 "$_PRIV"
private_tmp() { local f; f="$(mktemp "$_PRIV/t.XXXXXX")"; chmod 600 "$f"; printf '%s' "$f"; }
track_pid() { _PIDS+=("$1"); }
on_exit() { _CLEANUPS+=("$1"); }
_cleanup() {
  local rc=$? f p c
  for c in ${_CLEANUPS[@]+"${_CLEANUPS[@]}"}; do eval "$c" >/dev/null 2>&1 || true; done
  # A backgrounded wrapper function (k port-forward ... &) is a subshell whose
  # kubectl is its child: kill the children first, or the port-forward outlives
  # the script and keeps its local port.
  for p in ${_PIDS[@]+"${_PIDS[@]}"}; do pkill -P "$p" 2>/dev/null || true; kill "$p" 2>/dev/null || true; done
  for f in ${_TMPS[@]+"${_TMPS[@]}"}; do rm -f "$f" 2>/dev/null || true; done
  [[ -n "${_KT:-}" ]] && rm -rf "$_KT" 2>/dev/null
  [[ -n "${_PRIV:-}" ]] && rm -rf "$_PRIV" 2>/dev/null
  return $rc
}
trap _cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# The release's own scripts (configure-rds.sh, eks-alb-ingress.sh,
# diagnose-install.py), pinned by vendor/SHA256SUMS. A missing one is fetched
# from the release tag on first use; every one is checksum-verified before any
# of them runs, so this recipe runs the same files whatever is checked out.
RELEASE_SCRIPTS_REF="${RELEASE_SCRIPTS_REF:-agent-relay-2026.11.24}"
RELEASE_SCRIPTS_URL="${RELEASE_SCRIPTS_URL:-https://raw.githubusercontent.com/AgentWorkforce/infra}"
verify_vendor() {
  ( cd "$KIT/vendor" && while read -r want path; do
      if [[ ! -f "$path" ]]; then
        mkdir -p "$(dirname "$path")"
        curl -fsSL "$RELEASE_SCRIPTS_URL/$RELEASE_SCRIPTS_REF/$path" -o "$path.part" \
          || { rm -f "$path.part"; die "could not fetch $path from $RELEASE_SCRIPTS_REF"; }
        mv "$path.part" "$path"
      fi
      [[ "$(sha256 "$path")" == "$want" ]] || die "vendor/$path checksum mismatch; not running it"
    done < SHA256SUMS )
}

# The deployment / job names for the search indexer (names differ by chart version).
indexer_deploy() { { k get deploy -o name 2>/dev/null || true; } | grep -E 'search-indexer' | grep -v bootstrap | head -n1 || true; }
bootstrap_jobs() { { k get jobs -o name 2>/dev/null || true; } | grep -E 'search-indexer-bootstrap' || true; }

# Pull the release chart once into a temp dir (for plain helm upgrades after configure-rds.sh).
CHART_DIR=""
pull_chart() {
  [[ -n "$CHART_DIR" ]] && return 0
  local d; d="$(mktemp -d)"; on_exit "rm -rf '$d'"
  helm pull "$HELM_CHART" --version "$CHART_VERSION" --untar --untardir "$d" >/dev/null \
    || die "helm pull $HELM_CHART --version $CHART_VERSION failed"
  CHART_DIR="$d/agent-relay"
}

# The ordered -f/--set list every later helm upgrade must use, the same one
# configure-rds.sh (03) used: extra files, VALUES, then the layout overlay
# rds-setup.sh writes on every 03 run plus the admin email. The overlay is
# always added when it exists (it is regenerated by every 03 run and repeats
# whatever 03 wrote into VALUES), so no guessing from VALUES' text. The
# Desktop feed overlay from 10-desktop-updates.sh setup follows it.
HELM_ARGS=()
helm_args() {
  pull_chart
  HELM_ARGS=()
  local f
  for f in $HELM_EXTRA_VALUES; do
    if [[ -f "$f" ]]; then HELM_ARGS+=(-f "$f"); else HELM_ARGS+=(-f "$CHART_DIR/${f#charts/agent-relay/}"); fi
  done
  HELM_ARGS+=(-f "$VALUES")
  if [[ -s "$STATE_DIR/hoopdb-layout-values.yaml" ]]; then
    HELM_ARGS+=(-f "$STATE_DIR/hoopdb-layout-values.yaml")
  fi
  # Desktop feed overlay written by 10-desktop-updates.sh setup; without it a
  # later 03/09/update.sh upgrade drops SELFHOST_DESKTOP_FEED_* and in-app
  # Desktop updates stop.
  if [[ -s "$STATE_DIR/desktop-feed/values.json" ]]; then
    HELM_ARGS+=(-f "$STATE_DIR/desktop-feed/values.json")
  fi
  placeholder "${ADMIN_EMAIL:-}" || HELM_ARGS+=(--set-string "relay-control.bootstrap.adminEmail=$ADMIN_EMAIL")
}
# Render only (no cluster change): catches every chart validation error first.
helm_render_release() {
  helm_args
  helm --kube-context "$KUBE_CONTEXT" template "$RELEASE" "$CHART_DIR" -n "$NAMESPACE" "${HELM_ARGS[@]}" "$@" >/dev/null
}
helm_upgrade_release() {
  helm_args
  helm --kube-context "$KUBE_CONTEXT" upgrade "$RELEASE" "$CHART_DIR" -n "$NAMESPACE" "${HELM_ARGS[@]}" "$@"
}

# The one way to read a kubectl or helm JSON answer that a decision depends on:
#   read_json KIND OUT ERR COMMAND...
# 0 only when COMMAND succeeded AND printed exactly one complete JSON document of that KIND, in OUT.
# An exit code of 0 is not enough: an empty, cut off or doubled answer gives jq nothing (or too much)
# to look at, and "nothing found" must never be read from it. On failure ERR says why, OUT is empty.
#   List            a Kubernetes List: items is an array of named objects, and it is the last page
#   Values          helm get values --all: an object      UserValues  the same, or null (no values)
#   History         helm history --max 1: one revision with its status and chart
#   Object/NAME     the Kubernetes object of that name
read_json() {
  local kind="$1" out="$2" err="$3"; shift 3
  if ! "$@" > "$out" 2>"$err"; then : > "$out"; return 1; fi
  jq -es --arg kind "${kind%%/*}" --arg name "${kind#*/}" '
    def text: type == "string" and . != "";
    length == 1 and (.[0] |
      if $kind == "List" then type == "object" and ((.kind | type) == "string" and (.kind | endswith("List")))
          and (.items | type) == "array" and all(.items[]; type == "object" and (.metadata | type) == "object" and (.metadata.name | text))
          and ((.metadata.continue // "") == "")
      elif $kind == "Values" then type == "object"
      elif $kind == "UserValues" then type == "object" or . == null
      elif $kind == "History" then type == "array" and length == 1
          and (.[0] | type == "object" and (.revision | type) == "number" and (.status | text) and (.chart | text))
      elif $kind == "Object" then type == "object" and (.metadata | type) == "object" and .metadata.name == $name
          and ((.data // {}) | type) == "object"
      else false end)' "$out" >/dev/null 2>&1 && return 0
  : > "$out"; echo "the answer is not one complete JSON document of the expected form" > "$err"; return 1
}

# The cluster's Kubernetes version and API versions, so a render (08, 09) sees what
# helm upgrade sees (helm template alone assumes its built-in defaults; the chart
# branches on .Capabilities.APIVersions and .Capabilities.KubeVersion).
CAPS=()
collect_caps() {
  (( ${#CAPS[@]} )) && return 0
  local vj ver apis
  vj="$(kc version -o json 2>/dev/null)" || return 1
  ver="$(jq -r '.serverVersion.gitVersion // ""' <<<"$vj" 2>/dev/null)" || return 1
  [[ "$ver" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]] || return 1
  apis="$(kc api-versions 2>/dev/null)" || return 1
  apis="$(grep -E '^[A-Za-z0-9.-]+(/[A-Za-z0-9.-]+)?$' <<<"$apis" | paste -sd, - || true)"
  [[ -n "$apis" ]] || return 1
  CAPS=(--kube-version "$ver" --api-versions "$apis")
}

# Write settings into VALUES (block-style YAML, comments kept). Used by 06 and
# 08 so a later 03-install.sh (VALUES + the same -f files) keeps them.
set_values() { # JSON list of [path[], value, raw?]
  SETTINGS="$1" python3 - "$VALUES" <<'PY'
import json, os, re, sys
path = sys.argv[1]; lines = open(path).read().split("\n")
KEY = lambda k: re.compile(r"^(\s*)" + re.escape(k) + r"\s*:(\s|$)")
def scalar(v, raw):
    if raw: return v
    if isinstance(v, bool): return "true" if v else "false"
    # quote anything YAML (1.1 or 1.2) would read as another type: a Secret named
    # 123 must stay the string "123", as in the JSON overlay helm gets
    implicit = re.fullmatch(r"(?i)[-+]?(\d[\d_]*(\.\d*)?|\.\d+)(e[-+]?\d+)?|[-+]?0x[0-9a-f_]+|[-+]?0b[01_]+|[-+]?0o?[0-7_]+|[-+]?\.(inf|nan)|"
                            r"y|n|yes|no|on|off|true|false|null|~|\d+(:[0-5]?\d)+(\.\d*)?|\d{4}-\d\d?-\d\d?.*", v)
    return json.dumps(v) if re.search(r"[:#{}\[\],&*!|>'\"%@`]|^\s|\s$", v) or v == "" or implicit else v
def comment(rest):
    # The trailing " # ..." of a value (a # inside quotes is part of the value).
    q = None
    for i, ch in enumerate(rest):
        if q:
            if ch == q: q = None
        elif ch in "'\"": q = ch
        elif ch == "#" and (i == 0 or rest[i-1] in " \t"): return " " + rest[i:].rstrip()
    return ""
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
            lines[found:j] = [m.group(1) + key + ": " + scalar(value, raw) + comment(rest)]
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

# Private backup of the deployed install Secrets (the only copy of the
# encryption keys once configure-rds.sh has run). Never under evidence/.
# Writes $STATE_DIR/backups/<ts>/secrets.json (0600) and verifies it.
# The install Secrets, read by name (no list permission needed).
INSTALL_SECRETS=(agent-relay-secrets agent-relay-read-api agent-relay-ingest-edge-runtime search-indexer-runtime search-indexer-owner)
# Returns 0 = verified backup written, 1 = none of them exist (proven NotFound),
# 2 = any read failed (denied, timeout...): never treated as "empty".
backup_secrets() { # label
  local dir="$STATE_DIR/backups/$RUN_TS-$1-$$" out acc j err name found=0
  mkdir -p "$dir"; chmod 700 "$STATE_DIR/backups" "$dir"
  out="$dir/secrets.json"
  # Secret data only ever moves through private 0600 files and stdin, never argv.
  acc="$(private_tmp)"; j="$(private_tmp)"; err="$(private_tmp)"
  : > "$acc"
  for name in "${INSTALL_SECRETS[@]}"; do
    if read_json "Object/$name" "$j" "$err" k get secret "$name" -o json; then
      jq -c '{apiVersion:"v1",kind:"Secret",type:.type,metadata:{name:.metadata.name,namespace:.metadata.namespace},data:(.data // {})}' \
        < "$j" >> "$acc" || { bad "Secret $name: unreadable JSON"; return 2; }
      found=$((found + 1))
    elif grep -q 'NotFound' "$err"; then :
    else bad "can't read Secret $name for the backup: $(head -c 200 "$err")"; return 2; fi
  done
  : > "$j"
  (( found > 0 )) || { rmdir "$dir" 2>/dev/null; return 1; }
  jq -s '{apiVersion:"v1",kind:"List",items:.}' < "$acc" > "$out"; chmod 600 "$out"; : > "$acc"
  kc apply --dry-run=client -f "$out" >/dev/null 2>&1 || { bad "backup $out does not parse as a restorable Secret list"; return 2; }
  # Every encryption key the cluster holds must be in the backup, byte for byte.
  # A failed re-read is a stop, not a skip.
  local key live saved
  live="$(private_tmp)"; saved="$(private_tmp)"
  for key in selfhost-encryption-key SUMMARY_MASTER_KEYS; do
    if ! k get secret agent-relay-secrets -o "jsonpath={.data.$key}" > "$live" 2>"$err"; then
      if grep -q 'NotFound' "$err" && ! jq -e '.items[] | select(.metadata.name=="agent-relay-secrets")' "$out" >/dev/null; then continue; fi
      bad "can't re-read $key from agent-relay-secrets to verify the backup: $(head -c 200 "$err")"; return 2
    fi
    jq -j --arg k "$key" '.items[] | select(.metadata.name=="agent-relay-secrets") | .data[$k] // empty' "$out" > "$saved"
    if [[ -s "$live" ]] && ! cmp -s "$live" "$saved"; then bad "backup lacks the deployed $key"; return 2; fi
    [[ -s "$live" ]] && info "backup has the deployed $key"
  done
  : > "$live"; : > "$saved"
  info "backup: $out ($(jq '.items | length' "$out") Secrets, 0600, restorable)"
  info "restore: kubectl --context $KUBE_CONTEXT apply -f $out   (move a copy to their secret store; it holds every key)"
  return 0
}

# A run that writes Secret backups into STATE_DIR or reads credential files from
# it (rds-setup.sh's secret-files/) refuses unless the whole tree is this user's
# and private: no symlink, no group/other permission bit on any file or
# directory. Used by 08 and 09.
state_dir_private() {
  if [[ ! -e "$STATE_DIR" ]]; then mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR" || die "could not create STATE_DIR $STATE_DIR"; return 0; fi
  [[ -d "$STATE_DIR" && ! -L "$STATE_DIR" ]] || die "STATE_DIR $STATE_DIR is not a directory (or is a symlink): set STATE_DIR in env.sh to this runner's private state directory"
  local out rc
  set +e
  out="$(find "$STATE_DIR" \( -type l -o ! -user "$(id -u)" -o -perm -040 -o -perm -020 -o -perm -010 \
           -o -perm -004 -o -perm -002 -o -perm -001 -o \( ! -type d ! -type f \) \) -print 2>&1)"; rc=$?
  set -e
  (( rc == 0 )) || die "can't inspect STATE_DIR $STATE_DIR ($(head -c 200 <<<"$out")): it holds Secret backups and credential files; nothing changed"
  if [[ -n "$out" ]]; then
    head -n 5 <<<"$out" | sed 's/^/    /'
    die "STATE_DIR $STATE_DIR is not private (above: a symlink, another owner, or group/other access). It holds Secret backups and credential files: chmod -R go-rwx '$STATE_DIR' (and remove links/foreign files), keep it on the dedicated encrypted runner, then rerun; nothing changed"
  fi
}

# Record what $RELEASE runs now into FILE (0600): Helm revision, chart and
# status, the image references the Deployments ask for (a tag stays a tag) and
# the digests the running containers resolved to. Sets RECORDED to a summary.
# Used by 08 and 09 before they change anything (their rollback target).
RECORDED=""
record_release_state() { # file revision chart status
  local f="$1" sel="app.kubernetes.io/instance=$RELEASE"
  : > "$f"; chmod 600 "$f"
  echo "release $RELEASE revision $2 chart $3 status $4" > "$f"
  RECORDED="Helm revision $2"
  if { echo "# configured image references (Deployment templates)"
       k get deploy -l "$sel" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .spec.template.spec.containers[*]}{.image}{" "}{end}{"\n"}{end}'; } >> "$f" 2>/dev/null
  then RECORDED="$RECORDED, configured image references"; else warn "could not record the Deployments' image references"; fi
  if { echo "# running image IDs (pod containerStatuses)"
       k get pods -l "$sel" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .status.containerStatuses[*]}{.imageID}{" "}{end}{"\n"}{end}'; } >> "$f" 2>/dev/null
  then RECORDED="$RECORDED, running image IDs"; else warn "could not record the running pods' image IDs"; fi
}

# Exit status from FAIL/TODO counts. $1=strict treats TODO as failure.
finish() {
  if (( FAILS > 0 )); then info "RESULT: FAIL ($FAILS FAIL, $PENDING TODO). Evidence: $EVID"; exit 1; fi
  if (( PENDING > 0 )); then
    if [[ "${1:-}" == strict ]]; then info "RESULT: INCOMPLETE ($PENDING TODO). Evidence: $EVID"; exit 2; fi
    info "RESULT: READY WITH $PENDING TODO (each names the step that fixes it). Evidence: $EVID"; exit 0
  fi
  info "RESULT: PASS. Evidence: $EVID"; exit 0
}

# Prove the OIDC client secret relay-control holds is the one Okta expects,
# from inside the relay-control pod (its egress, its mounted secret; the secret
# never leaves the pod): POST the token endpoint with client_secret_basic and a
# made-up code. Okta answers invalid_grant when the client authenticated
# (right ID + secret) and invalid_client when it did not.
# Prints: OK invalid_grant sha=<hex> | BADSECRET invalid_client sha=<hex> | ERROR <detail>
# (sha = sha256 of the secret file the pod mounted: lets 06 tie the running pod
# to the exact secret it compared in Okta, without the secret leaving the pod)
okta_secret_probe() { # [pod/<name>]  default: the relay-control deployment (any one pod)
  local ctrl="${1:-}"
  [[ -n "$ctrl" ]] || ctrl="$({ k get deploy -o name 2>/dev/null || true; } | grep -E 'relay-control$' | head -n1 || true)"
  [[ -n "$ctrl" ]] || { echo "ERROR no relay-control"; return 1; }
  k exec "$ctrl" -- node -e '
const fs = require("fs");
const iss = process.env.SELFHOST_OIDC_ISSUER, id = process.env.SELFHOST_OIDC_CLIENT_ID, f = process.env.SELFHOST_OIDC_CLIENT_SECRET_FILE;
if (!iss || !id || !f) { console.log("ERROR oidc not configured in this pod"); process.exit(0); }
// Read ONCE; the same normalization as 06 (strip one trailing newline, nothing
// else); the hash below is of exactly the bytes used to authenticate.
const sec = fs.readFileSync(f, "utf8").replace(/\n$/, "");
if (!sec) { console.log("ERROR empty client secret in the pod"); process.exit(0); }
const buf = Buffer.from(sec, "utf8");
(async () => {
  const d = await (await fetch(iss.replace(/\/$/, "") + "/.well-known/openid-configuration")).json();
  const r = await fetch(d.token_endpoint, { method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", authorization: "Basic " + Buffer.from(encodeURIComponent(id) + ":" + encodeURIComponent(sec)).toString("base64") },
    body: new URLSearchParams({ grant_type: "authorization_code", code: "kit-probe-not-a-real-code", redirect_uri: process.env.SELFHOST_OIDC_REDIRECT_URL || "https://invalid.example/login/oidc/callback" }) });
  const j = await r.json().catch(() => ({}));
  const e = j.error || ("http_" + r.status);
  const h = require("crypto").createHash("sha256").update(buf).digest("hex");
  console.log((e === "invalid_grant" ? "OK invalid_grant" : e === "invalid_client" ? "BADSECRET invalid_client" : "ERROR " + e) + " sha=" + h);
})().catch(err => console.log("ERROR " + String(err).slice(0, 160)));
' 2>&1 | tail -n1
}

# What a psql Job script may print of psql: psql_why_into FILE puts why() and ans() in front of FILE.
# psql quotes parts of a connection URL it can't use (a password with an unescaped / or @ shows up as
# a "port" or a "host name", one with %3A as the user). So no psql text is ever passed on: why() names
# one of the fixed reasons below, with the SQLSTATE a server error carries (VERBOSITY=verbose), and
# ans() keeps the answer of a query that worked without the warnings psql prints beside it. Both run
# in the pod, so the Job log is clean too.
psql_why_into() {
  local t; t="$(private_tmp)"
  { cat <<'WHY'
ans() { printf '%s\n' "$1" | grep -vE '^(psql:|WARNING:|NOTICE:|DETAIL:|HINT:|LOCATION:|BEGIN$|COMMIT$)'; }
why() { # psql-output
  case "$1" in
    "psql: "*) # no session
      case "$1" in
        *"could not translate host name"*) w="host not found (check the host, and that special characters in the password are percent-encoded)" ;;
        *"authentication failed"*|*"no password supplied"*) w="authentication failed" ;;
        *"is not permitted to log in"*) w="the login may not log in (NOLOGIN)" ;;
        *"no pg_hba.conf entry"*) w="the server has no access rule for this login (pg_hba.conf)" ;;
        *"timeout expired"*|*"timed out"*) w="timeout" ;;
        *"Connection refused"*) w="connection refused" ;;
        *"too many "*|*"remaining connection slots"*) w="too many connections" ;;
        *SSL*|*certificate*) w="TLS failure" ;;
        *FATAL:*database*"does not exist"*) w="the database does not exist (or the connection URL is malformed)" ;;
        *FATAL:*"permission denied"*) w="permission denied" ;;
        *) w="psql could not use the connection URL, or could not connect (its message may quote the URL, so it is not shown)" ;;
      esac ;;
    *)
      c="$(printf '%s\n' "$1" | sed -nE 's/^(psql:<stdin>:[0-9]+: )?(ERROR|FATAL|PANIC): +([0-9A-Z]{5}): .*/\3/p' | head -n 1)"
      case "$c:$1" in
        42P01:*|3F000:*|*"relation "*"does not exist"*|*"schema "*"does not exist"*) w="missing relation" ;;
        42501:*|*"permission denied"*) w="permission denied" ;;
        42883:*) w="missing function" ;;
        57014:*|*"statement timeout"*|*"lock timeout"*) w="timeout" ;;
        25006:*) w="refused: the session is read-only" ;;
        *"needs an install with no erasure receipt"*) w="an erasure receipt already exists in this database" ;;
        *"is bound to another eraser role"*) w="it is already bound to another eraser role" ;;
        *"needs a bound attestation"*) w="the attestation or the eraser role is incomplete" ;;
        *"server closed the connection"*|*"connection to server was lost"*|57P0[123]:*) w="the connection was lost" ;;
        *) w="database error (its text is not shown; see the PostgreSQL log)" ;;
      esac
      [ -z "$c" ] || w="$w, SQLSTATE $c" ;;
  esac
  printf '%s' "$w"
}
WHY
    cat "$1"; } > "$t" && cat "$t" > "$1"
}

# Read-only database ownership check, run as a Job IN the cluster (RDS is reached
# from pods; credentials stay in the pod). Each database is opened with the
# login its own Secret key holds (in a broken install that is the master login)
# and asked: how many tables does the master user own, and do the key tables
# hold rows? Prints one line per database:
#   DB <name> master_owned=<n> rows=<table>:<count>,... | DB <name> ERROR <detail>
db_ownership_check() {
  local name="kit-db-ownership" master="${RDS_ADMIN_USER:-postgres}"
  local img="${PSQL_IMAGE:-ghcr.io/cloudnative-pg/postgresql:17-standard-trixie@sha256:ed6923f9ba2399cf9070379a353c710c29ced8a294be73986a2c3dae7e599ce3}"
  local script; script="$(private_tmp)"
  cat > "$script" <<'SH'
set -u
command -v why >/dev/null && command -v ans >/dev/null || { for d in relaycontrol relaycast hoopdb; do echo "DB $d ERROR the Job script is incomplete (psql_why_into did not run)"; done; echo DONE; exit 0; }
check() { # db urlvar keytables...
  local db="$1" url="${!2:-}"; shift 2
  [ -n "$url" ] || { echo "DB $db ERROR no URL in the Secret"; return; }
  local q="SELECT count(*) FROM pg_tables WHERE tableowner = '$MASTER' AND schemaname NOT IN ('pg_catalog','information_schema')"
  local n; n="$(psql "$url" -X -A -t -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -c "$q" 2>&1)" || { echo "DB $db ERROR $(why "$n")"; return; }
  n="$(ans "$n")"
  case "$n" in ""|*[!0-9]*) echo "DB $db ERROR the table lookup gave no usable answer"; return ;; esac
  local rows="" t c sch
  for t in "$@"; do
    # A failed lookup is "unknown", never "no such table".
    if ! sch="$(psql "$url" -X -A -t -v ON_ERROR_STOP=1 -c "SELECT schemaname FROM pg_tables WHERE tablename = '$t' AND schemaname NOT IN ('pg_catalog','information_schema') LIMIT 1" 2>/dev/null)"; then
      rows="${rows}${rows:+,}$t:unknown"; continue
    fi
    [ -n "$sch" ] || continue
    c="$(psql "$url" -X -A -t -c "SELECT count(*) FROM \"$sch\".\"$t\"" 2>/dev/null)" || c="unknown"
    [ -n "$c" ] || c="unknown"
    rows="${rows}${rows:+,}$t:$c"
  done
  echo "DB $db master_owned=$(printf '%s' "$n" | tr -d '[:space:]') rows=${rows:-none}"
}
check relaycontrol CONTROL_URL users workspaces organizations sessions agents
check relaycast CAST_URL workspaces agents messages channels
check hoopdb HOOP_URL session_index sessions session_events events
# Which instance the Secrets point at (host only, never credentials). Only a well-formed URL shows its
# host: in a malformed one, what looks like the host can be a part of the password.
for v in CONTROL_URL CAST_URL HOOP_URL; do u="${!v:-}"; [ -n "$u" ] && printf '%s\n' "$u" | sed -nE -e 's#^[a-z]+://([^@/]*@)?([A-Za-z0-9._-]+)(:[0-9]+)?([/?][^@]*)?$#HOST \2#p' -e t -e 's#.*#HOST (unreadable-URL)#p'; done | sort -u
echo "DONE"
SH
  psql_why_into "$script"
  k delete job "$name" --ignore-not-found >/dev/null 2>&1
  k delete cm "$name" --ignore-not-found >/dev/null 2>&1
  k create cm "$name" --from-file=check.sh="$script" >/dev/null || { echo "DB all ERROR can't create the check ConfigMap"; return 1; }
  jq -n --arg n "$name" --arg img "$img" --arg m "$master" '
   { apiVersion: "batch/v1", kind: "Job", metadata: { name: $n },
     spec: { backoffLimit: 0, ttlSecondsAfterFinished: 300, template: { spec: {
       restartPolicy: "Never", automountServiceAccountToken: false,
       securityContext: { runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: { type: "RuntimeDefault" } },
       volumes: [ { name: "s", configMap: { name: $n } }, { name: "ca", configMap: { name: "rds-ca", optional: true } } ],
       containers: [ { name: "psql", image: $img, command: ["bash", "/s/check.sh"],
         env: [ { name: "MASTER", value: $m }, { name: "PGSSLROOTCERT", value: "/ca/ca.crt" }, { name: "PGCONNECT_TIMEOUT", value: "15" },
           { name: "CONTROL_URL", valueFrom: { secretKeyRef: { name: "agent-relay-secrets", key: "database-url", optional: true } } },
           { name: "CAST_URL", valueFrom: { secretKeyRef: { name: "agent-relay-secrets", key: "database-owner-url", optional: true } } },
           { name: "HOOP_URL", valueFrom: { secretKeyRef: { name: "agent-relay-secrets", key: "HOOPDB_URL", optional: true } } } ],
         securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
         volumeMounts: [ { name: "s", mountPath: "/s" }, { name: "ca", mountPath: "/ca", readOnly: true } ] } ] } } } }' \
    | k apply -f - >/dev/null || { echo "DB all ERROR can't create the check Job"; return 1; }
  local s="" _
  for _ in $(seq "${DBCHECK_WAIT_LOOPS:-60}"); do
    s="$(k get job "$name" -o jsonpath='{.status.succeeded}{"/"}{.status.failed}' 2>/dev/null || true)"
    [[ "$s" == 1/* || "$s" == */1 ]] && break; sleep "${DBCHECK_POLL:-3}"
  done
  local out; out="$(k logs "job/$name" 2>/dev/null || true)"
  # Only a completed Job with exactly one valid line per database counts.
  if [[ "$s" != 1/* ]] || ! grep -q '^DONE$' <<<"$out"; then
    grep '^DB ' <<<"$out" || true
    echo "DB all ERROR the check Job did not complete (status '$s')"
  else
    local d
    for d in relaycontrol relaycast hoopdb; do
      [[ "$(grep -cE "^DB $d (master_owned=[0-9]+ rows=|ERROR )" <<<"$out")" == 1 ]] || echo "DB $d ERROR no single result for this database"
    done
    grep '^DB ' <<<"$out"
    # Plan B: RDS_HOST is another instance than the one the Secrets use.
    if [[ -n "${RDS_HOST:-}" ]] && grep '^HOST ' <<<"$out" | grep -qv " $RDS_HOST\$"; then
      if grep '^HOST ' <<<"$out" | grep -q " $RDS_HOST\$"; then
        echo "HOSTMIX the Secrets point at several hosts ($(grep '^HOST ' <<<"$out" | cut -d' ' -f2 | tr '\n' ' ')), RDS_HOST is $RDS_HOST"
      else
        echo "PLANB RDS_HOST $RDS_HOST is not the instance the Secrets use ($(grep '^HOST ' <<<"$out" | cut -d' ' -f2 | tr '\n' ' '))"
      fi
    fi
  fi
  k delete job "$name" --ignore-not-found --wait=false >/dev/null 2>&1; k delete cm "$name" --ignore-not-found >/dev/null 2>&1
}
# Decision from db_ownership_check lines on stdin.
db_ownership_decision() {
  awk '
    /^PLANB / { planb=$0; next }
    /^HOSTMIX / { mix=$0; next }
    /^DB / { if ($3 == "ERROR") { err=1; next }
             seen[$2]=1
             split($3, a, "="); mo += a[2] + 0
             split($4, b, "="); n = split(b[2], r, ",")
             for (i = 1; i <= n; i++) { split(r[i], kv, ":")
               # A fresh install seeds exactly one bootstrap admin user and one
               # organization in relaycontrol (seen live on 2026.11.18): only more
               # than that is use; every other key table: any row is use.
               lim = ($2 == "relaycontrol" && (kv[1] == "users" || kv[1] == "organizations")) ? 1 : 0
               if (kv[2] == "unknown") unk=1; else if (kv[2] + 0 > lim) data=1 } }
    END {
      # A host mismatch never yields a path: the target itself was not checked.
      if (mix != "")      { print "UNKNOWN: " substr(mix, 9) "; fix the Secrets/RDS_HOST so they agree, then rerun 01"; exit }
      if (planb != "")    { print "UNKNOWN (Plan B): " substr(planb, 7) ". The check above is for the old instance only; if RDS_HOST is a NEW, empty PostgreSQL 16+ instance, run 03 (no reset) against it; otherwise point the Secrets at it and rerun 01"; exit }
      if (err || !seen["relaycontrol"] || !seen["relaycast"] || !seen["hoopdb"]) {
                          print "UNKNOWN: not every database could be checked (see above); ask their DBA before choosing a path"; exit }
      if (mo == 0)        print "in-place OK: no table is owned by the master login (03 in place)"
      else if (data)      print "data present: STOP. Master-owned tables hold rows: new PostgreSQL 16+ instance, or contact Agent Relay support"
      else if (unk)       print "data present: STOP. Master-owned tables, and their row counts could not be read: treat as data, contact Agent Relay support"
      else                print "reset needed: confirm nothing stored, then 03 --reset-databases (" mo " master-owned tables; key tables hold only the install seed: 1 bootstrap admin, 1 organization)"
    }'
}

# cert_uncovered SANS: print each install host ($DOMAIN, api., cast., history.)
# that SANS (one name per line) does not cover. A wildcard covers exactly one
# label: *.example.com covers ar.example.com but NOT api.ar.example.com.
cert_uncovered() {
  local h
  for h in "$DOMAIN" "api.$DOMAIN" "cast.$DOMAIN" "history.$DOMAIN"; do
    grep -qixF "$h" <<<"$1" || grep -qixF "*.${h#*.}" <<<"$1" || echo "$h"
  done
}

# --- Sessions (Locker) bucket settings operator session erase needs ----------------------
# 08-session-erase.sh enforces part of this (versioning at --stage bytes; with fence-aware
# workers also default encryption and expiring lifecycle rules at --stage fence and bytes)
# and never checks MFA delete. 01-preflight.sh runs the complete check below as WARNs.

# sessions_values_files: set SESSIONS_VALUES_FILES to the ordered values files the install
# passes to helm (helm_args: HELM_EXTRA_VALUES, VALUES, then the layout overlay). An extra
# file that is not local is taken from the release chart (pulled read-only, at most once);
# one that can't be found is listed as "MISSING:<name>" so the resolver reports it unknown.
SESSIONS_VALUES_FILES=()
sessions_values_files() {
  local f d=""
  SESSIONS_VALUES_FILES=()
  for f in ${HELM_EXTRA_VALUES:-}; do
    if [[ -f "$f" ]]; then SESSIONS_VALUES_FILES+=("$f"); continue; fi
    if [[ -z "$d" ]]; then
      if [[ -n "$CHART_DIR" ]]; then d="$CHART_DIR/.."
      else d="$(mktemp -d)"; on_exit "rm -rf '$d'"
        helm pull "$HELM_CHART" --version "$CHART_VERSION" --untar --untardir "$d" >/dev/null 2>&1 || true; fi
    fi
    if [[ -f "$d/agent-relay/${f#charts/agent-relay/}" ]]; then SESSIONS_VALUES_FILES+=("$d/agent-relay/${f#charts/agent-relay/}")
    else SESSIONS_VALUES_FILES+=("MISSING:$f"); fi
  done
  SESSIONS_VALUES_FILES+=("${VALUES:-MISSING:VALUES}")
  if [[ -s "${STATE_DIR:-}/hoopdb-layout-values.yaml" ]]; then SESSIONS_VALUES_FILES+=("$STATE_DIR/hoopdb-layout-values.yaml"); fi
}

# values_sessions_bucket FILE...: the sessions bucket and key root the merged values files
# give, later files winning (helm -f order). The bucket is site.sessionsBucket, else
# sessions-pipeline.ingestEdge.locker.bucket (as 08 reads them); the key root is
# sessions-pipeline.ingestEdge.keyRoot. Prints two lines:
#   bucket <value>|- <how>        keyroot <value>|- <how>
# <how> is "from <file>", "chart default" (keyroot only, when every file was read and none
# sets it), "unset" (bucket) or "unknown: <reason>". An explicit empty string overrides an
# earlier file, as in helm; the merged result then counts as absent (site.sessionsBucket ""
# falls back to the Locker bucket, as 08 does), and an empty keyRoot is unknown (the chart
# rejects it), so the value printed is never empty. An explicit null (null, ~ or no value)
# on a key or on a mapping above it removes it, as in helm: earlier files no longer count and
# the chart default applies (site and Locker bucket "", keyRoot 96bulls), labelled with the
# file that nulled it. A file is read with PyYAML when it is
# installed, else with a block-mapping scanner that refuses (unknown, never a guess) flow
# maps/lists, anchors, aliases, merge keys, tags, tabs and multi-document files anywhere
# under site: or sessions-pipeline:. A missing or unreadable file makes every key it could
# set unknown unless a later file sets it.
values_sessions_bucket() {
  python3 -I - "$@" <<'PY'
import os, re, sys
KEYS = {"site": ("site", "sessionsBucket"), "locker": ("sessions-pipeline", "ingestEdge", "locker", "bucket"),
        "keyroot": ("sessions-pipeline", "ingestEdge", "keyRoot")}
ROOTS = ("site", "sessions-pipeline")
class Unreliable(Exception): pass
NULL = object()  # an explicit null: helm removes the key, so the chart default applies
NULLS = ("null", "Null", "NULL", "~")

def by_yaml(text):
    if os.environ.get("SESSIONS_VALUES_SCANNER") == "1": raise ImportError  # tests: the no-PyYAML path
    import yaml  # PyYAML, when installed
    docs = [d for d in yaml.safe_load_all(text) if d is not None]
    if len(docs) > 1: raise Unreliable("more than one YAML document")
    doc = docs[0] if docs else {}
    if not isinstance(doc, dict): raise Unreliable("not a mapping")
    out = {}
    for name, path in KEYS.items():
        cur, ok = doc, True
        for i, k in enumerate(path):
            if not isinstance(cur, dict): raise Unreliable(".".join(path[:i]) + " is not a mapping")
            if k not in cur: ok = False; break
            cur = cur[k]
            if cur is None: out[name] = NULL; ok = False; break  # null here or above: removed
        if ok and isinstance(cur, (dict, list)): raise Unreliable(".".join(path) + " is a mapping or list")
        if ok:  # "" is kept: it overrides
            if isinstance(cur, bool): cur = "true" if cur else "false"
            out[name] = str(cur)
    return out

def by_scan(text):
    if "\t" in text: raise Unreliable("tab characters")
    out, stack, content, pending = {}, [], False, None
    def nulled(path):  # an explicit null at path removes every key read at or under it
        for name, p in KEYS.items():
            if p[:len(path)] == path: out[name] = NULL
    for n, line in enumerate(text.split("\n"), 1):
        st = line.lstrip(" ")
        if not st or st.startswith("#"): continue
        if re.match(r"(---|\.\.\.)(\s|$)", line):
            if content: raise Unreliable("more than one YAML document")
            continue
        if not content and re.match(r"(\{\s*\}|~|null)\s*(#.*)?$", line): continue  # an empty document
        content = True
        ind = len(line) - len(st)
        if pending is not None:
            # "key:" with no value: a mapping or list follows (deeper, or "- " at the same
            # indent), else it is null
            if not (ind > pending[0] or (ind == pending[0] and (st.startswith("- ") or st == "-"))): nulled(pending[1])
            elif pending[1] in KEYS.values(): raise Unreliable("line %d: %s is a mapping or list" % (n, ".".join(pending[1])))
            pending = None
        if st.startswith("- ") or st == "-": continue  # list items: no path read here is inside a list
        m = re.match(r"""("[^"]*"|'[^']*'|[^\s:#'"{\[][^:#]*?)\s*:(?:\s+(.*))?$""", st)
        if not m:
            if ind == 0 or any(k in ROOTS for _, k in stack[:1]): raise Unreliable("line %d is not a plain key: value" % n)
            continue
        while stack and stack[-1][0] >= ind: stack.pop()
        key = m.group(1).strip("\"'")
        path = tuple(k for _, k in stack) + (key,)
        raw = (m.group(2) or "").strip()
        val = raw
        if val and val[0] in "\"'":
            q = val[0]; end = val.find(q, 1)
            if end < 0: raise Unreliable("line %d: unterminated quote" % n)
            rest = val[end + 1:].strip()
            if rest and not rest.startswith("#"): raise Unreliable("line %d: text after a quoted value" % n)
            val = val[1:end]
        else:
            val = re.sub(r"(^|\s+)#.*$", "", val).strip()
        # Only a path that is (or leads to) one we read must be plain: a flow map, alias, merge
        # key, tag or block scalar there could hide or change the value. Elsewhere they are fine.
        if path[0] in ROOTS and any(path[:-1] == p[:len(path) - 1] for p in KEYS.values()):
            if key == "<<" or (any(path == p[:len(path)] for p in KEYS.values())
                               and (val[:1] in ("{", "[", "&", "*", "!", "|", ">") or raw[:1] in ("&", "*", "!"))):
                raise Unreliable("line %d: flow map/list, anchor, alias, merge key, tag or block scalar at %s" % (n, ".".join(path)))
            quoted = raw[:1] in ("\"", "'")
            if any(path == p[:len(path)] for p in KEYS.values()) and not quoted and val in NULLS: nulled(path)
            elif any(path == p[:len(path)] for p in KEYS.values()) and not quoted and not val: pending = (ind, path)
            else:
                for name, p in KEYS.items():
                    if path == p and (val or quoted): out[name] = val  # a quoted "" overrides
                    elif path == p[:len(path)] and (val or quoted) and len(path) < len(p): raise Unreliable("line %d: %s has a scalar value" % (n, ".".join(path)))
        stack.append((ind, key))
    if pending is not None: nulled(pending[1])
    return out

files = []
for f in sys.argv[1:]:
    if f.startswith("MISSING:"): files.append((f[8:], None, "not found")); continue
    try: text = open(f).read()
    except OSError as e: files.append((f, None, "can't read it")); continue
    try:
        try: vals = by_yaml(text)
        except ImportError: vals = by_scan(text)
        files.append((f, vals, None))
    except Unreliable as e: files.append((f, None, str(e)))
    except Exception as e: files.append((f, None, "can't parse it (%s)" % type(e).__name__))

def resolve(name):
    for f, vals, why in reversed(files):
        if vals is None: return None, "unknown: %s: %s" % (f, why)
        if name in vals and vals[name] is NULL: return None, "null in " + f
        if name in vals: return vals[name], "from " + f
    return None, "unset"

site, site_how = resolve("site")
locker, locker_how = resolve("locker")
if locker == "": locker, locker_how = None, "unset"
if site: print("bucket", site, site_how)
elif site_how.startswith("unknown"): print("bucket -", site_how)
elif locker is not None: print("bucket", locker, locker_how)
elif locker_how.startswith("unknown"): print("bucket -", locker_how)
elif locker_how.startswith("null in"): print("bucket - unset (%s)" % locker_how)
else: print("bucket - unset")
kr, kr_how = resolve("keyroot")
if kr == "": print("keyroot - unknown: %s sets sessions-pipeline.ingestEdge.keyRoot empty (the chart rejects it)" % kr_how[5:])
elif kr is not None: print("keyroot", kr, kr_how)
elif kr_how.startswith("unknown"): print("keyroot -", kr_how)
elif kr_how.startswith("null in"): print("keyroot 96bulls chart default (%s)" % kr_how)
else: print("keyroot 96bulls chart default")
PY
}

# sessions_bucket_policy_denies BUCKET ERRFILE: READ-ONLY (s3api get-bucket-policy). An SSE-S3
# sessions bucket's policy should carry the exact DenySSEKMSWrites and DenySSECWrites statements
# (docs/self-hosted-eks.md#sessions-bucket-settings), so no writer creates an SSE-KMS, DSSE-KMS
# or SSE-C object. Prints one "OK|NO|UNKNOWN policy <text>" line. StringEquals values are
# compared exactly (case-sensitive); only Null's false may be a JSON boolean.
sessions_bucket_policy_denies() {
  local b="$1" err="$2" out missing code
  if out="$(aws s3api get-bucket-policy --bucket "$b" --output json 2>"$err")"; then
    missing="$(jq -r --arg b "$b" '
      def flat: if type == "array" then . else [.] end;
      def deny($op; $key; $vals):
        type == "object" and .Effect == "Deny"
        and (has("NotPrincipal") or has("NotAction") or has("NotResource") | not)
        and (.Principal == "*" or .Principal == {"AWS": "*"} or .Principal == {"AWS": ["*"]})
        and ((.Action | flat) | index("s3:PutObject") != null)
        and ((.Resource | flat) | any(test("^arn:aws[a-z-]*:s3:::" + ($b | gsub("\\."; "\\.")) + "/\\*$")))
        and ((.Condition // {}) | keys) == [$op]
        and ((.Condition[$op] | type) == "object" and (.Condition[$op] | keys) == [$key])
        and ((.Condition[$op][$key] | flat | map(if . == false and $op == "Null" then "false" else . end)) | sort) == $vals;
      (.Policy | fromjson | .Statement | flat) as $s
      | [ (if any($s[]; deny("StringEquals"; "s3:x-amz-server-side-encryption"; ["aws:kms", "aws:kms:dsse"])) then empty else "DenySSEKMSWrites" end),
          (if any($s[]; deny("Null"; "s3:x-amz-server-side-encryption-customer-algorithm"; ["false"])) then empty else "DenySSECWrites" end) ]
      | join(" ")' <<<"$out" 2>/dev/null || echo unreadable)"
    if [[ "$missing" == unreadable ]]; then echo "UNKNOWN policy the bucket policy of $b could not be parsed :: confirm with the AWS admin it has the DenySSEKMSWrites and DenySSECWrites statements from docs/self-hosted-eks.md#sessions-bucket-settings"
    elif [[ -z "$missing" ]]; then echo "OK policy sessions bucket $b policy denies SSE-KMS/DSSE-KMS and SSE-C writes (DenySSEKMSWrites, DenySSECWrites)"
    else echo "NO policy sessions bucket $b policy lacks the exact $missing statement(s) :: the AWS admin merges them from docs/self-hosted-eks.md#sessions-bucket-settings (\"Bucket policy for an SSE-S3 sessions bucket\"); a bucket from the Terraform examples with sessions_bucket_encryption = \"AES256\" gets them from the next apply"; fi
  else
    code="$(grep -oE '[A-Za-z]+(Error|Exception|Denied|NotFound|Configuration)[A-Za-z]*' "$err" | head -n1 || true)"
    grep -q NoSuchBucketPolicy "$err" && code=NoSuchBucketPolicy
    if [[ "$code" == NoSuchBucketPolicy* ]]; then echo "NO policy sessions bucket $b has no bucket policy, so no DenySSEKMSWrites/DenySSECWrites :: the AWS admin adds them from docs/self-hosted-eks.md#sessions-bucket-settings (\"Bucket policy for an SSE-S3 sessions bucket\")"
    else echo "UNKNOWN policy can't read the bucket policy of $b with this login (${code:-error}; s3:GetBucketPolicy) :: confirm with the AWS admin it has the DenySSEKMSWrites and DenySSECWrites statements from docs/self-hosted-eks.md#sessions-bucket-settings"; fi
  fi
}

# sessions_bucket_erase_checks BUCKET [KEYROOT]: READ-ONLY (s3api get-* only). Every bucket
# setting operator session erase needs, with 08-session-erase.sh's checks and fixes plus MFA
# delete. Prints "OK|NO|UNKNOWN <check> <text>" lines, check = versioning, mfa-delete,
# encryption, policy or lifecycle; policy (sessions_bucket_policy_denies) appears only when the
# default encryption is SSE-S3 (AES256) and is not one of 08-session-erase.sh's checks. An
# answer this login can't get is UNKNOWN. An empty KEYROOT (it could not be resolved) checks
# lifecycle rules over the whole bucket instead of one prefix.
sessions_bucket_erase_checks() {
  local b="$1" kr="${2:-}" out err code st mfa hits algs scope
  err="$(private_tmp)"
  if out="$(aws s3api get-bucket-versioning --bucket "$b" --output json 2>"$err")"; then
    # A bucket that was never versioned answers with no body at all.
    [[ -n "${out//[[:space:]]/}" ]] || out='{}'
    st="$(jq -r '.Status // "Disabled"' <<<"$out" 2>/dev/null || echo unreadable)"
    mfa="$(jq -r '.MFADelete // "Disabled"' <<<"$out" 2>/dev/null || echo unreadable)"
    case "$st" in
      Enabled) echo "OK versioning sessions bucket $b versioning Enabled" ;;
      unreadable) echo "UNKNOWN versioning the versioning of bucket $b could not be parsed :: confirm with the AWS admin that it is Enabled" ;;
      *) echo "NO versioning sessions bucket $b versioning is $st :: the eraser supports versioned buckets only; the AWS admin enables it: aws s3api put-bucket-versioning --bucket $b --versioning-configuration Status=Enabled" ;;
    esac
    if [[ "$mfa" == Enabled ]]; then echo "NO mfa-delete sessions bucket $b has MFA delete on: every version delete then needs the root user's MFA code, so the eraser can't delete :: the bucket owner turns it off (root user, with its MFA device): aws s3api put-bucket-versioning --bucket $b --versioning-configuration Status=Enabled,MFADelete=Disabled --mfa '<serial> <code>'"
    elif [[ "$mfa" != unreadable ]]; then echo "OK mfa-delete sessions bucket $b MFA delete off"; fi
  else
    code="$(grep -oE '[A-Za-z]+(Error|Exception|Denied|NotFound|Configuration)[A-Za-z]*' "$err" | head -n1 || true)"
    echo "UNKNOWN versioning can't read versioning of bucket $b with this login (${code:-error}; s3:GetBucketVersioning) :: confirm with the AWS admin that it is Enabled, with MFA delete off"
  fi
  if out="$(aws s3api get-bucket-encryption --bucket "$b" --output json 2>"$err")"; then
    [[ -n "${out//[[:space:]]/}" ]] || out='{}'
    algs="$(jq -r '[.ServerSideEncryptionConfiguration.Rules[]?.ApplyServerSideEncryptionByDefault.SSEAlgorithm // empty] | unique | join(" ")' <<<"$out" 2>/dev/null || echo "unreadable")"
    if [[ "$algs" == unreadable ]]; then echo "UNKNOWN encryption the default encryption of bucket $b could not be parsed :: confirm with the AWS admin it is none or SSE-S3 (AES256), never aws:kms"
    elif [[ "$algs" == *aws:kms* ]]; then echo "NO encryption sessions bucket $b default encryption is $algs :: the fence-aware erase supports none or SSE-S3 only; the AWS admin sets SSE-S3: aws s3api put-bucket-encryption --bucket $b --server-side-encryption-configuration '{\"Rules\":[{\"ApplyServerSideEncryptionByDefault\":{\"SSEAlgorithm\":\"AES256\"}}]}' and adds the DenySSEKMSWrites and DenySSECWrites bucket-policy statements from docs/self-hosted-eks.md#sessions-bucket-settings (\"Bucket policy for an SSE-S3 sessions bucket\") (a bucket from the Terraform examples without history_upload: set sessions_bucket_encryption = \"AES256\" and apply instead, which sets both, or the next apply sets it back; AES256 is refused with history_upload. Objects already written stay SSE-KMS until rewritten: keep a customer-managed KMS key that encrypted them enabled meanwhile)"
    elif [[ -z "$algs" || "$algs" == AES256 ]]; then echo "OK encryption sessions bucket $b default encryption ${algs:-none}${algs:+ (SSE-S3)}"
    else echo "NO encryption sessions bucket $b default encryption is $algs :: the fence-aware erase supports none or SSE-S3 (AES256) only"; fi
  else
    code="$(grep -oE '[A-Za-z]+(Error|Exception|Denied|NotFound|Configuration)[A-Za-z]*' "$err" | head -n1 || true)"
    if [[ "$code" == ServerSideEncryptionConfigurationNotFound* ]]; then echo "OK encryption sessions bucket $b default encryption none"
    else echo "UNKNOWN encryption can't read default encryption of bucket $b with this login (${code:-error}; s3:GetEncryptionConfiguration) :: confirm with the AWS admin it is none or SSE-S3 (AES256), never aws:kms"; fi
  fi
  [[ "${algs:-}" == AES256 ]] && sessions_bucket_policy_denies "$b" "$err"
  if [[ -n "$kr" ]]; then scope="under $kr/"; else scope="anywhere in the bucket (the key root is unknown)"; fi
  if out="$(aws s3api get-bucket-lifecycle-configuration --bucket "$b" --output json 2>"$err")"; then
    [[ -n "${out//[[:space:]]/}" ]] || out='{}'
    # rules in force whose prefix overlaps the key root (no prefix = the whole bucket);
    # with no key root, every rule in force
    hits="$(jq -r --arg k "${kr:+$kr/}" '
      [.Rules[]? | select(.Status == "Enabled")
       | (.Filter.Prefix // .Filter.And.Prefix // .Prefix // "") as $p
       | select($k == "" or ($k | startswith($p)) or ($p | startswith($k)))
       | { id: (.ID // "<no ID>"),
           why: [ (if ((.Expiration // {}) | del(.ExpiredObjectDeleteMarker) | length) > 0 then "Expiration" else empty end),
                  (if .Expiration.ExpiredObjectDeleteMarker == true then "ExpiredObjectDeleteMarker" else empty end),
                  (if .NoncurrentVersionExpiration != null then "NoncurrentVersionExpiration" else empty end) ] }
       | select(.why | length > 0) | "\(.id) (\(.why | join(", ")))"]
      | join("; ")' <<<"$out" 2>/dev/null || echo "unreadable answer")"
    if [[ "$hits" == "unreadable answer" ]]; then echo "UNKNOWN lifecycle the lifecycle rules of bucket $b could not be parsed :: confirm with the AWS admin that no rule $scope has Expiration, NoncurrentVersionExpiration or ExpiredObjectDeleteMarker"
    elif [[ -z "$hits" ]]; then echo "OK lifecycle no lifecycle rule expires objects, versions or delete markers $scope of bucket $b"
    else echo "NO lifecycle lifecycle rules on bucket $b expire objects, versions or delete markers $scope: $hits :: the AWS admin removes Expiration, NoncurrentVersionExpiration and ExpiredObjectDeleteMarker from those rules, or scopes them outside the key root (aws s3api put-bucket-lifecycle-configuration)"; fi
  else
    code="$(grep -oE '[A-Za-z]+(Error|Exception|Denied|NotFound|Configuration)[A-Za-z]*' "$err" | head -n1 || true)"
    if [[ "$code" == NoSuchLifecycleConfiguration* ]]; then echo "OK lifecycle no lifecycle rule on bucket $b"
    else echo "UNKNOWN lifecycle can't read the lifecycle rules of bucket $b with this login (${code:-error}; s3:GetLifecycleConfiguration) :: confirm with the AWS admin that no rule $scope has Expiration, NoncurrentVersionExpiration or ExpiredObjectDeleteMarker"; fi
  fi
}

# sessions_bucket_kms_key BUCKET [REGION]: READ-ONLY (s3api get-bucket-encryption, kms
# describe-key). Which KMS key, if any, the eraser must be allowed to use on the sessions bucket.
# Prints one line:
#   CMK <key ARN> <how>   default encryption is SSE-KMS (aws:kms or aws:kms:dsse) with a customer
#                         managed key; an alias or key id is resolved to its key ARN
#   NONE <what>           no default encryption, SSE-S3 (AES256), or the AWS managed aws/s3 key:
#                         nothing to grant
#   UNKNOWN <why>         the answer could not be read (AccessDenied, ...) or the key not resolved
# REGION (the bucket's) is where the encryption is read and an alias or key id is looked up (not
# the CLI's default region); a key ARN carries its own.
sessions_bucket_kms_key() {
  local b="$1" reg="${2:-}" out err code alg kid meta arn mgr kreg
  err="$(private_tmp)"
  if ! out="$(aws s3api get-bucket-encryption --bucket "$b" ${reg:+--region "$reg"} --output json 2>"$err")"; then
    code="$(grep -oE '[A-Za-z]+(Error|Exception|Denied|NotFound|Configuration)[A-Za-z]*' "$err" | head -n1 || true)"
    if [[ "$code" == ServerSideEncryptionConfigurationNotFound* ]]; then echo "NONE no default encryption"
    else echo "UNKNOWN can't read default encryption of bucket $b with this login (${code:-error}; s3:GetEncryptionConfiguration)"; fi
    return 0
  fi
  [[ -n "${out//[[:space:]]/}" ]] || out='{}'
  # the first rule that encrypts with KMS, else the first rule's algorithm
  if ! alg="$(jq -r '[.ServerSideEncryptionConfiguration.Rules[]?.ApplyServerSideEncryptionByDefault // empty]
      | (map(select((.SSEAlgorithm // "") | startswith("aws:kms"))) + .) | first // {}
      | "\(.SSEAlgorithm // "") \(.KMSMasterKeyID // "")"' <<<"$out" 2>/dev/null)"; then
    echo "UNKNOWN the default encryption of bucket $b could not be parsed"; return 0
  fi
  kid="${alg#* }"; alg="${alg%% *}"
  case "$alg" in
    "") echo "NONE no default encryption"; return 0 ;;
    AES256) echo "NONE SSE-S3 (AES256)"; return 0 ;;
    aws:kms*) ;;
    *) echo "UNKNOWN bucket $b default encryption is $alg, which this check does not know"; return 0 ;;
  esac
  # SSE-KMS without a key id is the AWS managed key aws/s3: its key policy lets any principal
  # of the account use it through S3, so the eraser needs no kms:* grant
  if [[ -z "$kid" || "$kid" =~ (^|:)alias/aws/s3$ ]]; then echo "NONE SSE-KMS with the AWS managed key aws/s3"; return 0; fi
  kreg="$reg"; [[ "$kid" == arn:* ]] && kreg="$(cut -d: -f4 <<<"$kid")"
  if meta="$(aws kms describe-key --key-id "$kid" ${kreg:+--region "$kreg"} --query 'KeyMetadata.[Arn,KeyManager]' --output text 2>"$err")" \
     && read -r arn mgr <<<"$meta" && [[ "$arn" == arn:*:kms:*:key/* ]]; then
    if [[ "$mgr" == AWS ]]; then echo "NONE SSE-KMS with an AWS managed key ($kid)"
    elif [[ "$kid" == "$arn" ]]; then echo "CMK $arn key ARN"
    else echo "CMK $arn resolved from $kid"; fi
  elif [[ "$kid" == arn:*:kms:*:key/* ]]; then
    # the bucket names the key ARN: usable as is, only its manager is unconfirmed
    echo "CMK $kid key ARN (kms:DescribeKey not readable with this login)"
  else
    code="$(grep -oE '[A-Za-z]+(Error|Exception|Denied|NotFound)[A-Za-z]*' "$err" | head -n1 || true)"
    echo "UNKNOWN bucket $b encrypts with KMS key $kid, which could not be resolved to a key ARN (${code:-error}; kms:DescribeKey)"
  fi
}
