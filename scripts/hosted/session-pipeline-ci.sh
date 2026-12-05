#!/usr/bin/env bash
# CI plan and apply for terraform/examples/aws-hosted-session-pipeline (.github/workflows/hosted-session-pipeline.yml),
# and, with CI_TARGET=bootstrap, for its bootstrap root terraform/examples/aws-hosted-session-pipeline-ci
# (.github/workflows/hosted-session-pipeline-bootstrap.yml), gated by gate/policy_diff_gate.py instead.
#
#   session-pipeline-ci.sh plan  <work dir> <run id>
#   session-pipeline-ci.sh apply <work dir> <run id> <plan run id> <plan sha256>
#
# The repository is PUBLIC and so are its Actions logs: nothing here prints a plan, a tfvars value, a policy or an
# identifier. The job log and summary carry resource addresses, actions, digests and the gate verdict only. The
# saved plan, its text rendering and the gate report go to the state bucket (SSE-KMS), written once (If-None-Match).
#
# Environment (GitHub environment variables, set by the account owner):
#   AWS_REGION, STATE_BUCKET, STATE_KEY, STATE_KMS_KEY_ARN, TFVARS_PARAMETER, GATE_ALLOW (space-separated --allow
#   specs, may be empty), TF_BIN (default terraform).
# Pinned by the workflow, not by environment variables: IMPORT_ONLY (required, true or false; true runs the gate
#   --import-only and refuses any GATE_ALLOW) and GATE_EXPECT (space-separated ADDRESS:PATH=VALUE imports the
#   adoption plan must contain with exactly those live values).
# QUEUE_DELAY_TARGET selects the exact queue delay transition for saved plan creation and validation.
# INDEXER_MAX_CONCURRENCY selects the exact mapping cap change for saved plan creation and validation.
# Apply also needs GITHUB_SHA, GITHUB_REPOSITORY and GH_TOKEN (actions: read): the plan run must be a successful run of
# this workflow on main at this same commit, for the same CI_TARGET.
# CI_ENVIRONMENT (in CI): the job's GitHub environment. `check-environment plan|apply` runs as a step before AWS
# credentials are assumed (and again inside each mode): custom deployment branches with main as the only one, and, for
# apply, CI_REQUIRED_REVIEWER as a required reviewer. Anything else stops before STS.
# Apply rule (Khaliq, #owner-decisions 252346480703528960): apply only a saved plan that passed the gate at plan time
# AND passes it again at apply time; anything else stops.
set -euo pipefail
umask 077
die() { echo "hosted-ci: $*" >&2; exit 1; }
sha256() { sha256sum "$1" | cut -d' ' -f1; }
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
case "${CI_TARGET:-pipeline}" in
  pipeline)  STACK=$ROOT/terraform/examples/aws-hosted-session-pipeline;    GATE=$STACK/gate/zero_diff_gate.py;   WORKFLOW=.github/workflows/hosted-session-pipeline.yml ;;
  bootstrap) STACK=$ROOT/terraform/examples/aws-hosted-session-pipeline-ci; GATE=$STACK/gate/policy_diff_gate.py; WORKFLOW=.github/workflows/hosted-session-pipeline-bootstrap.yml ;;
  *) echo "hosted-ci: CI_TARGET must be pipeline or bootstrap" >&2; exit 1 ;;
esac
TF=${TF_BIN:-terraform}
[[ "${IMPORT_ONLY:-}" =~ ^(true|false)$ ]] || die "IMPORT_ONLY must be set to true or false (the workflow pins it)"
[ "$IMPORT_ONLY" = false ] || [ -z "${GATE_ALLOW:-}" ] || die "IMPORT_ONLY=true refuses any GATE_ALLOW"
[ "$IMPORT_ONLY" = true ] || [ -z "${GATE_EXPECT:-}" ] || die "GATE_EXPECT is only for IMPORT_ONLY=true"
[ "$IMPORT_ONLY" = true ] || [ -z "${GATE_INCREMENTAL:-}" ] || die "GATE_INCREMENTAL is only for IMPORT_ONLY=true"
for v in AWS_REGION STATE_BUCKET STATE_KEY STATE_KMS_KEY_ARN TFVARS_PARAMETER; do [ -n "${!v:-}" ] || die "$v is not set"; done
TARGET=${CI_TARGET:-pipeline}
case "${QUEUE_DELAY_TARGET:-}" in
  "") ;;
  10) queue_delay_before=30 ;;
  30) queue_delay_before=10 ;;
  *) die "unsupported queue delay target" ;;
