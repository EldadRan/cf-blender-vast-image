#!/usr/bin/env bash
# publish.sh: push the images built by build.sh to GHCR and, when configured, Docker Hub: the SAME
# build, by digest, with the same tags. Meant for CI (.github/workflows/build.yml); runs locally only with
# --owner-approved, because publishing is the owner's decision.
#
#   ./publish.sh --ghcr-namespace OWNER [--dockerhub-namespace OWNER] [--owner-approved]
#
# Without --dockerhub-namespace, Docker Hub is skipped (a note, not a failure).
# Needs: docker logged in to ghcr.io (and docker.io when used), skopeo.
# For each image (service and render), local tag <repo>:sha-<commit>:
#   1. docker push to ghcr.io/<ns>/<repo>:sha-<commit>, read the manifest digest
#   2. tag the same digest ghcr.io/...:blender-<version>-<YYYYMMDD> (date of BUILD_UTC)
#   3. Docker Hub (if set): skopeo copy --all --preserve-digests ghcr.io/...@<digest> to
#      docker.io/<ns>/<repo>, both tags
#   4. re-read every tag on every registry used; fail unless all show the GHCR digest
# Writes digests.json and prints both digests and the cfb-pull-time commands to compare them.
# Test hooks (tests/publish-local.sh): CFB_GHCR_HOST, CFB_HUB_HOST, SKOPEO (command), SKOPEO_TLS_VERIFY.
set -euo pipefail
cd "$(dirname "$0")"

ghcr_ns="" hub_ns="" approved=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ghcr-namespace) ghcr_ns=$2; shift 2 ;;
        --dockerhub-namespace) hub_ns=$2; shift 2 ;;
        --owner-approved) approved=1; shift ;;
        -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
[[ -n "$ghcr_ns" ]] || { echo "publish.sh: --ghcr-namespace is required" >&2; exit 2; }
if [[ "${CI:-}" != true && $approved != 1 ]]; then
    echo "publish.sh: not in CI; pass --owner-approved only with the owner's go" >&2; exit 2
fi
read -r -a skopeo <<<"${SKOPEO:-skopeo}"
command -v "${skopeo[0]}" >/dev/null || { echo "publish.sh: skopeo is required" >&2; exit 2; }
tls="--tls-verify=${SKOPEO_TLS_VERIFY:-true}"
ghcr_host=${CFB_GHCR_HOST:-ghcr.io}; hub_host=${CFB_HUB_HOST:-docker.io}
ghcr_ns=$(tr 'A-Z' 'a-z' <<<"$ghcr_ns"); hub_ns=$(tr 'A-Z' 'a-z' <<<"$hub_ns")

BLENDER_VERSION=$(sed -n 's/^ARG BLENDER_VERSION=//p' Dockerfile | head -1)
commit=$(git rev-parse --short=12 HEAD)
[[ -z "$(git status --porcelain --untracked-files=no)" ]] || { echo "publish.sh: the work tree has changes; publish a clean commit" >&2; exit 2; }
name="cf-blender-${BLENDER_VERSION}-vast-cuda-mini"
sha_tag="sha-$commit"

digest_of() { "${skopeo[@]}" inspect "$tls" --raw "docker://$1" | sha256sum | awk '{print "sha256:" $1}'; }
copy() { "${skopeo[@]}" copy --all --preserve-digests --src-tls-verify="${SKOPEO_TLS_VERIFY:-true}" --dest-tls-verify="${SKOPEO_TLS_VERIFY:-true}" "docker://$1" "docker://$2"; }

echo "{" >digests.json
first=1
for repo in "$name" "$name-render"; do
    local_ref="$repo:$sha_tag"
    docker image inspect "$local_ref" >/dev/null 2>&1 || { echo "publish.sh: $local_ref not built (run ./build.sh)" >&2; exit 1; }
    utc=$(docker image inspect "$local_ref" --format '{{range .Config.Env}}{{println .}}{{end}}' | sed -n 's/^BUILD_UTC=//p')
    date_tag="blender-${BLENDER_VERSION}-$(cut -c1-10 <<<"$utc" | tr -d -)"
    [[ "$date_tag" =~ ^blender-[0-9.]+-[0-9]{8}$ ]] || { echo "publish.sh: bad BUILD_UTC '$utc' in $local_ref" >&2; exit 1; }
    ghcr="$ghcr_host/$ghcr_ns/$repo"
    hub="$hub_host/$hub_ns/$repo"

    echo "==> $repo: push to GHCR"
    docker tag "$local_ref" "$ghcr:$sha_tag"
    docker push "$ghcr:$sha_tag"
    d_ghcr=$(digest_of "$ghcr:$sha_tag")
    copy "$ghcr@$d_ghcr" "$ghcr:$date_tag"

    refs=("$ghcr:$sha_tag" "$ghcr:$date_tag")
    if [[ -n "$hub_ns" ]]; then
        echo "==> $repo: copy $d_ghcr to Docker Hub"
        for t in "$sha_tag" "$date_tag"; do
            copy "$ghcr@$d_ghcr" "$hub:$t"
        done
        refs+=("$hub:$sha_tag" "$hub:$date_tag")
    fi
    for r in "${refs[@]}"; do   # same digest everywhere it was published
        d=$(digest_of "$r")
        [[ "$d" == "$d_ghcr" ]] || { echo "publish.sh: $r has digest $d, expected $d_ghcr" >&2; exit 1; }
    done
    hub_json=null; [[ -n "$hub_ns" ]] && hub_json="\"$hub@$d_ghcr\""

    [[ $first == 1 ]] || echo "," >>digests.json; first=0
    printf '  "%s": {"digest": "%s", "tags": ["%s", "%s"], "ghcr": "%s@%s", "dockerhub": %s, "build_utc": "%s"}\n' \
        "$repo" "$d_ghcr" "$sha_tag" "$date_tag" "$ghcr" "$d_ghcr" "$hub_json" "$utc" >>digests.json
    echo "$repo"
    echo "  GHCR        $ghcr@$d_ghcr"
    if [[ -n "$hub_ns" ]]; then
        echo "  Docker Hub  $hub@$d_ghcr"
        echo "  compare:    cfb-pull-time $ghcr@$d_ghcr ; cfb-pull-time $hub@$d_ghcr"
    else
        echo "  Docker Hub  skipped (no --dockerhub-namespace)"
    fi
    echo "  tags        $sha_tag, $date_tag"
done
echo "}" >>digests.json
