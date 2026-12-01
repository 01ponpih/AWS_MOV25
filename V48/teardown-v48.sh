#!/bin/bash
set -uo pipefail
export AWS_PAGER=""
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-eu-north-1}"
PREFIX="${PREFIX:-novatrix}"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
DATA_BUCKET="${DATA_BUCKET:-novatrix-data-$ACCOUNT_ID}"
BACKUP_BUCKET="${BACKUP_BUCKET:-novatrix-backup-$ACCOUNT_ID}"

read -r -p "Detta raderar ALLT (5 stackar + buckets). Skriv 'radera': " ANS
[ "$ANS" = "radera" ] || exit 1

for s in "$PREFIX-overvakning" "$PREFIX-skala" "$PREFIX-webb" "$PREFIX-data" "$PREFIX-natverk"; do
  if aws cloudformation describe-stacks --stack-name "$s" >/dev/null 2>&1; then
    echo "Tar bort $s..."
    aws cloudformation delete-stack --stack-name "$s"
    aws cloudformation wait stack-delete-complete --stack-name "$s"
  fi
done

for bucket in "$DATA_BUCKET" "$BACKUP_BUCKET"; do
  if aws s3api head-bucket --bucket "$bucket" 2>/dev/null; then
    echo "Tömmer och tar bort $bucket..."
    aws s3 rm "s3://$bucket" --recursive --only-show-errors
    aws s3api delete-bucket --bucket "$bucket"
  fi
done
echo "Klart!"