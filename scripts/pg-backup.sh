#!/bin/bash
set -euo pipefail
export AWS_DEFAULT_REGION=us-east-1
BUCKET="${1:-ci-bakdaulet-myrzakhm-8873-bucket}"
TS=$(date -u +%Y%m%dT%H%M%SZ)
FILE="/tmp/campus-${TS}.dump"
sudo -u postgres pg_dump -Fc campus > "${FILE}"
aws s3 cp "${FILE}" "s3://${BUCKET}/backups/campus-${TS}.dump"
rm -f "${FILE}"
echo "backup ${TS} uploaded"
