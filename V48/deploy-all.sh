#!/bin/bash
# Deployar novatrix-natverk -> novatrix-data -> novatrix-webb -> novatrix-skala -> novatrix-overvakning (i den ordningen).
# Användning:  ALARM_EMAIL=<din-adress> MY_IP=<din-IP>/32 KEY_NAME=novatrix-key bash deploy-all.sh
# Valfria miljövariabler: PREFIX, DB_CLASS, MIN_SIZE, MAX_SIZE, DESIRED, TARGET_CPU, INSTANCE_TYPE,
#                         DATA_BUCKET, BACKUP_BUCKET, NIGHT_SCHEDULE=true, DISABLE_ROLLBACK=1 (felsökning)
# E-postadressen skickas in som parameter och finns aldrig i repot.
set -euo pipefail
export AWS_PAGER=""
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-eu-north-1}"
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")"

PREFIX="${PREFIX:-novatrix}"
KEY_NAME="${KEY_NAME:-novatrix-key}"
DB_CLASS="${DB_CLASS:-db.t3.micro}"
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.micro}"
MIN_SIZE="${MIN_SIZE:-2}"
MAX_SIZE="${MAX_SIZE:-4}"
DESIRED="${DESIRED:-2}"
TARGET_CPU="${TARGET_CPU:-50}"
NIGHT_SCHEDULE="${NIGHT_SCHEDULE:-false}"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
DATA_BUCKET="${DATA_BUCKET:-novatrix-data-$ACCOUNT_ID}"
BACKUP_BUCKET="${BACKUP_BUCKET:-novatrix-backup-$ACCOUNT_ID}"

