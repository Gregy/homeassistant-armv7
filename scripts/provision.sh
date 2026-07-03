#!/bin/bash
# provision.sh — launch a temporary AWS Graviton2 instance (native armv7),
# install Docker, copy this repo, and start scripts/build.sh in a tmux session.
#
# Prereqs: aws CLI authenticated (e.g. aws sso login --profile <profile>),
#          config.env filled in, and the REGISTRY_SECRETS file present.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
[ -f "$REPO_ROOT/config.env" ] && source "$REPO_ROOT/config.env"

IMAGE_REPO="${IMAGE_REPO:-gregy/homeassistant-armv7}"
REGISTRY_SECRETS="${REGISTRY_SECRETS:-$HOME/registry_secrets}"
PROFILE="${AWS_PROFILE_NAME:-default}"
REGION="${AWS_REGION:-eu-west-1}"
INSTANCE_TYPE="${INSTANCE_TYPE:-m6g.4xlarge}"   # Graviton2 — DO NOT use Graviton4
VOLUME_SIZE="${VOLUME_SIZE:-200}"

KEY_NAME=ha-armv7-build-$(date +%Y%m%d-%H%M%S)
SG_NAME=ha-armv7-build-sg
KEY_FILE="$REPO_ROOT/keys/$KEY_NAME.pem"
STATE_FILE="$REPO_ROOT/ec2-state.env"
mkdir -p "$REPO_ROOT/keys"

DOCKER_USER=$(grep -oP '(?<=-u )\S+' "$REGISTRY_SECRETS")
DOCKER_TOKEN=$(grep -E '^dckr_pat_' "$REGISTRY_SECRETS" | tr -d '[:space:]')
: "${DOCKER_TOKEN:?could not read Docker token from $REGISTRY_SECRETS}"

AWS="aws --profile $PROFILE --region $REGION"

# ── SSH key pair ──────────────────────────────────────────────────────────────
ssh-keygen -t ed25519 -f "$KEY_FILE" -N "" -C "$KEY_NAME" >/dev/null
chmod 600 "$KEY_FILE"
$AWS ec2 import-key-pair --key-name "$KEY_NAME" \
    --public-key-material "fileb://${KEY_FILE}.pub" --query 'KeyName' --output text

# ── Security group (SSH from this host's IP only) ─────────────────────────────
MY_IP=$(curl -s https://checkip.amazonaws.com)/32
SG_ID=$($AWS ec2 describe-security-groups --filters "Name=group-name,Values=$SG_NAME" \
    --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)
if [ "$SG_ID" = "None" ] || [ -z "$SG_ID" ]; then
    SG_ID=$($AWS ec2 create-security-group --group-name "$SG_NAME" \
        --description "Temporary: HA armv7 build host" --query 'GroupId' --output text)
fi
$AWS ec2 authorize-security-group-ingress --group-id "$SG_ID" \
    --protocol tcp --port 22 --cidr "$MY_IP" 2>/dev/null || true
echo "Security group $SG_ID (SSH from $MY_IP)"

# ── Latest Ubuntu 24.04 arm64 AMI (4 KB-page generic kernel) ──────────────────
AMI_ID=$($AWS ec2 describe-images --owners 099720109477 \
    --filters "Name=name,Values=ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-arm64-server-*" \
              "Name=state,Values=available" \
    --query 'sort_by(Images, &CreationDate)[-1].ImageId' --output text)

# ── Launch ────────────────────────────────────────────────────────────────────
INSTANCE_ID=$($AWS ec2 run-instances --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" \
    --key-name "$KEY_NAME" --security-group-ids "$SG_ID" \
    --block-device-mappings "[{\"DeviceName\":\"/dev/sda1\",\"Ebs\":{\"VolumeSize\":$VOLUME_SIZE,\"VolumeType\":\"gp3\",\"DeleteOnTermination\":true}}]" \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=ha-armv7-build},{Key=Purpose,Value=ha-armv7-build},{Key=Temporary,Value=true}]" \
    --metadata-options "HttpTokens=required,HttpEndpoint=enabled" \
    --query 'Instances[0].InstanceId' --output text)
echo "Launched $INSTANCE_ID"
$AWS ec2 wait instance-running --instance-ids "$INSTANCE_ID"
PUBLIC_IP=$($AWS ec2 describe-instances --instance-ids "$INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)

cat > "$STATE_FILE" <<EOF
INSTANCE_ID=$INSTANCE_ID
PUBLIC_IP=$PUBLIC_IP
KEY_NAME=$KEY_NAME
SG_ID=$SG_ID
KEY_FILE=$KEY_FILE
PROFILE=$PROFILE
REGION=$REGION
EOF
echo "Instance $INSTANCE_ID at $PUBLIC_IP (state -> $STATE_FILE)"

SSH="ssh -i $KEY_FILE -o StrictHostKeyChecking=no -o ConnectTimeout=10 ubuntu@$PUBLIC_IP"
echo "Waiting for SSH..."
for i in $(seq 1 30); do $SSH true 2>/dev/null && break; sleep 10; done

# ── Install Docker + verify armv7 ─────────────────────────────────────────────
$SSH bash -s <<'REMOTE'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq && sudo apt-get install -y -qq ca-certificates curl git
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
sudo apt-get update -qq && sudo apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin
sudo usermod -aG docker ubuntu
echo "armv7 check: $(sudo docker run --rm --platform linux/arm/v7 alpine:3.24 cat /etc/apk/arch)"
REMOTE

# ── Copy repo (patches + scripts + config only; NOT keys/repos/logs) ──────────
$SSH 'mkdir -p ~/ha-armv7'
scp -i "$KEY_FILE" -o StrictHostKeyChecking=no -r \
    "$REPO_ROOT/patches" "$REPO_ROOT/scripts" ubuntu@$PUBLIC_IP:~/ha-armv7/
[ -f "$REPO_ROOT/config.env" ] && scp -i "$KEY_FILE" -o StrictHostKeyChecking=no \
    "$REPO_ROOT/config.env" ubuntu@$PUBLIC_IP:~/ha-armv7/

# ── Start the build in tmux ───────────────────────────────────────────────────
$SSH bash -s -- "$DOCKER_USER" "$DOCKER_TOKEN" <<'REMOTE'
DOCKER_USER="$1"; DOCKER_TOKEN="$2"
sudo tmux new-session -d -s build \
  "sudo -u ubuntu -H sg docker -c 'bash ~/ha-armv7/scripts/build.sh \"$DOCKER_USER\" \"$DOCKER_TOKEN\"'"
echo "Build started in tmux session 'build'."
REMOTE

echo ""
echo "=== Building ==="
echo "Monitor:  ssh -i $KEY_FILE ubuntu@$PUBLIC_IP 'tail -f ~/ha-armv7/logs/build-master.log'"
echo "Teardown: bash $SCRIPT_DIR/teardown.sh"
