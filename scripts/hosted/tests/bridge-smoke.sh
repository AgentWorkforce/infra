#!/usr/bin/env bash
# Offline smoke test of delivery-inbox-bridge-ci.sh with stub gh, terraform and aws (no GitHub, AWS or state).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); SCRIPT=$HERE/../delivery-inbox-bridge-ci.sh
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/s3"
cat > "$T/bin/gh" <<'G'
#!/usr/bin/env bash
set -euo pipefail
p=$2; echo "$p token=${GH_TOKEN:-}" >> "$STUB_LOG"
case "$p" in
  */environments/production/variables/DELIVERY_INBOX_BRIDGE) cat "$STUB_VAR" ;;
  */deployment-branch-policies) cat "$STUB_BRANCHES" ;;
  */actions/runs/*/attempts/*) cat "$STUB_RUN" ;;
  */environments/*) cat "$STUB_ENV" ;;
  *) echo "unexpected gh $*" >&2; exit 2 ;;
esac
G
cat > "$T/bin/aws" <<'A'
#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
  "ssm get-parameter") jq -n --rawfile v "$STUB_TFVARS" '{Parameter: {Version: 7, Value: $v}}' ;;
  "s3api put-object")
    key=; body=; while [ $# -gt 0 ]; do case "$1" in --key) key=$2; shift;; --body) body=$2; shift;; esac; shift; done
    f="$STUB_S3/$(echo "$key" | tr / _)"; [ -e "$f" ] && { echo "PreconditionFailed" >&2; exit 254; }; cp "$body" "$f" ;;
  "s3api get-object") cp "$STUB_S3/$(echo "$6" | tr / _)" "$7" ;;
  *) echo "unexpected aws $*" >&2; exit 2 ;;
esac
A
cat > "$T/bin/terraform" <<'B'
#!/usr/bin/env bash
set -euo pipefail
last=; for a in "$@"; do case "$a" in -out=*) echo "planbytes" > "${a#-out=}";; -var-file=*) last=${a#-var-file=};; esac; done
case " $* " in
  *" init "*) exit 0 ;;
  *" plan "*) [ "$GITHUB_TOKEN" = "$EXPECT_TF_TOKEN" ] || exit 3
    [ -z "${TF_VAR_live_baseline_value:-}" ] || { echo "baseline must not come from the environment" >&2; exit 1; }
    # The last -var-file wins in Terraform: record what it would see as live_baseline_value, byte for byte.
    jq -e 'has("live_baseline_value")' "$last" >/dev/null || { echo "baseline is not the last -var-file" >&2; exit 1; }
    jq -j .live_baseline_value "$last" > "$STUB_S3/seen-baseline" ;;
  *" show -json "*) cat "$STUB_PLAN_JSON" ;;
  *" show -no-color "*) echo "plan text" ;;
  *" apply "*) [ "$GITHUB_TOKEN" = "$EXPECT_TF_TOKEN" ] || exit 3; echo applied >> "$STUB_S3/applied" ;;
esac
B
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" STUB_S3=$T/s3 STUB_LOG=$T/gh.log
export AWS_REGION=us-east-1 STATE_BUCKET=bucket STATE_KMS_KEY_ARN=key TFVARS_PARAMETER=/p
export GITHUB_REPOSITORY=AgentWorkforce/infra GITHUB_SHA=abc123 GH_TOKEN=gh-actions-token
export STUB_TFVARS=$T/tfvars.json STUB_ENV=$T/env.json STUB_BRANCHES=$T/branches.json STUB_RUN=$T/run.json STUB_VAR=$T/var.json STUB_PLAN_JSON=$T/plan.json
ok() { echo "  ok: $1"; n=$((n+1)); }
fail() { echo "FAIL: $1"; exit 1; }
n=0
env_json() { jq -n --argjson pb "$1" --arg who "$2" '{deployment_branch_policy: {custom_branch_policies: true, protected_branches: $pb},
  protection_rules: [{type: "required_reviewers", reviewers: [{type: "User", reviewer: {login: $who}}]}]}' > "$STUB_ENV"; }
echo '{"branch_policies":[{"name":"main","type":"branch"}]}' > "$STUB_BRANCHES"
var() { jq -n --arg v "$1" '{name: "DELIVERY_INBOX_BRIDGE", value: $v}' > "$STUB_VAR"; }
LIVE='{"version":1,"mode":"on","orgs":["SECRETORG1"]}'
mkplan() {  # extra resource change? (true|false)
  jq -n --argjson extra "$1" '{complete: true, errored: false, applyable: true, resource_changes: ([
    {address: "github_actions_environment_variable.delivery_inbox_bridge", change: {actions: ["no-op"], importing: {id: "x"},
      before: {repository: "r", environment: "production", variable_name: "DELIVERY_INBOX_BRIDGE", value: "SECRETORG1"},
      after: {repository: "r", environment: "production", variable_name: "DELIVERY_INBOX_BRIDGE", value: "SECRETORG1"}, after_unknown: {}}}]
    + (if $extra then [{address: "github_actions_variable.other", change: {actions: ["create"], before: null, after: {}, after_unknown: {}}}] else [] end))}' > "$STUB_PLAN_JSON"; }
run_json() { jq -n --argjson id "$1" --argjson att "$2" --arg c "$3" '{id: $id, run_attempt: $att, path: ".github/workflows/hosted-delivery-inbox-bridge.yml",
  head_branch: "main", head_sha: "abc123", event: "workflow_dispatch", status: "completed", conclusion: $c}' > "$STUB_RUN"; }

# --- plan side
export CI_ENVIRONMENT=hosted-bridge-plan BRIDGE_TOKEN=plan-app-token EXPECT_TF_TOKEN=plan-app-token
echo '{"mode":"on"}' > "$STUB_TFVARS"
env_json false khaliqgant; var "$LIVE"; mkplan false
out=$("$SCRIPT" plan "$T/w1" 100-1 2>&1) || fail "happy plan: $out"
grep -q "Gate | PASS" "$T/w1/summary.md" || fail "happy plan not PASS"
grep -q "environments/production/variables/DELIVERY_INBOX_BRIDGE token=plan-app-token" "$STUB_LOG" || fail "baseline not fetched with the plan App token"
! grep -q "/variables token=\|/variables\$" "$STUB_LOG" || fail "the list endpoint was used"
! grep -rq SECRETORG1 "$T/w1/summary.md" <<<"$out" || fail "org id printed"
grep -q "::add-mask::SECRETORG1" <<<"$out" || fail "org id not masked"
jq -e --arg h "$(printf '%s' "$LIVE" | sha256sum | cut -d' ' -f1)" '.baseline_sha256 == $h and .tfvars_version == "7" and .commit == "abc123"' "$T/s3/plans_hosted_delivery-inbox-bridge_100-1_manifest.json" >/dev/null || fail "manifest fields"
cmp -s "$T/s3/seen-baseline" <(printf '%s' "$LIVE") || fail "terraform did not see the fetched baseline"
ok "happy plan: baseline fetched with the plan token, masked, digests in the manifest"
PLAN_SHA=$(sha256sum "$T/w1/tfplan" | cut -d' ' -f1)

env_json true khaliqgant; : > "$STUB_LOG"
if "$SCRIPT" check-environment plan >/dev/null 2>&1; then fail "protected-branches environment accepted"; fi
if "$SCRIPT" plan "$T/w2" 101-1 >/dev/null 2>&1; then fail "plan ran with a wrong environment"; fi
! grep -q variables/DELIVERY_INBOX_BRIDGE "$STUB_LOG" || fail "baseline fetched before the environment check"
ok "wrong environment protection refused before any token or baseline fetch"
env_json false khaliqgant

echo '{"mode":"on","live_baseline_value":"{\"version\":1,\"mode\":\"off\"}"}' > "$STUB_TFVARS"
out=$("$SCRIPT" plan "$T/w4" 103-1 2>&1) && fail "tfvars carrying live_baseline_value accepted"
grep -q "must not set live_baseline_value" <<<"$out" || fail "tfvars refusal reason: $out"
[ ! -e "$T/s3/plans_hosted_delivery-inbox-bridge_103-1_manifest.json" ] || fail "manifest written despite the refusal"
ok "private tfvars carrying live_baseline_value refused (fail closed)"
echo '{"mode":"on"}' > "$STUB_TFVARS"

NL=$(printf '%s\n\n' "$LIVE"; printf x); NL=${NL%x}   # the baseline with two trailing newlines, kept exactly
var "$NL"
"$SCRIPT" plan "$T/w5" 104-1 >/dev/null 2>&1 || fail "trailing-newline baseline plan failed"
cmp -s "$T/s3/seen-baseline" <(printf '%s' "$NL") || fail "trailing newlines were lost on the way to terraform"
jq -e --arg h "$(printf '%s' "$NL" | sha256sum | cut -d' ' -f1)" '.baseline_sha256 == $h' "$T/s3/plans_hosted_delivery-inbox-bridge_104-1_manifest.json" >/dev/null || fail "trailing-newline digest differs"
ok "a baseline with trailing newlines reaches terraform byte-exact, and the manifest digest is of those bytes"
var "$LIVE"

mkplan false; jq '.resource_changes += [{address: "github_actions_variable.other", change: {actions: ["no-op"], importing: {id: "y"}, before: {}, after: {}, after_unknown: {}}}]' "$STUB_PLAN_JSON" > "$T/p.json" && mv "$T/p.json" "$STUB_PLAN_JSON"
if "$SCRIPT" plan "$T/w6" 105-1 >/dev/null 2>&1; then fail "unrelated no-op import passed"; fi
mkplan false; jq '.resource_changes[0].change.actions = ["update"] | .resource_changes[0].change.after.value = "OTHER"' "$STUB_PLAN_JSON" > "$T/p.json" && mv "$T/p.json" "$STUB_PLAN_JSON"
if "$SCRIPT" plan "$T/w7" 106-1 >/dev/null 2>&1; then fail "bridge import combined with an update passed"; fi
ok "an unrelated no-op import and a bridge import+update are refused"

mkplan true
if "$SCRIPT" plan "$T/w3" 102-1 >/dev/null 2>&1; then fail "extra resource change passed"; fi
grep -q "Gate | REFUSED" "$T/w3/summary.md" || fail "refusal not reported"
ok "plan with an extra resource change refused"
mkplan false

# --- apply side
export CI_ENVIRONMENT=hosted-bridge CI_REQUIRED_REVIEWER=khaliqgant BRIDGE_TOKEN=apply-app-token EXPECT_TF_TOKEN=apply-app-token
env_json false someoneelse
if "$SCRIPT" check-environment apply >/dev/null 2>&1; then fail "apply environment with another reviewer accepted"; fi
ok "apply environment without khaliqgant as the sole reviewer refused"
env_json false khaliqgant

run_json 100 2 success
if "$SCRIPT" apply "$T/a1" 200-1 100-1 "$PLAN_SHA" >/dev/null 2>&1; then fail "another run attempt accepted"; fi
run_json 100 1 failure
if "$SCRIPT" apply "$T/a1" 200-1 100-1 "$PLAN_SHA" >/dev/null 2>&1; then fail "a failed plan run accepted"; fi
ok "another or failed run attempt refused"
run_json 100 1 success

var '{"version":1,"mode":"on","orgs":["SECRETORG1","SECRETORG2"]}'
out=$("$SCRIPT" apply "$T/a2" 201-1 100-1 "$PLAN_SHA" 2>&1) && fail "baseline mismatch accepted"
grep -q "changed since the plan" <<<"$out" || fail "mismatch reason: $out"
[ ! -e "$T/s3/applied" ] && [ ! -e "$T/s3/plans_hosted_delivery-inbox-bridge_100-1_apply-attempt.json" ] || fail "mismatch claimed the attempt or applied"
ok "baseline digest mismatch at apply refused before the attempt is claimed"
var "$LIVE"

if "$SCRIPT" apply "$T/a3" 202-1 100-1 "$(printf '0%.0s' {1..64})" >/dev/null 2>&1; then fail "wrong plan digest accepted"; fi
ok "wrong plan digest refused"

out=$("$SCRIPT" apply "$T/a4" 203-1 100-1 "$PLAN_SHA" 2>&1) || fail "happy apply: $out"
[ "$(cat "$T/s3/applied")" = applied ] || fail "apply did not run"
grep -q "DELIVERY_INBOX_BRIDGE token=apply-app-token" "$STUB_LOG" || fail "baseline not re-fetched with the apply token"
ok "happy apply: baseline re-fetched with the apply token, exact plan applied"
if "$SCRIPT" apply "$T/a5" 204-1 100-1 "$PLAN_SHA" >/dev/null 2>&1; then fail "second apply of one plan allowed"; fi
ok "second apply of the same plan refused"
echo "bridge smoke: $n checks passed"
