"""cfb render job, run inside Blender:
    blender -b scene.blend --python render_job.py -- --spec job.json [--output-dir DIR]

job.json (every field optional except where noted):
{
  "engine": "CYCLES",                 # CYCLES | BLENDER_EEVEE | BLENDER_WORKBENCH
  "device": "auto",                   # Cycles only: auto (OPTIX, then CUDA; fails without a GPU) | OPTIX | CUDA | CPU
  "resolution": [1920, 1080],         # pixels; "resolution_percentage": 100
  "samples": 128,                     # Cycles samples / EEVEE TAA render samples
  "denoise": true,                    # Cycles denoiser on/off
  "frame_start": 1, "frame_end": 1, "frame_step": 1,   # or "frames": [1, 5, 9]
  "camera": "Camera",                 # object name; default: the scene camera
  "scene": "Scene",                   # scene name; default: the active scene
  "walk": {...} | "walk.json",        # a camera walk (below), inline or a file path (relative to the spec)
  "blender_version": "5.2",           # refuse a .blend saved by another Blender major.minor
  "persistent_data": true,           # Cycles keeps the scene between frames (default: on for more than one frame)
  "video": {                          # optional, next to an image "output": the rendered frames also as a video
    "path": "walk.mp4",               # relative to --output-dir; written as walk_<first>-<last>.mp4 (frame numbers, 4 digits)
    "fps": 24, "codec": "H264", "crf": 18},   # fps: the walk's, else the scene's; H.264 yuv420p +faststart
  "output": {
    "path": "out/frame_####",         # relative to --output-dir; #### = frame number
    "format": "PNG",                  # PNG | JPEG | OPEN_EXR | TIFF | WEBP | FFMPEG
    "color_mode": "RGBA",             # BW | RGB | RGBA
    "color_depth": "8",               # "8" | "16" (PNG/TIFF), "16" | "32" (EXR)
    "quality": 90,                    # JPEG / WEBP
    "ffmpeg": {"format": "MPEG4", "codec": "H264", "fps": 24, "crf": "MEDIUM"}
  }
}
Writes <output-dir>/render_result.json listing the files written and the timings.

Walk: see cfb_walk.py (spec.walk; frames default to the whole walk).

Exit codes: 0 all outputs written; 1 some output missing; 2 failure (no GPU, crash);
3 refused: the spec or the .blend is wrong (another host would refuse it too).
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time

import bpy

sys.path.insert(0, "/opt/cfb/lib")
import cfb_gpu  # noqa: E402
import cfb_walk  # noqa: E402


def parse_args():
    argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    p = argparse.ArgumentParser(prog="cfb-render")
    p.add_argument("--spec", required=True, help="path to the JSON job spec")
    p.add_argument("--output-dir", default=os.getcwd())
    return p.parse_args(argv)


def fail(msg):
    print(f"[cfb-render] FAILED: {msg}", file=sys.stderr, flush=True)
    sys.exit(2)


def refuse(msg):
    """The job's input is wrong: final, another host would refuse it too."""
    print(f"[cfb-render] REFUSED: {msg}", file=sys.stderr, flush=True)
    sys.exit(3)


def check_blender_version(wanted):
    """Refuse a .blend saved by another Blender major.minor than `wanted` ("5.2")."""
    saved = tuple(bpy.data.version[:2])
    try:
        want = tuple(int(p) for p in str(wanted).split(".")[:2])
    except ValueError:
        refuse(f"blender_version {wanted!r} is not like '5.2'")
    if saved != want:
        refuse(f"the .blend was saved by Blender {saved[0]}.{saved[1]}; this job needs {want[0]}.{want[1]}")


def pick_device(scene, wanted):
    # no silent CPU fallback: a GPU rental must not render on the CPU unless the spec says "CPU"
    if wanted == "CPU":
        scene.cycles.device = "CPU"
        return "CPU", ["CPU"]
    backend, names = cfb_gpu.enable(None if wanted == "auto" else wanted, scene)
    if backend is None:
        fail(f"no {'OptiX or CUDA' if wanted == 'auto' else wanted} device found; set \"device\": \"CPU\" to render on the CPU")
    return backend, names


