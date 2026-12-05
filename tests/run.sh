#!/usr/bin/env bash
# Container tests for the render image that need no GPU: ./tests/run.sh [IMAGE]
# Uses the network for two public images (motoserver/moto: a local S3 standing in for R2; the
# image itself serves test files). Nothing paid, nothing outside this machine is written.
set -uo pipefail
cd "$(dirname "$0")/.."
IMG=${1:-cf-blender-5.2.5-render:local}
SECRET=cfbSECRET$RANDOM$RANDOM      # stands in for a link signature and the credential
pass=0 fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
# Light on the machine it runs on: 4 containers in all (worker, s3, boot, job), each capped.
# The one-shot checks run with docker exec in ONE worker container started through the image's
# entrypoint, so cfb-entry's dispatch (--blend -> cfb-render, CMD -> exec) is still what runs.
LIMITS=(--cpus "${CFB_TEST_CPUS:-2}" --memory "${CFB_TEST_MEM:-3g}")
d=$(mktemp -d); net=cfb-test-net-$$; srv=cfb-test-srv-$$; s3=cfb-test-s3-$$
# run [-v X]... [--entrypoint E] IMAGE ARGS...: like docker run --rm, but in the worker ($srv).
# -v is ignored: the worker already mounts $d/job at /job.
run() {
    local ep=/opt/cfb/bin/cfb-entry
    while [[ $# -gt 0 ]]; do
        case "$1" in -v) shift 2 ;; --entrypoint) ep=$2; shift 2 ;; "$IMG") shift; break ;; *) echo "run: unexpected $1" >&2; return 2 ;; esac
    done
    docker exec "$srv" "$ep" "$@"
}
cleanup() { docker rm -f -v "$srv" "$s3" cfb-test-boot-$$ cfb-test-job-$$ >/dev/null 2>&1; docker network rm "$net" >/dev/null 2>&1; rm -rf "$d"; }
trap cleanup EXIT
mkdir -p "$d/srv" "$d/job"
docker network create "$net" >/dev/null
docker run -d --platform linux/amd64 "${LIMITS[@]}" --name "$srv" --network "$net" -v "$d/srv:/srv:ro" -v "$d/job:/job" \
    "$IMG" sleep infinity >/dev/null || { echo "FAIL  worker container did not start"; exit 1; }
lock_check() {  # the venv's versions equal requirements-base.lock
    local want have
    want=$(grep -v '^#' requirements-base.lock | grep . | tr 'A-Z' 'a-z' | sort)
    have=$(run --entrypoint /venv/main/bin/python "$IMG" -m pip list --format=freeze 2>/dev/null \
           | tr 'A-Z' 'a-z' | grep -F -f <(sed 's/==.*/==/' <<<"$want") | sort)
    [[ "$want" == "$have" ]] && ok "venv libraries equal requirements-base.lock ($(wc -l <<<"$want" | tr -d ' ') pins)" \
        || { bad "venv libraries differ from requirements-base.lock"; diff <(echo "$want") <(echo "$have"); }
}

echo "== blender, python, ffmpeg, handler"
v=$(run "$IMG" blender --version 2>/dev/null | head -1)
[[ "$v" == "Blender 5.2"* ]] && ok "blender: $v" || bad "blender --version: $v"
p=$(run "$IMG" python3 -c 'import sys,numpy,PIL,requests,boto3,yaml,zstandard,handler; assert callable(handler.handler); print(sys.version.split()[0])')
[[ "$p" == 3.11.* ]] && ok "python3 $p (the agent's) imports the handler and its libs" || bad "venv python / handler: $p"
run "$IMG" ffmpeg -hide_banner -version >/dev/null && ok "ffmpeg" || bad "ffmpeg"
lock_check
id=$(run "$IMG" bash -c 'echo "$BLENDER_VERSION|$BLENDER_SHA256|$IMAGE_TAG|$BUILD_COMMIT|$BUILD_UTC|$NVIDIA_DRIVER_CAPABILITIES"')
[[ "$id" == 5.2.5\|6a93f1316ea7*\|cf-blender-5.2.5-render:sha-*\|*\|20*\|compute,utility,graphics ]] && ok "identity ENV: $id" || bad "identity ENV: $id"
out=$(run "$IMG" blender -b --factory-startup -noaudio --python /opt/blender-setup/gpu.py 2>&1); rc=$?
[[ $rc -ne 0 ]] && grep -q 'gpu.py\] FAILED' <<<"$out" && ok "gpu.py fails loudly without a GPU" || bad "gpu.py without GPU (rc $rc)"
left=$(run "$IMG" bash -c 'ls /opt/cfb/bin; env' | grep -E 'cfb-prepare|cfb-run|cfb-git-askpass|CFB_CODE_DIR|CFB_DEFAULT_CMD|CFB_STATE_DIR' || true)
[[ -z "$left" ]] && ok "no code-fetch layer left" || bad "code-fetch leftovers: $left"

