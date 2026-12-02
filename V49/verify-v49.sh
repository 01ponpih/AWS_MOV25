#!/bin/bash
# Samlar bevis för alla delmoment. Användning: bash verify-v49.sh
set -uo pipefail
export AWS_PAGER=""
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-eu-north-1}"
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")" || exit 1

PREFIX="${PREFIX:-nordvik}"
BUCKET_OWNER="${BUCKET_OWNER:-01ponpih}"
BACKUP_BUCKET="${BACKUP_BUCKET:-$PREFIX-backup-$BUCKET_OWNER-01}"
ASG="$PREFIX-web-asg"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
WEB_ROLE_ARN="arn:aws:iam::$ACCOUNT_ID:role/$PREFIX-web-role"

stack_out() { aws cloudformation describe-stacks --stack-name "$1" --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text; }
simulate() {
  aws iam simulate-principal-policy --policy-source-arn "$1" --action-names "$2" --resource-arns "$3" \
    --query 'EvaluationResults[0].EvalDecision' --output text 2>&1
}

echo "=========================================="
echo " V49 Verification (Nordvik)"
echo "=========================================="

echo ""
echo "== 0. Region (all data ska ligga i Sverige = eu-north-1)"
echo "   Region: $AWS_DEFAULT_REGION"
aws ec2 describe-vpcs --filters "Name=tag:Name,Values=$PREFIX-vpc" --query 'Vpcs[0].[VpcId,CidrBlock]' --output text

echo ""
echo "== 1. CloudFormation-stackar (sju, versionshanterade i repot)"
aws cloudformation list-stacks --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE \
  --query "StackSummaries[?starts_with(StackName, '$PREFIX-')].[StackName,StackStatus]" --output table

echo ""
echo "== 2. Nätverk: subnät (publika för ALB och servrar, privata för databas och EFS)"
aws ec2 describe-subnets --filters "Name=tag:Name,Values=$PREFIX-*" \
  --query "sort_by(Subnets,&Tags[?Key=='Name']|[0].Value)[].[Tags[?Key=='Name']|[0].Value,CidrBlock,AvailabilityZone,MapPublicIpOnLaunch]" --output table

echo ""
echo "== 3. Säkerhetsgrupper: vem får släppa in vad (defense in depth)"
for sg in alb web db efs; do
  echo "   $PREFIX-$sg-sg:"
  aws ec2 describe-security-groups --filters "Name=tag:Name,Values=$PREFIX-$sg-sg" \
    --query 'SecurityGroups[0].IpPermissions[].[IpProtocol,FromPort,ToPort,join(`,`,IpRanges[].CidrIp),join(`,`,UserIdGroupPairs[].GroupId)]' --output text | sed 's/^/     /'
done
echo "   (80 från internet bara på ALB. Servrarna: 80 bara från ALB:ns grupp och 22 bara från AdminCidr. Databasen och EFS: bara från servrarnas grupp.)"

echo ""
echo "== 4. Databasen: aldrig nåbar från internet, krypterad, i två zoner"
aws rds describe-db-instances --db-instance-identifier "$PREFIX-db" \
  --query 'DBInstances[0].[DBInstanceIdentifier,DBInstanceClass,Engine,PubliclyAccessible,StorageEncrypted,MultiAZ,AvailabilityZone,SecondaryAvailabilityZone]' --output table

echo ""
echo "== 5. EFS (uppladdade filer): krypterat, en mount target per zon"
EFS_ID=$(aws efs describe-file-systems --query "FileSystems[?Name=='$PREFIX-efs'].FileSystemId | [0]" --output text)
aws efs describe-file-systems --file-system-id "$EFS_ID" --query 'FileSystems[0].[FileSystemId,Encrypted,ThroughputMode]' --output table
aws efs describe-mount-targets --file-system-id "$EFS_ID" --query 'MountTargets[].[MountTargetId,AvailabilityZoneName,LifeCycleState]' --output table

