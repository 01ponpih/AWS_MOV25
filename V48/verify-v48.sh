#!/bin/bash
set -uo pipefail
export MSYS_NO_PATHCONV=1
export AWS_PAGER=""
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-eu-north-1}"
PREFIX="${PREFIX:-novatrix}"

echo "== 1. CloudFormation-stackar"
aws cloudformation list-stacks --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE \
  --query "StackSummaries[?starts_with(StackName, '$PREFIX-')].[StackName,StackStatus]" --output table

echo "== 2. Larm"
aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIX-" \
  --query "MetricAlarms[].[AlarmName,StateValue]" --output table

echo "== 3. Loggrupper"
aws logs describe-log-groups --log-group-name-prefix "/$PREFIX/" \
  --query "logGroups[].[logGroupName,retentionInDays]" --output table

echo "== 4. Serverless sajtkoll"
aws lambda invoke --function-name "$PREFIX-sajtkoll" --cli-binary-format raw-in-base64-out sajtkoll-svar.json >/dev/null && cat sajtkoll-svar.json

echo "== 5. SNS-prenumeration (PendingConfirmation = väntar på ditt klick i mailet)"
TOPIC=$(aws cloudformation describe-stacks --stack-name "$PREFIX-overvakning" --query "Stacks[0].Outputs[?OutputKey=='AlarmTopicArn'].OutputValue" --output text)
aws sns list-subscriptions-by-topic --topic-arn "$TOPIC" --query "Subscriptions[].[Protocol,SubscriptionArn]" --output table