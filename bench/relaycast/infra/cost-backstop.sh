#!/usr/bin/env bash
#
# An AWS-side spend backstop for one bench run, independent of the agent
# running it (whose broker credentials lapse within an hour if it exits).
#
#   BENCH_NAME=<run> BACKSTOP_USD=85 bench/relaycast/infra/cost-backstop.sh up|down|status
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
# down: deletes the Budget, topic, Lambda and its role. Run before cluster.sh down's audit.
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

handler() {
  cat <<'PY'
import boto3, os
def handler(event, context):
    name, region = os.environ["BENCH_NAME"], os.environ["AWS_REGION"]
    eks, rds = boto3.client("eks", region), boto3.client("rds", region)
    for group in eks.list_nodegroups(clusterName=name).get("nodegroups", []):
        eks.update_nodegroup_config(clusterName=name, nodegroupName=group,
                                    scalingConfig={"minSize": 0, "desiredSize": 0, "maxSize": 1})
    for arm in ("pg", "actors"):
        try:
            rds.stop_db_instance(DBInstanceIdentifier=f"{name}-{arm}")
        except rds.exceptions.DBInstanceNotFoundFault:
            pass
        except rds.exceptions.InvalidDBInstanceStateFault:
            pass
    print(f"cost backstop fired for {name}")
PY
}

case "${1:?up|down|status}" in
  up)
    topic="$(aws_ sns create-topic --name "$TOPIC" --tags "Key=purpose,Value=$NAME" --query TopicArn --output text)"
    aws_ sns set-topic-attributes --topic-arn "$topic" --attribute-name Policy --attribute-value "$(printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"budgets.amazonaws.com"},"Action":"SNS:Publish","Resource":"%s"}]}' "$topic")"
    aws iam create-role --role-name "$ROLE" --tags "Key=purpose,Value=$NAME" \
      --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
    aws iam put-role-policy --role-name "$ROLE" --policy-name scale-down --policy-document "$(printf '{"Version":"2012-10-17","Statement":[
      {"Effect":"Allow","Action":["eks:ListNodegroups","eks:UpdateNodegroupConfig"],"Resource":["arn:aws:eks:%s:%s:cluster/%s","arn:aws:eks:%s:%s:nodegroup/%s/*"]},
      {"Effect":"Allow","Action":"rds:StopDBInstance","Resource":["arn:aws:rds:%s:%s:db:%s-pg","arn:aws:rds:%s:%s:db:%s-actors"]},
      {"Effect":"Allow","Action":["logs:CreateLogGroup","logs:CreateLogStream","logs:PutLogEvents"],"Resource":"*"}]}' \
      "$REGION" "$ACCOUNT" "$NAME" "$REGION" "$ACCOUNT" "$NAME" "$REGION" "$ACCOUNT" "$NAME" "$REGION" "$ACCOUNT" "$NAME")"
    sleep 10 # IAM propagation before the function can assume the role
    work="$(mktemp -d)"; handler >"$work/index.py"; (cd "$work" && zip -q fn.zip index.py)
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
    topic="arn:aws:sns:${REGION}:${ACCOUNT}:${TOPIC}"
    aws_ sns delete-topic --topic-arn "$topic" 2>/dev/null || true
    aws_ logs delete-log-group --log-group-name "/aws/lambda/$FN" 2>/dev/null || true
    echo "backstop removed" ;;
  status)
    aws budgets describe-budget --account-id "$ACCOUNT" --budget-name "$BUDGET" --query 'Budget.[BudgetLimit.Amount,CalculatedSpend.ActualSpend.Amount,CalculatedSpend.ForecastedSpend.Amount]' --output text ;;
  *) echo "up|down|status" >&2; exit 2 ;;
esac
