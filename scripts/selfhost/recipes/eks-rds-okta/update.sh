#!/usr/bin/env bash
# update.sh  CHANGES THE INSTALL. Sent to an install as update-MM-DD-YY.sh, the date in
#   UPDATE_SCRIPT_DATE below (bash update-MM-DD-YY.sh --version prints it and the kit commit). The whole upgrade of an existing EKS + RDS +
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
#                 target chart with the capture-policy keys AND no Deployment of the release runs an
#                 image older than the target's). Target chart but older images (VALUES pinned them,
#                 since fixed): 09 runs again at the same release (a repair: it reruns 03). Older images
#                 VALUES pins under UPDATE_ALLOW_STALE_PINS=yes stay skipped, with a loud warning.
#                 09 asks again to confirm the snapshot.
#                 When 02 --check finds the indexer/reader OpenSearch roles MISSING something the
#                 target needs, 09 adds it (02 --no-eraser, additive) after its questions and before
#                 anything else changes (UPGRADE_REPAIR_ROLES=yes, set here; =no keeps 09's stop)
#   eraser-role   the session eraser's own IAM role (never the ingest writer's). By default: prints the
#                 three policies 08 --print-iam-policy gives (also written to eraser-iam-policy.json
#                 next to env.sh) and pauses for the ARN of the role the AWS admin creates from them
#                 (ERASER_ROLE_ARN=<arn> or the prompt). With --create-eraser-role (needs IAM rights):
#                 creates or updates the role itself, idempotently, and says what it changed.
#                 Either way it then checks the role with read-only IAM calls where this login may,
#                 and records the ARN in env.sh (ERASER_ROLE_ARN, ERASE_AWS_ROLE_ARN)
#   opensearch    02-opensearch-roles.sh with that ARN (skipped when 02 already recorded the mapping,
#                 or the domain has no fine-grained access control)
#   legacy-workers  the fence refuses while legacy worker components run (hoopdb-indexer, referee,
#                 bob-costas run by default). When the target chart lists fence-capable worker images
#                 (global.operatorSessionErase.fenceCapableWorkerDigests, helm show values), bob-costas
#                 and referee keep running (summaries and status stay on; 08 --stage fence turns their
#                 erase fence on) and only hoopdb-indexer goes to replicas 0 (the searchIndexer enqueues
#                 its jobs); no pause. A running session-brief must be verified by 08 --check from its
#                 live state (fence, image, readiness); otherwise it pauses here. Older charts: stops and explains, unless --stop-legacy-workers: then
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
#   --stop-legacy-indexer             scale only sessions-pipeline.worker.components.hoopdb-indexer to 0 (VALUES + 03)
#   --fix-pins                        set the target's digest in VALUES in place of each stale pin (see
#                                     Image checks), then carry on; also makes the upgrade step move
#                                     workloads UPDATE_ALLOW_STALE_PINS=yes kept
#   --snapshot                        create the RDS snapshot instead of asking for one
#                                     (RDS_INSTANCE_ID=<id> if RDS_HOST is not an instance endpoint)
#   --version                         print this script's date and recipe kit commit, then exit
#
# Image checks (read the target's release-manifest.json, as 09 does):
#   before 09     VALUES must not pin an image older than the target release ships: a pin whose
#                 repository's last path segment names a release image (relay-control, a mirror's
#                 .../relay-control, ...) and whose digest is not the release's stops the update
#                 (03 rewrites the release's own GHCR pins itself; a mirror keeps the digest, so
#                 mirror the new digest first). --fix-pins instead backs VALUES up under the state
#                 folder and replaces exactly those digests with the release's on the same lines (the
#                 repository is kept; for a mirror it warns that the mirror must hold the new digest);
#                 --dry-run with it prints each change. If 09 then does not finish (declined, refused,
#                 failed) and Helm has no new revision, VALUES is put back. Digests in a qualification list
#                 (global.operatorSessionErase.fenceCapableWorkerDigests, fenceCapableBriefDigests) and in comments are not pins:
#                 never reported or changed. UPDATE_ALLOW_STALE_PINS=yes keeps them on purpose
#   upgrade       the release's Deployments/StatefulSets are compared with the same images: one on
#                 an older digest makes the upgrade step rerun (above), unless kept
#   verify        after 07 passes, every running pod of the release that runs a release image
#                 must run the release's digest (imageID); otherwise verify fails. A pod on a digest
#                 kept by UPDATE_ALLOW_STALE_PINS=yes is not a failure and not a pass: verify lists it
#                 as KEPT, and the run ends "RESULT: NOT A PASS: KEPT OLD IMAGES" with the next step, exit 4
# Postgres images (the release's database server) are never compared, rewritten or re-applied.
#
# Never: --reset-databases (no step passes it), IAM changes without --create-eraser-role,
# the ingest writer's role as the eraser, a password in argv.
# Exit: 0 done, 1 a step failed (fix it, rerun), 3 paused for a person (the
# message says what to provide; rerun the same command), 4 done but workloads KEPT on images
# older than the release's (UPDATE_ALLOW_STALE_PINS=yes: they lack its features; the message
# gives the command that moves them). Every confirmation the
# numbered scripts ask still comes up (UPGRADE_CONFIRM=yes / ERASE_CONFIRM=yes
# answer them, as for 09 and 08; UPDATE_ACCEPT_CHECK=yes accepts a 09 CHECK result;
# RDS_SNAPSHOT_CONFIRMED=<id> confirms a snapshot this login can't describe).
# State: $STATE_DIR/update/<namespace>-<release>-<install hash>/<version>/ (private,
# as 08 and 09 require).
if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 3 ]; then echo "ERROR: run this with bash: bash update.sh <version>" >&2; exit 1; fi
set -euo pipefail
umask 077
# The date this script was cut for an install; the customer-facing copy is named from it
# (update-MM-DD-YY.sh; scripts/package-customer-handoff.sh writes that copy).
UPDATE_SCRIPT_DATE="2026-12-12"
IFS=- read -r _y _m _d <<<"$UPDATE_SCRIPT_DATE"; UPDATE_SCRIPT_NAME="update-$_m-$_d-${_y:2}.sh"
ARG_ERASER_ROLE_ARN="${ERASER_ROLE_ARN:-${ERASE_AWS_ROLE_ARN:-}}"
ORIG_ARGS=("$@")
_die0() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
usage() { awk 'NR > 1 && /^if \[ -z / { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//'; }

