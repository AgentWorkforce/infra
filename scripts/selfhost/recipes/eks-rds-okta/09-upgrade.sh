#!/usr/bin/env bash
# 09  CHANGES THE INSTALL. Moves an existing install to a newer published
#     release in one command, through 03-install.sh's own upgrade path.
#
#   bash 09-upgrade.sh 2026.12.5                            # or: --to 2026.12.5
#   bash 09-upgrade.sh 2026.12.5 --enforce-capture-policy   # also refuse uploads that break the capture policy
#   bash 09-upgrade.sh 2026.12.5 --capture-policy report    # log violations only (the docs' first step)
#   bash 09-upgrade.sh 2026.12.5 --no-edge                  # 07 without the public ALB checks
#
# In order, and nothing changes before step 5 (except step 4b's OpenSearch role
# repair, only with UPGRADE_REPAIR_ROLES=yes and only after both questions):
#   1 reads the release as Helm has it (refuses a release mid-operation)
#   2 checks the target is a published release: its release-manifest.json
#     (the file configure-rds.sh reads), its chart in the OCI registry; refuses
#     an unknown version and any downgrade (release or chart)
#   3 renders the target chart with VALUES (+ the capture-policy keys) at the
#     cluster's Kubernetes version: a values problem stops here; then checks
#     the OpenSearch roles with 02-opensearch-roles.sh --check (when FGAC is on
#     or its state can't be read): a role missing a permission the chart's
#     pre-upgrade search preflight needs stops here, before Helm (the check
#     changes nothing in OpenSearch; it runs a short-lived relay pod). With
#     UPGRADE_REPAIR_ROLES=yes a role or mapping that is only missing something
#     (no unreadable read, no sign-in failure) does not stop here: it is
#     repaired in step 4b, after both questions are answered
#   4 shows current -> target (Helm revision, chart, image digests) and asks two
#     questions: an RDS snapshot exists (migrations are forward-only; this script
#     asks and records nothing about it, as 08 does), and go ahead
#   4b (UPGRADE_REPAIR_ROLES=yes, roles missing something) runs
#     02-opensearch-roles.sh --no-eraser: it ADDS the missing permissions and
#     mappings (keeps every other grant; refuses a filtered or reserved role) and
#     reads them back. The first change; a stop here leaves Helm, env.sh and
#     VALUES untouched
#   5 records the Helm revision, chart and image digests plus copies of env.sh
#     and VALUES under $STATE_DIR/upgrades/ (private, as 08), then writes
#     RELEASE_VERSION and CHART_VERSION into env.sh and, if asked, the two
#     capturePolicyUploads keys into VALUES
#   6 runs 03-install.sh (Secrets backup, logins, Secrets, helm upgrade,
#     migrations), then 07-verify.sh, and prints PASS/FAIL and how to roll back
#
# env.sh is edited (not overridden for one run) on purpose: every later
# 03/06/07/08 run reads it, and a 03 rerun with the old RELEASE_VERSION would
# put the old chart back. If 03 stops before Helm changed anything, env.sh and
# VALUES are put back as they were. The vendored installer stays the one in
# vendor/SHA256SUMS: it installs whatever RELEASE_VERSION says (chart and image
# pins come from that release).
#
# Knobs: UPGRADE_CONFIRM=yes answers both questions (non-interactive runs);
# RDS_ADMIN_SECRET_ARN is passed to 03 (no password prompt); OS_AUTH /
# OS_ADMIN_PASSWORD_CMD are passed to 02 --check (as for 02 itself);
# UPGRADE_SKIP_ROLES_CHECK=yes skips the roles check when your OpenSearch admin
# manages the roles and has checked them for this release; UPGRADE_REPAIR_ROLES=yes
# repairs roles that are only missing something, after the questions (step 4b;
# update.sh sets it); UPGRADE_NO_HOSTED_RULE=yes
# accepts a relaygate policy with no rule for hosted MCP clients (they are then
# refused: relay-control 0.5.36+ enrols them at relaygate as kind hosted);
# UPGRADE_HOSTED_RULE_CHECKED=yes when relaygate's policy is not in the render
# (pulled from Control or an existing ConfigMap) and you have checked it.
#
# Rollback: when the new revision failed in a pre-upgrade hook, nothing was
# applied, so 09 says not to roll back (fix and rerun): a rollback then only
# trips over the old revision's completed migrate Job ("cannot patch immutable
# completed Job"). Otherwise the printed steps are a plain helm rollback; only if
# that stops on the migrate Job do they delete it, and that re-runs the OLD
# migrator against the newer schema (forward-only migrations), so it is last.
source "$(dirname "$0")/lib.sh"
REPAIR_ROLES=0
usage() { awk 'NR > 1 && /^source / { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//'; }

TO=""; CAP=""; EDGE=()
while (( $# )); do
  case "$1" in
    --to) [[ $# -ge 2 ]] || die "--to needs a version (e.g. --to 2026.12.5)"; [[ -z "$TO" ]] || die "one target version"; TO="$2"; shift ;;
    --to=*) [[ -z "$TO" ]] || die "one target version"; TO="${1#--to=}" ;;
    --enforce-capture-policy) [[ -z "$CAP" || "$CAP" == enforce ]] || die "choose one capture-policy mode"; CAP=enforce ;;
    --capture-policy) [[ $# -ge 2 ]] || die "--capture-policy needs report or enforce"; [[ -z "$CAP" || "$CAP" == "$2" ]] || die "choose one capture-policy mode"; CAP="$2"; shift ;;
    --no-edge) EDGE=(--no-edge) ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option $1 (bash 09-upgrade.sh --help)" ;;
    *) [[ -z "$TO" ]] || die "one target version"; TO="$1" ;;
  esac
  shift
done
[[ -n "$TO" ]] || { usage; die "say which release: bash 09-upgrade.sh <version>, e.g. 2026.12.5"; }
[[ "$TO" =~ ^[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,3}$ ]] || die "$TO is not a release version (like 2026.12.5)"
[[ -z "$CAP" || "$CAP" == report || "$CAP" == enforce ]] || die "--capture-policy is report or enforce, not $CAP"

