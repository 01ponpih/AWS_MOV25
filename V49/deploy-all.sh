#!/bin/bash
# Deployar alla stackar i ordning. Användning: ALARM_EMAIL=<adress> [ADMIN_CIDR=<nät>] bash deploy-all.sh
set -euo pipefail
export AWS_PAGER=""
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-eu-north-1}"
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")"

if [ "$AWS_DEFAULT_REGION" != "eu-north-1" ]; then
  echo "FEL: all data ska ligga i Sverige. Använd region eu-north-1 (Stockholm), inte $AWS_DEFAULT_REGION."
  exit 1
fi

PREFIX="${PREFIX:-nordvik}"
KEY_NAME="${KEY_NAME:-nordvik-key}"
BUCKET_OWNER="${BUCKET_OWNER:-01ponpih}"
BACKUP_BUCKET="${BACKUP_BUCKET:-$PREFIX-backup-$BUCKET_OWNER-01}"
DB_CLASS="${DB_CLASS:-db.t4g.micro}"
MULTI_AZ="${MULTI_AZ:-true}"
DB_BACKUP_DAYS="${DB_BACKUP_DAYS:-1}"
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.micro}"
MIN_SIZE="${MIN_SIZE:-2}"
MAX_SIZE="${MAX_SIZE:-6}"
DESIRED="${DESIRED:-2}"
TARGET_CPU="${TARGET_CPU:-60}"
MONTH_END_SCHEDULE="${MONTH_END_SCHEDULE:-true}"
RESTRICT_WP_ADMIN="${RESTRICT_WP_ADMIN:-true}"
REQUIRE_MFA="${REQUIRE_MFA:-true}"
BUDGET_USD="${BUDGET_USD:-120}"