esac
if [ -n "${QUEUE_DELAY_TARGET:-}" ]; then
  [ "$TARGET" = pipeline ] && [ "$IMPORT_ONLY" = false ] || die "queue delay requires post-adoption pipeline mode"
  GATE_ALLOW="module.pipeline.aws_sqs_queue.events:delay_seconds=${queue_delay_before}->${QUEUE_DELAY_TARGET}"
fi
if [ -n "${INDEXER_MAX_CONCURRENCY:-}" ]; then
  [ -z "${QUEUE_DELAY_TARGET:-}" ] || die "select one hosted operation per run"
  [ "$TARGET" = pipeline ] && [ "$IMPORT_ONLY" = false ] \
    || die "indexer cap requires the reviewed post-adoption pipeline target"
  case "$INDEXER_MAX_CONCURRENCY" in
    25) indexer_cap_before=20 ;;
    20) indexer_cap_before=25 ;;
    *) die "unsupported indexer cap target" ;;
  esac
  GATE_ALLOW="module.pipeline.aws_lambda_event_source_mapping.events:scaling_config.0.maximum_concurrency=${indexer_cap_before}->${INDEXER_MAX_CONCURRENCY}"
fi

check_environment() {  # plan|apply. Run as its own step BEFORE AWS credentials are assumed, and again inside each mode.
  [ "${GITHUB_ACTIONS:-}" = true ] || [ -n "${CI_ENVIRONMENT:-}" ] || return 0   # local runs (tests without CI) skip
  [ -n "${CI_ENVIRONMENT:-}" ] || die "CI_ENVIRONMENT is not set"
  local env_json branches
  env_json=$(gh api "repos/${GITHUB_REPOSITORY:?}/environments/$CI_ENVIRONMENT") || die "cannot read environment $CI_ENVIRONMENT"
  # main only: custom branch policies (not "protected branches"), and exactly one policy, the branch main.
  jq -e '.deployment_branch_policy.custom_branch_policies == true and .deployment_branch_policy.protected_branches == false' \
    <<<"$env_json" >/dev/null || die "environment $CI_ENVIRONMENT is not limited to custom deployment branches"
  branches=$(gh api "repos/$GITHUB_REPOSITORY/environments/$CI_ENVIRONMENT/deployment-branch-policies") \
    || die "cannot read the deployment branches of $CI_ENVIRONMENT"
  jq -e '[.branch_policies[]? | {name, type: (.type // "branch")}] == [{name: "main", type: "branch"}]' <<<"$branches" >/dev/null \
    || die "environment $CI_ENVIRONMENT must deploy from main only"
  if [ "$1" = apply ]; then
    [ -n "${CI_REQUIRED_REVIEWER:-}" ] || die "CI_REQUIRED_REVIEWER is not set"
    # Any one listed reviewer can approve, so the full eligible list must be exactly the designated user.
    jq -e --arg who "$CI_REQUIRED_REVIEWER" '[.protection_rules[]? | select(.type == "required_reviewers") | .reviewers[]?
        | {type, login: .reviewer.login}] == [{type: "User", login: $who}]' <<<"$env_json" >/dev/null \
      || die "environment $CI_ENVIRONMENT must require exactly $CI_REQUIRED_REVIEWER as its only reviewer"
  fi
}
PREFIX="plans/${STATE_KEY%.tfstate}"
# Environment variables are not secrets to GitHub, so they are not masked by default: mask them here.
for v in STATE_BUCKET STATE_KEY STATE_KMS_KEY_ARN TFVARS_PARAMETER; do echo "::add-mask::${!v}"; done

