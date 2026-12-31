#!/usr/bin/env bash
# Plan, apply or roll back an environment's Helm releases from CI. Runs inside the CodeBuild jobs of
# terraform/modules/aws/ci-deploy (see docs/selfhost-ci-deploy.md), from an unpacked deploy bundle:
#
#   <bundle>/infra/   this repository at the environment's pinned ref (charts, this script)
#   <bundle>/env/     the environment: deploy.json, values files, allow-drop.txt, replace-orphans.txt, plan-rbac.yaml
#
#   ci-deploy.sh plan     <bundle>   diff every release against what is live; refuse an unlisted drop
#   ci-deploy.sh apply    <bundle>   the same checks, then snapshot, upgrade, job and health checks
#   ci-deploy.sh rollback <bundle>   helm rollback ROLLBACK_RELEASE to ROLLBACK_REVISION, then health checks
#
# Environment: REPORT_DIR (reports, uploaded by the job), RUN_ID. apply: EXPECT_REVISIONS
# ("release=revision ..." from the reviewed plan; the apply refuses if anything was upgraded since).
# apply with no changes does nothing unless FORCE_UPGRADE=1 (every release) or FORCE_UPGRADE_RELEASE=<name>
# (that release only, which must be in deploy.json). CI_DEPLOY_KEEP_SNAPSHOT=1 tags the apply's RDS snapshot
# agent-relay/keep=true, so the pruning of old snapshots (snapshot.keep) never deletes it. Secret values are never printed.
# CI_DEPLOY_JOBS (default 6) caps the release plans and Secret reads and writes that run at once; 1 runs them in turn.
set -euo pipefail

MODE=${1:?usage: ci-deploy.sh plan|apply|rollback <bundle>}
B=$(cd "${2:?bundle dir}" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
CFG="$B/env/deploy.json"
REPORT_DIR=${REPORT_DIR:-$B/report}
RUN_ID=${RUN_ID:-local}
mkdir -p "$REPORT_DIR"
# Live release state (values, manifests with Secrets) and dry-run renders stay here, never in the report.
# Stop and wait for any plan or secret worker before removing $WORK: a worker that creates a file while rm runs makes
# rm fail and leave the rest, rendered releases with Secrets included. The || true parts keep the trap going.
WORK=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null || true; wait || true; rm -rf "$WORK"' EXIT
# worker_log: a parallel worker logs to its own file, which the main shell appends to log.txt in a fixed order.
# Set only inside a worker (never from the caller's environment).
worker_log=""
log(){ printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" | tee -a "${worker_log:-$REPORT_DIR/log.txt}" >&2; }
die(){ log "ERROR: $*"; exit 1; }
# CI_DEPLOY_JOBS: how many release plans or Secret reads and writes run at once (default 6; 1 runs them one by one).
JOBS=${CI_DEPLOY_JOBS:-6}
[[ "$JOBS" =~ ^[1-9][0-9]?$ ]] || die "CI_DEPLOY_JOBS must be a number from 1 to 99"
# throttle: wait until fewer than $JOBS background workers are running.
# wait -n (bash 4.3+) returns when any job ends; where it is missing, poll.
throttle(){ while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n 2>/dev/null || sleep 0.1; done; }

[ -f "$CFG" ] || die "missing env/deploy.json"
jq -e '.releases | length > 0' "$CFG" >/dev/null || die "deploy.json: no releases"
case "$MODE" in plan|apply|rollback) ;; *) die "unknown mode $MODE" ;; esac

# Paths in deploy.json are relative to the bundle root and must stay inside it.
inside(){ local p; p=$(realpath -m "$B/$1"); [[ "$p" == "$B/"* ]] || die "path escapes the bundle: $1"; printf '%s' "$p"; }
# Checked here, in the main shell: inside() also runs in subshells, where die cannot stop the script.
while IFS= read -r p; do inside "$p" >/dev/null; done < <(jq -r '.releases[] | .chart, .values[]' "$CFG")
[ -z "$(jq -r '.releases[] | select(.chart == null or .namespace == null or .values == null) | .name' "$CFG")" ] ||
  die "deploy.json: every release needs name, namespace, chart and values"
# snapshot.keep (RDS): how many of this deploy's unprotected manual snapshots remain after an apply's snapshot.
# Unset or null means 30; anything else (false included, which // would turn into the default) must be valid.
# At most 1000 (the default RDS quota is 100): a huge number would overflow the bash arithmetic below.
jq -e '.snapshot.keep? | . == null or (type == "number" and . == floor and . >= 5 and . <= 1000)' "$CFG" >/dev/null ||
  die "deploy.json: snapshot.keep must be an integer from 5 to 1000"

cutover=""
if jq -e 'has("controlCutover")' "$CFG" >/dev/null; then
  cutover=$(jq -er '.controlCutover.release | select(type == "string" and length > 0)' "$CFG")
  [ "$MODE" != rollback ] || die "exclusive Control cutover: rollback needs a separate compatibility review"
fi
control_guard(){
  local phase=$1; shift
  python3 "$HERE/ci_control_cutover.py" "$phase" "$CFG" "$WORK" "$REPORT_DIR" "$RUN_ID" "$@"
}

releases(){ jq -r '.releases[].name' "$CFG"; }
# orphans <release>: the "<namespace>/<name>" Jobs replace-orphans.txt lists for this release. A listed Job exists
# without Helm ownership (made outside Helm) under a name the release now renders; the apply deletes it, only if
# it is still unowned and finished, so the upgrade re-creates it. Lines: job <release> <ns>/<name>  # why, who
orphans(){ local f="$B/env/replace-orphans.txt"; [ -f "$f" ] || return 0; sed 's/#.*//' "$f" | awk -v r="$1" '$1 == "job" && $2 == r { print $3 }'; }

