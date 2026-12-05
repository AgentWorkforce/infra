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
echo "$1 $2" >> "$S3/aws.calls"
case "$1 $2" in
  "ssm get-parameter") jq -n --arg v "$(cat "$STUB_TFVARS")" '{Parameter: {Version: 3, Value: $v}}' ;;
  "sts get-caller-identity")
    [ "$*" = "sts get-caller-identity --region $AWS_REGION --query Account --output json" ] || exit 2
    if [ "${STUB_STS_FAIL:-}" = 1 ]; then
      echo "private-sts-stdout-canary"
      echo "private-sts-stderr-canary" >&2
      exit 254
    fi
    jq -n --arg account "${STUB_CALLER_ACCOUNT:-111111111111}" '$account' ;;
  "s3api put-object")
    if [ "${STUB_UPLOAD_FAIL:-}" = 1 ]; then echo "private-upload-error-canary" >&2; exit 254; fi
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
  *" init "*)
    echo init >> "$STUB_S3/init.calls"
    if [ "${STUB_INIT_FAIL:-}" = 1 ]; then
      echo "Error: Failed to install provider"
      echo "private-init-stdout-canary"
      echo "private-init-stderr-canary" >&2
      exit 1
    fi
    exit 0 ;;
  *" plan "*)
    printf '%s\n' "$@" > "$STUB_S3/plan.args"
    if [ "${STUB_PLAN_FAIL:-}" = 1 ]; then
      printf '%s\n' '{"type":"diagnostic","diagnostic":{"severity":"error","summary":"AccessDenied","detail":"private-plan-stdout-canary","address":"module.pipeline.aws_sqs_queue.events[\"private-plan-index-canary\"]"}}'
      printf '%s\n' 'private-plan-stderr-canary' >&2
      exit 1
    fi
    ;;
  *" show -json "*) cat "$STUB_PLAN_JSON" ;;
  *" show -no-color "*) echo "plan text" ;;
  *" apply "*) echo applied >> "$STUB_S3/applied" ;;
esac
B
cat > "$T/bin/gh" <<'G'
#!/usr/bin/env bash
# gh api: repos/<repo>/actions/runs/<id>/attempts/<n> -> STUB_RUNS_DIR/<id>-<n>.json;
# repos/<repo>/environments/<name>[/deployment-branch-policies] -> STUB_ENVS_DIR/<name>[.branches].json; else 404.
case "$2" in
  */actions/runs/*/attempts/*) r=${2#*/actions/runs/}; f="$STUB_RUNS_DIR/${r%%/*}-${2##*/}.json" ;;
  */environments/*/deployment-branch-policies) e=${2#*/environments/}; f="$STUB_ENVS_DIR/${e%%/*}.branches.json" ;;
  */environments/*) f="$STUB_ENVS_DIR/${2##*/}.json" ;;
  *) f=/nonexistent ;;
esac
[ -f "$f" ] && cat "$f" || { echo "HTTP 404" >&2; exit 1; }
G
chmod +x "$T/bin/"*
# Offline: the runner checks environments only when CI_ENVIRONMENT is set (each case sets it explicitly), even when the
# suite itself runs inside GitHub Actions.
unset GITHUB_ACTIONS CI_ENVIRONMENT QUEUE_DELAY_TARGET INDEXER_MAX_CONCURRENCY
export PATH="$T/bin:$PATH" TF_BIN=terraform STUB_S3=$T/s3
export AWS_REGION=us-east-1 STATE_BUCKET=b STATE_KEY=hosted/session-pipeline.tfstate STATE_KMS_KEY_ARN=k TFVARS_PARAMETER=/p
export GITHUB_SHA=c0ffee GITHUB_REPOSITORY=AgentWorkforce/infra STUB_RUNS_DIR=$T/runs STUB_ENVS_DIR=$T/envs; mkdir -p "$T/runs" "$T/envs"
okrun() { jq -n --arg wf "${2:-.github/workflows/hosted-session-pipeline.yml}" --arg c "${3:-success}" --arg sha "$GITHUB_SHA" \
  --argjson id "$1" --argjson att "${4:-1}" '{id: $id, run_attempt: $att, path: $wf, head_branch: "main", head_sha: $sha,
  event: "workflow_dispatch", status: "completed", conclusion: $c}' > "$T/runs/$1-${4:-1}.json"; }
