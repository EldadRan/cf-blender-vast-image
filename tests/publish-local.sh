#!/usr/bin/env bash
# tests/publish-local.sh: run publish.sh against two throwaway local registries standing in for
# GHCR and Docker Hub. Checks: build mode, refusal to republish, copy mode (--from-existing),
# rebuild mode, GHCR-only and Docker Hub, and the same digest everywhere. Pushes nothing anywhere
# else. Needs ./build.sh images at the current clean commit; rebuilds once for the rebuild case.
set -euo pipefail
cd "$(dirname "$0")/.."
a=cfb-pubtest-a-$$ b=cfb-pubtest-b-$$
cleanup() { docker rm -f "$a" "$b" >/dev/null 2>&1 || true; rm -f digests.json; }
trap cleanup EXIT
docker run -d --name "$a" -p 127.0.0.1:5101:5000 registry:2 >/dev/null
docker run -d --name "$b" -p 127.0.0.1:5102:5000 registry:2 >/dev/null
sleep 2
export SKOPEO="docker run --rm --network host quay.io/skopeo/stable:latest" SKOPEO_TLS_VERIFY=false \
    CFB_GHCR_HOST=localhost:5101 CFB_HUB_HOST=localhost:5102
P() { ./publish.sh --ghcr-namespace testns --owner-approved "$@"; }
pass=0
ok()   { echo "PASS  $*"; pass=$((pass+1)); }
fail() { echo "FAIL  $*"; exit 1; }
field() { python3 -c 'import json,sys; d=json.load(open("digests.json")); print(" ".join(str(v[sys.argv[1]]) for v in d.values()))' "$1"; }
tagd() { $SKOPEO inspect --tls-verify=false --raw "docker://$1" | sha256sum | cut -d' ' -f1; }
name=cf-blender-$(sed -n 's/^ARG BLENDER_VERSION=//p' Dockerfile | head -1)-vast-cuda-mini
tag=sha-$(git rev-parse --short=12 HEAD)

[[ "$(./publish.sh --check-published --ghcr-namespace testns)" == no ]] && ok "check-published: no" || fail "check-published before"

out=$(P 2>&1) || { echo "$out" | tail; fail "build mode"; }
grep -q 'Docker Hub  skipped' <<<"$out" && [[ "$(field dockerhub)" == "None None" ]] && ok "build mode, GHCR only, Docker Hub skipped" || fail "build mode output"
first=$(field digest)
[[ "$(./publish.sh --check-published --ghcr-namespace testns)" == yes ]] && ok "check-published: yes" || fail "check-published after"

set +e; out=$(P 2>&1); rc=$?; set -e
[[ $rc -eq 3 ]] && grep -q 'already published' <<<"$out" && ok "build mode refuses to republish (exit 3)" || fail "republish not refused (rc $rc)"
[[ "sha256:$(tagd localhost:5101/testns/$name:$tag)" == "${first%% *}" ]] && ok "sha tag unchanged after the refusal" || fail "sha tag moved"

docker rmi "$name:$tag" "$name-render:$tag" >/dev/null   # copy mode must not need a local build
out=$(P --from-existing --dockerhub-namespace testns 2>&1) || { echo "$out" | tail -15; fail "copy mode"; }
[[ "$(field digest)" == "$first" && "$(field mode)" == "existing existing" ]] && grep -q 'copying, not rebuilding' <<<"$out" \
    && ok "copy mode: no local image needed, same digest on GHCR and Docker Hub" || fail "copy mode digests"
for r in $name $name-render; do
    [[ "sha256:$(tagd localhost:5102/testns/$r:$tag)" == "sha256:$(tagd localhost:5101/testns/$r:$tag)" ]] || fail "hub/ghcr differ for $r"
done
ok "Docker Hub sha tags equal GHCR sha tags"
out=$(P --from-existing --dockerhub-namespace testns 2>&1) && [[ "$(field digest)" == "$first" ]] && ok "copy mode again: idempotent" || fail "copy mode rerun"

./build.sh >/dev/null 2>&1   # a new build of the same commit: new BUILD_UTC, new digest
out=$(P --rebuild --dockerhub-namespace testns 2>&1) || { echo "$out" | tail; fail "rebuild mode"; }
second=$(field digest)
[[ "$second" != "$first" && "$(field mode)" == "rebuild rebuild" ]] && grep -q 'REBUILD replaces' <<<"$out" \
    && ok "rebuild mode moves the tags to the new digest on both registries" || fail "rebuild digests ($first -> $second)"
for r in $name $name-render; do
    [[ "$(tagd localhost:5102/testns/$r:$tag)" == "$(tagd localhost:5101/testns/$r:$tag)" ]] || fail "after rebuild hub/ghcr differ for $r"
done
ok "after rebuild: Docker Hub and GHCR agree"
echo; echo "publish-local: $pass checks passed"
