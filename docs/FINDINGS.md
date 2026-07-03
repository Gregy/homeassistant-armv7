# Findings: building Home Assistant 2026.7.0 for armv7 (cp314 / Alpine 3.24)

This is the engineering log — every non-obvious problem hit while rebuilding the
image chain for 32-bit ARM, with root cause and fix. If you're porting a later
HA release, this is the list of things that will bite you.

## Background

HA dropped 32-bit ARM after **2025.12**:
- armv7 base images stopped at Python 3.13 / Alpine 3.22.
- The `musllinux_armv7l` wheels for `cp314` were never built on HA's wheel index.
- `armv7-homeassistant` image tags ended.

HA 2026.7.0 needs **Python ≥ 3.14.2 on Alpine 3.24**. So every layer has to be
rebuilt from source for armv7, and anything that normally arrives as a prebuilt
wheel must now compile.

The image chain (each `FROM` the previous):

```
alpine:3.24
  → base-alpine        (docker-base/alpine)        jemalloc, s6-overlay, bashio, tempio
  → base-python 3.14   (docker-base/python/3.14)   CPython from source
  → ha-base            (docker/Dockerfile)          ssocr, libcec, picotts, telldus, apk deps
  → core               (core/Dockerfile)            HA + all Python requirements
```

---

## 1. Build host: Graviton2/3, native execution, no QEMU

AWS Graviton2 and Graviton3 execute 32-bit ARM (AArch32) code natively at EL0, so
a `--platform linux/arm/v7` container runs at full native speed — no emulation.
This turns an otherwise multi-day QEMU build into a couple of hours.

- **Use m6g / c6g / t4g / r6g (Graviton2)** or the Graviton3 equivalents.
- **Graviton4 removed AArch32 support** — it cannot run armv7 containers
  natively. Don't use c8g/m8g/r8g.
- Use a standard **4 KB-page kernel** AMI (Ubuntu 24.04 arm64 generic). Some
  arm64 kernels use 64 KB pages, which breaks 32-bit compatibility.

Verify before building:

```bash
docker run --rm --platform linux/arm/v7 alpine:3.24 cat /etc/apk/arch   # -> armv7
```

Fallback if you must: `qemu-user-static` + binfmt on the same host (slow).

## 2. `uname -m` returns `aarch64` inside armv7 containers

On an aarch64 kernel, `uname -m` inside a `linux/arm/v7` container reports
`aarch64`, not `armv7l`. Any build logic that keys off `uname -m` will
misdetect the architecture.

**Fix:** use `/etc/apk/arch` (returns `armv7`) for arch checks. This also
underlies problem #6 below.

## 3. jemalloc: wrong page size → crash

`base-alpine` compiles jemalloc from source. Upstream hardcodes
`--with-lg-page=16` (64 KB pages). armv7 uses **4 KB pages**, and a jemalloc
built for 64 KB pages crashes at runtime on a 4 KB-page kernel.

**Fix** (`patches/docker-base-alpine.Dockerfile`): build with
`--with-lg-page=12` (2¹² = 4096).

> Note: don't try to auto-detect this with `getconf PAGESIZE` piped into
> autogen — a two-line result gets misparsed as a machine type. Hardcode 12.

## 4. s6-overlay arm mapping was deleted from docker-base

When HA dropped 32-bit support, docker-base removed the `TARGETARCH=arm` case
that maps to `s6-overlay-arm.tar.xz`. The build then fails to fetch the s6
overlay for armv7.

**Fix** (`patches/docker-base-alpine.Dockerfile`): restore the case:

```
arm) S6_OVERLAY_ARCH=arm ; TEMPIO_ARCH=armv7 ;;
```

s6-overlay v3.2.3.0 still ships `s6-overlay-arm.tar.xz`, and tempio still
publishes `tempio_armv7`, so no upstream artifacts are missing — only the
mapping.

## 5. CPython build flags

`base-python` builds CPython 3.14 from source. Two adjustments
(`patches/docker-base-python.Dockerfile`):
- Skip the cosign/sigstore verification step (tooling not reliably available in
  this context).
- Restore `EXTRA_CFLAGS="-DTHREAD_STACK_SIZE=0x200000"` — the larger thread
  stack matters on armv7.

## 6. The wheel-tag trap — the one that costs you a night

**Symptom:** many packages that need to compile fail during `uv pip install`
with, e.g.:

```
The built wheel `rpds_py-2026.6.3-cp314-cp314-linux_aarch64.whl`
is not compatible with the current Python 3.14 on Linux armv7l
```

The compiler actually produced correct **armv7** code (Alpine's `rustc` host is
`armv7-alpine-linux-musleabihf`). The problem is the **wheel platform tag**.

