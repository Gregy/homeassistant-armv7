#!/bin/bash
# teardown.sh — terminate the EC2 build instance and delete its key pair +
# security group. Reads ec2-state.env written by provision.sh.
#   bash teardown.sh              # tear down
#   bash teardown.sh --sync-logs  # copy build logs back first
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
STATE_FILE="$REPO_ROOT/ec2-state.env"

[ -f "$STATE_FILE" ] || { echo "No $STATE_FILE — nothing to tear down."; exit 1; }
source "$STATE_FILE"
AWS="aws --profile $PROFILE --region $REGION"
echo "Tearing down $INSTANCE_ID ($PUBLIC_IP) in $REGION"

if [ "${1:-}" = "--sync-logs" ]; then
    scp -i "$KEY_FILE" -o StrictHostKeyChecking=no -r \
        ubuntu@$PUBLIC_IP:~/ha-armv7/logs/ "$REPO_ROOT/logs-final/" || echo "log sync failed"
fi

$AWS ec2 terminate-instances --instance-ids "$INSTANCE_ID" \
    --query 'TerminatingInstances[0].CurrentState.Name' --output text
$AWS ec2 wait instance-terminated --instance-ids "$INSTANCE_ID"
echo "Instance terminated."

$AWS ec2 delete-key-pair --key-name "$KEY_NAME" && echo "Key pair $KEY_NAME deleted."
$AWS ec2 delete-security-group --group-id "$SG_ID" && echo "Security group $SG_ID deleted."

LEFT=$($AWS ec2 describe-instances \
    --filters "Name=tag:Purpose,Values=ha-armv7-build" \
              "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text)
[ -n "$LEFT" ] && echo "WARNING: instances still present: $LEFT" || echo "Confirmed: none remaining."

rm -f "$STATE_FILE"
echo "Teardown complete."