# The recipe scripts this file runs: public repo, one commit, and the SHA-256
# of each file there.
# KIT_COMMIT is main 7e671e20, so the kit's 08 and 02 carry the eraser s3:GetObject (#750),
# cluster scroll for the eraser and indexer (#754, #755) and the eraser KMS grant on SSE-KMS
# buckets (#745), and lib.sh and 09 carry #765. It was 413e68a3, a PR commit that predates
# all of them: with it, --create-eraser-role wrote a policy without them and the eraser role
# check (check_role) compared against the same stale policy.
# scripts/package-customer-handoff.sh build --mode release refuses a KIT_COMMIT
# that is not an ancestor of the packaged revision. To move it, recompute the pins:
#   for f in $(sed -n "/^kit_pins() { cat <<'PINS'$/,/^PINS$/p" update.sh | sed '1d;$d' | awk '{print $2}'); do
#     printf '%s  %s\n' "$(git show <commit>:scripts/selfhost/recipes/eks-rds-okta/$f | shasum -a 256 | cut -d' ' -f1)" "$f"; done
# tests/update.sh checks every pin against that commit. The SHA-256 values
# below stay valid if those eight files land unchanged.
KIT_REPO_RAW="${UPDATE_KIT_RAW:-https://raw.githubusercontent.com/AgentWorkforce/infra}"
KIT_COMMIT="7e671e20e1ad97b2ba3c1b23c80f861b47219dd1"
KIT_PATH="scripts/selfhost/recipes/eks-rds-okta"
kit_pins() { cat <<'PINS'
03225b5ea02b084907c595bd73aec426840081b8efaffff765b4a8134231f66f  lib.sh
096ceb64a1f6311c7744ee26d55854b9c40a62a667788be2da57a4f8dbe85113  redact.py
dc7f52068c8cb17b56cab76c1795488b7e873708faa7ee0a37a810e94a331ff7  vendor/SHA256SUMS
2c3e88fc28f0f15ee5645bdb344617e2a53433a395419c36733cec992b380cc2  02-opensearch-roles.sh
9d7e86dacbd8e0bf82d72be946d58dc71825a1519fede9de98f77541ed545115  03-install.sh
536765492b6319d1866c8e3231b77761d27a341757f75a5b8559ed16a95353e7  07-verify.sh
a37212bdd8b5406100f1a847b789e393946a9c9b895c469c1874c2db361c406b  08-session-erase.sh
144a7d057d1eeb72ea0c491dbb431334e1268bee6ccba3970cfce8fafc94c44d  09-upgrade.sh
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
STOP_INDEXER=0; FIX_PINS=0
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
    --stop-legacy-indexer) STOP_INDEXER=1 ;;
    --fix-pins) FIX_PINS=1 ;;
    --enforce-capture-policy) CAP=enforce ;;
    --capture-policy) [[ $# -ge 2 ]] || _die0 "--capture-policy needs report or enforce"; CAP="$2"; shift ;;
    --capture-policy=*) CAP="${1#--capture-policy=}" ;;
    --no-edge) EDGE=(--no-edge) ;;
    --reset-databases) _die0 "update.sh never resets databases (a 03-install.sh decision for an install with nothing stored)" ;;
    -h|--help) usage; exit 0 ;;
    --version) printf '%s (%s), recipe kit %s\n' "$UPDATE_SCRIPT_NAME" "$UPDATE_SCRIPT_DATE" "${KIT_COMMIT:0:12}"; exit 0 ;;
    -*) _die0 "unknown option $1 (bash update.sh --help)" ;;
    *) [[ -z "$TO_ARG" ]] || _die0 "one target version"; TO_ARG="$1" ;;
  esac
  shift
done
[[ -z "$TO_ARG" ]] || TO="$TO_ARG"
[[ -n "$TO" ]] || { usage; _die0 "say which release: bash update.sh <version> (or TARGET_VERSION=<version>), e.g. 2026.12.6"; }
[[ "$TO" =~ ^[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,3}$ ]] || _die0 "$TO is not a release version (like 2026.12.6)"
[[ "$CAP" == report || "$CAP" == enforce ]] || _die0 "--capture-policy is report or enforce, not $CAP"
if [[ -n "$FROM" ]]; then
  _ok=0; for _s in $STEPS; do [[ "$FROM" == "$_s" ]] && _ok=1; done
  (( _ok )) || _die0 "--from: no step '$FROM' (one of: $STEPS)"
fi
# RDS-managed master secrets are named rds!db-<uuid> / rds!cluster-<uuid>: "!" is part of the name.
if [[ -n "${RDS_ADMIN_SECRET_ARN:-}" ]]; then
  [[ "$RDS_ADMIN_SECRET_ARN" =~ ^arn:(aws|aws-us-gov|aws-cn):secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:[A-Za-z0-9/_+=.@!-]+$ ]] \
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
printf '==> %s (%s), recipe kit %s\n' "$UPDATE_SCRIPT_NAME" "$UPDATE_SCRIPT_DATE" "${KIT_COMMIT:0:12}"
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
# Chart done = env.sh names the target, Helm runs the chart env.sh pins (deployed),
# and the deployed values carry the capture-policy mode on both keys.
chart_done() {
  [[ "${RELEASE_VERSION:-}" == "$TO" ]] || return 1
  read_release || return 1
  [[ "$H_STATUS" == deployed && "$H_CHART" == "${CHART_VERSION:-${HELM_CHART_VERSION:-}}" ]] || return 1
  local v; v="$(helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" get values "$RELEASE" -o json 2>/dev/null)" || return 1
  [[ "$(jq -r --arg m "$CAP" '(.["sessions-pipeline"].ingestEdge.capturePolicyUploads == $m) and (.["relay-control"].capturePolicyUploads == $m)' <<<"$v" 2>/dev/null)" == true ]]
}
# The release's Deployments and StatefulSets against the target's images (release-manifest.json
# .images, matched by the repository's last path segment as stale_pins and verify do; postgres
# never). Sets DEPLOY_OLD (workloads on another digest: the upgrade step re-applies the release)
# and DEPLOY_KEPT (ones on a digest VALUES pins while UPDATE_ALLOW_STALE_PINS=yes keeps it, unless
# --fix-pins). Can't tell (manifest or kubectl unreadable): both empty, said once; verify still checks.
DEPLOY_OLD=""; DEPLOY_KEPT=""; DEPLOY_SAID=""
deploy_images() {
  DEPLOY_OLD=""; DEPLOY_KEPT=""
  local rel objs keep="" out
  if ! rel="$(release_images)"; then
    [[ -n "$DEPLOY_SAID" ]] || warn "can't read $TO's release-manifest.json: the Deployments' images not compared with it (verify compares the pods)"
    DEPLOY_SAID=1; return 0
  fi
  if ! objs="$(k get deployments,statefulsets -l "app.kubernetes.io/instance=$RELEASE" -o json 2>/dev/null)"; then
    [[ -n "$DEPLOY_SAID" ]] || warn "can't list the release's Deployments (kubectl get deployments): their images not compared with $TO's (verify compares the pods)"
    DEPLOY_SAID=1; return 0
  fi
  if [[ "${UPDATE_ALLOW_STALE_PINS:-}" == yes ]] && (( ! FIX_PINS )); then
    keep="$(kept_pins)"
  fi
  out="$(REL="$rel" KEEP="$keep" python3 -I -c "$IMG_PY"'
import json, sys
keep = {tuple(l.split()) for l in os.environ["KEEP"].splitlines() if len(l.split()) == 2}   # (image, digest)
for o in json.load(sys.stdin).get("items") or []:
    spec = ((o.get("spec") or {}).get("template") or {}).get("spec") or {}
    for c in (spec.get("containers") or []) + (spec.get("initContainers") or []):
        ref = c.get("image", "")
        b = base(ref)
        if b not in rel:
            continue
        m = re.search(r"@(sha256:[0-9a-f]{64})$", ref)
        d = m.group(1) if m else ""
        if d in rel[b]:
            continue
        print("%s %s/%s/%s %s@%s" % ("KEPT" if (b, d) in keep else "OLD", o.get("kind", "?"), (o.get("metadata") or {}).get("name", "?"), c.get("name"), b, d[7:19] if d else "<no digest>"))
' <<<"$objs")" || { [[ -n "$DEPLOY_SAID" ]] || warn "can't read the release's Deployments: their images not compared with $TO's"; DEPLOY_SAID=1; return 0; }
  DEPLOY_OLD="$(sed -n 's/^OLD //p' <<<"$out")"; DEPLOY_KEPT="$(sed -n 's/^KEPT //p' <<<"$out")"
}
# Done = the chart is done and no Deployment runs an image older than the target's, except
# ones UPDATE_ALLOW_STALE_PINS=yes keeps (DEPLOY_KEPT; the upgrade step says so loudly).
upgrade_done() {
  DEPLOY_OLD=""; DEPLOY_KEPT=""
  chart_done || return 1
  deploy_images
  [[ -z "$DEPLOY_OLD" ]]
}
n_lines() { grep -c . <<<"$1" || true; }
one_line() { paste -sd';' - <<<"$1" | sed 's/;/; /g'; }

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