echo ""
echo "== 6. Backup-bucketen: versionering, kryptering, blockerad publik åtkomst, 30 dagars livscykel"
aws s3api get-bucket-versioning --bucket "$BACKUP_BUCKET" --query 'Status' --output text
aws s3api get-bucket-encryption --bucket "$BACKUP_BUCKET" --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm' --output text
aws s3api get-public-access-block --bucket "$BACKUP_BUCKET" --query 'PublicAccessBlockConfiguration' --output text
aws s3api get-bucket-lifecycle-configuration --bucket "$BACKUP_BUCKET" \
  --query 'Rules[].[ID,Filter.Prefix||Prefix,Expiration.Days,NoncurrentVersionExpiration.NoncurrentDays]' --output table
echo "   Innehåll (db = databasdumpar, files = filkopia):"
aws s3 ls "s3://$BACKUP_BUCKET/db/" 2>/dev/null | tail -3
aws s3 ls "s3://$BACKUP_BUCKET/files/" --recursive --summarize 2>/dev/null | tail -2
echo "   (Tomt innan första backupen körts. Kör: KEY_FILE=... bash backup-nu.sh)"

echo ""
echo "== 7. IAM: grupper, roller och vad de får göra"
for g in it-drift extern-konsult; do
  echo "   Grupp $PREFIX-$g (medlemmar: $(aws iam get-group --group-name "$PREFIX-$g" --query 'Users[].UserName' --output text))"
  aws iam list-attached-group-policies --group-name "$PREFIX-$g" --query 'AttachedPolicies[].PolicyName' --output text | sed 's/^/     /'
done
echo "   Admin-rollens trust policy (MFA och källnät):"
aws iam get-role --role-name "$PREFIX-admin-role" --query 'Role.AssumeRolePolicyDocument.Statement[0].Condition' --output json
echo "   Servrarnas roll:"
aws iam list-attached-role-policies --role-name "$PREFIX-web-role" --query 'AttachedPolicies[].PolicyName' --output text | sed 's/^/     /'
aws iam list-role-policies --role-name "$PREFIX-web-role" --output text | sed 's/^/     inline: /'

echo ""
echo "== 8. IAM: simulerade behörighetstest (allowed = får, explicitDeny/implicitDeny = nekas)"
B="arn:aws:s3:::$BACKUP_BUCKET"
printf '   %-45s %s\n' "server: skriva backup (s3:PutObject db/)"      "$(simulate "$WEB_ROLE_ARN" s3:PutObject "$B/db/test.sql.gz")"
printf '   %-45s %s\n' "server: läsa backup (s3:GetObject files/)"      "$(simulate "$WEB_ROLE_ARN" s3:GetObject "$B/files/test.jpg")"
printf '   %-45s %s\n' "server: RADERA backup (s3:DeleteObject)"        "$(simulate "$WEB_ROLE_ARN" s3:DeleteObject "$B/db/test.sql.gz")"
printf '   %-45s %s\n' "server: starta egen EC2 (ec2:RunInstances)"     "$(simulate "$WEB_ROLE_ARN" ec2:RunInstances '*')"
KONSULT="arn:aws:iam::$ACCOUNT_ID:user/$PREFIX-konsult1"
printf '   %-45s %s\n' "konsult: läsa instanser (ec2:DescribeInstances)" "$(simulate "$KONSULT" ec2:DescribeInstances '*')"
printf '   %-45s %s\n' "konsult: läsa larm (cloudwatch:DescribeAlarms)"  "$(simulate "$KONSULT" cloudwatch:DescribeAlarms '*')"
printf '   %-45s %s\n' "konsult: läsa loggar (logs:GetLogEvents)"        "$(simulate "$KONSULT" logs:GetLogEvents '*')"
printf '   %-45s %s\n' "konsult: stoppa server (ec2:TerminateInstances)" "$(simulate "$KONSULT" ec2:TerminateInstances '*')"
printf '   %-45s %s\n' "konsult: läsa backup (s3:GetObject)"             "$(simulate "$KONSULT" s3:GetObject "$B/db/test.sql.gz")"
OPS="arn:aws:iam::$ACCOUNT_ID:user/$PREFIX-drift1"
printf '   %-45s %s\n' "IT-drift: ta admin-rollen (sts:AssumeRole)"      "$(simulate "$OPS" sts:AssumeRole "arn:aws:iam::$ACCOUNT_ID:role/$PREFIX-admin-role")"
printf '   %-45s %s\n' "IT-drift: direkt ändra servrar (ec2:Terminate)"  "$(simulate "$OPS" ec2:TerminateInstances '*')"

