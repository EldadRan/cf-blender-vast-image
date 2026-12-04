# cf-blender render image

A public, generic GPU image that renders **Blender** scenes headless on rented GPUs
([Vast.ai](https://vast.ai) through VMW, CF's Vast middleware; it also runs on any Docker host with the
NVIDIA container toolkit). It holds Blender, `cfb-render` (a .blend plus a JSON spec) and a
RunPod-style `handler(job)` for VMW's instance agent. **No service code and no secrets**: a job brings
a packed .blend, an optional camera walk, a spec and a write-only storage credential.

| | |
|---|---|
| Image | `cf-blender-5.2.5-render` (GHCR and Docker Hub, same digest); 3.03 GB compressed, 10.5 GB unpacked |
| Blender | 5.2.5 LTS, official linux-x64 tarball, sha256 checked at build (`/opt/blender`, `blender` on PATH) |
| GPU | Cycles on OptiX (CUDA as fallback) and EEVEE through the host driver (`NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics`: OptiX and EEVEE's EGL need `graphics`). `/opt/blender-setup/gpu.py` selects and enables the GPUs |
| Python | `/venv/main` (3.11, from the base): the handler and its libraries: requests, boto3, zstandard, numpy, pillow, pyyaml (`requirements-base.txt`, exact versions in `requirements-base.lock`). Blender carries its own Python 3.13 |
| Video | Blender's bundled ffmpeg (H.264) and the base's ffmpeg CLI |
| Identity | ENV `IMAGE_TAG`, `BUILD_COMMIT`, `BUILD_UTC`, `BLENDER_VERSION`, `BLENDER_SHA256` (and OCI labels) |

Retired (2026-12-03): the CPU image (`cf-blender-5.2.5-cpu`), the code fetch at start (`CODE_*`,
`SERVICE_CMD`) and the separate base and render images (`cf-blender-5.2.5-vast-cuda-mini`,
`-vast-cuda-mini-render`). Their published tags stay as they are; nothing here builds or moves them.
Services that need Blender on a CPU host build their own image.

## Build and test

    ./build.sh                 # linux/amd64: cf-blender-5.2.5-render:sha-<commit> and :local
    ./build.sh --sizes         # also print the size of each layer
    ./build.sh --base IMAGE    # another base image (add --build-arg VENV_PYTHON=... if its venv differs)
    ./tests/run.sh             # container tests, no GPU needed (41 checks)
    ./tests/local.sh           # everything this machine can run, recorded for CI (below)

build.sh never pushes. Publishing is `publish.sh`'s job, run by CI.

To move to another Blender patch release, change `BLENDER_VERSION` and `BLENDER_SHA256` in the
`Dockerfile` (both stages; the sha256 is in
`https://download.blender.org/release/Blender5.2/blender-<version>.sha256`). Whatever writes the .blend
must pin the same Blender major.minor: render jobs refuse a .blend saved by another one.

### Base image

`vastai/base-image:cuda-12.9-mini-py311-2026-11-20` (2.46 GB compressed): Vast's plain CUDA "mini"
image, Ubuntu 24.04, CUDA 12.9 user space (recent enough for Blackwell / RTX 5090), `/venv/main` on
Python 3.11. Its boot runs `PROVISIONING_SCRIPT` (how VMW delivers its agent) and sets `CONTAINER_ID` /
`CONTAINER_API_KEY` (the agent's self-destroy). It is often already cached on Vast hosts. No PyTorch.

**Pinned by date, never `-auto`**: Vast rebuilds these every few weeks and a rebuild shares no
layers with the previous one, so a moving tag would re-download the base everywhere.

Packages: the apt step installs only what the base lacks from `APT_PACKAGES` (on the pinned base just
`libsm6`: Blender does not start without `libSM.so.6`). Add a library only when a missing-`.so` error names it.

## On Vast, through VMW

`docker run IMAGE` with no command runs Vast's boot (SSH, supervisor, `PROVISIONING_SCRIPT`). VMW sets
`PROVISIONING_SCRIPT` to a script that downloads its agent and runs it with `python3`; the agent fetches
the job with a one-time token and calls `handler:handler` in-process.

Vast's boot runs `PROVISIONING_SCRIPT` inside its own provisioner venv
(`/opt/instance-tools/provisioner/venv`, Python 3.11, first on PATH), not `/venv/main`. The image puts
`/opt/cfb/handler` on the path of both, and the handler adds `/venv/main`'s site-packages when it runs
under the provisioner's Python (tested: the boot's `python3` imports the handler and its libraries).

`CFB_MINIMAL_SERVICES=1`: boot without Vast's UI/sync services (caddy, instance_portal, jupyter,
syncthing, tensorboard, tunnel_manager, pyworker): their supervisor conf files are set aside before
supervisord starts and the boot gets `--no-force-jupyter --no-update-portal`. Kept: SSH, cron,
`PROVISIONING_SCRIPT`, `CONTAINER_ID`/`CONTAINER_API_KEY`. Measured in emulation with a portal configured:
39 → 11 processes, ~900 → ~60 MB anonymous memory.

The ENTRYPOINT is `cfb-entry`: no command → Vast's entrypoint, unchanged; `--blend ...` → `cfb-render`;
any other command runs as given.

### The handler

`/opt/cfb/handler/handler.py`, `handler(job)` with `job = {"id": <request id>, "input": {...}}`:

| input | |
|---|---|
| `blend` | signed GET (https) of the packed .blend (zstd or gzip compression is fine) |
| `walk` | optional: signed GET of a walk JSON (below) |
| `spec` | the render spec (an object, or a signed GET of one); see "Render jobs" |
| `output` | `{"endpoint", "bucket", "prefix", "access_key_id", "secret_access_key", "session_token"}`, all required: CF's write-only credential scoped to the prefix (PutObject and the four multipart actions). The region is always `auto` (a `region` field is accepted and ignored). The expiry is not sent (CF: max(600 s, its estimate + 300 s) from submit) |
| `attempt` | optional; `job["attempt"]` (top level of the job, set by Pilot: 1, 2, ...) wins. Report only |

Steps: download the .blend (and walk, spec) → read the Blender version from the .blend header and
**refuse a .blend saved by another major.minor** than the image's (checked again by Blender after
loading) → `cfb-render`, **uploading each frame as soon as it is written** (the credential's expiry is not
known, so nothing waits for the end; videos and `render_result.json` go last; multipart above
`CFB_MULTIPART_THRESHOLD` bytes, default 64 MiB, parts of `CFB_MULTIPART_PART`, default 64 MiB) → return:

    {"status": "ok", "attempt": 2, "prefix": "<prefix>",
     "files": [{"name": "frames/f_0001.png", "key": "<prefix>frames/f_0001.png", "bytes": 123, "sha256": "...",
                "multipart": false, "content_type": "image/png"}, ...],
     "blend": {"bytes": ..., "sha256": "...", "blender": "5.2"},
     "render": {... render_result.json: engine, backend, devices, frames with seconds ...},
     "timings": {"download_s": ..., "render_s": ..., "upload_after_render_s": ..., "total_s": ...},
     "phase_seconds": {... the same ...}, "execution_ms": ..., "image": "<IMAGE_TAG>", "blender": "5.2.5"}

