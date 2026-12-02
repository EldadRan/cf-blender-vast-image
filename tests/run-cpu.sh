#!/usr/bin/env bash
# Tests for the CPU image (Dockerfile.cpu), no GPU: ./tests/run-cpu.sh [CPU_IMAGE [CUDA_IMAGE]]
# Uses the network (github.com, pypi). Sends a FAKE token to github.com.
set -uo pipefail
cd "$(dirname "$0")/.."
IMG=${1:-cf-blender-5.2.5-cpu:local}
GPU_IMG=${2:-cf-blender-5.2.5-vast-cuda-mini:local}
FAKE=cfbFAKEtoken$RANDOM$RANDOM
pass=0 fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
run() { docker run --rm --platform linux/amd64 "$@"; }

echo "== same Blender, Python and libraries as the CUDA image"
for k in BLENDER_VERSION BLENDER_SHA256; do
    a=$(sed -n "s/^ARG $k=//p" Dockerfile | head -1); b=$(sed -n "s/^ARG $k=//p" Dockerfile.cpu | head -1)
    [[ -n "$a" && "$a" == "$b" ]] && ok "$k equal in Dockerfile and Dockerfile.cpu ($a)" || bad "$k differs: '$a' vs '$b'"
done
v=$(run "$IMG" blender --version 2>/dev/null | head -1)
[[ "$v" == "Blender 5.2"* ]] && ok "blender: $v" || bad "blender --version: $v"
p=$(run "$IMG" python -c 'import sys,numpy,PIL,requests,boto3,yaml; print(sys.version.split()[0])')
[[ "$p" == 3.11.* ]] && ok "venv python $p with base libs" || bad "venv python: $p"
if docker image inspect "$GPU_IMG" >/dev/null 2>&1; then
    freeze='/venv/main/bin/python -m pip list --format=freeze 2>/dev/null | grep -i -E "^(numpy|pillow|requests|boto3|botocore|pyyaml)==" | sort'
    a=$(run --entrypoint bash "$GPU_IMG" -c "/venv/main/bin/python -V; $freeze"); b=$(run --entrypoint bash "$IMG" -c "/venv/main/bin/python -V; $freeze")
    [[ "$a" == "$b" ]] && ok "venv Python and library versions equal to the CUDA image" || { bad "venv differs from the CUDA image"; diff <(echo "$a") <(echo "$b"); }
fi
for t in ffmpeg git curl jq; do run "$IMG" bash -c "command -v $t" >/dev/null && ok "$t present" || bad "$t missing"; done
run --entrypoint bash "$IMG" -c '! test -e /opt/instance-tools && ! test -e /etc/supervisor && ! command -v nvidia-smi' \
    && ok "no Vast boot, no supervisor, no NVIDIA tools" || bad "GPU/Vast leftovers in the CPU image"

echo "== self-test (CPU: Cycles, OIDN, Workbench, EEVEE on software GL)"
out=$(run "$IMG" cfb-selftest 2>&1); rc=$?
echo "$out" | sed 's/^/    /'
[[ $rc -eq 0 ]] && grep -q 'PASS (CPU)' <<<"$out" && ok "cfb-selftest passes on the CPU" || bad "cfb-selftest (rc $rc)"
grep -q '"software_gl": true' <<<"$out" && ok "EEVEE ran on software OpenGL" || bad "EEVEE software GL not reported"

echo "== start command after fetch + install (Railway style), fake token"
c=cfb-cpu-cmd-$$
docker run --platform linux/amd64 --name "$c" \
    -e CODE_REPO=https://github.com/pypa/sampleproject.git -e CODE_REF=main -e CODE_TOKEN="$FAKE" \
    "$IMG" python -c 'import os, sample; print("cmd-ok cwd=" + os.getcwd() + " token=" + str("CODE_TOKEN" in os.environ))' >/tmp/cfb-cpu-$$.log 2>&1; rc=$?
grep -q 'cmd-ok cwd=/opt/service token=False' /tmp/cfb-cpu-$$.log && [[ $rc -eq 0 ]] \
    && ok "command runs after the install, in the project dir, without the token" || { bad "command mode (rc $rc)"; tail -15 /tmp/cfb-cpu-$$.log; }
st=$(docker cp "$c:/var/lib/cfb/status.json" - | tar -xOf -)
[[ "$st" == *'"state":"running"'* && "$st" == *'"code_commit":"'[0-9a-f]* ]] && ok "status.json: running with commit" || bad "status: $st"
if docker export "$c" | tar -xOf - 2>/dev/null | grep -aq "$FAKE" || docker logs "$c" 2>&1 | grep -q "$FAKE"; then
    bad "TOKEN FOUND on disk or in logs"; else ok "token not on disk or in logs"; fi
docker rm -f "$c" >/dev/null; rm -f /tmp/cfb-cpu-$$.log

out=$(run "$IMG" echo plain-command 2>&1)
[[ "$out" == plain-command ]] && ok "without CODE_* a start command runs directly" || bad "plain command: $out"
out=$(run -e CODE_REPO=https://github.com/cfb-nonexistent-owner/nope.git -e CODE_REF=main -e CODE_TOKEN="$FAKE" "$IMG" echo SHOULD-NOT-RUN 2>&1); rc=$?
[[ $rc -ne 0 ]] && grep -q 'FAILED: git fetch' <<<"$out" && ! grep -q SHOULD-NOT-RUN <<<"$out" \
    && ok "failed fetch: loud, non-zero, command not run" || { bad "failed fetch (rc $rc)"; echo "$out" | tail -5; }
grep -q "$FAKE" <<<"$out" && bad "token printed on failure" || ok "token not printed on failure"

echo "== SERVICE_CMD without a start command (standalone, restarts)"
out=$(run -e CFB_RESTART_DELAY=0 -e SERVICE_CMD='echo svc-ran; exit 0' "$IMG" 2>&1); rc=$?
[[ $rc -eq 0 ]] && grep -q svc-ran <<<"$out" && ok "SERVICE_CMD runs standalone" || { bad "SERVICE_CMD (rc $rc)"; echo "$out" | tail -5; }

echo; echo "passed $pass, failed $fail"
[[ $fail -eq 0 ]]