# --- the target release's images (release-manifest.json, the file 09 reads) ------------
RELEASE_DOWNLOAD="${UPDATE_RELEASE_DOWNLOAD:-https://github.com/AgentWorkforce/infra/releases/download}"
PINS_RAW="${UPDATE_PINS_RAW:-https://raw.githubusercontent.com/AgentWorkforce/infra}"
REL_MAN=""
release_images() { # -> "repository digest" lines for the target release; 1 when unreadable
  # cached as a file: most callers run in $(...), where a variable set here would be lost
  if [[ -z "$REL_MAN" ]]; then
    local f="$_PRIV/release-manifest-$TO.json"
    if [[ ! -s "$f" ]]; then
      curl -fsSL --max-time 60 "$RELEASE_DOWNLOAD/agent-relay-$TO/release-manifest.json" -o "$f.part" 2>/dev/null || { rm -f "$f.part"; return 1; }
      mv "$f.part" "$f"
    fi
    REL_MAN="$f"
  fi
  jq -er '[.images[]? | .ref | select(test("^[^@ ]+@sha256:[0-9a-f]{64}$")) | sub("@"; " ")] | if length == 0 then error("no images") else .[] end' "$REL_MAN" 2>/dev/null
}
# Python: REL ("repository digest" lines) keyed by the repository's last path segment, so a
# mirror (123.dkr.ecr.../agentworkforce/relay-control) is compared with the GHCR image.
# A postgres image (the release's database server, e.g. .../postgresql) is never compared,
# rewritten or re-applied: the upgrade does not move a database server.
# shellcheck disable=SC2016  # Python source
IMG_PY='
import os, re
rel = {}
relrepo = {}
for l in os.environ["REL"].splitlines():
    repo, dig = l.split()
    b = repo.rsplit("/", 1)[-1]
    if "postgres" in b:
        continue
    rel.setdefault(b, set()).add(dig)
    relrepo.setdefault(b, set()).add(repo)
def base(ref):
    ref = ref.split("@", 1)[0]
    last = ref.rsplit("/", 1)[-1]
    return last.split(":", 1)[0]
