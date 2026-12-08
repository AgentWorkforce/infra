#!/usr/bin/env bash
# update.sh  CHANGES THE INSTALL. The whole upgrade of an existing EKS + RDS +
#   OpenSearch install, in order, every step resumable: rerun the same command
#   after fixing what it stopped on and it picks up where it left off.
#
# ONE FILE: put it in the folder that holds your filled-in env.sh (or pass
# --env <file>) and run it with bash. It needs nothing else next to it: it
# downloads the recipe scripts it runs (lib.sh, 02, 03, 07, 08, 09) from the
# public AgentWorkforce/infra repository at one pinned commit into a private
# temp folder, checks each against the SHA-256 written below, and runs nothing
# if any differs. Your env.sh is used in place (09 records the new release in
# it); evidence goes to evidence/ next to env.sh.
#
#   bash update.sh 2026.12.6                     # upgrade, capture policy, session erase, verify
#   bash update.sh 2026.12.6 --dry-run           # say what each step would do; change nothing
#   bash update.sh 2026.12.6 --from erase        # resume at a step (earlier steps not even checked)
#   bash update.sh 2026.12.6 --snapshot          # take the RDS snapshot for you (aws rds create-db-snapshot)
#   TARGET_VERSION=2026.12.6 RDS_ADMIN_SECRET_ARN=<arn> bash update.sh   # the same, from the environment
#
# Steps (each one is skipped when the cluster already shows it done):
#   preflight     tools, AWS identity, kube context, env.sh, STATE_DIR (read-only, always runs)
#   snapshot      a manual RDS snapshot for this upgrade: asks for its identifier and checks it is
#                 available (RDS_SNAPSHOT_ID=<id> answers), or with --snapshot creates one and waits
#   upgrade       09-upgrade.sh <version> --enforce-capture-policy (skipped when Helm already runs the
#                 target chart with the capture-policy keys). 09 asks again to confirm the snapshot
#   eraser-role   the session eraser's own IAM role (never the ingest writer's). By default: prints the
#                 three policies 08 --print-iam-policy gives (also written to eraser-iam-policy.json
#                 next to env.sh) and pauses for the ARN of the role the AWS admin creates from them
#                 (ERASER_ROLE_ARN=<arn> or the prompt). With --create-eraser-role (needs IAM rights):
#                 creates or updates the role itself, idempotently, and says what it changed.
#                 Either way it then checks the role with read-only IAM calls where this login may,
#                 and records the ARN in env.sh (ERASER_ROLE_ARN, ERASE_AWS_ROLE_ARN). With --erase-protocol-v2
#                 (and --create-eraser-role): creates the v2 role, then retires the v1 role (see below)
#   opensearch    02-opensearch-roles.sh with that ARN (skipped when 02 already recorded the mapping,
#                 or the domain has no fine-grained access control)
#   legacy-workers  the fence refuses while legacy worker components run (hoopdb-indexer, referee,
#                 bob-costas run by default). When the target chart lists fence-capable worker images
#                 (global.operatorSessionErase.fenceCapableWorkerDigests, helm show values), bob-costas
#                 and referee keep running (summaries and status stay on; 08 --stage fence turns their
#                 erase fence on) and only hoopdb-indexer goes to replicas 0 (the searchIndexer enqueues
#                 its jobs); no pause. Older charts: stops and explains, unless --stop-legacy-workers: then
#                 it sets sessions-pipeline.worker.components.<name>.replicas: 0 in VALUES and runs
#                 03-install.sh. That is reduced functionality (stale session status, no new summaries,
#                 no legacy backfill): agree it with the install owner and Agent Relay support first.
#                 --stop-legacy-indexer does the same for hoopdb-indexer alone (the others keep running)
#   erase         08-session-erase.sh --check, then each stage it names (fence, bytes, api), one per
#                 run, until --check says all three are on. Stops on the first refusal
#   verify        07-verify.sh, then a summary with what is left for people to do
#
# Options:
#   --rds-admin-secret-arn ARN        the Secrets Manager secret 03 reads the RDS master login from
#                                     (or RDS_ADMIN_SECRET_ARN). Never a password: without it 03
#                                     asks for the password at a hidden prompt
#   --env FILE                        your env.sh (default: ./env.sh, else env.sh next to this file)
#   --capture-policy report|enforce   default enforce (report only logs violations)
#   --no-edge                         07 without the public ALB checks (passed to 09 and 07)
#   --stop-legacy-workers             see legacy-workers above
#   --create-eraser-role              create or update the eraser role (name ERASER_ROLE_NAME, default
#                                     agent-relay-eraser-<install hash>, tagged agent-relay-install, never a
#                                     role another install owns; same account as this login): trust policy eraserRoleTrust, inline
#                                     policy agent-relay-session-eraser (eraserRolePermissions), and inline
#                                     policy agent-relay-assume-session-eraser (ingestRoleStatement) on the
#                                     ingest Pod Identity role. Nothing else in IAM
#   --erase-protocol-v2               with --create-eraser-role: the erase protocol v2 cutover. Creates or adopts
#                                     a NEW eraser role (ERASER_ROLE_V2_NAME, default agent-relay-eraser-v2-<install
#                                     hash>; tags agent-relay-install and agent-relay-erase-protocol=2) with trust and
#                                     ingest statement from 08 --print-iam-policy and the permission policy in
#                                     ERASER_POLICY_V2_FILE (from Agent Relay support; refused without it). Once it
#                                     passes the read-only check, RETIRES the v1 role env.sh records (this install's,
#                                     not protocol=2): trust policy emptied, inline policies deleted, role deleted,
#                                     ARN appended to $STATE_DIR/update/retired-eraser-roles. env.sh then names only
#                                     the v2 role. A retired ARN, or a role tagged agent-relay-erase-protocol=1, is
#                                     never accepted again. Resumable (--from eraser-role); --dry-run says WOULD
#   --stop-legacy-indexer             scale only sessions-pipeline.worker.components.hoopdb-indexer to 0 (VALUES + 03)
#   --snapshot                        create the RDS snapshot instead of asking for one
#                                     (RDS_INSTANCE_ID=<id> if RDS_HOST is not an instance endpoint)
#
# Never: --reset-databases (no step passes it), IAM changes without --create-eraser-role,
# the ingest writer's role as the eraser, a password in argv, a retired eraser role.
# Exit: 0 done, 1 a step failed (fix it, rerun), 3 paused for a person (the
# message says what to provide; rerun the same command). Every confirmation the
# numbered scripts ask still comes up (UPGRADE_CONFIRM=yes / ERASE_CONFIRM=yes
# answer them, as for 09 and 08; UPDATE_ACCEPT_CHECK=yes accepts a 09 CHECK result;
# RDS_SNAPSHOT_CONFIRMED=<id> confirms a snapshot this login can't describe).
# State: $STATE_DIR/update/<namespace>-<release>-<install hash>/<version>/ (private,
# as 08 and 09 require).
if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 3 ]; then echo "ERROR: run this with bash: bash update.sh <version>" >&2; exit 1; fi
set -euo pipefail
umask 077
ARG_ERASER_ROLE_ARN="${ERASER_ROLE_ARN:-${ERASE_AWS_ROLE_ARN:-}}"
ORIG_ARGS=("$@")
_die0() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
usage() { awk 'NR > 1 && /^if \[ -z / { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//'; }

# The recipe scripts this file runs: public repo, one commit (the tree of tag
# agent-relay-2026.12.6), and the SHA-256 of each file there.
KIT_REPO_RAW="${UPDATE_KIT_RAW:-https://raw.githubusercontent.com/AgentWorkforce/infra}"
KIT_COMMIT="84136a3c0fe422d843bac8d26b1bd15a16c922b0"
KIT_PATH="scripts/selfhost/recipes/eks-rds-okta"
kit_pins() { cat <<'PINS'
ec0febeb1b0e3dec2ccc16b13a2e7f035f87bc9173e4ff332a3490cebfea6c4f  lib.sh
096ceb64a1f6311c7744ee26d55854b9c40a62a667788be2da57a4f8dbe85113  redact.py
dc7f52068c8cb17b56cab76c1795488b7e873708faa7ee0a37a810e94a331ff7  vendor/SHA256SUMS
bdfd0b9ab4fb12c7ea42ec7fd53fdf1dada8e5646874f2b52544f77e93aa9b15  02-opensearch-roles.sh
9d7e86dacbd8e0bf82d72be946d58dc71825a1519fede9de98f77541ed545115  03-install.sh
536765492b6319d1866c8e3231b77761d27a341757f75a5b8559ed16a95353e7  07-verify.sh
7caabeaa38052ba2d1e8bc9014eb27c1b6da7a85e63e3058b436518d5bbb9b2b  08-session-erase.sh
dd33502179dd86ecb0a8c98727a7ad0a66b73774854ab2f21214e28d89a5f183  09-upgrade.sh
PINS
}
# Agent Relay support can point at another commit without editing this file:
# UPDATE_KIT_COMMIT=<40 hex> UPDATE_KIT_SUMS=<file of "sha256  path" lines> (both).
if [[ -n "${UPDATE_KIT_COMMIT:-}${UPDATE_KIT_SUMS:-}" ]]; then
  [[ "${UPDATE_KIT_COMMIT:-}" =~ ^[0-9a-f]{40}$ && -f "${UPDATE_KIT_SUMS:-}" ]] || _die0 "UPDATE_KIT_COMMIT (a commit SHA) and UPDATE_KIT_SUMS (a checksum file) go together"
  KIT_COMMIT="$UPDATE_KIT_COMMIT"
  kit_pins() { cat "$UPDATE_KIT_SUMS"; }
  echo "    WARN  recipe scripts from commit $KIT_COMMIT with the checksums in $UPDATE_KIT_SUMS (not the ones in this file)"
fi

STEPS="preflight snapshot upgrade eraser-role opensearch legacy-workers erase verify"
TO="${TARGET_VERSION:-}"; CAP=enforce; EDGE=(); DRY=0; FROM=""; SNAP=0; STOP_LEGACY=0; ENV_ARG=""; TO_ARG=""; CREATE_ROLE=0
V2=0; STOP_INDEXER=0
while (( $# )); do
  case "$1" in
    --to) [[ $# -ge 2 ]] || _die0 "--to needs a version"; TO_ARG="$2"; shift ;;
    --to=*) TO_ARG="${1#--to=}" ;;
    --env) [[ $# -ge 2 ]] || _die0 "--env needs your env.sh"; ENV_ARG="$2"; shift ;;
    --env=*) ENV_ARG="${1#--env=}" ;;
    --rds-admin-secret-arn) [[ $# -ge 2 ]] || _die0 "--rds-admin-secret-arn needs an ARN"; RDS_ADMIN_SECRET_ARN="$2"; shift ;;
    --rds-admin-secret-arn=*) RDS_ADMIN_SECRET_ARN="${1#--rds-admin-secret-arn=}" ;;
    --dry-run) DRY=1 ;;
    --from) [[ $# -ge 2 ]] || _die0 "--from needs a step ($STEPS)"; FROM="$2"; shift ;;
    --from=*) FROM="${1#--from=}" ;;
    --snapshot) SNAP=1 ;;
    --stop-legacy-workers) STOP_LEGACY=1 ;;
    --create-eraser-role) CREATE_ROLE=1 ;;
    --erase-protocol-v2) V2=1 ;;
    --stop-legacy-indexer) STOP_INDEXER=1 ;;
    --enforce-capture-policy) CAP=enforce ;;
    --capture-policy) [[ $# -ge 2 ]] || _die0 "--capture-policy needs report or enforce"; CAP="$2"; shift ;;
    --capture-policy=*) CAP="${1#--capture-policy=}" ;;
    --no-edge) EDGE=(--no-edge) ;;
    --reset-databases) _die0 "update.sh never resets databases (a 03-install.sh decision for an install with nothing stored)" ;;
    -h|--help) usage; exit 0 ;;
    -*) _die0 "unknown option $1 (bash update.sh --help)" ;;
    *) [[ -z "$TO_ARG" ]] || _die0 "one target version"; TO_ARG="$1" ;;
  esac
  shift