replace_orphans(){ # <release> <namespace>: delete the orphan Jobs the plan reported for this release
  local r=$1 key ns name job="$WORK/orphan-job.json" f="$REPORT_DIR/orphans-$r.txt"
  [ -s "$f" ] || return 0
  while IFS= read -r key; do
    ns=${key%%/*}; name=${key#*/}
    kubectl get job "$name" -n "$ns" -o json --ignore-not-found > "$job" || return 1
    [ -s "$job" ] || { log "orphan $key: already gone"; continue; }
    jq -e --arg r "$r" '(.metadata.annotations["meta.helm.sh/release-name"] // "") != $r
      and ((.status.conditions // []) | any(.type == "Complete" and .status == "True"))' "$job" >/dev/null ||
      { log "orphan $key is now owned or unfinished; refusing to delete it"; return 1; }
    kubectl delete job "$name" -n "$ns" --wait=true >/dev/null || return 1
    log "orphan $key deleted (the upgrade re-creates it)"
  done < "$f"
}
rel(){ jq -r --arg n "$1" ".releases[] | select(.name == \$n) | $2" "$CFG"; }

# helm dependency build, local file:// dependencies first (sessions-pipeline before agent-relay).
declare -A BUILT=()
build_deps(){
  local chart=$1 _ repo
  [ -n "${BUILT[$chart]:-}" ] && return 0
  BUILT[$chart]=1
  [ -f "$chart/Chart.yaml" ] || die "not a chart: ${chart#"$B"/}"
  while IFS=$'\t' read -r _ repo; do
    case "$repo" in
      file://*) build_deps "$(realpath -m "$chart/${repo#file://}")" ;;
      # Not fatal, as before: helm dependency build below fails if the repository is really needed.
      http*://*) helm repo add "d$(printf %s "$repo" | cksum | cut -d' ' -f1)" "$repo" --force-update >/dev/null ||
        log "helm repo add $repo failed (not fatal; the dependency build reports a missing repository)" ;;
    esac
  done < <(python3 -c 'import sys, yaml
for d in yaml.safe_load(open(sys.argv[1])).get("dependencies") or []:
    print(d["name"] + "\t" + (d.get("repository") or ""))' "$chart/Chart.yaml")
  helm dependency build "$chart" >/dev/null || die "helm dependency build ${chart#"$B"/} failed"
}

helm_args(){ # release -> chart and values flags
  local r=$1 v
  printf '%s\0' "$(inside "$(rel "$r" .chart)")"
  printf '%s\0' --namespace "$(rel "$r" .namespace)"
  while IFS= read -r v; do printf '%s\0' -f "$(inside "$v")"; done < <(rel "$r" '.values[]')
}

live_revision(){ helm status "$1" -n "$2" -o json 2>/dev/null | jq -r '.version // empty'; }
# deployed_revision <release> <ns>: the newest revision Helm records as "deployed" (empty when none is, e.g. every
# revision since the last deployed one failed). After a failed upgrade this differs from live_revision, which is the
# newest revision of any status. Fails when the history cannot be read, so an error is never taken for "none".
deployed_revision(){
  local h
  h=$(helm history "$1" -n "$2" -o json) || return 1
  jq -r '[.[] | select(.status == "deployed") | .revision] | max // empty' <<<"$h"
}

# mark_upgrade_failed <release> <ns> <new revision> <last deployed revision> <reason>: with waitExclude, helm
# upgrade runs without --wait, so Helm records <new> as "deployed" (superseding the last deployed revision) before
# the per-workload check runs. When that check fails, record what helm --wait records on the same failure: <new>
# "failed" with the reason, and the revision that was deployed before the upgrade "deployed" again. Rewrites only
# those Helm release Secrets (sh.helm.release.v1.<r>.v<N>: the status label and info.status/description in the
# gzip+base64 payload), keeping each resourceVersion so a concurrent change makes the replace fail. With no
# revision deployed before (a first install, or only failed ones), only <new> is marked; nothing else is promoted.
mark_upgrade_failed(){
  local r=$1 ns=$2 new=$3 prev=$4 reason=$5 secrets
  secrets=$(kubectl -n "$ns" get secrets -l "owner=helm,name=$r" -o json) || return 1
  python3 -c 'import base64, gzip, json, sys
r, new, prev, reason = sys.argv[1:5]
items = json.load(sys.stdin)["items"]
def edit(rev, status, description=None):
    sec = next((s for s in items if s["metadata"].get("labels", {}).get("version") == rev), None)
    if sec is None:
        sys.exit("no Helm release Secret for %s revision %s" % (r, rev))
    rel = json.loads(gzip.decompress(base64.b64decode(base64.b64decode(sec["data"]["release"]))))
    rel["info"]["status"] = status
    if description is not None:
        rel["info"]["description"] = description
    payload = base64.b64encode(gzip.compress(json.dumps(rel).encode())).decode()
    sec["data"]["release"] = base64.b64encode(payload.encode()).decode()
    sec["metadata"]["labels"]["status"] = status
    for k in ("uid", "creationTimestamp", "managedFields"):
        sec["metadata"].pop(k, None)
    return sec
out = [edit(new, "failed", "Upgrade \"%s\" failed: %s" % (r, reason))]
if prev:
    out.append(edit(prev, "deployed"))
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": out}))' "$r" "$new" "$prev" "$reason" <<<"$secrets" |
    kubectl -n "$ns" replace -f - >/dev/null
}

# hook_failure_noop <release> <ns> <target revision>: 0 when <target> is still the release's deployed revision and
# every revision after it failed in a pre-upgrade hook. Helm runs pre-upgrade hooks before it changes any resource,
# so the live resources are still the target's, and there is nothing to roll back. One later revision that failed any
# other way (a --wait timeout, a failed post-upgrade hook) may have left its changes live, so it keeps the rollback. A helm rollback there would also
# fail: the failed revision's manifest lacks the target's completed, content-named Jobs, so Helm 3 treats them as
# new, finds them in the cluster and patches them, which Kubernetes refuses (immutable Job selector/template).
hook_failure_noop(){
  local h
  h=$(helm history "$1" -n "$2" -o json 2>/dev/null) || return 1
  jq -e --arg t "$3" '
    ($t | tonumber) as $target
    | [.[] | select(.revision > $target)] as $after
    | ($after | length) > 0
    and all($after[]; .status == "failed" and (.description // "" | test("pre-upgrade hooks failed")))
    and any(.[]; .status == "deployed" and .revision == $target)' <<<"$h" >/dev/null
}

# release_exists <release> <ns>: 0 exists, 1 not found; any other error (API down, access denied) stops the run.
release_exists(){
  local err
  if err=$(helm status "$1" -n "$2" 2>&1 >/dev/null); then return 0; fi
  [[ "$err" == *"release: not found"* ]] && return 1
  die "helm status $1 failed: $(printf '%s' "$err" | head -1)"
}

# plan_release <release>: runs in a background worker (plan_all builds every chart's dependencies first, one at a
# time, because charts share local dependencies). Writes only files named after the release.
plan_release(){
  local r=$1 ns live new args=()
  ns=$(rel "$r" .namespace)
  while IFS= read -r -d '' a; do args+=("$a"); done < <(helm_args "$r")
  # plan_all creates $live in the main shell. A worker never creates directories under $WORK: after an interrupt the
  # exit trap removes $WORK, and a worker still running must not recreate it and leave live values on disk.
  live="$WORK/live/$r"
  # Called under ||, where set -e does not apply: every step checks its own result.
  if release_exists "$r" "$ns"; then
    helm get values "$r" -n "$ns" -o json > "$live/values.json" &&
      helm get manifest "$r" -n "$ns" > "$live/manifest.yaml" &&
      helm get hooks "$r" -n "$ns" > "$live/hooks.yaml" &&
      live_revision "$r" "$ns" > "$live/revision" || { log "reading live release $r failed"; return 1; }
    cp "$live/revision" "$REPORT_DIR/revision-$r"
  fi
  # server: render with the cluster's capabilities and lookups, as the upgrade will (nothing is applied).
  new="$WORK/new-$r.json"
  if [ -z "$(orphans "$r")" ]; then
    helm upgrade --install "$r" "${args[@]}" --dry-run=server -o json > "$new" ||
      { log "rendering $r failed"; return 1; }
  else
    # Listed orphans (replace-orphans.txt) would make the dry run fail on ownership. Take ownership in the dry run
    # only (nothing is written), then refuse unless every unowned live object it would take is a listed, finished Job.
    helm upgrade --install "$r" "${args[@]}" --dry-run=server --take-ownership -o json > "$new" ||
      { log "rendering $r failed"; return 1; }
    local live_objs="$WORK/orphan-live-$r.json" kind name ons
    : > "$live_objs"
    while IFS=$'\t' read -r kind name ons; do
      kubectl get "$kind" "$name" -n "$ons" -o json --ignore-not-found >> "$live_objs" ||
        { log "reading live $kind/$name failed"; return 1; }
    done < <(python3 "$HERE/ci_deploy_orphans.py" objects "$new" "$ns")
    python3 "$HERE/ci_deploy_orphans.py" check "$r" "$live_objs" "$B/env/replace-orphans.txt" "$REPORT_DIR/orphans-$r.txt" ||
      { log "plan $r: an object exists without Helm ownership and is not a listed orphan (see above)"; return 1; }
    [ ! -s "$REPORT_DIR/orphans-$r.txt" ] || log "plan $r: the apply replaces orphan Job(s): $(tr '\n' ' ' < "$REPORT_DIR/orphans-$r.txt")"
  fi
  python3 "$HERE/ci_deploy_plan.py" "$r" "$live" "$new" "$B/env/allow-drop.txt" "$REPORT_DIR/plan"
}

plan_all(){
  local r prc refused=0 summary="$REPORT_DIR/plan.md"
  : > "$REPORT_DIR/revisions"
  {
    echo "## Plan: $(jq -r '.environment // "environment"' "$CFG") (run $RUN_ID)"
    echo
    echo "| Release | Live revision | Changes | Values +/~/- | Resources +/~/- | Refused drops |"
    echo "|---|---|---|---|---|---|"
  } > "$summary"
  # Chart dependencies one at a time, in release order: charts share local file:// dependencies, which a
  # concurrent helm dependency build would rebuild under each other.
  for r in $(releases); do build_deps "$(inside "$(rel "$r" .chart)")"; done
  # Then every release's read, render and diff in its own worker ($JOBS at a time). A worker's stdout, stderr and
  # log lines go to its own files; below they are replayed in release order, so the output keeps its order.
  local d="$WORK/plan-workers"
  mkdir -p "$d"
  for r in $(releases); do
    throttle
    mkdir -p "$WORK/live/$r"  # here, never in the worker (see plan_release)
    ( rc=0
      worker_log="$d/$r.log"; : > "$worker_log"
      log "plan $r"
      plan_release "$r" || rc=$?  # under ||, as before: set -e does not apply inside plan_release
      echo "$rc" > "$d/$r.rc"
      exit 0 ) > "$d/$r.out" 2> "$d/$r.err" &
  done
  wait
  for r in $(releases); do
    cat "$d/$r.out"; cat "$d/$r.err" >&2; cat "$d/$r.log" >> "$REPORT_DIR/log.txt"
    prc=$(cat "$d/$r.rc" 2>/dev/null || true)
    [[ "$prc" =~ ^[0-9]+$ ]] || prc=1  # no or empty rc file: the worker exited early (die, killed), a failure
    case $prc in 0) ;; 3) refused=1 ;; *) die "plan failed for $r" ;; esac
    local j="$REPORT_DIR/plan/$r.json" rev
    rev=$(cat "$REPORT_DIR/revision-$r" 2>/dev/null || echo none)
    echo "$r=$rev" >> "$REPORT_DIR/revisions"
    jq -r --arg rev "$rev" '"| \(.release) | \($rev) | \(if .no_changes then "none" else "yes" end) | " +
      "\(.values.added|length)/\(.values.changed|length)/\(.values.dropped|length) | " +
      "\(.resources.added|length)/\(.resources.changed|length)/\(.resources.dropped|length) | " +
      "\((.refused.values + .refused.resources) | if length == 0 then "none" else join(", ") end) |"' "$j" >> "$summary"
  done
  cat "$REPORT_DIR"/plan/*.diff > "$REPORT_DIR/diff.txt" 2>/dev/null || true
  jq -s 'map({(.release): (.no_changes | not)}) | add' "$REPORT_DIR"/plan/*.json > "$REPORT_DIR/changes.json"
  if [ -n "$cutover" ]; then
    jq -e --arg r "$cutover" '[to_entries[] | select(.value) | .key] == [$r]' "$REPORT_DIR/changes.json" >/dev/null ||
      die "exclusive cutover must change only its release"
    [ -z "$(orphans "$cutover")" ] || die "separate orphan replacement from exclusive cutover"
    control_guard plan >> "$summary"
  fi
  [ $refused -eq 0 ] || { log "plan REFUSED: a live value or resource would be dropped (see plan.md)"; exit 3; }
}

# snapshot_tag_verdict <run>: reads a {"TagList": [...]} answer on stdin and prints keep, ci or other. Anything but a
# TagList array of tags (invalid JSON, {}, no output, a tag that is not an object with a string Key) fails.
snapshot_tag_verdict(){
  jq -er --arg run "$1" 'if (.TagList | type) != "array" then error("no TagList array")
    elif any(.TagList[]; (.Key | ascii_downcase) == "agent-relay/keep" and
      ((.Value // "") | ascii_downcase | gsub("^\\s+|\\s+$"; "")) == "true") then "keep"
    elif any(.TagList[]; .Key == "agent-relay/run" and .Value == $run) then "ci"
    else "other" end' 2>/dev/null
}

# prune_rds_snapshots <instance> <prefix> <keep>: make room for this run's snapshot. Lists the instance's manual
# snapshots (every page). A candidate is a snapshot this CI deploy made: "available", with a creation time, its id
# exactly <prefix><run id>-<run attempt> (<prefix> is this deploy's "<name>-"; the workflow's RUN_ID is
# <run id>-<run attempt>), and tagged agent-relay/run=<that run>. Anything else (a hand-made "<name>-before-x", a
# sibling deploy's "<name>-2-<run>", an untagged copy) is never deleted. A snapshot tagged agent-relay/keep=true is
# protected (the key matched ignoring case; the value ignoring case and surrounding spaces): never deleted, not
# counted. A snapshot listed twice counts once. With <keep> or more unprotected candidates, the oldest
# (SnapshotCreateTime) are deleted until <keep>-1 remain, so <keep> remain once this run's snapshot exists. Best
# effort: a failure is logged and never fails the run (the create that follows reports the real error); a listing or
# tag read that fails or cannot be parsed stops the pruning, so nothing unchecked is deleted. Tags come from the
# TagList that describe-db-snapshots returns with each snapshot; only a snapshot listed without a TagList array costs
# a list-tags-for-resource call while counting (each AWS CLI call takes about 0.6 s on the CodeBuild host, so one per
# candidate added about 20 s to every apply at keep 30). Right before each delete, the snapshot's tags are read again
# with list-tags-for-resource, and it is deleted only if it still counts as this deploy's own and is not protected:
# a keep tag added after the listing, or a copy of a snapshot listed twice with different tags, is never deleted.
# A failed re-read skips that delete (logged); the remaining deletes go on.
prune_rds_snapshots(){
  local db=$1 prefix=$2 keep=$3 page marker="" all="$WORK/rds-snapshots.jsonl" err="$WORK/rds-prune.err"
  local id arn run listed tags verdict n i pages=0 cands=() arns=() runs=() deleted=()
  # Checked again here: a keep that is not a small integer must never reach the arithmetic (it could wrap around).
  [[ "$keep" =~ ^[0-9]{1,4}$ ]] && [ "$keep" -ge 5 ] && [ "$keep" -le 1000 ] ||
    { log "snapshot prune: keep '$keep' is not an integer from 5 to 1000, nothing deleted"; return 0; }
  : > "$all"
  while :; do
    pages=$((pages + 1))
    [ "$pages" -le 100 ] || { log "snapshot prune: more than 100 pages of snapshots of $db, nothing deleted"; return 0; }
    page=$(aws rds describe-db-snapshots --db-instance-identifier "$db" --snapshot-type manual --max-records 100 \
      --no-paginate ${marker:+--marker "$marker"} --output json 2>"$err") ||
      { log "snapshot prune: listing the manual snapshots of $db failed, nothing deleted: $(head -c 300 "$err")"; return 0; }
    [ "$(jq -r '.DBSnapshots | type' <<<"$page" 2>/dev/null)" = array ] ||
      { log "snapshot prune: unreadable listing of $db, nothing deleted"; return 0; }
    jq -c '.DBSnapshots[]' <<<"$page" >> "$all" 2>/dev/null &&
      marker=$(jq -r '.Marker // empty' <<<"$page" 2>/dev/null) ||
      { log "snapshot prune: unreadable listing of $db, nothing deleted"; return 0; }
    [ -n "$marker" ] || break
  done
  # <listed> is the listing's own {"TagList": [...]} as base64 (tag values may hold tabs or backslashes, which
  # @tsv would escape), or "-" when the listing has no TagList array for that snapshot.
  while IFS=$'\t' read -r id arn run listed; do
    [ -n "$id" ] || continue
    if [ -n "$listed" ] && [ "$listed" != - ]; then
      tags=$(base64 -d <<<"$listed" 2>/dev/null) || { log "snapshot prune: unreadable tags of $id, nothing deleted"; return 0; }
    elif ! tags=$(aws rds list-tags-for-resource --resource-name "$arn" --output json 2>"$err"); then
      log "snapshot prune: cannot read the tags of $id, nothing deleted: $(head -c 300 "$err")"; return 0
    fi
    if ! verdict=$(snapshot_tag_verdict "$run" <<<"$tags"); then
      log "snapshot prune: unreadable tags of $id, nothing deleted"; return 0
    fi
    case "$verdict" in
      keep) log "snapshot prune: $id is tagged agent-relay/keep=true (protected, not counted)" ;;
      ci) cands+=("$id"); arns+=("$arn"); runs+=("$run") ;;
      other) log "snapshot prune: $id has no agent-relay/run=$run tag: not a CI deploy snapshot, left alone" ;;
      *) log "snapshot prune: unreadable tags of $id, nothing deleted"; return 0 ;;  # e.g. empty output on jq 1.6
    esac
  done < <(jq -rs --arg p "${prefix,,}" '[.[] | select(.Status == "available"
        and ((.SnapshotCreateTime // "") | type == "string" and length > 0)
        and ((.DBSnapshotIdentifier // "") | ascii_downcase | test("^" + $p + "[0-9]+-[0-9]+$")))]
      | unique_by(.DBSnapshotIdentifier) | sort_by(.SnapshotCreateTime) | .[]
      | [.DBSnapshotIdentifier, .DBSnapshotArn, (.DBSnapshotIdentifier | ascii_downcase | ltrimstr($p)),
         (if (.TagList | type) == "array" then ({TagList} | tojson | @base64) else "-" end)] | @tsv' "$all")
  n=${#cands[@]}
  if [ "$n" -lt "$keep" ]; then log "snapshot prune: $n unprotected ${prefix}* snapshot(s), keep $keep: nothing to delete"; return 0; fi
  log "snapshot prune: $n unprotected ${prefix}* snapshot(s), keep $keep: deleting the oldest $((n - keep + 1))"
  for ((i = 0; i <= n - keep; i++)); do
    id=${cands[$i]}
    # Re-read the tags now: the listing may be stale (a keep tag added since) or have held a copy without it.
    if ! tags=$(aws rds list-tags-for-resource --resource-name "${arns[$i]}" --output json 2>"$err"); then
      log "snapshot prune: cannot re-read the tags of $id, not deleted (continuing): $(head -c 300 "$err")"; continue
    fi
    verdict=$(snapshot_tag_verdict "${runs[$i]}" <<<"$tags") || verdict=unreadable
    case "$verdict" in
      ci) ;;
      keep) log "snapshot prune: $id is now tagged agent-relay/keep=true, not deleted (continuing)"; continue ;;
      other) log "snapshot prune: $id no longer has its agent-relay/run tag, not deleted (continuing)"; continue ;;
      *) log "snapshot prune: unreadable tags of $id on re-read, not deleted (continuing)"; continue ;;
    esac
    if aws rds delete-db-snapshot --db-snapshot-identifier "$id" >/dev/null 2>"$err"; then
      log "snapshot prune: deleted $id"; deleted+=("$id")
    else
      log "snapshot prune: deleting $id failed (continuing): $(head -c 300 "$err")"
    fi
  done
  # Deletion is asynchronous: give it a bounded time (one deadline for all) to free the quota before the create.
  local deadline=$((SECONDS + ${SNAPSHOT_PRUNE_WAIT_SECONDS:-300}))
  for id in ${deleted[@]+"${deleted[@]}"}; do
    [ $((deadline - SECONDS)) -gt 0 ] &&
      timeout "$((deadline - SECONDS))" aws rds wait db-snapshot-deleted --db-snapshot-identifier "$id" 2>/dev/null ||
      log "snapshot prune: $id not confirmed deleted yet (continuing)"
  done
}

snapshot(){
  local type id
  type=$(jq -r '.snapshot.type // "none"' "$CFG")
  id="$(printf '%s' "${CI_DEPLOY_NAME:-deploy}-${RUN_ID}" | tr -c 'A-Za-z0-9-' '-' | tr -s '-' | cut -c1-63 | sed 's/-*$//')"
  case "$type" in
    none) log "snapshot: none configured"; echo "none" > "$REPORT_DIR/snapshot" ;;
    rds)
      local db keep prefix tags=("Key=agent-relay/run,Value=$RUN_ID")
      db=$(jq -r '.snapshot.instance' "$CFG"); keep=$(jq -r '(.snapshot.keep // 30) | floor' "$CFG")  # 5.0 -> 5 for the arithmetic
      # The same name as the id above ("<name>-<run>"), up to and including the dash before the run.
      prefix="$(printf '%s' "${CI_DEPLOY_NAME:-deploy}" | tr -c 'A-Za-z0-9-' '-' | tr -s '-' | sed 's/-*$//')-"
      prune_rds_snapshots "$db" "$prefix" "$keep"
      if [ "${CI_DEPLOY_KEEP_SNAPSHOT:-0}" = 1 ]; then
        tags+=("Key=agent-relay/keep,Value=true")
        log "snapshot: $id is tagged agent-relay/keep=true (CI_DEPLOY_KEEP_SNAPSHOT): never pruned"
      fi
      log "snapshot: RDS $db -> $id"
      aws rds create-db-snapshot --db-instance-identifier "$db" --db-snapshot-identifier "$id" \
        --tags "${tags[@]}" >/dev/null || die "snapshot: create-db-snapshot $id failed"
      aws rds wait db-snapshot-available --db-snapshot-identifier "$id"
      echo "rds:$id" > "$REPORT_DIR/snapshot"; log "snapshot: $id available" ;;
    pg_dump)
      # One custom-format dump per entry, streamed to S3; the URL is read from the cluster and never printed.
      local n i ns name key url dest ca
      n=$(jq '.snapshot.databases | length' "$CFG")
      [ "$n" -gt 0 ] || die "snapshot.databases is empty"
      : > "$REPORT_DIR/snapshot"
      for ((i = 0; i < n; i++)); do
        read -r name ns key < <(jq -r ".snapshot.databases[$i] | \"\(.label) \(.namespace) \(.secret)/\(.key)\"" "$CFG")
        url=$(kubectl -n "$ns" get secret "${key%%/*}" -o json | jq -r --arg k "${key#*/}" '.data[$k] // empty' | base64 -d)
        [ -n "$url" ] || die "snapshot $name: secret key ${key} is empty or missing"
        dest="s3://$CI_DEPLOY_BUCKET/snapshots/$RUN_ID/$name.dump"
        # Optional CA for sslmode=verify-full, from the ConfigMap the application itself trusts.
        unset PGSSLROOTCERT
        ca=$(jq -r ".snapshot.databases[$i].ca // empty | \"\\(.configMap)/\\(.key)\"" "$CFG")
        if [ -n "$ca" ]; then
          kubectl -n "$ns" get configmap "${ca%%/*}" -o json | jq -j --arg k "${ca#*/}" '.data[$k] // empty' > "$WORK/pg-ca-$name.crt"
          [ -s "$WORK/pg-ca-$name.crt" ] || die "snapshot $name: CA ConfigMap $ca is empty or missing"
          export PGSSLROOTCERT="$WORK/pg-ca-$name.crt"
          # libpq prefers a URL sslrootcert (often a pod-only path) over PGSSLROOTCERT: point it at this CA.
          url=$(printf '%s' "$url" | python3 -c 'import os, sys, urllib.parse as u
p = u.urlsplit(sys.stdin.read())
q = [(k, v) for k, v in u.parse_qsl(p.query, keep_blank_values=True) if k != "sslrootcert"]
if len(q) != len(u.parse_qsl(p.query, keep_blank_values=True)):
    q.append(("sslrootcert", os.environ["PGSSLROOTCERT"]))
sys.stdout.write(u.urlunsplit(p._replace(query=u.urlencode(q, quote_via=u.quote, safe="/"))))')
        fi
        log "snapshot: pg_dump $name -> $dest"
        pg_dump --format=custom --no-owner --no-privileges --dbname="$url" |
          aws s3 cp --only-show-errors - "$dest"   # the bucket's default customer key
        unset url
        echo "pg_dump:$dest" >> "$REPORT_DIR/snapshot"
      done ;;
    *) die "unknown snapshot type $type" ;;
  esac
}

health(){
  local url ok i code
  for url in $(jq -r '(.health // [])[]' "$CFG"); do
    ok=0
    for i in $(seq 1 "${HEALTH_TRIES:-30}"); do
      code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null || true)
      if [[ "$code" == 2?? ]]; then ok=1; break; fi   # a redirect is not healthy
      sleep "${POLL_SECONDS:-10}"
    done
    [ $ok = 1 ] || die "health: $url did not return 2xx"
    log "health: $url ok"
  done
}

