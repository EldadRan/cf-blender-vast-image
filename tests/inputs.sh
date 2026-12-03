#!/usr/bin/env bash
# tests/inputs.sh: the files the render image is built and tested from. Sourced by tests/local.sh,
# tests/static.sh and CI (image.yml). The workflow's "paths" filters must list the same
# (tests/static.sh checks); a directory here is "dir/**" there.
#
#   NOT image inputs (tested locally, trigger nothing): publish.sh, tests/static.sh,
#   tests/local.sh, tests/publish-local.sh, tests/local-passed, docs

inputs() { echo Dockerfile rootfs requirements-base.txt requirements-base.lock build.sh .dockerignore \
                tests/run.sh .github/workflows/image.yml; }
test_script() { echo tests/run.sh; }
_sha() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi; }
# fingerprint: hash of the committed content of the image's inputs (git blob ids)
fingerprint() { git ls-files -s -- $(inputs) | _sha | cut -c1-16; }
