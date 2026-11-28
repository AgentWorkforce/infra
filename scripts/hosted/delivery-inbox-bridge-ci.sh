#!/usr/bin/env bash
# CI plan and apply for terraform/examples/github-hosted-delivery-inbox-bridge
# (.github/workflows/hosted-delivery-inbox-bridge.yml): the relayhistory-cloud production DELIVERY_INBOX_BRIDGE
# variable.
#
#   delivery-inbox-bridge-ci.sh check-environment plan|apply
#   delivery-inbox-bridge-ci.sh plan  <work dir> <run id>
#   delivery-inbox-bridge-ci.sh apply <work dir> <run id> <plan run id> <plan sha256>
#
# PUBLIC repository and logs: nothing here prints a plan, a tfvars value, the bridge value or an org id. The log and
# summary carry addresses, actions, digests and the gate verdict only. The saved plan, its text and the gate report
# go to the state bucket's plan store (SSE-KMS), written once (If-None-Match).
#
# Environment:
#   AWS_REGION, STATE_BUCKET, STATE_KMS_KEY_ARN, TFVARS_PARAMETER  GitHub environment variables (account owner)
#   CI_ENVIRONMENT, CI_REQUIRED_REVIEWER (apply)                    pinned by the workflow
#   GH_TOKEN                                                         the job's github.token (actions: read), for this
#                                                                    repository's environment and run checks
#   BRIDGE_TOKEN                                                     the GitHub App installation token for
#                                                                    relayhistory-cloud: plan = bridge-plan
#                                                                    (Environments read), apply = bridge-apply (write)
#   GITHUB_REPOSITORY, GITHUB_SHA                                    set by Actions
#
# Baseline contract (terraform/examples/github-hosted-delivery-inbox-bridge/README.md, "CI contract"): the plan fetches
# ONLY the one variable through the single-variable REST endpoint and records its sha256 in the manifest; the apply
# re-fetches it and refuses on a digest mismatch. The exact fetched bytes reach Terraform as the LAST -var-file
# ({"live_baseline_value": ...}, built with jq --rawfile, never through $(...), which would strip trailing newlines),
# so nothing can override them; the private tfvars may not carry live_baseline_value at all.
set -euo pipefail
umask 077
die() { echo "bridge-ci: $*" >&2; exit 1; }
sha256() { sha256sum "$1" | cut -d' ' -f1; }
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
STACK=$ROOT/terraform/examples/github-hosted-delivery-inbox-bridge
GATE=$STACK/gate/bridge_gate.py
WORKFLOW=.github/workflows/hosted-delivery-inbox-bridge.yml
STATE_KEY=hosted/delivery-inbox-bridge.tfstate
PREFIX="plans/${STATE_KEY%.tfstate}"
VARIABLE_PATH=repos/AgentWorkforce/relayhistory-cloud/environments/production/variables/DELIVERY_INBOX_BRIDGE
TF=${TF_BIN:-terraform}

check_environment() {  # plan|apply. Its own step BEFORE any token or AWS credential, and again inside each mode.
  [ -n "${CI_ENVIRONMENT:-}" ] || die "CI_ENVIRONMENT is not set"
  local env_json branches
  env_json=$(gh api "repos/${GITHUB_REPOSITORY:?}/environments/$CI_ENVIRONMENT") || die "cannot read environment $CI_ENVIRONMENT"
  jq -e '.deployment_branch_policy.custom_branch_policies == true and .deployment_branch_policy.protected_branches == false' \
    <<<"$env_json" >/dev/null || die "environment $CI_ENVIRONMENT is not limited to custom deployment branches"
  branches=$(gh api "repos/$GITHUB_REPOSITORY/environments/$CI_ENVIRONMENT/deployment-branch-policies") \
    || die "cannot read the deployment branches of $CI_ENVIRONMENT"
  jq -e '[.branch_policies[]? | {name, type: (.type // "branch")}] == [{name: "main", type: "branch"}]' <<<"$branches" >/dev/null \
    || die "environment $CI_ENVIRONMENT must deploy from main only"
  if [ "$1" = apply ]; then
    [ -n "${CI_REQUIRED_REVIEWER:-}" ] || die "CI_REQUIRED_REVIEWER is not set"
    jq -e --arg who "$CI_REQUIRED_REVIEWER" '[.protection_rules[]? | select(.type == "required_reviewers") | .reviewers[]?
        | {type, login: .reviewer.login}] == [{type: "User", login: $who}]' <<<"$env_json" >/dev/null \
      || die "environment $CI_ENVIRONMENT must require exactly $CI_REQUIRED_REVIEWER as its only reviewer"
  fi
}

need_aws() {
  for v in AWS_REGION STATE_BUCKET STATE_KMS_KEY_ARN TFVARS_PARAMETER BRIDGE_TOKEN; do [ -n "${!v:-}" ] || die "$v is not set"; done
  for v in STATE_BUCKET STATE_KMS_KEY_ARN TFVARS_PARAMETER BRIDGE_TOKEN; do echo "::add-mask::${!v}"; done
}