export IMPORT_ONLY=false
for r in 100 101 102; do okrun $r; done
echo '{"account_id":"111111111111","region":"us-east-1"}' > "$T/vars"; export STUB_TFVARS=$T/vars
ESM=aws_lambda_event_source_mapping.events
export GATE_ALLOW="module.pipeline.$ESM:scaling_config.0.maximum_concurrency=20->25"
mk() { jq -n --argjson b "$1" --argjson a "$2" '{complete: true, errored: false, applyable: true, resource_changes: [
  {address: "module.pipeline.aws_lambda_event_source_mapping.events", change: {actions: ["update"], before: {scaling_config: [{maximum_concurrency: $b}]}, after: {scaling_config: [{maximum_concurrency: $a}]}, after_unknown: {}}},
  {address: "aws_sqs_queue_policy.events", change: {actions: ["no-op"], before: {}, after: {}}}]}' > "$T/plan.json"; }
mk_imports() {
  mk 20 20
  jq '.resource_changes[].change |= (.actions = ["no-op"] | .importing = {id: "import-fixture"})' "$T/plan.json" > "$T/p2"
  mv "$T/p2" "$T/plan.json"
}
export STUB_PLAN_JSON=$T/plan.json

mk 20 25
for cap in 25 20; do
  if QUEUE_DELAY_TARGET=10 INDEXER_MAX_CONCURRENCY="$cap" "$SCRIPT" plan "$T/mixed" 107-1 >"$T/mixed.log" 2>&1; then
    echo "FAIL: combined cap and queue delay operations were accepted"; exit 1
  fi
  grep -q "select one hosted operation per run" "$T/mixed.log" \
    || { echo "FAIL: runner did not check combined operations"; exit 1; }
done
INDEXER_MAX_CONCURRENCY=25 GATE_ALLOW='module.pipeline.aws_sqs_queue.events:delay_seconds=30->10' \
  "$SCRIPT" plan "$T/w1" 100-1 >/dev/null
grep -q "Gate | PASS" "$T/w1/summary.md" || { echo "FAIL: approved plan should pass"; exit 1; }
awk '/^-var-file=/{vars=NR} /^-var=max_concurrency=25$/{cap=NR} END{exit !(vars && cap > vars)}' "$T/s3/plan.args" \
  || { echo "FAIL: the review-pinned cap did not override the private tfvars"; exit 1; }
sha=$(sha256sum "$T/w1/tfplan" | cut -d' ' -f1)
if QUEUE_DELAY_TARGET=10 "$SCRIPT" apply "$T/queue_cap_wrong" 220-1 100-1 "$sha" >"$T/queue_cap_wrong.log" 2>&1; then
  echo "FAIL: queue delay apply accepted the mapping cap plan"; exit 1
fi
grep -q "GATE_ALLOW changed since the plan" "$T/queue_cap_wrong.log" \
  || { echo "FAIL: queue delay apply did not check the mapping cap plan gate"; exit 1; }
[ ! -e "$T/s3/plans_hosted_session-pipeline_100-1_apply-attempt.json" ] \
  || { echo "FAIL: queue delay apply claimed the mapping cap plan"; exit 1; }
INDEXER_MAX_CONCURRENCY=25 "$SCRIPT" apply "$T/a1" 200-1 100-1 "$sha" >/dev/null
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

if INDEXER_MAX_CONCURRENCY=20 "$SCRIPT" apply "$T/rollbackfwd" 221-1 102-1 "$sha3" >"$T/rollbackfwd.log" 2>&1; then
  echo "FAIL: rollback apply accepted a forward cap plan"; exit 1
fi
grep -Fq "GATE_ALLOW changed since the plan" "$T/rollbackfwd.log" \
  || { echo "FAIL: rollback apply did not check the forward cap plan binding"; exit 1; }
[ ! -e "$T/s3/plans_hosted_session-pipeline_102-1_apply-attempt.json" ] \
  || { echo "FAIL: rollback apply claimed the forward cap plan"; exit 1; }

# The queue workflow pins one change per direction and binds each apply to its own plan.
mk_queue_delay() {
  jq -n --argjson before "$1" --argjson after "$2" '{
  complete: true, applyable: true, resource_changes: [{
    address: "module.pipeline.aws_sqs_queue.events",
    change: {actions: ["update"], before: {delay_seconds: $before}, after: {delay_seconds: $after}, after_unknown: {}}
  }]
}' > "$T/plan.json"
}
okrun 103
okrun 104
mk_queue_delay 30 10
if QUEUE_DELAY_TARGET=10 IMPORT_ONLY=true "$SCRIPT" plan "$T/qadopt" 105-1 >"$T/qadopt.log" 2>&1; then
  echo "FAIL: adoption accepted a queue delay target"; exit 1
fi
if CI_TARGET=bootstrap QUEUE_DELAY_TARGET=10 "$SCRIPT" plan "$T/qbootstrap" 106-1 >"$T/qbootstrap.log" 2>&1; then
  echo "FAIL: bootstrap accepted a queue delay target"; exit 1