_SAMPLE_RE = re.compile(r"Sample (\d+)/(\d+)")


def watch_samples(scene, every_s=2.0):
    """Print "[cfb-render] sample <frame> <n>/<total>" from Blender's render stats (Blender 5 no
    longer prints them in background mode): when the frame changes, or at most every `every_s`."""
    last = {"t": 0.0, "frame": None}

    def on_stats(stats, *_):
        m = _SAMPLE_RE.search(str(stats))
        if not m:
            return
        now, frame = time.monotonic(), scene.frame_current
        if frame != last["frame"] or now - last["t"] >= every_s or m.group(1) == m.group(2):
            last.update(t=now, frame=frame)
            print(f"[cfb-render] sample {frame} {m.group(1)}/{m.group(2)}", flush=True)
    bpy.app.handlers.render_stats.append(on_stats)


def configure_output(scene, out, output_dir):
    img = scene.render.image_settings
    fmt = out.get("format", "PNG").upper()
    img.media_type = "VIDEO" if fmt == "FFMPEG" else ("MULTI_LAYER_IMAGE" if fmt == "OPEN_EXR_MULTILAYER" else "IMAGE")
    img.file_format = fmt
    if "color_mode" in out:
        img.color_mode = out["color_mode"]
    if "color_depth" in out:
        img.color_depth = str(out["color_depth"])
    if "quality" in out:
        img.quality = int(out["quality"])
    if fmt == "FFMPEG":
        ff = scene.render.ffmpeg
        spec = out.get("ffmpeg", {})
        ff.format = spec.get("format", "MPEG4")
        ff.codec = spec.get("codec", "H264")
        ff.constant_rate_factor = spec.get("crf", "MEDIUM")
        if "fps" in spec:
            scene.render.fps = int(spec["fps"])
    path = out.get("path", "frame_####")
    if os.path.isabs(path):
        refuse("output.path must be relative to --output-dir")
    full = os.path.normpath(os.path.join(output_dir, path))
    if not full.startswith(os.path.normpath(output_dir) + os.sep):
        refuse("output.path escapes --output-dir")
    os.makedirs(os.path.dirname(full), exist_ok=True)
    scene.render.filepath = full
    scene.render.use_file_extension = True
    return fmt