done
[[ -z "$TO_ARG" ]] || TO="$TO_ARG"
[[ -n "$TO" ]] || { usage; _die0 "say which release: bash update.sh <version> (or TARGET_VERSION=<version>), e.g. 2026.12.6"; }
[[ "$TO" =~ ^[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,3}$ ]] || _die0 "$TO is not a release version (like 2026.12.6)"
[[ "$CAP" == report || "$CAP" == enforce ]] || _die0 "--capture-policy is report or enforce, not $CAP"
(( ! V2 || CREATE_ROLE )) || _die0 "--erase-protocol-v2 creates the v2 eraser role and retires the v1 one: add --create-eraser-role (needs IAM rights)"
if [[ -n "$FROM" ]]; then
  _ok=0; for _s in $STEPS; do [[ "$FROM" == "$_s" ]] && _ok=1; done
  (( _ok )) || _die0 "--from: no step '$FROM' (one of: $STEPS)"
fi
if [[ -n "${RDS_ADMIN_SECRET_ARN:-}" ]]; then
  [[ "$RDS_ADMIN_SECRET_ARN" =~ ^arn:(aws|aws-us-gov|aws-cn):secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:[A-Za-z0-9/_+=.@-]+$ ]] \
    || _die0 "RDS_ADMIN_SECRET_ARN must be a Secrets Manager secret ARN (never a password)"
  export RDS_ADMIN_SECRET_ARN
fi
ARG_RDS_ADMIN_SECRET_ARN="${RDS_ADMIN_SECRET_ARN:-}"

# Your env.sh, used in place.
if [[ -n "$ENV_ARG" ]]; then ENVF="$ENV_ARG"
elif [[ -f ./env.sh ]]; then ENVF=./env.sh
else ENVF="$(dirname "$0")/env.sh"; fi
[[ -f "$ENVF" ]] || _die0 "no env.sh: run this in the folder that holds your filled-in env.sh, or pass --env <file>"
HOME_KIT="$(cd "$(dirname "$ENVF")" && pwd)"; ENVF="$HOME_KIT/$(basename "$ENVF")"

# Fetch and check the recipe scripts into a private temp folder.
for t in curl python3; do command -v "$t" >/dev/null || _die0 "$t is not installed"; done
TK="$(mktemp -d "${TMPDIR:-/tmp}/ar-update.XXXXXX")"; chmod 700 "$TK"
trap 'rm -rf "$TK"' EXIT
printf '==> Recipe scripts: %s at %s\n' "${KIT_REPO_RAW#https://}" "${KIT_COMMIT:0:12}"
kit_pins > "$TK/.pins"
while read -r want path; do
  [[ "$want" =~ ^[0-9a-f]{64}$ && "$path" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] || _die0 "bad checksum line for '$path'"
  mkdir -p "$TK/$(dirname "$path")"
  curl -fsSL --max-time 120 "$KIT_REPO_RAW/$KIT_COMMIT/$KIT_PATH/$path" -o "$TK/$path" 2>"$TK/.err" \
    || _die0 "could not download $path ($(head -c 200 "$TK/.err")); nothing changed"
  have="$(python3 -I -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$TK/$path")"
  [[ "$have" == "$want" ]] || _die0 "$path from $KIT_COMMIT has SHA-256 $have, not the pinned $want: not running anything; nothing changed"
done < "$TK/.pins"
echo "    PASS  $(grep -c . "$TK/.pins") files match their pinned SHA-256"
ln -s "$ENVF" "$TK/env.sh"
mkdir -p "$HOME_KIT/evidence"; ln -s "$HOME_KIT/evidence" "$TK/evidence"
rm -f "$TK/.pins" "$TK/.err"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$TK/lib.sh"
on_exit "rm -rf '$TK'"
[[ -z "$ARG_RDS_ADMIN_SECRET_ARN" ]] || export RDS_ADMIN_SECRET_ARN="$ARG_RDS_ADMIN_SECRET_ARN"
# lib.sh read env.sh; arguments and the environment win for these:
ERASER_ROLE_ARN="${ARG_ERASER_ROLE_ARN:-${ERASER_ROLE_ARN:-${ERASE_AWS_ROLE_ARN:-}}}"
# POSIX classes, no ranges: a range follows the locale's collation (under glibc en_US.UTF-8, [!-~]
# leaves out lowercase letters). A path is /-separated segments; no quote can reach env.sh.
ROLE_ARN_RE='^arn:(aws|aws-us-gov|aws-cn):iam::[[:digit:]]{12}:role/([[:alnum:]_+=,.@-]+/)*[[:alnum:]_+=,.@-]{1,64}$'
# One install = kube context + namespace + release. State, snapshot records and
# the default eraser role are scoped to it (installs may share STATE_DIR or an account).
INSTALL_ID="${EKS_CLUSTER:-$KUBE_CONTEXT}/$NAMESPACE/$RELEASE"
INSTALL_HASH="$(printf '%s|%s|%s' "$KUBE_CONTEXT" "$NAMESPACE" "$RELEASE" | python3 -I -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:8])')"
SD="$STATE_DIR/update/$NAMESPACE-$RELEASE-$INSTALL_HASH/$TO"
POLICY_FILE="$HOME_KIT/eraser-iam-policy.json"
# --erase-protocol-v2: retired eraser roles (every install sharing STATE_DIR; append-only) and the
# v1 roles this install still has to retire (a retirement interrupted after env.sh moved to v2).
RETIRED_FILE="$STATE_DIR/update/retired-eraser-roles"
RETIRE_PENDING="$STATE_DIR/update/$NAMESPACE-$RELEASE-$INSTALL_HASH/eraser-roles-to-retire"
RESULTS=()
# The role an earlier run recorded (env.sh carries it too, once that step ran).
if [[ -z "$ERASER_ROLE_ARN" && -f "$SD/eraser-role.done" ]]; then ERASER_ROLE_ARN="$(cut -d' ' -f2 "$SD/eraser-role.done")"; fi
# 02 and 08 read these (env.sh, once the eraser-role step wrote them there, says the same).
ERASE_AWS_ROLE_ARN="$ERASER_ROLE_ARN"; export ERASER_ROLE_ARN ERASE_AWS_ROLE_ARN

# --- helpers ----------------------------------------------------------------
say_step() { printf '\n\033[1m=== %s\033[0m\n' "$*"; }
result() { RESULTS+=("$(printf '%-15s %s' "$1" "$2")"); }
mark() { (( DRY )) && return 0; printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${2:-done}" > "$SD/$1.done"; }
marked() { [[ -f "$SD/$1.done" ]]; }
# The command to run again: this script's path and every original option (shell
# quoted), the version and secret ARN even when they came from the environment,
# any --from replaced, plus extra options.
rerun_cmd() { # [--from step] [extra options...]
  local out a skip=0 has_to=0 has_arn=0 i
  out="bash $(printf '%q' "$0")"
  for a in ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}; do
    if (( skip )); then skip=0; continue; fi
    case "$a" in --from) skip=1; continue ;; --from=*) continue ;; esac
    [[ "$a" == "$TO" || "$a" == --to* ]] && has_to=1
    [[ "$a" == --rds-admin-secret-arn* ]] && has_arn=1
    out="$out $(printf '%q' "$a")"
  done
  (( has_to )) || out="$out $TO"
  if (( ! has_arn )) && [[ -n "${RDS_ADMIN_SECRET_ARN:-}" ]]; then out="$out --rds-admin-secret-arn $(printf '%q' "$RDS_ADMIN_SECRET_ARN")"; fi
  if [[ "${1:-}" == --from ]]; then out="$out --from $2"; shift 2; fi
  for i in "$@"; do [[ " $out " == *" $i "* ]] || out="$out $i"; done
  printf '%s' "$out"
}
# A pause for a person: exit 3 with what to provide and the command to resume.
pause() { # message [env prefix] [extra options]
  summary; printf '\nPAUSED: %s\n' "$1" >&2
  # shellcheck disable=SC2086  # extra options are words
  printf 'Then rerun: %s%s\n' "${2:+$2 }" "$(rerun_cmd ${3:-})" >&2; exit 3
}
stop() { summary; printf '\nSTOPPED: %s\n' "$1" >&2; printf 'Fix that, then rerun: %s\n' "$(rerun_cmd --from "$2")" >&2; exit 1; }
# Run a numbered script as the operator would: it re-reads env.sh (nothing
# from this shell's environment overrides the versions 09 wrote).
# LC_ALL=C: the pinned kit scripts check role ARNs with a [!-~] range, which under glibc UTF-8
# collation leaves out lowercase letters. In the C locale it is plain ASCII, as they intend.
child() { local s="$1"; shift; env -u RELEASE_VERSION -u CHART_VERSION -u HELM_CHART_VERSION LC_ALL=C bash "$KIT/$s" "$@"; }
reload_env() { # env.sh as written now (09 and the eraser-role step edit it)
  # shellcheck disable=SC1090
  source "$ENVF"
}
ask() { # prompt -> REPLY ("" when there is no terminal)
  REPLY=""; [[ -t 0 ]] || return 0
  read -r -p "    $1 " REPLY || REPLY=""
}

# The release as Helm has it: latest revision, its status and chart.
H_REV=""; H_STATUS=""; H_CHART=""
read_release() {
  local l; l="$(helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" history "$RELEASE" --max 1 -o json 2>/dev/null)" || return 1
  read -r H_REV H_STATUS H_CHART <<<"$(jq -r '.[0] | "\(.revision) \(.status) \(.chart | sub("^.*-"; ""))"' <<<"$l" 2>/dev/null)" || return 1
  [[ -n "$H_REV" && "$H_REV" != null ]]
}
# Done = env.sh names the target, Helm runs the chart env.sh pins (deployed),
# and the deployed values carry the capture-policy mode on both keys.
upgrade_done() {
  [[ "${RELEASE_VERSION:-}" == "$TO" ]] || return 1
  read_release || return 1
  [[ "$H_STATUS" == deployed && "$H_CHART" == "${CHART_VERSION:-${HELM_CHART_VERSION:-}}" ]] || return 1
  local v; v="$(helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" get values "$RELEASE" -o json 2>/dev/null)" || return 1
  [[ "$(jq -r --arg m "$CAP" '(.["sessions-pipeline"].ingestEdge.capturePolicyUploads == $m) and (.["relay-control"].capturePolicyUploads == $m)' <<<"$v" 2>/dev/null)" == true ]]
}

# Assign VAR='value' in env.sh exactly once (edit the one assignment, or append
# one). A copy of env.sh is kept under $SD first.
set_env() { # var value
  [[ -f "$SD/env.sh.before-update" ]] || cp "$ENVF" "$SD/env.sh.before-update"
  python3 - "$ENVF" "$1" "$2" <<'PY' || die "could not write $1 into env.sh (copy: $SD/env.sh.before-update)"
import re, sys
path, var, val = sys.argv[1:4]
lines = open(path).read().split("\n")
pat = re.compile(r"(^|[\s;])" + var + r"=(\"[^\"]*\"|'[^']*'|[^\s;#'\"]*)")
hits = []
for i, l in enumerate(lines):
    if l.lstrip().startswith("#"):
        continue
    code = re.split(r"\s#", l, maxsplit=1)[0]
    hits += [(i, m) for m in pat.finditer(code)]
if len(hits) > 1:
    sys.exit(f"{var} is set {len(hits)} times in env.sh; keep one assignment, then rerun")
if hits:
    i, m = hits[0]
    lines[i] = lines[i][:m.start(2)] + "'" + val + "'" + lines[i][m.end(2):]
else:
    while lines and lines[-1] == "":
        lines.pop()
    lines += [f"export {var}='{val}'   # added by update.sh", ""]
open(path, "w").write("\n".join(lines))
PY
}