fi
grep -q 'queue delay requires post-adoption pipeline mode' "$T/qadopt.log" \
  || { echo "FAIL: adoption did not check the queue delay scope"; exit 1; }
grep -q 'queue delay requires post-adoption pipeline mode' "$T/qbootstrap.log" \
  || { echo "FAIL: bootstrap did not check the queue delay scope"; exit 1; }
REPORT_PLAN_FAILURE=true QUEUE_DELAY_TARGET=10 GATE_ALLOW="module.pipeline.$ESM:scaling_config.0.maximum_concurrency=20->25" \
  "$SCRIPT" plan "$T/qdelay" 103-1 >/dev/null
grep -q 'Gate | PASS' "$T/qdelay/summary.md" \
  || { echo "FAIL: queue delay plan summary missing"; exit 1; }
awk '/^-var-file=/{vars=NR} /^-var=delivery_delay_seconds=10$/{delay=NR} END{exit !(vars && delay > vars)}' "$T/s3/plan.args" \
  || { echo "FAIL: queue delay target did not override private tfvars"; exit 1; }
queue_sha=$(sha256sum "$T/qdelay/tfplan" | cut -d' ' -f1)
if IMPORT_ONLY=true "$SCRIPT" apply "$T/qapply" 215-1 103-1 "$queue_sha" >"$T/qapply.log" 2>&1; then
  echo "FAIL: adoption apply accepted the queue delay plan"; exit 1
fi
grep -q 'IMPORT_ONLY changed since the plan' "$T/qapply.log" \
  || { echo "FAIL: adoption apply did not check the queue plan mode"; exit 1; }
if QUEUE_DELAY_TARGET=30 "$SCRIPT" apply "$T/qreverse_wrong" 216-1 103-1 "$queue_sha" >"$T/qreverse_wrong.log" 2>&1; then
  echo "FAIL: rollback apply accepted the forward queue delay plan"; exit 1
fi
grep -q 'GATE_ALLOW changed since the plan' "$T/qreverse_wrong.log" \
  || { echo "FAIL: rollback apply did not check the forward queue plan gate"; exit 1; }
if INDEXER_MAX_CONCURRENCY=20 "$SCRIPT" apply "$T/cap_queue_wrong" 222-1 103-1 "$queue_sha" >"$T/cap_queue_wrong.log" 2>&1; then
  echo "FAIL: cap rollback apply accepted a queue delay plan"; exit 1
fi
grep -Fq "GATE_ALLOW changed since the plan" "$T/cap_queue_wrong.log" \
  || { echo "FAIL: cap rollback apply did not check the queue delay plan binding"; exit 1; }
[ ! -e "$T/s3/plans_hosted_session-pipeline_103-1_apply-attempt.json" ] \
  || { echo "FAIL: a mismatched apply claimed the forward queue delay plan"; exit 1; }
QUEUE_DELAY_TARGET=10 "$SCRIPT" apply "$T/qforward" 217-1 103-1 "$queue_sha" >/dev/null
mk_queue_delay 10 30
QUEUE_DELAY_TARGET=30 "$SCRIPT" plan "$T/qrestore" 104-1 >/dev/null
restore_sha=$(sha256sum "$T/qrestore/tfplan" | cut -d' ' -f1)
if QUEUE_DELAY_TARGET=10 "$SCRIPT" apply "$T/qforward_wrong" 218-1 104-1 "$restore_sha" >"$T/qforward_wrong.log" 2>&1; then
  echo "FAIL: forward apply accepted the queue delay rollback plan"; exit 1
fi
grep -q 'GATE_ALLOW changed since the plan' "$T/qforward_wrong.log" \
  || { echo "FAIL: forward apply did not check the rollback queue plan gate"; exit 1; }
[ ! -e "$T/s3/plans_hosted_session-pipeline_104-1_apply-attempt.json" ] \
  || { echo "FAIL: forward apply claimed the queue delay rollback plan"; exit 1; }
QUEUE_DELAY_TARGET=30 "$SCRIPT" apply "$T/qreverse" 219-1 104-1 "$restore_sha" >/dev/null
[ "$(grep -c '^applied$' "$T/s3/applied")" = 3 ] \
  || { echo "FAIL: both matching queue delay applies must succeed"; exit 1; }

