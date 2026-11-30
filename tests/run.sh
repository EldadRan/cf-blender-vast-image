#!/usr/bin/env bash
# Container tests that need no GPU: ./tests/run.sh [IMAGE]
# Uses the network (github.com, pypi) but no paid services. Sends a FAKE token to github.com.
set -uo pipefail
IMG=${1:-cf-blender-5.2.5-vast-cuda-mini:local}
RIMG=${2:-cf-blender-5.2.5-vast-cuda-mini-render:local}
FAKE=cfbFAKEtoken$RANDOM$RANDOM
pass=0 fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
run() { docker run --rm --platform linux/amd64 "$@"; }
no_token_in() {  # <container> : the fake token appears nowhere in its filesystem or logs
    local c=$1
    if docker export "$c" | tar -xOf - 2>/dev/null | grep -aq "$FAKE"; then return 1; fi
    if docker logs "$c" 2>&1 | grep -q "$FAKE"; then return 1; fi
    return 0
}

echo "== blender, python, ffmpeg"
v=$(run "$IMG" blender --version 2>/dev/null | head -1)
[[ "$v" == "Blender 5.2"* ]] && ok "blender: $v" || bad "blender --version: $v"
p=$(run "$IMG" python -c 'import sys,numpy,PIL,requests,boto3,yaml; print(sys.version.split()[0])')
[[ "$p" == 3.11.* ]] && ok "venv python $p with base libs" || bad "venv python: $p"
run "$IMG" ffmpeg -hide_banner -version >/dev/null && ok "ffmpeg" || bad "ffmpeg"
id=$(run "$IMG" bash -c 'echo "$BLENDER_VERSION|$BLENDER_SHA256|$IMAGE_TAG|$BUILD_COMMIT|$BUILD_UTC|$NVIDIA_DRIVER_CAPABILITIES"')
[[ "$id" == 5.2.5\|6a93f1316ea7*\|*:sha-*\|*\|20*\|compute,utility,graphics ]] && ok "identity ENV: $id" || bad "identity ENV: $id"
out=$(run "$IMG" blender -b --factory-startup -noaudio --python /opt/blender-setup/gpu.py 2>&1); rc=$?
[[ $rc -ne 0 ]] && grep -q 'gpu.py\] FAILED' <<<"$out" && ok "gpu.py fails loudly without a GPU" || bad "gpu.py without GPU (rc $rc)"

echo "== self-test on CPU (no GPU here)"
out=$(run "$IMG" cfb-selftest --allow-cpu --size 32 --samples 2 --video-frames 4 2>&1)
grep -q 'PASS: Cycles CPU' <<<"$out" && grep -q '"video_bytes": [1-9]' <<<"$out" && ok "selftest CPU fallback incl. EEVEE still + video" \
    || { bad "selftest"; echo "$out" | tail -20; }
out=$(run "$IMG" cfb-selftest --size 32 --samples 2 --video-frames 4 2>&1); rc=$?
[[ $rc -ne 0 ]] && grep -q 'FAIL' <<<"$out" && ok "selftest fails without GPU" || bad "selftest without GPU should fail (rc $rc)"

echo "== git fetch, standalone, public repo with a (fake) token"
c=cfb-test-git-$$
docker run --platform linux/amd64 --name "$c" -e CFB_STANDALONE=1 \
    -e CODE_REPO=https://github.com/pypa/sampleproject.git -e CODE_REF=main -e CODE_TOKEN="$FAKE" \
    -e SERVICE_CMD='python -c "import os,sample; print(\"svc-env-token=\" + str(\"CODE_TOKEN\" in os.environ))"' \
    "$IMG" >/tmp/cfb-test-$$.log 2>&1; rc=$?
[[ $rc -eq 0 ]] && grep -q 'svc-env-token=False' /tmp/cfb-test-$$.log && ok "fetch + install + run, service has no token" \
    || { bad "git standalone (rc $rc)"; tail -20 /tmp/cfb-test-$$.log; }
st=$(docker cp "$c:/var/lib/cfb/status.json" - | tar -xOf -)
grep -q '"state":"exited"' <<<"$st" && grep -q '"code_commit":"[0-9a-f]\{40\}"' <<<"$st" && ok "status: exited with commit" || bad "status: $st"
no_token_in "$c" && ok "token not on disk or in logs (standalone)" || bad "TOKEN FOUND (standalone)"
docker rm -f "$c" >/dev/null