echo "== self-test on CPU (no GPU here)"
out=$(run "$IMG" cfb-selftest --allow-cpu --size 32 --samples 2 --video-frames 4 2>&1)
grep -q 'PASS: Cycles CPU' <<<"$out" && grep -q '"video_bytes": [1-9]' <<<"$out" && ok "selftest CPU fallback incl. EEVEE still + video" \
    || { bad "selftest"; echo "$out" | tail -20; }
out=$(run "$IMG" cfb-selftest --size 32 --samples 2 --video-frames 4 2>&1); rc=$?
[[ $rc -ne 0 ]] && grep -q 'FAIL' <<<"$out" && ok "selftest fails without GPU" || bad "selftest without GPU should fail (rc $rc)"

docker exec -d "$srv" python3 -m http.server 8000 --directory /srv
docker run -d --memory 512m --name "$s3" --network "$net" motoserver/moto:latest >/dev/null

echo "== Vast boot (no command): minimal services, PROVISIONING_SCRIPT can import the handler"
cat >"$d/srv/provision.sh" <<'SH'
#!/bin/bash
# what VMW's provisioning does: python3 (from the boot's PATH) runs an agent that imports the handler
python3 -c 'import handler, requests, boto3, zstandard; print("handler-importable", __import__("sys").executable)' >/tmp/provisioned 2>&1
SH
c=cfb-test-boot-$$
PC='localhost:1111:11111:/:Instance Portal|localhost:8080:18080:/:Jupyter|localhost:8384:18384:/:Syncthing|localhost:6006:16006:/:Tensorboard'
docker run -d --platform linux/amd64 "${LIMITS[@]}" --name "$c" --network "$net" -e CFB_MINIMAL_SERVICES=1 -e PORTAL_CONFIG="$PC" \
    -e VAST_TCP_PORT_8080=8080 -e PROVISIONING_SCRIPT="http://$srv:8000/provision.sh" "$IMG" >/dev/null
for _ in $(seq 1 60); do docker exec "$c" test -f /tmp/provisioned 2>/dev/null && break; sleep 2; done
grep -q handler-importable <<<"$(docker exec "$c" cat /tmp/provisioned 2>&1)" && ok "boot ran PROVISIONING_SCRIPT; its python3 imports the handler" \
    || { bad "PROVISIONING_SCRIPT / handler import"; docker exec "$c" cat /tmp/provisioned 2>&1 | tail -3; docker logs "$c" 2>&1 | tail -15; }
sleep 5
progs=$(docker exec "$c" bash -c "supervisorctl status | awk '{print \$1}' | sort | tr '\n' ' '")
[[ "$progs" == "cron " ]] && ok "minimal: supervisor runs only cron" || bad "minimal: programs '$progs'"
docker exec "$c" bash -c 'source /opt/cfb/lib/cfb-lib.sh; cfb_minimal_services 0; ls /etc/supervisor/conf.d' | grep -q '^jupyter.conf$' \
    && ok "minimal off again restores the services' conf files" || bad "minimal restore"
docker rm -f -v "$c" >/dev/null

echo "== render job (cfb-render, CPU)"
cat >"$d/job/spec.json" <<'JSON'
{"engine": "CYCLES", "device": "CPU", "resolution": [48, 32], "samples": 2,
 "frame_start": 1, "frame_end": 2, "output": {"path": "frames/f_####", "format": "PNG"}}
JSON
run -v "$d/job:/job" "$IMG" blender -b --factory-startup -noaudio --python-expr \
    'import bpy; bpy.ops.wm.save_as_mainfile(filepath="/job/scene.blend"); bpy.ops.wm.save_as_mainfile(filepath="/job/scene_z.blend", compress=True)' >/dev/null 2>&1
run -v "$d/job:/job" "$IMG" --blend /job/scene.blend --spec /job/spec.json --output-dir /job/out >"$d/log" 2>&1; rc=$?
[[ $rc -eq 0 && -f "$d/job/out/frames/f_0001.png" && -f "$d/job/out/frames/f_0002.png" && -f "$d/job/out/render_result.json" ]] \
    && ok "cfb-render: 2 frames + render_result.json" || { bad "render job (rc $rc)"; tail -20 "$d/log"; }
