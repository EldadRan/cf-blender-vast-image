#!/usr/bin/env bash
# tests/publish-local.sh: run publish.sh against two throwaway local registries standing in for
# GHCR and Docker Hub. Checks: build mode, refusal to republish, copy mode (--from-existing),
# rebuild mode, GHCR-only and Docker Hub, and the same digest everywhere. Pushes nothing anywhere
# else. Needs ./build.sh images at the current clean commit; rebuilds once for the rebuild case.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/docker-guard.sh
docker_guard || exit 2
a=cfb-pubtest-a-$$ b=cfb-pubtest-b-$$
cleanup() {
    # -v: the registries' anonymous data volumes hold full image copies (~3 GB each)
    docker rm -f -v "$a" "$b" >/dev/null 2>&1 || true
    docker image ls --format '{{.Repository}}:{{.Tag}}' | grep '^localhost:510[12]/' | xargs docker image rm -f >/dev/null 2>&1 || true
    rm -f digests.json
}
trap cleanup EXIT
docker run -d --name "$a" -p 127.0.0.1:5101:5000 registry:2 >/dev/null
docker run -d --name "$b" -p 127.0.0.1:5102:5000 registry:2 >/dev/null
sleep 2
export SKOPEO="docker run --rm --network host quay.io/skopeo/stable:latest" SKOPEO_TLS_VERIFY=false \
    CFB_GHCR_HOST=localhost:5101 CFB_HUB_HOST=localhost:5102
P() { ./publish.sh --ghcr-namespace testns --owner-approved --image service,render "$@"; }
pass=0
ok()   { echo "PASS  $*"; pass=$((pass+1)); }
fail() { echo "FAIL  $*"; exit 1; }
field() { python3 -c 'import json,sys; d=json.load(open("digests.json")); print(" ".join(str(v[sys.argv[1]]) for v in d.values()))' "$1"; }
tagd() { $SKOPEO inspect --tls-verify=false --raw "docker://$1" | sha256sum | cut -d' ' -f1; }
name=cf-blender-$(sed -n 's/^ARG BLENDER_VERSION=//p' Dockerfile | head -1)-vast-cuda-mini
tag=sha-$(git rev-parse --short=12 HEAD)
# CFB_NO_BUILD=1: no image builds (e.g. on a non-amd64 machine): retag the :local images as this
# commit and make "rebuilds" with a label-only build, which runs nothing and still changes the digest.
rebuild_local() {  # rebuild_local [target]: a new local build of the same commit
    if [[ "${CFB_NO_BUILD:-0}" == 1 ]]; then
        local list=("$name" "$name-render"); [[ "${1:-}" == service ]] && list=("$name")
        for r in "${list[@]}"; do
            printf 'FROM %s\nLABEL cfb.test.rebuild=%s\n' "$r:$tag" "$RANDOM$RANDOM" \
                | docker build -q --platform linux/amd64 -t "$r:$tag" - >/dev/null
        done
    else
        ./build.sh ${1:+--target "$1"} >/dev/null 2>&1
    fi
}
if [[ "${CFB_NO_BUILD:-0}" == 1 ]]; then
    for r in "$name" "$name-render"; do docker tag "$r:local" "$r:$tag"; done
fi

[[ "$(./publish.sh --check-published --ghcr-namespace testns --image service,render)" == no ]] && ok "check-published: no" || fail "check-published before"

out=$(P 2>&1) || { echo "$out" | tail; fail "build mode"; }
grep -q 'Docker Hub  skipped' <<<"$out" && [[ "$(field dockerhub)" == "None None" ]] && ok "build mode, GHCR only, Docker Hub skipped" || fail "build mode output"
first=$(field digest)
[[ "$(./publish.sh --check-published --ghcr-namespace testns --image service,render)" == yes ]] && ok "check-published: yes" || fail "check-published after"

set +e; out=$(P 2>&1); rc=$?; set -e
[[ $rc -eq 3 ]] && grep -q 'already published' <<<"$out" && ok "build mode refuses to republish (exit 3)" || fail "republish not refused (rc $rc)"
[[ "sha256:$(tagd localhost:5101/testns/$name:$tag)" == "${first%% *}" ]] && ok "sha tag unchanged after the refusal" || fail "sha tag moved"

docker rmi "$name:$tag" "$name-render:$tag" >/dev/null   # copy mode must not need a local build
[[ "${CFB_NO_BUILD:-0}" == 1 ]] && for r in "$name" "$name-render"; do docker tag "$r:local" "$r:$tag"; done
out=$(P --from-existing --dockerhub-namespace testns 2>&1) || { echo "$out" | tail -15; fail "copy mode"; }
[[ "$(field digest)" == "$first" && "$(field mode)" == "existing existing" ]] && grep -q 'copying, not rebuilding' <<<"$out" \
    && ok "copy mode: no local image needed, same digest on GHCR and Docker Hub" || fail "copy mode digests"
for r in $name $name-render; do
    [[ "sha256:$(tagd localhost:5102/testns/$r:$tag)" == "sha256:$(tagd localhost:5101/testns/$r:$tag)" ]] || fail "hub/ghcr differ for $r"
done
ok "Docker Hub sha tags equal GHCR sha tags"
out=$(P --from-existing --dockerhub-namespace testns 2>&1) && [[ "$(field digest)" == "$first" ]] && ok "copy mode again: idempotent" || fail "copy mode rerun"

rebuild_local   # a new build of the same commit: new digest
out=$(P --rebuild --dockerhub-namespace testns 2>&1) || { echo "$out" | tail; fail "rebuild mode"; }
second=$(field digest)
[[ "$second" != "$first" && "$(field mode)" == "rebuild rebuild" ]] && grep -q 'REBUILD replaces' <<<"$out" \
    && ok "rebuild mode moves the tags to the new digest on both registries" || fail "rebuild digests ($first -> $second)"
for r in $name $name-render; do
    [[ "$(tagd localhost:5102/testns/$r:$tag)" == "$(tagd localhost:5101/testns/$r:$tag)" ]] || fail "after rebuild hub/ghcr differ for $r"
done
ok "after rebuild: Docker Hub and GHCR agree"
# --image publishes one image only and leaves the others' tags alone
before_render=$(tagd localhost:5101/testns/$name-render:$tag)
rebuild_local service
out=$(./publish.sh --ghcr-namespace testns --owner-approved --rebuild --image service 2>&1) || { echo "$out" | tail; fail "--image service"; }
[[ "$(python3 -c 'import json; print(" ".join(json.load(open("digests.json"))))')" == "$name" ]] \
    && [[ "$(tagd localhost:5101/testns/$name-render:$tag)" == "$before_render" ]] \
    && ok "--image service republishes only the service image; render tag unchanged" || fail "--image isolation"
[[ "$(./publish.sh --check-published --ghcr-namespace testns --image render)" == yes ]] && ok "--check-published --image render" || fail "check --image"
echo; echo "publish-local: $pass checks passed"
