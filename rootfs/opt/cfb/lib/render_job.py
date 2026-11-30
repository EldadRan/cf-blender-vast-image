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
"""
import argparse
import json
import os
import sys
import time

import bpy

sys.path.insert(0, "/opt/cfb/lib")
import cfb_gpu  # noqa: E402


def parse_args():
    argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    p = argparse.ArgumentParser(prog="cfb-render")
    p.add_argument("--spec", required=True, help="path to the JSON job spec")
    p.add_argument("--output-dir", default=os.getcwd())
    return p.parse_args(argv)


def fail(msg):
    print(f"[cfb-render] FAILED: {msg}", file=sys.stderr, flush=True)
    sys.exit(2)


def pick_device(scene, wanted):
    # no silent CPU fallback: a GPU rental must not render on the CPU unless the spec says "CPU"
    if wanted == "CPU":
        scene.cycles.device = "CPU"
        return "CPU", ["CPU"]
    backend, names = cfb_gpu.enable(None if wanted == "auto" else wanted, scene)
    if backend is None:
        fail(f"no {'OptiX or CUDA' if wanted == 'auto' else wanted} device found; set \"device\": \"CPU\" to render on the CPU")
    return backend, names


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
        fail("output.path must be relative to --output-dir")
    full = os.path.normpath(os.path.join(output_dir, path))
    if not full.startswith(os.path.normpath(output_dir) + os.sep):
        fail("output.path escapes --output-dir")
    os.makedirs(os.path.dirname(full), exist_ok=True)
    scene.render.filepath = full
    scene.render.use_file_extension = True
    return fmt


def main():
    args = parse_args()
    with open(args.spec, encoding="utf-8") as fh:
        spec = json.load(fh)
    output_dir = os.path.abspath(args.output_dir)
    os.makedirs(output_dir, exist_ok=True)

    scene = bpy.data.scenes.get(spec["scene"]) if "scene" in spec else bpy.context.scene
    if scene is None:
        fail(f"scene {spec['scene']!r} not found")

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
            fail(f"camera {spec['camera']!r} not found")
        scene.camera = cam
    if scene.camera is None:
        fail("the scene has no camera; set spec.camera")

    fmt = configure_output(scene, spec.get("output", {}), output_dir)

    t_all = time.perf_counter()
    if fmt == "FFMPEG" or "frames" not in spec:
        # default: the current frame only; set frame_start/frame_end for a range
        start = int(spec.get("frame_start", scene.frame_current))
        end = int(spec.get("frame_end", start))
        step = int(spec.get("frame_step", 1))
        if end < start or step < 1:
            fail(f"bad frame range: frame_start {start}, frame_end {end}, frame_step {step}")
        scene.frame_start = start  # may push frame_end up; set frame_end after it
        scene.frame_end = end
        scene.frame_step = step
        frames = list(range(start, end + 1, step))
    else:
        frames = [int(f) for f in spec["frames"]]
        if not frames:
            fail("spec.frames is empty")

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

    result["total_seconds"] = round(time.perf_counter() - t_all, 3)
    missing = [fr["path"] for fr in result["frames"] if not os.path.exists(fr["path"])]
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
