#!/bin/bash
# Rensar allt i omvänd ordning och kontrollerar att inget finns kvar. Användning: bash teardown-v49.sh
set -uo pipefail
export AWS_PAGER=""
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-eu-north-1}"
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")" || exit 1

PREFIX="${PREFIX:-nordvik}"
BUCKET_OWNER="${BUCKET_OWNER:-01ponpih}"
BACKUP_BUCKET="${BACKUP_BUCKET:-$PREFIX-backup-$BUCKET_OWNER-01}"

if [ "${YES:-0}" != "1" ]; then
  echo "VARNING: detta raderar alla stackar som börjar på $PREFIX- (overvakning, skala, iam, webb, data, natverk, budget),"
  echo "inklusive databasen (utan slutsnapshot), EFS med uppladdade filer, alla loggar i CloudWatch Logs"
  echo "och backup-bucketen $BACKUP_BUCKET med alla backuper och versioner."
  echo "Spara dina utskrifter (verify, larmtest, loggar, lasttest, zon-test) innan du fortsätter."
  read -r -p "Skriv 'radera' för att fortsätta: " ANS
  [ "$ANS" = "radera" ] || { echo "Avbryter."; exit 1; }
fi

stack_exists() {
  aws cloudformation describe-stacks --stack-name "$1" >/dev/null 2>&1
}

show_failures() {
  echo "   Resurser som misslyckades i $1:"
  aws cloudformation describe-stack-events --stack-name "$1" \
    --query "StackEvents[?contains(ResourceStatus, 'FAILED')].[LogicalResourceId,ResourceStatus,ResourceStatusReason]" \
    --output table 2>/dev/null | head -20
}

delete_stack() {
  local s=$1 attempt
  if ! stack_exists "$s"; then
    echo "   = $s finns inte"
    return 0
  fi
  for attempt in 1 2; do
    echo "   Tar bort $s (försök $attempt)..."
    aws cloudformation delete-stack --stack-name "$s"
    if aws cloudformation wait stack-delete-complete --stack-name "$s"; then
      echo "   OK: $s borttagen"
      return 0
    fi
    show_failures "$s"
    if [ "$attempt" = "1" ]; then
      echo "   Väntar 2 min och försöker igen (nätverkskort från lastbalanseraren släpps med fördröjning)..."
      sleep 120
    fi
  done
  echo "FEL: $s kunde inte tas bort. Åtgärda orsaken ovan och kör skriptet igen."
  return 1
}

empty_bucket() {
  local b=$1 n kind batch=.delete-batch.json
  aws s3api head-bucket --bucket "$b" >/dev/null 2>&1 || { echo "   = bucket $b finns inte"; return 0; }
  echo "   Tömmer $b (alla versioner)..."
  for kind in Versions DeleteMarkers; do
    while true; do
      n=$(aws s3api list-object-versions --bucket "$b" --max-items 1000 \
            --query "length($kind || \`[]\`)" --output text 2>/dev/null || echo 0)
      [ "$n" = "0" ] || [ "$n" = "None" ] && break
      aws s3api list-object-versions --bucket "$b" --max-items 1000 \
        --query "{Objects: ${kind}[].{Key: Key, VersionId: VersionId}, Quiet: \`true\`}" --output json > "$batch"
      aws s3api delete-objects --bucket "$b" --delete "file://$batch" >/dev/null || { rm -f "$batch"; return 1; }
    done
  done
  rm -f "$batch"
}

clean_iam_users() {
  local u k m
  for u in "$PREFIX-drift1" "$PREFIX-drift2" "$PREFIX-drift3" "$PREFIX-konsult1"; do
    aws iam get-user --user-name "$u" >/dev/null 2>&1 || continue
    aws iam delete-login-profile --user-name "$u" >/dev/null 2>&1 || true
    for k in $(aws iam list-access-keys --user-name "$u" --query 'AccessKeyMetadata[].AccessKeyId' --output text 2>/dev/null); do
      aws iam delete-access-key --user-name "$u" --access-key-id "$k" >/dev/null 2>&1 || true
    done
    for m in $(aws iam list-mfa-devices --user-name "$u" --query 'MFADevices[].SerialNumber' --output text 2>/dev/null); do
      aws iam deactivate-mfa-device --user-name "$u" --serial-number "$m" >/dev/null 2>&1 || true
      aws iam delete-virtual-mfa-device --serial-number "$m" >/dev/null 2>&1 || true
    done
  done
}

