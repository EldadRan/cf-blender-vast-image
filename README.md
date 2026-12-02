# cf-blender image

A generic GPU base image for services that run **Blender headless** on rented GPU hosts (built for
[Vast.ai](https://vast.ai), and runs on any Docker host with the NVIDIA container toolkit).
The image holds Blender, a Python 3.11 venv with common libraries, ffmpeg and a small start-up
layer. **No service code is baked in**: each service's code is fetched and installed when the
container starts, from a git ref or a checksummed archive.

| | |
|---|---|
| Blender | 5.2.5 LTS, official linux-x64 tarball, sha256 checked at build (`/opt/blender`, `blender` on PATH) |
| GPU | Cycles on OptiX (CUDA as fallback) and EEVEE through the host driver (`NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics`: OptiX and EEVEE's EGL need `graphics`). `/opt/blender-setup/gpu.py` selects and enables the GPUs |
| Python | `/venv/main` (3.11, from the base): numpy, pillow, requests, boto3, pyyaml (`requirements-base.txt`). Blender carries its own Python 3.13 |
| Video | Blender's bundled ffmpeg (H.264 previews) and the base's ffmpeg CLI |
| Identity | ENV `IMAGE_TAG`, `BUILD_COMMIT`, `BUILD_UTC`, `BLENDER_VERSION`, `BLENDER_SHA256` (and OCI labels) |
| Targets | `service` (default): fetch, install, run a service. `render`: run one render job and exit |

## Build

    ./build.sh                 # linux/amd64, both targets, tagged sha-<commit> and local:
                               #   cf-blender-5.2.5-vast-cuda-mini
                               #   cf-blender-5.2.5-vast-cuda-mini-render
    ./build.sh --sizes         # also print the size of each layer
    ./build.sh --base IMAGE    # another base image (add --build-arg VENV_PYTHON=... if its venv differs)
    ./tests/run.sh             # container tests, no GPU needed (30 checks)

build.sh never pushes. Publishing is `publish.sh`'s job, run by CI (below).

To move to another Blender patch release, change `BLENDER_VERSION` and `BLENDER_SHA256` in the
`Dockerfile` (both stages; the sha256 is in
`https://download.blender.org/release/Blender5.2/blender-<version>.sha256`).

### Base image

`vastai/base-image:cuda-12.9-mini-py311-2026-11-20` (2.46 GB compressed): Vast's plain CUDA "mini"
image, Ubuntu 24.04, CUDA 12.9 user space (recent enough for Blackwell / RTX 5090), `/venv/main` on
Python 3.11. Its boot runs `PROVISIONING_SCRIPT`, sets `CONTAINER_ID` / `CONTAINER_API_KEY`, and is often
already cached on Vast hosts. No PyTorch: Blender doesn't need it.

**Pinned by date, never `-auto`**: Vast rebuilds these every few weeks and a rebuild shares no
layers with the previous one, so a moving tag would re-download the base everywhere. Moving to a
newer date is a deliberate change with its own build.

Packages: the apt step installs only what the base lacks from `APT_PACKAGES`. On the pinned base that
is just `libsm6` (Blender does not start without `libSM.so.6`). Add a library only when a missing-`.so`
error names it. (`libXt`/`libOpenGL` are missing too, but only MaterialX's GLSL renderer links them.)

Other Ubuntu 24.04 bases work (`/venv/main` is created when missing; without Vast's boot the entrypoint
runs standalone).

## CPU image (no GPU, e.g. Railway)

`Dockerfile.cpu` builds `cf-blender-5.2.5-cpu` with the same Blender 5.2.5, the same `/venv/main` (Python
3.11) and libraries, and the same cfb scripts as the CUDA image, on `python:3.11.18-slim-trixie`. It has no
CUDA, no Vast base, no supervisor and no sshd.

- Rendering: Cycles on the CPU, with OpenImageDenoise (bundled with Blender). EEVEE and Workbench run on
  software OpenGL: Mesa llvmpipe through EGL, with no display.
- Start-up: hosts such as Railway only take a start command, so the image sets `CFB_PREPARE_COMMANDS=1`.
  With `CODE_REPO`/`CODE_REF` (and `CODE_TOKEN`) or `CODE_URL`/`CODE_SHA256` set, the start command runs
  *after* the fetch and install. It runs in the project directory with the venv active and without the token.
  A failed fetch exits non-zero and the command does not run. Without a start command, `SERVICE_CMD` runs as
  in the CUDA image (restarts and status file included).
- Self-test: `cfb-selftest` (CPU mode by default here) prints the CPU model, the logical, affinity and Blender
  thread counts, the cgroup CPU and memory limits, AVX2/AVX-512, and timings for Cycles CPU, Cycles + OIDN,
  Workbench, EEVEE (software GL renderer named) and a short EEVEE H.264 preview video.
- Tests: `tests/run-cpu.sh`. Among other things it checks that the Blender version and sha and the venv's Python
  and library versions equal the CUDA image's.

## CI layout and where tests run

One workflow per image, all calling `_image.yml`. A change rebuilds and republishes only the images whose inputs it
touches, and one image failing never blocks another.

| Workflow | Image | Its own inputs | Test (in CI) |
|---|---|---|---|
| `image-cuda.yml` | `cf-blender-5.2.5-vast-cuda-mini` | `Dockerfile`, `tests/run.sh` | `tests/run.sh` |
| `image-cuda-render.yml` | `cf-blender-5.2.5-vast-cuda-mini-render` | `Dockerfile`, `tests/run-render.sh` | `tests/run-render.sh` |
| `image-cpu.yml` | `cf-blender-5.2.5-cpu` | `Dockerfile.cpu`, `tests/run-cpu.sh` | `tests/run-cpu.sh` (+ self-test in the summary) |

Shared inputs, which trigger every image that uses them: `rootfs/**` (the CPU image ignores
`rootfs/etc/supervisor/**`), `requirements-base.txt`, `requirements-base.lock`, `build.sh`, `publish.sh`, `.dockerignore`, `_image.yml`.
`Dockerfile` is shared by the two CUDA images. A workflow's own file triggers only that image. Docs (README) trigger nothing.

Tests run once each:
- **Locally only** (no image needed), before a push: `tests/static.sh` (syntax, YAML, Dockerfile and lock agreement,
  workflow paths, privacy grep) and `CFB_NO_BUILD=1 tests/publish-local.sh` (publish logic against local registries).
- **In CI only** (they need the built amd64 image, which is not built on a Mac): `tests/run.sh`, `tests/run-render.sh`, `tests/run-cpu.sh`.

## Publishing (CI)

the per-image workflows (`.github/workflows/image-*.yml`, sharing `_image.yml`) builds, runs the tests, and then publishes **the tested build** (on a
push to `main` or a manual run with `publish=true`):

    ghcr.io/<GHCR_NAMESPACE>/cf-blender-5.2.5-vast-cuda-mini[-render]       always
    docker.io/<DOCKERHUB_NAMESPACE>/cf-blender-5.2.5-vast-cuda-mini[-render] only when configured
    tags on each: sha-<commit> and blender-5.2.5-<YYYYMMDD> (date of the build)

`publish.sh` pushes to GHCR and reads the digest. If Docker Hub is configured, it then runs
`skopeo copy --all --preserve-digests` to copy that digest there. It re-reads every tag on every registry
used and fails unless all show the same digest. **Tags are stable: a commit is built and published once.** Each run first checks whether
`sha-<commit>` is already on GHCR (`publish.sh --check-published`):

| State | What the run does |
|---|---|
| not published | build, test, push (`publish.sh`) |
| published | skip build and tests; copy the existing digest, e.g. to Docker Hub (`--from-existing`); no tag moves |
| manual run with `rebuild=true` | build, test, push, and move `sha-<commit>` to the new digest (`--rebuild`) |
| only some images published | fail; re-run with `rebuild=true` |

The dated tag `blender-<version>-<YYYYMMDD>` follows the newest build of its day; a copy only creates it, never moves it.
The digests go to the job summary and a `digests`
artifact (`digests.json`; `"dockerhub": null` when skipped). Pull by digest downstream.

| Registry | Kind | Name | |
|---|---|---|---|
| GHCR | variable | `GHCR_NAMESPACE` | optional; default the repository owner |
| GHCR | variable | `GHCR_USER` | optional; default the workflow's actor |
| GHCR | secret | `GHCR_TOKEN` | optional; default the built-in `GITHUB_TOKEN` (job has `packages: write`) |
| Docker Hub | variable | `DOCKERHUB_NAMESPACE` | all three needed; any missing = "Docker Hub skipped" (not a failure) |
| Docker Hub | secret | `DOCKERHUB_USER`, `DOCKERHUB_TOKEN` | Docker Hub access token (read/write) |

No credentials live in the repository. The image carries an `org.opencontainers.image.source` label
(set by CI through `IMAGE_SOURCE`) that links the GHCR package to the repository. New GHCR packages
start private: make them public once after the first publish. `tests/publish-local.sh` runs
`publish.sh` against two local registries, in both modes, to check the digest handling.

### Comparing registries: cfb-pull-time

    cfb-pull-time ghcr.io/<ns>/cf-blender-5.2.5-vast-cuda-mini@sha256:...
    cfb-pull-time docker.io/<ns>/cf-blender-5.2.5-vast-cuda-mini@sha256:...
    cfb-pull-time --registry ghcr --namespace <ns> --digest sha256:...   # same, by parts
    cfb-pull-time --docker <ref>                                          # a real, cold docker pull

It is in the image (`/opt/cfb/bin`) and in the repo (`rootfs/opt/cfb/bin/cfb-pull-time`, Python 3 stdlib
only), so it runs on a rented instance, which has no Docker daemon. It downloads every layer
through the registry API (3 at a time, like dockerd), checks each layer's sha256, discards it, and
prints per-layer and total time and MB/s plus a `CFB_PULL {...}` JSON line. It measures download only, not
unpacking. Private images: `REGISTRY_USER` / `REGISTRY_TOKEN` (never printed).

## Running a service

    docker run --gpus all \
      -e CODE_REPO=https://github.com/OWNER/REPO.git -e CODE_REF=v1.2.3 -e CODE_TOKEN=... \
      -e SERVICE_CMD="python -m myservice --port 8000" -e SERVICE_PORT=8000 \
      -p 8000:8000 cf-blender-5.2.5-vast-cuda-mini:local

| Variable | Meaning |
|---|---|
| `CODE_REPO` + `CODE_REF` | https git URL (no credentials in it) and a tag, branch or full commit sha. Fetched with `git fetch --depth 1`; a 40-hex ref must match the checked-out commit |
| `CODE_TOKEN` | optional short-lived read-only token (e.g. a GitHub App installation token). Git: given through `GIT_ASKPASS` as user `CODE_TOKEN_USER` (default `x-access-token`). URL: sent as `Authorization: Bearer` (`CODE_TOKEN_SCHEME` changes the scheme) |
| `CODE_URL` + `CODE_SHA256` | instead of git: an https `.whl`, `.tar.gz`/`.tgz`/`.tar.xz`/`.tar` or `.zip`; the sha256 must match |
| `CODE_SUBDIR`, `CODE_EXTRAS` | project directory inside the repo/archive; pip extras such as `[server]` |
| `SERVICE_CMD` | shell command run in the project directory with the venv active |
| `SERVICE_PORT` | the port the service listens on (reported in the status file; `/health` is the service's job) |
| `CFB_STATUS_PORT` | optional: serve `/status.json` on this port during start-up |
| `CFB_MINIMAL_SERVICES=1` | Vast boot without its UI/sync services (caddy, instance_portal, jupyter, syncthing, tensorboard, tunnel_manager, pyworker): their supervisor conf files are set aside before supervisord starts, and the boot gets `--no-force-jupyter --no-update-portal`. Kept: SSH, cron, cfb-service, `PROVISIONING_SCRIPT`, `CONTAINER_ID`/`CONTAINER_API_KEY`. Default off; turning it off again restores them. Measured in emulation with a portal configured: 39 → 11 processes, ~900 → ~60 MB anonymous memory |
| `CFB_STANDALONE=1` | skip Vast's boot (no SSH/portal), run the service as the main process |

**Deliberate deviation from "leave the base's boot as is":** the image's ENTRYPOINT is
`cfb-entry`, not Vast's `/opt/instance-tools/bin/entrypoint.sh`. `cfb-entry` fetches and installs the code
first and then execs Vast's entrypoint unchanged, so `PROVISIONING_SCRIPT`, `CONTAINER_ID` /
`CONTAINER_API_KEY`, SSH and the portal all still happen. The fetch has to come first because Vast's boot
copies the whole environment (`CODE_TOKEN` included) into `/etc/environment` on disk; `cfb-entry` removes the
token before that. With no `CODE_*` and no `SERVICE_CMD` set, it is a pass-through.

Start-up order (`/opt/cfb/bin/cfb-entry`):

1. `cfb-prepare`: fetch the code (git or download plus sha256 check) into `/opt/service` and
   install it into `/venv/main` (`pip install -e` for a project, the wheel for a `.whl`,
   `-r requirements.txt` otherwise). Uses `uv` when the base has it.
2. Unset `CODE_TOKEN`, then start Vast's boot unchanged (SSH, portal, `PROVISIONING_SCRIPT`,
   supervisor). Supervisor runs `cfb-run`, which starts `SERVICE_CMD`. Without Vast's boot,
   `cfb-run` is exec'd directly. With no `CODE_*` and no `SERVICE_CMD` set, the entrypoint just
   runs Vast's boot.
3. A non-zero exit of the service is restarted up to `CFB_MAX_RESTARTS` times (default 3,
   `CFB_RESTART_DELAY` seconds apart, default 5), each one counted in the status file; after the
   last one the state stays `failed`. A zero exit ends as `exited`.

Any failure stops with a `[cfb] FAILED: ...` line and `"state":"failed"`. After a failed
prepare a Vast instance still boots, so it can be reached over SSH to look into it, but the
service does not start (`cfb-run` exits 1). After a give-up or a clean exit,
`supervisorctl start cfb-service` starts the service afresh.

### Status file

`/var/lib/cfb/status.json`, rewritten atomically at each step:

    {"state":"running","message":"service started","time":"2026-11-29T12:00:00Z",
     "code_source":"https://github.com/OWNER/REPO.git","code_ref":"v1.2.3","code_commit":"<sha>",
     "service_port":"8000","service_pid":"123","restarts":0,"exit_code":"","blender_version":"5.2.5"}

`state`: `starting` → `fetching` → `installing` → `installed` → `running`
(→ `restarting` → `running` …), and then `exited` (code 0) or `failed`.

### The token

- `cfb-entry` takes it out of the environment at once and re-execs itself, handing it over on a
  pipe, so it is not left in `/proc/1/environ` either. `cfb-prepare` gets it the same way.
- Only the `git fetch` (through `GIT_ASKPASS`) and curl (through a config read on stdin) receive it,
  both before any fetched code runs. It never goes into a URL, a command line, `.git/config`, a file or a log
  line. Git is limited to https and does not follow redirects (the token only goes to `CODE_REPO`'s
  host), credential helpers are off, `GIT_TRACE*` is unset.
- The install step (pip/uv runs the project's build hooks), Vast's boot (which copies the whole
  environment into `/etc/environment`) and the service never see it: not in their environment and not in
  any process's `/proc/*/environ` (tested).
- URLs are shown without `user:pass@` and without their query string (presigned URLs carry secrets there).
- Outside the container's reach: the container's configuration (`docker inspect`, the Vast instance's
  env settings) still holds the token, so keep it short-lived and read-only.
- Use Vast's entrypoint launch mode. Its SSH and Jupyter modes run Vast's own start-up instead of
  this entrypoint, and that copies the environment to disk.

## GPU self-test

    docker run --rm --gpus all cf-blender-5.2.5-vast-cuda-mini:local cfb-selftest
    # on a running Vast instance:  cfb-selftest
    # just select/list the GPUs (exits 1 without one):  blender -b --python /opt/blender-setup/gpu.py

1. **Cycles** on every GPU backend that has a device, OptiX and then CUDA: a 256×256, 32-sample scene
   rendered twice per backend. The first time includes loading the kernels (a long first render
   means kernels compiling); the second is warm.
2. **EEVEE**: the same scene as a still (twice: the first compiles shaders) and a 24-frame H.264
   preview video. It reports the OpenGL renderer; a software renderer (llvmpipe) counts as a failure.

Prints the GPU (nvidia-smi), one JSON result and `PASS` (exit 0) or `FAIL` (exit 1), e.g.

    [cfb-selftest] PASS: Cycles OPTIX on NVIDIA GeForce RTX 4090 warm 0.4 s; Cycles CUDA on ... warm 0.6 s;
                   EEVEE on NVIDIA GeForce RTX 4090/PCIe/SSE2 warm 0.2 s, video 1.9 s, total 14 s

Options: `--device OPTIX|CUDA|CPU` (only that backend), `--require-optix`, `--no-eevee`, `--size N`,
`--samples N`, `--video-frames N`, `--output-dir DIR`, `--allow-cpu` (pass on CPU and software GL, for
machines without a GPU). `CFB_SELFTEST_VERBOSE=1` prints Blender's log. There is no silent CPU fallback:
without a GPU the self-test, `gpu.py` and a render job with `"device": "auto"` all fail.

## Render jobs

    docker run --rm --gpus all -v "$PWD/job:/job" cf-blender-5.2.5-vast-cuda-mini-render:local \
      --blend /job/scene.blend --spec /job/spec.json --output-dir /job/out
    # same with the service image:  ... cf-blender-5.2.5-vast-cuda-mini:local cfb-render --blend ...

`spec.json` (all fields optional; full list at the top of `rootfs/opt/cfb/lib/render_job.py`):

    {"engine": "CYCLES", "device": "auto", "resolution": [1920, 1080], "samples": 128,
     "frame_start": 1, "frame_end": 48, "camera": "Camera",
     "output": {"path": "frames/f_####", "format": "PNG"}}

Writes the frames and `render_result.json` (files, device, seconds per frame). `output.path` must stay
inside `--output-dir`. Video (e.g. an EEVEE preview): `"engine": "BLENDER_EEVEE", "output": {"format": "FFMPEG", "path": "clip", "ffmpeg": {"codec": "H264", "fps": 24}}`.
`"device": "auto"` needs a GPU; `"CPU"` renders on the CPU on purpose.

## Layout

    Dockerfile                    stages: blender (download + verify), service, render
    build.sh                      local build, layer sizes (never pushes)
    publish.sh                    CI publishing: same digest to GHCR and Docker Hub
    requirements-base.txt         generic Python libraries
    rootfs/opt/cfb/bin/           cfb-entry, cfb-prepare, cfb-run, cfb-git-askpass, cfb-selftest, cfb-render, cfb-pull-time
    rootfs/opt/cfb/lib/           cfb-lib.sh (status file), cfb_gpu.py, selftest.py, render_job.py
    rootfs/opt/blender-setup/     gpu.py (OptiX, else CUDA; all GPUs on; fails loudly without one)
    rootfs/etc/supervisor/conf.d/ cfb-service.conf (used by Vast's supervisor)
    tests/run.sh                  container tests (no GPU needed)
    tests/publish-local.sh        publish.sh against two local registries
    .github/workflows/            image-cuda.yml, image-cuda-render.yml, image-cpu.yml (+ _image.yml): one per image
    LICENSE                       MIT
