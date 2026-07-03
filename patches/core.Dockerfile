# armv7 custom build — Home Assistant Core 2026.7.0 for linux/arm/v7
# Based on official Dockerfile but modified to:
#   1. Use a builder stage that compiles Python packages from source (no armv7/cp314
#      wheels on HA's wheel index).
#   2. Install only core requirements + user's integration requirements (not full
#      requirements_all.txt which is ~2000 packages).
#   3. Allow uv to fall back to PyPI wheels where armv7 wheels exist (orjson,
#      pydantic-core, uv itself, etc.).
# syntax=docker/dockerfile@sha256:2780b5c3bab67f1f76c781860de469442999ed1a0d7992a5efdf2cffc0e3d769

ARG BUILD_FROM
# ─── Builder stage ───────────────────────────────────────────────────────────
FROM ${BUILD_FROM} AS wheel-builder

WORKDIR /usr/src

# Build tools sourced from HA's 2025.11.0 wheels workflow (last armv7 build era).
# nasm: ISA-L (aiohttp-fast-zlib); ffmpeg-dev: av (PyAV); openblas-dev/gfortran:
# numpy; libxml2-dev/libxslt-dev: lxml; mariadb-dev + postgresql-dev: DB clients;
# cargo/rust: cryptography, orjson (if no wheel), etc.
# hadolint ignore=DL3019
RUN \
    --mount=type=cache,target=/var/cache/apk,sharing=locked \
    apk add --update-cache \
        autoconf \
        automake \
        blas-dev \
        bluez-dev \
        build-base \
        cargo \
        cmake \
        cups-dev \
        eudev-dev \
        fftw-dev \
        ffmpeg-dev \
        freetype-dev \
        gfortran \
        git \
        glib-dev \
        gmp-dev \
        harfbuzz-dev \
        isa-l-dev \
        lapack-dev \
        libffi-dev \
        libjpeg-turbo-dev \
        libpng-dev \
        libtool \
        libxml2-dev \
        libxslt-dev \
        linux-headers \
        mariadb-dev \
        mpc1-dev \
        mpfr-dev \
        libsodium-dev \
        nasm \
        openblas-dev \
        openjpeg-dev \
        openssl-dev \
        pkgconf \
        postgresql-dev \
        rust \
        tiff-dev \
        uchardet-dev \
        yaml-dev \
        zlib-ng-dev

# Environment variables from HA's 2025.11.0 armv7 build configuration.
ENV \
    CARGO_NET_GIT_FETCH_WITH_CLI=true \
    GRPC_PYTHON_BUILD_SYSTEM_OPENSSL=true \
    GRPC_PYTHON_BUILD_WITH_CYTHON=true \
    NPY_DISABLE_SVML=1 \
    NPY_NUM_BUILD_JOBS=1 \
    REQUIRE_SQLALCHEMY_CEXT=1 \
    UV_SYSTEM_PYTHON=true \
    UV_NO_CACHE=true \
    # armv7 fix: CPython reports sysconfig.get_platform()=linux-aarch64, so
    # maturin/setuptools would tag freshly-built wheels linux_aarch64 and uv
    # would reject them on armv7l. Force the correct host platform tag.
    _PYTHON_HOST_PLATFORM=linux-armv7l \
    # armv7 fix: link python-isal against Alpine's system isa-l (no bundled
    # 32-bit-ARM assembly). Harmless if isal isn't among your requirements.
    PYTHON_ISAL_LINK_DYNAMIC=true

# IMPORTANT: Keep requirements.txt at WORKDIR root (/usr/src/requirements.txt).
# It contains "-c homeassistant/package_constraints.txt" which pip resolves
# relative to the requirements file's own directory. If we put requirements.txt
# inside homeassistant/, that constraint path becomes
# homeassistant/homeassistant/package_constraints.txt — which doesn't exist.
COPY requirements.txt requirements.txt
COPY homeassistant/package_constraints.txt homeassistant/package_constraints.txt
COPY requirements_user.txt requirements_user.txt

# Install uv (has armv7 musllinux wheel on PyPI — installs without compilation)
RUN pip3 install --no-cache-dir "uv==$(awk -F'==' '/^uv==/{print $2}' requirements.txt)"

