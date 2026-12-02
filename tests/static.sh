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
for f in rootfs/opt/cfb/lib/*.py rootfs/opt/blender-setup/gpu.py rootfs/opt/cfb/bin/cfb-pull-time; do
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
# each workflow's paths include its own Dockerfile and test, and the shared files
chk_paths() {  # chk_paths WORKFLOW FILE...
    local wf=$1; shift
    for f in "$@"; do grep -qF -e "- '$f'" "$wf" || { bad "$wf paths lack $f"; return; }; done
    ok "$wf paths cover $*"
}
shared=(requirements-base.txt requirements-base.lock build.sh publish.sh 'rootfs/**' .github/workflows/_image.yml)
chk_paths .github/workflows/image-cuda.yml Dockerfile tests/run.sh "${shared[@]}"
chk_paths .github/workflows/image-cuda-render.yml Dockerfile tests/run-render.sh "${shared[@]}"
chk_paths .github/workflows/image-cpu.yml Dockerfile.cpu tests/run-cpu.sh "${shared[@]}"
grep -qF -- "- 'Dockerfile'" .github/workflows/image-cpu.yml && bad "image-cpu.yml triggers on the CUDA Dockerfile" || ok "image-cpu.yml ignores the CUDA Dockerfile"
grep -qF -- "- 'Dockerfile.cpu'" .github/workflows/image-cuda.yml .github/workflows/image-cuda-render.yml && bad "a CUDA workflow triggers on Dockerfile.cpu" || ok "CUDA workflows ignore Dockerfile.cpu"
# nothing private in tracked files
if git grep -n -I -i -E 'cfblender|maquette|eldad\.ran|gmail\.com|/Volumes/|/Users/|ghp_|github_pat_|BEGIN [A-Z ]*PRIVATE KEY' -- . ':!tests/static.sh' >/dev/null; then
    bad "private-looking strings in tracked files"; git grep -n -I -i -E 'cfblender|maquette|eldad\.ran|gmail\.com|/Volumes/|/Users/|ghp_|github_pat_' -- . ':!tests/static.sh' | head -5
else ok "no private-looking strings in tracked files"; fi

echo; echo "static: passed $pass, failed $fail"
[[ $fail -eq 0 ]]