echo "== git fetch with Vast boot (token must not reach /etc/environment)"
c=cfb-test-vast-$$
docker run -d --platform linux/amd64 --name "$c" \
    -e CODE_REPO=https://github.com/pypa/sampleproject.git -e CODE_REF=main -e CODE_TOKEN="$FAKE" \
    -e SERVICE_CMD='python -m http.server 8000' -e SERVICE_PORT=8000 "$IMG" >/dev/null
for _ in $(seq 1 90); do
    st=$(docker exec "$c" cat /var/lib/cfb/status.json 2>/dev/null || true)
    [[ "$st" == *'"state":"running"'* || "$st" == *'"state":"failed"'* ]] && break
    sleep 2
done
[[ "$st" == *'"state":"running"'* ]] && ok "vast boot: service running" || { bad "vast boot status: $st"; docker logs "$c" 2>&1 | tail -30; }
docker exec "$c" grep -q CODE_REPO /etc/environment && ok "vast boot wrote /etc/environment" || bad "/etc/environment not written (test is not meaningful)"
docker exec "$c" grep -q CODE_TOKEN /etc/environment && bad "CODE_TOKEN in /etc/environment" || ok "no CODE_TOKEN in /etc/environment"
no_token_in "$c" && ok "token not on disk or in logs (vast boot)" || bad "TOKEN FOUND (vast boot)"
docker rm -f "$c" >/dev/null

echo "== CFB_MINIMAL_SERVICES=1: Vast boot without its UI/sync services"
c=cfb-test-min-$$
PC='localhost:1111:11111:/:Instance Portal|localhost:8080:18080:/:Jupyter|localhost:8384:18384:/:Syncthing|localhost:6006:16006:/:Tensorboard'
docker run -d --platform linux/amd64 --name "$c" -e CFB_MINIMAL_SERVICES=1 -e PORTAL_CONFIG="$PC" -e VAST_TCP_PORT_8080=8080 \
    -e SERVICE_CMD='sleep infinity' "$IMG" >/dev/null
for _ in $(seq 1 60); do
    docker exec "$c" grep -q '"state":"running"' /var/lib/cfb/status.json 2>/dev/null && break; sleep 2
done
sleep 10
progs=$(docker exec "$c" bash -c "supervisorctl status | awk '{print \$1}' | sort | tr '\n' ' '")
[[ "$progs" == "cfb-service cron " ]] && ok "minimal: supervisor runs only cfb-service and cron" || bad "minimal: programs '$progs'"
docker exec "$c" bash -c 'source /opt/cfb/lib/cfb-lib.sh; cfb_minimal_services 0; ls /etc/supervisor/conf.d' | grep -q '^jupyter.conf$' \
    && ok "minimal off again restores the services' conf files" || bad "minimal restore"
docker rm -f "$c" >/dev/null

echo "== the install step (pip/uv, which runs the project's build hooks) does not see the token"
d=$(mktemp -d)
cat >"$d/uv" <<'SH'
#!/bin/bash
# runs where pip/uv runs the fetched project's build hooks: can anything here find the token?
needle=$(rev <<<"$CFB_TEST_NEEDLE_REV")
seen=False
[[ -n "${CODE_TOKEN:-}" ]] && seen=True
for e in /proc/[0-9]*/environ; do grep -aq -- "$needle" "$e" 2>/dev/null && { seen=True; echo "token in $e"; }; done
echo "install-saw-token=$seen"
exec /usr/local/bin/uv "$@"
SH
chmod +x "$d/uv"
out=$(run -v "$d/uv:/opt/cfb/bin/uv:ro" -e CFB_STANDALONE=1 -e CFB_TEST_NEEDLE_REV="$(rev <<<"$FAKE")" \
      -e CODE_REPO=https://github.com/pypa/sampleproject.git -e CODE_REF=main -e CODE_TOKEN="$FAKE" \
      -e SERVICE_CMD=true "$IMG" 2>&1)
grep -q 'install-saw-token=False' <<<"$out" && ! grep -q 'install-saw-token=True' <<<"$out" \
    && ok "install step: no token in its env or any /proc/*/environ" || { bad "install step and token"; echo "$out" | tail; }