ALARM_EMAIL="${ALARM_EMAIL:-}"
[[ "$ALARM_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] \
  || { echo "FEL: ange en giltig e-postadress för larmen: ALARM_EMAIL=<din-adress> bash deploy-all.sh"; exit 1; }

if [ -z "${ADMIN_CIDR:-}" ]; then
  ADMIN_CIDR="$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]')/32"
fi
[[ "$ADMIN_CIDR" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || { echo "FEL: ogiltig ADMIN_CIDR: $ADMIN_CIDR"; exit 1; }

echo "== Förkontroller"
for t in budget natverk data webb iam skala overvakning; do
  [ -f "$t.yaml" ] || { echo "FEL: $t.yaml saknas i $(pwd)"; exit 1; }
done
check_exports() {
  local file=$1 pre=$2; shift 2
  for exp in "$@"; do
    grep -q "$pre-$exp" "$file" || { echo "FEL: $file exporterar inte $exp (behövs av en senare stack)"; exit 1; }
  done
}
check_exports natverk.yaml natverk AlbSgId PublicSubnetBId PrivateSubnetBId
check_exports data.yaml data EfsId DbEndpoint DbSecretArn BackupBucketName
check_exports webb.yaml webb WpAdminSecretArn WpSaltSecretArn AgentConfigParameterName
check_exports iam.yaml iam InstanceProfileArn
check_exports skala.yaml skala SiteUrl LoadBalancerFullName TargetGroupFullName AutoScalingGroupName

aws ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null \
  || { echo "FEL: key pair '$KEY_NAME' saknas i $AWS_DEFAULT_REGION (skapa den eller ange KEY_NAME=...)"; exit 1; }

echo "== Validerar templates"
for t in budget natverk data webb iam skala overvakning; do
  REGION_FOR_STACK=$AWS_DEFAULT_REGION
  [ "$t" = "budget" ] && REGION_FOR_STACK=us-east-1
  aws cloudformation validate-template --region "$REGION_FOR_STACK" --template-body "file://$t.yaml" >/dev/null
  echo "   OK $t.yaml"
done

TAGS=("Project=$PREFIX" "ManagedBy=cloudformation")
ROLLBACK_FLAG=()
[ "${DISABLE_ROLLBACK:-0}" = "1" ] && ROLLBACK_FLAG=(--disable-rollback)

echo "== 0/7 Stack $PREFIX-budget (budget med larm. Budgets stöds av CloudFormation bara i us-east-1, den innehåller ingen kunddata)"
aws cloudformation deploy --region us-east-1 --stack-name "$PREFIX-budget" \
  --template-file budget.yaml \
  --parameter-overrides "Prefix=$PREFIX" "BudgetEmail=$ALARM_EMAIL" "BudgetLimitUsd=$BUDGET_USD" \
  --no-fail-on-empty-changeset --tags "${TAGS[@]}"

echo "== 1/7 Stack $PREFIX-natverk (VPC, subnät, NACL, security groups)"
aws cloudformation deploy --stack-name "$PREFIX-natverk" \
  --template-file natverk.yaml \
  --parameter-overrides "Prefix=$PREFIX" "AdminCidr=$ADMIN_CIDR" \
  --no-fail-on-empty-changeset --tags "${TAGS[@]}"

echo "== 2/7 Stack $PREFIX-data (RDS Multi-AZ=$MULTI_AZ tar ca 10-20 min, EFS, backup-bucket $BACKUP_BUCKET)"
aws cloudformation deploy --stack-name "$PREFIX-data" \
  --template-file data.yaml \
  --parameter-overrides "Prefix=$PREFIX" "BackupBucketName=$BACKUP_BUCKET" "DbInstanceClass=$DB_CLASS" \
      "MultiAz=$MULTI_AZ" "BackupRetentionDays=$DB_BACKUP_DAYS" \
  --no-fail-on-empty-changeset --tags "${TAGS[@]}"

echo "== 3/7 Stack $PREFIX-webb (hemligheter, loggrupper, agentens konfiguration)"
aws cloudformation deploy --stack-name "$PREFIX-webb" \
  --template-file webb.yaml \
  --parameter-overrides "Prefix=$PREFIX" \
  --no-fail-on-empty-changeset --tags "${TAGS[@]}"

echo "== 4/7 Stack $PREFIX-iam (IT-drift, konsult, admin-roll, instansroll)"
aws cloudformation deploy --stack-name "$PREFIX-iam" \
  --template-file iam.yaml \
  --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides "Prefix=$PREFIX" "AdminCidr=$ADMIN_CIDR" "RequireMfa=$REQUIRE_MFA" \
  --no-fail-on-empty-changeset --tags "${TAGS[@]}"

echo "== 5/7 Stack $PREFIX-skala (ALB + Auto Scaling; servrarna installerar WordPress och CloudWatch-agenten)"
aws cloudformation deploy --stack-name "$PREFIX-skala" \
  --template-file skala.yaml \
  ${ROLLBACK_FLAG[@]+"${ROLLBACK_FLAG[@]}"} \
  --parameter-overrides "Prefix=$PREFIX" "KeyName=$KEY_NAME" "AdminCidr=$ADMIN_CIDR" "RestrictWpAdmin=$RESTRICT_WP_ADMIN" \
      "InstanceType=$INSTANCE_TYPE" "MinSize=$MIN_SIZE" "MaxSize=$MAX_SIZE" "DesiredCapacity=$DESIRED" \
      "TargetCpuUtilization=$TARGET_CPU" "EnableMonthEndSchedule=$MONTH_END_SCHEDULE" \
  --no-fail-on-empty-changeset --tags "${TAGS[@]}"

out() {
  aws cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text
}
TG_ARN=$(aws elbv2 describe-target-groups --names "$PREFIX-web-tg" --query 'TargetGroups[0].TargetGroupArn' --output text)

echo "== Väntar på att $DESIRED servrar ska bli healthy i target groupen (max 10 min)"
for _ in $(seq 1 60); do
  HEALTHY=$(aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
    --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)
  echo "   healthy: $HEALTHY/$DESIRED"
  [ "$HEALTHY" -ge "$DESIRED" ] && break
  sleep 10
done

echo "== 6/7 Stack $PREFIX-overvakning (SNS, larm, dashboard, sajtkoll)"
aws cloudformation deploy --stack-name "$PREFIX-overvakning" \
  --template-file overvakning.yaml \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides "Prefix=$PREFIX" "AlarmEmail=$ALARM_EMAIL" \
  --no-fail-on-empty-changeset --tags "${TAGS[@]}"

SITE_URL=$(out "$PREFIX-skala" SiteUrl)
WP_SECRET_ARN=$(out "$PREFIX-webb" WpAdminSecretArn)
echo ""
echo "============================================================"
echo " KLART! Hela lösningen är utrullad som kod."
echo " Webbplats:  $SITE_URL"
echo " Admin:      ${SITE_URL%/}/wp-admin   (bara från $ADMIN_CIDR)"
echo " Dashboard:  $(out "$PREFIX-overvakning" DashboardUrl)"
echo ""
echo " VIKTIGT: du får TVÅ bekräftelsemejl (SNS för larm, AWS Budgets). Klicka på länken i SNS-mailet."
echo "          Utan bekräftelse skickas inga larm. (Efter varje riv och res måste det göras igen.)"
echo ""
echo " Admin-lösenord för WordPress (visas inte här):"
echo "   aws secretsmanager get-secret-value --secret-id $WP_SECRET_ARN --query SecretString --output text"
echo ""
echo " Nästa: bash verify-v49.sh, bash loggar.sh, bash larmtest.sh, bash backup-nu.sh, bash lasttest.sh, bash zon-test.sh"
echo "============================================================"