sed 's/"frame_end": 2/"frame_end": 0/' "$d/job/spec.json" >"$d/job/spec_bad.json"
out=$(run -v "$d/job:/job" "$IMG" --blend /job/scene.blend --spec /job/spec_bad.json --output-dir /job/outb 2>&1); rc=$?
[[ $rc -eq 3 ]] && grep -q 'REFUSED: bad frame range' <<<"$out" && ok "bad frame range: refused (exit 3)" || bad "bad frame range (rc $rc)"
sed 's/"device": "CPU"/"device": "auto"/' "$d/job/spec.json" >"$d/job/spec_auto.json"
out=$(run -v "$d/job:/job" "$IMG" --blend /job/scene.blend --spec /job/spec_auto.json --output-dir /job/out2 2>&1); rc=$?
[[ $rc -eq 2 ]] && grep -q 'no OptiX or CUDA device found' <<<"$out" && ok "no silent CPU fallback (exit 2, not a refusal)" || bad "render auto without GPU (rc $rc)"
cat >"$d/job/spec_video.json" <<'JSON'
{"engine": "BLENDER_EEVEE", "resolution": [64, 48], "samples": 4, "frame_start": 1, "frame_end": 4,
 "output": {"path": "video/preview", "format": "FFMPEG", "ffmpeg": {"codec": "H264", "fps": 24}}}
JSON
run -v "$d/job:/job" "$IMG" --blend /job/scene.blend --spec /job/spec_video.json --output-dir /job/out3 >"$d/log3" 2>&1; rc=$?
ls "$d"/job/out3/video/preview*.mp4 >/dev/null 2>&1 && [[ $rc -eq 0 ]] && ok "EEVEE preview video" || { bad "render EEVEE video (rc $rc)"; tail -15 "$d/log3"; }
sed 's/"samples": 2,/"samples": 2, "blender_version": "5.1",/' "$d/job/spec.json" >"$d/job/spec_v.json"
out=$(run -v "$d/job:/job" "$IMG" --blend /job/scene.blend --spec /job/spec_v.json --output-dir /job/outv 2>&1); rc=$?
[[ $rc -eq 3 ]] && grep -q 'saved by Blender 5.2; this job needs 5.1' <<<"$out" && ok "blender_version mismatch: refused after load" || bad "version mismatch in render_job (rc $rc)"

cat >"$d/job/spec_vbad.json" <<'JSON'
{"engine": "BLENDER_EEVEE", "resolution": [64, 48], "samples": 1, "frame_start": 1, "frame_end": 2,
 "output": {"path": "v/x", "format": "FFMPEG"}, "video": {"path": "x.mp4"}}
JSON
out=$(run -v "$d/job:/job" "$IMG" --blend /job/scene.blend --spec /job/spec_vbad.json --output-dir /job/outvb 2>&1); rc=$?
[[ $rc -eq 3 ]] && grep -q 'video needs an image output' <<<"$out" && ok "video next to an FFMPEG output: refused" || bad "video + FFMPEG (rc $rc)"
sed 's/"engine": "CYCLES"/"engine": "CYCLE"/' "$d/job/spec.json" >"$d/job/spec_eng.json"
out=$(run -v "$d/job:/job" "$IMG" --blend /job/scene.blend --spec /job/spec_eng.json --output-dir /job/oute 2>&1); rc=$?
[[ $rc -eq 3 ]] && grep -q 'REFUSED: bad spec' <<<"$out" && ok "unknown engine: refused (exit 3), not a crash" || bad "unknown engine (rc $rc): $(grep -E 'REFUSED|FAILED' <<<"$out")"

echo "== walk"
cat >"$d/job/walk.json" <<'JSON'
{"version": 1, "fps": 10, "keys": [
  {"t": 0, "position": [0, -8, 1.6], "target": [0, 0, 1], "lens": 30},
  {"t": 1, "position": [4, -6, 1.6], "target": [0, 0, 1], "lens": 40},
  {"t": 2, "position": [8, 0, 2.0], "target": [0, 0, 1], "lens": 50}]}