okrun 108
mk 25 20
INDEXER_MAX_CONCURRENCY=20 "$SCRIPT" plan "$T/wrollback" 108-1 >/dev/null
grep -Fq "Gate | PASS" "$T/wrollback/summary.md" || { echo "FAIL: exact cap rollback plan rejected"; exit 1; }
awk '/^-var-file=/{vars=NR} /^-var=max_concurrency=20$/{cap=NR} END{exit !(vars && cap > vars)}' "$T/s3/plan.args" \
  || { echo "FAIL: rollback cap did not override the private tfvars"; exit 1; }
rollback_sha=$(sha256sum "$T/wrollback/tfplan" | cut -d' ' -f1)
if INDEXER_MAX_CONCURRENCY=25 "$SCRIPT" apply "$T/fwdrollback" 223-1 108-1 "$rollback_sha" >"$T/fwdrollback.log" 2>&1; then
  echo "FAIL: forward apply accepted a cap rollback plan"; exit 1
fi
grep -Fq "GATE_ALLOW changed since the plan" "$T/fwdrollback.log" \
  || { echo "FAIL: forward apply did not check the cap rollback plan binding"; exit 1; }
if QUEUE_DELAY_TARGET=30 "$SCRIPT" apply "$T/queue_cap_rollback_wrong" 224-1 108-1 "$rollback_sha" >"$T/queue_cap_rollback_wrong.log" 2>&1; then
  echo "FAIL: queue rollback apply accepted the cap rollback plan"; exit 1
fi
grep -Fq "GATE_ALLOW changed since the plan" "$T/queue_cap_rollback_wrong.log" \
  || { echo "FAIL: queue rollback apply did not check the cap rollback plan binding"; exit 1; }
[ ! -e "$T/s3/plans_hosted_session-pipeline_108-1_apply-attempt.json" ] \
  || { echo "FAIL: mismatched apply claimed the cap rollback plan"; exit 1; }
INDEXER_MAX_CONCURRENCY=20 "$SCRIPT" apply "$T/arollback" 225-1 108-1 "$rollback_sha" >/dev/null
[ "$(grep -c '^applied$' "$T/s3/applied")" = 4 ] \
  || { echo "FAIL: exact cap rollback apply did not run"; exit 1; }

# Apply binding: same commit, a successful run of this workflow.
mk 20 25; export GATE_ALLOW="module.pipeline.$ESM:scaling_config.0.maximum_concurrency=20->25"
okrun 110; "$SCRIPT" plan "$T/w4" 110-1 >/dev/null; sha4=$(sha256sum "$T/w4/tfplan" | cut -d' ' -f1)
if GITHUB_SHA=deadbeef "$SCRIPT" apply "$T/a7" 206-1 110-1 "$sha4" >/dev/null 2>&1; then echo "FAIL: apply at another commit"; exit 1; fi
okrun 110 .github/workflows/other.yml; if "$SCRIPT" apply "$T/a8" 207-1 110-1 "$sha4" >/dev/null 2>&1; then echo "FAIL: plan run of another workflow accepted"; exit 1; fi
okrun 110 .github/workflows/hosted-session-pipeline.yml failure; if "$SCRIPT" apply "$T/a9" 208-1 110-1 "$sha4" >/dev/null 2>&1; then echo "FAIL: failed plan run accepted"; exit 1; fi
[ ! -e "$T/s3/plans_hosted_session-pipeline_110-1_apply-attempt.json" ] || { echo "FAIL: an attempt was claimed before the binding checks"; exit 1; }

# The selected attempt is bound: attempt 2 of the run is not attempt 1.
okrun 110 .github/workflows/hosted-session-pipeline.yml success 2; rm -f "$T/runs/110-1.json"
if "$SCRIPT" apply "$T/a10" 209-1 110-1 "$sha4" >/dev/null 2>&1; then echo "FAIL: another attempt of the plan run accepted"; exit 1; fi
cp "$T/s3/plans_hosted_session-pipeline_100-1_manifest.json" "$T/m100"; okrun 110
jq '.plan_run_id = "999-1"' "$T/s3/plans_hosted_session-pipeline_110-1_manifest.json" > "$T/mx" && cp "$T/mx" "$T/s3/plans_hosted_session-pipeline_110-1_manifest.json"
if "$SCRIPT" apply "$T/a11" 210-1 110-1 "$sha4" >/dev/null 2>&1; then echo "FAIL: manifest of another plan run accepted"; exit 1; fi

# Adoption: IMPORT_ONLY must be set; true refuses any GATE_ALLOW and the cap change, and checks the expected imports.
okrun 120; okrun 121; okrun 122
if (unset IMPORT_ONLY; "$SCRIPT" plan "$T/w7" 122-1 >/dev/null 2>&1); then echo "FAIL: missing IMPORT_ONLY accepted"; exit 1; fi
if IMPORT_ONLY=true "$SCRIPT" plan "$T/w5" 120-1 >/dev/null 2>&1; then echo "FAIL: import-only accepted a GATE_ALLOW"; exit 1; fi
export GATE_ALLOW=""
mk_imports
jq '.resource_changes[0].change |= (.actions = ["update"] | .after.scaling_config[0].maximum_concurrency = 25)' \
  "$T/plan.json" > "$T/p2"
