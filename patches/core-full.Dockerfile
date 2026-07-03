# armv7 custom build — Home Assistant Core 2026.7.0 for linux/arm/v7
# FULL BUILD (slim, multi-stage): bakes in ALL integration requirements, but the
# build toolchain is confined to the builder stage. The final image ships only
# the Python environment + runtime shared libraries, so it is far smaller than
# the single-stage full build (~2-2.5 GB vs ~4.7 GB).
# syntax=docker/dockerfile@sha256:2780b5c3bab67f1f76c781860de469442999ed1a0d7992a5efdf2cffc0e3d769

ARG BUILD_FROM
# ─── Builder stage: full toolchain, installs every requirement ─────────────────
FROM ${BUILD_FROM} AS full-builder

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
        libsodium-dev \
        libtool \
        libxml2-dev \
        libxslt-dev \
        linux-headers \
        mariadb-dev \
        mpc1-dev \
        mpfr-dev \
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

ENV \
    UV_SYSTEM_PYTHON=true \
    UV_NO_CACHE=true \
    CARGO_NET_GIT_FETCH_WITH_CLI=true \
    GRPC_PYTHON_BUILD_SYSTEM_OPENSSL=true \
    GRPC_PYTHON_BUILD_WITH_CYTHON=true \
    NPY_DISABLE_SVML=1 \
    NPY_NUM_BUILD_JOBS=1 \
    REQUIRE_SQLALCHEMY_CEXT=1 \
    # armv7 fix: CPython here reports sysconfig.get_platform()=linux-aarch64
    # (configured against the aarch64 kernel), so maturin/setuptools tag freshly
    # built wheels linux_aarch64 and uv then rejects them on the armv7l
    # interpreter. Forcing the host platform makes builds tag wheels linux_armv7l.
    _PYTHON_HOST_PLATFORM=linux-armv7l \
    # armv7 fix: Intel ISA-L has no 32-bit-ARM assembly, so python-isal's bundled
    # build produces no static lib. Link against Alpine's system isa-l instead.
    PYTHON_ISAL_LINK_DYNAMIC=true

WORKDIR /usr/src

# Keep requirements.txt at WORKDIR root so the embedded
# "-c homeassistant/package_constraints.txt" resolves correctly.
COPY requirements.txt requirements.txt
COPY homeassistant/package_constraints.txt homeassistant/package_constraints.txt
COPY requirements_all.txt homeassistant/requirements_all.txt
COPY install-all-reqs.sh /tmp/install-all-reqs.sh

RUN \
    pip3 install --no-cache-dir "uv==$(awk -F'==' '/^uv==/{print $2}' requirements.txt)" \
    && uv pip install -r requirements.txt

# Install all integration requirements one-by-one, skipping failures
RUN bash /tmp/install-all-reqs.sh homeassistant/requirements_all.txt homeassistant/package_constraints.txt

## Setup Home Assistant Core (editable install → source lives at /usr/src/homeassistant)
COPY --parents LICENSE* README* homeassistant/ pyproject.toml homeassistant/
RUN \
    uv pip install -e ./homeassistant \
    && python3 -m compileall homeassistant/homeassistant \
    && echo "BUILD COMPLETE"

# ─── Final image: clean base + runtime libs + copied Python env ────────────────
FROM ${BUILD_FROM}

LABEL \
    io.hass.type="core" \
    org.opencontainers.image.authors="The Home Assistant Authors" \
    org.opencontainers.image.description="Open-source home automation platform running on Python 3 (armv7 full community build 2026.7.0 — unofficial, slim)" \
    org.opencontainers.image.documentation="https://www.home-assistant.io/docs/" \
    org.opencontainers.image.licenses="Apache-2.0" \
    org.opencontainers.image.title="Home Assistant" \
    org.opencontainers.image.url="https://www.home-assistant.io/"

ENV \
    S6_SERVICES_GRACETIME=240000 \
    UV_SYSTEM_PYTHON=true \
    UV_NO_CACHE=true

# Runtime shared libraries linked by the compiled extensions. These are the
# runtime counterparts of the -dev packages used in the builder; apk pulls their
# transitive runtime deps automatically. (Many are already in ha-base — no-op.)
# hadolint ignore=DL3019
RUN \
    --mount=type=cache,target=/var/cache/apk,sharing=locked \
    apk add --update-cache \
        cups-libs \
        fftw \
        freetype \
        glib \
        gmp \
        harfbuzz \
        isa-l \
        lapack \
        libffi \
        libgfortran \
        libgomp \
        libjpeg-turbo \
        libpng \
        libpq \
        libsodium \
        libxml2 \
        libxslt \
        mpc1 \
        mpfr \
        openblas \
        openjpeg \
        tiff \
        uchardet \
        yaml \
        zlib-ng

WORKDIR /usr/src

# Home Assistant S6-Overlay service definitions
COPY rootfs /

# go2rtc binary — multi-arch digest, resolves linux/arm/v7 automatically
COPY --from=ghcr.io/alexxit/go2rtc:1.9.14@sha256:675c318b23c06fd862a61d262240c9a63436b4050d177ffc68a32710d9e05bae /usr/local/bin/go2rtc /bin/go2rtc

# Copy the fully-populated Python environment (interpreter + all site-packages +
# console scripts) and the editable HA Core source tree from the builder.
COPY --from=full-builder /usr/local /usr/local
COPY --from=full-builder /usr/src/homeassistant /usr/src/homeassistant

# Sanity: go2rtc runs and HA imports on armv7
RUN \
    go2rtc --version \
    && python3 -c "from homeassistant.const import __version__; print('HA', __version__)"

WORKDIR /config
