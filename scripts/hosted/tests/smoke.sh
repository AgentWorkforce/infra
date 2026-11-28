#!/usr/bin/env bash
# Offline smoke test of session-pipeline-ci.sh with stub terraform and aws binaries (no AWS, no Terraform state).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); SCRIPT=$HERE/../session-pipeline-ci.sh
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/s3"
cat > "$T/bin/aws" <<'A'
#!/usr/bin/env bash
set -euo pipefail
S3=$STUB_S3
case "$1 $2" in
  "ssm get-parameter") jq -n --arg v "$(cat "$STUB_TFVARS")" '{Parameter: {Version: 3, Value: $v}}' ;;
  "s3api put-object")
    key=; body=; while [ $# -gt 0 ]; do case "$1" in --key) key=$2; shift;; --body) body=$2; shift;; esac; shift; done
    f="$S3/$(echo "$key" | tr / _)"; [ -e "$f" ] && { echo "PreconditionFailed" >&2; exit 254; }; cp "$body" "$f" ;;
  "s3api get-object")
    key=$6; out=$7; cp "$S3/$(echo "$key" | tr / _)" "$out" ;;
  *) echo "unexpected aws $*" >&2; exit 2 ;;
esac
A
cat > "$T/bin/terraform" <<'B'
#!/usr/bin/env bash
set -euo pipefail
for a in "$@"; do case "$a" in -out=*) echo "planbytes" > "${a#-out=}";; esac; done
case " $* " in
  *" init "*) exit 0 ;;
  *" plan "*) exit 0 ;;
  *" show -json "*) cat "$STUB_PLAN_JSON" ;;
  *" show -no-color "*) echo "plan text" ;;
  *" apply "*) echo applied >> "$STUB_S3/applied" ;;
esac
B
cat > "$T/bin/gh" <<'G'
#!/usr/bin/env bash
# gh api repos/<repo>/actions/runs/<id> or .../environments/<name>: the JSON in STUB_RUNS_DIR or STUB_ENVS_DIR, else 404.
case "$2" in */environments/*) d=$STUB_ENVS_DIR ;; *) d=$STUB_RUNS_DIR ;; esac
f="$d/${2##*/}.json"; [ -f "$f" ] && cat "$f" || { echo "HTTP 404" >&2; exit 1; }
G
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" TF_BIN=terraform STUB_S3=$T/s3
export AWS_REGION=us-east-1 STATE_BUCKET=b STATE_KEY=hosted/session-pipeline.tfstate STATE_KMS_KEY_ARN=k TFVARS_PARAMETER=/p
export GITHUB_SHA=c0ffee GITHUB_REPOSITORY=AgentWorkforce/infra STUB_RUNS_DIR=$T/runs STUB_ENVS_DIR=$T/envs; mkdir -p "$T/runs" "$T/envs"
okrun() { jq -n --arg wf "${2:-.github/workflows/hosted-session-pipeline.yml}" --arg c "${3:-success}" --arg sha "$GITHUB_SHA" \
  '{path: $wf, head_branch: "main", head_sha: $sha, event: "workflow_dispatch", status: "completed", conclusion: $c}' > "$T/runs/$1.json"; }
for r in 100 101 102; do okrun $r; done
echo '{"account_id":"111111111111"}' > "$T/vars"; export STUB_TFVARS=$T/vars
ESM=aws_lambda_event_source_mapping.events
export GATE_ALLOW="module.pipeline.$ESM:scaling_config.0.maximum_concurrency=20->25"
mk() { jq -n --argjson b "$1" --argjson a "$2" '{complete: true, errored: false, applyable: true, resource_changes: [
  {address: "module.pipeline.aws_lambda_event_source_mapping.events", change: {actions: ["update"], before: {scaling_config: [{maximum_concurrency: $b}]}, after: {scaling_config: [{maximum_concurrency: $a}]}, after_unknown: {}, importing: {id: "u"}}},
  {address: "aws_sqs_queue_policy.events", change: {actions: ["no-op"], before: {}, after: {}, importing: {id: "q"}}}]}' > "$T/plan.json"; }
export STUB_PLAN_JSON=$T/plan.json