# 08 --check, shown as it runs and kept for parsing. Sets CHECK_OUT, CHECK_RC, NEXT_STAGE
# ("" = all three stages on).
CHECK_OUT=""; CHECK_RC=0; NEXT_STAGE=""
erase_check() {
  CHECK_OUT="$(private_tmp)"
  set +e
  child 08-session-erase.sh --check 2>&1 | tee "$CHECK_OUT"
  CHECK_RC="${PIPESTATUS[0]}"
  set -e
  NEXT_STAGE="$(sed -nE 's/^ *next: bash 08-session-erase\.sh --stage ([a-z-]+).*$/\1/p' "$CHECK_OUT" | tail -n1)"
  if [[ -z "$NEXT_STAGE" ]] && ! grep -q 'all three stages are on' "$CHECK_OUT"; then NEXT_STAGE=unknown; fi
}
legacy_active() { # the components 08 --check lists as running legacy workers
  sed -nE 's/^ *(TODO|FAIL) +legacy worker Deployments active: ([a-z0-9 -]+)$/\2/p' "$CHECK_OUT" | tail -n1
}

summary() {
  (( ${#RESULTS[@]} )) || return 0
  printf '\n\033[1m=== Summary (%s)\033[0m\n' "$TO"
  local r; for r in "${RESULTS[@]}"; do printf '    %s\n' "$r"; done
}
skip_from() { # step: true when --from says to start later
  [[ -n "$FROM" ]] || return 1
  local s; for s in $STEPS; do [[ "$s" == "$FROM" ]] && return 1; [[ "$s" == "$1" ]] && return 0; done
  return 1
}

(( DRY )) && info "DRY RUN: nothing is changed, no numbered script that changes anything is run, no state is written."

# --- preflight (read-only) ----------------------------------------------------
say_step "preflight"
need kubectl helm jq python3 curl aws
for v in KUBE_CONTEXT AWS_REGION VALUES RELEASE_VERSION HELM_CHART; do placeholder "${!v:-}" && die "set $v in env.sh"; done
[[ -f "$VALUES" ]] || die "VALUES $VALUES (env.sh) not found"
ok "env.sh: context $KUBE_CONTEXT, release $RELEASE in $NAMESPACE, RELEASE_VERSION $RELEASE_VERSION, VALUES $VALUES"
if ID="$(aws sts get-caller-identity --output json 2>/dev/null)"; then
  ok "AWS identity: account $(jq -r '.Account' <<<"$ID"), $(jq -r '.Arn' <<<"$ID")"
else die "no AWS identity (aws sts get-caller-identity failed): sign in to the install's AWS account first"; fi
command kubectl config get-contexts -o name 2>/dev/null | grep -qxF "$KUBE_CONTEXT" \
  || die "kube context $KUBE_CONTEXT (env.sh) is not in your kubeconfig (kubectl config get-contexts)"
read_release || die "can't read Helm release $RELEASE in $NAMESPACE with context $KUBE_CONTEXT (VPN? credentials?)"
ok "Helm: revision $H_REV $H_STATUS, chart $H_CHART"
if (( DRY )); then [[ -d "$STATE_DIR" ]] && info "STATE_DIR $STATE_DIR (privacy checked when not a dry run)"
else state_dir_private; mkdir -p "$SD"; chmod 700 "$STATE_DIR/update" "$SD"; ok "STATE_DIR private; this run's state: $SD"; fi
if [[ -n "${RDS_ADMIN_SECRET_ARN:-}" ]]; then ok "RDS_ADMIN_SECRET_ARN set (09/03 use it, no password prompt)"
else info "RDS_ADMIN_SECRET_ARN not set: 03 will ask for the RDS master password at a hidden prompt"; fi
if (( ! DRY )); then verify_vendor; fi
[[ -n "$FROM" ]] && info "resuming at step $FROM (steps before it are not checked)"
result preflight ok

# --- snapshot -----------------------------------------------------------------
snapshot_status() { # id -> "status kind source" (kind instance|cluster; source = the DB it was taken of), or "" when unreadable/absent
  local s
  if s="$(aws rds describe-db-snapshots --region "$AWS_REGION" --db-snapshot-identifier "$1" --query 'DBSnapshots[0].[Status,DBInstanceIdentifier]' --output text 2>/dev/null)" && [[ -n "$s" && "$s" != None* ]]; then
    read -r s src <<<"$s"; echo "$s instance ${src:-}"; return 0; fi
  if s="$(aws rds describe-db-cluster-snapshots --region "$AWS_REGION" --db-cluster-snapshot-identifier "$1" --query 'DBClusterSnapshots[0].[Status,DBClusterIdentifier]' --output text 2>/dev/null)" && [[ -n "$s" && "$s" != None* ]]; then
    read -r s src <<<"$s"; echo "$s cluster ${src:-}"; return 0; fi
  echo ""
}
# This install's database: RDS_INSTANCE_ID, else the instance (or cluster) whose endpoint is RDS_HOST.
DB_INST=""; DB_CL=""
db_source() {
  [[ -n "$DB_INST$DB_CL" ]] && return 0
  if [[ -n "${RDS_INSTANCE_ID:-}" ]]; then DB_INST="$RDS_INSTANCE_ID"; return 0; fi
  placeholder "${RDS_HOST:-}" && return 1
  DB_INST="$(aws rds describe-db-instances --region "$AWS_REGION" --query "DBInstances[?Endpoint.Address=='$RDS_HOST'].DBInstanceIdentifier | [0]" --output text 2>/dev/null || true)"
  [[ "$DB_INST" == None ]] && DB_INST=""
  if [[ -z "$DB_INST" ]]; then
    DB_CL="$(aws rds describe-db-clusters --region "$AWS_REGION" --query "DBClusters[?Endpoint=='$RDS_HOST'].DBClusterIdentifier | [0]" --output text 2>/dev/null || true)"
    [[ "$DB_CL" == None ]] && DB_CL=""
  fi
  [[ -n "$DB_INST$DB_CL" ]]
}
step_snapshot() {
  say_step "snapshot"
  if marked snapshot; then ok "recorded for this install: $(cut -d' ' -f2- "$SD/snapshot.done")"; result snapshot "skipped (recorded)"; return 0; fi
  # Not recorded: a later run that does need 09 (another capture-policy mode) still asks.
  if upgrade_done; then info "Helm already runs $TO: no pre-upgrade snapshot to take (08's stages still ask for a fresh one)"; result snapshot "skipped (already on $TO)"; return 0; fi
  local id st kind src
  if (( SNAP )); then
    db_source || die "no RDS instance or cluster with endpoint ${RDS_HOST:-<RDS_HOST unset>} visible to this login: set RDS_INSTANCE_ID=<id>, or take the snapshot yourself and rerun with RDS_SNAPSHOT_ID=<id>"
    local inst="$DB_INST" cl="$DB_CL"
    id="agent-relay-before-${TO//./-}-$(date -u +%Y%m%d%H%M%S)"
    if (( DRY )); then info "WOULD create RDS snapshot $id of ${inst:-cluster $cl} and wait until it is available"; result snapshot "would create"; return 0; fi
    if [[ -n "$inst" ]]; then
      aws rds create-db-snapshot --region "$AWS_REGION" --db-instance-identifier "$inst" --db-snapshot-identifier "$id" --output json >/dev/null \
        || die "aws rds create-db-snapshot failed (above): take the snapshot yourself, then rerun with RDS_SNAPSHOT_ID=<id>"
    else
      aws rds create-db-cluster-snapshot --region "$AWS_REGION" --db-cluster-identifier "$cl" --db-cluster-snapshot-identifier "$id" --output json >/dev/null \
        || die "aws rds create-db-cluster-snapshot failed (above): take the snapshot yourself, then rerun with RDS_SNAPSHOT_ID=<id>"
    fi
    info "creating snapshot $id of ${inst:-cluster $cl}; waiting until it is available (several minutes)"
    local n=0
    while :; do
      read -r st kind src <<<"$(snapshot_status "$id")"
      [[ "$st" == available ]] && break
      [[ "$st" == failed || "$st" == deleted ]] && die "snapshot $id is $st: look in the RDS console"
      n=$((n + 1)); (( n <= ${SNAPSHOT_WAIT_LOOPS:-240} )) || die "snapshot $id is still ${st:-unreadable} after the wait: rerun when it is available, with RDS_SNAPSHOT_ID=$id"
      sleep "${SNAPSHOT_POLL:-30}"
    done
    ok "snapshot $id is available"
    mark snapshot "$id ($kind snapshot of ${inst:-$cl}, created by update.sh)"; result snapshot "created $id"; return 0
  fi
  id="${RDS_SNAPSHOT_ID:-}"
  if [[ -z "$id" ]]; then
    if (( DRY )); then info "WOULD ask for the identifier of a fresh manual RDS snapshot (or --snapshot creates one)"; result snapshot "would ask"; return 0; fi
    info "Database migrations are forward-only: take a manual RDS snapshot now (RDS console, or rerun with --snapshot)."
    ask "Identifier of the manual snapshot you took for this upgrade (empty to stop here):"; id="$REPLY"
    [[ -n "$id" ]] || pause "take a manual RDS snapshot, then give its identifier (or use --snapshot to have this script take it)" "RDS_SNAPSHOT_ID=<id>"
  fi
  [[ "$id" =~ ^[A-Za-z][A-Za-z0-9-]{0,254}$ || "$id" =~ ^rds:[A-Za-z0-9-]{1,250}$ ]] || die "'$id' is not an RDS snapshot identifier"
  if (( DRY )); then info "WOULD check snapshot $id is available"; result snapshot "would check $id"; return 0; fi
  read -r st kind src <<<"$(snapshot_status "$id")"
  local db="" dbn how="checked"; db_source && db="${DB_INST:-$DB_CL}"; dbn="${db:-the database of this install}"
  case "$st" in
    available)
      if [[ -n "$db" && -n "$src" ]]; then
        [[ "$src" == "$db" ]] || die "snapshot $id was taken of $src, not of this install's database $db (RDS_HOST $RDS_HOST): give a snapshot of $db"
        ok "snapshot $id of $db is available ($kind snapshot)"
      else
        warn "snapshot $id is available, but which database it was taken of can't be matched to this install (set RDS_INSTANCE_ID=<id> if RDS_HOST is not the instance endpoint)"
        how="confirmed"
      fi ;;
    "") warn "can't read snapshot $id with this login (rds:DescribeDBSnapshots): make sure it exists, is available and is of $dbn"; how="confirmed" ;;
    *) pause "snapshot $id is $st, not available yet: wait for it" "RDS_SNAPSHOT_ID=$id" ;;
  esac
  if [[ "$how" == confirmed && "${RDS_SNAPSHOT_CONFIRMED:-}" != "$id" ]]; then
    ask "Snapshot $id is available and is of $dbn? Type yes:"
    [[ "$REPLY" == yes ]] || pause "confirm snapshot $id is available and is of $dbn (this script could not check it)" "RDS_SNAPSHOT_ID=$id RDS_SNAPSHOT_CONFIRMED=$id"
  fi
  mark snapshot "$id ($kind snapshot of ${src:-${db:-?}}, given by the operator, $how)"; result snapshot "recorded $id"
}