def setup(args):
    """Apply the spec to the scene. Returns (scene, fmt, frames, result, output_dir)."""
    try:
        with open(args.spec, encoding="utf-8") as fh:
            spec = json.load(fh)
    except ValueError as exc:
        refuse(f"the spec is not JSON: {exc}")
    if not isinstance(spec, dict):
        refuse("the spec must be a JSON object")
    if "blender_version" in spec:
        check_blender_version(spec["blender_version"])
    try:
        walk = cfb_walk.load(spec["walk"], os.path.dirname(os.path.abspath(args.spec))) if spec.get("walk") is not None else None
    except cfb_walk.WalkError as exc:
        refuse(str(exc))
    output_dir = os.path.abspath(args.output_dir)
    os.makedirs(output_dir, exist_ok=True)

    scene = bpy.data.scenes.get(spec["scene"]) if "scene" in spec else bpy.context.scene
    if scene is None:
        refuse(f"scene {spec['scene']!r} not found")

    engine = spec.get("engine", scene.render.engine)
    scene.render.engine = engine
    result = {"blend": bpy.data.filepath, "scene": scene.name, "engine": engine, "frames": []}

    if engine == "CYCLES":
        backend, devs = pick_device(scene, spec.get("device", "auto"))
        result["backend"], result["devices"] = backend, devs
        if "samples" in spec:
            scene.cycles.samples = int(spec["samples"])
        if "denoise" in spec:
            scene.cycles.use_denoising = bool(spec["denoise"])
    elif engine == "BLENDER_EEVEE" and "samples" in spec:
        scene.eevee.taa_render_samples = int(spec["samples"])

    if "resolution" in spec:
        scene.render.resolution_x, scene.render.resolution_y = (int(v) for v in spec["resolution"])
    scene.render.resolution_percentage = int(spec.get("resolution_percentage", 100))

    if "camera" in spec:
        cam = bpy.data.objects.get(spec["camera"])
        if cam is None or cam.type != "CAMERA":
            refuse(f"camera {spec['camera']!r} not found")
        scene.camera = cam
    if scene.camera is None and walk is None:
        refuse("the scene has no camera; set spec.camera")

    fmt = configure_output(scene, spec.get("output", {}), output_dir)

    if fmt == "FFMPEG" or "frames" not in spec:
        # default: the current frame only; set frame_start/frame_end for a range
        # with a walk: the whole walk unless the spec names the chunk
        start = int(spec.get("frame_start", 1 if walk else scene.frame_current))
        end = int(spec.get("frame_end", cfb_walk.last_frame(walk, scene) if walk and "frame_start" not in spec else start))
        step = int(spec.get("frame_step", 1))
        if end < start or step < 1:
            refuse(f"bad frame range: frame_start {start}, frame_end {end}, frame_step {step}")
        scene.frame_start = start  # may push frame_end up; set frame_end after it
        scene.frame_end = end
        scene.frame_step = step
        frames = list(range(start, end + 1, step))
    else:
        frames = [int(f) for f in spec["frames"]]
        if not frames:
            refuse("spec.frames is empty")
    if walk is not None:
        last = cfb_walk.last_frame(walk, scene)
        if min(frames) < 1 or max(frames) > last:
            refuse(f"frames {min(frames)}-{max(frames)} are outside the walk (frames 1-{last})")
        # every frame of the span plus one on each side: frame_step and motion blur see the path's
        # own motion, and a frame looks the same whichever chunk renders it
        try:
            cfb_walk.apply(scene, walk, range(min(frames) - 1, max(frames) + 2), scene.camera)
        except cfb_walk.WalkError as exc:
            refuse(str(exc))
        result["walk"] = {"keys": len(walk["keys"]), "fps": scene.render.fps / scene.render.fps_base, "frames": [frames[0], frames[-1]]}
    # a static scene where only the camera moves: Cycles keeps it between frames
    persistent = spec.get("persistent_data", len(frames) > 1)
    if not isinstance(persistent, bool):
        refuse("persistent_data must be true or false")
    scene.render.use_persistent_data = persistent
    result["persistent_data"] = persistent
    video = parse_video(spec.get("video"), fmt, frames, scene, output_dir)
    return scene, fmt, frames, result, output_dir, video


def parse_video(v, fmt, frames, scene, output_dir):
    """spec.video -> {"path", "fps", "crf"} or None. The name carries the frame range, so the
    segments of one walk rendered in chunks are named by the spec alone."""
    if v is None:
        return None
    if not isinstance(v, dict):
        refuse("video must be an object")
    if fmt == "FFMPEG":
        refuse("video needs an image output (PNG, JPEG, ...); output.format FFMPEG already makes a video")
    path = v.get("path", "video.mp4")
    if not isinstance(path, str) or not path.endswith(".mp4") or os.path.isabs(path):
        refuse("video.path must be a relative .mp4 path")
    if str(v.get("codec", "H264")).upper() != "H264":
        refuse("video.codec: only H264")
    fps = v.get("fps", scene.render.fps / scene.render.fps_base)
    crf = v.get("crf", 18)
    if isinstance(fps, bool) or not isinstance(fps, (int, float)) or not 1 <= fps <= 240:
        refuse("video.fps must be a number from 1 to 240")
    if isinstance(crf, bool) or not isinstance(crf, int) or not 0 <= crf <= 51:
        refuse("video.crf must be an integer from 0 to 51")
    stem = path[:-4]
    full = os.path.normpath(os.path.join(output_dir, f"{stem}_{min(frames):04d}-{max(frames):04d}.mp4"))
    if not full.startswith(os.path.normpath(output_dir) + os.sep):
        refuse("video.path escapes --output-dir")
    return {"path": full, "fps": float(fps), "crf": crf}