**Keys are deterministic**: `<prefix><output path>` (`spec.output.path` with the frame number), so the same
request run twice writes the same keys; CF's recovery relies on that. The attempt number appears only in
the report.

`"status": "refused"` (with `error`) means the input is wrong and another host would refuse it too: a
missing or malformed field, a link that answers 4xx, a .blend of another Blender version, a bad spec or walk
(`cfb-render` exit 3). `"status": "error"` is everything else (no GPU, network, upload), worth another attempt;
an expired credential says `credential expired` and stops the render at once.
Progress goes to `runpod.serverless.progress_update` (VMW's agent replaces it). Every update has `phase`
(`download` | `render` | `encode` | `upload` | `done`), a one-line `message` and numbers, at most one every 10 s plus
one at every phase change and every finished frame, with no links, keys or paths:

    {"phase": "render", "message": "Rendering frame 7 of 24 (27%), 38 s per frame, about 11 min left",
     "frame": 7, "frames_done": 6, "frames_total": 24, "percent": 27, "sample": 128, "samples": 256,
     "s_per_frame": 38.0, "eta_s": 665, "elapsed_s": 260, "files_stored": 6}

`elapsed_s` counts from the start of the job, in every phase.

`download`: `bytes_done`, `bytes_total`, `percent`. `upload` (after the render; frames are stored while it
runs, counted in `files_stored`): `files_done`, `files_total`, `bytes_done`. The current sample comes from
Blender's render stats, relayed by `render_job.py` as `[cfb-render] sample <frame> <n>/<m>`.

**Reuse**: one process may run many jobs, one at a time (Pilot gives a machine the next job of the same image).
Each call starts with `reset()` (well under a second): it kills a process group an interrupted earlier job left running and
removes stale `cfb-job-*`/`cfb-encode-*` work dirs. Each job has its own work dir, Blender process (in its own process
group, killed with anything it started when the job ends), storage client, progress and secrets; every result
(Pilot's handler contract v1) carries `status`, `output` (the render result), `files` (also on a failure: what was
already stored), `job_index`, `reset_ms` and `reuse`: `{"ok": false, "reason": ...}` when this machine should not get
another job (a render process that could not be killed, Blender killed by a signal, a GPU error, an internal error). Kept between jobs: only the GPU driver's kernel and shader caches on disk (OptiX, CUDA, EEVEE's GL), which
should make a reused machine's first render start faster (not measured yet).

