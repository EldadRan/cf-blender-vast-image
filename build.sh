#!/usr/bin/env bash
# build.sh: build the cf-blender images locally (linux/amd64). Never pushes (see publish.sh).
#
#   ./build.sh                       # all targets, named by content and base:
#                                    #   cf-blender-<blender>-vast-cuda-mini:sha-<commit>   (+ :local)
#                                    #   cf-blender-<blender>-vast-cuda-mini-render:sha-<commit> (+ :local; Dockerfile.render,
#                                    #     FROM the pinned published base digest: no rebuild of the base)
#                                    #   cf-blender-<blender>-cpu:sha-<commit>   (+ :local; Dockerfile.cpu)
#   ./build.sh --target service      # one target (service | render | cpu)
#   ./build.sh --base IMAGE          # another base image for the CUDA targets (see README "Base image")
#   ./build.sh --name NAME           # another image name
# IMAGE_SOURCE=<repo URL> adds the org.opencontainers.image.source label (links a GHCR package
# to its repository; CI sets it).
# Publishing is publish.sh's job (CI): same digest to GHCR and Docker Hub.
#   ./build.sh --sizes               # also print per-layer sizes
set -euo pipefail
cd "$(dirname "$0")"

BLENDER_VERSION=$(sed -n 's/^ARG BLENDER_VERSION=//p' Dockerfile | head -1)
name="cf-blender-${BLENDER_VERSION}-vast-cuda-mini"
targets=(service render cpu)
commit=$(git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)
[[ -z "$(git status --porcelain --untracked-files=no 2>/dev/null)" ]] || commit="$commit-dirty"
base_args=()
sizes=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --target) targets=("$2"); shift 2 ;;
        --base) base_args=(--build-arg "BASE_IMAGE=$2"); shift 2 ;;
        --name) name=$2; shift 2 ;;
        --sizes) sizes=1; shift ;;
        -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

tag="sha-$commit"
build_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
for t in "${targets[@]}"; do
    file=Dockerfile; extra=(${base_args[@]+"${base_args[@]}"})
    case "$t" in
        render) repo="$name-render"; file=Dockerfile.render; extra=() ;;
        cpu)    repo="cf-blender-${BLENDER_VERSION}-cpu"; file=Dockerfile.cpu; extra=() ;;
        *)      repo="$name" ;;
    esac
    echo "==> building $repo:$tag (target $t, $file)"
    docker buildx build --platform linux/amd64 -f "$file" --target "$t" ${extra[@]+"${extra[@]}"} \
        --build-arg "IMAGE_TAG=$repo:$tag" --build-arg "BUILD_COMMIT=$commit" --build-arg "BUILD_UTC=$build_utc" \
        ${IMAGE_SOURCE:+--label "org.opencontainers.image.source=$IMAGE_SOURCE"} \
        --load -t "$repo:$tag" -t "$repo:local" .
    if [[ $sizes == 1 ]]; then
        docker history --format '{{.Size}}\t{{.CreatedBy}}' "$repo:$tag" | cut -c1-150
    fi
done