verify_vendor
need kubectl helm jq python3 curl aws
for v in KUBE_CONTEXT VALUES RELEASE_VERSION HELM_CHART; do placeholder "${!v:-}" && die "set $v in env.sh"; done
[[ -f "$VALUES" ]] || die "VALUES $VALUES not found"
[[ "$HELM_CHART" == oci://* ]] || die "09 upgrades from the published OCI chart; set HELM_CHART='oci://ghcr.io/agentworkforce/charts/agent-relay' in env.sh"
ENVF="$KIT/env.sh"
state_dir_private
mkdir -p "$EVID"

# 0 when $1 < $2 (dotted numbers: release 2026.12.5, chart 0.7.115).
ver_lt() {
  local IFS=. i a b; local -a x y
  read -r -a x <<<"$1"; read -r -a y <<<"$2"
  for i in 0 1 2; do
    a="${x[$i]:-0}"; b="${y[$i]:-0}"
    (( 10#$a < 10#$b )) && return 0
    (( 10#$a > 10#$b )) && return 1
  done
  return 1
}
# Last resort only, when helm rollback stops on "cannot patch immutable completed
# Job ...-relay-control-migrate-...": deleting it lets Helm recreate the old
# revision's Job, which runs the OLDER migrator against the newer schema.
# Only this release's migration Jobs (chart labels), only completed ones (status.succeeded=1),
# only relay-control's; a while-read loop (no GNU xargs -r) does nothing on empty input.
# The release as Helm has it: the latest revision (any status) and the last
# deployed one (the rollback target). helm history, not list -a (Helm 4 dropped -a).
LREV=""; LSTATUS=""; LCHART=""; DREV=""; DCHART=""; LDESC=""
read_release() { # quiet: return 1 instead of dying
  local l err; err="$(private_tmp)"
  if ! l="$(helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" history "$RELEASE" --max 100000 -o json 2>"$err")"; then
    [[ -n "${1:-}" ]] && return 1
    grep -qi 'not found' "$err" && die "no Helm release $RELEASE in $NAMESPACE: 09 upgrades an existing install (a first install is 03-install.sh / go.sh)"
    die "helm can't read release $RELEASE in $NAMESPACE ($(head -c 200 "$err"))"
  fi
  local row
  row="$(jq -r 'if (type == "array" and length > 0) then
      (sort_by(.revision)) as $h | ($h[-1]) as $l | ([$h[] | select(.status == "deployed")] | last) as $d
      | "\($l.revision) \($l.status) \($l.chart | sub("^.*-"; "")) \($d.revision // "") \(($d.chart // "") | sub("^.*-"; ""))"
    else "" end' <<<"$l" 2>/dev/null)" || row=""
  if [[ -z "$row" ]]; then [[ -n "${1:-}" ]] && return 1; die "no Helm release $RELEASE in $NAMESPACE (empty history)"; fi
  read -r LREV LSTATUS LCHART DREV DCHART <<<"$row"
  # the latest revision's description: "... pre-upgrade hooks failed: ..." means Helm applied nothing
  LDESC="$(jq -r 'sort_by(.revision) | .[-1].description // ""' <<<"$l" 2>/dev/null || true)"
}

# --- 1 What runs now (read-only) ------------------------------------------
log "Current install (read-only)"
read_release
case "$LSTATUS" in
  deployed) ;;
  failed) warn "the latest revision $LREV is failed (an earlier upgrade stopped); the last deployed one is ${DREV:-none}" ;;
  *) die "release $RELEASE is $LSTATUS (revision $LREV): another Helm operation is in progress or stuck. Look with helm history, finish or roll it back, then rerun; nothing changed" ;;
esac
[[ -n "$DREV" ]] || die "release $RELEASE has no deployed revision (latest $LREV is $LSTATUS): finish the install with 03-install.sh first; nothing changed"
FROM="$RELEASE_VERSION"
info "Helm      : revision $DREV deployed, chart $DCHART$([[ "$LREV" != "$DREV" ]] && echo " (latest revision $LREV: $LSTATUS, chart $LCHART)")"
info "env.sh    : RELEASE_VERSION $FROM, CHART_VERSION ${CHART_VERSION:-unset}"
[[ -z "${CHART_VERSION:-}" || "$CHART_VERSION" == "$DCHART" ]] \
  || warn "env.sh says chart ${CHART_VERSION} but Helm runs $DCHART: the downgrade check uses both"

# --- 2 The target is a published release, and newer ------------------------
log "Target release $TO"
MANIFEST_URL="https://github.com/AgentWorkforce/infra/releases/download/agent-relay-$TO/release-manifest.json"
MAN="$(private_tmp)"
curl -fsSL --max-time 60 "$MANIFEST_URL" -o "$MAN" 2>/dev/null \
  || die "$TO is not a published Agent Relay release (no $MANIFEST_URL). Releases: https://github.com/AgentWorkforce/infra/releases; nothing changed"
TCHART="$(jq -r 'select(.version == $v) | .chart.version // empty' --arg v "$TO" "$MAN" 2>/dev/null || true)"
[[ "$TCHART" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "the release manifest of $TO names no chart version (or another release); nothing changed"
err="$(private_tmp)"
have="$(helm show chart "$HELM_CHART" --version "$TCHART" 2>"$err" | sed -nE 's/^version: *//p' | head -n1)" || true
[[ "$have" == "$TCHART" ]] || die "chart $TCHART of release $TO is not in $HELM_CHART ($(head -c 200 "$err")); nothing changed"
ok "release $TO is published: chart $TCHART is in the registry"
if ver_lt "$TCHART" "$DCHART" || { [[ -n "${CHART_VERSION:-}" ]] && ver_lt "$TCHART" "$CHART_VERSION"; }; then
  die "chart $TCHART (release $TO) is older than the installed chart $DCHART: 09 never downgrades (database migrations are forward-only). To go back, see the rollback steps the upgrade printed; nothing changed"
fi
if [[ "$FROM" =~ ^[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,3}$ ]] && ver_lt "$TO" "$FROM"; then
  die "release $TO is older than RELEASE_VERSION $FROM in env.sh: 09 never downgrades; nothing changed"
fi
SAME=0; [[ "$TO" == "$FROM" && "$TCHART" == "$DCHART" ]] && SAME=1
(( SAME )) && info "already on $TO (chart $TCHART): this reruns 03 at the same release (a repair)$([[ -n "$CAP" ]] && echo ", with capturePolicyUploads: $CAP")"

# --- 3 Render the target chart with VALUES (no cluster change) ------------
log "Render check: chart $TCHART with VALUES$([[ -n "$CAP" ]] && echo " + capturePolicyUploads: $CAP") (changes nothing)"
NEWVALUES="$(private_tmp)"; cp "$VALUES" "$NEWVALUES"
CAP_KEYS=""
if [[ -n "$CAP" ]]; then
  CAP_KEYS="[[[\"sessions-pipeline\",\"ingestEdge\",\"capturePolicyUploads\"],\"$CAP\",false],[[\"relay-control\",\"capturePolicyUploads\"],\"$CAP\",false]]"
  VALUES="$NEWVALUES" set_values "$CAP_KEYS" || die "could not add the capture-policy keys to a copy of VALUES; nothing changed"
fi
collect_caps || die "can't read the cluster's Kubernetes version and API versions (kubectl version, kubectl api-versions): the render check would not see what helm upgrade sees; nothing changed"
OLD_CV="${CHART_VERSION:-}"; CHART_VERSION="$TCHART"; CHART_DIR=""
REAL_VALUES="$VALUES"; VALUES="$NEWVALUES"
helm_args
VALUES="$REAL_VALUES"; CHART_VERSION="$OLD_CV"
RENDER="$(private_tmp)"
if ! helm --kube-context "$KUBE_CONTEXT" template "$RELEASE" "$CHART_DIR" -n "$NAMESPACE" --is-upgrade "${HELM_ARGS[@]}" ${CAPS[@]+"${CAPS[@]}"} > "$RENDER" 2>"$err"; then
  sed 's/^/    /' "$err" | head -n 20 | redact
  die "chart $TCHART does not render with VALUES (above): fix VALUES, then rerun; nothing changed"
fi
ok "chart $TCHART renders with VALUES"
# relay-control's migration Job name label, as rendered (relay-control.name
# follows nameOverride; helm.sh/chart keeps the chart name), for the printed
# last-resort Job delete. Falls back to the default name.
RC_MIG_NAME="$(python3 - "$RENDER" <<'PYN'
import re, sys
for d in re.split(r"(?m)^---\s*$", open(sys.argv[1]).read()):
    if not re.search(r"(?m)^kind:\s*Job\s*$", d):
        continue
    if not re.search(r"(?m)^\s+helm\.sh/chart:\s*\W?relay-control-", d):
        continue
    if not re.search(r"(?m)^\s+app\.kubernetes\.io/component:\s*\W?migration\W?\s*$", d):
        continue
    m = re.search(r"(?m)^\s+app\.kubernetes\.io/name:\s*\W?([a-z0-9][a-z0-9.-]*)\W?\s*$", d)
    if m:
        print(m.group(1)); break
PYN
)" || RC_MIG_NAME=""
[[ "$RC_MIG_NAME" =~ ^[a-z0-9][a-z0-9.-]*$ ]] || RC_MIG_NAME=relay-control
MIGRATE_JOB_DELETE="kubectl --context $KUBE_CONTEXT -n $NAMESPACE get jobs -l app.kubernetes.io/instance=$RELEASE,app.kubernetes.io/component=migration,app.kubernetes.io/name=$RC_MIG_NAME -o jsonpath='{range .items[?(@.status.succeeded==1)]}{.metadata.name}{\"\\n\"}{end}' | while read -r j; do kubectl --context $KUBE_CONTEXT -n $NAMESPACE delete job \"\$j\"; done"
# Operator session erase (08) settings the cluster runs must survive: an upgrade
# from a VALUES that lacks the fence would take it off and can bring erased
# sessions back. Every "workload VAR=value" the deployed manifest carries must
# be in the render too (same workload, same value).
erase_settings() { # manifest file -> sorted "Kind/name VAR=value" lines
  python3 - "$1" <<'PY'
import re, sys
names = ("SESSION_ERASE_FENCE_ENFORCED", "SESSION_ERASE_BYTES_ENABLED", "SESSION_ERASE_API_ENABLED", "SESSION_ERASE_OWNER_API_ENABLED", "SESSION_ERASE_API_URL")
out = set()
for doc in re.split(r"(?m)^---\s*$", open(sys.argv[1]).read()):
    k = re.search(r"(?m)^kind:\s*(\S+)", doc); n = re.search(r"(?m)^metadata:[ \t]*\n(?:  .*\n|\s*\n)*?  name:\s*[\"']?([^\"'\s]+)", doc)
    w = (k.group(1) if k else "?") + "/" + (n.group(1) if n else "?")
    for v in names:
        key = r"name:\s*[\"']?" + v + r"[\"']?"
        for m in re.finditer(key + r"\s*,\s*value:\s*(\"[^\"]*\"|'[^']*'|[^\s,}]+)", doc):     # - { name: V, value: x }
            out.add(f"{w} {v}={m.group(1).strip(chr(34) + chr(39))}")
        for m in re.finditer(key + r"[ \t]*\n\s*value:\s*(\"[^\"]*\"|'[^']*'|\S+)", doc):     # - name: V / value: x
            out.add(f"{w} {v}={m.group(1).strip(chr(34) + chr(39))}")
        if re.search(key + r"[ \t]*\n\s*valueFrom:", doc) or re.search(key + r"\s*,\s*valueFrom:", doc):
            out.add(f"{w} {v}=<valueFrom>")
print("\n".join(sorted(out)))
PY
}
LIVE="$(private_tmp)"
helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" get manifest "$RELEASE" > "$LIVE" 2>"$err" \
  || die "can't read the deployed manifest (helm get manifest: $(head -c 200 "$err")) to check the session-erase settings; nothing changed"
LIVE_ERASE="$(private_tmp)"; NEW_ERASE="$(private_tmp)"
if ! { erase_settings "$LIVE" > "$LIVE_ERASE" && erase_settings "$RENDER" > "$NEW_ERASE"; }; then
  die "could not compare the session-erase settings of the deployed manifest and the render; nothing changed"
fi
LOST="$(comm -23 "$LIVE_ERASE" "$NEW_ERASE" | grep . || true)"
if [[ -n "$LOST" ]]; then
  while IFS= read -r l; do info "  runs now, not in the render: $l"; done <<<"$LOST"
  # 08 never writes ownerEnabled=true (it is turned on by hand), so 08 cannot repair it.
  if grep -q " SESSION_ERASE_OWNER_API_ENABLED=" <<<"$LOST"; then
    die "chart $TCHART with VALUES would turn off member own-session erase, which the cluster runs (SESSION_ERASE_OWNER_API_ENABLED above). 08 does not write this key: set sessions-pipeline.operatorSessionErase.api.ownerEnabled: true in VALUES by hand (it needs api.enabled: true; if other erase settings are listed above, first run  bash 08-session-erase.sh --check  and the stage it names), then rerun 09. To turn it off instead, run  bash 08-session-erase.sh --stage api-off  (there is no owner-only off); nothing changed"
  fi
  die "chart $TCHART with VALUES would change or drop session-erase settings the cluster runs (above; erased sessions could come back). VALUES lacks what 08 turned on: run  bash 08-session-erase.sh --check, rerun the stage it names (it writes its keys into VALUES), then rerun 09; nothing changed"
fi
[[ -s "$LIVE_ERASE" ]] && ok "session-erase settings the cluster runs are all in the render ($(wc -l < "$LIVE_ERASE" | tr -d ' '))"
if [[ -n "$CAP" ]]; then
  for var in RELAYHISTORY_SELFHOST_CAPTURE_POLICY_UPLOADS SELFHOST_CAPTURE_POLICY_UPLOADS; do
    grep -qE "name: $var, value: \"?$CAP\"?" "$RENDER" \
      || die "the render has no $var=$CAP: chart $TCHART predates capturePolicyUploads (2026.12.5, chart 0.7.115, and later have it) or sessions-pipeline.ingestEdge is off; nothing changed"
  done
  ok "the render sets RELAYHISTORY_SELFHOST_CAPTURE_POLICY_UPLOADS and SELFHOST_CAPTURE_POLICY_UPLOADS to $CAP"
fi

# --- 3a relaygate hosted rule (render only) ----------------------------------
# relay-control 0.5.36+ (migration 0079) enrols every hosted MCP participant
# (ChatGPT, Grok Bot, Muse, Cursor cloud, plain MCP) at relaygate as kind
# "hosted". relaygate fails closed: with no controlPrincipals rule whose kinds
# include "hosted", join_relay gets 403 relaygate_denied (no_hosted_rule), and a
# catch-all orgIds rule never matches a hosted credential.
# relaygate is found by its chart name label or container name, not by its
# resource name (relaygate.fullnameOverride can rename it).
HOSTED="$(python3 - "$RENDER" <<'PYH'
import json, re, sys
docs = re.split(r"(?m)^---\s*$", open(sys.argv[1]).read())
found = None
for d in docs:
    if not re.search(r"(?m)^kind:\s*ConfigMap\s*$", d) or not re.search(r"(?m)^\s+name:\s*\S+-policy\s*$", d):
        continue
    m = re.search(r"(?m)^(\s*)policy\.json:\s*\|\s*\n((?:\1\s+.*\n?|\s*\n)*)", d)
    if not m:
        continue
    try:
        pol = json.loads(m.group(2))
    except ValueError:
        print("unreadable"); sys.exit()
    rules = pol.get("controlPrincipals") or []
    found = any("hosted" in ((r.get("match") or {}).get("kinds") or []) for r in rules)
if found is None:
    gate = any(re.search(r"(?m)^kind:\s*Deployment\s*$", d) and (
        re.search(r"(?m)^\s+app\.kubernetes\.io/name:\s*\W?relaygate\W?\s*$", d)
        or re.search(r"(?m)^\s+-\s+name:\s*\W?relaygate\W?\s*$", d)) for d in docs)
    print("external" if gate else "none")
else:
    print("yes" if found else "no")
PYH
)" || HOSTED="unreadable"
case "$HOSTED" in
  none) ;;   # no relaygate in the render
  external)
    if [[ "${UPGRADE_HOSTED_RULE_CHECKED:-}" == yes || "${UPGRADE_NO_HOSTED_RULE:-}" == yes ]]; then
      warn "relaygate runs but its policy is not in the render (pulled from Control or an existing ConfigMap): not checked here (UPGRADE_HOSTED_RULE_CHECKED / UPGRADE_NO_HOSTED_RULE=yes)"
    else
      die "relaygate runs but its policy is not in the render (pulled from Control or an existing ConfigMap), so 09 can't check for a controlPrincipals rule whose kinds include hosted (relay-control 0.5.36+ refuses hosted MCP clients without one; see docs/self-hosted-relaygate.md, \"Hosted MCP participants\"). Check that policy, then rerun with UPGRADE_HOSTED_RULE_CHECKED=yes (or UPGRADE_NO_HOSTED_RULE=yes if you allow no hosted clients); nothing changed"
    fi ;;
  yes) ok "relaygate policy has a controlPrincipals rule for kind hosted (hosted MCP clients can join)" ;;
  no)
    if [[ "${UPGRADE_NO_HOSTED_RULE:-}" == yes ]]; then
      warn "relaygate policy has no rule for kind hosted (UPGRADE_NO_HOSTED_RULE=yes): with relay-control 0.5.36+ every hosted MCP client (ChatGPT, Grok Bot, Muse, Cursor cloud, plain MCP) gets 403 relaygate_denied"
    else
      die "the relaygate policy in VALUES has no controlPrincipals rule whose kinds include hosted. relay-control 0.5.36+ enrols hosted MCP clients (ChatGPT, Grok Bot, Muse, Cursor cloud, plain MCP) at relaygate as kind hosted, and relaygate refuses them (403 relaygate_denied, no_hosted_rule) without one; a catch-all orgIds rule does not match them. Add, under relaygate.policy.controlPrincipals and before the catch-all: { match: { kinds: [hosted], orgIds: [\"<org id>\"], clients: [<only the clients you allow: chatgpt, grok-bot, muse, cursor-cloud, mcp>] }, gid: <group> }. See docs/self-hosted-relaygate.md, \"Hosted MCP participants\" (agent-relay 0.7.125 / relay-control 0.5.43 and later). If you allow no hosted clients, rerun with UPGRADE_NO_HOSTED_RULE=yes; nothing changed"
    fi ;;
  *) warn "could not read the relaygate policy in the render: check that relaygate.policy.controlPrincipals has a rule for kind hosted (relay-control 0.5.36+ needs it for hosted MCP clients)" ;;
