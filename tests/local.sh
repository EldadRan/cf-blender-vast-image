#!/usr/bin/env bash
# tests/local.sh: run every test this machine can run, BEFORE a push, and record the image tests
# that passed in tests/local-passed. CI (_image.yml) skips a test recorded for the same inputs
# fingerprint (tests/inputs.sh), so nothing runs twice and CI only runs what cannot run here.
#
#   1. tests/static.sh                      always (no image needed)
#   2. tests/publish-local.sh               always (local registries, no image build)
#   3. service: tests/run.sh                on a stand-in image: an existing CUDA image (local or
#                                           published) whose build inputs (tests/inputs.sh
#                                           build_inputs) equal HEAD's, plus HEAD's rootfs copied on
#                                           top (a COPY-only build: nothing runs under emulation)
#   4. render: tests/run-render.sh          on the real render image (Dockerfile.render is FROM a
#                                           pinned digest + ENV only: no emulated build step)
#   5. cpu: the CPU self-test code, run in a CUDA stand-in (informational only: the CPU image itself
#      is built in CI, so tests/run-cpu.sh always runs there)
#
# Docker: tests/docker-guard.sh must pass (Docker's disk on Base_Storage, enough free space);
# everything runs one container at a time; stand-in images are removed at the end.
# Commit your changes first (fingerprints are of committed content), run this, then commit
# tests/local-passed and push.
set -uo pipefail
cd "$(dirname "$0")/.."
source tests/inputs.sh
source tests/docker-guard.sh
docker_guard || exit 2
# remove what this run creates (stand-in images, the local render build), whatever happens
cleanup() {
    docker image rm -f cfb-local-standin-service:test cfb-local-standin-cpucode:test >/dev/null 2>&1 || true
    docker image prune -f >/dev/null 2>&1 || true
}
trap cleanup EXIT
BV=$(sed -n 's/^ARG BLENDER_VERSION=//p' Dockerfile | head -1)
NAME="cf-blender-${BV}-vast-cuda-mini"
GHCR_NS=${GHCR_NAMESPACE:-eldadran}
head=$(git rev-parse --short=12 HEAD)
logdir=$(mktemp -d)
summary=() passed_keys=()
note() { summary+=("$*"); echo "== $*"; }

dirty=$(git status --porcelain --untracked-files=no -- $(inputs service) $(inputs render) $(inputs cpu) tests publish.sh .github)
if [[ -n "$dirty" ]]; then echo "tests/local.sh: commit first (fingerprints are of committed content):"; echo "$dirty"; exit 2; fi

# 1-2: no image needed
if ./tests/static.sh >"$logdir/static.log" 2>&1; then note "static: PASS ($(tail -1 "$logdir/static.log"))"
else note "static: FAIL"; grep FAIL "$logdir/static.log"; exit 1; fi

# stand-in base for the CUDA base image: newest candidate whose build inputs equal HEAD's
standin_base() {
    local c rev
    for c in "$NAME:local" $(git log --format=%h --abbrev=12 -n 20 origin/main 2>/dev/null | sed "s|^|ghcr.io/$GHCR_NS/$NAME:sha-|"); do
        if [[ "$c" == ghcr.io/* ]]; then
            docker buildx imagetools inspect "$c" >/dev/null 2>&1 || continue
            rev=${c##*:sha-}
        else
            docker image inspect "$c" >/dev/null 2>&1 || continue
            rev=$(docker image inspect "$c" --format '{{index .Config.Labels "org.opencontainers.image.revision"}}')
        fi
        [[ "$rev" =~ ^[0-9a-f]{7,40}$ ]] || continue                     # unknown or -dirty: no
        git cat-file -e "$rev^{commit}" 2>/dev/null || continue
        git diff --quiet "$rev" HEAD -- $(build_inputs service) || continue
        echo "$c"; return 0
    done
    return 1
}
overlay() {  # overlay BASE TAG DIR...: BASE + HEAD's script dirs copied on top
    local base=$1 tag=$2; shift 2
    { echo "FROM $base"; for d in "$@"; do echo "COPY $d/ /"; done; } \
        | docker build -q --platform linux/amd64 -t "$tag" -f - . >/dev/null
}

# 3: service
if base=$(standin_base); then
    [[ "$base" == ghcr.io/* ]] && docker pull -q --platform linux/amd64 "$base" >/dev/null
    overlay "$base" cfb-local-standin-service:test rootfs rootfs-cuda
    if ./tests/run.sh cfb-local-standin-service:test >"$logdir/service.log" 2>&1; then
        note "service: tests/run.sh PASS on $base + HEAD scripts ($(tail -1 "$logdir/service.log"))"; passed_keys+=(service)
    else note "service: tests/run.sh FAIL"; grep FAIL "$logdir/service.log"; fi
else
    note "service: no CUDA image with HEAD's build inputs here (Dockerfile/lock/requirements changed): tests/run.sh runs in CI"
fi

# 4: render (the real image: FROM a pinned digest + ENV)
if ./build.sh --target render >"$logdir/render-build.log" 2>&1 \
   && ./tests/run-render.sh "$NAME-render:local" >"$logdir/render.log" 2>&1; then
    note "render: tests/run-render.sh PASS on the real image ($(tail -1 "$logdir/render.log"))"; passed_keys+=(render)
else note "render: FAIL"; tail -5 "$logdir/render-build.log"; grep FAIL "$logdir/render.log" 2>/dev/null; fi

# publish logic (needs the :local service and render images to retag)
if ! docker image inspect "$NAME:local" >/dev/null 2>&1; then
    note "publish: skipped (no local CUDA image to retag; none is built on this machine)"
elif CFB_NO_BUILD=1 ./tests/publish-local.sh >"$logdir/publish.log" 2>&1; then
    note "publish: PASS ($(tail -1 "$logdir/publish.log"))"
else note "publish: FAIL"; grep -E 'FAIL|publish.sh' "$logdir/publish.log" 2>/dev/null | head; fi

# 5: CPU self-test code in a CUDA stand-in (any local CUDA image will do for the Python code)
cuda_any=$(docker image inspect "$NAME:local" >/dev/null 2>&1 && echo "$NAME:local")
if [[ -n "$cuda_any" ]]; then
    overlay "$cuda_any" cfb-local-standin-cpucode:test rootfs rootfs-cpu
    if docker run --rm --platform linux/amd64 -e CFB_VARIANT=cpu cfb-local-standin-cpucode:test \
         cfb-selftest --size 64 --samples 4 --video-frames 4 >"$logdir/cpucode.log" 2>&1; then
        note "cpu: self-test code PASS in a CUDA stand-in ($(grep -o 'PASS (CPU).*' "$logdir/cpucode.log" | cut -c1-120)); tests/run-cpu.sh still runs in CI (needs the CPU image)"
    else note "cpu: self-test code FAIL in a CUDA stand-in"; tail -15 "$logdir/cpucode.log"; fi
else note "cpu: no local CUDA image to check the self-test code; tests/run-cpu.sh runs in CI"; fi

# record what passed, for CI
touch tests/local-passed
for k in "${passed_keys[@]+"${passed_keys[@]}"}"; do
    grep -v "^$k " tests/local-passed >"$logdir/lp" || true
    echo "$k $(fingerprint "$k") $(test_script "$k") $head $(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$logdir/lp"
    sort "$logdir/lp" >tests/local-passed
done
echo; printf '%s\n' "${summary[@]}"
echo; echo "recorded in tests/local-passed: ${passed_keys[*]:-nothing}; commit it, then push."
echo "logs: $logdir"
grep -q FAIL <<<"${summary[*]}" && exit 1 || exit 0
