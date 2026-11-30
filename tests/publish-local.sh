#!/usr/bin/env bash
# tests/publish-local.sh: run publish.sh against two throwaway local registries standing in for
# GHCR and Docker Hub, and check that both hold the same digest under both tags.
# Pushes nothing anywhere else. Needs ./build.sh images at the current clean commit.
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
check() {  # check <expect dockerhub: yes|no>
    python3 - "$1" <<'PY'
import json, sys
hub = sys.argv[1] == "yes"
d = json.load(open("digests.json"))
assert len(d) == 2, d
for repo, v in d.items():
    assert v["ghcr"].endswith("@" + v["digest"]), v
    assert (v["dockerhub"] or "").endswith("@" + v["digest"]) if hub else v["dockerhub"] is None, v
    assert v["tags"][0].startswith("sha-") and v["tags"][1].startswith("blender-5.2.5-"), v
print("PASS ", "GHCR + Docker Hub, same digest" if hub else "GHCR only, Docker Hub skipped", "for", ", ".join(d))
PY
}
echo "== GHCR only"
out=$(./publish.sh --ghcr-namespace testns --owner-approved 2>&1) || { echo "$out" | tail; exit 1; }
grep -q 'Docker Hub  skipped' <<<"$out"
check no
echo "== GHCR + Docker Hub"
./publish.sh --ghcr-namespace testns --dockerhub-namespace testns --owner-approved >/dev/null 2>&1
check yes