JSON
out=$(run -v "$d/job:/job" "$IMG" blender -b --factory-startup -noaudio --python-exit-code 1 --python-expr '
import sys, math; sys.path.insert(0, "/opt/cfb/lib")
import bpy, cfb_walk
from mathutils import Vector
w = cfb_walk.load("/job/walk.json", "/job")
for k in w["keys"]:
    p, r, lens = cfb_walk.pose(w, k["t"])
    assert (p - k["position"]).length < 1e-6 and abs(lens - k["lens"]) < 1e-6, (p, lens)
    fwd = r @ Vector((0, 0, -1)); want = (k["target"] - p).normalized()
    assert (fwd - want).length < 1e-5, (fwd, want)
p, r, lens = cfb_walk.pose(w, 0.5); assert abs(lens - 35) < 1e-6
w2 = cfb_walk.load({"keys": [{"t": 0, "position": [0, 0, 0], "rotation": [90, 0, 0], "lens": 50}, {"t": 2, "position": [2, 4, 0], "rotation": [90, 0, 90], "lens": 50}]}, "/")
p, r, _ = cfb_walk.pose(w2, 1.0); assert (p - Vector((1, 2, 0))).length < 1e-6, p
assert abs(r.to_euler().z - math.radians(45)) < 1e-4, r.to_euler()
assert cfb_walk.last_frame(w, bpy.context.scene) == 21
for bad in ({"keys": [{"t": 0, "position": [0,0,0], "target": [1,0,0], "rotation": [0,0,0], "lens": 50}, {"t": 1, "position": [0,0,0], "target": [1,0,0], "lens": 50}]},
            {"keys": [{"t": 0, "position": [0,0,0], "target": [1,0,0], "lens": 50}, {"t": float("nan"), "position": [0,0,0], "target": [1,0,0], "lens": 50}]},
            {"keys": [{"t": 0, "position": [0,0,0], "target": [1,0,0], "lens": 50}, {"t": float("inf"), "position": [0,0,0], "target": [1,0,0], "lens": 50}]},
            {"keys": [{"t": 1, "position": [0,0,0], "target": [1,0,0], "lens": 50}, {"t": 1, "position": [0,0,0], "target": [1,0,0], "lens": 50}]},
            {"keys": [{"t": 0, "position": [0,0,0], "target": [1,0,0], "lens": 50}]}):
    try: cfb_walk.load(bad, "/"); raise SystemExit("bad walk accepted")
    except cfb_walk.WalkError: pass
print("WALK-MATH-OK")' 2>&1)
grep -q WALK-MATH-OK <<<"$out" && ok "walk math: keys hit exactly, targets looked at, slerp, Catmull-Rom midpoint, bad walks refused" \
    || { bad "walk math"; echo "$out" | grep -v '^Blender\|^Read' | tail -12; }
cat >"$d/job/spec_walk.json" <<'JSON'
{"engine": "CYCLES", "device": "CPU", "resolution": [48, 32], "samples": 1, "walk": "walk.json",
 "frame_start": 5, "frame_end": 7, "output": {"path": "walk/f_####", "format": "PNG"}}
JSON
run -v "$d/job:/job" "$IMG" --blend /job/scene.blend --spec /job/spec_walk.json --output-dir /job/outw >"$d/logw" 2>&1; rc=$?
[[ $rc -eq 0 && -f "$d/job/outw/walk/f_0005.png" && -f "$d/job/outw/walk/f_0007.png" && ! -f "$d/job/outw/walk/f_0004.png" ]] \
    && grep -q '"walk"' "$d/job/outw/render_result.json" && ok "walk chunk: frames 5-7 rendered from the walk camera" || { bad "walk chunk (rc $rc)"; tail -15 "$d/logw"; }
sed 's/"frame_end": 7/"frame_end": 30/' "$d/job/spec_walk.json" >"$d/job/spec_walk_bad.json"
out=$(run -v "$d/job:/job" "$IMG" --blend /job/scene.blend --spec /job/spec_walk_bad.json --output-dir /job/outwb 2>&1); rc=$?
[[ $rc -eq 3 ]] && grep -q 'outside the walk (frames 1-21)' <<<"$out" && ok "walk: a chunk past the walk's end is refused" || bad "walk range (rc $rc)"
cat >"$d/job/spec_walk_video.json" <<'JSON'
{"engine": "BLENDER_EEVEE", "resolution": [64, 48], "samples": 2, "walk": "walk.json",
 "output": {"path": "walkvideo/walk", "format": "FFMPEG", "ffmpeg": {"codec": "H264"}}}
JSON
run -v "$d/job:/job" "$IMG" --blend /job/scene.blend --spec /job/spec_walk_video.json --output-dir /job/outwv >"$d/logwv" 2>&1; rc=$?
ls "$d"/job/outwv/walkvideo/walk*.mp4 >/dev/null 2>&1 && [[ $rc -eq 0 ]] && grep -q '"frames": \[\s*1,\s*21' <(tr -d '\n' <"$d/job/outwv/render_result.json") \
    && ok "walk video: whole walk (frames 1-21) by default" || { bad "walk video (rc $rc)"; tail -15 "$d/logwv"; }

echo "== VMW handler, end to end (local S3, files served over http, fake signed links)"
cp "$d/job/scene.blend" "$d/srv/scene.blend"; cp "$d/job/scene_z.blend" "$d/srv/scene_z.blend"; cp "$d/job/walk.json" "$d/srv/walk.json"
printf 'BLENDER17-01v0501' >"$d/srv/old.blend"; head -c 4096 /dev/zero >>"$d/srv/old.blend"
cat >"$d/job/run_handler.py" <<'PY'
import json, os, sys, time, types, boto3, hashlib
from botocore.config import Config
from botocore.exceptions import ClientError
events = []   # what VMW's agent would receive: runpod.serverless.progress_update
rp, rs = types.ModuleType("runpod"), types.ModuleType("runpod.serverless")
rs.progress_update = lambda job, data: events.append(data)
rp.serverless = rs; sys.modules["runpod"], sys.modules["runpod.serverless"] = rp, rs
import handler
handler.Progress.THROTTLE_S = 0   # every update, so the test sees the sample lines
cfg = json.load(open("/job/cfg.json"))
ep, secret = cfg["endpoint"], cfg["secret"]
admin = boto3.client("s3", endpoint_url=ep, aws_access_key_id="admin", aws_secret_access_key="admin", region_name="us-east-1")
try: admin.create_bucket(Bucket="cf-working")
except Exception: pass
def job(blend, walk=True, attempt=7):   # attempt at the job's top level, as Pilot sends it
    inp = {"blend": f"{cfg['srv']}/{blend}?X-Amz-Signature={secret}",
           "spec": {"engine": "CYCLES", "device": "CPU", "resolution": [48, 32], "samples": 1, "frame_start": 2, "frame_end": 3,
                    "output": {"path": "frames/f_####", "format": "PNG"}, "video": {"path": "walk.mp4", "crf": 20}},
           "output": {"prefix": "cf/org/app/2026/12/03/req1/", "bucket": "cf-working", "endpoint": ep,
                      "access_key_id": "AK" + secret, "secret_access_key": "SK" + secret, "session_token": "ST" + secret}}
    if walk: inp["walk"] = f"{cfg['srv']}/walk.json?X-Amz-Signature={secret}"
    j = {"id": "req1", "input": inp}
    if attempt: j["attempt"] = attempt; inp["attempt"] = 99   # job["attempt"] must win
    return j
out = {}
# streaming: a frame's upload is queued while Blender is still rendering (not after it exits).
# Timestamps, not stored-file counts: on a fast machine the render can end before an upload completes.
marks = {"submit": [], "render_end": None}
_submit, _render = handler.Uploader.submit, handler.render
def submit_(self, path):
    if "/frames/" in path: marks["submit"].append(time.monotonic())
    return _submit(self, path)
def render_(*a, **k):
    try: return _render(*a, **k)
    finally: marks["render_end"] = marks["render_end"] or time.monotonic()
handler.Uploader.submit, handler.render = submit_, render_
r = handler.handler(job("scene.blend")); out["ok"] = r
handler.Uploader.submit, handler.render = _submit, _render
if r.get("status") == "ok":
    out["checks"] = []
    for f in r["files"]:
        body = admin.get_object(Bucket="cf-working", Key=f["key"])["Body"].read()
        out["checks"].append(hashlib.sha256(body).hexdigest() == f["sha256"] and len(body) == f["bytes"])
out["streamed"] = bool(marks["submit"]) and marks["render_end"] is not None and marks["submit"][0] < marks["render_end"]
vid = next((f for f in r.get("files", []) if f["name"].endswith(".mp4")), None)
if vid:
    open("/tmp/v.mp4", "wb").write(admin.get_object(Bucket="cf-working", Key=vid["key"])["Body"].read())
    import subprocess
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                            "stream=codec_name,pix_fmt,nb_frames,r_frame_rate", "-of", "json", "/tmp/v.mp4"], capture_output=True, text=True).stdout
    head = open("/tmp/v.mp4", "rb").read(4096)
    out["video"] = {"file": {k: vid.get(k) for k in ("name", "video_seconds", "video_frames", "video_fps")},
                    "probe": json.loads(probe)["streams"][0], "faststart": head.find(b"moov") != -1 and head.find(b"moov") < head.find(b"mdat") if b"mdat" in head else head.find(b"moov") != -1,
                    "persistent": r["render"].get("persistent_data")}
