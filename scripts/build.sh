#!/bin/bash
# build.sh — runs on the armv7-capable build host. Builds the full image chain
#   alpine → base-alpine → base-python 3.14 → ha-base → core (complete, slim)
# then smoke-tests and pushes to Docker Hub.
#
# Usage (normally invoked by provision.sh):
#   bash build.sh [DOCKER_USER] [DOCKER_TOKEN]
# Credentials fall back to the REGISTRY_SECRETS file if not passed as args.
set -euo pipefail

# ── Load config ───────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
[ -f "$REPO_ROOT/config.env" ] && source "$REPO_ROOT/config.env"

IMAGE_REPO="${IMAGE_REPO:-gregy/homeassistant-armv7}"
HA_VERSION="${HA_VERSION:-2026.7.0}"
REGISTRY_SECRETS="${REGISTRY_SECRETS:-$HOME/registry_secrets}"

DOCKER_USER="${1:-$(grep -oP '(?<=-u )\S+' "$REGISTRY_SECRETS")}"
DOCKER_TOKEN="${2:-$(grep -E '^dckr_pat_' "$REGISTRY_SECRETS" | tr -d '[:space:]')}"
: "${DOCKER_USER:?need docker hub user}" "${DOCKER_TOKEN:?need docker hub token}"

WORKDIR=~/ha-armv7
LOG_DIR=$WORKDIR/logs
REPOS=$WORKDIR/repos
PATCHES=$REPO_ROOT/patches
mkdir -p "$LOG_DIR" "$REPOS"
exec > >(tee -a "$LOG_DIR/build-master.log") 2>&1

PLATFORM=linux/arm/v7
export DOCKER_BUILDKIT=1

BASE_ALPINE=$IMAGE_REPO:base-alpine3.24
BASE_PYTHON=$IMAGE_REPO:base-python3.14-alpine3.24
BASE_HA=$IMAGE_REPO:ha-base-$HA_VERSION
IMAGE=$IMAGE_REPO:$HA_VERSION
IMAGE_LATEST=$IMAGE_REPO:latest

echo "=== Build started $(date) — $IMAGE (HA $HA_VERSION) ==="
echo "=== Host: $(uname -a) ==="

# ── Login + verify native armv7 execution ────────────────────────────────────
echo "$DOCKER_TOKEN" | docker login -u "$DOCKER_USER" --password-stdin

# uname -m lies inside armv7 containers on aarch64 kernels; use /etc/apk/arch.
APKARCH=$(docker run --rm --platform "$PLATFORM" alpine:3.24 cat /etc/apk/arch)
echo "Container /etc/apk/arch: $APKARCH"
echo "$APKARCH" | grep -q armv7 || { echo "ERROR: not armv7 (got $APKARCH)"; exit 1; }
echo "armv7 native execution confirmed."

# ── Clone upstream repos ──────────────────────────────────────────────────────
clone() {  # url dest [ref]
    local url="$1" dest="$2" ref="${3:-}"
    if [ -d "$dest/.git" ]; then echo "exists: $dest"; return; fi
    if [ -n "$ref" ]; then git clone --depth 1 --branch "$ref" "$url" "$dest";
    else git clone --depth 1 "$url" "$dest"; fi
    # Shallow clones sometimes check out incompletely — force a clean tree.
    git -C "$dest" reset --hard HEAD
}
clone https://github.com/home-assistant/docker-base.git "$REPOS/docker-base"
clone https://github.com/home-assistant/docker.git      "$REPOS/docker-ha"
clone https://github.com/home-assistant/core.git        "$REPOS/core-$HA_VERSION" "$HA_VERSION"

