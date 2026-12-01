#!/bin/bash
set -uo pipefail
export AWS_PAGER=""
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-eu-north-1}"
PREFIX="${PREFIX:-novatrix}"
ALARM="${1:-$PREFIX-cpu-hog}"

echo "Sätter $ALARM i ALARM (test av larmkedjan)"
aws cloudwatch set-alarm-state --alarm-name "$ALARM" --state-value ALARM --state-reason "Test av larmkedjan"
echo "Kolla din e-post och skräppost!"
echo "Väntar på att larmet går tillbaka till OK..."
for _ in $(seq 1 20); do
  sleep 30
  STATE=$(aws cloudwatch describe-alarms --alarm-names "$ALARM" --query "MetricAlarms[0].StateValue" --output text)
  echo "Tillstånd: $STATE"
  [ "$STATE" = "OK" ] && break
done