mv "$T/p2" "$T/plan.json"
if IMPORT_ONLY=true "$SCRIPT" plan "$T/w8" 123-1 >/dev/null 2>&1; then echo "FAIL: import-only passed a cap change"; exit 1; fi
grep -Fq "module.pipeline.$ESM: update is not approved" "$T/w8/gate.txt" \
  || { echo "FAIL: import-only did not refuse the cap update"; exit 1; }
mk_imports
export GATE_EXPECT="module.pipeline.$ESM:scaling_config.0.maximum_concurrency=20"
IMPORT_ONLY=true "$SCRIPT" plan "$T/w6" 121-1 >/dev/null || { echo "FAIL: import-only refused the expected no-op imports"; exit 1; }
if IMPORT_ONLY=true GATE_EXPECT="module.pipeline.$ESM:scaling_config.0.maximum_concurrency=25" "$SCRIPT" plan "$T/w9" 124-1 >/dev/null 2>&1; then echo "FAIL: wrong expected cap passed"; exit 1; fi
unset GATE_EXPECT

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

# Environment protections, checked before any AWS call (the workflow runs check-environment before credentials).
export CI_TARGET=pipeline STATE_KEY=hosted/session-pipeline.tfstate GATE_ALLOW=""
mk_imports
pol='{"protected_branches": false, "custom_branch_policies": true}'
rev() { jq -n --arg who "$1" '[{type: "required_reviewers", reviewers: [{type: "User", reviewer: {login: $who}}]}]'; }
echo "{\"deployment_branch_policy\": $pol, \"protection_rules\": []}" > "$T/envs/p.json"
echo '{"branch_policies": [{"name": "main", "type": "branch"}]}' > "$T/envs/p.branches.json"
echo "{\"deployment_branch_policy\": $pol, \"protection_rules\": $(rev khaliqgant)}" > "$T/envs/a.json"; cp "$T/envs/p.branches.json" "$T/envs/a.branches.json"
echo "{\"deployment_branch_policy\": $pol, \"protection_rules\": $(rev someone-else)}" > "$T/envs/r.json"; cp "$T/envs/p.branches.json" "$T/envs/r.branches.json"
echo '{"deployment_branch_policy": null, "protection_rules": []}' > "$T/envs/open.json"
echo '{"deployment_branch_policy": {"protected_branches": true, "custom_branch_policies": false}, "protection_rules": []}' > "$T/envs/prot.json"
echo "{\"deployment_branch_policy\": $pol, \"protection_rules\": []}" > "$T/envs/dev.json"; echo '{"branch_policies": [{"name": "dev", "type": "branch"}]}' > "$T/envs/dev.branches.json"
echo "{\"deployment_branch_policy\": $pol, \"protection_rules\": []}" > "$T/envs/two.json"; echo '{"branch_policies": [{"name": "main", "type": "branch"}, {"name": "*", "type": "branch"}]}' > "$T/envs/two.branches.json"
export CI_REQUIRED_REVIEWER=khaliqgant
rm -f "$T/s3/aws.calls"
for e in open prot dev two; do
  if CI_ENVIRONMENT=$e "$SCRIPT" check-environment plan >/dev/null 2>&1; then echo "FAIL: environment $e accepted"; exit 1; fi
done
if CI_ENVIRONMENT=r "$SCRIPT" check-environment apply >/dev/null 2>&1; then echo "FAIL: wrong required reviewer accepted"; exit 1; fi
mixed='[{"type": "required_reviewers", "reviewers": [{"type": "User", "reviewer": {"login": "khaliqgant"}}, {"type": "Team", "reviewer": {"slug": "infra"}}]}]'
echo "{\"deployment_branch_policy\": $pol, \"protection_rules\": $mixed}" > "$T/envs/m.json"; cp "$T/envs/p.branches.json" "$T/envs/m.branches.json"
mixed2="[$(rev khaliqgant | jq -c '.[0]'), $(rev someone-else | jq -c '.[0]')]"
echo "{\"deployment_branch_policy\": $pol, \"protection_rules\": $mixed2}" > "$T/envs/m2.json"; cp "$T/envs/p.branches.json" "$T/envs/m2.branches.json"
if CI_ENVIRONMENT=m "$SCRIPT" check-environment apply >/dev/null 2>&1; then echo "FAIL: designated reviewer plus a team accepted"; exit 1; fi
if CI_ENVIRONMENT=m2 "$SCRIPT" check-environment apply >/dev/null 2>&1; then echo "FAIL: designated reviewer plus another user accepted"; exit 1; fi
if CI_ENVIRONMENT=p "$SCRIPT" check-environment apply >/dev/null 2>&1; then echo "FAIL: apply environment without reviewers accepted"; exit 1; fi
[ ! -e "$T/s3/aws.calls" ] || { echo "FAIL: check-environment made an AWS call"; exit 1; }
CI_ENVIRONMENT=p "$SCRIPT" check-environment plan >/dev/null && CI_ENVIRONMENT=a "$SCRIPT" check-environment apply >/dev/null \
  || { echo "FAIL: protected environments refused"; exit 1; }