esac

# --- 3b OpenSearch roles (changes nothing in OpenSearch) --------------------
# The chart's pre-upgrade search preflight refuses an indexer role that lacks a
# permission (e.g. indices:data/read/mget, #572) and 03 does not touch the roles,
# so a drifted role would fail the upgrade inside Helm. Check it here instead.
log "OpenSearch roles: 02-opensearch-roles.sh --check (changes nothing in OpenSearch)"
if [[ "${UPGRADE_SKIP_ROLES_CHECK:-}" == yes ]]; then
  warn "skipped (UPGRADE_SKIP_ROLES_CHECK=yes): the OpenSearch admin vouches for relayhistory_indexer/relayhistory_reader and their mappings"
elif placeholder "${OPENSEARCH_DOMAIN:-}" && [[ -z "${OPENSEARCH_ENDPOINT:-}" ]]; then
  die "OPENSEARCH_DOMAIN (or OPENSEARCH_ENDPOINT) is not set in env.sh, so the OpenSearch roles can't be checked: set it, or rerun with UPGRADE_SKIP_ROLES_CHECK=yes if your OpenSearch admin has checked the roles; nothing changed"
else
  FGAC="unknown"
  if ! placeholder "${OPENSEARCH_DOMAIN:-}"; then
    FGAC="$(aws opensearch describe-domain --region "$AWS_REGION" --domain-name "$OPENSEARCH_DOMAIN" \
      --query 'DomainStatus.AdvancedSecurityOptions.Enabled' --output text 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
    [[ "$FGAC" == true || "$FGAC" == false ]] || FGAC="unknown"
  fi
  if [[ "$FGAC" == false ]]; then
    ok "fine-grained access control is off on $OPENSEARCH_DOMAIN: no OpenSearch roles to check (IAM only)"
  else
    [[ "$FGAC" == unknown ]] && info "can't read the domain's fine-grained access control state with this login: checking the roles anyway"
    # Shown as it runs (02's password prompt, on stderr, stays on the terminal) and kept to
    # tell drift (FAIL lines and RESULT: FAIL, nothing UNREADABLE) from a check that could not run.
    ROLES_OUT="$(private_tmp)"
    set +e; OPENSEARCH_DOMAIN="${OPENSEARCH_DOMAIN:-}" bash "$KIT/02-opensearch-roles.sh" --no-eraser --check | tee "$ROLES_OUT"; rc2="${PIPESTATUS[0]}"; set -e
    if (( rc2 == 1 )) && [[ "${UPGRADE_REPAIR_ROLES:-}" == yes ]] && grep -q 'RESULT: FAIL' "$ROLES_OUT" \
       && grep -qE '^ *FAIL +(role|mapping) relayhistory_(indexer|reader) ' "$ROLES_OUT" && ! grep -qE 'UNREADABLE|NOREPAIR' "$ROLES_OUT"; then
      REPAIR_ROLES=1
      warn "the OpenSearch roles are missing something for $TO (FAIL above): 02 adds it after the questions, before anything else changes (UPGRADE_REPAIR_ROLES=yes)"
    else
    (( rc2 == 0 )) || die "the OpenSearch roles are not right (02 --check above, exit $rc2): chart $TCHART's pre-upgrade search preflight would fail inside Helm. With the OpenSearch admin, run  bash 02-opensearch-roles.sh  (applies and verifies), then rerun 09; if 02 could not sign in, see its OS_AUTH notes. If your OpenSearch admin manages the roles and has checked them, rerun with UPGRADE_SKIP_ROLES_CHECK=yes; nothing changed"
    ok "OpenSearch roles and mappings are right (02 --check)"
    fi
  fi
