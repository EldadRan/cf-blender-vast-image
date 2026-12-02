#!/usr/bin/env bash
# publish.sh: publish the images built by build.sh to GHCR and, when configured, Docker Hub: the
# SAME build, by digest, with the same tags. Meant for CI (.github/workflows/build.yml); runs
# locally only with --owner-approved, because publishing is the owner's decision.
#
#   ./publish.sh --check-published --ghcr-namespace OWNER [--image KEY]
#       prints yes (sha-<commit> on GHCR for every selected image), no (for none) or partial
#   ./publish.sh --ghcr-namespace OWNER [--image KEY] [--dockerhub-namespace OWNER] [--from-existing | --rebuild]
#
# --image service|render|cpu (or a comma list) publishes or checks only those images: only their
# own tags move, no other image is touched. Without --image: all three.
#
# Modes:
#   default          push the local build (<repo>:sha-<commit>). Refuses if sha-<commit> already
#                    exists on GHCR: tags are stable, a commit is published once.
#   --from-existing  push nothing: take the digest GHCR already has for sha-<commit> and copy it
#                    (skopeo copy --all --preserve-digests) to Docker Hub. For a manual publish of
#                    a commit that is already on GHCR. Never moves an existing tag.
#   --rebuild        push the local build even if sha-<commit> exists: the tags move to the new
#                    digest. Only with an explicit rebuild=true in CI.
# Tags: sha-<commit> and blender-<version>-<YYYYMMDD> (date of the image's BUILD_UTC). Without
# --dockerhub-namespace, Docker Hub is skipped (a note, not a failure). Every tag written is read
# back; any digest mismatch fails. Writes digests.json.
# Needs: skopeo; docker logged in to ghcr.io (and docker.io when used) for pushing.
# Test hooks (tests/publish-local.sh): CFB_GHCR_HOST, CFB_HUB_HOST, SKOPEO (command), SKOPEO_TLS_VERIFY.
set -euo pipefail
cd "$(dirname "$0")"

ghcr_ns="" hub_ns="" approved=0 mode=build image=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ghcr-namespace) ghcr_ns=$2; shift 2 ;;
        --dockerhub-namespace) hub_ns=$2; shift 2 ;;
        --owner-approved) approved=1; shift ;;
        --from-existing) mode=existing; shift ;;
        --rebuild) mode=rebuild; shift ;;
        --check-published) mode=check; shift ;;
        --image) image=$2; shift 2 ;;
        -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
[[ -n "$ghcr_ns" ]] || { echo "publish.sh: --ghcr-namespace is required" >&2; exit 2; }
if [[ $mode != check && "${CI:-}" != true && $approved != 1 ]]; then
    echo "publish.sh: not in CI; pass --owner-approved only with the owner's go" >&2; exit 2
fi
read -r -a skopeo <<<"${SKOPEO:-skopeo}"
command -v "${skopeo[0]}" >/dev/null || { echo "publish.sh: skopeo is required" >&2; exit 2; }
tlsv=${SKOPEO_TLS_VERIFY:-true}
ghcr_host=${CFB_GHCR_HOST:-ghcr.io}; hub_host=${CFB_HUB_HOST:-docker.io}
ghcr_ns=$(tr 'A-Z' 'a-z' <<<"$ghcr_ns"); hub_ns=$(tr 'A-Z' 'a-z' <<<"$hub_ns")

BLENDER_VERSION=$(sed -n 's/^ARG BLENDER_VERSION=//p' Dockerfile | head -1)
commit=$(git rev-parse --short=12 HEAD)
name="cf-blender-${BLENDER_VERSION}-vast-cuda-mini"
sha_tag="sha-$commit"
all=("$name" "$name-render" "cf-blender-${BLENDER_VERSION}-cpu")
repos=()
IFS=, read -r -a keys <<<"${image:-service,render,cpu}"
for k in "${keys[@]}"; do
    case "$k" in
        service) repos+=("$name") ;;
        render)  repos+=("$name-render") ;;
        cpu)     repos+=("cf-blender-${BLENDER_VERSION}-cpu") ;;
        *) echo "publish.sh: --image takes service, render, cpu (comma-separated)" >&2; exit 2 ;;
    esac
done