mk 20 25
"$SCRIPT" plan "$T/w1" 100-1 >/dev/null
grep -q "Gate | PASS" "$T/w1/summary.md" || { echo "FAIL: approved plan should pass"; exit 1; }
sha=$(sha256sum "$T/w1/tfplan" | cut -d' ' -f1)
"$SCRIPT" apply "$T/a1" 200-1 100-1 "$sha" >/dev/null
[ "$(cat "$T/s3/applied")" = applied ] || { echo "FAIL: apply did not run"; exit 1; }
if "$SCRIPT" apply "$T/a2" 201-1 100-1 "$sha" >/dev/null 2>&1; then echo "FAIL: second apply of one plan allowed"; exit 1; fi

mk 20 30
if "$SCRIPT" plan "$T/w2" 101-1 >/dev/null 2>&1; then echo "FAIL: unapproved change passed"; exit 1; fi
grep -q "Gate | REFUSED" "$T/w2/summary.md" || { echo "FAIL: refused plan not reported"; exit 1; }
sha2=$(sha256sum "$T/w2/tfplan" | cut -d' ' -f1)
if "$SCRIPT" apply "$T/a3" 202-1 101-1 "$sha2" >/dev/null 2>&1; then echo "FAIL: refused plan applied"; exit 1; fi

mk 20 25
"$SCRIPT" plan "$T/w3" 102-1 >/dev/null
if "$SCRIPT" apply "$T/a4" 203-1 102-1 "$(printf '0%.0s' {1..64})" >/dev/null 2>&1; then echo "FAIL: wrong digest applied"; exit 1; fi
mk 20 30   # live drifted between plan and apply: the apply-time gate refuses
sha3=$(sha256sum "$T/w3/tfplan" | cut -d' ' -f1)
if "$SCRIPT" apply "$T/a5" 204-1 102-1 "$sha3" >/dev/null 2>&1; then echo "FAIL: apply-time gate not enforced"; exit 1; fi
GATE_ALLOW="" ; export GATE_ALLOW
if "$SCRIPT" apply "$T/a6" 205-1 102-1 "$sha3" >/dev/null 2>&1; then echo "FAIL: changed GATE_ALLOW accepted"; exit 1; fi
! grep -rq "111111111111" "$T/w1/summary.md" || { echo "FAIL: account id in summary"; exit 1; }
! grep -q "plans/hosted" "$T/w1/summary.md" || { echo "FAIL: private plan-store prefix in summary"; exit 1; }

# Apply binding: same commit, a successful run of this workflow.
mk 20 25; export GATE_ALLOW="module.pipeline.$ESM:scaling_config.0.maximum_concurrency=20->25"
okrun 110; "$SCRIPT" plan "$T/w4" 110-1 >/dev/null; sha4=$(sha256sum "$T/w4/tfplan" | cut -d' ' -f1)
if GITHUB_SHA=deadbeef "$SCRIPT" apply "$T/a7" 206-1 110-1 "$sha4" >/dev/null 2>&1; then echo "FAIL: apply at another commit"; exit 1; fi
okrun 110 .github/workflows/other.yml; if "$SCRIPT" apply "$T/a8" 207-1 110-1 "$sha4" >/dev/null 2>&1; then echo "FAIL: plan run of another workflow accepted"; exit 1; fi
okrun 110 .github/workflows/hosted-session-pipeline.yml failure; if "$SCRIPT" apply "$T/a9" 208-1 110-1 "$sha4" >/dev/null 2>&1; then echo "FAIL: failed plan run accepted"; exit 1; fi
[ ! -e "$T/s3/plans_hosted_session-pipeline_110-1_apply-attempt.json" ] || { echo "FAIL: an attempt was claimed before the binding checks"; exit 1; }

# Adoption: IMPORT_ONLY refuses the cap change even when GATE_ALLOW names it, and passes no-op imports.
okrun 120; okrun 121
if IMPORT_ONLY=true "$SCRIPT" plan "$T/w5" 120-1 >/dev/null 2>&1; then echo "FAIL: import-only passed a cap change"; exit 1; fi
export GATE_ALLOW=""; mk 20 20; jq '.resource_changes[0].change.actions = ["no-op"]' "$T/plan.json" > "$T/p2" && mv "$T/p2" "$T/plan.json"
IMPORT_ONLY=true "$SCRIPT" plan "$T/w6" 121-1 >/dev/null || { echo "FAIL: import-only refused no-op imports"; exit 1; }