fi

# --- 4 Show and confirm ----------------------------------------------------
log "Current -> target"
info "release   : $FROM -> $TO"
info "chart     : $DCHART (Helm revision $DREV) -> $TCHART (a new revision)"
info "images now (running pods):"
RUNNING="$(private_tmp)"
if k get pods -l "app.kubernetes.io/instance=$RELEASE" -o jsonpath='{range .items[*]}{range .status.containerStatuses[*]}{.imageID}{"\n"}{end}{end}' > "$RUNNING" 2>/dev/null; then
  sed -E 's#^[a-z-]+://##' "$RUNNING" | grep . | sort -u | sed 's/^/      /' || true
else warn "could not read the running pods' image IDs"; fi
info "images in $TO (release manifest):"
jq -r '.images[]? | "      \(.name) \(.ref)"' "$MAN"
[[ -n "$CAP" ]] && info "VALUES    : + sessions-pipeline.ingestEdge.capturePolicyUploads: $CAP, relay-control.capturePolicyUploads: $CAP"
(( REPAIR_ROLES )) && info "first     : 02-opensearch-roles.sh --no-eraser (adds the missing OpenSearch role permissions/mappings; keeps other grants)"
info "then      : 03-install.sh (backup, logins, Secrets, helm upgrade, migrations), 07-verify.sh ${EDGE[*]:-}"

