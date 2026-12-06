#!/usr/bin/env bash
#
# An AWS-side spend backstop for one bench run, independent of the agent
# running it (whose broker credentials lapse within an hour if it exits).
#
#   BENCH_NAME=<run> BACKSTOP_USD=85 bench/relaycast/infra/cost-backstop.sh up|verify|down|status
#
# up (admin credentials; it creates IAM): an AWS Budget scoped to the run's lifecycle tag
# (purpose=<BENCH_NAME>, activated as a cost allocation tag) with ACTUAL and FORECASTED
# notifications at BACKSTOP_USD to an SNS topic, and a Lambda subscribed to it that:
#   - scales every node group of EKS cluster <BENCH_NAME> to 0 (min/desired 0),
#   - stops RDS instances <BENCH_NAME>-pg and <BENCH_NAME>-actors.
# It deletes nothing; what remains billing after it fires is the EKS control plane
# ($0.10/h), stopped-RDS storage and S3. Full teardown is still cluster.sh down.
#
# Cost Explorer lags by hours, so the Budget is the slow backstop. A one-time EventBridge
# Scheduler trigger fires the same Lambda at BACKSTOP_HOURS after `up` (default 16 h, which is
# about $80 at the bench's ~$5/h), with no lag. The agent's local meter, estimated from running
# instance and RDS hours at list price, stays the primary trigger.
#
# Admin order (each step must succeed before the next):
#   1. cost-backstop.sh up       Budget, SNS, Lambda, schedule (armed from this moment)
#   2. cost-backstop.sh verify   readback; stop here unless it prints "backstop verified"
#   3. cluster.sh up             the first billable resources
#   ...run...
#   4. cluster.sh down, then cost-backstop.sh down (exits 1 and lists residuals if any remain)
#
# The handler (cost-backstop/handler.py, offline tests in test_handler.py) runs every action
# separately and raises if any did not reach its target state, so SNS and Scheduler retry it and
# the failure stays in its logs. It reduces compute spend; it does not guarantee the cost
# ceiling (EKS, storage and data already spent keep billing).
set -euo pipefail
export TMPDIR="${TMPDIR:-$HOME/.agent-tmp}"; mkdir -p "$TMPDIR"
REGION="${AWS_REGION:-us-west-2}"
NAME="${BENCH_NAME:?BENCH_NAME}"
USD="${BACKSTOP_USD:-85}"
HOURS="${BACKSTOP_HOURS:-16}"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
[[ "$ACCOUNT" == 805532413586 ]] || { echo "refusing: not the sandbox account" >&2; exit 2; }
FN="${NAME}-cost-backstop"; TOPIC="${NAME}-cost-backstop"; ROLE="${NAME}-cost-backstop"; BUDGET="${NAME}-run"
aws_() { aws --region "$REGION" "$@"; }
HERE="$(cd "$(dirname "$0")" && pwd)"

TOPIC_ARN="arn:aws:sns:${REGION}:${ACCOUNT}:${TOPIC}"
FN_ARN="arn:aws:lambda:${REGION}:${ACCOUNT}:function:${FN}"

# probe <label> <not-found pattern> <command...>: prints "present", "absent" or "unreadable".
# Absence is only a successful command or a service's own not-found error; any other failure
# (AccessDenied, throttling, a network error) is "unreadable", never treated as gone.
probe() {
  local label="$1" missing="$2" err; shift 2
  if err="$("$@" 2>&1 >/dev/null)"; then echo present; return; fi
  if grep -Eq "$missing" <<<"$err"; then echo absent; return; fi
  echo "unreadable: ${err//$'\n'/ }" >&2
  echo unreadable
}

# Reports every backstop resource still present or unreadable; returns 1 if any is.
residual() {
  local left=0 state groups err
  check() {
    state="$(probe "$@")"
    case "$state" in
      absent) ;;
      present) echo "residual $1"; left=1 ;;
      *) echo "UNREADABLE $1 (cannot confirm it is gone)"; left=1 ;;
    esac
  }
  check "budget $BUDGET" 'NotFoundException' aws budgets describe-budget --account-id "$ACCOUNT" --budget-name "$BUDGET"
  check "lambda $FN" 'ResourceNotFoundException' aws_ lambda get-function --function-name "$FN"
  check "schedule $FN" 'ResourceNotFoundException' aws_ scheduler get-schedule --name "$FN"
  check "sns-topic $TOPIC" '\(NotFound\)|NotFoundException' aws_ sns get-topic-attributes --topic-arn "$TOPIC_ARN"
  check "iam-role $ROLE" 'NoSuchEntity' aws iam get-role --role-name "$ROLE"
  check "iam-role ${ROLE}-scheduler" 'NoSuchEntity' aws iam get-role --role-name "${ROLE}-scheduler"
  # A log group listing is absent only when it succeeds and comes back empty.
  if groups="$(aws_ logs describe-log-groups --log-group-name-prefix "/aws/lambda/$FN" --query 'logGroups[].logGroupName' --output text 2>&1)"; then
    [[ -z "$groups" || "$groups" == None ]] || { echo "residual log-group /aws/lambda/$FN"; left=1; }
  else
    echo "UNREADABLE log-group /aws/lambda/$FN (cannot confirm it is gone)"; left=1
  fi
  return "$left"
}