# --- upgrade (09) ---------------------------------------------------------------
# A 09 CHECK result needs a person's yes (or UPDATE_ACCEPT_CHECK=yes), on this run or a later one.
accept_check() {
  # --dry-run changes no state: report the pending confirmation, never ask or clear it.
  if (( DRY )); then info "WOULD ask to accept the pending 09 CHECK ($SD/upgrade.check stays until accepted)"; return 0; fi
  if [[ "${UPDATE_ACCEPT_CHECK:-}" != yes ]]; then
    ask "Does 03's results table show only the expected UNKNOWN rows (IAM simulator, S3), no FAIL? Type yes to continue:"
    [[ "$REPLY" == yes ]] || pause "read 03's results table (09 ended CHECK); if it shows only the expected UNKNOWN rows, accept it" "UPDATE_ACCEPT_CHECK=yes"
  fi
  rm -f "$SD/upgrade.check"; ok "09 CHECK accepted"
}
step_upgrade() {
  say_step "upgrade to $TO (09-upgrade.sh, capture policy $CAP)"
  if upgrade_done; then
    if [[ -f "$SD/upgrade.check" ]]; then
      warn "09 ended CHECK on an earlier run (03 exited non-zero; its evidence: $(cat "$SD/upgrade.check")): not accepted yet"
      accept_check
    fi
    ok "Helm runs $TO (chart $H_CHART, revision $H_REV) with capturePolicyUploads: $CAP"; mark upgrade "already on $TO"; result upgrade "skipped (already on $TO)"; return 0
  fi
  local args=("$TO")
  if [[ "$CAP" == enforce ]]; then args+=(--enforce-capture-policy); else args+=(--capture-policy "$CAP"); fi
  args+=(${EDGE[@]+"${EDGE[@]}"})
  if (( DRY )); then info "WOULD run: bash 09-upgrade.sh ${args[*]}"; result upgrade "would run"; return 0; fi
  local rc; set +e; child 09-upgrade.sh "${args[@]}"; rc=$?; set -e
  reload_env
  case "$rc" in
    0) ;;
    2) warn "09 ended CHECK: the chart is deployed and 07 passed, but 03 exited non-zero (read its table above;"
       warn "only UNKNOWN rows for the IAM simulator or S3 are expected)."
       echo "$HOME_KIT/evidence (latest *-03-install-*)" > "$SD/upgrade.check"
       accept_check ;;
    *) stop "09-upgrade.sh exited $rc (its RESULT and rollback steps are above)" upgrade ;;
  esac
  upgrade_done || stop "after 09, Helm does not run $TO with capturePolicyUploads: $CAP (helm history; bash 09-upgrade.sh --help)" upgrade
  mark upgrade "upgraded to $TO"; result upgrade "upgraded to $TO (chart $H_CHART)"
}