'
# "REWRITE|STALE repository old-digest release-digest line origin(release|mirror) n-release-digests"
# for each pin in VALUES older than the target's; 1 (said why, on stderr) when it can't tell.
pins_scan() {
  local rel rw
  if ! rel="$(release_images)"; then
    warn "can't read $TO's release-manifest.json: VALUES image pins not compared (09 refuses an unpublished release)" >&2; return 1
  fi
  # the repositories 03 (configure-rds.sh) rewrites to the release digest in VALUES itself
  rw=""
  if curl -fsSL --max-time 60 "$PINS_RAW/agent-relay-$TO/releases/agent-relay-$TO/pins.json" -o "$_PRIV/pins-$TO.json" 2>/dev/null; then
    rw="$(jq -r '.pins[]?.repository' "$_PRIV/pins-$TO.json" 2>/dev/null || true)"
  fi
  REL="$rel" REWRITE="$rw" python3 -I -c "$IMG_PY"'
import sys
lines = open(sys.argv[1]).read().split("\n")
# The digests 03 rewrites itself: configure-rds.sh'"'"'s own rule, byte for byte (an UNQUOTED
# "repository: <pin repo>" line, then the first sha256 on it or the next two lines).
rewritten = set()
for repo in os.environ["REWRITE"].split():
    for i, line in enumerate(lines):
        if re.search(r"repository:\s*" + re.escape(repo) + r"\b", line):
            for j in range(i, min(i + 3, len(lines))):
                if re.search(r"sha256:[0-9a-f]{64}", lines[j]):
                    rewritten.add(j)
                    break
def emit(repo, dig, j):
    b = base(repo)
    if b not in rel or dig in rel[b] or j in policy:
        return
    name = repo.split("@", 1)[0]
    head, _, last = name.rpartition("/")
    name = (head + "/" if head else "") + last.split(":", 1)[0]
    origin = "release" if name in relrepo[b] else "mirror"
    print("REWRITE" if j in rewritten else "STALE", repo, dig, sorted(rel[b])[0], j + 1, origin, len(rel[b]))
code = [re.split(r"(^|\s)#", l, maxsplit=1)[0] for l in lines]
# Lines inside a qualification list (global.operatorSessionErase.fenceCapableWorkerDigests and
# fenceCapableBriefDigests) are not workload pins: never reported, never rewritten by --fix-pins.
policy = set()
stack = []
for i, c in enumerate(code):
    if not c.strip():
        continue
    ind = len(c) - len(c.lstrip())
    body = c.lstrip()
    km = None if body.startswith("- ") else re.match(r"([A-Za-z0-9_.-]+|\"[^\"]+\")\s*:(\s|$)", body)
    if km:
        while stack and stack[-1][0] >= ind:
            stack.pop()
        stack.append((ind, km.group(1).strip("\"")))
    else:
        while stack and stack[-1][0] > ind:
            stack.pop()
    if any(k in ("fenceCapableWorkerDigests", "fenceCapableBriefDigests") for _, k in stack):
        policy.add(i)
def indent(c):
    m = re.match(r"^(\s*(?:-\s+)*)\S", c)
    return len(m.group(1)) if m else None
for i, c in enumerate(code):
    for m in re.finditer(r"([A-Za-z0-9][A-Za-z0-9._/:-]*)@(sha256:[0-9a-f]{64})", c):
        emit(m.group(1), m.group(2), i)
    m = re.search(r"(?:^|[\s{,])repository:\s*[\"\x27]?([^\s,\"\x27}]+)", c)
    if not m:
        continue
    d = re.search(r"digest:\s*[\"\x27]?(sha256:[0-9a-f]{64})", c)   # flow style: same line
    if d:
        emit(m.group(1), d.group(1), i); continue
    # block style: the digest key of the same mapping, before or after, comments and
    # blank lines skipped (a sibling key has the same indent; a parent key ends the mapping)
    ind = indent(c)
    found = None
    dre = r"\s*(?:-\s+)?digest:\s*[\"\x27]?(sha256:[0-9a-f]{64})"
    j = i + 1
    while j < len(code) and found is None:
        k = indent(code[j])
        if k is not None:
            if k < ind or (k == ind and code[j].lstrip().startswith("- ")):
                break
            d = re.match(dre, code[j]) if k == ind else None
            if d:
                found = (d.group(1), j)
        j += 1
    j = i - 1
    while j >= 0 and found is None and not c.lstrip().startswith("- "):
        k = indent(code[j])
        if k is not None:
            if k < ind:
                break
            d = re.match(dre, code[j]) if k == ind else None
            if d:
                found = (d.group(1), j)
            if k == ind and code[j].lstrip().startswith("- "):
                break
        j -= 1
    if found:
        emit(m.group(1), found[0], found[1])
' "$VALUES" || { warn "could not read the image pins in VALUES ($VALUES): not compared" >&2; return 1; }
}
# "image digest" for each older pin VALUES sets (the same pins stale_pins reads: no comment, no
# qualification list), so UPDATE_ALLOW_STALE_PINS=yes keeps exactly what VALUES pins for that image.
kept_pins() { pins_scan 2>/dev/null | while read -r _ r d _; do printf '%s %s\n' "$(base_name "$r")" "$d"; done; }
base_name() { local n="${1%%@*}"; n="${n##*/}"; printf '%s' "${n%%:*}"; }
# --fix-pins: put the release's digest in place of each stale one, on the line that pins it. Digest
# only: the repository (a mirror's too) is kept. A copy of VALUES is kept under $SD first.
fix_pins() { # STALE lines from pins_scan
  local spec="" n_fix=0 r d w n o c bak
  while read -r _ r d w n o c; do
    [[ -n "${r:-}" ]] || continue
    if [[ "$c" != 1 ]]; then warn "VALUES line $n: $TO ships $c digests of ${r##*/}: --fix-pins leaves it; set the right one by hand"; continue; fi
    [[ "$o" != mirror ]] || warn "VALUES line $n: ${r%%@*} is a mirror: --fix-pins keeps that repository and sets only $TO's digest ${w:7:12}. The mirror must hold $w (copy it there first), or the pods can't pull it"
    if (( DRY )); then info "WOULD set VALUES line $n: ${r##*/}@${d:7:12} -> ${w:7:12} (--fix-pins)"
    else info "VALUES line $n: ${r##*/}@${d:7:12} -> ${w:7:12}"; fi
    spec="$spec$n $d $w"$'\n'; n_fix=$((n_fix + 1))
  done <<<"$1"
  if (( DRY )); then (( n_fix == 0 )) || info "WOULD keep a copy of VALUES under $SD first"; return 0; fi
  (( n_fix )) || return 0
  bak="$SD/values.yaml.before-fix-pins"; [[ ! -e "$bak" ]] || bak="$bak.$(date -u +%Y%m%dT%H%M%SZ)"
  cp -p "$VALUES" "$bak" || die "could not copy VALUES to $bak; VALUES unchanged"
  FIX="$spec" python3 -I - "$VALUES" <<'PY' || die "could not set the digests in VALUES ($VALUES; copy: $bak)"
import os, re, sys
p = sys.argv[1]
lines = open(p).read().split("\n")
for l in os.environ["FIX"].split("\n"):
    if not l.strip():
        continue
    n, old, new = l.split()
    i = int(n) - 1
    # the setting only, as pins_scan read it: a trailing comment is kept as it is
    m = re.search(r"(^|\s)#", lines[i])
    cut = m.start() if m else len(lines[i])
    setting, comment = lines[i][:cut], lines[i][cut:]
    if setting.count(old) != 1:
        sys.exit("line %s does not hold %s once" % (n, old))
    lines[i] = setting.replace(old, new) + comment
open(p, "w").write("\n".join(lines))
PY
  ok "VALUES: $n_fix stale digest(s) set to $TO's (--fix-pins; before: $bak)"
  FIXED_BAK="$bak"; FIXED_COPY="$(private_tmp)"; cp -p "$VALUES" "$FIXED_COPY"
}
# 09 did not finish (it declined, refused or failed): when Helm has no new revision (nothing was
# applied), put VALUES back as it was before --fix-pins, so it matches what Helm still runs. When
# Helm has a new revision, VALUES keeps the digests it now runs (a later 03/06 must not put the old
# ones back); the copy is named for a deliberate rollback. 09 copied VALUES only after the edit,
# so its rollback steps name the edited copy: the original is $FIXED_BAK.
FIXED_BAK=""; FIXED_COPY=""; PRE09_REV=""
undo_fix_pins() {
  [[ -n "$FIXED_BAK" ]] || return 0
  local why=""
  if ! read_release; then why="Helm history can't be read now, so whether 09 applied a revision is unknown"
  elif [[ -z "$PRE09_REV" || "$H_REV" != "$PRE09_REV" ]]; then why="Helm has a new revision since 09 started ($H_REV; was ${PRE09_REV:-unknown})"; fi
  if [[ -n "$why" ]]; then
    warn "$why: VALUES keeps $TO's digests from --fix-pins, as Helm may run them now."
    warn "If you follow 09's rollback steps above, use $FIXED_BAK as VALUES (09's copy already has $TO's digests)"
    return 0
  fi
  if cmp -s "$VALUES" "$FIXED_COPY" || cmp -s "$VALUES" "$FIXED_BAK"; then
    if cp -p "$FIXED_BAK" "$VALUES" && cmp -s "$FIXED_BAK" "$VALUES"; then
      warn "VALUES restored from $FIXED_BAK: the --fix-pins change is undone (09 did not finish; Helm still at revision $H_REV)"
    else warn "COULD NOT RESTORE VALUES: do it by hand: cp '$FIXED_BAK' '$VALUES'"; fi
  else
    warn "09 changed VALUES after --fix-pins: not restored. VALUES before --fix-pins: $FIXED_BAK"
    warn "If you follow 09's rollback steps above, use $FIXED_BAK as VALUES (09's copy already has $TO's digests)"
  fi
}
stale_pins() { # VALUES pins against the target release; --fix-pins sets the release's digests
  local out stale r d w n
  out="$(pins_scan)" || return 0
  while read -r _ r d w n _; do
    [[ -n "${r:-}" ]] && info "VALUES line $n pins $r@${d:7:12}; 03 sets $TO's ${w:7:12} there itself"
  done < <(grep '^REWRITE ' <<<"$out" || true)
  stale="$(grep '^STALE ' <<<"$out" || true)"
  if [[ -z "$stale" ]]; then ok "VALUES pins no image older than $TO's (release-manifest.json)"; return 0; fi
  while read -r _ r d w n _; do
    warn "VALUES line $n pins $r@${d:7:12}, but $TO ships ${w:7:12}: Helm would keep running the old image"
  done <<<"$stale"
  if (( FIX_PINS )); then
    fix_pins "$stale"
    if (( DRY )); then info "WOULD carry on with those digests in VALUES"; return 0; fi
    out="$(pins_scan)" || return 0
    stale="$(grep '^STALE ' <<<"$out" || true)"
    if [[ -z "$stale" ]]; then ok "VALUES pins no image older than $TO's now"; return 0; fi
    warn "--fix-pins left $(grep -c . <<<"$stale") stale pin(s) (above): set them by hand"
  fi
  info "Mirror $TO's digests (bash 09-upgrade.sh lists them; release-manifest.json .images) and set them in"
  info "VALUES, then rerun. A registry mirror keeps the digest: only the repository differs."
  (( FIX_PINS )) || info "Or rerun with --fix-pins: it sets $TO's digest on each line above (digest only; a copy of VALUES is kept)."
  if (( DRY )); then info "WOULD stop here (stale image pins)"; return 0; fi
  if [[ "${UPDATE_ALLOW_STALE_PINS:-}" == yes ]]; then warn "UPDATE_ALLOW_STALE_PINS=yes: keeping the pins above (those workloads stay on older images, without $TO's features; a RESULT: PASS from 09 below covers the chart only)"; return 0; fi
  stop "VALUES pins images older than $TO's (above); nothing changed. --fix-pins sets $TO's digests there (a mirror must hold them); UPDATE_ALLOW_STALE_PINS=yes keeps the old ones on purpose" upgrade
}
# The running pods of the release against the target release's digests. Prints what differs
# ("" = all match); 1 when it can't tell.
# A container matches when the digest its pod spec pins (what the kubelet pulled; the chart
# pins every image by digest) or the runtime's imageID is the release's. A runtime may report
# the platform manifest or the config digest as imageID, so the spec pin is read first.
# With UPDATE_ALLOW_STALE_PINS=yes, a digest VALUES pins is accepted too (printed as KEPT).
running_mismatch() {
  local rel pods keep=""
  rel="$(release_images)" || { echo "can't read $TO's release-manifest.json"; return 1; }
  pods="$(k get pods -l "app.kubernetes.io/instance=$RELEASE" -o json 2>/dev/null)" || { echo "can't list the release's pods (kubectl get pods)"; return 1; }
  [[ "${UPDATE_ALLOW_STALE_PINS:-}" != yes ]] || keep="$(kept_pins)"
  REL="$rel" KEEP="$keep" python3 -I -c "$IMG_PY"'
import json, sys
keep = {tuple(l.split()) for l in os.environ["KEEP"].splitlines() if len(l.split()) == 2}   # (image, digest)
try:
    items = json.load(sys.stdin)["items"]
except Exception:
    print("can not read the pod list"); sys.exit(1)
def dig(ref):
    m = re.search(r"@(sha256:[0-9a-f]{64})$", ref or "")
    return m.group(1) if m else ""
seen = 0
for p in items:
    if (p.get("status") or {}).get("phase") != "Running":
        continue
    spec = {}
    for c in ((p.get("spec") or {}).get("containers") or []) + ((p.get("spec") or {}).get("initContainers") or []):
        spec[c.get("name")] = c.get("image", "")
    st = p.get("status") or {}
    for cs in (st.get("containerStatuses") or []) + (st.get("initContainerStatuses") or []):
        ref = spec.get(cs.get("name")) or cs.get("image", "")
        b = base(ref)
        if b not in rel:
            continue
        seen += 1
        m = re.search(r"sha256:[0-9a-f]{64}$", cs.get("imageID", ""))
        got = [d for d in (dig(ref), m.group(0) if m else "") if d]
        if any(d in rel[b] for d in got):
            continue
        name = "%s/%s" % (p["metadata"]["name"], cs.get("name"))
        shown = got[0][7:19] if got else "<no digest>"
        if any((b, d) in keep for d in got):
            print("KEPT %s runs %s@%s (kept: UPDATE_ALLOW_STALE_PINS=yes), not %s" % (name, b, shown, sorted(rel[b])[0][7:19]))
        else:
            print("%s runs %s@%s, not %s" % (name, b, shown, sorted(rel[b])[0][7:19]))
if not seen:
    print("no running pod of the release runs a release image"); sys.exit(1)
' <<<"$pods"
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
    ok "Helm runs $TO (chart $H_CHART, revision $H_REV) with capturePolicyUploads: $CAP"
    if [[ -n "$DEPLOY_KEPT" ]]; then
      local nk; nk="$(n_lines "$DEPLOY_KEPT")"
      warn "!!! $nk workload(s) of $RELEASE run images OLDER than $TO's, kept by UPDATE_ALLOW_STALE_PINS=yes."
      warn "!!! They do NOT have $TO's features or fixes:"
      while IFS= read -r l; do [[ -z "$l" ]] || warn "!!!   $l (VALUES pins it)"; done <<<"$DEPLOY_KEPT"
      warn "!!! The upgrade step stays skipped while they are kept. To move them to $TO: rerun with --fix-pins"
      warn "!!! (sets $TO's digests in VALUES, a copy kept; a mirror must hold them first), or set them in VALUES yourself"
      warn "!!! and drop UPDATE_ALLOW_STALE_PINS=yes; the upgrade step then re-applies $TO."
      mark upgrade "chart on $TO; $nk workload(s) kept on older images"
      result upgrade "skipped: chart on $TO, but $nk workload(s) KEPT on older images (UPDATE_ALLOW_STALE_PINS=yes)"; return 0
    fi
    mark upgrade "already on $TO"; result upgrade "skipped (already on $TO)"; return 0
  fi
  local repair=""
  if [[ -n "$DEPLOY_OLD" ]]; then
    repair="$DEPLOY_OLD"
    warn "Helm runs $TO's chart (${H_CHART}), but $(n_lines "$repair") workload(s) run images older than $TO ships:"
    while IFS= read -r l; do [[ -z "$l" ]] || warn "  $l"; done <<<"$repair"
    info "Re-applying $TO: 09 at the same release reruns 03 (a repair) with VALUES as it is now."
  fi
  stale_pins
  local args=("$TO")
  if [[ "$CAP" == enforce ]]; then args+=(--enforce-capture-policy); else args+=(--capture-policy "$CAP"); fi
  args+=(${EDGE[@]+"${EDGE[@]}"})
  if (( DRY )); then
    info "WOULD run: bash 09-upgrade.sh ${args[*]}"
    [[ "${UPGRADE_REPAIR_ROLES:-yes}" != yes ]] \
      || info "  (with UPGRADE_REPAIR_ROLES=yes: if 02 --check finds the indexer/reader OpenSearch roles missing something $TO needs, 09 ADDS it with 02 --no-eraser after its questions)"
    result upgrade "would run${repair:+ (re-apply $TO: workloads on older images)}"; return 0
  fi
  # UPGRADE_REPAIR_ROLES=yes: when 02 --check finds the indexer/reader roles only MISSING
  # something the target needs (2026.12.x added indices:admin/analyze), 09 adds it with
  # 02 --no-eraser after its questions, before anything else changes (additive: other
  # grants are kept; a filtered or reserved role is refused). UPGRADE_REPAIR_ROLES=no in
  # the environment keeps 09's stop-and-explain.
  PRE09_REV=""; read_release && PRE09_REV="$H_REV"
  local rc; set +e; UPGRADE_REPAIR_ROLES="${UPGRADE_REPAIR_ROLES:-yes}" child 09-upgrade.sh "${args[@]}"; rc=$?; set -e
  reload_env
  case "$rc" in
    0) ;;
    2) warn "09 ended CHECK: the chart is deployed and 07 passed, but 03 exited non-zero (read its table above;"
       warn "only UNKNOWN rows for the IAM simulator or S3 are expected)."
       echo "$HOME_KIT/evidence (latest *-03-install-*)" > "$SD/upgrade.check"
       accept_check ;;
    *) undo_fix_pins
       stop "09-upgrade.sh exited $rc (its RESULT and rollback steps are above)" upgrade ;;
  esac
  [[ -z "$FIXED_BAK" ]] || info "To roll this back, VALUES before --fix-pins is $FIXED_BAK (09's rollback copy already has $TO's digests)"
  chart_done || stop "after 09, Helm does not run $TO with capturePolicyUploads: $CAP (helm history; bash 09-upgrade.sh --help)" upgrade
  upgrade_done || stop "after 09, $(n_lines "$DEPLOY_OLD") workload(s) still run images older than $TO's: $(one_line "$DEPLOY_OLD"). VALUES (or an extra values file) still sets them: set $TO's digests (release-manifest.json .images) or rerun with --fix-pins" upgrade
  local how="upgraded to $TO (chart $H_CHART)"
  [[ -z "$repair" ]] || how="re-applied $TO (chart $H_CHART): $(n_lines "$repair") workload(s) moved to $TO's images"
  if [[ -n "$DEPLOY_KEPT" ]]; then
    # 09 checks the chart and 07; its RESULT line above does not know about the kept pins.
    how="$how; $(n_lines "$DEPLOY_KEPT") workload(s) KEPT on older images (UPDATE_ALLOW_STALE_PINS=yes)"
    warn "!!! 09's RESULT above covers the chart and 07 only: it is NOT a pass for the images."
    warn "!!! $(n_lines "$DEPLOY_KEPT") workload(s) still run images OLDER than $TO's (UPDATE_ALLOW_STALE_PINS=yes), without its features:"
    while IFS= read -r l; do [[ -z "$l" ]] || warn "!!!   $l (VALUES pins it)"; done <<<"$DEPLOY_KEPT"
  fi
  mark upgrade "$how"; result upgrade "$how"
}