# job_log_filter: stdin -> stdout, replacing any line that looks like it carries a credential: a URL with userinfo,
# or a password/secret/token key (any suffix, optionally quoted) followed by optional spaces and = or :.
# "0074_exchange_tokens.sql" passes; "DB_PASSWORD = x", "token : x" and "\"secret\": \"x\"" are withheld.
job_log_filter(){
  sed -E '/[A-Za-z][A-Za-z0-9+.-]*:\/\/[^/[:space:]]*@|([Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Tt][Oo][Kk][Ee][Nn])[A-Za-z0-9_-]*["'"'"']?[[:space:]]*[=:]/c\[line withheld: may contain a credential]'
}

# record_jobs <release> <ns>: every Job of the release now in the cluster, whatever its age (a chart Job keeps its
# name while its inputs are unchanged, so a re-run sees the one an earlier upgrade created): name, Complete/Failed,
# completionTime on stdout (state.jsonl), and the last JOB_LOG_LINES (40) lines of its log in jobs.txt, filtered by
# job_log_filter. Evidence only: a failed read is logged and recorded, never fails the run. Each release is
# recorded once per run (right after its Jobs finish, so a later release's failure cannot lose it).
# The namespace's Job pods are listed once. A Job with no pod left (a finished CronJob Job whose pod was garbage
# collected) is recorded as having no log, without calling kubectl logs, which would wait --pod-running-timeout
# (20s by default) for a pod that cannot appear. A Job with a pod is read with a 5s --pod-running-timeout. When the
# pod list fails, every Job's log is still tried.
RECORDED_JOBS=" "
record_jobs(){
  local r=$1 ns=$2 name state jobs pods="" with_pod
  case "$RECORDED_JOBS" in *" $r "*) return 0 ;; esac
  RECORDED_JOBS="$RECORDED_JOBS$r "
  if ! jobs=$(kubectl -n "$ns" get jobs -o json 2>/dev/null); then
    log "evidence: could not list Jobs of $r (not fatal)"; echo "### jobs of $r: list failed" >> "$REPORT_DIR/jobs.txt"; return 0
  fi
  # " name name ... ": the Jobs with at least one pod (job-name is set on every Job pod; batch.kubernetes.io/job-name
  # too since Kubernetes 1.27). Empty when the list fails: then no Job is skipped.
  if with_pod=$(kubectl -n "$ns" get pods -l job-name -o json 2>/dev/null |
      jq -r '[.items[] | .metadata.labels["batch.kubernetes.io/job-name"] // .metadata.labels["job-name"] // empty] | unique | join(" ")'); then
    pods=" $with_pod "
  else
    log "evidence: could not list Job pods of $r; reading every Job's log (not fatal)"
  fi
  jq -c --arg r "$r" '.items[]
    | select(.metadata.annotations["meta.helm.sh/release-name"] == $r or .metadata.labels["app.kubernetes.io/instance"] == $r)
    | {job: .metadata.name, created: .metadata.creationTimestamp, completed: .status.completionTime,
       state: (if ((.status.conditions // []) | any(.type == "Failed" and .status == "True")) then "Failed"
               elif ((.status.conditions // []) | any(.type == "Complete" and .status == "True")) then "Complete" else "Active" end)}' <<<"$jobs" |
    while read -r j; do
      echo "$j"; name=$(jq -r .job <<<"$j"); state=$(jq -r .state <<<"$j")
      { echo "### job $name $state"
        # Only a finished Job is skipped: an Active one may be starting its pod after the list.
        if [ -n "$pods" ] && [ "$state" != Active ] && [[ "$pods" != *" $name "* ]]; then
          log "evidence: logs of job $name unavailable: no pod left (not fatal)"; echo "[log unavailable: no pod left]"
        elif out=$(kubectl -n "$ns" logs "job/$name" --all-containers --tail="${JOB_LOG_LINES:-40}" --pod-running-timeout=5s 2>&1); then
          printf '%s\n' "$out" | job_log_filter
        else
          log "evidence: logs of job $name unavailable (not fatal)"; echo "[log unavailable: kubectl logs failed]"
        fi
        echo; } >> "$REPORT_DIR/jobs.txt"
    done
}

record_state(){ # versions now running, for the run record
  local r ns
  for r in $(releases); do
    ns=$(rel "$r" .namespace)
    helm status "$r" -n "$ns" -o json | jq -c '{release: .name, revision: .version, status: .info.status, chart: (.chart.metadata.name + "-" + .chart.metadata.version), app: .chart.metadata.appVersion}'
    kubectl -n "$ns" get deploy,statefulset -l "app.kubernetes.io/instance=$r" -o json |
      jq -c '.items[] | {kind, name: .metadata.name, images: [.spec.template.spec.containers[].image]}'
    # Evidence added after the upgrade: a failed read is logged, never ends the run before health.
    kubectl -n "$ns" get pods -l "app.kubernetes.io/instance=$r" -o json 2>/dev/null |
      jq -c '.items[] | select(.status.phase == "Running") | {pod: .metadata.name, ready: ((.status.conditions // []) | any(.type == "Ready" and .status == "True")),
        restarts: ([.status.containerStatuses[]?.restartCount] | add), imageIDs: [.status.containerStatuses[]?.imageID]}' ||
      log "evidence: could not list pods of $r (not fatal)"
    record_jobs "$r" "$ns"
  done | tee -a "$REPORT_DIR/state.jsonl" >&2
}

# wait_release_jobs <release> <ns> <RFC3339 start> <timeout seconds>: helm --wait does not wait for plain Jobs
# (migrations). Wait until every Job of this release created since the upgrade started has succeeded; fail as
# soon as one fails, or at the timeout.
# Jobs owned by a CronJob are never waited on (they run on the CronJob schedule, not because of the upgrade).
# With a 5th argument "existing", also Jobs Helm itself rendered for the release before the upgrade (annotated with
# the release name, not created by a CronJob): a forced re-upgrade leaves a hash-named migration Job from an
# earlier failed or unfinished attempt in place, so it must still finish here.
wait_release_jobs(){
  local r=$1 ns=$2 t=$3 deadline=$((SECONDS + $4)) existing=${5:-} jobs failed active
  while :; do
    jobs=$(kubectl -n "$ns" get jobs -o json | jq -c --arg t "$t" --arg r "$r" --arg e "$existing" '[.items[]
      | select((.metadata.creationTimestamp >= $t) or ($e == "existing"
          and .metadata.annotations["meta.helm.sh/release-name"] == $r
          and ([.metadata.ownerReferences[]? | select(.kind == "CronJob")] | length) == 0))
      | select(.metadata.annotations["meta.helm.sh/release-name"] == $r or .metadata.labels["app.kubernetes.io/instance"] == $r)
      # A Job that a CronJob started on its own schedule is not part of this upgrade (a long or back-to-back
      # schedule, e.g. the rearm sweeper passes of about 16 min, would otherwise hold every apply to the timeout).
      | select(([.metadata.ownerReferences[]? | select(.kind == "CronJob")] | length) == 0)
      | {name: .metadata.name, failed: ((.status.conditions // []) | any(.type == "Failed" and .status == "True")),
         done: ((.status.conditions // []) | any(.type == "Complete" and .status == "True"))}]') || return 1
    failed=$(jq -r '[.[] | select(.failed) | .name] | join(" ")' <<<"$jobs")
    [ -z "$failed" ] || { log "jobs failed: $failed"; return 1; }
    active=$(jq -r '[.[] | select((.done or .failed) | not) | .name] | join(" ")' <<<"$jobs")
    if [ -z "$active" ]; then
      if [ "$(jq length <<<"$jobs")" = 0 ]; then log "no Jobs created by this upgrade"
      else jq -r '.[].name' <<<"$jobs" | while read -r j; do log "job $j: complete"; done; fi
      return 0
    fi
    [ $SECONDS -lt $deadline ] || { log "jobs still running at the timeout: $active"; return 1; }
    sleep "${POLL_SECONDS:-10}"
  done
}

# dur_seconds <Helm/Go duration, e.g. 25m, 90s, 1h30m, 1.5m, 500ms>: whole seconds, rounded up (at least 1).
# A value that is not a Go duration is an error, so a typo never becomes a different deadline.
dur_seconds(){ python3 -c 'import math, re, sys
t = sys.argv[1].strip()
unit = {"ns": 1e-9, "us": 1e-6, "\u00b5s": 1e-6, "ms": 1e-3, "s": 1, "m": 60, "h": 3600}
parts = re.findall(r"(\d+(?:\.\d*)?|\.\d+)(ns|us|\u00b5s|ms|s|m|h)", t)
if not parts or "".join(v + u for v, u in parts) != t: sys.exit("not a duration: " + t)
print(max(1, math.ceil(sum(float(v) * unit[u] for v, u in parts))))' "$1"; }

# ready_count <ns> <kind> <name>: "ready/desired" for a workload, by kind (DaemonSets count scheduled pods).
ready_count(){
  kubectl -n "$1" get "${2,,}/$3" -o json 2>/dev/null | jq -r 'if .kind == "DaemonSet"
    then "\(.status.numberReady // 0)/\(.status.desiredNumberScheduled // 0)"
    else "\(.status.readyReplicas // 0)/\(.spec.replicas // 1)" end' 2>/dev/null || echo "?"
}

# wait_release_workloads <release> <ns> <timeout>: used instead of helm --wait when the release lists
# "waitExclude" in deploy.json. The wait set is what the upgraded release renders (helm get manifest), with
# the readiness Helm --wait checks: Deployments, StatefulSets and DaemonSets (rollout complete), standalone
# Pods (Ready), PersistentVolumeClaims (Bound) and LoadBalancer Services without externalIPs (an ingress
# address). Every item shares one deadline, the release timeout. An excluded name is skipped and only logged
# with its ready count, so a workload broken independently of this change cannot time out every upgrade.
wait_release_workloads(){
  local r=$1 ns=$2 deadline items excl kind name left out failed=""
  left=$(dur_seconds "$3") || { log "release $r: timeout $3 is not a duration"; return 1; }
  deadline=$((SECONDS + left))
  excl=$(rel "$r" '(.waitExclude // []) | join(" ")')
  items=$(helm get manifest "$r" -n "$ns" | python3 -c 'import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if not isinstance(d, dict): continue
    k, n, s = d.get("kind"), (d.get("metadata") or {}).get("name"), d.get("spec") or {}
    if k in ("Deployment", "StatefulSet", "DaemonSet", "Pod", "PersistentVolumeClaim") or (
            k == "Service" and s.get("type") == "LoadBalancer" and not s.get("externalIPs")):
        print(k, n)') || return 1
  for x in $excl; do
    grep -qxF -e "Deployment $x" -e "StatefulSet $x" -e "DaemonSet $x" <<<"$items" || log "waitExclude: $x is not a workload of $r (ignored)"
  done
  out="$REPORT_DIR/helm-$r.txt"
  while read -r kind name; do
    [ -n "$kind" ] || continue
    if [[ " $excl " == *" $name "* && "$kind" =~ ^(Deployment|StatefulSet|DaemonSet)$ ]]; then
      log "waitExclude: not waiting for ${kind,,}/$name ($(ready_count "$ns" "$kind" "$name") ready)"; continue
    fi
    left=$((deadline - SECONDS))
    if [ "$left" -le 0 ]; then failed+=" ${kind,,}/$name"; continue; fi
    case $kind in
      Deployment|StatefulSet|DaemonSet) kubectl -n "$ns" rollout status "${kind,,}/$name" --timeout="${left}s" >> "$out" 2>&1 ;;
      Pod) kubectl -n "$ns" wait --for=condition=Ready "pod/$name" --timeout="${left}s" >> "$out" 2>&1 ;;
      PersistentVolumeClaim) kubectl -n "$ns" wait --for=jsonpath='{.status.phase}'=Bound "pvc/$name" --timeout="${left}s" >> "$out" 2>&1 ;;
      Service)
        until [ -n "$(kubectl -n "$ns" get "service/$name" -o jsonpath='{.status.loadBalancer.ingress[0]}' 2>/dev/null)" ]; do
          [ $SECONDS -lt $deadline ] || break
          sleep "${POLL_SECONDS:-10}"
        done
        [ -n "$(kubectl -n "$ns" get "service/$name" -o jsonpath='{.status.loadBalancer.ingress[0]}' 2>/dev/null)" ] ;;
    esac || { log "${kind,,}/$name not ready within the release timeout"; failed+=" ${kind,,}/$name"; }
  done <<<"$items"
  [ -z "$failed" ] || { log "not ready at the release timeout:$failed"; return 1; }
}

# sync_secrets: copy each deploy.json "secrets" entry from AWS Secrets Manager into Kubernetes Secret keys, so
# Secret values live in one durable store and never pass through a laptop, git or a log. An entry with
# "generate": "base64url-32" is created in Secrets Manager the first time (32 random bytes, unpadded base64url).
# Only the listed key is written: server-side apply with one field manager per data key, so keys written by
# other mappings (or anyone else) are never removed. No type is sent, so an existing Secret keeps its type.
# Pods read a changed value on their next start (the Helm upgrade that first references it restarts them).
#   {"source": "<Secrets Manager name>", "generate": "base64url-32",
#    "targets": [{"namespace": "...", "name": "<Secret>", "key": "<data key>"}]}
# Kubernetes limits fieldManager to 128 characters; Secret keys may be 253.
field_manager(){
  if [ ${#1} -le 100 ]; then printf 'ci-deploy-secret-%s' "$1"
  else printf 'ci-deploy-secret-%s' "$(printf '%s' "$1" | sha256sum | cut -c1-32)"; fi
}

# Runs in three steps, each finished before the next starts, and any failure stops the deploy before Helm runs:
#   1. every entry is checked, in the main shell;
#   2. each distinct source is read (or created) once, $JOBS at a time, each read in its own directory;
#   3. each target key is written, $JOBS at a time.
# A source named by several entries is read once, with the first entry's generate rule, so a generated value is
# created once. Server-side apply to one Secret from several writers at once is safe: the API server applies each
# key's patch atomically and retries on a conflicting write. An interrupted apply (TERM, Ctrl-C) stops before Helm,
# but up to $JOBS key writes already started may still complete, each with its whole value (one at a time, at most one).
read_secret(){ # <source> <generate rule> <dir>: the value to <dir>/value; exit status 0 on success
  local src=$1 gen=$2 d=$3
  # The value goes AWS JSON -> jq -> file, never through command substitution (it would strip trailing
  # newlines) or argv.
  if ! aws secretsmanager get-secret-value --secret-id "$src" --output json > "$d/sm.json" 2>"$d/sm.err"; then
    grep -q ResourceNotFoundException "$d/sm.err" || { log "ERROR: reading $src failed: $(head -c 200 "$d/sm.err")"; return 1; }
    [ "$gen" = base64url-32 ] || { log "ERROR: $src does not exist and has no generate rule"; return 1; }
    python3 -c 'import base64, os, sys; sys.stdout.write(base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode())' > "$d/new" ||
      return 1
    aws secretsmanager create-secret --name "$src" ${CI_DEPLOY_SECRETS_KMS_KEY:+--kms-key-id "$CI_DEPLOY_SECRETS_KMS_KEY"} \
      --secret-string "file://$d/new" --tags "Key=agent-relay/generated-by,Value=ci-deploy" >/dev/null ||
      { rm -f "$d/new"; log "ERROR: creating $src failed"; return 1; }
    rm -f "$d/new"
    aws secretsmanager get-secret-value --secret-id "$src" --output json > "$d/sm.json" ||
      { log "ERROR: reading $src after creating it failed"; return 1; }
    log "secrets: created $src"
  fi
  jq -j '.SecretString // empty' "$d/sm.json" > "$d/value" || { rm -f "$d/sm.json"; return 1; }
  rm -f "$d/sm.json"
  [ -s "$d/value" ] || { log "ERROR: $src has no string value"; return 1; }
}

write_secret_key(){ # <value file> <source> <ns> <name> <key>
  local val=$1 src=$2 ns=$3 name=$4 key=$5
  # One field manager per data key: applying this key never relinquishes keys other mappings wrote.
  # No type: an existing Secret keeps its own (a new one is Opaque).
  jq -Rs --arg ns "$ns" --arg n "$name" --arg k "$key" \
    '{apiVersion: "v1", kind: "Secret", metadata: {name: $n, namespace: $ns}, data: {($k): (. | @base64)}}' < "$val" |
    kubectl apply --server-side --field-manager="$(field_manager "$key")" -f - >/dev/null ||
    { log "ERROR: writing $ns/$name/$key failed"; return 1; }
  log "secrets: $src -> ${ns}/${name}[${key}]"
}

sync_secrets(){
  local n i j m k t src gen ns name key d="$WORK/secrets" failed=0
  local -a srcs=() gens=() targets=()
  local -A idx=() from=()
  n=$(jq '(.secrets // []) | length' "$CFG")
  [ "$n" -gt 0 ] || return 0
  # 1. check every entry; collect the distinct sources and, per target key, the source it gets
  for ((i = 0; i < n; i++)); do
    src=$(jq -r ".secrets[$i].source" "$CFG"); gen=$(jq -r ".secrets[$i].generate // empty" "$CFG")
    [[ "$src" =~ ^[A-Za-z0-9/_+=.@-]+$ ]] || die "secrets[$i].source is not a Secrets Manager name"
    if [ -z "${idx[$src]:-}" ]; then idx[$src]=${#srcs[@]}; srcs+=("$src"); gens+=("$gen"); fi
    m=$(jq ".secrets[$i].targets | length" "$CFG")
    for ((j = 0; j < m; j++)); do
      read -r ns name key < <(jq -r ".secrets[$i].targets[$j] | \"\\(.namespace) \\(.name) \\(.key)\"" "$CFG")
      [[ "$key" =~ ^[A-Za-z0-9._-]+$ ]] || die "secrets[$i].targets[$j].key is not a Secret data key"
      t="$ns $name $key"
      # A key named by several entries gets the last one's value, as when they were written in turn.
      if [ -n "${from[$t]:-}" ]; then
        [ "${from[$t]}" = "${idx[$src]}" ] || log "secrets: ${ns}/${name}[${key}] is named by more than one source; the last, $src, is written"
      else
        targets+=("$t")
      fi
      from[$t]=${idx[$src]}
    done
  done
  # 2. read each source once, in its own directory (sm.json, sm.err, new, value are never shared). Only an ok
  # marker, written after the value, counts as success: a worker that dies without one is a failure.
  for ((k = 0; k < ${#srcs[@]}; k++)); do
    mkdir -p "$d/$k"
    [ -z "$(find "$d" -maxdepth 2 -name failed -print -quit)" ] || break  # a read failed: start no more
    throttle
    ( if read_secret "${srcs[$k]}" "${gens[$k]}" "$d/$k"; then : > "$d/$k/ok"; else : > "$d/$k/failed"; fi ) &
  done
  wait
  for ((k = 0; k < ${#srcs[@]}; k++)); do
    [ -e "$d/$k/ok" ] && [ -s "$d/$k/value" ] || failed=1
  done
  if [ $failed = 1 ]; then rm -rf "$d"; die "secrets: a Secrets Manager read failed (see above); no Kubernetes Secret was written"; fi
  # 3. write each target key, again counting only ok markers
  mkdir -p "$d/w" "$d/ok"
  for ((i = 0; i < ${#targets[@]}; i++)); do
    [ -z "$(ls -A "$d/w")" ] || break  # a write failed: start no more
    throttle
    t=${targets[$i]}; k=${from[$t]}; read -r ns name key <<<"$t"
    ( if write_secret_key "$d/$k/value" "${srcs[$k]}" "$ns" "$name" "$key"; then : > "$d/ok/$i"; else : > "$d/w/failed-$i"; fi ) &
  done
  wait
  [ "$(find "$d/ok" -type f | wc -l)" -eq "${#targets[@]}" ] || failed=1
  rm -rf "$d"
  [ $failed = 0 ] || die "secrets: writing a Kubernetes Secret key failed (see above); nothing upgraded"
}

case "$MODE" in
  plan)
    plan_all
    if [ "$(jq '(.secrets // []) | length' "$CFG")" -gt 0 ]; then
      { echo; echo "Secrets synced from AWS Secrets Manager on apply (values never shown):"; echo
        jq -r '.secrets[] | "- `\(.source)` -> " + ([.targets[] | "`\(.namespace)/\(.name)[\(.key)]`"] | join(", "))' "$CFG"; } >> "$REPORT_DIR/plan.md"
    fi ;;
  apply)
    plan_all
    expect=${EXPECT_REVISIONS:?EXPECT_REVISIONS from the reviewed plan is required}
    now=$(tr '\n' ' ' < "$REPORT_DIR/revisions" | sed 's/ $//')
    [ "$now" = "$expect" ] || die "live revisions changed since the plan: planned [$expect], now [$now]. Re-run the plan."
    force_r=${FORCE_UPGRADE_RELEASE:-}
    if [ -n "$force_r" ]; then
      [ -n "$(rel "$force_r" .name)" ] || die "FORCE_UPGRADE_RELEASE=$force_r is not a release in deploy.json"
      log "apply: forcing an upgrade of $force_r (FORCE_UPGRADE_RELEASE)"
    fi
    if [ "$(jq '[.[]] | any' "$REPORT_DIR/changes.json")" != true ] && [ "${FORCE_UPGRADE:-0}" != 1 ] && [ -z "$force_r" ]; then
      log "apply: no changes; nothing to do"; record_state; health; exit 0
    fi
    if [ -n "$cutover" ]; then
      [ -z "$force_r" ] && [ "${FORCE_UPGRADE:-0}" != 1 ] || die "cannot force an exclusive cutover"
      control_guard baseline
    fi
    snapshot
    sync_secrets
    if [ -f "$B/env/plan-rbac.yaml" ]; then kubectl apply -f "$B/env/plan-rbac.yaml" >/dev/null; log "plan RBAC applied"; fi
    for r in $(releases); do
      if [ "$(jq --arg r "$r" '.[$r]' "$REPORT_DIR/changes.json")" != true ] && [ "${FORCE_UPGRADE:-0}" != 1 ] && [ "$r" != "$force_r" ]; then
        log "apply $r: no changes, skipped"; continue
      fi
      args=(); while IFS= read -r -d '' a; do args+=("$a"); done < <(helm_args "$r")
      ns=$(rel "$r" .namespace); start=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      was=$(live_revision "$r" "$ns") || was=""  # empty for a release that does not exist yet (first install)
      log "apply $r (was revision $was)"
      timeout=$(rel "$r" '.timeout // "20m"')
      # waitExclude: wait per workload (below) instead of helm --wait, so excluded workloads cannot hold the upgrade.
      if [ "$(rel "$r" '(.waitExclude // []) | length')" = 0 ]; then wait=(--wait); else wait=(); fi
      deployed=""
      # waitExclude records a failed gated rollout itself (below), so it needs the last deployed revision, read here
      # before anything changes (before orphan Jobs are replaced). release_exists tells a first install (no history)
      # from a failed status read, which stops the apply; so does an unreadable history of an existing release.
      if [ ${#wait[@]} = 0 ] && release_exists "$r" "$ns"; then
        deployed=$(deployed_revision "$r" "$ns") ||
          die "cannot read the Helm history of $r before the upgrade (waitExclude needs it to record a failed rollout); nothing was changed"
      fi
      replace_orphans "$r" "$ns" || die "replacing orphan Jobs of $r failed (nothing upgraded)"
      if [ -n "$cutover" ]; then
        control_guard upgrade helm upgrade --install "$r" "${args[@]}" --wait ||
          die "inspect Control cutover annotation, migration and Helm status before recovery; never blindly restart old writers"
      elif ! helm upgrade --install "$r" "${args[@]}" "${wait[@]}" --timeout "$timeout" > "$REPORT_DIR/helm-$r.txt" 2>&1; then
        tail -20 "$REPORT_DIR/helm-$r.txt" >&2
        if grep -q "pre-upgrade hooks failed" "$REPORT_DIR/helm-$r.txt"; then
          die "helm upgrade $r failed in a pre-upgrade hook, before Helm changed any resource: the Helm release is unchanged and needs no rollback (orphan Jobs listed for replacement may already have been deleted). Fix the hook's cause and apply again."
        fi
        die "helm upgrade $r failed. Roll back: dispatch mode=rollback release=$r revision=<previous>"
      fi
      if [ ${#wait[@]} = 0 ] && ! wait_release_workloads "$r" "$ns" "$timeout"; then
        tail -20 "$REPORT_DIR/helm-$r.txt" >&2
        new=$(live_revision "$r" "$ns")
        if mark_upgrade_failed "$r" "$ns" "$new" "${deployed:-}" "workloads not ready within $timeout (waitExclude)"; then
          if [ -n "${deployed:-}" ]; then log "recorded $r revision $new as failed and revision $deployed as deployed, as helm --wait would"
          else log "recorded $r revision $new as failed (no revision was deployed before it)"; fi
        else
          log "could not record $r revision $new as failed: Helm still reports it deployed"
        fi
        helm history "$r" -n "$ns" --max 3 >&2 || true
        [ -n "${deployed:-}" ] || die "workloads of $r did not become ready. No revision was deployed before this upgrade, so there is nothing to roll back to: fix the workload and apply again."
        die "workloads of $r did not become ready. Roll back: dispatch mode=rollback release=$r revision=$deployed"
      fi
      if ! wait_release_jobs "$r" "$ns" "$start" "${JOB_TIMEOUT_SECONDS:-1800}" "$([ "$r" = "$force_r" ] && echo existing)"; then
        [ -z "$cutover" ] || die "jobs failed after Control cutover; assess compatibility before recovery"
        die "jobs of $r did not complete. Roll back: dispatch mode=rollback release=$r revision=<previous>"
      fi
      record_jobs "$r" "$ns" >> "$REPORT_DIR/state.jsonl"
      log "apply $r: now revision $(live_revision "$r" "$ns")"
    done
    record_state; health ;;
  rollback)
    r=${ROLLBACK_RELEASE:?}; rev=${ROLLBACK_REVISION:?}
    [[ "$rev" =~ ^[0-9]+$ ]] || die "ROLLBACK_REVISION must be a number"
    ns=$(rel "$r" .namespace); [ -n "$ns" ] || die "release $r is not in deploy.json"
    if hook_failure_noop "$r" "$ns" "$rev"; then
      log "rollback $r: the latest revision failed in a pre-upgrade hook before changing any resource; revision $rev is still deployed, so there is nothing to roll back. Fix the hook's cause and apply again."
      record_state; health; log "$MODE done"; exit 0
    fi
    log "rollback $r from revision $(live_revision "$r" "$ns") to $rev"
    helm rollback "$r" "$rev" -n "$ns" --wait --timeout "$(rel "$r" '.timeout // "20m"')" > "$REPORT_DIR/helm-rollback.txt" 2>&1 ||
      { tail -20 "$REPORT_DIR/helm-rollback.txt" >&2; die "helm rollback failed"; }
    record_state; health ;;
esac
log "$MODE done"