echo "== Riv stackarna i omvänd ordning"
delete_stack "$PREFIX-overvakning" || exit 1
delete_stack "$PREFIX-skala" || exit 1
clean_iam_users
delete_stack "$PREFIX-iam" || exit 1
delete_stack "$PREFIX-webb" || exit 1
if stack_exists "$PREFIX-data"; then
  empty_bucket "$BACKUP_BUCKET" || { echo "FEL: kunde inte tömma $BACKUP_BUCKET"; exit 1; }
fi
delete_stack "$PREFIX-data" || exit 1
delete_stack "$PREFIX-natverk" || exit 1
AWS_DEFAULT_REGION=us-east-1 delete_stack "$PREFIX-budget" || exit 1

echo "== Kontrollerar att inget som kostar pengar finns kvar"
LEFT=0
check() {
  if [ -n "$2" ] && [ "$2" != "None" ]; then
    echo "   KVAR: $1: $2"
    LEFT=1
  else
    echo "   ok: inga $1"
  fi
}
check "lastbalanserare" "$(aws elbv2 describe-load-balancers --names "$PREFIX-alb" --query 'LoadBalancers[].LoadBalancerName' --output text 2>/dev/null)"
check "Auto Scaling-grupper" "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$PREFIX-web-asg" --query 'AutoScalingGroups[].AutoScalingGroupName' --output text 2>/dev/null)"
check "servrar" "$(aws ec2 describe-instances --filters "Name=tag:Name,Values=$PREFIX-web" "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null)"
check "databaser" "$(aws rds describe-db-instances --query "DBInstances[?starts_with(DBInstanceIdentifier, '$PREFIX-')].DBInstanceIdentifier" --output text 2>/dev/null)"
check "EFS-filsystem" "$(aws efs describe-file-systems --query "FileSystems[?Name=='$PREFIX-efs'].FileSystemId" --output text 2>/dev/null)"
check "larm" "$(aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIX-" --query 'MetricAlarms[].AlarmName' --output text 2>/dev/null)"
check "loggrupper" "$(aws logs describe-log-groups --log-group-name-prefix "/$PREFIX/" --query 'logGroups[].logGroupName' --output text 2>/dev/null)"
check "Lambda-funktioner" "$(aws lambda list-functions --query "Functions[?starts_with(FunctionName, '$PREFIX-')].FunctionName" --output text 2>/dev/null)"
check "agentparametrar" "$(aws ssm describe-parameters --parameter-filters "Key=Name,Option=BeginsWith,Values=AmazonCloudWatch-$PREFIX" --query 'Parameters[].Name' --output text 2>/dev/null)"
check "IAM-grupper" "$(aws iam list-groups --query "Groups[?starts_with(GroupName, '$PREFIX-')].GroupName" --output text 2>/dev/null)"
check "IAM-roller" "$(aws iam list-roles --query "Roles[?starts_with(RoleName, '$PREFIX-')].RoleName" --output text 2>/dev/null)"
check "budgetar" "$(aws budgets describe-budgets --account-id "$(aws sts get-caller-identity --query Account --output text)" --query "Budgets[?BudgetName=='$PREFIX-budget'].BudgetName" --output text 2>/dev/null)"
aws s3api head-bucket --bucket "$BACKUP_BUCKET" 2>/dev/null && { echo "   KVAR: bucket $BACKUP_BUCKET"; LEFT=1; }

if [ "$LEFT" = "0" ]; then
  echo "Klart. Allt är borta (VPC, subnät, hemligheter, larm, SNS, dashboard, IAM och bucket togs bort)."
  echo "Obs: hemligheterna i Secrets Manager markeras som borttagna och rensas efter återhämtningsperioden."
else
  echo "Något finns kvar, se ovan. Kör skriptet igen eller ta bort resursen i konsolen."
  exit 1
fi