# --- eraser role (IAM by the AWS admin; checked read-only here) ------------------
# check_role ARN: OK/NO/WARN lines from read-only IAM calls against the policy 08 prints.
check_role() {
  local arn="$1" name="${1##*/}" dir; dir="$(mktemp -d "$_PRIV/role.XXXXXX")"
  ERASE_AWS_ROLE_ARN="$arn" child 08-session-erase.sh --print-iam-policy > "$dir/want.json" 2>"$dir/notes" || { echo "WARN 08 --print-iam-policy failed: can't compare the role with the expected policy"; return 0; }
  jq -e . "$dir/want.json" >/dev/null 2>&1 || { echo "WARN 08 --print-iam-policy printed no JSON: can't compare the role"; return 0; }
  # an undecided KMS key: the expected policy has no KMS statement, so say the comparison leaves KMS out
  grep -q "KMS statement could not be decided" "$dir/notes" 2>/dev/null \
    && echo "WARN the bucket's KMS key could not be decided with this login ($(sed -n 's/^NOTE the KMS statement could not be decided: \(.*\)\. The policy above has none\.$/\1/p' "$dir/notes" | head -n1)): kms:GenerateDataKey/kms:Decrypt NOT checked on $name"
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
  # ERASE_KMS_STRICT=1: the inline policy below REPLACES the role's, so an undecided KMS key (the
  # bucket's encryption unreadable with this login) stops here instead of dropping a KMS grant.
  { ERASE_KMS_STRICT=1 child 08-session-erase.sh --print-iam-policy > "$d/want.json" 2>"$err" && jq -e .eraserRoleTrust "$d/want.json" >/dev/null 2>&1; } \
    || stop "08 --print-iam-policy failed ($(head -c 600 "$err")): can't build the role; nothing changed in IAM" eraser-role
  # its notes (the bucket's KMS key and the key policy the AWS admin must check) go to the operator
  [[ ! -s "$err" ]] || sed 's/^/      /' "$err" >&2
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
  trust="$(jq -c '.eraserRoleTrust' "$want")"; perms="$(jq -c '.eraserRolePermissions' "$want")"
  istmt="$(jq -c '{Version: "2012-10-17", Statement: [.ingestRoleStatement]}' "$want")"
  [[ "$(jq '.eraserRolePermissions.Statement | length' "$want")" -gt 0 ]] || stop "08 printed no eraser permissions (no S3 bucket or search backend?)" eraser-role
  info "creating/updating $arn (trust: $ingest may AssumeRole + TagSession)"
  if aws iam get-role --role-name "$name" --output json > "$d/role.json" 2>"$err"; then
    # The very role env.sh names (path included), and one this install owns.
    [[ "$(jq -r '.Role.Arn' "$d/role.json")" == "$arn" ]] \
      || stop "a role named $name already exists as $(jq -r '.Role.Arn' "$d/role.json"), not $arn: use that ARN (ERASER_ROLE_ARN) or another ERASER_ROLE_NAME; nothing changed in IAM" eraser-role
    local owner; owner="$(jq -r '[.Role.Tags[]? | select(.Key == "agent-relay-install") | .Value] | first // ""' "$d/role.json")"
    if [[ -n "$owner" && "$owner" != "$INSTALL_ID" ]]; then
      stop "role $name belongs to another install ($owner, tag agent-relay-install): changing it would break that install's erase. Use another ERASER_ROLE_NAME; nothing changed in IAM" eraser-role
    elif [[ -z "$owner" ]]; then
      (( explicit )) || stop "role $name exists but was not made by update.sh for this install (no agent-relay-install tag): name it explicitly (ERASER_ROLE_ARN or ERASER_ROLE_NAME) to adopt it; nothing changed in IAM" eraser-role
      aws iam tag-role --role-name "$name" --tags "Key=agent-relay-install,Value=$INSTALL_ID" 2>"$err" \
        || stop "aws iam tag-role failed: $(head -c 300 "$err")" eraser-role
      ok "role $name adopted for this install: TAGGED agent-relay-install=$INSTALL_ID"
    fi
    if same_doc "$(jq -c '.Role.AssumeRolePolicyDocument' "$d/role.json")" "$trust"; then ok "role $name exists; trust policy unchanged"
    else aws iam update-assume-role-policy --role-name "$name" --policy-document "$trust" >/dev/null 2>"$err" \
           || stop "aws iam update-assume-role-policy failed: $(head -c 300 "$err")" eraser-role
         ok "role $name exists; UPDATED its trust policy to eraserRoleTrust"; fi
  elif grep -q NoSuchEntity "$err"; then
    aws iam create-role --role-name "$name" --path "$path" --assume-role-policy-document "$trust" \
        --description "Agent Relay operator session eraser (assumed by the ingest Pod Identity role)" \
        --tags Key=app.kubernetes.io/part-of,Value=agent-relay Key=created-by,Value=update.sh "Key=agent-relay-install,Value=$INSTALL_ID" \
        --output json > "$d/new.json" 2>"$err" \
      || stop "aws iam create-role failed: $(head -c 300 "$err")" eraser-role
    [[ "$(jq -r '.Role.Arn' "$d/new.json")" == "$arn" ]] || stop "IAM created $(jq -r '.Role.Arn' "$d/new.json"), not $arn (path?): set ERASER_ROLE_ARN to it and rerun" eraser-role
    ok "CREATED role $arn with trust policy eraserRoleTrust (tag agent-relay-install=$INSTALL_ID)"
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
step_eraser_role() {
  say_step "eraser IAM role$( ((CREATE_ROLE)) && echo " (--create-eraser-role)" || echo " (created by the AWS admin)")"
  local explicit=1
  # Fence-aware workers: 08 --print-iam-policy then lists their permissions too (summary sentinels,
  # bucket settings), so the role created or checked here has them before the fence turns them on.
  if (( ! STOP_LEGACY )) && fence_aware_capable; then
    export ERASE_FENCE_AWARE_WORKERS=1; info "fence-capable worker images: the eraser role gets the fence-aware permissions"
  fi
  if (( CREATE_ROLE )) && [[ -z "$ERASER_ROLE_ARN" ]]; then
    # the account of this login (preflight read it); the partition from the region. The
    # default name is this install's own (one role per install, even in a shared account).
    local acct p; acct="$(jq -r '.Account' <<<"$ID")"; p=aws
    case "$AWS_REGION" in us-gov-*) p=aws-us-gov ;; cn-*) p=aws-cn ;; esac
    [[ -n "${ERASER_ROLE_NAME:-}" ]] || explicit=0
    ERASER_ROLE_ARN="arn:$p:iam::$acct:role/${ERASER_ROLE_NAME:-agent-relay-eraser-$INSTALL_HASH}"
  fi
  if [[ -z "$ERASER_ROLE_ARN" ]]; then
    if (( DRY )); then info "WOULD write the eraser IAM policy (08 --print-iam-policy) to $POLICY_FILE and pause for the role ARN"; result eraser-role "would pause for the ARN"; return 0; fi
    # stdout is the policy (one JSON document); 08's notes on stderr (the bucket's KMS key, a
    # KMS statement to add by hand) are shown to the operator, never saved into the policy file
    local perr; perr="$(private_tmp)"
    if ! { child 08-session-erase.sh --print-iam-policy > "$POLICY_FILE.part" 2>"$perr" && jq -e . "$POLICY_FILE.part" >/dev/null 2>&1; }; then
      cat "$POLICY_FILE.part" "$perr" >&2; rm -f "$POLICY_FILE.part"; stop "08 --print-iam-policy failed (above)" eraser-role
    fi
    mv "$POLICY_FILE.part" "$POLICY_FILE"
    info "The session eraser needs its own IAM role (never the ingest writer's). The policies are in $POLICY_FILE:"
    jq . "$POLICY_FILE" | sed 's/^/      /'
    info "  eraserRolePermissions  the role's permission policy"
    info "  eraserRoleTrust        its trust policy (the ingest Pod Identity role may AssumeRole + TagSession)"
    info "  ingestRoleStatement    add to the ingest Pod Identity role (its Resource is the new role's ARN)"
    info "  opensearchFgac*        what the opensearch step (02-opensearch-roles.sh) applies; nothing to do by hand"
    if [[ -s "$perr" ]]; then info "08 notes for the AWS admin (not in $POLICY_FILE):"; sed 's/^/      /' "$perr"; fi
    info "Either the AWS admin creates the role from that file and you rerun with ERASER_ROLE_ARN=<its ARN>,"
    info "or, with IAM rights, rerun with --create-eraser-role and this script creates it (name: ERASER_ROLE_NAME,"
    info "default agent-relay-eraser-$INSTALL_HASH, this install's own)."
    ask "Eraser role ARN, once it exists (empty to stop here):"; ERASER_ROLE_ARN="$REPLY"
    [[ -n "$ERASER_ROLE_ARN" ]] || pause "create the eraser role from $POLICY_FILE (AWS admin), or rerun with --create-eraser-role" "ERASER_ROLE_ARN=<arn>"
  fi
  [[ "$ERASER_ROLE_ARN" =~ $ROLE_ARN_RE ]] || die "ERASER_ROLE_ARN '$ERASER_ROLE_ARN' is not an IAM role ARN (arn:aws:iam::<account>:role/<name>)"
  # Never the writer (or another runtime) identity: the eraser is its own role.
  local r k; k="$(cut -d: -f5 <<<"$ERASER_ROLE_ARN"):${ERASER_ROLE_ARN##*/}"
  for r in "${ERASE_INGEST_ROLE_ARN:-}" "${INDEXER_ROLE_ARN:-}" "${READER_ROLE_ARN:-}"; do
    if [[ -z "$r" ]] || placeholder "$r"; then continue; fi
    [[ "$(cut -d: -f5 <<<"$r"):${r##*/}" != "$k" ]] || die "ERASER_ROLE_ARN $ERASER_ROLE_ARN is a runtime role of this install ($r): the eraser needs its own dedicated role"
  done
  if (( DRY )); then
    (( CREATE_ROLE )) && info "WOULD create or update role $ERASER_ROLE_ARN: trust (eraserRoleTrust), inline policy $ROLE_POLICY_NAME (eraserRolePermissions), and inline policy $INGEST_POLICY_NAME (ingestRoleStatement) on the ingest role"
    info "WOULD check role $ERASER_ROLE_ARN (read-only IAM) and record it in env.sh as ERASER_ROLE_ARN and ERASE_AWS_ROLE_ARN"
    result eraser-role "would $( ((CREATE_ROLE)) && echo "create/update" || echo check) $ERASER_ROLE_ARN"; return 0
  fi
  # A generated default name is saved in env.sh only once IAM shows the role is absent or already
  # this install's: a saved ARN counts as explicit on the next run, so it must never name a role
  # that this run refused to adopt.
  if (( CREATE_ROLE && ! explicit )); then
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
  mark eraser-role "$ERASER_ROLE_ARN"; result eraser-role "$( ((CREATE_ROLE)) && echo "created/updated " )$ERASER_ROLE_ARN"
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
# Read once per chart version (one helm show values, one render); the steps reuse the answer.
# Captured first, then grepped: a pipe into grep -q could SIGPIPE helm and fail under pipefail.
# Capable only when the images the target chart RENDERS with VALUES for the ingest edge and the
# fence-aware workers (a mirror registry or global.imageRegistry included) are all in the list
# (VALUES' own fenceCapableWorkerDigests if it sets one, else the chart's). A listed digest the
# install does not run (a mirrored repository) is the old path, said once (FAC_WHY), not an 08 refusal.
FAC_CV=""; FAC=1; FAC_WHY=""; FAC_SAID=""
# fac_list FILE...: global.operatorSessionErase.fenceCapableWorkerDigests as Helm merges the files
# (in order, the last file that sets the key wins). Only an active key counts, never a comment.
fac_list() {
  python3 -I - "$@" <<'PY'
import re, sys
REF = re.compile(r"[A-Za-z0-9._/:-]+@sha256:[0-9a-f]{64}")
want = None
for path in sys.argv[1:]:
    try: lines = open(path).read().split("\n")
    except OSError: continue
    stack = []   # (indent, key) of the open block maps
    for i, line in enumerate(lines):
        body = line.split(" #")[0].rstrip() if not line.lstrip().startswith("#") else ""
        if not body.strip(): continue
        ind = len(body) - len(body.lstrip())
        m = re.match(r"^\s*([A-Za-z0-9_.-]+|\"[^\"]+\")\s*:(.*)$", body)
        if not m or body.lstrip().startswith("- "): continue
        while stack and stack[-1][0] >= ind: stack.pop()
        key, rest = m.group(1).strip('"'), m.group(2).strip()
        path_keys = [k for _, k in stack] + [key]
        if path_keys == ["global", "operatorSessionErase", "fenceCapableWorkerDigests"]:
            refs = REF.findall(rest) if rest else []
            if not rest:
                for nxt in lines[i + 1:]:
                    if not nxt.strip() or nxt.lstrip().startswith("#"): continue
                    if len(nxt) - len(nxt.lstrip()) <= ind and not nxt.lstrip().startswith("- "): break
                    item = nxt.split(" #")[0].strip()
                    if not item.startswith("- "): break
                    refs += REF.findall(item)
            want = refs
        if not rest: stack.append((ind, key))
for r in sorted(set(want or [])): print(r)
PY
}
# The ingest-edge and referee/bob-costas images the target chart renders with this install's values.
faw_rendered_images() { # chart-version
  local d args=() f kv=()
  d="$(mktemp -d "$_PRIV/faw-chart.XXXXXX")"
  helm pull "$HELM_CHART" --version "$1" --untar --untardir "$d" >/dev/null 2>"$d/err" || { echo "helm pull failed: $(head -c 160 "$d/err")" >&2; return 1; }
  for f in ${HELM_EXTRA_VALUES:-}; do
    if [[ -f "$f" ]]; then args+=(-f "$f"); elif [[ -f "$d/agent-relay/${f#charts/agent-relay/}" ]]; then args+=(-f "$d/agent-relay/${f#charts/agent-relay/}"); fi
  done
  args+=(-f "$VALUES")
  [[ -s "$STATE_DIR/hoopdb-layout-values.yaml" ]] && args+=(-f "$STATE_DIR/hoopdb-layout-values.yaml")
  [[ -s "$STATE_DIR/desktop-feed/values.json" ]] && args+=(-f "$STATE_DIR/desktop-feed/values.json")
  placeholder "${ADMIN_EMAIL:-}" || args+=(--set-string "relay-control.bootstrap.adminEmail=$ADMIN_EMAIL")
  kv=("$(kubectl --context "$KUBE_CONTEXT" version -o json 2>/dev/null | jq -r '.serverVersion.gitVersion // empty' 2>/dev/null | sed -E 's/^(v[0-9]+\.[0-9]+\.[0-9]+).*/\1/' || true)")
  [[ -n "${kv[0]}" ]] && args+=(--kube-version "${kv[0]}")
  helm template "$RELEASE" "$d/agent-relay" -n "$NAMESPACE" "${args[@]}" > "$d/out.yaml" 2>"$d/err" \
    || { echo "helm template failed: $(grep -m1 -i error "$d/err" | head -c 200)" >&2; return 1; }
  # the list from the same files, in the same order (chart defaults first)
  local files=("$d/agent-relay/values.yaml") n
  for (( n = 0; n < ${#args[@]}; n++ )); do [[ "${args[n]}" == -f ]] && files+=("${args[n+1]}"); done
  fac_list "${files[@]}" | sed 's/^/LIST /'
  python3 -I - "$d/out.yaml" <<'PY'
import re, sys
want = re.compile(r"^(ingest-edge|referee|bob-costas|session-status-worker|session-summary-worker)$")
for doc in re.split(r"(?m)^---\s*$", open(sys.argv[1]).read()):
    if not re.search(r"(?m)^kind:\s*Deployment\s*$", doc): continue
    comp = re.search(r"(?m)^\s+app\.kubernetes\.io/component:\s*\"?([^\"\s]+)", doc)
    name = re.search(r"(?m)^  name:\s*\"?([^\"\s]+)", doc)
    if not ((comp and want.match(comp.group(1))) or (name and name.group(1).endswith("ingest-edge"))): continue
    img = re.search(r"(?m)^\s+(?:- )?image:\s*\"?([^\"\s]+)", doc)
    if img: print("IMG " + img.group(1))
PY
}
fence_aware_capable() {
  local cv="${CHART_VERSION:-${HELM_CHART_VERSION:-}}" vals list imgs i miss="" err out
  [[ -n "$cv" ]] || return 1
  if [[ "$FAC_CV" != "$cv" ]]; then
    FAC_CV="$cv"; FAC=1; FAC_WHY=""; FAC_SAID=""
    vals="$(private_tmp)"; helm show values "$HELM_CHART" --version "$cv" > "$vals" 2>/dev/null || : > "$vals"
    list="$(fac_list "$vals")"
    [[ -n "$list" ]] || return "$FAC"   # an older chart: no fence-aware workers (no message)
    # The pinned kit's 08 must run fence-aware workers and the worker transition itself.
    # Its worker-transition inputs must be final (WT_FINAL=1): with WT_FINAL=0 its fence stage
    # can't select the transition, so the erase could not go past the fence.
    if ! grep -q 'ERASE_FENCE_AWARE_WORKERS' "$KIT/08-session-erase.sh" 2>/dev/null \
       || ! grep -qE '^WT_FUNCTION=' "$KIT/08-session-erase.sh" 2>/dev/null; then
      FAC_WHY="the pinned recipe kit's 08-session-erase.sh (commit ${KIT_COMMIT:0:12}) has no fence-aware workers or worker transition; an update.sh that pins a kit with them takes this path"
    elif ! grep -qE '^WT_FINAL=1([[:space:]]|$)' "$KIT/08-session-erase.sh" 2>/dev/null; then
      FAC_WHY="the pinned recipe kit's 08-session-erase.sh (commit ${KIT_COMMIT:0:12}) has provisional worker-transition inputs (WT_FINAL is not 1); an update.sh that pins a kit with final inputs takes this path"
    fi
    err="$(private_tmp)"
    if [[ -n "$FAC_WHY" ]]; then :
    elif ! out="$(faw_rendered_images "$cv" 2>"$err")"; then
      FAC_WHY="can't render chart $cv with VALUES to compare its worker images with fenceCapableWorkerDigests ($(head -c 200 "$err"))"
    elif imgs="$(sed -n 's/^IMG //p' <<<"$out" | sort -u)"; [[ -z "$imgs" ]]; then
      FAC_WHY="chart $cv rendered with VALUES has no ingest-edge or referee/bob-costas Deployment image to compare with fenceCapableWorkerDigests"
    else
      list="$(sed -n 's/^LIST //p' <<<"$out")"   # as Helm merges it: chart, extra values, VALUES, overlay
      for i in $imgs; do grep -qxF "$i" <<<"$list" || miss="$miss $i"; done
      if [[ -z "$miss" ]]; then FAC=0
      else FAC_WHY="the ingest edge and fence-aware workers would run${miss}, which is not in global.operatorSessionErase.fenceCapableWorkerDigests ($(tr '\n' ' ' <<<"$list" | sed 's/ *$//')). A mirrored registry: if it is the same qualified digest, add that reference to the list (VALUES or an extra values file) and rerun"; fi
    fi
  fi
  if (( FAC )) && [[ -n "$FAC_WHY" && -z "$FAC_SAID" ]]; then FAC_SAID=1; warn "fence-aware workers not used: $FAC_WHY. Taking the path without them (legacy workers stop before the fence)."; fi
  return "$FAC"
}
step_legacy_fence_aware() { # comps: the running legacy components
  # 08 --check lists session-brief only when its live state does not prove every fence condition
  # (a verified one is not in comps). It never counts as fence-aware here: 08 says what is missing.
  if [[ " $1 " == *" session-brief "* ]]; then
    warn "session-brief runs and 08 --check could not verify it beside the erase (its lines above name what is missing)."
    sed -nE 's/^ *(TODO|FAIL) +(session-brief is not verified .*)$/    \2/p' "$CHECK_OUT" | tail -n1
    result legacy-workers "STOPPED: session-brief is not verified beside the erase"
    pause "session-brief must be verified by 08 --check or scaled to zero before the fence: fix what it names, or set sessions-pipeline.worker.components.session-brief.replicas: 0 in VALUES and run 03-install.sh" "" ""
  fi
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
# compatibleReceiptReaders (08's fence-aware fence): update.sh never answers 08's question.
# 08 proves it from the cluster (every relay-control and relay-webapp Deployment rolled out on the
# attested receipt-reader digests); otherwise it asks the operator (a terminal, or
# ERASE_RECEIPT_READERS_CONFIRMED=yes). A target version is not proof of the deployed readers.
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
VERIFY_RC=0; VERIFY_WHY=""; VERIFY_KEPT=""
step_verify() {
  say_step "verify (07-verify.sh)"
  if (( DRY )); then info "WOULD run: bash 07-verify.sh ${EDGE[*]:-}"; result verify "would run"; return 0; fi
  set +e; child 07-verify.sh ${EDGE[@]+"${EDGE[@]}"}; VERIFY_RC=$?; set -e
  if (( VERIFY_RC != 0 )); then result verify "07 exited $VERIFY_RC"; return 0; fi
  # The pods run what the release ships (07 checks health, not which build answers).
  local diff rc kept; set +e; diff="$(running_mismatch)"; rc=$?; set -e
  kept="$(grep '^KEPT ' <<<"$diff" || true)"; diff="$(grep -v '^KEPT ' <<<"$diff" || true)"
  while IFS= read -r l; do [[ -z "$l" ]] || warn "${l#KEPT }"; done <<<"$kept"
  if (( rc != 0 )) || [[ -n "$diff" ]]; then
    while IFS= read -r l; do [[ -z "$l" ]] || printf '    FAIL  %s\n' "$l"; done <<<"$diff"
    VERIFY_RC=1; VERIFY_WHY="the running pods are not on $TO's image digests (above)"
    result verify "07 passed; FAIL: pods not on $TO's digests"; return 0
  fi
  if [[ -n "$kept" ]]; then
    # Not "on $TO's digests": these run an older release's images, without its features.
    local list; list="$(sed -E 's/^KEPT ([^ ]+) runs ([^ ]+) .*$/\1 (\2)/' <<<"$kept" | paste -sd';' - | sed 's/;/; /g')"
    VERIFY_KEPT="$(n_lines "$kept") workload(s) KEPT on older images (UPDATE_ALLOW_STALE_PINS=yes): $list"
    warn "every other running pod of $RELEASE that runs a $TO image runs $TO's digest; $VERIFY_KEPT"
    mark verify "07 passed; $VERIFY_KEPT"; result verify "07 passed; $VERIFY_KEPT"; return 0
  fi
  ok "every running pod of $RELEASE that runs a $TO image runs $TO's digest"
  mark verify "07 passed, digests match"; result verify "07 passed, pods on $TO's digests"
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
(( VERIFY_RC == 0 )) || { printf '\nSTOPPED: %s. Fix it, then rerun: %s\n' "${VERIFY_WHY:-07-verify.sh exited $VERIFY_RC (above)}" "$(rerun_cmd --from verify)" >&2; exit 1; }
if [[ -n "$VERIFY_KEPT" ]]; then
  # Exit 4, not 0: the install answers, but these workloads lack the release's features.
  printf '\nRESULT: NOT A PASS: KEPT OLD IMAGES. %s runs chart %s of %s, but %s.\n' "$RELEASE" "${H_CHART:-?}" "$TO" "$VERIFY_KEPT" >&2
  printf '%s\n' "Those workloads do not have $TO's features or fixes." >&2
  printf 'NEXT: set %s\n' "$TO's digests in VALUES and drop UPDATE_ALLOW_STALE_PINS=yes (environment or env.sh). --fix-pins does the VALUES part (a copy is kept; a registry mirror must hold the new digests first), and the upgrade step then re-applies $TO:" >&2
  printf '      %s\n' "$(rerun_cmd --fix-pins)" >&2
  exit 4
fi
info "RESULT: PASS. $RELEASE runs $TO; session erase is on."