# tag_digest REF: the manifest digest; empty when the tag does not exist; any other error fails
tag_digest() {
    local out
    if out=$("${skopeo[@]}" inspect --tls-verify="$tlsv" --raw "docker://$1" 2>&1); then
        printf '%s' "$out" | sha256sum | awk '{print "sha256:" $1}'
    elif grep -qiE 'manifest unknown|name unknown|not found|404|does not exist' <<<"$out"; then
        printf ''
    else
        echo "publish.sh: cannot read $1: $(tail -1 <<<"$out")" >&2; return 1
    fi
}
copy() { "${skopeo[@]}" copy --all --preserve-digests --src-tls-verify="$tlsv" --dest-tls-verify="$tlsv" "docker://$1" "docker://$2"; }
# put_tag SRC@DIGEST DEST:TAG: create the tag, or keep it when it already has the digest.
# A tag on another digest moves only in rebuild mode; otherwise that is an error.
put_tag() {
    local src=$1 dest=$2 want=${1##*@} have
    have=$(tag_digest "$dest")
    [[ "$have" == "$want" ]] && return 0
    if [[ -n "$have" && $mode != rebuild ]]; then
        echo "publish.sh: $dest already points at $have, not $want; tags are stable (rebuild=true moves them)" >&2
        return 1
    fi
    copy "$src" "$dest"
}
# date_tag_put SRC@DIGEST DEST:TAG: the dated tag follows the newest build of its day, but a
# copy (existing mode) only creates it, never moves it
date_tag_put() {
    if [[ $mode == existing ]]; then
        [[ -n "$(tag_digest "$2")" ]] || copy "$1" "$2"
    else
        copy "$1" "$2"
    fi
}

if [[ $mode == check ]]; then
    n=0
    for repo in "${repos[@]}"; do
        d=$(tag_digest "$ghcr_host/$ghcr_ns/$repo:$sha_tag")
        [[ -n "$d" ]] && n=$((n + 1))
    done
    if (( n == ${#repos[@]} )); then echo yes; elif (( n == 0 )); then echo no; else echo partial; fi
    exit 0
fi
[[ -z "$(git status --porcelain --untracked-files=no)" ]] || { echo "publish.sh: the work tree has changes; publish a clean commit" >&2; exit 2; }

echo "{" >digests.json
first=1
for repo in "${repos[@]}"; do
    ghcr="$ghcr_host/$ghcr_ns/$repo"
    hub="$hub_host/$hub_ns/$repo"
    existing=$(tag_digest "$ghcr:$sha_tag")

    if [[ $mode == existing ]]; then
        [[ -n "$existing" ]] || { echo "publish.sh: $ghcr:$sha_tag does not exist; nothing to copy (publish a build first)" >&2; exit 1; }
        d_ghcr=$existing
        utc=$("${skopeo[@]}" inspect --tls-verify="$tlsv" --override-os linux --override-arch amd64 --config "docker://$ghcr@$d_ghcr" \
              | python3 -c 'import json,sys; env=json.load(sys.stdin)["config"].get("Env",[]); print(next((e.split("=",1)[1] for e in env if e.startswith("BUILD_UTC=")), ""))')
        echo "==> $repo: already on GHCR as $d_ghcr; copying, not rebuilding"
    else
        if [[ -n "$existing" && $mode != rebuild ]]; then
            echo "publish.sh: $ghcr:$sha_tag is already published ($existing). Use --from-existing to copy it, or --rebuild to replace it." >&2
            exit 3
        fi
        local_ref="$repo:$sha_tag"
        docker image inspect "$local_ref" >/dev/null 2>&1 || { echo "publish.sh: $local_ref not built (run ./build.sh)" >&2; exit 1; }
        utc=$(docker image inspect "$local_ref" --format '{{range .Config.Env}}{{println .}}{{end}}' | sed -n 's/^BUILD_UTC=//p')
        [[ -n "$existing" ]] && echo "==> $repo: REBUILD replaces $existing"
        echo "==> $repo: push to GHCR"
        docker tag "$local_ref" "$ghcr:$sha_tag"
        docker push "$ghcr:$sha_tag"
        d_ghcr=$(tag_digest "$ghcr:$sha_tag")
    fi
    date_tag="blender-${BLENDER_VERSION}-$(cut -c1-10 <<<"$utc" | tr -d -)"
    [[ "$date_tag" =~ ^blender-[0-9.]+-[0-9]{8}$ ]] || { echo "publish.sh: bad BUILD_UTC '$utc' for $repo" >&2; exit 1; }

    date_tag_put "$ghcr@$d_ghcr" "$ghcr:$date_tag"
    checks=("$ghcr:$sha_tag")
    [[ $mode == existing ]] || checks+=("$ghcr:$date_tag")
    if [[ -n "$hub_ns" ]]; then
        echo "==> $repo: copy $d_ghcr to Docker Hub"
        put_tag "$ghcr@$d_ghcr" "$hub:$sha_tag"
        date_tag_put "$ghcr@$d_ghcr" "$hub:$date_tag"
        checks+=("$hub:$sha_tag")
        [[ $mode == existing ]] || checks+=("$hub:$date_tag")
    fi
    for r in "${checks[@]}"; do   # same digest everywhere it was published
        d=$(tag_digest "$r")
        [[ "$d" == "$d_ghcr" ]] || { echo "publish.sh: $r has digest $d, expected $d_ghcr" >&2; exit 1; }
    done
    hub_json=null; [[ -n "$hub_ns" ]] && hub_json="\"$hub@$d_ghcr\""

    [[ $first == 1 ]] || echo "," >>digests.json; first=0
    printf '  "%s": {"digest": "%s", "mode": "%s", "tags": ["%s", "%s"], "ghcr": "%s@%s", "dockerhub": %s, "build_utc": "%s"}\n' \
        "$repo" "$d_ghcr" "$mode" "$sha_tag" "$date_tag" "$ghcr" "$d_ghcr" "$hub_json" "$utc" >>digests.json
    echo "$repo ($mode)"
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