for wf in "$HERE/../../../.github/workflows/hosted-session-pipeline.yml" "$HERE/../../../.github/workflows/hosted-session-pipeline-bootstrap.yml"; do
  [ "$(grep -c 'check-environment' "$wf")" = 2 ] || { echo "FAIL: $wf does not check both environments"; exit 1; }
  awk '/check-environment/{c=NR} /configure-aws-credentials/{if (!c || c > NR) bad=1; c=0} END{exit bad}' "$wf" \
    || { echo "FAIL: $wf assumes AWS credentials before checking its environment"; exit 1; }
done
okrun 401; CI_ENVIRONMENT=p "$SCRIPT" plan "$T/e2" 401-1 >/dev/null || { echo "FAIL: protected plan refused"; exit 1; }
sha5=$(sha256sum "$T/e2/tfplan" | cut -d' ' -f1)
if CI_TARGET=bootstrap CI_ENVIRONMENT=a "$SCRIPT" apply "$T/e4" 403-1 401-1 "$sha5" >/dev/null 2>&1; then echo "FAIL: plan of another target applied"; exit 1; fi
CI_ENVIRONMENT=a "$SCRIPT" apply "$T/e5" 404-1 401-1 "$sha5" >/dev/null || { echo "FAIL: protected apply refused"; exit 1; }

# Masking: a multi-line private value is masked line by line; no raw line of it reaches the log.
export CI_TARGET=pipeline STATE_KEY=hosted/session-pipeline.tfstate GATE_ALLOW="" IMPORT_ONLY=false
cp "$T/vars" "$T/vars.bak"
jq -n '{account_id: "111111111111", region: "us-east-1", note: "first-line-canary-AAAA\nsecond-line-canary-BBBB\n50%-pct-canary-CCCC"}' > "$T/vars"
mk_imports
okrun 500; out=$("$SCRIPT" plan "$T/m1" 500-1 2>&1 || true)
for c in first-line-canary-AAAA second-line-canary-BBBB; do
  grep -qx "::add-mask::$c" <<<"$out" || { echo "FAIL: $c not masked as its own line"; exit 1; }
done
grep -qx "::add-mask::50%25-pct-canary-CCCC" <<<"$out" || { echo "FAIL: % not encoded in mask command"; exit 1; }
if grep -v '^::add-mask::' <<<"$out" | grep -q -- "-canary-"; then echo "FAIL: a private line reached the log unmasked"; exit 1; fi
cp "$T/vars.bak" "$T/vars"