put_once() {  # key file
  aws s3api put-object --bucket "$STATE_BUCKET" --key "$PREFIX/$1" --body "$2" --if-none-match '*' \
    --server-side-encryption aws:kms --ssekms-key-id "$STATE_KMS_KEY_ARN" >/dev/null || die "cannot write $1 once"
}
get() { aws s3api get-object --bucket "$STATE_BUCKET" --key "$PREFIX/$1" "$2" >/dev/null || die "cannot read $1"; }

fetch_tfvars() {  # out
  local resp
  resp=$(aws ssm get-parameter --name "$TFVARS_PARAMETER" --with-decryption --output json) || die "cannot read the tfvars parameter"
  TFVARS_VERSION=$(jq -er .Parameter.Version <<<"$resp")
  jq -j .Parameter.Value <<<"$resp" > "$1"; unset resp
  jq -e 'type == "object"' "$1" >/dev/null 2>&1 || die "the tfvars parameter is not a JSON object"
  # The baseline comes only from the live fetch: a private value would override it while the manifest hashed the real one.
  jq -e 'has("live_baseline_value") | not' "$1" >/dev/null || die "the tfvars parameter must not set live_baseline_value"
  jq -r '.. | strings | select(length >= 4)' "$1" | while IFS= read -r s; do echo "::add-mask::$s"; done
}

fetch_baseline() {  # out: the live value of exactly this one variable (never the list endpoint)
  local resp
  resp=$(GH_TOKEN=$BRIDGE_TOKEN gh api "$VARIABLE_PATH") || die "cannot read the live DELIVERY_INBOX_BRIDGE variable"
  jq -e '.name == "DELIVERY_INBOX_BRIDGE" and (.value | type == "string") and (.value | length > 0)' <<<"$resp" >/dev/null \
    || die "the live DELIVERY_INBOX_BRIDGE variable is missing or empty"
  jq -j .value <<<"$resp" > "$1"; unset resp
  echo "::add-mask::$(cat "$1")"
  jq -r '(.orgs? // []) | if type == "array" then .[] else empty end | strings' "$1" 2>/dev/null | while IFS= read -r s; do echo "::add-mask::$s"; done
}

tf() { GITHUB_TOKEN=$BRIDGE_TOKEN "$TF" -chdir="$STACK" "$@"; }

init() {
  tf init -input=false -no-color \
    -backend-config="bucket=$STATE_BUCKET" -backend-config="key=$STATE_KEY" -backend-config="region=$AWS_REGION" \
    -backend-config="encrypt=true" -backend-config="kms_key_id=$STATE_KMS_KEY_ARN" -backend-config="use_lockfile=true" >/dev/null
}

gate() { tf show -json "$1" | python3 -I "$GATE" /dev/stdin > "$2"; }