phases = [e["phase"] for e in events]
out["progress"] = {
    "all_have_message": all(isinstance(e.get("message"), str) and e["message"] and "phase" in e for e in events),
    "order": [p for i, p in enumerate(phases) if i == 0 or phases[i - 1] != p],
    "sample_seen": any(e.get("sample") and e.get("samples") for e in events),
    "totals": any(e.get("frames_total") == 2 and "percent" in e for e in events),
    "download_pct": any(e.get("phase") == "download" and e.get("percent") == 100 for e in events),
    "clean": not any(s in json.dumps(events) for s in ("http", "/tmp", secret, "cfb-job")),
    "example": next((e["message"] for e in events if e.get("phase") == "render" and e.get("s_per_frame")), None)}
# a reused container: something a crashed earlier job left behind must not survive the next call
import subprocess as sp_
os.makedirs("/tmp/cfb-job-stale/out", exist_ok=True)
stray = sp_.Popen(["sleep", "300"], start_new_session=True)
handler._STATE["pgid"] = stray.pid
r2 = handler.handler(job("scene.blend", attempt=2))
stray_gone = stray.poll() is not None or (stray.wait(timeout=5) is not None)
out["reuse"] = {"reset": r2.get("reset"), "stray_gone": stray_gone, "stale_dir_gone": not os.path.exists("/tmp/cfb-job-stale"),
                "job_index": [r.get("job_index"), r2.get("job_index")]}