**Root cause:** the CPython we built reports
`sysconfig.get_platform() = linux-aarch64` — it was configured against the
aarch64 kernel (see #2). `maturin` (and `setuptools`) derive the wheel tag from
that, so they stamp freshly-built wheels `linux_aarch64`. Meanwhile the
interpreter's *accepted* tags (via `packaging.tags`) are the correct
`musllinux_1_2_armv7l` / `armv7l` set. `uv` therefore rejects the wheel it just
built.

This silently poisons every from-source build of a compiled package. It's why
`rpds-py`, `jiter`, `epaper-dithering` and everything depending on them
(`zha`, `zha-quirks`, `zigpy`, `universal-silabs-flasher`, `matrix-nio`, `mcp`,
`openai`, `anthropic`, `py-opendisplay`, `deebot-client`) failed.

**Fix:** set at build time

```
_PYTHON_HOST_PLATFORM=linux-armv7l
```

`sysconfig.get_platform()` honors this env var, so builds tag wheels
`linux_armv7l`, which the interpreter accepts. One line, nine packages fixed.

> A cleaner long-term fix is to make CPython's `configure` report `armv7l` in the
> first place (correct the build triple), but the env var is a reliable
> low-risk override and also fixes any runtime `pip install`.

## 7. isal / Intel ISA-L has no 32-bit ARM assembly

**Symptom:**

```
ld: cannot find .../bin/isa-l.a: No such file or directory
```

`python-isal` bundles Intel's ISA-L, which only has x86_64 and aarch64
assembly — the bundled build produces no library on armv7.

**Fix:** Alpine ships an armv7 `isa-l` package, so link against the system
library instead of the bundled one:
- add `isa-l-dev` to the builder's apk set (and `isa-l` to the final image),
- build with `PYTHON_ISAL_LINK_DYNAMIC=true`.

isal is only a gzip accelerator; HA falls back to stdlib `zlib`/`gzip` without
it, so this is optional — but with the system lib it works.

## 8. numpy runtime libraries

numpy compiles fine but at runtime links `libopenblas.so.3` and
`libgfortran.so.5`. `openblas-dev`/`gfortran` are build-time only, so a
multi-stage final image must `apk add` the **runtime** counterparts
(`openblas`, `libgfortran`, and — for other extensions — `lapack`, `libsodium`,
`freetype`, `harfbuzz`, `libjpeg-turbo`, `libpng`, `tiff`, `openjpeg`,
`libxml2`, `libxslt`, `yaml`, `uchardet`, `libpq`, `fftw`, `gmp`, `mpfr`,
`mpc1`, `zlib-ng`, `glib`, `cups-libs`, `isa-l`, `libgomp`). See
`patches/core-full-slim.Dockerfile`.

Also set `NPY_NUM_BUILD_JOBS=1` and `NPY_DISABLE_SVML=1` for the numpy source
build on armv7.

## 9. requirements.txt must live at the WORKDIR root

HA's `requirements.txt` contains `-c homeassistant/package_constraints.txt`.
pip/uv resolve that constraint path **relative to the requirements file's own
directory**. If you `COPY requirements.txt` into a subdirectory (e.g.
`homeassistant/requirements.txt`), the constraint resolves to
`homeassistant/homeassistant/package_constraints.txt` and the build fails.

**Fix:** always `COPY requirements.txt requirements.txt` at the WORKDIR root and
`COPY homeassistant/package_constraints.txt homeassistant/package_constraints.txt`
alongside it.

## 10. Packages that already have armv7 wheels on PyPI

Not everything needs compiling — these ship `cp314 musllinux_armv7l` wheels on
PyPI and install without a toolchain: `orjson`, `pydantic-core`, `uv` itself.
Point the extra index at `pypi.org` (`patches/docker-base-alpine.Dockerfile`)
rather than HA's wheel index (which has no armv7/cp314 wheels).

## 11. go2rtc, tempio, s6-overlay all still ship armv7

- `go2rtc` 1.9.14: the multi-arch manifest includes `linux/arm/v7`; the
  `COPY --from=ghcr.io/alexxit/go2rtc:...@sha256:...` resolves it automatically.
- `tempio`: publishes `tempio_armv7`.
- `s6-overlay` 3.2.3.0: ships `s6-overlay-arm.tar.xz`.

## 12. Image size: keep the toolchain out (multi-stage)

The first working "full" image was **4.67 GB** because it installed all
requirements in a single stage and left `rust`, `cargo`, `gcc`, `build-base`
and every `-dev` package in the final layer. Docker layers are additive, so
`apk del` afterwards doesn't shrink anything.

**Fix** (`patches/core-full-slim.Dockerfile`): a builder stage installs
everything, then a clean final stage `apk add`s only the runtime shared libs and
`COPY --from=builder`s the finished Python environment
(`/usr/local`) plus the editable HA source (`/usr/src/homeassistant`). Result:
**2.78 GB**, no compiler in the image. This is the same net effect the official
images get "for free" by installing prebuilt wheels.

For reference, the official aarch64 image is ~570 MB *compressed* (~1.8 GB on
disk) — the remaining gap is the ~dozen packages we compile from source plus a
couple of runtime libs the prebuilt-wheel path bundles more efficiently.

## 13. Miscellaneous API/version drift

- `homeassistant.__version__` moved to `homeassistant.const.__version__` in
  2026.7.0 — update smoke tests accordingly.
- A shallow `git clone --depth 1 --branch <tag>` of `core` occasionally leaves
  an incomplete working tree (missing `requirements_all.txt`, files shown as
  deleted). Follow the clone with `git reset --hard HEAD` to force a clean
  checkout.

---

## Quick checklist for a new release

1. Bump `HA_VERSION`; check the required Python/Alpine versions.
2. Rebuild base-alpine (keep the jemalloc + s6 + pypi-index patches).
3. Rebuild base-python (bump the CPython minor if needed).
4. Rebuild ha-base.
5. Build core with `_PYTHON_HOST_PLATFORM=linux-armv7l` and
   `PYTHON_ISAL_LINK_DYNAMIC=true` set; multi-stage to keep it slim.
6. Smoke-test: `from homeassistant.const import __version__`, import the
   compiled-extension packages, numpy float32 sanity, isal roundtrip,
   `go2rtc --version`.
7. New compiled deps that fail? 99% of the time it's the wheel-tag trap (#6) —
   confirm `_PYTHON_HOST_PLATFORM` is exported in that build stage.