# ── Apply patches (over the upstream Dockerfiles) ─────────────────────────────
cp "$PATCHES/docker-base-alpine.Dockerfile" "$REPOS/docker-base/alpine/Dockerfile"
cp "$PATCHES/docker-base-python.Dockerfile" "$REPOS/docker-base/python/3.14/Dockerfile"
cp "$PATCHES/docker-ha.Dockerfile"          "$REPOS/docker-ha/Dockerfile"
cp "$SCRIPT_DIR/install-all-reqs.sh"        "$REPOS/core-$HA_VERSION/install-all-reqs.sh"

# ── Step 1: Alpine base ───────────────────────────────────────────────────────
echo "=== STEP 1: $BASE_ALPINE ==="
docker buildx build --platform "$PLATFORM" --tag "$BASE_ALPINE" \
    --file "$REPOS/docker-base/alpine/Dockerfile" --load \
    "$REPOS/docker-base/alpine/" 2>&1 | tee "$LOG_DIR/build-1-alpine.log"

# ── Step 2: Python 3.14 base ──────────────────────────────────────────────────
echo "=== STEP 2: $BASE_PYTHON ==="
docker buildx build --platform "$PLATFORM" --build-arg "BUILD_FROM=$BASE_ALPINE" \
    --tag "$BASE_PYTHON" --file "$REPOS/docker-base/python/3.14/Dockerfile" --load \
    "$REPOS/docker-base/python/3.14/" 2>&1 | tee "$LOG_DIR/build-2-python.log"

# ── Step 3: HA base ───────────────────────────────────────────────────────────
echo "=== STEP 3: $BASE_HA ==="
docker buildx build --platform "$PLATFORM" --build-arg "BUILD_FROM=$BASE_PYTHON" \
    --build-arg "BUILD_ARCH=armv7" --tag "$BASE_HA" \
    --file "$REPOS/docker-ha/Dockerfile" --load \
    "$REPOS/docker-ha/" 2>&1 | tee "$LOG_DIR/build-3-ha-base.log"

# ── Step 4: Core (complete, multi-stage slim) ─────────────────────────────────
echo "=== STEP 4: $IMAGE  (compiles from source — expect 1-2h) ==="
docker buildx build --platform "$PLATFORM" --build-arg "BUILD_FROM=$BASE_HA" \
    --tag "$IMAGE" --tag "$IMAGE_LATEST" \
    --file "$PATCHES/core-full.Dockerfile" --load \
    "$REPOS/core-$HA_VERSION/" 2>&1 | tee "$LOG_DIR/build-4-core.log"

echo "--- failed integration requirements (only the harmless -r directive expected) ---"
grep "FAILED to install:" "$LOG_DIR/build-4-core.log" | sed 's/.*FAILED to install: //' || echo "(none)"

# ── Step 5: Smoke test ────────────────────────────────────────────────────────
echo "=== STEP 5: smoke test ==="
docker run --rm --platform "$PLATFORM" "$IMAGE" python3 -c "
import sys
from homeassistant.const import __version__
print('Python:', sys.version.split()[0], '| HA:', __version__)
import aiohttp, sqlalchemy, cryptography, orjson
import numpy as np
a = np.array([1,2,3], dtype=np.float32); assert a.sum() == 6.0
print('core extensions + numpy', np.__version__, 'OK')
" 2>&1 | tee "$LOG_DIR/smoke-test.log"
docker run --rm --platform "$PLATFORM" "$IMAGE" go2rtc --version 2>&1 | tee -a "$LOG_DIR/smoke-test.log"

# ── Step 6: Push ──────────────────────────────────────────────────────────────
echo "=== STEP 6: push ==="
for t in "$BASE_ALPINE" "$BASE_PYTHON" "$BASE_HA" "$IMAGE" "$IMAGE_LATEST"; do
    docker push "$t" 2>&1 | tee "$LOG_DIR/push-$(echo "$t" | tr '/:' '__').log"
done

echo "=== Build complete $(date) ==="
docker inspect --format='{{index .RepoDigests 0}}' "$IMAGE" 2>/dev/null || true
echo "BUILD_SUCCESS" >> "$LOG_DIR/build-master.log"
