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
for f in rootfs/opt/cfb/lib/*.py rootfs/opt/cfb/handler/*.py rootfs/opt/blender-setup/gpu.py rootfs/opt/cfb/bin/cfb-pull-time; do
    python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1])' "$f" && ok "python syntax $f" || bad "python syntax $f"
done
# workflow YAML parses
for f in .github/workflows/*.yml; do
    ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$f" 2>/dev/null || python3 -c 'import sys,yaml; yaml.safe_load(open(sys.argv[1]))' "$f" 2>/dev/null \
        && ok "yaml $f" || bad "yaml $f"
done
[[ "$(ls .github/workflows)" == image.yml ]] && ok "one workflow (image.yml)" || bad "workflows: $(ls .github/workflows | tr '\n' ' ')"
grep -q -- '-c /opt/cfb/requirements-base.lock' Dockerfile && ok "Dockerfile installs with requirements-base.lock" || bad "Dockerfile ignores the lock"
# every top-level requirement is pinned in the lock
for r in $(grep -v '^#' requirements-base.txt | sed 's/[<>=!~].*//' | grep .); do
    grep -qi "^$r==" requirements-base.lock && ok "lock pins $r" || bad "lock does not pin $r"
done
# the workflow's push and pull_request paths are exactly tests/inputs.sh's list
source tests/inputs.sh
wf=.github/workflows/image.yml
want=$(for p in $(inputs); do [[ -d "$p" ]] && echo "$p/**" || echo "$p"; done | sort | tr '\n' ' ')
blocks=$(awk '/^    paths:/{n++; act=1; next} /^      - /{if (act) print n, $2; next} {act=0}' "$wf" \
         | tr -d "'" | sort -k1,1 -k2 | awk '{a[$1]=a[$1] $2 " "} END {for (i in a) print a[i]}')
n=$(grep -c '^    paths:' "$wf")
okb=1
while IFS= read -r line; do
    [[ "$(tr ' ' '\n' <<<"$line" | grep . | sort | tr '\n' ' ')" == "$want" ]] || okb=0
done <<<"$blocks"
[[ $n -eq 2 && $okb -eq 1 ]] && ok "$wf paths = inputs" || bad "$wf paths differ from inputs: want $want"
# the retired layers stay retired
left=$(git grep -n -I -E 'CODE_TOKEN|CODE_REPO|cfb-prepare|cfb-run\b|SERVICE_CMD|CFB_PREPARE_COMMANDS|CFB_STANDALONE|Dockerfile\.(cpu|render)|rootfs-(cpu|cuda)' -- . ':!tests/static.sh' ':!tests/run.sh' ':!README.md' || true)
[[ -z "$left" ]] && ok "no code-fetch or CPU-image leftovers" || { bad "leftovers:"; echo "$left" | head -5; }
# the handler never prints or saves its input as a whole
if grep -nE 'print\([^)]*\b(job|inp|out|raw_out|spec_in)\b|json\.dump\((job|inp)\b|log(ging)?\.' rootfs/opt/cfb/handler/handler.py; then
    bad "handler.py may print, log or save its input"
else ok "handler.py prints and saves no input object"; fi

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
