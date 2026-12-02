#!/usr/bin/env bash
# Tests for the CUDA render image (Dockerfile target "render"), no GPU: ./tests/run-render.sh [IMAGE]
set -uo pipefail
RIMG=${1:-cf-blender-5.2.5-vast-cuda-mini-render:local}
pass=0 fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
run() { docker run --rm --platform linux/amd64 "$@"; }

v=$(run "$RIMG" blender --version 2>/dev/null | head -1)
[[ "$v" == "Blender 5.2"* ]] && ok "blender: $v" || bad "blender --version: $v"
[[ "$(run --entrypoint bash "$RIMG" -c 'echo $CFB_DEFAULT_CMD')" == cfb-render ]] && ok "default command is cfb-render" || bad "CFB_DEFAULT_CMD"

echo "== render job (CPU)"
d=$(mktemp -d)
cat >"$d/spec.json" <<'JSON'
{"engine": "CYCLES", "device": "CPU", "resolution": [48, 32], "samples": 2,
 "frame_start": 1, "frame_end": 2, "output": {"path": "frames/f_####", "format": "PNG"}}
JSON
run -v "$d:/job" "$RIMG" blender -b --factory-startup -noaudio --python-expr \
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