**Secrets**: the input holds signed links and a credential. The handler reads the fields by name, never
logs, prints or saves the input, scrubs every secret value (and any URL's query string) from its error
texts, and starts Blender without any `*TOKEN*`/`*KEY*`/`*SECRET*` variable from its environment.
`tests/run.sh` checks that a fake signature and credential appear nowhere in the output or on the
container's disk.

## Render jobs

    docker run --rm --gpus all -v "$PWD/job:/job" cf-blender-5.2.5-render:local \
      --blend /job/scene.blend --spec /job/spec.json --output-dir /job/out

`spec.json` (all fields optional; full list at the top of `rootfs/opt/cfb/lib/render_job.py`):

    {"engine": "CYCLES", "device": "auto", "resolution": [1920, 1080], "samples": 128,
     "frame_start": 1, "frame_end": 48, "camera": "Camera", "walk": "walk.json",
     "blender_version": "5.2", "output": {"path": "frames/f_####", "format": "PNG"}}

Writes the frames and `render_result.json` (files, device, seconds per frame, `persistent_data`).

**Frames and a video from one render**: add `"video": {"path": "walk.mp4", "fps": 24, "codec": "H264", "crf": 18}`
next to an image `output`. After the frames, the image's ffmpeg encodes them (H.264, yuv420p, `+faststart`) as
`<stem>_<first>-<last>.mp4` (e.g. `walk_0001-0289.mp4`), so the segments of a walk rendered in chunks are
named by the spec alone; joining them is the caller's job. `fps` defaults to the walk's (else the scene's), `crf`
to 18. The handler uploads it after the frames and before `render_result.json`, and reports it in `files` with
`video_seconds`, `video_frames` and `video_fps`; progress shows an `encode` phase.

**Persistent data**: `persistent_data` defaults to on for more than one frame (Cycles keeps the scene between
frames: a static scene where only the camera moves). `output.path` must stay
inside `--output-dir`. Video: `"output": {"format": "FFMPEG", "path": "clip", "ffmpeg": {"codec": "H264", "fps": 24}}`.
`"device": "auto"` needs a GPU (no silent CPU fallback); `"CPU"` renders on the CPU on purpose.
Exit codes: 0 done, 1 an output is missing, 2 failure (no GPU, crash), 3 refused (bad spec, walk or .blend version).

### Walk (version 1)

The camera walk is a shared contract: everything that writes, previews or renders a walk reads it the
same way (`rootfs/opt/cfb/lib/cfb_walk.py`).

    {"version": 1, "fps": 24, "sensor_width": 36,
     "keys": [{"t": 0.0, "position": [0, -8, 1.6], "target": [0, 0, 1], "lens": 30},
              {"t": 4.0, "position": [6, -4, 1.6], "target": [0, 0, 1.2], "lens": 35}]}

- Coordinates: Blender world, metres, Z up. `t` in seconds, strictly increasing, at least 2 keys.
- Orientation: `target` (the point looked at, world up +Z, no roll) **or** `rotation` (Euler XYZ in degrees,
  Blender's camera convention: `[90, 0, 0]` looks along +Y); the same one in every key.
- `lens`: focal length in mm on a `sensor_width` mm wide sensor (horizontal fit, default 36).
- Interpolation: between keys i and i+1, `u = (t - t_i) / (t_{i+1} - t_i)`. Position and target follow a
  uniform Catmull-Rom spline through the keys (the end keys repeated as their own neighbours); rotation
  keys use quaternion slerp; lens is linear. Before the first key and after the last the camera holds.
- Frames: frame `f` is at `t = (f - 1) / fps` (`fps` defaults to the scene's). A job renders its chunk's
  `frame_start`..`frame_end` (default: the whole walk, frame 1 to the last key); a range past the walk is refused.
  The camera (`cfb_walk_camera`, clip range from the scene's camera) is baked at every frame it renders.

## GPU self-test

    docker run --rm --gpus all cf-blender-5.2.5-render:local cfb-selftest
    # just select/list the GPUs (exits 1 without one):  blender -b --python /opt/blender-setup/gpu.py

1. **Cycles** on every GPU backend that has a device, OptiX and then CUDA: a 256×256, 32-sample scene
   rendered twice per backend (the first includes loading the kernels; the second is warm).
2. **EEVEE**: the same scene as a still (twice: the first compiles shaders) and a 24-frame H.264
   preview video, with the OpenGL renderer named; a software renderer (llvmpipe) counts as a failure.

Prints the GPU (nvidia-smi), one JSON result and `PASS` (exit 0) or `FAIL` (exit 1). Options:
`--device OPTIX|CUDA|CPU`, `--require-optix`, `--no-eevee`, `--size N`, `--samples N`,
`--video-frames N`, `--output-dir DIR`, `--allow-cpu` (pass on CPU and software GL, for machines without a
GPU). `CFB_SELFTEST_VERBOSE=1` prints Blender's log.

## CI and where tests run

One workflow, `.github/workflows/image.yml`, triggered by the image's inputs (`tests/inputs.sh`: `Dockerfile`,
`rootfs/**`, `requirements-base.*`, `build.sh`, `.dockerignore`, `tests/run.sh`, the workflow itself). Docs trigger nothing.

- **Locally** (`tests/local.sh`, before a push): `tests/static.sh` (syntax, YAML, lock, workflow paths,
  leftovers, privacy grep), the real build, `tests/run.sh` on it, and `tests/publish-local.sh` (publish logic
  against two local registries). A pass of `tests/run.sh` is recorded in `tests/local-passed` with the inputs'
  fingerprint; commit that file with the change.
- **In CI**: the build, and `tests/run.sh` unless `tests/local-passed` already holds the same fingerprint.

## Publishing (CI)

On a push to `main` or a manual run with `publish=true`, the workflow publishes **the tested build**:

    ghcr.io/<GHCR_NAMESPACE>/cf-blender-5.2.5-render          always
    docker.io/<DOCKERHUB_NAMESPACE>/cf-blender-5.2.5-render   only when configured
    tags on each: sha-<commit> and blender-5.2.5-<YYYYMMDD> (date of the build)

`publish.sh` pushes to GHCR, reads the digest, copies that digest to Docker Hub with
`skopeo copy --all --preserve-digests`, re-reads every tag and fails unless all show the same digest.
**Tags are stable: a commit is built and published once.** Each run first checks whether `sha-<commit>` is
already on GHCR (`publish.sh --check-published`):

| State | What the run does |
|---|---|
| not published | build, test, push (`publish.sh`) |
| published | skip build and tests; copy the existing digest, e.g. to Docker Hub (`--from-existing`); no tag moves |
| manual run with `rebuild=true` | build, test, push, and move `sha-<commit>` to the new digest (`--rebuild`) |

The dated tag follows the newest build of its day; a copy only creates it, never moves it. The digest goes to
the job summary and a `digests` artifact (`digests.json`; `"dockerhub": null` when skipped). Pull by digest.

| Registry | Kind | Name | |
|---|---|---|---|
| GHCR | variable | `GHCR_NAMESPACE` | optional; default the repository owner |
| GHCR | variable | `GHCR_USER` | optional; default the workflow's actor |
| GHCR | secret | `GHCR_TOKEN` | optional; default the built-in `GITHUB_TOKEN` (job has `packages: write`) |
| Docker Hub | variable | `DOCKERHUB_NAMESPACE` | all three needed; any missing = "Docker Hub skipped" (not a failure) |
| Docker Hub | secret | `DOCKERHUB_USER`, `DOCKERHUB_TOKEN` | Docker Hub access token (read/write) |

No credentials live in the repository. The `org.opencontainers.image.source` label (set by CI through
`IMAGE_SOURCE`) links the GHCR package to the repository. A new GHCR package starts private: make
`cf-blender-5.2.5-render` public once after its first publish. `publish.sh` runs locally only with
`--owner-approved`.

### Comparing registries: cfb-pull-time

    cfb-pull-time ghcr.io/<ns>/cf-blender-5.2.5-render@sha256:...
    cfb-pull-time docker.io/<ns>/cf-blender-5.2.5-render@sha256:...
    cfb-pull-time --docker <ref>                                     # a real, cold docker pull

In the image (`/opt/cfb/bin`) and the repo (Python 3 stdlib only), so it runs on a rented instance without a
Docker daemon. It downloads every layer through the registry API (3 at a time), checks each sha256, discards
it, and prints per-layer and total time and MB/s plus a `CFB_PULL {...}` JSON line. Private images:
`REGISTRY_USER` / `REGISTRY_TOKEN` (never printed).

## Layout

    Dockerfile                    stages: blender (download + verify), render
    build.sh                      local build, layer sizes (never pushes)
    publish.sh                    CI publishing: same digest to GHCR and Docker Hub
    requirements-base.txt/.lock   the handler's Python libraries, exact versions
    rootfs/opt/cfb/bin/           cfb-entry, cfb-render, cfb-selftest, cfb-pull-time
    rootfs/opt/cfb/lib/           cfb-lib.sh, cfb_gpu.py, cfb_walk.py, render_job.py, selftest.py
    rootfs/opt/cfb/handler/       handler.py (VMW's handler:handler)
    rootfs/opt/blender-setup/     gpu.py (OptiX, else CUDA; all GPUs on; fails loudly without one)
    tests/                        run.sh (image), static.sh, publish-local.sh, local.sh, inputs.sh, docker-guard.sh
    .github/workflows/image.yml   build, test, publish
    LICENSE                       MIT