# --- eraser role (IAM by the AWS admin; checked read-only here) ------------------
# check_role ARN: OK/NO/WARN lines from read-only IAM calls against the policy 08 prints.
check_role() {
  local arn="$1" name="${1##*/}" dir; dir="$(mktemp -d "$_PRIV/role.XXXXXX")"
  ERASE_AWS_ROLE_ARN="$arn" child 08-session-erase.sh --print-iam-policy > "$dir/want.json" 2>/dev/null || { echo "WARN 08 --print-iam-policy failed: can't compare the role with the expected policy"; return 0; }
  jq -e . "$dir/want.json" >/dev/null 2>&1 || { echo "WARN 08 --print-iam-policy printed no JSON: can't compare the role"; return 0; }
  v2_want "$dir/want.json"
  cp "$dir/want.json" "$POLICY_FILE"
  local err; err="$(private_tmp)"
  if ! aws iam get-role --role-name "$name" --output json > "$dir/role.json" 2>"$err"; then
    if grep -q 'NoSuchEntity' "$err"; then echo "NO role $name does not exist in this account (yet)"; return 0; fi
    echo "WARN can't read role $name with this login ($(grep -oE '(AccessDenied|ExpiredToken|InvalidClientTokenId)[A-Za-z]*' "$err" | head -n1 || echo error)): ask the AWS admin to confirm it matches $POLICY_FILE"; return 0
  fi
  # documents of the role's inline and attached policies (unreadable ones are reported, not guessed)
  : > "$dir/docs.jsonl"
  pol_docs() { # role-name out
    local p v
    if aws iam list-role-policies --role-name "$1" --output json > "$dir/l.json" 2>/dev/null; then
      for p in $(jq -r '.PolicyNames[]?' "$dir/l.json"); do
        aws iam get-role-policy --role-name "$1" --policy-name "$p" --output json 2>/dev/null | jq -c '.PolicyDocument' >> "$2" || echo "UNREADABLE" >> "$2"
      done
    else echo "UNREADABLE" >> "$2"; fi
    if aws iam list-attached-role-policies --role-name "$1" --output json > "$dir/a.json" 2>/dev/null; then
      for p in $(jq -r '.AttachedPolicies[]?.PolicyArn' "$dir/a.json"); do
        v="$(aws iam get-policy --policy-arn "$p" --query 'Policy.DefaultVersionId' --output text 2>/dev/null)" \
          && aws iam get-policy-version --policy-arn "$p" --version-id "$v" --output json 2>/dev/null | jq -c '.PolicyVersion.Document' >> "$2" \
          || echo "UNREADABLE" >> "$2"
      done
    else echo "UNREADABLE" >> "$2"; fi
  }
  pol_docs "$name" "$dir/docs.jsonl"
  local ingest ingest_name
  ingest="$(jq -r '.eraserRoleTrust.Statement[0].Principal.AWS // ""' "$dir/want.json")"
  : > "$dir/ingest.jsonl"
  if [[ "$ingest" =~ $ROLE_ARN_RE ]]; then
    ingest_name="${ingest##*/}"; pol_docs "$ingest_name" "$dir/ingest.jsonl"
  fi
  python3 - "$arn" "$dir/want.json" "$dir/role.json" "$dir/docs.jsonl" "$dir/ingest.jsonl" <<'PY'
import fnmatch, json, re, sys
arn, want, role, docs, ingest_docs = sys.argv[1:6]
want = json.load(open(want)); role = json.load(open(role))["Role"]
def lst(x): return x if isinstance(x, list) else ([] if x is None else [x])
def load(path):
    out, unread = [], False
    for line in open(path):
        line = line.strip()
        if not line: continue
        if line == "UNREADABLE": unread = True; continue
        d = json.loads(line)
        if isinstance(d, str): d = json.loads(d)
        out += lst(d.get("Statement"))
    return out, unread
def m(pat, val): return fnmatch.fnmatchcase(val.lower(), pat.lower())
def covers(stmts, action, resource):
    for s in stmts:
        if s.get("Effect") != "Allow" or "NotAction" in s or "NotResource" in s: continue
        if any(m(a, action) for a in lst(s.get("Action"))) and any(m(r, resource) for r in lst(s.get("Resource"))):
            return True
    return False
pathless = lambda a: re.sub(r":role/.*/([^/]+)$", r":role/\1", a)
if pathless(role.get("Arn", "")) != pathless(arn):
    print(f"NO role {role.get('RoleName')} is {role.get('Arn')}, not {arn}")
# trust: the ingest Pod Identity role may AssumeRole and TagSession
trust = lst(role.get("AssumeRolePolicyDocument", {}).get("Statement"))
ingest = want["eraserRoleTrust"]["Statement"][0]["Principal"]["AWS"]
known = "<" not in ingest
ok_trust = False; root = False
for s in trust:
    if s.get("Effect") != "Allow": continue
    princ = lst((s.get("Principal") or {}).get("AWS")) if isinstance(s.get("Principal"), dict) else lst(s.get("Principal"))
    acts = lst(s.get("Action"))
    if not all(any(m(a, need) for a in acts) for need in ("sts:AssumeRole", "sts:TagSession")): continue
    if any(p.endswith(":root") or p == "*" for p in princ): root = True
    if not known or any(pathless(p) == pathless(ingest) for p in princ): ok_trust = True
if ok_trust: print(f"OK trust policy lets {ingest if known else 'a principal'} sts:AssumeRole + sts:TagSession")
elif root: print("WARN the trust policy names the whole account (:root or *), not the ingest role: it works only if the ingest role's own policy allows it; prefer the eraserRoleTrust in the policy file")
else: print(f"NO the trust policy does not let {ingest if known else 'the ingest role'} sts:AssumeRole and sts:TagSession (eraserRoleTrust in the policy file)")
if not known: print("WARN the ingest Pod Identity role is unknown (set ERASE_INGEST_ROLE_ARN in env.sh): trust principal not compared")
stmts, unread = load(docs)
missing = []
for s in want["eraserRolePermissions"]["Statement"]:
    for a in lst(s["Action"]):
        for r in lst(s["Resource"]):
            if not covers(stmts, a, r): missing.append(f"{a} on {r}")
if missing and unread: print("WARN some of the role's policies are unreadable with this login; not found in the readable ones: " + "; ".join(missing))
elif missing: print("NO the role's policies lack: " + "; ".join(missing) + " (eraserRolePermissions in the policy file)")
elif unread: print("WARN every required permission is present; some policies were unreadable (extra permissions not checked)")
else: print("OK the role's policies grant every eraserRolePermissions action")
if any(s.get("Effect") == "Allow" and any(a in ("*", "s3:*", "es:*", "iam:*") for a in lst(s.get("Action"))) for s in stmts):
    print("WARN the role has a wildcard action (*, s3:*, es:* or iam:*): broader than the eraser needs")
if known:
    istmts, iunread = load(ingest_docs)
    if covers(istmts, "sts:AssumeRole", arn) or covers(istmts, "sts:AssumeRole", pathless(arn)):
        print(f"OK the ingest role may sts:AssumeRole the eraser role (ingestRoleStatement)")
    elif iunread or not istmts: print("WARN can't read the ingest role's policies: the AWS admin adds ingestRoleStatement (policy file) to it")
    else: print("NO the ingest role's policies do not allow sts:AssumeRole on " + arn + " (ingestRoleStatement in the policy file)")
PY
}
# --create-eraser-role: create or update the dedicated eraser role with exactly
# the three documents 08 --print-iam-policy prints. Idempotent: each document is
# read first and written only when missing or different. Prints what it did.
ROLE_POLICY_NAME="agent-relay-session-eraser"        # inline policy on the eraser role
INGEST_POLICY_NAME="agent-relay-assume-session-eraser"  # inline policy on the ingest role
same_doc() { # json-a json-b: equal as policy documents (key order, one-item lists)
  python3 -c '
import json, sys
def n(x):
    if isinstance(x, dict): return {k: n(v) for k, v in sorted(x.items())}
    if isinstance(x, list):
        x = sorted((n(i) for i in x), key=json.dumps)
        return x[0] if len(x) == 1 else x
    return x
sys.exit(0 if n(json.loads(sys.argv[1])) == n(json.loads(sys.argv[2])) else 1)' "$1" "$2" 2>/dev/null
}
create_eraser_role() { # arn explicit(0|1)
  local arn="$1" explicit="$2" name="${1##*/}" d want trust perms ingest istmt cur err acct path
  d="$(mktemp -d "$_PRIV/mk.XXXXXX")"; err="$d/err"
  # Every IAM call below names roles by name in THIS login's account: both roles must be in it.
  acct="$(jq -r '.Account' <<<"$ID")"
  [[ "$(cut -d: -f5 <<<"$arn")" == "$acct" ]] || stop "the eraser role $arn is in another account than this login ($acct): --create-eraser-role only writes in the signed-in account" eraser-role
  path="${arn#*:role}"; path="${path%/*}/"
  { child 08-session-erase.sh --print-iam-policy > "$d/want.json" 2>"$err" && jq -e .eraserRoleTrust "$d/want.json" >/dev/null 2>&1; } \
    || stop "08 --print-iam-policy failed ($(head -c 200 "$err")): can't build the role" eraser-role
  v2_want "$d/want.json"
  cp "$d/want.json" "$POLICY_FILE"
  want="$d/want.json"
  ingest="$(jq -r '.eraserRoleTrust.Statement[0].Principal.AWS' "$want")"
  [[ "$ingest" =~ $ROLE_ARN_RE ]] || stop "the ingest Pod Identity role is unknown ($ingest): set ERASE_INGEST_ROLE_ARN in env.sh to it, then rerun" eraser-role
  [[ "$(cut -d: -f5 <<<"$ingest")" == "$acct" ]] || stop "the ingest role $ingest is in another account than this login ($acct): its AWS admin adds ingestRoleStatement ($POLICY_FILE)" eraser-role
  aws iam get-role --role-name "${ingest##*/}" --output json > "$d/ingest.json" 2>"$err" \
    || stop "can't read the ingest role ${ingest##*/} ($(head -c 200 "$err")); nothing changed in IAM" eraser-role
  [[ "$(jq -r '.Role.Arn' "$d/ingest.json" | sed -E 's#:role/.*/([^/]+)$#:role/\1#')" == "$(sed -E 's#:role/.*/([^/]+)$#:role/\1#' <<<"$ingest")" ]] \
    || stop "role ${ingest##*/} in this account is $(jq -r '.Role.Arn' "$d/ingest.json"), not the ingest role $ingest; nothing changed in IAM" eraser-role
  [[ "$(jq -r '.ingestRoleStatement.Resource' "$want")" == "$arn" ]] \
    || stop "08 printed an ingestRoleStatement for another role than $arn (env.sh sets ERASE_AWS_ROLE_ARN?)" eraser-role
  trust="$(jq -c '.eraserRoleTrust' "$want")"; perms="$(jq -c '.eraserRolePermissions' "$want")"   # v2: ERASER_POLICY_V2_FILE's (v2_want)
  istmt="$(jq -c '{Version: "2012-10-17", Statement: [.ingestRoleStatement]}' "$want")"
  [[ "$(jq '.eraserRolePermissions.Statement | length' "$want")" -gt 0 ]] || stop "08 printed no eraser permissions (no S3 bucket or search backend?)" eraser-role
  info "creating/updating $arn (trust: $ingest may AssumeRole + TagSession)"
  if aws iam get-role --role-name "$name" --output json > "$d/role.json" 2>"$err"; then
    # The very role env.sh names (path included), and one this install owns.
    [[ "$(jq -r '.Role.Arn' "$d/role.json")" == "$arn" ]] \
      || stop "a role named $name already exists as $(jq -r '.Role.Arn' "$d/role.json"), not $arn: use that ARN (ERASER_ROLE_ARN) or another ERASER_ROLE_NAME; nothing changed in IAM" eraser-role
    local owner proto; owner="$(jq -r '[.Role.Tags[]? | select(.Key == "agent-relay-install") | .Value] | first // ""' "$d/role.json")"
    proto="$(jq -r '[.Role.Tags[]? | select(.Key == "agent-relay-erase-protocol") | .Value] | first // ""' "$d/role.json")"
    if (( V2 )) && [[ "$proto" != 2 && ( "$proto" == 1 || "$owner" == "$INSTALL_ID" ) ]]; then
      stop "role $name is a v1 eraser (agent-relay-erase-protocol=${proto:-<none>}, agent-relay-install=${owner:-<none>}): it is retired, never the v2 role. Use another ERASER_ROLE_V2_NAME; nothing changed in IAM" eraser-role
    elif (( ! V2 )) && [[ "$proto" == 2 ]]; then
      stop "role $name is an erase protocol v2 role (agent-relay-erase-protocol=2): rerun with --erase-protocol-v2 (this run would give it the v1 permissions); nothing changed in IAM" eraser-role
    fi
    if [[ -n "$owner" && "$owner" != "$INSTALL_ID" ]]; then
      stop "role $name belongs to another install ($owner, tag agent-relay-install): changing it would break that install's erase. Use another ERASER_ROLE_NAME; nothing changed in IAM" eraser-role
    elif [[ -z "$owner" ]]; then
      (( explicit )) || stop "role $name exists but was not made by update.sh for this install (no agent-relay-install tag): name it explicitly (ERASER_ROLE_ARN or ERASER_ROLE_NAME) to adopt it; nothing changed in IAM" eraser-role
      aws iam tag-role --role-name "$name" --tags "Key=agent-relay-install,Value=$INSTALL_ID" ${V2_TAG[@]+"${V2_TAG[@]}"} 2>"$err" \
        || stop "aws iam tag-role failed: $(head -c 300 "$err")" eraser-role
      ok "role $name adopted for this install: TAGGED agent-relay-install=$INSTALL_ID$( ((V2)) && echo ", agent-relay-erase-protocol=2")"
    fi
    if same_doc "$(jq -c '.Role.AssumeRolePolicyDocument' "$d/role.json")" "$trust"; then ok "role $name exists; trust policy unchanged"
    else aws iam update-assume-role-policy --role-name "$name" --policy-document "$trust" >/dev/null 2>"$err" \
           || stop "aws iam update-assume-role-policy failed: $(head -c 300 "$err")" eraser-role
         ok "role $name exists; UPDATED its trust policy to eraserRoleTrust"; fi
  elif grep -q NoSuchEntity "$err"; then
    aws iam create-role --role-name "$name" --path "$path" --assume-role-policy-document "$trust" \
        --description "Agent Relay operator session eraser (assumed by the ingest Pod Identity role)" \
        --tags Key=app.kubernetes.io/part-of,Value=agent-relay Key=created-by,Value=update.sh "Key=agent-relay-install,Value=$INSTALL_ID" ${V2_TAG[@]+"${V2_TAG[@]}"} \
        --output json > "$d/new.json" 2>"$err" \
      || stop "aws iam create-role failed: $(head -c 300 "$err")" eraser-role
    [[ "$(jq -r '.Role.Arn' "$d/new.json")" == "$arn" ]] || stop "IAM created $(jq -r '.Role.Arn' "$d/new.json"), not $arn (path?): set ERASER_ROLE_ARN to it and rerun" eraser-role
    ok "CREATED role $arn with trust policy eraserRoleTrust (tag agent-relay-install=$INSTALL_ID$( ((V2)) && echo ", agent-relay-erase-protocol=2"))"
  else stop "can't read role $name ($(head -c 300 "$err")): --create-eraser-role needs iam:GetRole, CreateRole, UpdateAssumeRolePolicy, GetRolePolicy, PutRolePolicy" eraser-role; fi
  put_inline() { # role policy-name doc what
    if cur="$(aws iam get-role-policy --role-name "$1" --policy-name "$2" --output json 2>"$err")" && same_doc "$(jq -c '.PolicyDocument' <<<"$cur")" "$3"; then
      ok "$4: inline policy $2 on $1 unchanged"; return 0
    fi
    grep -q NoSuchEntity "$err" 2>/dev/null || [[ -n "$cur" ]] || stop "can't read inline policy $2 on $1: $(head -c 300 "$err")" eraser-role
    local was=CREATED; [[ -n "$cur" ]] && was=UPDATED
    aws iam put-role-policy --role-name "$1" --policy-name "$2" --policy-document "$3" >/dev/null 2>"$err" \
      || stop "aws iam put-role-policy $2 on $1 failed: $(head -c 300 "$err")" eraser-role
    ok "$4: $was inline policy $2 on $1"
  }
  cur=""; put_inline "$name" "$ROLE_POLICY_NAME" "$perms" "eraser permissions (eraserRolePermissions)"
  cur=""; put_inline "${ingest##*/}" "$INGEST_POLICY_NAME" "$istmt" "ingest may assume the eraser (ingestRoleStatement)"
  info "IAM changes can take a few seconds to apply; the bytes stage checks that the ingest assumed the role"
}
# --- erase protocol v2 (--erase-protocol-v2) ------------------------------------------
# A NEW eraser role (tag agent-relay-erase-protocol=2), then the v1 role is retired: an old
# binary or a reset chart that still names v1 fails AssumeRole, so its erase fails closed.
V2_TAG=(); (( V2 )) && V2_TAG=("Key=agent-relay-erase-protocol,Value=2")
V2_PERMS=""; V2_EXPLICIT=1; ENV_ROLES=(); V1_CANDS=(); RETIRE=()
DENY_ALL='{"Version":"2012-10-17","Statement":[]}'
role_key() { printf '%s:%s' "$(cut -d: -f5 <<<"$1")" "${1##*/}"; }   # account:name (names are unique per account)
in_roles() { # arn arn... : the first is among the others (by account and name)
  local k a; k="$(role_key "$1")"; shift
  for a in "$@"; do [[ "$(role_key "$a")" == "$k" ]] && return 0; done; return 1
}
retired() { # arn: listed in retired-eraser-roles
  [[ -f "$RETIRED_FILE" ]] || return 1
  local a rest; while read -r a rest; do [[ -n "$a" ]] && in_roles "$1" "$a" && return 0; done < "$RETIRED_FILE"; return 1
}
# role_info NAME: RI=present|absent|unreadable, RI_ARN, RI_OWNER (agent-relay-install), RI_PROTO
# (agent-relay-erase-protocol), RI_TRUST, RI_ERR. Read-only.
role_info() {
  local f e; f="$(private_tmp)"; e="$(private_tmp)"; RI=""; RI_ARN=""; RI_OWNER=""; RI_PROTO=""; RI_TRUST=""; RI_ERR=""
  if aws iam get-role --role-name "$1" --output json > "$f" 2>"$e"; then
    RI=present; RI_ARN="$(jq -r '.Role.Arn' "$f")"; RI_TRUST="$(jq -c '.Role.AssumeRolePolicyDocument' "$f")"
    RI_OWNER="$(jq -r '[.Role.Tags[]? | select(.Key == "agent-relay-install") | .Value] | first // ""' "$f")"
    RI_PROTO="$(jq -r '[.Role.Tags[]? | select(.Key == "agent-relay-erase-protocol") | .Value] | first // ""' "$f")"
  elif grep -q NoSuchEntity "$e"; then RI=absent
  else RI=unreadable; RI_ERR="$(head -c 300 "$e")"; fi
}
v2_want() { # 08's policy file -> the same with ERASER_POLICY_V2_FILE's permissions (v2 only)
  (( V2 )) || return 0
  jq --argjson p "$V2_PERMS" '.eraserRolePermissions = $p' "$1" > "$1.v2" && mv "$1.v2" "$1"
}
# The v2 permission policy. 08 does not print it yet; this script never makes it up.
v2_policy() {
  local f="${ERASER_POLICY_V2_FILE:-}"
  [[ -n "$f" && -f "$f" ]] || stop "--erase-protocol-v2 needs the v2 eraser permission policy, which the pinned 08 --print-iam-policy does not print yet: set ERASER_POLICY_V2_FILE=<file> (the policy document Agent Relay support gives you; env.sh or the environment)${f:+. $f does not exist}; nothing changed" eraser-role
  V2_PERMS="$(jq -ce '(.eraserRolePermissions // .) | select((.Statement | type) == "array" and (.Statement | length) > 0 and all(.Statement[]; .Effect == "Allow" and has("Action") and has("Resource")))' "$f" 2>/dev/null)" \
    || stop "ERASER_POLICY_V2_FILE $f is not an eraser permission policy (JSON, a non-empty Statement list of Allow statements with Action and Resource); nothing changed" eraser-role
}
# Which role is v2 (ERASER_ROLE_ARN) and which roles are v1 (V1_CANDS). env.sh's own values, not this
# shell's: an environment that sourced env.sh carries the v1 ARN, which is never the v2 target.
v2_prepare() {
  local acct p a v
  acct="$(jq -r '.Account' <<<"$ID")"; p=aws
  case "$AWS_REGION" in us-gov-*) p=aws-us-gov ;; cn-*) p=aws-cn ;; esac
  ENV_ROLES=()
  for v in ERASER_ROLE_ARN ERASE_AWS_ROLE_ARN; do
    # shellcheck disable=SC2016  # expanded by the child bash that sources env.sh
    a="$(env -u "$v" bash -c '. "$1" >/dev/null 2>&1; printf "%s" "${!2:-}"' _ "$ENVF" "$v")"
    if [[ -z "$a" ]] || placeholder "$a"; then continue; fi
    [[ "$a" =~ $ROLE_ARN_RE ]] || stop "env.sh $v '$a' is not an IAM role ARN: fix it in env.sh" eraser-role
    in_roles "$a" ${ENV_ROLES[@]+"${ENV_ROLES[@]}"} || ENV_ROLES+=("$a")
  done
  V2_EXPLICIT=1
  if [[ -n "$ARG_ERASER_ROLE_ARN" ]] && ! in_roles "$ARG_ERASER_ROLE_ARN" ${ENV_ROLES[@]+"${ENV_ROLES[@]}"}; then ERASER_ROLE_ARN="$ARG_ERASER_ROLE_ARN"
  elif [[ -n "${ERASER_ROLE_V2_NAME:-}" ]]; then ERASER_ROLE_ARN="arn:$p:iam::$acct:role/$ERASER_ROLE_V2_NAME"
  else
    ERASER_ROLE_ARN=""
    for a in ${ENV_ROLES[@]+"${ENV_ROLES[@]}"}; do   # a rerun: env.sh already names this install's v2 role
      [[ "$(cut -d: -f5 <<<"$a")" == "$acct" ]] || continue
      role_info "${a##*/}"
      if [[ "$RI" == present && "$RI_ARN" == "$a" && "$RI_OWNER" == "$INSTALL_ID" && "$RI_PROTO" == 2 ]]; then ERASER_ROLE_ARN="$a"; break; fi
    done
    [[ -n "$ERASER_ROLE_ARN" ]] || { ERASER_ROLE_ARN="arn:$p:iam::$acct:role/agent-relay-eraser-v2-$INSTALL_HASH"; V2_EXPLICIT=0; }
  fi
  V1_CANDS=()
  local pend=(); [[ -f "$RETIRE_PENDING" ]] && while read -r a; do [[ -n "$a" ]] && pend+=("$a"); done < "$RETIRE_PENDING"
  for a in ${ENV_ROLES[@]+"${ENV_ROLES[@]}"} ${pend[@]+"${pend[@]}"}; do
    in_roles "$a" "$ERASER_ROLE_ARN" ${V1_CANDS[@]+"${V1_CANDS[@]}"} || V1_CANDS+=("$a")
  done
}
# The v2 role: absent, or this install's protocol-2 role, or (named explicitly) an untagged one.
# Read-only; refuses before anything is written.
v2_check_target() {
  local n="${ERASER_ROLE_ARN##*/}"
  role_info "$n"
  case "$RI" in
    absent) return 0 ;;
    unreadable) stop "can't read role $n ($RI_ERR): --erase-protocol-v2 needs iam:GetRole; nothing written" eraser-role ;;
  esac
  [[ "$RI_ARN" == "$ERASER_ROLE_ARN" ]] || stop "a role named $n already exists as $RI_ARN, not $ERASER_ROLE_ARN: use another ERASER_ROLE_V2_NAME; nothing written" eraser-role
  [[ "$RI_PROTO" != 1 ]] || stop "role $n is tagged agent-relay-erase-protocol=1 (a v1 eraser): never accepted as the v2 role. Use another ERASER_ROLE_V2_NAME; nothing written" eraser-role
  if [[ -n "$RI_OWNER" && "$RI_OWNER" != "$INSTALL_ID" ]]; then
    stop "role $n belongs to another install ($RI_OWNER, tag agent-relay-install): use another ERASER_ROLE_V2_NAME; nothing written" eraser-role
  elif [[ "$RI_PROTO" != 2 ]] && { [[ "$RI_OWNER" == "$INSTALL_ID" ]] || in_roles "$ERASER_ROLE_ARN" ${ENV_ROLES[@]+"${ENV_ROLES[@]}"}; }; then
    stop "role $n is this install's v1 eraser (not tagged agent-relay-erase-protocol=2): it is retired, not reused. Use another ERASER_ROLE_V2_NAME (default agent-relay-eraser-v2-$INSTALL_HASH); nothing written" eraser-role
  elif [[ -z "$RI_OWNER" ]] && (( ! V2_EXPLICIT )); then
    stop "role $n exists but was not made by update.sh for this install (no agent-relay-install tag): name it explicitly (ERASER_ROLE_ARN or ERASER_ROLE_V2_NAME) to adopt it; nothing written" eraser-role
  fi
}
# The v1 roles to retire (RETIRE): this install's, not protocol 2, nothing attached. Read-only;
# refuses before anything is written, with what to do instead.
v2_check_retire() {
  local a n r k att by="(aws iam update-assume-role-policy with $DENY_ALL, delete its inline policies, aws iam delete-role)"
  RETIRE=()
  for a in ${V1_CANDS[@]+"${V1_CANDS[@]}"}; do
    n="${a##*/}"; k="$(role_key "$a")"
    for r in "${ERASE_INGEST_ROLE_ARN:-}" "${INDEXER_ROLE_ARN:-}" "${READER_ROLE_ARN:-}"; do
      if [[ -z "$r" ]] || placeholder "$r"; then continue; fi
      [[ "$(role_key "$r")" != "$k" ]] || stop "env.sh names $a as the eraser, but it is a runtime role of this install ($r): never retired. Fix ERASER_ROLE_ARN / ERASE_AWS_ROLE_ARN in env.sh; nothing written" eraser-role
    done
    [[ "$(cut -d: -f5 <<<"$a")" == "$(jq -r '.Account' <<<"$ID")" ]] \
      || stop "the v1 eraser role $a is in another account than this login: retire it there by hand $by, then rerun; nothing written" eraser-role
    role_info "$n"
    case "$RI" in
      absent) RETIRE+=("$a"); continue ;;
      unreadable) stop "can't read the v1 eraser role $n ($RI_ERR): retiring it needs iam:GetRole; nothing written" eraser-role ;;
    esac
    [[ "$RI_ARN" == "$a" ]] || stop "env.sh names the eraser $a, but the role named $n is $RI_ARN: fix env.sh; nothing written" eraser-role
    if [[ "$RI_PROTO" == 2 ]]; then info "$a is an erase protocol v2 role: not retired"; continue; fi
    if [[ -n "$RI_OWNER" && "$RI_OWNER" != "$INSTALL_ID" ]]; then
      stop "the eraser role env.sh names ($a) belongs to another install ($RI_OWNER, tag agent-relay-install): never retired from here. If this install never used it, correct ERASER_ROLE_ARN / ERASE_AWS_ROLE_ARN in env.sh; else its owner retires it. Nothing written" eraser-role
    elif [[ -z "$RI_OWNER" ]]; then
      stop "the v1 eraser role $n is not tagged for any install (agent-relay-install): update.sh retires only roles it can tell are this install's. If it is this install's eraser, tag it (aws iam tag-role --role-name $n --tags Key=agent-relay-install,Value=$INSTALL_ID) and rerun, or retire it by hand $by and rerun. Nothing written" eraser-role
    fi
    att="$(aws iam list-attached-role-policies --role-name "$n" --output json 2>/dev/null | jq -er '[.AttachedPolicies[]?.PolicyArn] | join(" ")' 2>/dev/null)" \
      || stop "can't list the managed policies on $n: retiring it needs iam:ListAttachedRolePolicies; nothing written" eraser-role
    [[ -z "$att" ]] || stop "the v1 eraser role $n has managed policies attached ($att): update.sh deletes only inline policies. Detach them (aws iam detach-role-policy --role-name $n --policy-arn <arn>), then rerun; nothing written" eraser-role
    RETIRE+=("$a")
  done
}
# Retire one v1 role: recorded first (refused from then on), trust emptied (nothing can assume it),
# inline policies deleted, role deleted. Each step is skipped when already done.
retire_role() {
  local a="$1" n="${1##*/}" e p; e="$(private_tmp)"
  if ! retired "$a"; then printf '%s %s %s\n' "$a" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$INSTALL_ID" >> "$RETIRED_FILE"; fi
  role_info "$n"
  case "$RI" in
    absent) ok "v1 eraser role $a is gone; listed in $RETIRED_FILE" ;;
    present)
      [[ "$RI_ARN" == "$a" && "$RI_OWNER" == "$INSTALL_ID" && "$RI_PROTO" != 2 ]] \
        || stop "role $n changed since it was checked ($RI_ARN, agent-relay-install=${RI_OWNER:-<none>}, agent-relay-erase-protocol=${RI_PROTO:-<none>}): not retired" eraser-role
      if same_doc "$RI_TRUST" "$DENY_ALL"; then ok "v1 eraser role $n: trust policy already empty"
      else aws iam update-assume-role-policy --role-name "$n" --policy-document "$DENY_ALL" >/dev/null 2>"$e" \
             || stop "aws iam update-assume-role-policy (empty trust) on $n failed: $(head -c 300 "$e")" eraser-role
           ok "v1 eraser role $n: EMPTIED its trust policy (nothing can assume it)"; fi
      aws iam list-role-policies --role-name "$n" --output json > "$e.l" 2>"$e" || stop "aws iam list-role-policies on $n failed: $(head -c 300 "$e")" eraser-role
      for p in $(jq -r '.PolicyNames[]?' "$e.l"); do
        aws iam delete-role-policy --role-name "$n" --policy-name "$p" 2>"$e" || stop "aws iam delete-role-policy $p on $n failed: $(head -c 300 "$e")" eraser-role
        ok "v1 eraser role $n: DELETED inline policy $p"
      done
      aws iam delete-role --role-name "$n" 2>"$e" || stop "aws iam delete-role $n failed: $(head -c 300 "$e")" eraser-role
      ok "RETIRED v1 eraser role $a: DELETED (listed in $RETIRED_FILE)" ;;
    *) stop "can't read the v1 eraser role $n ($RI_ERR)" eraser-role ;;
  esac
  if [[ -f "$RETIRE_PENDING" ]]; then
    grep -vxF "$a" "$RETIRE_PENDING" > "$RETIRE_PENDING.new" || true
    if [[ -s "$RETIRE_PENDING.new" ]]; then mv "$RETIRE_PENDING.new" "$RETIRE_PENDING"; else rm -f "$RETIRE_PENDING" "$RETIRE_PENDING.new"; fi
  fi
}
step_eraser_role() {
  say_step "eraser IAM role$( ((CREATE_ROLE)) && echo " (--create-eraser-role$( ((V2)) && echo " --erase-protocol-v2"))" || echo " (created by the AWS admin)")"
  local explicit=1
  # Fence-aware workers: 08 --print-iam-policy then lists their permissions too (summary sentinels,
  # bucket settings), so the role created or checked here has them before the fence turns them on.
  if (( ! STOP_LEGACY )) && fence_aware_capable; then
    export ERASE_FENCE_AWARE_WORKERS=1; info "fence-capable worker images: the eraser role gets the fence-aware permissions"
  fi
  if (( V2 )); then
    v2_policy; v2_prepare; explicit="$V2_EXPLICIT"
  elif (( CREATE_ROLE )) && [[ -z "$ERASER_ROLE_ARN" ]]; then
    # the account of this login (preflight read it); the partition from the region. The
    # default name is this install's own (one role per install, even in a shared account).
    local acct p; acct="$(jq -r '.Account' <<<"$ID")"; p=aws
    case "$AWS_REGION" in us-gov-*) p=aws-us-gov ;; cn-*) p=aws-cn ;; esac
    [[ -n "${ERASER_ROLE_NAME:-}" ]] || explicit=0
    ERASER_ROLE_ARN="arn:$p:iam::$acct:role/${ERASER_ROLE_NAME:-agent-relay-eraser-$INSTALL_HASH}"
  fi
  if [[ -z "$ERASER_ROLE_ARN" ]]; then
    if (( DRY )); then info "WOULD write the eraser IAM policy (08 --print-iam-policy) to $POLICY_FILE and pause for the role ARN"; result eraser-role "would pause for the ARN"; return 0; fi
    if ! { child 08-session-erase.sh --print-iam-policy > "$POLICY_FILE.part" 2>&1 && jq -e . "$POLICY_FILE.part" >/dev/null 2>&1; }; then
      cat "$POLICY_FILE.part" >&2; rm -f "$POLICY_FILE.part"; stop "08 --print-iam-policy failed (above)" eraser-role
    fi
    mv "$POLICY_FILE.part" "$POLICY_FILE"
    info "The session eraser needs its own IAM role (never the ingest writer's). The policies are in $POLICY_FILE:"
    jq . "$POLICY_FILE" | sed 's/^/      /'
    info "  eraserRolePermissions  the role's permission policy"
    info "  eraserRoleTrust        its trust policy (the ingest Pod Identity role may AssumeRole + TagSession)"
    info "  ingestRoleStatement    add to the ingest Pod Identity role (its Resource is the new role's ARN)"
    info "  opensearchFgac*        what the opensearch step (02-opensearch-roles.sh) applies; nothing to do by hand"
    info "Either the AWS admin creates the role from that file and you rerun with ERASER_ROLE_ARN=<its ARN>,"
    info "or, with IAM rights, rerun with --create-eraser-role and this script creates it (name: ERASER_ROLE_NAME,"
    info "default agent-relay-eraser-$INSTALL_HASH, this install's own)."
    ask "Eraser role ARN, once it exists (empty to stop here):"; ERASER_ROLE_ARN="$REPLY"
    [[ -n "$ERASER_ROLE_ARN" ]] || pause "create the eraser role from $POLICY_FILE (AWS admin), or rerun with --create-eraser-role" "ERASER_ROLE_ARN=<arn>"
  fi
  [[ "$ERASER_ROLE_ARN" =~ $ROLE_ARN_RE ]] || die "ERASER_ROLE_ARN '$ERASER_ROLE_ARN' is not an IAM role ARN (arn:aws:iam::<account>:role/<name>)"
  ! retired "$ERASER_ROLE_ARN" || die "eraser role $ERASER_ROLE_ARN was retired (listed in $RETIRED_FILE): never used again. Use this install's v2 eraser role (env.sh after --erase-protocol-v2); nothing written"
  # Never the writer (or another runtime) identity: the eraser is its own role.
  local r k; k="$(cut -d: -f5 <<<"$ERASER_ROLE_ARN"):${ERASER_ROLE_ARN##*/}"
  for r in "${ERASE_INGEST_ROLE_ARN:-}" "${INDEXER_ROLE_ARN:-}" "${READER_ROLE_ARN:-}"; do
    if [[ -z "$r" ]] || placeholder "$r"; then continue; fi
    [[ "$(cut -d: -f5 <<<"$r"):${r##*/}" != "$k" ]] || die "ERASER_ROLE_ARN $ERASER_ROLE_ARN is a runtime role of this install ($r): the eraser needs its own dedicated role"
  done
  if (( V2 )); then v2_check_target; v2_check_retire; fi
  if (( DRY )); then
    if (( V2 )); then
      info "WOULD create or update role $ERASER_ROLE_ARN (tags agent-relay-install=$INSTALL_ID, agent-relay-erase-protocol=2): trust (eraserRoleTrust), inline policy $ROLE_POLICY_NAME (ERASER_POLICY_V2_FILE), and inline policy $INGEST_POLICY_NAME (ingestRoleStatement, naming the v2 role) on the ingest role"
    elif (( CREATE_ROLE )); then info "WOULD create or update role $ERASER_ROLE_ARN: trust (eraserRoleTrust), inline policy $ROLE_POLICY_NAME (eraserRolePermissions), and inline policy $INGEST_POLICY_NAME (ingestRoleStatement) on the ingest role"; fi
    info "WOULD check role $ERASER_ROLE_ARN (read-only IAM) and record it in env.sh as ERASER_ROLE_ARN and ERASE_AWS_ROLE_ARN"
    local a; for a in ${RETIRE[@]+"${RETIRE[@]}"}; do
      info "WOULD retire v1 eraser role $a once the v2 role checks out: list it in $RETIRED_FILE, empty its trust policy, delete its inline policies, delete the role"
    done
    result eraser-role "would $( ((CREATE_ROLE)) && echo "create/update" || echo check) $ERASER_ROLE_ARN${RETIRE[*]:+, retire ${RETIRE[*]}}"; return 0
  fi
  # A generated default name is saved in env.sh only once IAM shows the role is absent or already
  # this install's: a saved ARN counts as explicit on the next run, so it must never name a role
  # that this run refused to adopt.
  if (( CREATE_ROLE && ! explicit && ! V2 )); then   # (v2: v2_check_target)
    local gd gerr gowner; gd="$(mktemp -d "$_PRIV/gen.XXXXXX")"; gerr="$gd/err"
    if aws iam get-role --role-name "${ERASER_ROLE_ARN##*/}" --output json > "$gd/role.json" 2>"$gerr"; then
      [[ "$(jq -r '.Role.Arn' "$gd/role.json")" == "$ERASER_ROLE_ARN" ]] \
        || stop "a role named ${ERASER_ROLE_ARN##*/} already exists as $(jq -r '.Role.Arn' "$gd/role.json"), not $ERASER_ROLE_ARN: use that ARN (ERASER_ROLE_ARN) or another ERASER_ROLE_NAME; nothing changed in env.sh or IAM" eraser-role
      gowner="$(jq -r '[.Role.Tags[]? | select(.Key == "agent-relay-install") | .Value] | first // ""' "$gd/role.json")"
      if [[ -n "$gowner" && "$gowner" != "$INSTALL_ID" ]]; then
        stop "role ${ERASER_ROLE_ARN##*/} belongs to another install ($gowner, tag agent-relay-install): changing it would break that install's erase. Use another ERASER_ROLE_NAME; nothing changed in env.sh or IAM" eraser-role
      elif [[ -z "$gowner" ]]; then
        stop "role ${ERASER_ROLE_ARN##*/} exists but was not made by update.sh for this install (no agent-relay-install tag): name it explicitly (ERASER_ROLE_ARN or ERASER_ROLE_NAME) to adopt it; nothing changed in env.sh or IAM" eraser-role
      fi
    elif ! grep -q NoSuchEntity "$gerr"; then
      stop "can't read role ${ERASER_ROLE_ARN##*/} ($(head -c 300 "$gerr")): --create-eraser-role needs iam:GetRole; nothing changed in env.sh or IAM" eraser-role
    fi
  fi
  # The ingest writer's role, as 08 resolves it (ERASE_INGEST_ROLE_ARN or the Pod Identity
  # association): never the eraser. Checked before anything is written.
  local ingest_now
  ingest_now="$(child 08-session-erase.sh --print-iam-policy 2>/dev/null | jq -r '.eraserRoleTrust.Statement[0].Principal.AWS // ""' 2>/dev/null || true)"
  if [[ "$ingest_now" =~ $ROLE_ARN_RE ]] && [[ "$(cut -d: -f5 <<<"$ingest_now"):${ingest_now##*/}" == "$k" ]]; then
    die "the eraser role would be the ingest writer's own role ($ingest_now): it needs a dedicated role (another ERASER_ROLE_NAME / ERASER_ROLE_ARN); nothing written"
  fi
  # v2: the v1 roles to retire are recorded before env.sh stops naming them (a rerun finishes the job).
  if (( V2 )); then
    local a; for a in ${RETIRE[@]+"${RETIRE[@]}"}; do grep -qxF "$a" "$RETIRE_PENDING" 2>/dev/null || echo "$a" >> "$RETIRE_PENDING"; done
  fi
  # env.sh first: 08 and 02 re-read env.sh, and a hard ERASE_AWS_ROLE_ARN='' there would hide the role.
  local v; for v in ERASER_ROLE_ARN ERASE_AWS_ROLE_ARN; do
    # shellcheck disable=SC2016  # expanded by the child bash that sources env.sh
    [[ "$(env -u "$v" bash -c '. "$1" >/dev/null 2>&1; printf "%s" "${!2:-}"' _ "$ENVF" "$v")" == "$ERASER_ROLE_ARN" ]] || set_env "$v" "$ERASER_ROLE_ARN"
  done
  reload_env; ERASER_ROLE_ARN="$ERASE_AWS_ROLE_ARN"; export ERASER_ROLE_ARN ERASE_AWS_ROLE_ARN
  ok "env.sh: ERASER_ROLE_ARN and ERASE_AWS_ROLE_ARN = $ERASER_ROLE_ARN"
  if (( CREATE_ROLE )); then create_eraser_role "$ERASER_ROLE_ARN" "$explicit"; fi
  local out line nos=0; out="$(check_role "$ERASER_ROLE_ARN")"
  while IFS= read -r line; do
    case "$line" in OK\ *) ok "${line#OK }" ;; NO\ *) bad "${line#NO }"; nos=$((nos + 1)) ;; WARN\ *) warn "${line#WARN }" ;; esac
  done <<<"$out"
  info "expected policy: $POLICY_FILE"
  (( nos == 0 )) || stop "the eraser role does not match $POLICY_FILE (above): fix it (the AWS admin, or rerun with --create-eraser-role)" eraser-role
  if (( V2 )); then local a; for a in ${RETIRE[@]+"${RETIRE[@]}"}; do retire_role "$a"; done; fi
  mark eraser-role "$ERASER_ROLE_ARN"; result eraser-role "$( ((CREATE_ROLE)) && echo "created/updated " )$ERASER_ROLE_ARN${RETIRE[*]:+; retired ${RETIRE[*]}}"
}