out["same_keys"] = r2.get("status") == "ok" and [f["key"] for f in r2["files"]] == [f["key"] for f in r["files"]] and r2["attempt"] == 2
j = job("scene.blend", walk=False); del j["input"]["output"]["session_token"]
out["nosession"] = handler.handler(j)
class Expired:
    def upload_file(self, *a, **k):
        raise ClientError({"Error": {"Code": "ExpiredToken", "Message": "The provided token has expired."}}, "PutObject")
real = handler.s3_client; handler.s3_client = lambda o: Expired()
out["expired"] = handler.handler(job("scene.blend", walk=False))
handler.s3_client = real
jg = job("scene.blend", walk=False); jg["input"]["spec"] = dict(jg["input"]["spec"], device="auto")   # no GPU here
out["gpu"] = handler.handler(jg)
keys = ("status", "output", "files", "reuse", "job_index", "reset_ms")
out["contract"] = {k: all(x in res for x in keys) for k, res in (("ok", r), ("refused", out["nosession"]), ("error", out["expired"]))}
out["contract"]["elapsed_everywhere"] = all("elapsed_s" in e and "percent" in e for e in events if e.get("phase") in ("download", "upload", "done"))
handler.s3_client = real
out["zstd"] = handler.handler(job("scene_z.blend", walk=False, attempt=8))["status"]
# Blender killed by a signal mid-render (what an out-of-memory kill looks like): error, reuse false,
# and the frames stored before the kill are listed. Slow CPU frames, so the kill lands mid-render.
import threading, signal
jk = job("scene.blend", walk=False, attempt=1); jk["input"]["output"]["prefix"] = "cf/kill/"
jk["input"]["spec"] = {"engine": "CYCLES", "device": "CPU", "resolution": [320, 240], "samples": 256, "frame_start": 1, "frame_end": 8,
                       "output": {"path": "frames/f_####", "format": "PNG"}}
kres, kinfo = {}, {"killed": False}
th = threading.Thread(target=lambda: kres.update(handler.handler(jk))); th.start()
deadline = time.monotonic() + 240
while th.is_alive() and time.monotonic() < deadline:
    stored = admin.list_objects_v2(Bucket="cf-working", Prefix="cf/kill/").get("KeyCount", 0)
    if stored >= 1 and handler._STATE["pgid"]:
        os.kill(handler._STATE["pgid"], signal.SIGKILL); kinfo["killed"] = True; break   # cfb-render exec'd blender: same pid
    time.sleep(0.2)
th.join(timeout=120)
out["sigkill"] = {"killed": kinfo["killed"], "status": kres.get("status"), "reuse": kres.get("reuse"),
                  "files": [f["name"] for f in kres.get("files", [])], "error": kres.get("error")}
out["old"] = handler.handler(job("old.blend", walk=False))
out["missing"] = handler.handler(job("nope.blend", walk=False))
os.environ["CFB_MULTIPART_THRESHOLD"] = os.environ["CFB_MULTIPART_PART"] = str(5 * 1024 * 1024)
os.makedirs("/tmp/big/sub", exist_ok=True)
open("/tmp/big/sub/big.bin", "wb").write(os.urandom(12 * 1024 * 1024))
c = handler.s3_client({"endpoint": ep, "access_key_id": "a", "secret_access_key": "b"})
files = handler.upload_dir(c, "cf-working", "cf/mp/attempt-1/", "/tmp/big")
etag = admin.head_object(Bucket="cf-working", Key="cf/mp/attempt-1/sub/big.bin")["ETag"]
out["multipart"] = {"flag": files[0]["multipart"], "etag_parts": etag.strip('"').split("-")[-1] if "-" in etag else None}
left = sp_.run("ps -eo comm | grep -E '^(blender|ffmpeg|cfb-render)$' || true", shell=True, capture_output=True, text=True).stdout.split()
out["reuse"]["after_all"] = {"jobs": handler._STATE["jobs"], "processes_left": left,
                             "work_dirs_left": [n for n in os.listdir("/tmp") if n.startswith(("cfb-job-", "cfb-encode-"))]}