put_once() {  # key file
  aws s3api put-object --bucket "$STATE_BUCKET" --key "$PREFIX/$1" --body "$2" --if-none-match '*' \
    --server-side-encryption aws:kms --ssekms-key-id "$STATE_KMS_KEY_ARN" >/dev/null || die "cannot write $1 once"
}
get() { aws s3api get-object --bucket "$STATE_BUCKET" --key "$PREFIX/$1" "$2" >/dev/null || die "cannot read $1"; }

fetch_tfvars() {  # out [version]
  local name=$TFVARS_PARAMETER resp
  [ -n "${2:-}" ] && name="$TFVARS_PARAMETER:$2"
  resp=$(aws ssm get-parameter --name "$name" --with-decryption --output json) || die "cannot read the tfvars parameter"
  TFVARS_VERSION=$(jq -er .Parameter.Version <<<"$resp")
  # A JSON object, or "gzip+base64:<data>" when the JSON is over SSM's 8 KB value limit (live policy statements are).
  if jq -er '.Parameter.Value | startswith("gzip+base64:")' <<<"$resp" >/dev/null; then
    jq -j '.Parameter.Value | ltrimstr("gzip+base64:")' <<<"$resp" | base64 -d 2>/dev/null | gzip -dc > "$1" 2>/dev/null \
      || die "the tfvars parameter is not valid gzip+base64"
  else
    jq -j .Parameter.Value <<<"$resp" > "$1"
  fi
  unset resp
  jq -e 'type == "object"' "$1" >/dev/null 2>&1 || die "the tfvars parameter is not a JSON object"
  # Mask every string value, so a provider error that echoes one cannot print it in the public log. A workflow
  # command is one line, so each value is masked line by line (a multi-line value never reaches the log raw), with
  # the command-data encoding for % and CR applied.
  jq -r '.. | strings | split("\n")[] | select(length >= 6) | gsub("%"; "%25") | gsub("\r"; "%0D")' "$1" \
    | while IFS= read -r s; do echo "::add-mask::$s"; done
}

write_plan_failure_summary() {
  python3 -I "$ROOT/scripts/hosted/summarize-plan-failure.py" "$1" "$2" >"$WORK/summary.md" 2>/dev/null \
    || printf '## Hosted session-pipeline plan failed\n\nCategory: other. Resource: unavailable.\n' >"$WORK/summary.md"
}

plan_identity_failure() {
  if [ "${REPORT_PLAN_FAILURE:-false}" = true ]; then
    printf '## Hosted session-pipeline plan failed\n\n| Category | Resource address or block |\n| --- | --- |\n| %s | `unavailable` |\n' "$1" >"$WORK/summary.md"
  fi
  die "plan identity precheck failed ($1)"
}

check_plan_identity() {
  # Compare the backend's runner region and caller with the inputs the AWS
  # provider will use. Keep both bindings and AWS CLI output out of the report.
  local expected_account expected_region caller_account
  local account_filter='select(type == "string" and length == 12 and test("^[0-9]{12}$"))'
  if ! expected_account=$(jq -er ".account_id | tostring | $account_filter" "$VARS" 2>/dev/null) ||
     ! expected_region=$(jq -er '.region | select(type == "string" and length > 0 and (test("[[:cntrl:]]") | not))' "$VARS" 2>/dev/null); then
    plan_identity_failure "identity inputs invalid"
  fi
  [ "$AWS_REGION" = "$expected_region" ] || plan_identity_failure "identity mismatch"
  if ! caller_account=$(aws sts get-caller-identity --region "$AWS_REGION" --query Account --output json 2>/dev/null |
    jq -er "$account_filter" 2>/dev/null); then
    plan_identity_failure "identity check failed"
  fi
  [ "$caller_account" = "$expected_account" ] || plan_identity_failure "identity mismatch"
}