# --- OpenSearch FGAC mapping (02) ----------------------------------------------------
step_opensearch() {
  say_step "OpenSearch: map the eraser role (02-opensearch-roles.sh)"
  if placeholder "${OPENSEARCH_DOMAIN:-}"; then info "no OPENSEARCH_DOMAIN in env.sh: nothing to map"; result opensearch "skipped (no OpenSearch)"; return 0; fi
  if [[ -z "$ERASER_ROLE_ARN" ]]; then
    (( DRY )) && { info "WOULD run ERASER_ROLE_ARN=<arn> bash 02-opensearch-roles.sh once the ARN is known"; result opensearch "would run"; return 0; }
    pause "no eraser role ARN yet" "ERASER_ROLE_ARN=<arn>" "--from eraser-role"
  fi
  if [[ "$(cat "$STATE_DIR/opensearch-eraser-mapping" 2>/dev/null)" == "$OPENSEARCH_DOMAIN $ERASER_ROLE_ARN" ]]; then
    ok "02 already verified relayhistory_eraser -> $ERASER_ROLE_ARN on $OPENSEARCH_DOMAIN ($STATE_DIR/opensearch-eraser-mapping)"
    result opensearch "skipped (mapping recorded)"; return 0
  fi
  if [[ "${ERASE_OPENSEARCH_ROLE_MAPPED:-}" == yes ]]; then
    ok "ERASE_OPENSEARCH_ROLE_MAPPED=yes: the OpenSearch admin mapped $ERASER_ROLE_ARN to relayhistory_eraser another way; 02 not run (08 --stage bytes relies on it)"
    result opensearch "skipped (ERASE_OPENSEARCH_ROLE_MAPPED=yes)"; return 0
  fi
  local fgac; fgac="$(aws opensearch describe-domain --region "$AWS_REGION" --domain-name "$OPENSEARCH_DOMAIN" --query 'DomainStatus.AdvancedSecurityOptions.Enabled' --output text 2>/dev/null || echo unknown)"
  if [[ "$fgac" == False || "$fgac" == false ]]; then
    info "OpenSearch $OPENSEARCH_DOMAIN has no fine-grained access control: no FGAC mapping. Its domain access policy"
    info "must allow the eraser role es:ESHttpPost on <domain>/relayhistory-*/_delete_by_query (08 --stage bytes checks)."
    result opensearch "skipped (no FGAC)"; return 0
  fi
  if (( DRY )); then info "WOULD run: ERASER_ROLE_ARN=$ERASER_ROLE_ARN bash 02-opensearch-roles.sh (FGAC ${fgac})"; result opensearch "would run"; return 0; fi
  local rc; set +e; ERASER_ROLE_ARN="$ERASER_ROLE_ARN" child 02-opensearch-roles.sh; rc=$?; set -e
  if (( rc != 0 )); then
    info "Manual step if this login is not the OpenSearch FGAC admin: the FGAC admin runs"
    info "  ERASER_ROLE_ARN=$ERASER_ROLE_ARN bash 02-opensearch-roles.sh   (OS_AUTH=basic for an internal master user)"
    info "or, in OpenSearch Security, creates role relayhistory_eraser and maps backend role $ERASER_ROLE_ARN to it"
    info "as opensearchFgacRole / opensearchFgacMapping in $POLICY_FILE say; then rerun with ERASE_OPENSEARCH_ROLE_MAPPED=yes."
    stop "02-opensearch-roles.sh exited $rc. It must run as the OpenSearch FGAC admin (OS_AUTH=sigv4 with the master role's AWS credentials, or OS_AUTH=basic for the internal master user)" opensearch
  fi
  mark opensearch "$OPENSEARCH_DOMAIN $ERASER_ROLE_ARN"; result opensearch "mapped $ERASER_ROLE_ARN"
}

