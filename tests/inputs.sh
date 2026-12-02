#!/usr/bin/env bash
# tests/inputs.sh: the files each image is built and tested from. Sourced by tests/local.sh,
# tests/static.sh and CI (_image.yml). The workflows' "paths" filters must list the same
# (tests/static.sh checks); a directory here is "dir/**" there.
#
#   image keys: service (CUDA base), render (CUDA render job), cpu (CPU only)
#   shared by service and cpu: rootfs/, requirements-base.*, build.sh, .dockerignore
#   NOT image inputs (tested locally, trigger nothing): publish.sh, _image.yml, tests/static.sh,
#   tests/local.sh, tests/publish-local.sh, tests/local-passed, docs

inputs() {
    case "$1" in
        service) echo Dockerfile rootfs rootfs-cuda requirements-base.txt requirements-base.lock build.sh .dockerignore \
                      tests/run.sh .github/workflows/image-cuda.yml ;;
        render)  echo Dockerfile.render build.sh tests/run-render.sh .github/workflows/image-cuda-render.yml ;;
        cpu)     echo Dockerfile.cpu rootfs rootfs-cpu requirements-base.txt requirements-base.lock build.sh .dockerignore \
                      tests/run-cpu.sh .github/workflows/image-cpu.yml ;;
        *) echo "inputs: unknown image '$1'" >&2; return 2 ;;
    esac
}
# the files that shape the image's layers below the scripts (a local image can stand in for a
# new build only if these are unchanged since it was built)
build_inputs() {
    case "$1" in
        service) echo Dockerfile requirements-base.txt requirements-base.lock build.sh .dockerignore ;;
        cpu)     echo Dockerfile.cpu requirements-base.txt requirements-base.lock build.sh .dockerignore ;;
        render)  echo Dockerfile.render build.sh ;;
    esac
}
test_script() { case "$1" in service) echo tests/run.sh ;; render) echo tests/run-render.sh ;; cpu) echo tests/run-cpu.sh ;; esac; }
_sha() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi; }
# fingerprint KEY: hash of the committed content of the image's inputs (git blob ids)
fingerprint() { git ls-files -s -- $(inputs "$1") | _sha | cut -c1-16; }