confirm() { # question
  [[ "${UPGRADE_CONFIRM:-}" == yes ]] && { info "confirmed by UPGRADE_CONFIRM=yes: $1"; return 0; }
  [[ -t 0 ]] || die "not a terminal: confirm with UPGRADE_CONFIRM=yes ($1)"
  local a; read -r -p "    $1 Type yes: " a; [[ "$a" == yes ]] || die "not confirmed; nothing changed"
}
confirm "The RDS instance has a fresh manual snapshot (its identifier written down; this script does not record it)? Migrations are forward-only: going back to $FROM after them means restoring it."
confirm "Upgrade $RELEASE in $NAMESPACE ($KUBE_CONTEXT) from $FROM to $TO now?"

# --- 4b OpenSearch roles repair (UPGRADE_REPAIR_ROLES=yes, drift only) ------
if (( REPAIR_ROLES )); then
  log "OpenSearch roles: 02-opensearch-roles.sh --no-eraser (adds what $TO needs; keeps every other grant)"
  set +e; OPENSEARCH_DOMAIN="${OPENSEARCH_DOMAIN:-}" bash "$KIT/02-opensearch-roles.sh" --no-eraser; rc2=$?; set -e
  (( rc2 == 0 )) || die "02-opensearch-roles.sh exited $rc2 (above): the OpenSearch roles are not right for $TO, so the upgrade did not start (Helm, env.sh and VALUES unchanged). If this login is not the OpenSearch FGAC admin, rerun with OS_AUTH=basic (internal master user); or the OpenSearch admin adds what 02 --check lists, e.g. in Dashboards > Dev Tools: PATCH _plugins/_security/api/roles/relayhistory_indexer [{\"op\":\"add\",\"path\":\"/index_permissions/0/allowed_actions/-\",\"value\":\"indices:admin/analyze\"}]. Then rerun"
  ok "OpenSearch roles and mappings updated and read back (02)"