# --- legacy workers (the fence refuses them) ---------------------------------------
# A chart that lists fence-capable worker images (global.operatorSessionErase.fenceCapableWorkerDigests)
# runs bob-costas and referee beside the erase: summaries and status stay on. hoopdb-indexer still
# stops (the managed searchIndexer enqueues the status and summary jobs it used to fan out).
fence_aware_capable() {
  local cv="${CHART_VERSION:-${HELM_CHART_VERSION:-}}"
  [[ -n "$cv" ]] || return 1
  helm show values "$HELM_CHART" --version "$cv" 2>/dev/null \
    | grep -A20 'fenceCapableWorkerDigests:' | grep -qE '@sha256:[0-9a-f]{64}'
}
step_legacy_fence_aware() { # comps: the running legacy components
  export ERASE_FENCE_AWARE_WORKERS=1
  local kept stop
  kept="$(tr ' ' '\n' <<<"$1" | grep -vx 'hoopdb-indexer' | tr '\n' ' ' | sed 's/ *$//' || true)"
  stop="$(tr ' ' '\n' <<<"$1" | grep -x 'hoopdb-indexer' || true)"
  if [[ -n "$stop" ]]; then
    local bak="$SD/values.yaml.before-legacy-workers"
    [[ -f "$bak" ]] || cp "$VALUES" "$bak"
    set_values '[[["sessions-pipeline","worker","components","hoopdb-indexer","replicas"],"0",true]]' \
      || die "could not write hoopdb-indexer's replicas into VALUES (copy: $bak); edit VALUES by hand"
    ok "VALUES: sessions-pipeline.worker.components.hoopdb-indexer.replicas: 0 (the searchIndexer enqueues its jobs; before: $bak)"
    local rc; set +e; child 03-install.sh; rc=$?; set -e
    (( rc == 0 )) || warn "03-install.sh exited $rc: read its table above (UNKNOWN rows for the IAM simulator and S3 are expected)"
    erase_check >/dev/null
    ! grep -qw hoopdb-indexer <<<"$(legacy_active)" || stop "after 03, 08 --check still lists hoopdb-indexer running" legacy-workers
  fi
  ok "fence-aware workers keep running${kept:+ ($kept)}: summaries and status stay on"
  info "08 --stage fence turns their erase fence on with the install fence"
  mark legacy-workers "fence-aware"; result legacy-workers "fence-aware (${kept:-none} keep running${stop:+; hoopdb-indexer scaled to zero}; summaries stay on)"
}
step_legacy() {
  say_step "legacy worker components (the fence refuses them)"
  if (( DRY )); then
    (( STOP_LEGACY )) || ! fence_aware_capable || info "WOULD keep bob-costas and referee running (fence-capable images; summaries stay on), scale only hoopdb-indexer to 0 if it runs, and have 08 --stage fence turn their fence on"
    info "WOULD read 08 --check: if the fence is next and legacy worker components run, stop$( ((STOP_LEGACY)) && echo ", or (--stop-legacy-workers) set their replicas to 0 in VALUES and run 03-install.sh")$( ((STOP_INDEXER && ! STOP_LEGACY)) && echo ", or (--stop-legacy-indexer) set hoopdb-indexer's replicas to 0 in VALUES and run 03-install.sh")"
    result legacy-workers "would check"; return 0
  fi
  erase_check >/dev/null
  local comps; comps="$(legacy_active)"
  if [[ "$NEXT_STAGE" != fence || -z "$comps" ]]; then ok "no legacy worker component in the way of the fence"; result legacy-workers "none running"; return 0; fi
  # The target chart runs fence-aware workers: no pause, only hoopdb-indexer stops.
  if (( ! STOP_LEGACY )) && fence_aware_capable; then step_legacy_fence_aware "$comps"; return 0; fi
  local all="$comps" left=""
  if (( STOP_INDEXER && ! STOP_LEGACY )); then   # hoopdb-indexer alone; the others keep running
    left="$(tr ' ' '\n' <<<"$comps" | grep -vx 'hoopdb-indexer' | tr '\n' ' ' | sed 's/ *$//' || true)"
    comps="$(tr ' ' '\n' <<<"$all" | grep -x 'hoopdb-indexer' || true)"
    if [[ -z "$comps" ]]; then
      warn "legacy worker components run: $left. --stop-legacy-indexer scales only hoopdb-indexer, which is not running; 08 --stage fence refuses while these do."
      result legacy-workers "STOPPED: $left run"
      pause "legacy worker components ($left) must be scaled to zero before the fence; agree it, then add --stop-legacy-workers" "" "--stop-legacy-workers"
    fi
  elif (( ! STOP_LEGACY )); then
    warn "legacy worker components run: $comps. 08 --stage fence refuses while they do."
    info "Scaling them to zero is REDUCED FUNCTIONALITY, not a harmless step (they are on by default on EKS)."
    info "A healthy searchIndexer keeps ordinary uploads listed and searchable, but hoopdb-indexer's backfill,"
    info "reconciliation and upload-generation publication stop. Nothing replaces referee (active/done/abandoned"
    info "status and the list filters on it go stale) or bob-costas (no new or refreshed summaries; existing ones stay)."
    info "Erase needs them to stay at zero while it is on: nothing here restarts them. Agree it with the install"
    info "owner and Agent Relay support, check a fresh upload lists with its metadata and is searchable on"
    info "this install, then rerun with --stop-legacy-workers: it sets"
    info "sessions-pipeline.worker.components.<name>.replicas: 0 in VALUES (copy kept) and runs 03-install.sh."
    info "Or skip session erase for now: the upgrade and the capture policy are already done."
    result legacy-workers "STOPPED: $comps run"
    pause "legacy worker components ($comps) must be scaled to zero before the fence; agree it, then add --stop-legacy-workers" "" "--stop-legacy-workers"
  fi
  local c settings="" bak="$SD/values.yaml.before-legacy-workers"
  for c in $comps; do
    [[ "$c" =~ ^[a-z0-9-]+$ ]] || die "unexpected component name '$c' in 08 --check output"
    settings="$settings${settings:+,}[[\"sessions-pipeline\",\"worker\",\"components\",\"$c\",\"replicas\"],\"0\",true]"
  done
  [[ -f "$bak" ]] || cp "$VALUES" "$bak"
  set_values "[$settings]" || die "could not write the replicas into VALUES (copy: $bak); edit VALUES by hand"
  ok "VALUES: sessions-pipeline.worker.components.{$(tr ' ' ',' <<<"$comps")}.replicas: 0 (before: $bak)"
  local rc; set +e; child 03-install.sh; rc=$?; set -e
  (( rc == 0 )) || warn "03-install.sh exited $rc: read its table above (UNKNOWN rows for the IAM simulator and S3 are expected)"
  erase_check >/dev/null
  comps="$(legacy_active)"
  if (( STOP_INDEXER && ! STOP_LEGACY )); then
    ! grep -qw hoopdb-indexer <<<"$comps" || stop "after 03, 08 --check still lists hoopdb-indexer running" legacy-workers
    if [[ -n "$comps" ]]; then
      warn "hoopdb-indexer is scaled to zero; legacy worker components still run: $comps. 08 --stage fence refuses while they do."
      result legacy-workers "hoopdb-indexer scaled to zero; STOPPED: $comps run"
      pause "legacy worker components ($comps) must be scaled to zero before the fence; agree it, then add --stop-legacy-workers" "" "--stop-legacy-workers"
    fi
    mark legacy-workers "hoopdb-indexer scaled to zero"; result legacy-workers "hoopdb-indexer scaled to zero (VALUES + 03)"; return 0
  fi
  [[ -z "$comps" ]] || stop "after 03, 08 --check still lists legacy worker components running: $comps" legacy-workers
  mark legacy-workers "scaled to zero"; result legacy-workers "scaled to zero (VALUES + 03)"
}