echo ""
echo "== 9. Skalbarhet och tillgänglighet: gruppen, zoner, skalningsregel och schema"
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].[MinSize,DesiredCapacity,MaxSize,join(`,`,AvailabilityZones)]' --output table
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].Instances[].[InstanceId,AvailabilityZone,LifecycleState,HealthStatus]' --output table
aws autoscaling describe-policies --auto-scaling-group-name "$ASG" \
  --query 'ScalingPolicies[].[PolicyName,PolicyType,TargetTrackingConfiguration.TargetValue]' --output table
aws autoscaling describe-scheduled-actions --auto-scaling-group-name "$ASG" \
  --query 'ScheduledUpdateGroupActions[].[ScheduledActionName,Recurrence,TimeZone,MinSize]' --output table
TG_ARN=$(aws elbv2 describe-target-groups --names "$PREFIX-web-tg" --query 'TargetGroups[0].TargetGroupArn' --output text)
aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State]' --output table

echo ""
echo "== 10. Administration bara från AdminCidr: ALB-regler för /wp-admin"
LB_ARN=$(aws elbv2 describe-load-balancers --names "$PREFIX-alb" --query 'LoadBalancers[0].LoadBalancerArn' --output text)
LISTENER=$(aws elbv2 describe-listeners --load-balancer-arn "$LB_ARN" --query 'Listeners[0].ListenerArn' --output text)
aws elbv2 describe-rules --listener-arn "$LISTENER" \
  --query 'Rules[].[Priority,Conditions[].Field|join(`+`,@),Actions[0].Type]' --output table
SITE=$(stack_out "$PREFIX-skala" SiteUrl)
echo "   Sajten ($SITE): HTTP $(curl -s -o /dev/null -w '%{http_code}' "${SITE%/}/")"
echo "   /wp-admin från din IP (ska inte ge 403): HTTP $(curl -s -o /dev/null -w '%{http_code}' "${SITE%/}/wp-admin/")"

echo ""
echo "== 11. Monitorering: larm med tröskelvärden"
aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIX-" \
  --query "MetricAlarms[].[AlarmName,StateValue,MetricName,Threshold,Period]" --output table
echo "   Loggrupper (lagringstid):"
aws logs describe-log-groups --log-group-name-prefix "/$PREFIX/" \
  --query "logGroups[].[logGroupName,retentionInDays]" --output table
TOPIC=$(stack_out "$PREFIX-overvakning" AlarmTopicArn)
aws sns list-subscriptions-by-topic --topic-arn "$TOPIC" --query "Subscriptions[].[Protocol,SubscriptionArn]" --output table
echo "   Sajtkoll (Lambda) körs för hand:"
aws lambda invoke --function-name "$PREFIX-sajtkoll" --cli-binary-format raw-in-base64-out sajtkoll-svar.json >/dev/null \
  && cat sajtkoll-svar.json && echo && rm -f sajtkoll-svar.json

echo ""
echo "== 12. Budget (högst 120 USD i månaden)"
aws budgets describe-budget --account-id "$ACCOUNT_ID" --budget-name "$PREFIX-budget" \
  --query 'Budget.[BudgetName,BudgetLimit.Amount,BudgetLimit.Unit,TimeUnit]' --output table
aws budgets describe-notifications-for-budget --account-id "$ACCOUNT_ID" --budget-name "$PREFIX-budget" \
  --query 'Notifications[].[NotificationType,ComparisonOperator,Threshold]' --output table

echo ""
echo "=========================================="
echo " Klart! Granska ovanstående utskrifter."
echo "=========================================="