print("HANDLER-RESULT " + json.dumps(out))
PY
printf '{"endpoint": "http://%s:5000", "srv": "http://%s:8000", "secret": "%s"}' "$s3" "$srv" "$SECRET" >"$d/job/cfg.json"
c=cfb-test-job-$$
docker run --platform linux/amd64 "${LIMITS[@]}" --name "$c" --network "$net" -e CFB_HANDLER_ALLOW_HTTP=1 -e PILOT_TOKEN="PT$SECRET" \
    -v "$d/job/run_handler.py:/opt/run_handler.py:ro" -v "$d/job/cfg.json:/job/cfg.json:ro" \
    --entrypoint python3 "$IMG" /opt/run_handler.py >"$d/logh" 2>&1; rc=$?
res=$(sed -n 's/^HANDLER-RESULT //p' "$d/logh")
q() { python3 -c 'import json,sys; r=json.loads(sys.argv[1]); print(eval(sys.argv[2]))' "$res" "$1" 2>/dev/null; }
[[ $rc -eq 0 && "$(q 'r["ok"]["status"]')" == ok ]] && ok "handler: ok" || { bad "handler run (rc $rc): $(q 'r["ok"]')"; tail -25 "$d/logh"; }
[[ "$(q 'sorted(f["name"] for f in r["ok"]["files"])')" == "['frames/f_0002.png', 'frames/f_0003.png', 'render_result.json', 'walk_0002-0003.mp4']" ]] \
    && [[ "$(q '[f["key"] for f in r["ok"]["files"]][0]')" == cf/org/app/2026/12/03/req1/frames/f_0002.png && "$(q 'r["ok"]["attempt"]')" == 7 ]] \
    && ok "handler: keys are <prefix><output path>; attempt 7 (job[\"attempt\"]) only in the report" || bad "handler files: $(q '[f["key"] for f in r["ok"]["files"]]') attempt $(q 'r["ok"].get("attempt")')"
[[ "$(q 'r["reuse"]["stray_gone"] and r["reuse"]["stale_dir_gone"] and r["reuse"]["reset"]["killed"] == 1 and r["reuse"]["job_index"] == [1, 2]')" == True \
   && "$(q 'r["reuse"]["after_all"]["processes_left"] == [] and r["reuse"]["after_all"]["work_dirs_left"] == [] and r["reuse"]["after_all"]["jobs"] >= 6')" == True ]] \
    && ok "reuse: many jobs in one process; reset stops a leftover process and removes stale work ($(q 'r["reuse"]["reset"]["ms"]') ms); nothing left after the last job" \
    || bad "reuse: $(q 'r["reuse"]')"
[[ "$(q 'all(r["contract"].values()) and r["ok"]["reuse"] == {"ok": True} and r["expired"]["reuse"] == {"ok": True}')" == True \
   && "$(q 'r["gpu"]["status"] == "error" and r["gpu"]["reuse"]["ok"] is False')" == True ]] \
    && ok "contract v1: status/output/files/reuse/job_index/reset_ms in every result; a lost GPU says reuse false ($(q 'r["gpu"]["reuse"]["reason"]'))" \
    || bad "contract: $(q 'r["contract"]') gpu $(q 'r["gpu"].get("reuse")') ok $(q 'r["ok"].get("reuse")')"
[[ "$(q 'r["sigkill"]["killed"] and r["sigkill"]["status"] == "error" and r["sigkill"]["reuse"]["ok"] is False and "signal 9" in r["sigkill"]["reuse"]["reason"] and len(r["sigkill"]["files"]) >= 1')" == True ]] \
    && ok "Blender killed (-9) mid-render: error, reuse false ($(q 'r["sigkill"]["reuse"]["reason"]')), $(q 'len(r["sigkill"]["files"])') stored frame(s) listed" \
    || bad "killed mid-render: $(q 'r["sigkill"]')"
