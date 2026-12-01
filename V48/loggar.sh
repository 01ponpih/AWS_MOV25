#!/bin/bash
set -uo pipefail
export AWS_PAGER=""
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-eu-north-1}"
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")" || exit 1

PREFIX="${PREFIX:-novatrix}"
MINUTES="${MINUTES:-60}"
ACCESS="/$PREFIX/httpd/access"
ERROR="/$PREFIX/httpd/error"

if [ "${SKIP_TRAFFIC:-0}" != "1" ]; then
  SITE=$(aws cloudformation describe-stacks --stack-name "$PREFIX-skala" \
    --query "Stacks[0].Outputs[?OutputKey=='SiteUrl'].OutputValue" --output text)
  echo "Skickar trafik mot $SITE och väntar 60 s på indexering..."
  for i in $(seq 1 20); do curl -s -o /dev/null "${SITE%/}/?s=loggtest$i"; done
  curl -s -o /dev/null "${SITE%/}/finns-inte"
  sleep 60
fi

BASE='filter @message not like /ELB-HealthChecker/ | parse @message '"'"'* - - [*] "* * *" * * *'"'"' as ip, time, method, path, proto, status, bytes, rest'

run_query() {
  local qid status
  echo ""
  echo "== $1   ($2, senaste $MINUTES min)"
  qid=$(aws logs start-query --log-group-name "$2" \
    --start-time "$(date -d "$MINUTES minutes ago" +%s)" --end-time "$(date +%s)" \
    --query-string "$3" --query queryId --output text) || { echo "FEL: kunde inte starta frågan"; return 1; }
  for _ in $(seq 1 30); do
    status=$(aws logs get-query-results --query-id "$qid" --query status --output text)
    [ "$status" = "Complete" ] && break
    sleep 2
  done
  aws logs get-query-results --query-id "$qid" --query "results[*][?field!='@ptr'].value" --output text
}

run_query "Förfrågningar per statuskod" "$ACCESS" "$BASE | stats count(*) as requests by status"
run_query "Förfrågningar per server" "$ACCESS" "$BASE | stats count(*) as requests by @logStream"
run_query "Senaste error-raderna" "$ERROR" "fields @timestamp, @logStream, @message | sort @timestamp desc | limit 5"