#!/bin/bash
# Testar larmkedjan. Användning: bash larmtest.sh
set -uo pipefail
export AWS_PAGER=""
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-eu-north-1}"
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")" || exit 1
PREFIX="${PREFIX:-nordvik}"
ALARM="${1:-$PREFIX-cpu-hog}"

echo "[$(date +%H:%M:%S)] Sätter $ALARM i ALARM (test av larmkedjan)"
aws cloudwatch set-alarm-state --alarm-name "$ALARM" --state-value ALARM --state-reason "Test av larmkedjan (v49)"
echo "Mailet kommer inom någon minut (ämnet börjar med ALARM). Kolla även skräpposten."

if [ "${WAIT:-1}" = "1" ]; then
  echo "Väntar på att larmet utvärderas och går tillbaka till OK (max 10 min)..."
  for _ in $(seq 1 20); do
    sleep 30
    STATE=$(aws cloudwatch describe-alarms --alarm-names "$ALARM" --query "MetricAlarms[0].StateValue" --output text)
    echo "[$(date +%H:%M:%S)] tillstånd: $STATE"
    [ "$STATE" = "OK" ] && break
  done
fi

echo ""
echo "Larmhistorik (bevis att kedjan testats):"
aws cloudwatch describe-alarm-history --alarm-name "$ALARM" --history-item-type StateUpdate --max-items 6 \
  --query "AlarmHistoryItems[].[Timestamp,HistorySummary]" --output table
