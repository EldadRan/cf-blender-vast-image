#!/usr/bin/env bash
# tests/local.sh: run every test this machine can run, BEFORE a push, and record a pass of
# tests/run.sh in tests/local-passed. CI (image.yml) skips tests/run.sh when it is recorded for
# the same inputs fingerprint (tests/inputs.sh), so nothing runs twice.
#
#   1. tests/static.sh          no image needed
#   2. ./build.sh               the real image (linux/amd64; under emulation on Apple silicon: the
#                               first build takes a while, script edits rebuild in seconds)
#   3. tests/run.sh             on that image
#   4. tests/publish-local.sh   publish.sh against two local registries (retags the :local image)
#
# Docker: tests/docker-guard.sh must pass (Docker's disk on Base_Storage, enough free space).
# Commit your changes first (fingerprints are of committed content), run this, then commit
# tests/local-passed and push.
set -uo pipefail
cd "$(dirname "$0")/.."
source tests/inputs.sh
source tests/docker-guard.sh
docker_guard || exit 2
BV=$(sed -n 's/^ARG BLENDER_VERSION=//p' Dockerfile | head -1)
NAME="cf-blender-${BV}-render"
head=$(git rev-parse --short=12 HEAD)
logdir=$(mktemp -d)
summary=() passed=0
note() { summary+=("$*"); echo "== $*"; }

dirty=$(git status --porcelain --untracked-files=no -- $(inputs) tests publish.sh .github)
if [[ -n "$dirty" ]]; then echo "tests/local.sh: commit first (fingerprints are of committed content):"; echo "$dirty"; exit 2; fi

if ./tests/static.sh >"$logdir/static.log" 2>&1; then note "static: PASS ($(tail -1 "$logdir/static.log"))"
else note "static: FAIL"; grep FAIL "$logdir/static.log"; exit 1; fi

if ./build.sh >"$logdir/build.log" 2>&1; then
    note "build: $NAME:sha-$head ($(docker image inspect "$NAME:local" --format '{{.Size}}' | awk '{printf "%.2f GB", $1/1e9}'))"
    if ./tests/run.sh "$NAME:local" >"$logdir/run.log" 2>&1; then
        note "image: tests/run.sh PASS ($(tail -1 "$logdir/run.log"))"; passed=1
    else note "image: tests/run.sh FAIL"; grep FAIL "$logdir/run.log"; fi
    if CFB_NO_BUILD=1 ./tests/publish-local.sh >"$logdir/publish.log" 2>&1; then
        note "publish: PASS ($(tail -1 "$logdir/publish.log"))"
    else note "publish: FAIL"; grep -E 'FAIL|publish.sh' "$logdir/publish.log" 2>/dev/null | head; fi
else note "build: FAIL"; tail -15 "$logdir/build.log"; fi

if (( passed )); then
    echo "render $(fingerprint) $(test_script) $head $(date -u +%Y-%m-%dT%H:%M:%SZ)" >tests/local-passed
fi
echo; printf '%s\n' "${summary[@]}"
echo; echo "recorded in tests/local-passed: $( ((passed)) && echo render || echo nothing); commit it, then push."
echo "logs: $logdir"
grep -q FAIL <<<"${summary[*]}" && exit 1 || exit 0
