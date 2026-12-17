#!/usr/bin/env bash
# Run a shell command on the EC2 instance via AWS Systems Manager (SSM).
# Useful when SSH is unreachable; used by the Tool Update and Server
# Diagnose workflows.
#
# Required env: AWS_REGION, EC2_INSTANCE_ID
# Usage:        ssm_exec.sh "command string"
#
# Prints remote stdout on success; on failure prints remote stderr and
# exits 1. Exit code 2 = usage/credential error.
set -uo pipefail

if [ -z "${AWS_REGION:-}" ] || [ -z "${EC2_INSTANCE_ID:-}" ]; then
  echo "ERROR: AWS_REGION and EC2_INSTANCE_ID must be set" >&2
  exit 2
fi
if [ -z "${1:-}" ]; then
  echo "ERROR: no command given" >&2
  exit 2
fi

CMD="$1"
POLL_MAX=60        # 60 x 5s = 5 minutes max
POLL_INTERVAL=5

cid=$(aws ssm send-command \
  --region "$AWS_REGION" \
  --instance-ids "$EC2_INSTANCE_ID" \
  --document-name "AWS-RunShellScript" \
  --parameters "$(jq -Rn --arg c "$CMD" '{commands: [$c]}')" \
  --query "Command.CommandId" --output text 2>/dev/null) || cid=""

if [ -z "$cid" ] || [ "$cid" = "None" ]; then
  echo "ERROR: failed to send SSM command (check AWS credentials/region)" >&2
  exit 1
fi

status="Pending"
i=0
while [ "$i" -lt "$POLL_MAX" ]; do
  status=$(aws ssm get-command-invocation \
    --region "$AWS_REGION" --command-id "$cid" --instance-id "$EC2_INSTANCE_ID" \
    --query "Status" --output text 2>/dev/null || echo "Pending")
  case "$status" in
    Success|Failed|TimedOut|Cancelled|Cancelling) break ;;
  esac
  sleep "$POLL_INTERVAL"
  i=$((i + 1))
done

if [ "$status" = "Success" ]; then
  aws ssm get-command-invocation \
    --region "$AWS_REGION" --command-id "$cid" --instance-id "$EC2_INSTANCE_ID" \
    --query "StandardOutputContent" --output text 2>/dev/null
  exit 0
fi

echo "ERROR: SSM command status=$status" >&2
aws ssm get-command-invocation \
  --region "$AWS_REGION" --command-id "$cid" --instance-id "$EC2_INSTANCE_ID" \
  --query "StandardErrorContent" --output text 2>/dev/null >&2 || true
exit 1