ALARM_EMAIL="${ALARM_EMAIL:-}"
[[ "$ALARM_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] \
  || { echo "FEL: ange en giltig e-postadress för larmen: ALARM_EMAIL=<din-adress> bash deploy-all.sh"; exit 1; }

if [ -z "${MY_IP:-}" ]; then
  MY_IP="$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]')/32"
fi
[[ "$MY_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || { echo "FEL: ogiltig MY_IP: $MY_IP"; exit 1; }

echo "== Förkontroller"
for t in natverk data webb skala overvakning; do
  [ -f "$t.yaml" ] || { echo "FEL: $t.yaml saknas i $(pwd). natverk.yaml och data.yaml är oförändrade sedan v47: cp ../V47/natverk.yaml ../V47/data.yaml ."; exit 1; }
done
# Kontrollera att stackarna exporterar det som nästa stack importerar (fångar t.ex. att en gammal fil kopierats)
check_exports() {   # check_exports <fil> <prefix i exportnamnet> <namn...>
  local file=$1 pre=$2; shift 2
  for exp in "$@"; do
    grep -q "$pre-$exp" "$file" || { echo "FEL: $file exporterar inte $exp (behövs av en senare stack)"; exit 1; }
  done
}
check_exports natverk.yaml natverk AlbSgId PublicSubnetBId
check_exports data.yaml data EfsId DbEndpoint DbSecretArn
check_exports webb.yaml webb InstanceProfileArn WpAdminSecretArn WpSaltSecretArn AgentConfigParameterName
check_exports skala.yaml skala SiteUrl LoadBalancerFullName TargetGroupFullName AutoScalingGroupName

aws ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null \
  || { echo "FEL: key pair '$KEY_NAME' saknas i $AWS_DEFAULT_REGION"; exit 1; }

ensure_bucket() {                              # buckets ligger utanför stackarna
  local b=$1
  if aws s3api head-bucket --bucket "$b" 2>/dev/null; then
    echo "   = bucket $b finns"
    return 0
  fi
  echo "   + skapar bucket $b"
  aws s3api create-bucket --bucket "$b" \
    --create-bucket-configuration "LocationConstraint=$AWS_DEFAULT_REGION" >/dev/null
  aws s3api put-public-access-block --bucket "$b" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  if [ "$b" = "$BACKUP_BUCKET" ]; then
    aws s3api put-bucket-lifecycle-configuration --bucket "$b" --lifecycle-configuration \
      '{"Rules":[{"ID":"expire-backups-14-days","Status":"Enabled","Filter":{"Prefix":"backup/"},"Expiration":{"Days":14},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":7}}]}'
  fi
}
ensure_bucket "$DATA_BUCKET"
ensure_bucket "$BACKUP_BUCKET"

echo "== Validerar templates"
for t in natverk data webb skala overvakning; do
  aws cloudformation validate-template --template-body "file://$t.yaml" >/dev/null
  echo "   OK $t.yaml"
done

TAGS="Project=$PREFIX ManagedBy=cloudformation"

echo "== 1/5 Stack $PREFIX-natverk"
aws cloudformation deploy --stack-name "$PREFIX-natverk" \
  --template-file natverk.yaml \
  --parameter-overrides "Prefix=$PREFIX" "MyIp=$MY_IP" \
  --no-fail-on-empty-changeset --tags $TAGS

echo "== 2/5 Stack $PREFIX-data (RDS tar ca 5-10 min)"
aws cloudformation deploy --stack-name "$PREFIX-data" \
  --template-file data.yaml \
  --parameter-overrides "Prefix=$PREFIX" "DbInstanceClass=$DB_CLASS" \
  --no-fail-on-empty-changeset --tags $TAGS

echo "== 3/5 Stack $PREFIX-webb (roll med agentpolicy, hemligheter, agentens konfiguration, loggrupper)"
aws cloudformation deploy --stack-name "$PREFIX-webb" \
  --template-file webb.yaml \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides "Prefix=$PREFIX" "DataBucket=$DATA_BUCKET" "BackupBucket=$BACKUP_BUCKET" \
  --no-fail-on-empty-changeset --tags $TAGS

echo "== 4/5 Stack $PREFIX-skala (ALB + Auto Scaling; servrarna installerar WordPress och CloudWatch-agenten)"
ROLLBACK_FLAG=()
[ "${DISABLE_ROLLBACK:-0}" = "1" ] && ROLLBACK_FLAG=(--disable-rollback)

aws cloudformation deploy --stack-name "$PREFIX-skala" \
  --template-file skala.yaml \
  ${ROLLBACK_FLAG[@]+"${ROLLBACK_FLAG[@]}"} \
  --parameter-overrides "Prefix=$PREFIX" "KeyName=$KEY_NAME" "BackupBucket=$BACKUP_BUCKET" \
      "InstanceType=$INSTANCE_TYPE" "MinSize=$MIN_SIZE" "MaxSize=$MAX_SIZE" \
      "DesiredCapacity=$DESIRED" "TargetCpuUtilization=$TARGET_CPU" "EnableNightSchedule=$NIGHT_SCHEDULE" \
  --no-fail-on-empty-changeset --tags $TAGS

out() {
  aws cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text
}
TG_ARN=$(out "$PREFIX-skala" TargetGroupArn)

echo "== Väntar på att $DESIRED servrar ska bli healthy i target groupen (max 10 min)"
for _ in $(seq 1 60); do
  HEALTHY=$(aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
    --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)
  echo "   healthy: $HEALTHY/$DESIRED"
  [ "$HEALTHY" -ge "$DESIRED" ] && break
  sleep 10
done

echo "== 5/5 Stack $PREFIX-overvakning (SNS, larm, dashboard, sajtkoll)"
aws cloudformation deploy --stack-name "$PREFIX-overvakning" \
  --template-file overvakning.yaml \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides "Prefix=$PREFIX" "AlarmEmail=$ALARM_EMAIL" \
  --no-fail-on-empty-changeset --tags $TAGS

SITE_URL=$(out "$PREFIX-skala" SiteUrl)
WP_SECRET_ARN=$(out "$PREFIX-webb" WpAdminSecretArn)
echo ""
echo "============================================================"
echo " KLART! Hela lösningen, inklusive monitoreringen, är utrullad som kod."
echo " Webbplats:  $SITE_URL"
echo " Dashboard:  $(out "$PREFIX-overvakning" DashboardUrl)"
echo ""
echo " VIKTIGT: öppna mailet 'AWS Notification - Subscription Confirmation' och klicka på länken."
echo "          Utan bekräftelse skickas inga larm. (Efter varje riv och res måste det göras igen.)"
echo ""
echo " Admin-lösenord (visas inte här):"
echo "   aws secretsmanager get-secret-value --secret-id $WP_SECRET_ARN --query SecretString --output text"
echo ""
echo " Nästa: bash verify-v48.sh, bash larmtest.sh, bash loggar.sh"
echo "============================================================"