rm -rf "$d"

echo "== a given command does not inherit the token"
out=$(run -e CODE_TOKEN="$FAKE" "$IMG" bash -c 'echo "token-set=${CODE_TOKEN:+yes}"')
[[ "$out" == "token-set=" ]] && ok "command mode drops the token" || bad "command mode: $out"

echo "== git still gets the token (askpass) when the host asks for credentials"
d=$(mktemp -d)
cat >"$d/askpass" <<'SH'
#!/bin/sh
needle=$(echo "$CFB_TEST_NEEDLE_REV" | rev)
case "$1" in Username*) ;; *) [ "$CODE_TOKEN" = "$needle" ] && echo "askpass-got-token=True" >&2 || echo "askpass-got-token=False" >&2 ;; esac
exec /opt/cfb/bin/cfb-git-askpass.real "$@"
SH
chmod +x "$d/askpass"
out=$(run -v "$d/askpass:/opt/cfb/bin/cfb-git-askpass.wrap:ro" -e CFB_STANDALONE=1 -e CFB_TEST_NEEDLE_REV="$(rev <<<"$FAKE")" \
      -e CODE_REPO=https://github.com/cfb-nonexistent-owner/nope.git -e CODE_REF=main -e CODE_TOKEN="$FAKE" -e SERVICE_CMD=true \
      --entrypoint bash "$IMG" -c 'cp /opt/cfb/bin/cfb-git-askpass /opt/cfb/bin/cfb-git-askpass.real && cp /opt/cfb/bin/cfb-git-askpass.wrap /opt/cfb/bin/cfb-git-askpass && exec /opt/cfb/bin/cfb-entry' 2>&1)
grep -q 'askpass-got-token=True' <<<"$out" && ok "token reaches git's askpass" || { bad "askpass did not get the token"; echo "$out" | tail -5; }
rm -rf "$d"

echo "== failures are loud"
out=$(run -e CFB_STANDALONE=1 -e CODE_REPO=https://github.com/cfb-nonexistent-owner/nope.git -e CODE_REF=main \
      -e CODE_TOKEN="$FAKE" -e SERVICE_CMD=true "$IMG" 2>&1); rc=$?
[[ $rc -ne 0 ]] && grep -q 'FAILED: git fetch' <<<"$out" && ok "bad repo fails loudly" || { bad "bad repo (rc $rc)"; echo "$out" | tail; }
grep -q "$FAKE" <<<"$out" && bad "token printed on failure" || ok "token not printed on failure"
out=$(run -e CFB_STANDALONE=1 -e CODE_URL=https://github.com/pypa/sampleproject/archive/refs/heads/main.tar.gz \
      -e CODE_SHA256=0000000000000000000000000000000000000000000000000000000000000000 -e SERVICE_CMD=true "$IMG" 2>&1); rc=$?
