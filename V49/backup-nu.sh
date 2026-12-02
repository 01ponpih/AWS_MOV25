#!/bin/bash
# Kör backupen på en server och visar resultatet i S3. Användning: KEY_FILE=~/.ssh/nordvik-key.pem bash backup-nu.sh
set -uo pipefail
export AWS_PAGER=""
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-eu-north-1}"
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")" || exit 1

PREFIX="${PREFIX:-nordvik}"
BUCKET_OWNER="${BUCKET_OWNER:-01ponpih}"
BACKUP_BUCKET="${BACKUP_BUCKET:-$PREFIX-backup-$BUCKET_OWNER-01}"
KEY_FILE="${KEY_FILE:-}"
[ -n "$KEY_FILE" ] && [ -f "$KEY_FILE" ] || { echo "FEL: ange KEY_FILE=~/.ssh/<nyckel>.pem"; exit 1; }

IP=$(aws ec2 describe-instances \
  --filters "Name=tag:aws:autoscaling:groupName,Values=$PREFIX-web-asg" "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
[ -n "$IP" ] && [ "$IP" != "None" ] || { echo "FEL: hittar ingen körande server"; exit 1; }
SSH=(ssh -i "$KEY_FILE" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 "ec2-user@$IP")

echo "== 1. Kör backupen på $IP (tar bort dagens markering så att den körs igen)"
"${SSH[@]}" "sudo rm -f /var/www/html/wp-content/.nordvik-backup-\$(date +%Y%m%d); sudo /usr/local/bin/nordvik-backup.sh && echo 'backup klar'; tail -5 /var/log/nordvik-backup.log"

echo ""
echo "== 2. Databasdumpar i S3 (sparas 30 dagar)"
aws s3 ls "s3://$BACKUP_BUCKET/db/" | tail -5
echo ""
echo "== 3. Filer i S3 (antal objekt och total storlek)"
aws s3 ls "s3://$BACKUP_BUCKET/files/" --recursive --summarize | tail -2

echo ""
echo "== 4. Servern försöker radera i bucketen (ska nekas: servrarna får inte radera)"
KEY=$(aws s3api list-objects-v2 --bucket "$BACKUP_BUCKET" --prefix db/ --query 'Contents[0].Key' --output text)
"${SSH[@]}" "aws s3 rm s3://$BACKUP_BUCKET/$KEY 2>&1 | tail -2; echo \"(avslutskod: \$?)\""
echo ""
echo "Om raden ovan innehåller 'AccessDenied' fungerar skyddet. Filen finns kvar:"
aws s3api head-object --bucket "$BACKUP_BUCKET" --key "$KEY" --query '[ContentLength,LastModified]' --output text