init() {
  # Backend/provider errors can include private bucket, key and account identifiers. Terraform may
  # write them to stdout as well as stderr; retain both privately instead of discarding the diagnosis.
  "$TF" -chdir="$STACK" init -input=false -no-color \
    -backend-config="bucket=$STATE_BUCKET" -backend-config="key=$STATE_KEY" -backend-config="region=$AWS_REGION" \
    -backend-config="encrypt=true" -backend-config="kms_key_id=$STATE_KMS_KEY_ARN" -backend-config="use_lockfile=true" \
    >"$WORK/init.err" 2>&1 || {
      if [ "${REPORT_PLAN_FAILURE:-false}" = true ]; then
        write_plan_failure_summary /dev/null "$WORK/init.err"
      fi
      (put_once "$RUN/init.err" "$WORK/init.err") 2>"$WORK/init-upload.err" \
        || die "terraform init failed; private diagnostic upload failed for run $RUN"
      echo "terraform init failed; details are stored privately under run $RUN"
      die "terraform init failed"
    }
}

gate() {  # plan file -> report file; returns gate status
  local allow=()
  for a in ${GATE_ALLOW:-}; do allow+=(--allow "$a"); done
  [ "$IMPORT_ONLY" = true ] && allow+=(--import-only)
  for e in ${GATE_EXPECT:-}; do allow+=(--expect "$e"); done
  for e in ${GATE_INCREMENTAL:-}; do allow+=(--incremental "$e"); done
  "$TF" -chdir="$STACK" show -json "$1" | python3 -I "$GATE" /dev/stdin "${allow[@]}" > "$2"
}

summary() {  # plan file -> markdown of addresses and actions only
  "$TF" -chdir="$STACK" show -json "$1" | jq -r '
    [.resource_changes[]? | {address, a: (.change.actions | join("/")), imp: (.change.importing != null)}] as $r |
    "\($r | map(select(.imp)) | length) to import; \($r | map(select(.a != "no-op")) | length) with changes",
    "", "```", ($r[] | select(.a != "no-op" or .imp) | "\(.a)\(if .imp then " (import)" else "" end)  \(.address)"), "```"'
}