[[ $rc -ne 0 ]] && grep -q 'FAILED: sha256 mismatch' <<<"$out" && ok "sha256 mismatch fails loudly" || { bad "sha mismatch (rc $rc)"; echo "$out" | tail; }
out=$(run -e CFB_STANDALONE=1 -e CODE_REPO=https://user:pw@github.com/x/y.git -e CODE_REF=main -e SERVICE_CMD=true "$IMG" 2>&1)
grep -q 'must not contain credentials' <<<"$out" && ok "credentials in URL refused" || bad "credentials in URL: $out"

echo "== restarts: 3, recorded, then failed"
c=cfb-test-restart-$$
docker run --platform linux/amd64 --name "$c" -e CFB_STANDALONE=1 -e CFB_RESTART_DELAY=0 \
    -e SERVICE_CMD='echo crash; exit 3' "$IMG" >/dev/null 2>&1; rc=$?
st=$(docker cp "$c:/var/lib/cfb/status.json" - | tar -xOf -)
n=$(docker logs "$c" 2>&1 | grep -c '^crash')
[[ $rc -eq 3 && $n -eq 4 && "$st" == *'"state":"failed"'* && "$st" == *'"restarts":3'* ]] \
    && ok "1 start + 3 restarts, status failed, restarts 3" || bad "restarts (rc $rc, runs $n): $st"
docker rm -f "$c" >/dev/null

echo "== secrets in a presigned URL are redacted"
out=$(run -e CFB_STANDALONE=1 -e CFB_STATUS_FILE=/tmp/st.json \
      -e CODE_URL="https://github.com/pypa/sampleproject/archive/refs/heads/main.tar.gz?sig=cfbSECRETsig" \
      -e CODE_SHA256=0000000000000000000000000000000000000000000000000000000000000000 -e SERVICE_CMD=true \
      --entrypoint bash "$IMG" -c '/opt/cfb/bin/cfb-entry; cat /tmp/st.json' 2>&1)
grep -q 'sha256 mismatch' <<<"$out" && ! grep -q cfbSECRETsig <<<"$out" && ok "query string kept out of logs and status" || { bad "presigned URL secret shown"; echo "$out" | tail -5; }

echo "== CODE_URL tarball with correct sha256"
url=https://files.pythonhosted.org/packages/source/s/sampleproject/sampleproject-4.0.0.tar.gz
sha=$(curl -fsSL "$url" | shasum -a 256 | cut -d' ' -f1)
out=$(run -e CFB_STANDALONE=1 -e CODE_URL="$url" -e CODE_SHA256="$sha" \
      -e SERVICE_CMD='python -c "import sample; print(\"url-ok\")"' "$IMG" 2>&1); rc=$?
[[ $rc -eq 0 ]] && grep -q url-ok <<<"$out" && ok "url + sha256 + install" || { bad "url install (rc $rc)"; echo "$out" | tail; }

echo "== render job (CPU)"
d=$(mktemp -d)
cat >"$d/spec.json" <<'JSON'
{"engine": "CYCLES", "device": "CPU", "resolution": [48, 32], "samples": 2,
 "frame_start": 1, "frame_end": 2, "output": {"path": "frames/f_####", "format": "PNG"}}
JSON
run -v "$d:/job" "$IMG" blender -b --factory-startup -noaudio --python-expr \
    'import bpy; bpy.ops.wm.save_as_mainfile(filepath="/job/scene.blend")' >/dev/null 2>&1
run -v "$d:/job" "$RIMG" --blend /job/scene.blend --spec /job/spec.json --output-dir /job/out >"$d/log" 2>&1; rc=$?
[[ $rc -eq 0 && -f "$d/out/frames/f_0001.png" && -f "$d/out/frames/f_0002.png" && -f "$d/out/render_result.json" ]] \
    && ok "render target: 2 frames + render_result.json" || { bad "render job (rc $rc)"; tail -20 "$d/log"; }
sed 's/"frame_end": 2/"frame_end": 0/' "$d/spec.json" >"$d/spec_bad.json"
out=$(run -v "$d:/job" "$RIMG" --blend /job/scene.blend --spec /job/spec_bad.json --output-dir /job/outb 2>&1); rc=$?
[[ $rc -ne 0 ]] && grep -q 'bad frame range' <<<"$out" && ok "render job: bad frame range fails" || bad "bad frame range (rc $rc)"
sed 's/"device": "CPU"/"device": "auto"/' "$d/spec.json" >"$d/spec_auto.json"
out=$(run -v "$d:/job" "$RIMG" --blend /job/scene.blend --spec /job/spec_auto.json --output-dir /job/out2 2>&1); rc=$?
[[ $rc -ne 0 ]] && grep -q 'no OptiX or CUDA device found' <<<"$out" && ok "render job: no silent CPU fallback" || bad "render auto without GPU (rc $rc)"
cat >"$d/spec_video.json" <<'JSON'
{"engine": "BLENDER_EEVEE", "resolution": [64, 48], "samples": 4, "frame_start": 1, "frame_end": 4,
 "output": {"path": "video/preview", "format": "FFMPEG", "ffmpeg": {"codec": "H264", "fps": 24}}}
JSON
run -v "$d:/job" "$RIMG" --blend /job/scene.blend --spec /job/spec_video.json --output-dir /job/out3 >"$d/log3" 2>&1; rc=$?
ls "$d"/out3/video/preview*.mp4 >/dev/null 2>&1 && [[ $rc -eq 0 ]] && ok "render job: EEVEE preview video" || { bad "render EEVEE video (rc $rc)"; tail -15 "$d/log3"; }
rm -rf "$d" /tmp/cfb-test-$$.log

echo; echo "passed $pass, failed $fail"
[[ $fail -eq 0 ]]