# Bootstrap target: the policy-diff gate decides.
export CI_TARGET=bootstrap STATE_KEY=hosted/ci-bootstrap.tfstate
Q='{"Sid":"WriteEventsQueueAttributes","Effect":"Allow","Action":["sqs:SetQueueAttributes"],"Resource":"arn:aws:sqs:us-east-1:111111111111:p-session-events"}'
QSHA=$(printf '%s' "$Q" | python3 -I "$HERE/../../../terraform/examples/aws-hosted-session-pipeline-ci/gate/policy_diff_gate.py" --digest)
mkp() { jq -n --argjson extra "$1" '{complete: true, errored: false, applyable: true, resource_changes: [
  {address: "aws_iam_role_policy.ci[\"apply\"]", type: "aws_iam_role_policy", change: {actions: ["update"], after_unknown: {},
   before: {name: "n", role: "r", policy: ({Version: "2012-10-17", Statement: [{Sid: "WriteState", Effect: "Allow", Action: "s3:PutObject", Resource: "x"}]} | tojson)},
   after:  {name: "n", role: "r", policy: ({Version: "2012-10-17", Statement: ([{Sid: "WriteState", Effect: "Allow", Action: "s3:PutObject", Resource: "x"}] + $extra)} | tojson)}}}]}' > "$T/plan.json"; }
export GATE_ALLOW="aws_iam_role_policy.ci[\"apply\"]:+WriteEventsQueueAttributes@$QSHA"
mkp "[$Q]"
"$SCRIPT" plan "$T/b1" 300-1 >/dev/null
grep -q "Gate | PASS" "$T/b1/summary.md" && grep -q "(bootstrap)" "$T/b1/summary.md" || { echo "FAIL: approved grant should pass on the bootstrap target"; exit 1; }
mkp "[$Q, {\"Sid\":\"Extra\",\"Effect\":\"Allow\",\"Action\":\"iam:*\",\"Resource\":\"*\"}]"
if "$SCRIPT" plan "$T/b2" 301-1 >/dev/null 2>&1; then echo "FAIL: extra statement passed on the bootstrap target"; exit 1; fi
if CI_TARGET=elsewhere "$SCRIPT" plan "$T/b3" 302-1 >/dev/null 2>&1; then echo "FAIL: unknown CI_TARGET accepted"; exit 1; fi

# Environment protections (CI_ENVIRONMENT set, as in CI): plan needs a branch policy, apply also required reviewers.
export CI_TARGET=pipeline STATE_KEY=hosted/session-pipeline.tfstate GATE_ALLOW=""
mk 20 20; jq '.resource_changes[0].change.actions = ["no-op"]' "$T/plan.json" > "$T/p2" && mv "$T/p2" "$T/plan.json"
echo '{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}, "protection_rules": []}' > "$T/envs/p.json"
echo '{"deployment_branch_policy": null, "protection_rules": []}' > "$T/envs/open.json"
echo '{"deployment_branch_policy": {"custom_branch_policies": true}, "protection_rules": [{"type": "required_reviewers", "reviewers": [{"type": "User"}]}]}' > "$T/envs/a.json"
if CI_ENVIRONMENT=open "$SCRIPT" plan "$T/e1" 400-1 >/dev/null 2>&1; then echo "FAIL: unprotected plan environment accepted"; exit 1; fi
okrun 401; CI_ENVIRONMENT=p "$SCRIPT" plan "$T/e2" 401-1 >/dev/null || { echo "FAIL: branch-protected plan environment refused"; exit 1; }
sha5=$(sha256sum "$T/e2/tfplan" | cut -d' ' -f1)
if CI_ENVIRONMENT=p "$SCRIPT" apply "$T/e3" 402-1 401-1 "$sha5" >/dev/null 2>&1; then echo "FAIL: apply without required reviewers accepted"; exit 1; fi
if CI_TARGET=bootstrap CI_ENVIRONMENT=a "$SCRIPT" apply "$T/e4" 403-1 401-1 "$sha5" >/dev/null 2>&1; then echo "FAIL: plan of another target applied"; exit 1; fi
CI_ENVIRONMENT=a "$SCRIPT" apply "$T/e5" 404-1 401-1 "$sha5" >/dev/null || { echo "FAIL: protected apply refused"; exit 1; }
echo "smoke: 23 checks passed"