case "${1:-}" in
  check-environment)
    [ $# = 2 ] && [[ "$2" =~ ^(plan|apply)$ ]] || die "usage: check-environment plan|apply"
    [ -n "${CI_ENVIRONMENT:-}" ] || die "CI_ENVIRONMENT is not set"
    check_environment "$2"; echo "environment $CI_ENVIRONMENT: protections verified for $2"
    ;;
  plan)
    [ $# = 3 ] || die "usage: plan <work> <run id>"
    WORK=$2; RUN=$3; mkdir -p "$WORK"; VARS=$WORK/hosted.tfvars.json
    plan_vars=(-var-file="$VARS")
    plan_output=/dev/null
    if [ "${REPORT_PLAN_FAILURE:-false}" = true ]; then
      plan_vars+=(-json)
      plan_output="$WORK/plan-ui.jsonl"
    fi
    if [ -n "${QUEUE_DELAY_TARGET:-}" ]; then
      plan_vars+=("-var=delivery_delay_seconds=$QUEUE_DELAY_TARGET")
    fi
    if [ -n "${INDEXER_MAX_CONCURRENCY:-}" ]; then
      plan_vars+=("-var=max_concurrency=$INDEXER_MAX_CONCURRENCY")
    fi
    check_environment plan
    fetch_tfvars "$VARS"
    if [ "$TARGET" = pipeline ]; then
      check_plan_identity
    fi
    init
    if ! "$TF" -chdir="$STACK" plan -input=false -no-color -lock-timeout=120s "${plan_vars[@]}" -out="$WORK/tfplan" >"$plan_output" 2>"$WORK/plan.err"; then
      if [ "${REPORT_PLAN_FAILURE:-false}" = true ]; then
        write_plan_failure_summary "$plan_output" "$WORK/plan.err"
        cat "$plan_output" >>"$WORK/plan.err"
      fi
      (put_once "$RUN/plan.err" "$WORK/plan.err") 2>"$WORK/plan-upload.err" \
        || die "terraform plan failed; private diagnostic upload failed"
      echo "terraform plan failed; the diagnostic is stored privately"
      exit 1
    fi
    "$TF" -chdir="$STACK" show -no-color "$WORK/tfplan" > "$WORK/plan.txt"
    status=0; gate "$WORK/tfplan" "$WORK/gate.txt" || status=$?
    plan_sha=$(sha256 "$WORK/tfplan")
    jq -n --arg run "$RUN" --arg sha "$plan_sha" --arg ver "$TFVARS_VERSION" --arg vars "$(sha256 "$VARS")" \
      --arg commit "${GITHUB_SHA:-}" --arg allow "${GATE_ALLOW:-}" --arg io "$IMPORT_ONLY" --arg wf "$WORKFLOW" --arg expect "${GATE_EXPECT:-}" --arg incr "${GATE_INCREMENTAL:-}" --arg target "$TARGET" \
      --argjson pass "$([ $status = 0 ] && echo true || echo false)" \
      '{schema_version: 2, plan_run_id: $run, plan_sha256: $sha, tfvars_version: $ver, tfvars_sha256: $vars,
        commit: $commit, workflow: $wf, target: $target, gate_allow: $allow, import_only: $io, gate_expect: $expect, gate_incremental: $incr, gate_pass: $pass}' > "$WORK/manifest.json"
    for f in tfplan plan.txt gate.txt; do put_once "$RUN/$f" "$WORK/$f"; done
    put_once "$RUN/manifest.json" "$WORK/manifest.json"
    {
      echo "## Hosted session-pipeline plan (${CI_TARGET:-pipeline})"; echo
      echo "| | |"; echo "|---|---|"
      echo "| Plan run id | \`$RUN\` |"; echo "| Plan SHA-256 | \`$plan_sha\` |"
      echo "| tfvars version | $TFVARS_VERSION |"; echo "| Gate | $([ $status = 0 ] && echo PASS || echo REFUSED) |"; echo
      summary "$WORK/tfplan"; echo
      sed -E 's/^(REFUSED|PASS)/- \1/' "$WORK/gate.txt"; echo
      echo "Full plan text: in the plan store under run \`$RUN\` (reviewers with plan-store read)."
      if [ $status = 0 ]; then
        if [ -n "${QUEUE_DELAY_TARGET:-}" ]; then
          printf 'Session-events queue `delay_seconds`: %s → %s. Return this saved-plan receipt for owner review.\n' \
            "$queue_delay_before" "$QUEUE_DELAY_TARGET"
        elif [ -n "${INDEXER_MAX_CONCURRENCY:-}" ]; then
          printf 'Session-events mapping maximum concurrency: %s → %s. Return this saved-plan receipt for owner review.\n' \
            "$indexer_cap_before" "$INDEXER_MAX_CONCURRENCY"
        else
          echo "Apply exactly this plan: dispatch mode \`apply\`, plan_run_id \`$RUN\`, plan_sha256 \`$plan_sha\`."
        fi
      fi
    } > "$WORK/summary.md"
    exit $status
    ;;
  apply)
    [ $# = 5 ] || die "usage: apply <work> <run id> <plan run id> <plan sha256>"
    WORK=$2; RUN=$3; PLAN_RUN=$4; APPROVED=$5; mkdir -p "$WORK"; VARS=$WORK/hosted.tfvars.json
    [[ "$PLAN_RUN" =~ ^[0-9]+-[0-9]+$ ]] || die "plan run id must be <run>-<attempt>"
    [[ "$APPROVED" =~ ^[0-9a-f]{64}$ ]] || die "plan sha256 must be 64 hex"
    check_environment apply
    get "$PLAN_RUN/manifest.json" "$WORK/manifest.json"
    m() { jq -er "$1" "$WORK/manifest.json"; }
    [ "$(m .schema_version)" = 2 ] || die "unsupported manifest"
    # Bind the apply to the plan: same commit, same workflow, same gate mode, and a plan run GitHub reports as a
    # successful dispatch of this workflow on main at that commit. All checked before the one attempt is claimed.
    [ -n "${GITHUB_SHA:-}" ] && [ "$(m .commit)" = "$GITHUB_SHA" ] || die "plan $PLAN_RUN was made at another commit"
    [ "$(m .workflow)" = "$WORKFLOW" ] || die "plan $PLAN_RUN is not from this workflow"
    [ "$(m .plan_run_id)" = "$PLAN_RUN" ] || die "the manifest is not for plan run $PLAN_RUN"
    [ "$(m .target)" = "$TARGET" ] || die "plan $PLAN_RUN is for another target"
    [ "$(m .import_only)" = "$IMPORT_ONLY" ] || die "IMPORT_ONLY changed since the plan"
    [ "$(jq -r .gate_expect "$WORK/manifest.json")" = "${GATE_EXPECT:-}" ] || die "GATE_EXPECT changed since the plan"
    [ "$(jq -r '.gate_incremental // ""' "$WORK/manifest.json")" = "${GATE_INCREMENTAL:-}" ] || die "GATE_INCREMENTAL changed since the plan"
    # The selected attempt, not the run's latest attempt.
    run_json=$(gh api "repos/${GITHUB_REPOSITORY:?}/actions/runs/${PLAN_RUN%-*}/attempts/${PLAN_RUN##*-}") || die "cannot read plan run $PLAN_RUN"
    jq -e --arg wf "$WORKFLOW" --arg sha "$GITHUB_SHA" --argjson id "${PLAN_RUN%-*}" --argjson att "${PLAN_RUN##*-}" \
      '.id == $id and .run_attempt == $att and .path == $wf and .head_branch == "main" and .head_sha == $sha
      and .event == "workflow_dispatch" and .status == "completed" and .conclusion == "success"' <<<"$run_json" >/dev/null \
      || die "plan run $PLAN_RUN is not a successful $WORKFLOW dispatch on main at this commit"
    [ "$(m .plan_sha256)" = "$APPROVED" ] || die "plan $PLAN_RUN is not the approved digest"
    [ "$(m .gate_pass)" = true ] || die "plan $PLAN_RUN did not pass the gate"
    [ "$(m .gate_allow)" = "${GATE_ALLOW:-}" ] || die "GATE_ALLOW changed since the plan"
    get "$PLAN_RUN/tfplan" "$WORK/tfplan"
    [ "$(sha256 "$WORK/tfplan")" = "$APPROVED" ] || die "the stored plan does not match its digest"
    fetch_tfvars "$VARS" "$(m .tfvars_version)"
    [ "$(sha256 "$VARS")" = "$(m .tfvars_sha256)" ] || die "tfvars at the planned version changed"
    init
    gate "$WORK/tfplan" "$WORK/gate.txt" || die "the gate refuses this plan at apply time"
    jq -n --arg run "$RUN" '{apply_run_id: $run}' > "$WORK/attempt.json"
    put_once "$PLAN_RUN/apply-attempt.json" "$WORK/attempt.json"   # one attempt per plan, ever
    rc=0; "$TF" -chdir="$STACK" apply -input=false -no-color -lock-timeout=120s "$WORK/tfplan" >/dev/null 2>"$WORK/apply.err" || rc=$?
    jq -n --arg run "$RUN" --argjson rc "$rc" '{apply_run_id: $run, exit_code: $rc}' > "$WORK/result.json"
    put_once "$PLAN_RUN/apply-result.json" "$WORK/result.json"
    [ $rc = 0 ] || { put_once "$PLAN_RUN/apply.err" "$WORK/apply.err"; die "apply failed (exit $rc); the error is in the plan store; reconcile and plan again"; }
    echo "## Hosted session-pipeline apply (${CI_TARGET:-pipeline}): plan \`$PLAN_RUN\` (\`$APPROVED\`) applied" > "$WORK/summary.md"
    ;;
  *) die "usage: check-environment|plan|apply ..." ;;
esac
