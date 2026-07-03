ARG BASE_IMAGE=alpine
ARG ALPINE_VERSION=3.24
ARG BUILD_FROM=${BASE_IMAGE}:${ALPINE_VERSION}

################
# Build jemalloc
################

FROM ${BUILD_FROM} AS jemalloc-build

ENV LANG="C.UTF-8"

SHELL ["/bin/ash", "-o", "pipefail", "-x", "-c"]

ARG JEMALLOC_VERSION=5.3.1

WORKDIR /usr/src/jemalloc

ADD "https://github.com/jemalloc/jemalloc.git#${JEMALLOC_VERSION}" /usr/src/jemalloc

# armv7 patch: detect actual kernel page size (4KB on armv7, may be 64KB on aarch64).
# Upstream hardcodes --with-lg-page=16 (64KB) which causes jemalloc to crash on 4KB
# page kernels. We auto-detect it at build time so the same Dockerfile works on both.
RUN \
    --mount=type=cache,target=/var/cache/apk,sharing=locked \
    apk add --update-cache --virtual .build-deps \
        build-base \
        autoconf \
        git \
    && echo "armv7 build: using 4KB page size (lg-page=12) for jemalloc" \
    && ./autogen.sh \
        --with-lg-page=12 \
    && make -j "$(nproc)" \
    && make install_lib_shared install_bin \
    && apk del .build-deps \
    && rm -rf /usr/src/*

############################
# Intermediary merge image #
############################

FROM ${BUILD_FROM} AS merge

ENV LANG="C.UTF-8"

SHELL ["/bin/ash", "-o", "pipefail", "-x", "-c"]

ARG BASHIO_REPOSITORY=hassio-addons/bashio
ARG BASHIO_VERSION=0.17.5
ARG S6_OVERLAY_ARCH
ARG S6_OVERLAY_REPOSITORY=just-containers/s6-overlay
ARG S6_OVERLAY_VERSION=3.2.3.0
ARG TEMPIO_ARCH
ARG TEMPIO_REPOSITORY=home-assistant/tempio
ARG TEMPIO_VERSION=2026.05.0

# Sanity check for later steps
ARG TARGETARCH
ARG TARGETVARIANT
RUN \
    if [ -z "${TARGETARCH}" ]; then \
        echo "TARGETARCH is not set, please use Docker BuildKit for the build." && exit 1; \
    fi

# Content created in the build stage
COPY --link --from=jemalloc-build / /

# Base system packages
RUN \
    --mount=type=cache,target=/var/cache/apk,sharing=locked \
    apk add --update-cache \
        bash \
        bind-tools \
        ca-certificates \
        curl \
        jq \
        libstdc++ \
        tzdata \
        xz

# S6-Overlay (arch-independent layers)
ADD --unpack=true "https://github.com/${S6_OVERLAY_REPOSITORY}/releases/download/v${S6_OVERLAY_VERSION}/s6-overlay-noarch.tar.xz" /
ADD --unpack=true "https://github.com/${S6_OVERLAY_REPOSITORY}/releases/download/v${S6_OVERLAY_VERSION}/s6-overlay-symlinks-arch.tar.xz" /
ADD --unpack=true "https://github.com/${S6_OVERLAY_REPOSITORY}/releases/download/v${S6_OVERLAY_VERSION}/s6-overlay-symlinks-noarch.tar.xz" /

# bashio
ADD --unpack=true "https://github.com/${BASHIO_REPOSITORY}/archive/v${BASHIO_VERSION}.tar.gz" /usr/src/bashio

WORKDIR /usr/src/bashio

# Install bashio
RUN \
    mv /usr/src/bashio/bashio-*/lib /usr/lib/bashio \
    && ln -s /usr/lib/bashio/bashio /usr/bin/bashio

# Arch-specific downloads (tempio and s6-overlay)
# armv7 patch: restored 'arm' case for TARGETARCH=arm (armv7 variant).
# s6-overlay v3.2.3.0 ships s6-overlay-arm.tar.xz (armv7/armhf).
# tempio_armv7 is the armv7 binary. This case was removed in docker-base when
# HA dropped 32-bit support; we add it back for this custom build.
RUN \
    case "${TARGETARCH}" in \
        amd64) \
            S6_OVERLAY_ARCH="${S6_OVERLAY_ARCH:-x86_64}" \
            ;; \
        arm64) \
            S6_OVERLAY_ARCH="${S6_OVERLAY_ARCH:-aarch64}" \
            TEMPIO_ARCH="${TEMPIO_ARCH:-aarch64}" \
            ;; \
        arm) \
            S6_OVERLAY_ARCH="${S6_OVERLAY_ARCH:-arm}" \
            TEMPIO_ARCH="${TEMPIO_ARCH:-armv7}" \
            ;; \
    esac \
    && echo "Selected from TARGETARCH=${TARGETARCH} TARGETVARIANT=${TARGETVARIANT:-} arch-specific" \
        " S6_OVERLAY_ARCH=${S6_OVERLAY_ARCH:=${TARGETARCH}}" \
        " TEMPIO_ARCH=${TEMPIO_ARCH:=${TARGETARCH}}" \
    && curl -L -f -s "https://github.com/${S6_OVERLAY_REPOSITORY}/releases/download/v${S6_OVERLAY_VERSION}/s6-overlay-${S6_OVERLAY_ARCH}.tar.xz" \
        | tar Jxvf - -C / \
    && curl -L -f -s -o /usr/bin/tempio \
        "https://github.com/${TEMPIO_REPOSITORY}/releases/download/${TEMPIO_VERSION}/tempio_${TEMPIO_ARCH}" \
    && chmod a+x /usr/bin/tempio

# Touch-ups and cleanup
RUN \
    mkdir -p /etc/fix-attrs.d \
    && mkdir -p /etc/services.d \
    && rm -rf /usr/src/bashio

# Root filesystem
COPY rootfs /

#########################
# Final flattened image #
#########################

# Inherit config from the original base image
FROM ${BUILD_FROM}

# Copy everything from the merged build
COPY --from=merge / /

# S6-Overlay entrypoint
ENTRYPOINT ["/init"]

# Set shell
SHELL ["/bin/ash", "-o", "pipefail", "-c"]

# armv7 patch: drop the HA wheel index extra-index since there are no armv7/cp314
# wheels there; we build from source instead.
ARG EXTRA_INDEX_URL=https://pypi.org/simple

# Default env for S6 and Python/uv
ENV \
    LANG="C.UTF-8" \
    S6_BEHAVIOUR_IF_STAGE2_FAILS=2 \
    S6_CMD_WAIT_FOR_SERVICES_MAXTIME=0 \
    S6_CMD_WAIT_FOR_SERVICES=1 \
    S6_SERVICES_READYTIME=50 \
    PIP_EXTRA_INDEX_URL=$EXTRA_INDEX_URL \
    UV_EXTRA_INDEX_URL=$EXTRA_INDEX_URL

LABEL \
    io.hass.type="base" \
    io.hass.base.name="alpine"