fi

# --- 5 Record, then write env.sh and VALUES --------------------------------
REC="$STATE_DIR/upgrades/$RUN_TS-$TO-$$"
mkdir -p "$REC"; chmod 700 "$STATE_DIR/upgrades" "$REC"
record_release_state "$REC/before.txt" "$DREV" "$DCHART" "deployed"
INSTALL_ID="# install context $KUBE_CONTEXT namespace $NAMESPACE"
{ echo "$INSTALL_ID"; echo "# upgrade $FROM -> $TO (chart $TCHART), latest revision before: $LREV $LSTATUS"; } >> "$REC/before.txt"
cp "$REC/before.txt" "$EVID/before.txt"
ENV_BAK="$REC/env.sh.before"; VALUES_BAK="$REC/values.yaml.before"
if ! { cp "$ENVF" "$ENV_BAK" && cmp -s "$ENVF" "$ENV_BAK"; }; then die "could not back up env.sh; nothing changed"; fi
if ! { cp "$VALUES" "$VALUES_BAK" && cmp -s "$VALUES" "$VALUES_BAK"; }; then die "could not back up VALUES; nothing changed"; fi
chmod 600 "$ENV_BAK" "$VALUES_BAK"
info "recorded $RECORDED, env.sh and VALUES: $REC"
# The rollback copies are the first ones taken while revision $DREV was the
# deployed one: a retry after a failed revision already has $TO in env.sh, and
# restoring that copy after a helm rollback would reinstall $TO on the next 03.
RB_ENV="$ENV_BAK"; RB_VALUES="$VALUES_BAK"
for d in "$STATE_DIR"/upgrades/*/; do
  [[ -f "$d/before.txt" && -f "$d/env.sh.before" && -f "$d/values.yaml.before" ]] || continue
  # same install (another cluster or namespace may share STATE_DIR) at the same deployed revision
  if [[ "$(head -n1 "$d/before.txt")" == "release $RELEASE revision $DREV chart $DCHART status deployed" ]] \
     && grep -qxF "$INSTALL_ID" "$d/before.txt"; then
    RB_ENV="${d%/}/env.sh.before"; RB_VALUES="${d%/}/values.yaml.before"; break
  fi
done
# shellcheck disable=SC2016  # expanded by the child bash that sources the copy
RB_RV="$(env -u RELEASE_VERSION bash -c '. "$1" >/dev/null 2>&1; printf "%s" "${RELEASE_VERSION:-}"' _ "$RB_ENV")"
[[ "$RB_ENV" == "$ENV_BAK" ]] || info "rollback copies (from the first attempt at revision $DREV, RELEASE_VERSION ${RB_RV:-?}): ${RB_ENV%/*}"

restore_files() { # 0 only when both files are back, byte for byte
  if cp "$ENV_BAK" "$ENVF" && cp "$VALUES_BAK" "$VALUES" && cmp -s "$ENV_BAK" "$ENVF" && cmp -s "$VALUES_BAK" "$VALUES"; then
    info "env.sh and VALUES restored from $REC"; return 0
  fi
  warn "COULD NOT RESTORE env.sh and VALUES: do it by hand: cp '$ENV_BAK' '$ENVF'; cp '$VALUES_BAK' '$VALUES'"; return 1
}

# RELEASE_VERSION (required) and CHART_VERSION / HELM_CHART_VERSION (if set),
# each assigned exactly once; quotes and comments kept.
if ! out="$(python3 - "$ENVF" "$TO" "$TCHART" <<'PY' 2>&1
import re, sys
path, rv, cv = sys.argv[1:4]
lines = open(path).read().split("\n")
def edit(var, val, required):
    pat = re.compile(r"(^|[\s;])" + var + r"=('[^']*'|\"[^\"]*\"|[^\s;#'\"]*)")
    hits = []
    for i, l in enumerate(lines):
        if l.lstrip().startswith("#"):
            continue
        code = re.split(r"\s#", l, maxsplit=1)[0]
        hits += [(i, m) for m in pat.finditer(code)]
    if len(hits) > 1:
        sys.exit(f"{var} is set {len(hits)} times in env.sh; keep one assignment, then rerun")
    if not hits:
        if required:
            sys.exit(f"{var} is not set in env.sh")
        return False
    i, m = hits[0]
    old = m.group(2); q = old[0] if old[:1] in ("'", '"') else ""
    l = lines[i][:m.start(2)] + q + val + q + lines[i][m.end(2):]
    lines[i] = re.sub(r"(chart of release )\S+", lambda mm: mm.group(1) + rv, l)
    return True
edit("RELEASE_VERSION", rv, True)
had = [edit("CHART_VERSION", cv, False), edit("HELM_CHART_VERSION", cv, False)]
if not any(had):
    # 06 and 08 pull the chart at CHART_VERSION: pin it next to RELEASE_VERSION
    i = next(i for i, l in enumerate(lines) if re.search(r"(^|[\s;])RELEASE_VERSION=", re.split(r"\s#", l, maxsplit=1)[0]) and not l.lstrip().startswith("#"))
    lines.insert(i + 1, f"export CHART_VERSION='{cv}'   # chart of release {rv} (added by 09-upgrade.sh)")
open(path, "w").write("\n".join(lines))
PY
)"; then
  restore_files || true; die "env.sh not edited: $out (Helm not changed)"
fi
# shellcheck disable=SC2016  # expanded by the child bash that sources env.sh
got="$(env -u RELEASE_VERSION -u CHART_VERSION -u HELM_CHART_VERSION bash -c '. "$1" >/dev/null 2>&1; printf "%s %s" "${RELEASE_VERSION:-}" "${HELM_CHART_VERSION:-${CHART_VERSION:-}}"' _ "$ENVF")"
[[ "$got" == "$TO $TCHART" ]] || { restore_files || true; die "env.sh reads back as '$got', not '$TO $TCHART'; Helm not changed (restore result above)"; }
ok "env.sh: RELEASE_VERSION=$TO, chart $TCHART (before: $ENV_BAK)"
if [[ -n "$CAP" ]]; then
  set_values "$CAP_KEYS" || { restore_files || true; die "could not write the capture-policy keys into VALUES; Helm not changed (restore result above)"; }
  cmp -s "$VALUES" "$NEWVALUES" || { restore_files || true; die "VALUES differs from the copy that was render-checked; Helm not changed (restore result above)"; }
  ok "VALUES: capturePolicyUploads: $CAP for the ingest edge and Control (before: $VALUES_BAK)"
fi

# --- 6 Upgrade (03) and verify (07) -----------------------------------------
# Interrupted (Ctrl-C, a killed terminal) from here until the result is read:
# put env.sh and VALUES back if Helm still has the same latest revision.
LREV_BEFORE_03="$LREV"; DREV_BEFORE_03="$DREV"; STAGE=written
exec 3>&2
# shellcheck disable=SC2329  # run by the exit trap (on_exit)
upgrade_interrupted() {
  [[ "${STAGE:-}" == written ]] || return 0
  STAGE=settled
  {
    if read_release quiet && [[ "$LREV" == "$LREV_BEFORE_03" ]]; then
      warn "interrupted before Helm changed anything (latest revision still $LREV)"; restore_files || true
    else
      warn "interrupted: Helm may have changed; env.sh and VALUES stay as written for a rerun of bash 09-upgrade.sh $TO."
      warn "To go back instead: helm --kube-context $KUBE_CONTEXT -n $NAMESPACE rollback $RELEASE $DREV_BEFORE_03; cp '$RB_ENV' '$ENVF'; cp '$RB_VALUES' '$VALUES'"
      # only true when this attempt started from the deployed revision: an earlier
      # failed revision may already have changed workloads
      if [[ "$LREV_BEFORE_03" == "$DREV_BEFORE_03" ]]; then
        warn "(if the new revision failed in a pre-upgrade hook, Helm applied nothing: do not roll back, fix and rerun 09)"
      fi
    fi
  } >&3 2>&3
}
on_exit upgrade_interrupted
# 03 reads env.sh again; nothing from this shell overrides it.
log "Running 03-install.sh for $TO"
set +e
env -u RELEASE_VERSION -u CHART_VERSION -u HELM_CHART_VERSION bash "$KIT/03-install.sh"
rc3=$?
set -e
BEFORE_REV="$DREV"; BEFORE_CHART="$DCHART"; BEFORE_LATEST="$LREV"; RESTORED=0; RESTORE_FAILED=0
STAGE=settled
read_release quiet || LREV=""
if [[ -z "$LREV" ]]; then
  warn "can't read the release after 03, so 09 can't tell whether Helm changed: env.sh and VALUES stay as written."
  warn "Look with: helm --kube-context $KUBE_CONTEXT -n $NAMESPACE history $RELEASE. If the latest revision is still $LREV_BEFORE_03,"
  warn "nothing was upgraded: cp '$ENV_BAK' '$ENVF'; cp '$VALUES_BAK' '$VALUES'"
elif [[ "$LREV" == "$BEFORE_LATEST" ]] && (( rc3 != 0 )); then
  warn "03 exited $rc3 before Helm changed anything (latest revision still $LREV)"
  if restore_files; then RESTORED=1; else RESTORE_FAILED=1; fi
fi
rc7=skipped
if (( ! RESTORED && ! RESTORE_FAILED )); then
  log "Running 07-verify.sh ${EDGE[*]:-}"
  set +e; bash "$KIT/07-verify.sh" ${EDGE[@]+"${EDGE[@]}"}; rc7=$?; set -e
fi

# --- Result ----------------------------------------------------------------
if [[ "$rc7" != skipped ]]; then
  log "Images running now"
  if k get pods -l "app.kubernetes.io/instance=$RELEASE" -o jsonpath='{range .items[*]}{range .status.containerStatuses[*]}{.imageID}{"\n"}{end}{end}' > "$RUNNING" 2>/dev/null; then
    sed -E 's#^[a-z-]+://##' "$RUNNING" | grep . | sort -u | sed 's/^/      /' || true
    want="$(jq -r '.images[]?.ref | sub("^.*@"; "")' "$MAN" | sort -u)"
    have="$(grep -c . <<<"$want" || true)"; got_n=0
    while read -r dg; do [[ -n "$dg" ]] && grep -qF "$dg" "$RUNNING" && got_n=$((got_n + 1)); done <<<"$want"
    info "$got_n of $have image digests in the $TO manifest are running (images used only by Jobs or by components this install doesn't run are not counted)"
  else warn "could not read the running pods' image IDs"; fi
fi
log "Upgrade result"
info "release   : $FROM -> $TO"
info "Helm      : revision $BEFORE_REV (chart $BEFORE_CHART) -> ${LREV:-unknown} (chart ${LCHART:-?}, ${LSTATUS:-?})"
info "03-install: exit $rc3"
info "07-verify : $([[ "$rc7" == skipped ]] && echo "not run" || echo "exit $rc7")"
[[ -n "$CAP" ]] && info "capture policy uploads: $CAP (VALUES)$( (( RESTORED )) && echo ", restored: not applied")"
DONE=0
[[ -n "$LREV" && "$LREV" != "$BEFORE_LATEST" && "$LSTATUS" == deployed && "$LCHART" == "$TCHART" ]] && DONE=1
if (( DONE && rc3 == 0 )) && [[ "$rc7" == 0 ]]; then RESULT=PASS; RC=0
elif (( DONE )) && [[ "$rc7" == 0 ]]; then RESULT=CHECK; RC=2
else RESULT=FAIL; RC=1; fi

if [[ -n "$CAP" ]] && (( DONE )); then
  log "Capture policy: one step in the app"
  info "An organization owner must open Policies, choose 'only new sessions' and SAVE it."
  info "Until it is saved the organization has no sharing_mode_since, so the 'session predates"
  info "the policy' check (422) has no start time; the stale-revision check (409) works already."
  [[ "$CAP" == enforce ]] && info "To log instead of refuse: bash 09-upgrade.sh $TO --capture-policy report"
fi

if (( RESTORE_FAILED )); then
  log "Nothing to roll back in Helm, but env.sh and VALUES are NOT restored"
  info "Helm did not change. Restore by hand before anything else: cp '$ENV_BAK' '$ENVF'; cp '$VALUES_BAK' '$VALUES'"
elif (( RESTORED )); then
  log "Nothing to roll back"
  info "Helm did not change; env.sh and VALUES are as they were. 03's Secret backups: $STATE_DIR/backups/"
elif [[ -n "$LREV" && "$LSTATUS" == failed && "$LDESC" == *"pre-upgrade hooks failed"* && "$BEFORE_LATEST" == "$BEFORE_REV" ]]; then
  # only when no earlier failed attempt sits between the deployed revision and this one: an
  # earlier attempt may have updated workloads, and then the normal rollback steps apply
  log "Don't roll back: revision $LREV failed in a pre-upgrade hook, so Helm applied nothing"
  info "Helm: ${LDESC:0:300}"
  info "Revision $BEFORE_REV still runs. A helm rollback here changes nothing and stops on the completed"
  info "migrate Job of revision $BEFORE_REV. Fix what the hook reported (bash 00-collect.sh), then rerun"
  info "bash 09-upgrade.sh $TO. To give up on $TO instead: cp '$RB_ENV' '$ENVF'; cp '$RB_VALUES' '$VALUES'"
else
  log "Rollback (only if $TO misbehaves)"
  info "1. helm --kube-context $KUBE_CONTEXT -n $NAMESPACE rollback $RELEASE $BEFORE_REV --wait --timeout 15m"
  info "   Only if it stops on \"cannot patch immutable completed Job ...-relay-control-migrate-...\": that"
  info "   deletes the completed migrate Job so Helm can recreate revision $BEFORE_REV's, which runs the OLDER"
  info "   migrator against the newer schema (see 3), then rerun the rollback:"
  info "   $MIGRATE_JOB_DELETE"
  info "2. cp '$RB_ENV' '$ENVF'; cp '$RB_VALUES' '$VALUES'"
  info "   (RELEASE_VERSION ${RB_RV:-?}, what revision $BEFORE_REV runs: a later 03 then does not reinstall $TO)"
  info "3. Database migrations are forward-only: ${RB_RV:-the old release} on a schema $TO migrated is not supported. If"
  info "   it fails after the rollback, restore the RDS snapshot you took before this run (to a new"
  info "   instance) and contact Agent Relay support before pointing anything at it."
  info "   Install Secret backups from 03: $STATE_DIR/backups/ (restore with kubectl apply -f)."
fi
info "Recorded before the change: $REC/before.txt"

case "$RESULT" in
  PASS)  info "RESULT: PASS. $RELEASE runs $TO (chart $TCHART, revision $LREV) and 07 passed. Evidence: $EVID" ;;
  CHECK) info "RESULT: CHECK. Chart $TCHART is deployed and 07 passed, but 03 exited $rc3: read its results table"
         info "        above (only UNKNOWN rows for IAM simulation or S3 are expected). Evidence: $EVID" ;;
  FAIL)  info "RESULT: FAIL. Fix what 03/07 reported (README 'Known failures', bash 00-collect.sh), then rerun"
         info "        bash 09-upgrade.sh $TO, or roll back as above. Evidence: $EVID" ;;
esac
exit "$RC"