case "${1:-}" in
  check-environment)
    [ $# = 2 ] && [[ "$2" =~ ^(plan|apply)$ ]] || die "usage: check-environment plan|apply"
    check_environment "$2"; echo "environment $CI_ENVIRONMENT: protections verified for $2"
    ;;
  plan)
    [ $# = 3 ] || die "usage: plan <work> <run id>"
    WORK=$2; RUN=$3; mkdir -p "$WORK"; VARS=$WORK/bridge.tfvars.json; BASE=$WORK/baseline
    check_environment plan
    need_aws
    fetch_tfvars "$VARS"
    fetch_baseline "$BASE"
    BASEVARS=$WORK/baseline.tfvars.json
    jq -n --rawfile v "$BASE" '{live_baseline_value: $v}' > "$BASEVARS"   # the exact fetched bytes
    unset TF_VAR_live_baseline_value
    init
    # BASEVARS last: the later -var-file wins, so the fetched baseline is what Terraform sees.
    tf plan -input=false -no-color -lock-timeout=120s -var-file="$VARS" -var-file="$BASEVARS" -out="$WORK/tfplan" >/dev/null 2>"$WORK/plan.err" \
      || { echo "terraform plan failed; the error (masked) is in the plan store"; put_once "$RUN/plan.err" "$WORK/plan.err"; exit 1; }
    tf show -no-color "$WORK/tfplan" > "$WORK/plan.txt"
    status=0; gate "$WORK/tfplan" "$WORK/gate.txt" || status=$?
    plan_sha=$(sha256 "$WORK/tfplan")
    [ "$(jq -j .live_baseline_value "$BASEVARS" | sha256sum | cut -d' ' -f1)" = "$(sha256 "$BASE")" ] || die "the baseline input does not match the fetched bytes"
    jq -n --arg run "$RUN" --arg sha "$plan_sha" --arg base "$(sha256 "$BASE")" --arg ver "$TFVARS_VERSION" \
      --arg vars "$(sha256 "$VARS")" --arg commit "${GITHUB_SHA:-}" --arg wf "$WORKFLOW" \
      --argjson pass "$([ $status = 0 ] && echo true || echo false)" \
      '{schema_version: 1, plan_run_id: $run, plan_sha256: $sha, baseline_sha256: $base, tfvars_version: $ver,
        tfvars_sha256: $vars, commit: $commit, workflow: $wf, gate_pass: $pass}' > "$WORK/manifest.json"
    for f in tfplan plan.txt gate.txt; do put_once "$RUN/$f" "$WORK/$f"; done
    put_once "$RUN/manifest.json" "$WORK/manifest.json"
    rm -f "$BASE" "$BASEVARS" "$VARS"
    {
      echo "## DELIVERY_INBOX_BRIDGE plan"; echo
      echo "| | |"; echo "|---|---|"
      echo "| Plan run id | \`$RUN\` |"; echo "| Plan SHA-256 | \`$plan_sha\` |"
      echo "| tfvars version | $TFVARS_VERSION |"; echo "| Gate | $([ $status = 0 ] && echo PASS || echo REFUSED) |"; echo
      sed -E 's/^(REFUSED|PASS)/- \1/' "$WORK/gate.txt"; echo
      [ $status = 0 ] && echo "Apply exactly this plan: dispatch mode \`apply\`, plan_run_id \`$RUN\`, plan_sha256 \`$plan_sha\`."
    } > "$WORK/summary.md"
    exit $status
    ;;
  apply)
    [ $# = 5 ] || die "usage: apply <work> <run id> <plan run id> <plan sha256>"
    WORK=$2; RUN=$3; PLAN_RUN=$4; APPROVED=$5; mkdir -p "$WORK"; BASE=$WORK/baseline
    [[ "$PLAN_RUN" =~ ^[0-9]+-[0-9]+$ ]] || die "plan run id must be <run>-<attempt>"
    [[ "$APPROVED" =~ ^[0-9a-f]{64}$ ]] || die "plan sha256 must be 64 hex"
    check_environment apply
    need_aws
    get "$PLAN_RUN/manifest.json" "$WORK/manifest.json"
    m() { jq -er "$1" "$WORK/manifest.json"; }
    [ "$(m .schema_version)" = 1 ] || die "unsupported manifest"
    [ -n "${GITHUB_SHA:-}" ] && [ "$(m .commit)" = "$GITHUB_SHA" ] || die "plan $PLAN_RUN was made at another commit"
    [ "$(m .workflow)" = "$WORKFLOW" ] || die "plan $PLAN_RUN is not from this workflow"
    [ "$(m .plan_run_id)" = "$PLAN_RUN" ] || die "the manifest is not for plan run $PLAN_RUN"
    # The selected attempt, not the run's latest.
    run_json=$(gh api "repos/${GITHUB_REPOSITORY:?}/actions/runs/${PLAN_RUN%-*}/attempts/${PLAN_RUN##*-}") || die "cannot read plan run $PLAN_RUN"
    jq -e --arg wf "$WORKFLOW" --arg sha "$GITHUB_SHA" --argjson id "${PLAN_RUN%-*}" --argjson att "${PLAN_RUN##*-}" \
      '.id == $id and .run_attempt == $att and .path == $wf and .head_branch == "main" and .head_sha == $sha
      and .event == "workflow_dispatch" and .status == "completed" and .conclusion == "success"' <<<"$run_json" >/dev/null \
      || die "plan run $PLAN_RUN is not a successful $WORKFLOW dispatch on main at this commit"
    [ "$(m .plan_sha256)" = "$APPROVED" ] || die "plan $PLAN_RUN is not the approved digest"
    [ "$(m .gate_pass)" = true ] || die "plan $PLAN_RUN did not pass the gate"
    get "$PLAN_RUN/tfplan" "$WORK/tfplan"
    [ "$(sha256 "$WORK/tfplan")" = "$APPROVED" ] || die "the stored plan does not match its digest"
    fetch_baseline "$BASE"
    [ "$(sha256 "$BASE")" = "$(m .baseline_sha256)" ] || die "the live DELIVERY_INBOX_BRIDGE changed since the plan; plan again"
    rm -f "$BASE"
    init
    gate "$WORK/tfplan" "$WORK/gate.txt" || die "the gate refuses this plan at apply time"
    jq -n --arg run "$RUN" '{apply_run_id: $run}' > "$WORK/attempt.json"
    put_once "$PLAN_RUN/apply-attempt.json" "$WORK/attempt.json"   # one attempt per plan, ever
    rc=0; tf apply -input=false -no-color -lock-timeout=120s "$WORK/tfplan" >/dev/null 2>"$WORK/apply.err" || rc=$?
    jq -n --arg run "$RUN" --argjson rc "$rc" '{apply_run_id: $run, exit_code: $rc}' > "$WORK/result.json"
    put_once "$PLAN_RUN/apply-result.json" "$WORK/result.json"
    [ $rc = 0 ] || { put_once "$PLAN_RUN/apply.err" "$WORK/apply.err"; die "apply failed (exit $rc); the error is in the plan store"; }
    echo "## DELIVERY_INBOX_BRIDGE apply: plan \`$PLAN_RUN\` (\`$APPROVED\`) applied" > "$WORK/summary.md"
    ;;
  *) die "usage: check-environment|plan|apply ..." ;;
esac