# Readback after up: each piece exists and is wired to the exact expected target.
verify() {
  local ok=1 kind sub state target expr endpoints
  for kind in ACTUAL FORECASTED; do
    sub="$(aws budgets describe-subscribers-for-notification --account-id "$ACCOUNT" --budget-name "$BUDGET" \
      --notification "NotificationType=$kind,ComparisonOperator=GREATER_THAN,Threshold=100,ThresholdType=PERCENTAGE" \
      --query "Subscribers[?SubscriptionType=='SNS'].Address" --output text 2>/dev/null)" || sub=""
    [[ "$sub" == "$TOPIC_ARN" ]] || { echo "budget $kind notification does not publish to $TOPIC_ARN (got: ${sub:-none})"; ok=0; }
  done
  endpoints="$(aws_ sns list-subscriptions-by-topic --topic-arn "$TOPIC_ARN" --query "Subscriptions[?Protocol=='lambda'].Endpoint" --output text 2>/dev/null)" || endpoints=""
  [[ " ${endpoints//$'\t'/ } " == *" $FN_ARN "* ]] || { echo "sns topic does not deliver to $FN_ARN (got: ${endpoints:-none})"; ok=0; }
  state="$(aws_ lambda get-function --function-name "$FN" --query 'Configuration.State' --output text 2>/dev/null)" || state=""
  [[ "$state" == Active ]] || { echo "lambda $FN not Active (got: ${state:-unreadable})"; ok=0; }
  read -r state target expr < <(aws_ scheduler get-schedule --name "$FN" --query '[State,Target.Arn,ScheduleExpression]' --output text 2>/dev/null || echo "- - -")
  [[ "$state" == ENABLED ]] || { echo "schedule $FN not ENABLED (got: $state)"; ok=0; }
  [[ "$target" == "$FN_ARN" ]] || { echo "schedule $FN targets $target, not $FN_ARN"; ok=0; }
  [[ "$expr" == at\(* ]] || { echo "schedule $FN is not a one-time at() schedule (got: $expr)"; ok=0; }
  ((ok)) && echo "backstop verified" || { echo "backstop NOT armed" >&2; return 1; }
}

case "${1:?up|verify|down|status}" in
  up)
    topic="$(aws_ sns create-topic --name "$TOPIC" --tags "Key=purpose,Value=$NAME" --query TopicArn --output text)"
    aws_ sns set-topic-attributes --topic-arn "$topic" --attribute-name Policy --attribute-value "$(printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"budgets.amazonaws.com"},"Action":"SNS:Publish","Resource":"%s"}]}' "$topic")"
    aws iam create-role --role-name "$ROLE" --tags "Key=purpose,Value=$NAME" \
      --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
    aws iam put-role-policy --role-name "$ROLE" --policy-name scale-down --policy-document "$(printf '{"Version":"2012-10-17","Statement":[
      {"Effect":"Allow","Action":["eks:ListNodegroups","eks:UpdateNodegroupConfig"],"Resource":["arn:aws:eks:%s:%s:cluster/%s","arn:aws:eks:%s:%s:nodegroup/%s/*"]},
      {"Effect":"Allow","Action":["rds:StopDBInstance","rds:DescribeDBInstances"],"Resource":["arn:aws:rds:%s:%s:db:%s-pg","arn:aws:rds:%s:%s:db:%s-actors"]},
      {"Effect":"Allow","Action":["logs:CreateLogGroup","logs:CreateLogStream","logs:PutLogEvents"],"Resource":"*"}]}' \
      "$REGION" "$ACCOUNT" "$NAME" "$REGION" "$ACCOUNT" "$NAME" "$REGION" "$ACCOUNT" "$NAME" "$REGION" "$ACCOUNT" "$NAME")"
    sleep 10 # IAM propagation before the function can assume the role
    work="$(mktemp -d)"; cp "$HERE/cost-backstop/handler.py" "$work/index.py"; (cd "$work" && zip -q fn.zip index.py)
    fn="$(aws_ lambda create-function --function-name "$FN" --runtime python3.12 --handler index.handler \
      --role "arn:aws:iam::${ACCOUNT}:role/${ROLE}" --zip-file "fileb://$work/fn.zip" --timeout 60 \
      --environment "Variables={BENCH_NAME=$NAME}" --tags "purpose=$NAME" --query FunctionArn --output text)"
    rm -rf "$work"
    aws_ lambda add-permission --function-name "$FN" --statement-id sns --action lambda:InvokeFunction \
      --principal sns.amazonaws.com --source-arn "$topic" >/dev/null
    aws_ sns subscribe --topic-arn "$topic" --protocol lambda --notification-endpoint "$fn" >/dev/null
    aws budgets create-budget --account-id "$ACCOUNT" \
      --budget "$(printf '{"BudgetName":"%s","BudgetLimit":{"Amount":"%s","Unit":"USD"},"TimeUnit":"MONTHLY","BudgetType":"COST","CostFilters":{"TagKeyValue":["user:purpose$%s"]}}' "$BUDGET" "$USD" "$NAME")" \
      --notifications-with-subscribers "$(printf '[{"Notification":{"NotificationType":"ACTUAL","ComparisonOperator":"GREATER_THAN","Threshold":100,"ThresholdType":"PERCENTAGE"},"Subscribers":[{"SubscriptionType":"SNS","Address":"%s"}]},{"Notification":{"NotificationType":"FORECASTED","ComparisonOperator":"GREATER_THAN","Threshold":100,"ThresholdType":"PERCENTAGE"},"Subscribers":[{"SubscriptionType":"SNS","Address":"%s"}]}]' "$topic" "$topic")"
    aws iam create-role --role-name "${ROLE}-scheduler" --tags "Key=purpose,Value=$NAME" \
      --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"scheduler.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
    aws iam put-role-policy --role-name "${ROLE}-scheduler" --policy-name invoke --policy-document "$(printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"lambda:InvokeFunction","Resource":"%s"}]}' "$fn")"
    sleep 10
    at="$(date -u -d "+${HOURS} hours" +%Y-%m-%dT%H:%M:%S)"
    aws_ scheduler create-schedule --name "$FN" --schedule-expression "at(${at})" --flexible-time-window Mode=OFF \
      --action-after-completion DELETE \
      --target "$(printf '{"Arn":"%s","RoleArn":"arn:aws:iam::%s:role/%s-scheduler"}' "$fn" "$ACCOUNT" "$ROLE")" >/dev/null
    echo "backstop armed: budget $BUDGET at \$$USD and a one-time trigger at ${at}Z -> $FN" ;;
  down)
    aws_ scheduler delete-schedule --name "$FN" 2>/dev/null || true
    aws iam delete-role-policy --role-name "${ROLE}-scheduler" --policy-name invoke 2>/dev/null || true
    aws iam delete-role --role-name "${ROLE}-scheduler" 2>/dev/null || true
    aws budgets delete-budget --account-id "$ACCOUNT" --budget-name "$BUDGET" 2>/dev/null || true
    aws_ lambda delete-function --function-name "$FN" 2>/dev/null || true
    aws iam delete-role-policy --role-name "$ROLE" --policy-name scale-down 2>/dev/null || true
    aws iam delete-role --role-name "$ROLE" 2>/dev/null || true
    aws_ sns delete-topic --topic-arn "$TOPIC_ARN" 2>/dev/null || true
    aws_ logs delete-log-group --log-group-name "/aws/lambda/$FN" 2>/dev/null || true
    # Deletes above tolerate "already gone"; the readback is what decides.
    if residual; then echo "backstop removed: no residuals"; else echo "backstop teardown INCOMPLETE (see residuals above)" >&2; exit 1; fi ;;
  verify) verify ;;
  status)
    aws budgets describe-budget --account-id "$ACCOUNT" --budget-name "$BUDGET" --query 'Budget.[BudgetLimit.Amount,CalculatedSpend.ActualSpend.Amount,CalculatedSpend.ForecastedSpend.Amount]' --output text ;;
  *) echo "up|down|status" >&2; exit 2 ;;
esac
