#!/bin/bash
# Simulerar att en zon faller bort och tvingar databasen att växla. Användning: bash zon-test.sh
set -uo pipefail
export AWS_PAGER=""
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-eu-north-1}"
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")" || exit 1

PREFIX="${PREFIX:-nordvik}"
ASG="$PREFIX-web-asg"
DB="$PREFIX-db"
DB_FAILOVER="${DB_FAILOVER:-1}"
OUT="${OUT:-zon-test-$(date +%Y%m%d-%H%M%S).txt}"

export_value() { aws cloudformation list-exports --query "Exports[?Name=='$1'].Value | [0]" --output text; }
SUBNET_A=$(export_value "$PREFIX-natverk-PublicSubnetId")
SUBNET_B=$(export_value "$PREFIX-natverk-PublicSubnetBId")
SITE_URL=$(aws cloudformation describe-stacks --stack-name "$PREFIX-skala" \
  --query "Stacks[0].Outputs[?OutputKey=='SiteUrl'].OutputValue" --output text)
TG_ARN=$(aws elbv2 describe-target-groups --names "$PREFIX-web-tg" --query 'TargetGroups[0].TargetGroupArn' --output text)
DESIRED=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].DesiredCapacity' --output text)
AZ_A=$(aws ec2 describe-subnets --subnet-ids "$SUBNET_A" --query 'Subnets[0].AvailabilityZone' --output text)
AZ_B=$(aws ec2 describe-subnets --subnet-ids "$SUBNET_B" --query 'Subnets[0].AvailabilityZone' --output text)

log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$OUT"; }
healthy_count() {
  aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
    --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text
}
show_instances() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query 'AutoScalingGroups[0].Instances[].[InstanceId,AvailabilityZone,LifecycleState,HealthStatus]' --output table | tee -a "$OUT"
}
db_info() {
  aws rds describe-db-instances --db-instance-identifier "$DB" \
    --query 'DBInstances[0].[DBInstanceStatus,MultiAZ,AvailabilityZone,SecondaryAvailabilityZone]' --output text
}

VICTIM_AZ=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].Instances[].AvailabilityZone' --output text | tr '\t' '\n' | sort | uniq -c | sort -rn | awk 'NR==1{print $2}')
if [ "$VICTIM_AZ" = "$AZ_A" ]; then KEEP_SUBNET="$SUBNET_B"; KEEP_AZ="$AZ_B"; else KEEP_SUBNET="$SUBNET_A"; KEEP_AZ="$AZ_A"; VICTIM_AZ="$AZ_B"; fi

CODES=$(mktemp)
LOOP_PID=""
restore() {
  [ -n "$LOOP_PID" ] && kill "$LOOP_PID" 2>/dev/null || true
  rm -f "$CODES"
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" \
    --vpc-zone-identifier "$SUBNET_A,$SUBNET_B" >/dev/null 2>&1 && log "Gruppen återställd till båda zonerna ($AZ_A, $AZ_B)."
}
trap restore EXIT INT TERM

log "Sajt: $SITE_URL   Grupp: $ASG   Desired: $DESIRED   Healthy nu: $(healthy_count)"
log "Zoner: $AZ_A och $AZ_B. Zonen som 'faller bort': $VICTIM_AZ. Databasen (status, Multi-AZ, primär zon, standby-zon): $(db_info)"
log "Servrar före testet:"
show_instances

(
  while true; do
    code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$SITE_URL" || true)
    echo "$(date +%H:%M:%S) $code" >> "$CODES"
    sleep 1
  done
) &
LOOP_PID=$!
sleep 5

log "1. Gruppen får bara starta servrar i $KEEP_AZ, och alla servrar i $VICTIM_AZ avslutas."
aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$KEEP_SUBNET" >/dev/null
for id in $(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "AutoScalingGroups[0].Instances[?AvailabilityZone=='$VICTIM_AZ'].InstanceId" --output text); do
  log "   avslutar $id"
  aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$id" --no-should-decrement-desired-capacity >/dev/null
done

if [ "$DB_FAILOVER" = "1" ]; then
  log "2. Databasen tvingas växla till standby (före: $(db_info))"
  aws rds reboot-db-instance --db-instance-identifier "$DB" --force-failover >/dev/null
fi

START=$SECONDS
RECOVERED=0
while [ $((SECONDS - START)) -lt 1500 ]; do
  H=$(healthy_count)
  IN_KEEP=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "length(AutoScalingGroups[0].Instances[?AvailabilityZone=='$KEEP_AZ' && LifecycleState=='InService'])" --output text)
  log "healthy=$H/$DESIRED  servrar i $KEEP_AZ=$IN_KEEP  databas: $(db_info)  ($((SECONDS - START)) s)"
  DB_OK=1
  [ "$DB_FAILOVER" = "1" ] && { db_info | grep -q '^available' || DB_OK=0; }
  if [ "$H" -ge "$DESIRED" ] && [ "$DB_OK" = "1" ] && [ $((SECONDS - START)) -gt 60 ]; then RECOVERED=1; break; fi
  sleep 15
done
sleep 10

if [ "$RECOVERED" = "1" ]; then
  log "Återhämtad efter $((SECONDS - START)) s: $DESIRED servrar healthy i $KEEP_AZ och databasen tillgänglig, utan manuell handpåläggning."
else
  log "VARNING: inte återhämtad inom 25 min. Läs Reason: aws elbv2 describe-target-health --target-group-arn $TG_ARN"
fi
log "Servrar efter testet:"
show_instances
log "Databasen efter testet (status, Multi-AZ, primär zon, standby-zon): $(db_info)"

kill "$LOOP_PID" 2>/dev/null || true
LOOP_PID=""
log "Svarskoder från curl-loopen under hela testet (antal per kod):"
awk '{print $2}' "$CODES" | sort | uniq -c | tee -a "$OUT"
NON200=$(awk '$2 != "200"' "$CODES" | wc -l)
log "Anrop som inte gav 200: $NON200 av $(wc -l < "$CODES")"
if [ "$NON200" -gt 0 ]; then
  log "Tidpunkter för avvikande svar (förväntat kring databasväxlingen):"
  awk '$2 != "200"' "$CODES" | tee -a "$OUT"
fi
log "Skalningshändelser:"
aws autoscaling describe-scaling-activities --auto-scaling-group-name "$ASG" --max-items 8 \
  --query 'Activities[].[StartTime,StatusCode,Description]' --output table | tee -a "$OUT"
log "Utskriften är sparad i $OUT"