# Incremental adoption reaches the gate and is bound into the manifest.
okrun 501; jq '.resource_changes[1].change.importing = null' "$T/plan.json" > "$T/p2" && mv "$T/p2" "$T/plan.json"
IMPORT_ONLY=true GATE_INCREMENTAL="module.pipeline.$ESM" "$SCRIPT" plan "$T/i1" 501-1 >/dev/null || { echo "FAIL: incremental adoption refused"; exit 1; }
[ "$(jq -r .gate_incremental "$T/s3/plans_hosted_session-pipeline_501-1_manifest.json")" = "module.pipeline.$ESM" ] || { echo "FAIL: GATE_INCREMENTAL not in manifest"; exit 1; }
if IMPORT_ONLY=false GATE_INCREMENTAL="x" "$SCRIPT" plan "$T/i2" 502-1 >/dev/null 2>&1; then echo "FAIL: GATE_INCREMENTAL accepted without IMPORT_ONLY"; exit 1; fi
# Over SSM's 8 KB limit the parameter holds "gzip+base64:<data>"; it must decode to the same tfvars. Garbage is refused.
okrun 601; okrun 602; okrun 603
"$SCRIPT" plan "$T/gz0" 601-1 >/dev/null
printf 'gzip+base64:%s' "$(printf %s "$(cat "$T/vars")" | gzip -9c | base64 | tr -d '\n')" > "$T/vars.gz"
STUB_TFVARS=$T/vars.gz "$SCRIPT" plan "$T/gz1" 602-1 >/dev/null || { echo "FAIL: gzip+base64 tfvars refused"; exit 1; }
vsha() { jq -r .tfvars_sha256 "$T"/s3/*"$1"_manifest.json; }
[ -n "$(vsha 601-1)" ] && [ "$(vsha 601-1)" = "$(vsha 602-1)" ] || { echo "FAIL: gzip+base64 tfvars decoded differently"; exit 1; }
printf 'gzip+base64:not-base64!!' > "$T/vars.bad"
if STUB_TFVARS=$T/vars.bad "$SCRIPT" plan "$T/gz2" 603-1 >/dev/null 2>&1; then echo "FAIL: invalid gzip+base64 tfvars accepted"; exit 1; fi
# Initialization failures preserve both streams privately and never proceed to plan/apply.
before_applies=$(wc -l < "$T/s3/applied")
for mode in plan apply; do
  if [ "$mode" = plan ]; then
    if REPORT_PLAN_FAILURE=true STUB_INIT_FAIL=1 "$SCRIPT" plan "$T/init-plan" 701-1 >"$T/init-public.log" 2>&1; then
      echo "FAIL: failed initialization allowed plan"; exit 1
    fi
    grep -Fq '| provider | `unavailable` |' "$T/init-plan/summary.md" \
      || { echo "FAIL: missing safe init diagnostic row"; exit 1; }
    if grep -q 'private-init-.*-canary' "$T/init-plan/summary.md"; then
      echo "FAIL: private init output leaked to public summary"; exit 1
    fi
    run=701-1
  else
    okrun 602
    gzsha=$(sha256sum "$T/gz1/tfplan" | cut -d' ' -f1)
    if STUB_INIT_FAIL=1 "$SCRIPT" apply "$T/init-apply" 702-1 602-1 "$gzsha" >"$T/init-public.log" 2>&1; then
      echo "FAIL: failed initialization allowed apply"; exit 1
    fi
    run=702-1
  fi
  private_error="$T/s3/plans_hosted_session-pipeline_${run}_init.err"
  grep -qx "private-init-stdout-canary" "$private_error" && grep -qx "private-init-stderr-canary" "$private_error" \
    || { echo "FAIL: init diagnostics were not saved privately"; exit 1; }
  if grep -q 'private-init-.*-canary' "$T/init-public.log"; then echo "FAIL: private init output leaked to public log"; exit 1; fi
  grep -q 'terraform init failed' "$T/init-public.log" || { echo "FAIL: missing safe init failure message"; exit 1; }
  [ ! -e "$T/s3/plans_hosted_session-pipeline_${run}_manifest.json" ] || { echo "FAIL: failed init produced a plan manifest"; exit 1; }
done
for mode in plan apply; do
  work="$T/init-upload-$mode"
  if [ "$mode" = plan ]; then
    args=(plan "$work" 703-1)
  else
    args=(apply "$work" 704-1 602-1 "$gzsha")
  fi
  if STUB_INIT_FAIL=1 STUB_UPLOAD_FAIL=1 "$SCRIPT" "${args[@]}" >"$T/init-public.log" 2>&1; then
    echo "FAIL: failed diagnostic upload allowed $mode"; exit 1
  fi
  grep -q 'private diagnostic upload failed for run' "$T/init-public.log" \
    || { echo "FAIL: missing safe diagnostic upload failure message"; exit 1; }
  grep -q 'private-upload-error-canary' "$work/init-upload.err" \
    || { echo "FAIL: upload error was not retained privately"; exit 1; }
  if grep -q 'private-.*-canary' "$T/init-public.log"; then echo "FAIL: private diagnostic upload error leaked"; exit 1; fi
  if [ "$mode" = plan ] && [ -e "$work/tfplan" ]; then echo "FAIL: failed diagnostic upload proceeded to plan"; exit 1; fi
done
[ "$(wc -l < "$T/s3/applied")" = "$before_applies" ] || { echo "FAIL: failed init proceeded to apply"; exit 1; }

# Identity failures are classified before Terraform init and expose no bindings.
jq '.region = "us-west-2"' "$T/vars" > "$T/wrong-region"
jq 'del(.region)' "$T/vars" > "$T/missing-region"
jq '.region += "\n"' "$T/vars" > "$T/region-newline"
jq '.account_id += "\n"' "$T/vars" > "$T/account-newline"
init_before=$(wc -l < "$T/s3/init.calls")
identity_failure() {
  local scenario=$1 category=$2
  shift 2
  local work="$T/identity-$scenario" log="$T/identity-$scenario.log"
  if env REPORT_PLAN_FAILURE=true "$@" "$SCRIPT" plan "$work" 704-1 >"$log" 2>&1; then
    echo "FAIL: identity precheck allowed $scenario"; exit 1
  fi
  grep -Fq "| $category | \`unavailable\` |" "$work/summary.md" \
    || { echo "FAIL: missing safe identity summary for $scenario"; exit 1; }
  # Ignore existing GitHub mask-registration commands when checking visible logs.
  if sed '/^::add-mask::/d' "$log" | grep -Eq '111111111111|222222222222|us-east-1|us-west-2|private-sts-'; then
    echo "FAIL: identity information leaked to the public log"; exit 1
  fi
  if grep -Eq '111111111111|222222222222|us-east-1|us-west-2|private-sts-' "$work/summary.md"; then
    echo "FAIL: identity information leaked to the public summary"; exit 1
  fi
}
identity_failure wrong-account 'identity mismatch' STUB_CALLER_ACCOUNT=222222222222
identity_failure wrong-region 'identity mismatch' STUB_TFVARS="$T/wrong-region"
identity_failure missing-region 'identity inputs invalid' STUB_TFVARS="$T/missing-region"
identity_failure region-newline 'identity inputs invalid' STUB_TFVARS="$T/region-newline"
identity_failure account-newline 'identity inputs invalid' STUB_TFVARS="$T/account-newline"
identity_failure sts-error 'identity check failed' STUB_STS_FAIL=1
identity_failure malformed-sts 'identity check failed' STUB_CALLER_ACCOUNT=private-sts-response-canary
identity_failure sts-account-newline 'identity check failed' STUB_CALLER_ACCOUNT=$'111111111111\n'
[ "$(wc -l < "$T/s3/init.calls")" = "$init_before" ] \
  || { echo "FAIL: Terraform was initialized after a failed identity precheck"; exit 1; }
[ ! -e "$T/s3/plans_hosted_session-pipeline_704-1_manifest.json" ] \
  || { echo "FAIL: identity mismatch produced a plan manifest"; exit 1; }

# A failed plan never writes a manifest. Only its classified diagnostic is public.
if REPORT_PLAN_FAILURE=true STUB_PLAN_FAIL=1 "$SCRIPT" plan "$T/plan-fail" 705-1 >"$T/plan-public.log" 2>&1; then
  echo "FAIL: Terraform failure permitted a plan"; exit 1
fi
grep -Fxq -- '-json' "$T/s3/plan.args" || { echo "FAIL: expected Terraform's diagnostic stream"; exit 1; }
grep -Fq '| provider auth | `module.pipeline.aws_sqs_queue.events` |' "$T/plan-fail/summary.md" \
  || { echo "FAIL: missing safe plan diagnostic row"; exit 1; }
private_plan_error="$T/s3/plans_hosted_session-pipeline_705-1_plan.err"
for canary in private-plan-stdout-canary private-plan-stderr-canary private-plan-index-canary; do
  grep -Fq "$canary" "$private_plan_error" || { echo "FAIL: diagnostic was not stored privately"; exit 1; }
  if grep -Fq "$canary" "$T/plan-fail/summary.md" "$T/plan-public.log"; then
    echo "FAIL: private diagnostic leaked"; exit 1
  fi
done
[ ! -e "$T/s3/plans_hosted_session-pipeline_705-1_manifest.json" ] \
  || { echo "FAIL: failed Terraform plan produced a plan manifest"; exit 1; }

if REPORT_PLAN_FAILURE=true STUB_PLAN_FAIL=1 STUB_UPLOAD_FAIL=1 "$SCRIPT" plan "$T/plan-upload" 706-1 >"$T/plan-upload.log" 2>&1; then
  echo "FAIL: failed diagnostic upload permitted a plan"; exit 1
fi
grep -Fq '| provider auth | `module.pipeline.aws_sqs_queue.events` |' "$T/plan-upload/summary.md" \
  || { echo "FAIL: private upload failure suppressed the safe summary"; exit 1; }
grep -Fxq 'private-upload-error-canary' "$T/plan-upload/plan-upload.err" \
  || { echo "FAIL: private plan diagnostic upload was not attempted"; exit 1; }
if grep -Fq 'private-upload-error-canary' "$T/plan-upload.log"; then
  echo "FAIL: private diagnostic upload error leaked"; exit 1
fi
python3 "$HERE/test_plan_failure_summary.py"
echo "smoke: all checks passed"
