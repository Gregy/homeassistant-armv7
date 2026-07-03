# Build guide

How to reproduce the `gregy/homeassistant-armv7:2026.7.0` image (or build your
own for a different HA version / Docker Hub namespace).

## Prerequisites

- An **armv7-capable build host**. The scripts provision an AWS **Graviton2**
  instance (native 32-bit ARM, no emulation). You can also bring your own host —
  anything where `docker run --platform linux/arm/v7 alpine:3.24 cat /etc/apk/arch`
  prints `armv7` (natively, or via `qemu-user-static` binfmt).
- Docker with BuildKit/buildx.
- A Docker Hub account + a Personal Access Token (Read & Write scope).
- For the AWS path: the AWS CLI, authenticated (`aws sso login --profile …`),
  with rights to launch EC2 in your account.

## 1. Configure

```bash
cp config.env.example config.env
$EDITOR config.env
```

Set at least:
- `IMAGE_REPO` — your Docker Hub `namespace/name`.
- `REGISTRY_SECRETS` — path to a file with your Docker Hub creds:
  ```
  -u YOUR_DOCKERHUB_USERNAME
  YOUR_DOCKERHUB_ACCESS_TOKEN
  ```
  (the token is a Docker Hub Personal Access Token; scripts find it by its
  `dckr_` prefix)
- `AWS_PROFILE_NAME`, `AWS_REGION`, `INSTANCE_TYPE` (Graviton2, e.g.
  `m6g.4xlarge`).

`config.env` and `registry_secrets` are gitignored. The token is read from the
file and never printed or passed on a command line.

## 2. Provision + build (AWS path)

```bash
bash scripts/provision.sh
```

This:
1. Creates a temporary SSH key pair + security group (SSH from your IP only).
2. Launches the Graviton2 instance (Ubuntu 24.04 arm64, 4 KB-page kernel).
3. Installs Docker and verifies native armv7 execution (`/etc/apk/arch`).
4. Copies this repo to the host and runs `scripts/build.sh` in a `tmux` session.

`scripts/build.sh` performs the full chain, each step logged to `~/ha-armv7/logs/`:

| Step | Image | Notes |
|------|-------|-------|
| 1 | `…:base-alpine3.24` | jemalloc (`lg-page=12`), s6-overlay `arm`, tempio, pypi index |
| 2 | `…:base-python3.14-alpine3.24` | CPython 3.14 from source |
| 3 | `…:ha-base-2026.07` | ssocr/libcec/picotts/telldus + apk deps |
| 4 | `…:2026.7.0` (+`latest`) | complete, multi-stage slim core build |
| 5 | smoke test | HA version, compiled imports, numpy, isal, go2rtc |
| 6 | push | all tags |

Monitor:

```bash
ssh -i keys/<key>.pem ubuntu@<ip> 'tail -f ~/ha-armv7/logs/build-master.log'
```

Expect ~1–2 hours on a 16-vCPU Graviton2 (numpy, grpcio, cryptography, av,
rpds-py, jiter, etc. compile from source).

## 3. Teardown

```bash
bash scripts/teardown.sh            # terminate instance, delete key pair + SG
bash scripts/teardown.sh --sync-logs  # copy logs back first
```

Always confirm the instance is gone (the script verifies no tagged instances
remain).

## Building on your own host (no AWS)

Skip provisioning and run the per-step `docker buildx build` commands from
`scripts/build.sh` directly on any armv7-capable host. The Dockerfiles in
`patches/` are the actual build inputs; `build.sh` just clones the upstream
repos, applies the patches over their `Dockerfile`s, and invokes buildx with the
right `--build-arg BUILD_FROM=…` chaining.

## Focused build (smaller image, only your integrations)

The default image bakes in **all** 1126 integration requirements. If you only
run a handful of integrations, you can build a much smaller image (~1.8 GB) that
installs only what you use.

1. List your integrations in `scripts/integrations.txt` (gitignored). Get them
   from your running instance:
   ```bash
   # config-entry domains
   docker exec HA python3 -c "import json;print(' '.join(sorted({e['domain'] for e in json.load(open('/config/.storage/core.config_entries'))['data']['entries']})))"
   # YAML-configured domains
   docker exec HA python3 -c "import yaml;L=type('L',(yaml.SafeLoader,),{});L.add_multi_constructor('',lambda l,t,n:None);print(' '.join(sorted((yaml.load(open('/config/configuration.yaml'),L) or {}).keys())))"
   ```
   See `examples/integrations.txt.example` for the format.
2. `scripts/gen-requirements.py` walks each domain's `manifest.json`
   (`dependencies` + `after_dependencies`) in the HA core source, collects the
   `requirements`, constrains them with `package_constraints.txt`, and writes
   `requirements_user.txt`.
3. Build with `patches/core.Dockerfile` (a multi-stage build with a wheelhouse:
   compiles user requirements in a builder, installs `--no-build` in the final
   stage). Same fixes apply — `_PYTHON_HOST_PLATFORM=linux-armv7l` etc.

The trade-off: smaller image, but any integration you add later must have its
dependency installed at runtime (or you rebuild).

## Notes / gotchas baked into the scripts

- `build.sh` runs `git reset --hard` after cloning `core` (shallow clones
  sometimes check out incompletely — see FINDINGS #13).
- Everything runs `--platform linux/arm/v7` explicitly.
- Architecture is verified via `/etc/apk/arch`, never `uname -m` (FINDINGS #2).