def encode_video(video, frame_paths):
    """The rendered frames, in render order, as H.264 yuv420p +faststart with the image's ffmpeg."""
    print(f"[cfb-render] encode {len(frame_paths)} frames", flush=True)
    t0 = time.perf_counter()
    os.makedirs(os.path.dirname(video["path"]), exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="cfb-encode-") as tmp:
        ext = os.path.splitext(frame_paths[0])[1]
        for i, p in enumerate(frame_paths):   # numbered links: frame_step and frame lists work too
            os.symlink(p, os.path.join(tmp, f"{i:06d}{ext}"))
        if os.path.exists(video["path"]):
            os.remove(video["path"])
        cmd = ["ffmpeg", "-nostdin", "-y", "-hide_banner", "-loglevel", "error",
               "-framerate", f"{video['fps']:g}", "-i", os.path.join(tmp, f"%06d{ext}"),
               "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-c:v", "libx264", "-preset", "medium",
               "-crf", str(video["crf"]), "-pix_fmt", "yuv420p", "-movflags", "+faststart", video["path"]]
        r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0 or not os.path.exists(video["path"]):
        fail("video encoding failed: " + (r.stderr.strip().splitlines() or ["no output"])[-1])
    out = {"path": video["path"], "frames": len(frame_paths), "fps": video["fps"],
           "seconds": round(len(frame_paths) / video["fps"], 3), "encode_s": round(time.perf_counter() - t0, 3)}
    print(f"[cfb-render] video -> {video['path']}", flush=True)
    return out


def main():
    args = parse_args()
    try:
        scene, fmt, frames, result, output_dir, video = setup(args)
    except (TypeError, ValueError, OverflowError) as exc:
        # a value of the wrong type or out of range (an unknown engine or format, "samples": "abc"):
        # every host would fail the same way
        refuse(f"bad spec: {type(exc).__name__}: {exc}")

    eng = scene.render.engine
    samples = scene.cycles.samples if eng == "CYCLES" else (scene.eevee.taa_render_samples if eng.startswith("BLENDER_EEVEE") else None)
    # for the handler's progress: how many frames, how many samples each, and the current sample
    print("[cfb-render] plan " + json.dumps({"frames_total": len(frames), "samples": samples, "video": fmt == "FFMPEG"}), flush=True)
    watch_samples(scene)
    t_all = time.perf_counter()

    if fmt == "FFMPEG":
        path = scene.render.frame_path(frame=scene.frame_start)
        if os.path.exists(path):
            os.remove(path)  # a stale file must not pass for this render
        t0 = time.perf_counter()
        bpy.ops.render.render(animation=True, scene=scene.name)
        result["frames"].append({"frames": [frames[0], frames[-1]], "path": path,
                                 "seconds": round(time.perf_counter() - t0, 3)})
    else:
        base = scene.render.filepath
        for f in frames:
            scene.frame_set(f)
            t0 = time.perf_counter()
            scene.render.filepath = base
            path = scene.render.frame_path(frame=f)
            scene.render.filepath = path
            if os.path.exists(path):
                os.remove(path)  # a stale file must not pass for this render
            bpy.ops.render.render(write_still=True, scene=scene.name)
            result["frames"].append({"frame": f, "path": path, "seconds": round(time.perf_counter() - t0, 3)})
            print(f"[cfb-render] frame {f} -> {path}", flush=True)
        scene.render.filepath = base
        if video is not None:
            result["video"] = encode_video(video, [fr["path"] for fr in result["frames"]])

    result["total_seconds"] = round(time.perf_counter() - t_all, 3)
    missing = [fr["path"] for fr in result["frames"] + ([result["video"]] if "video" in result else [])
               if not os.path.exists(fr["path"])]
    result["ok"] = not missing
    if missing:
        result["missing"] = missing
    with open(os.path.join(output_dir, "render_result.json"), "w", encoding="utf-8") as fh:
        json.dump(result, fh, indent=2)
    print("CFB_RENDER " + json.dumps(result), flush=True)
    sys.exit(0 if result["ok"] else 1)


try:
    main()
except SystemExit:
    raise
except Exception as exc:  # noqa: BLE001 - Blender would exit 0 on an uncaught exception
    fail(f"render job crashed: {exc!r}")
