#!/usr/bin/env bash
# tests/static.sh: checks that need no built image. They run LOCALLY ONLY (before a push); CI runs
# only the image tests (tests/run*.sh), once, on the amd64 images it builds.
set -uo pipefail
cd "$(dirname "$0")/.."
pass=0 fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }

# shell syntax of every script
for f in build.sh publish.sh tests/*.sh rootfs/opt/cfb/bin/* rootfs/opt/cfb/lib/cfb-lib.sh; do
    head -1 "$f" | grep -qE 'bash|/sh' || continue
    bash -n "$f" 2>/dev/null && ok "bash -n $f" || bad "bash -n $f"
done
# python syntax
for f in rootfs/opt/cfb/lib/*.py rootfs-cuda/opt/blender-setup/gpu.py rootfs-cpu/opt/cfb/lib/*.py rootfs/opt/cfb/bin/cfb-pull-time; do
    python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1])' "$f" && ok "python syntax $f" || bad "python syntax $f"
done
# workflow YAML parses
for f in .github/workflows/*.yml; do
    ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$f" 2>/dev/null || python3 -c 'import sys,yaml; yaml.safe_load(open(sys.argv[1]))' "$f" 2>/dev/null \
        && ok "yaml $f" || bad "yaml $f"
done
# the two Dockerfiles agree on Blender and both install with the shared lock
for k in BLENDER_VERSION BLENDER_SHA256; do
    a=$(sed -n "s/^ARG $k=//p" Dockerfile | head -1); b=$(sed -n "s/^ARG $k=//p" Dockerfile.cpu | head -1)
    [[ -n "$a" && "$a" == "$b" ]] && ok "$k equal in Dockerfile and Dockerfile.cpu ($a)" || bad "$k differs: '$a' vs '$b'"
done
for f in Dockerfile Dockerfile.cpu; do
    grep -q -- '-c /opt/cfb/requirements-base.lock' "$f" && ok "$f installs with requirements-base.lock" || bad "$f ignores the lock"
done
# every top-level requirement is pinned in the lock
for r in $(grep -v '^#' requirements-base.txt | sed 's/[<>=!~].*//' | grep .); do
    grep -qi "^$r==" requirements-base.lock && ok "lock pins $r" || bad "lock does not pin $r"
done
# each workflow's push and pull_request paths are exactly tests/inputs.sh's list for its image
source tests/inputs.sh
for pair in service:image-cuda.yml render:image-cuda-render.yml cpu:image-cpu.yml; do
    k=${pair%%:*}; wf=.github/workflows/${pair#*:}
    want=$(for p in $(inputs "$k"); do [[ -d "$p" ]] && echo "$p/**" || echo "$p"; done | sort | tr '\n' ' ')
    blocks=$(awk '/^    paths:/{b++; next} /^      - /{if (b) print b, $2} /^  [a-z_]+:/{if ($0 !~ /^    /) b=b}' "$wf" \
             | tr -d "'" | sort -k1,1 -k2 | awk '{a[$1]=a[$1] $2 " "} END {for (i in a) print a[i]}')
    n=$(grep -c '^    paths:' "$wf")
    okb=1
    while IFS= read -r line; do
        [[ "$(tr ' ' '\n' <<<"$line" | grep . | sort | tr '\n' ' ')" == "$want" ]] || okb=0
    done <<<"$blocks"
    [[ $n -eq 2 && $okb -eq 1 ]] && ok "$wf paths = inputs($k)" || bad "$wf paths differ from inputs($k): want $want"
done
grep -qF -e "- 'Dockerfile'" .github/workflows/image-cpu.yml .github/workflows/image-cuda-render.yml && bad "a non-base workflow triggers on Dockerfile" || ok "only image-cuda.yml triggers on Dockerfile"
grep -qF -e "- 'rootfs/**'" .github/workflows/image-cuda-render.yml && bad "render triggers on rootfs" || ok "render image does not rebuild on script changes (pinned base)"
grep -q '^ARG SERVICE_IMAGE=ghcr.io/.*@sha256:[0-9a-f]\{64\}$' Dockerfile.render && ok "Dockerfile.render pins its base by digest" || bad "Dockerfile.render base not pinned by digest"
[[ -z "$(git ls-files rootfs/etc rootfs/opt/blender-setup)" ]] && ok "CUDA-only files live in rootfs-cuda/" || bad "CUDA-only files in the shared rootfs/"

# nothing private in tracked files: generic patterns here, plus any machine-local patterns in
# tests/.private-patterns (git-ignored: names that must not appear in this public repo either)
pat='/Volumes/|/Users/|ghp_|github_pat_|dckr_pat_|AKIA[0-9A-Z]{16}|BEGIN [A-Z ]*PRIVATE KEY'
[[ -f tests/.private-patterns ]] && pat="$pat|$(grep -v '^#' tests/.private-patterns | grep . | paste -sd'|' -)"
if git grep -n -I -i -E "$pat" -- . ':!tests/static.sh' >/dev/null; then
    bad "private-looking strings in tracked files"; git grep -n -I -i -E "$pat" -- . ':!tests/static.sh' | cut -c1-120 | head -5
else ok "no private-looking strings in tracked files"; fi
# the staged/committed set is what gets pushed: untracked files are not checked, so add first

echo; echo "static: passed $pass, failed $fail"
[[ $fail -eq 0 ]]