# --- session erase stages (08) ----------------------------------------------------------
step_erase() {
  # A resumed run (--from erase) skips the legacy-workers step: decide the mode again here.
  (( STOP_LEGACY )) || ! fence_aware_capable || export ERASE_FENCE_AWARE_WORKERS=1
  say_step "operator session erase (08-session-erase.sh, one stage per run)"
  if (( DRY )); then info "WOULD run 08 --check, then each stage it names in order (fence, bytes, api) until all three are on, stopping on any refusal"; result erase "would run"; return 0; fi
  local last="" ran="" rc
  for _ in 1 2 3 4 5; do
    erase_check
    (( CHECK_RC == 0 )) || stop "08 --check reports FAIL (half-configured or drifted; above). Send its output to Agent Relay support if unclear" erase
    case "$NEXT_STAGE" in
      "") ok "all three erase stages are on"; mark erase "all stages on"; result erase "all on${ran:+ (ran:$ran)}"; return 0 ;;
      fence|bytes|api) ;;
      *) stop "08 --check named no next stage (above)" erase ;;
    esac
    [[ "$NEXT_STAGE" != "$last" ]] || stop "08 --stage $last finished, but --check still names it next (a rollout not finished? above)" erase
    info "next: --stage $NEXT_STAGE"
    set +e; child 08-session-erase.sh --stage "$NEXT_STAGE"; rc=$?; set -e
    if (( rc != 0 )); then
      result erase "STOPPED at --stage $NEXT_STAGE${ran:+ (ran:$ran)}"
      stop "08-session-erase.sh --stage $NEXT_STAGE refused or failed (exit $rc; its reasons and fixes are above, nothing changed if it refused)" erase
    fi
    last="$NEXT_STAGE"; ran="$ran $NEXT_STAGE"
  done
  stop "08 kept naming stages after five runs" erase
}

# --- verify (07) --------------------------------------------------------------------------
VERIFY_RC=0
step_verify() {
  say_step "verify (07-verify.sh)"
  if (( DRY )); then info "WOULD run: bash 07-verify.sh ${EDGE[*]:-}"; result verify "would run"; return 0; fi
  set +e; child 07-verify.sh ${EDGE[@]+"${EDGE[@]}"}; VERIFY_RC=$?; set -e
  if (( VERIFY_RC == 0 )); then mark verify "07 passed"; result verify "07 passed"; else result verify "07 exited $VERIFY_RC"; fi
}

for s in snapshot upgrade eraser-role opensearch legacy-workers erase verify; do
  if skip_from "$s"; then result "$s" "skipped (--from $FROM)"; continue; fi
  case "$s" in
    snapshot) step_snapshot ;;
    upgrade) step_upgrade ;;
    eraser-role) step_eraser_role ;;
    opensearch) step_opensearch ;;
    legacy-workers) step_legacy ;;
    erase) step_erase ;;
    verify) step_verify ;;
  esac
done

summary
if (( DRY )); then info "DRY RUN: nothing changed."; exit 0; fi
printf '\n\033[1m=== Still to do, by people\033[0m\n'
info "1. An organization owner opens the dashboard's Policies page, chooses \"Automatically upload new"
info "   sessions\" (only new sessions) and SAVES it. Until it is saved the organization has no start time"
info "   for the 'session predates the policy' check. It is an app setting only an owner can save."
info "2. Reinstall the desktop app on every machine from the customer-profile build of $TO."
info "3. Move the Secret backups in $STATE_DIR/backups/ into your secret store, then delete the laptop copies."
info "State and records: $SD"
(( VERIFY_RC == 0 )) || { printf '\nSTOPPED: 07-verify.sh exited %s (above). Fix it, then rerun: bash update.sh %s --from verify\n' "$VERIFY_RC" "$TO" >&2; exit 1; }
info "RESULT: PASS. $RELEASE runs $TO; session erase is on."