# Build wheels for core requirements.
# requirements.txt already embeds "-c homeassistant/package_constraints.txt".
# Packages with pre-existing armv7 wheels (orjson, pydantic-core, etc.) are
# downloaded; packages needing compilation are built from source.
# grpcio and numpy are the slowest (expect 30-60min each on 16 cores).
RUN mkdir -p /wheelhouse && \
    pip3 wheel \
        --wheel-dir /wheelhouse \
        -r requirements.txt \
    2>&1 | tee /wheelhouse/build-core-reqs.log

# Build wheels for user integration requirements (separate pass so failures
# here don't abort the core build).
RUN pip3 wheel \
        --wheel-dir /wheelhouse \
        --constraint homeassistant/package_constraints.txt \
        -r requirements_user.txt \
    2>&1 | tee /wheelhouse/build-user-reqs.log

# ─── Final image ─────────────────────────────────────────────────────────────
FROM ${BUILD_FROM}

LABEL \
    io.hass.type="core" \
    org.opencontainers.image.authors="The Home Assistant Authors" \
    org.opencontainers.image.description="Open-source home automation platform running on Python 3 (armv7 custom build 2026.7.0)" \
    org.opencontainers.image.documentation="https://www.home-assistant.io/docs/" \
    org.opencontainers.image.licenses="Apache-2.0" \
    org.opencontainers.image.title="Home Assistant" \
    org.opencontainers.image.url="https://www.home-assistant.io/"

ENV \
    S6_SERVICES_GRACETIME=240000 \
    UV_SYSTEM_PYTHON=true \
    UV_NO_CACHE=true

WORKDIR /usr/src

# Home Assistant S6-Overlay
COPY rootfs /

# Runtime libraries needed by compiled Python extensions.
# These are NOT in the ha-base image and are NOT in the wheel-builder (dev-only);
# they must be present in the final image so the .so files can load.
#   openblas + libgfortran: numpy links libopenblas.so.3 + libgfortran.so.5
#   libsodium: PyNaCl links libsodium.so.26
# hadolint ignore=DL3019
RUN \
    --mount=type=cache,target=/var/cache/apk,sharing=locked \
    apk add --update-cache \
        isa-l \
        libgfortran \
        libsodium \
        openblas

# Add go2rtc binary — multi-arch digest, resolves linux/arm/v7 automatically
COPY --from=ghcr.io/alexxit/go2rtc:1.9.14@sha256:675c318b23c06fd862a61d262240c9a63436b4050d177ffc68a32710d9e05bae /usr/local/bin/go2rtc /bin/go2rtc

## Copy wheelhouse from builder
COPY --from=wheel-builder /wheelhouse /wheelhouse

# Same layout as wheel-builder: requirements.txt at WORKDIR root so the
# embedded "-c homeassistant/package_constraints.txt" resolves correctly.
COPY requirements.txt requirements.txt
COPY homeassistant/package_constraints.txt homeassistant/package_constraints.txt
COPY requirements_user.txt requirements_user.txt

RUN \
    # Verify go2rtc can be executed on armv7
    go2rtc --version \
    # Install uv at the version pinned in the requirements file
    && pip3 install --no-cache-dir "uv==$(awk -F'==' '/^uv==/{print $2}' requirements.txt)" \
    # Install core requirements — no-build: everything must be in /wheelhouse or
    # available as a pre-built armv7 wheel on PyPI. find-links takes priority.
    && uv pip install \
        --no-build \
        --find-links /wheelhouse \
        -r requirements.txt

# Install integration requirements (scoped to user's integrations)
RUN \
    uv pip install \
        --no-build \
        --find-links /wheelhouse \
        --constraint homeassistant/package_constraints.txt \
        -r requirements_user.txt

## Setup Home Assistant Core
COPY --parents LICENSE* README* homeassistant/ pyproject.toml homeassistant/
RUN \
    uv pip install \
        -e ./homeassistant \
    && python3 -m compileall \
        homeassistant/homeassistant \
    # Clean up wheelhouse from final image to reduce layer size
    && rm -rf /wheelhouse

WORKDIR /config