[[ "$(q 'r["same_keys"]')" == True ]] && ok "handler: a rerun (attempt 2) writes the same keys" || bad "deterministic keys"
[[ "$(q 'r["streamed"]')" == True ]] && ok "handler: frame 2's upload started while Blender was still rendering" || bad "streaming upload: $(q 'r["streamed"]')"
[[ "$(q 'r["video"]["file"]')" == "{'name': 'walk_0002-0003.mp4', 'video_seconds': 0.2, 'video_frames': 2, 'video_fps': 10.0}" \
   && "$(q 'r["video"]["probe"]["codec_name"] + " " + r["video"]["probe"]["pix_fmt"] + " " + r["video"]["probe"]["nb_frames"] + " " + r["video"]["probe"]["r_frame_rate"]')" == "h264 yuv420p 2 10/1" \
   && "$(q 'r["video"]["faststart"] and r["video"]["persistent"]')" == True ]] \
    && ok "one job, frames AND a video: walk_0002-0003.mp4 (H.264 yuv420p, 2 frames at the walk's 10 fps, faststart), persistent data on" \
    || bad "frames + video: $(q 'r.get("video")')"
[[ "$(q 'r["progress"]["all_have_message"] and r["progress"]["order"] == ["download", "render", "encode", "upload", "done"] and r["progress"]["sample_seen"] and r["progress"]["totals"] and r["progress"]["download_pct"] and r["progress"]["clean"]')" == True ]] \
    && ok "progress: phases download, render, encode, upload, done; messages, totals, Blender samples; no links or paths ($(q 'r["progress"]["example"]'))" \
    || bad "progress: $(q 'r["progress"]')"
[[ "$(q 'r["nosession"]["status"]')" == refused ]] && ok "handler: output without session_token refused" || bad "no session_token: $(q 'r["nosession"]')"
[[ "$(q 'r["expired"]["status"]')" == error ]] && grep -q 'credential expired' <<<"$(q 'r["expired"]["error"]')" \
    && ok "handler: an expired credential is an error saying so" || bad "expired: $(q 'r["expired"]')"
[[ "$(q 'all(r["checks"]) and len(r["checks"]) == 4')" == True ]] && ok "handler: uploaded bytes match the reported sha256 and size" || bad "handler checksums"
[[ "$(q 'sorted(r["ok"]["timings"])')" == "['download_s', 'render_s', 'total_s', 'upload_after_render_s']" && "$(q 'r["ok"]["render"]["walk"]["frames"]')" == "[2, 3]" ]] \
    && ok "handler: timings, and the walk drove frames 2-3" || bad "handler timings/walk: $(q 'r["ok"]["timings"]') $(q 'r["ok"]["render"].get("walk")')"
[[ "$(q 'r["zstd"]')" == ok ]] && ok "handler: a compressed (zstd) .blend passes the version check" || bad "zstd blend: $(q 'r["zstd"]')"
[[ "$(q 'r["old"]["status"]')" == refused ]] && grep -q 'saved by Blender 5.1; this image runs 5.2' <<<"$(q 'r["old"]["error"]')" \
    && ok "handler: a 5.1 .blend is refused before rendering" || bad "old blend: $(q 'r["old"]')"
[[ "$(q 'r["missing"]["status"]')" == refused ]] && ok "handler: a 404 link is refused (final)" || bad "missing blend: $(q 'r["missing"]')"
[[ "$(q 'r["multipart"]["flag"]')" == True && "$(q 'r["multipart"]["etag_parts"]')" == 3 ]] && ok "upload above the threshold is multipart (3 parts of 5 MiB)" \
    || bad "multipart: $(q 'r["multipart"]')"
# grep -c reads to the end: with -q an early match would SIGPIPE the producer and pipefail would hide it
n_out=$( { cat "$d/logh"; docker logs "$c" 2>&1; } | grep -ac "$SECRET")
[[ "$n_out" == 0 ]] && ok "no link signature or credential in the output" || bad "a secret is in the handler's output ($n_out lines)"
# only what the job changed (docker diff), not the whole 3 GB filesystem: copy each changed leaf path
changed=$(docker diff "$c" | awk '$1 != "D" {print $2}' | grep -vE '^/(job|opt/run_handler\.py)(/|$)' | sort)
n_disk=0
while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    grep -qF -- "$p/" <<<"$changed" && continue   # a directory with changed entries: they are listed too
    n=$(docker cp "$c:$p" - 2>/dev/null | grep -ac "$SECRET"); n_disk=$((n_disk + ${n:-0}))
done <<<"$changed"
[[ "$n_disk" == 0 ]] && ok "no link signature or credential on the container's disk" || bad "a secret is on the container's disk ($n_disk matches)"
docker rm -f -v "$c" >/dev/null

echo; echo "passed $pass, failed $fail"
[[ $fail -eq 0 ]]
