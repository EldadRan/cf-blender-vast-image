"""cfb GPU self-test, run inside Blender:  blender -b --factory-startup --python selftest.py -- [opts]

1. Cycles on every GPU backend that has a device (OptiX, then CUDA), two renders each: the first
   includes loading the kernels, the second is warm.
2. EEVEE: one still and a short H.264 preview video (Blender's own ffmpeg), on the GPU's OpenGL.
--cpu (the CPU image's default): no GPU. Cycles on the CPU, Cycles + OpenImageDenoise, Workbench,
EEVEE on software OpenGL (Mesa llvmpipe), the CPU model and the thread count Blender sees.
Prints one JSON line "CFB_SELFTEST {...}". Exit 0 = pass, 1 = fail. No silent CPU fallback:
without --allow-cpu, no GPU = fail, and EEVEE on a software renderer (llvmpipe) = fail.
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
    p = argparse.ArgumentParser(prog="cfb-selftest")
    p.add_argument("--device", choices=["auto", "OPTIX", "CUDA", "CPU"], default="auto",
                   help="auto = every GPU backend found (OptiX and CUDA)")
    p.add_argument("--require-optix", action="store_true", help="fail when no OptiX device is found")
    p.add_argument("--allow-cpu", action="store_true", help="pass on CPU / software GL (machines without a GPU)")
    p.add_argument("--cpu", action="store_true", help="CPU image: Cycles CPU, OIDN, Workbench, EEVEE on software GL")
    p.add_argument("--no-eevee", action="store_true", help="skip the EEVEE still and video")
    p.add_argument("--size", type=int, default=256)
    p.add_argument("--samples", type=int, default=32)
    p.add_argument("--video-frames", type=int, default=24)
    p.add_argument("--output-dir", default="/tmp/cfb-selftest")
    return p.parse_args(argv)


def build_scene(size, samples):
    scene = bpy.context.scene
    scene.render.resolution_x = scene.render.resolution_y = size
    scene.render.resolution_percentage = 100
    scene.cycles.samples = samples
    scene.cycles.use_denoising = False
    scene.eevee.taa_render_samples = 16
    # the factory scene has a cube, a light and a camera; add a ground plane and a metal sphere
    bpy.ops.mesh.primitive_plane_add(size=10, location=(0, 0, -1))
    bpy.ops.mesh.primitive_uv_sphere_add(radius=0.6, location=(1.6, 0, 0))
    sphere = bpy.context.active_object
    mat = bpy.data.materials.new("cfb_metal")
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes.get("Principled BSDF")
    if bsdf:
        bsdf.inputs["Metallic"].default_value = 1.0
        bsdf.inputs["Roughness"].default_value = 0.2
    sphere.data.materials.append(mat)
    # a little motion for the preview video
    cube = bpy.data.objects.get("Cube")
    if cube:
        cube.rotation_euler = (0, 0, 0)
        cube.keyframe_insert("rotation_euler", frame=1)
        cube.rotation_euler = (0, 0, 3.1416)
        cube.keyframe_insert("rotation_euler", frame=48)
    return scene


def fresh(path):
    """Remove an old output so a failed render cannot pass on a stale file."""
    if os.path.exists(path):
        os.remove(path)


def still(scene, path):
    im = scene.render.image_settings
    im.media_type = "IMAGE"
    im.file_format = "PNG"
    scene.render.filepath = path
    fresh(path)
    t0 = time.perf_counter()
    bpy.ops.render.render(write_still=True, scene=scene.name)
    secs = round(time.perf_counter() - t0, 3)
    if not os.path.exists(path) or not os.path.getsize(path):
        raise RuntimeError(f"{path} was not written")
    return secs


def cycles(scene, backend, args, result):
    scene.render.engine = "CYCLES"
    if backend == "CPU":
        scene.cycles.device = "CPU"
        names = ["CPU"]
    else:
        got, names = cfb_gpu.enable(backend, scene)
        if got != backend:
            return False
    entry = {"backend": backend, "devices": names}
    try:
        path = os.path.join(args.output_dir, f"cycles_{backend.lower()}.png")
        entry["first_render_s"] = still(scene, path)   # includes kernel loading
        entry["second_render_s"] = still(scene, path)  # warm
        entry["output"] = path
        entry["ok"] = True
    except Exception as exc:  # noqa: BLE001
        entry["ok"], entry["error"] = False, f"render failed: {exc}"
    result["cycles"].append(entry)
    return entry["ok"]


def cpu_info(scene):
    """What the container sees: CPU model, threads, cgroup quota, memory, the threads Blender uses."""
    info = {"logical_cpus": os.cpu_count()}
    try:
        info["affinity_cpus"] = len(os.sched_getaffinity(0))
    except AttributeError:
        pass
    try:
        with open("/proc/cpuinfo", encoding="utf-8") as fh:
            text = fh.read()
        names = [l.split(":", 1)[1].strip() for l in text.splitlines() if l.startswith("model name")]
        flags = next((l.split(":", 1)[1].split() for l in text.splitlines() if l.startswith("flags")), [])
        info["model"] = names[0] if names else ""
        info["avx2"], info["avx512f"] = "avx2" in flags, "avx512f" in flags
    except OSError:
        pass
    for key, path in (("cgroup_cpu_max", "/sys/fs/cgroup/cpu.max"), ("cgroup_memory_max", "/sys/fs/cgroup/memory.max")):
        try:
            with open(path, encoding="utf-8") as fh:
                info[key] = fh.read().strip()
        except OSError:
            pass
    try:
        with open("/proc/meminfo", encoding="utf-8") as fh:
            info["mem_total_gb"] = round(int(fh.readline().split()[1]) / 1e6, 1)
    except (OSError, ValueError, IndexError):
        pass
    scene.render.threads_mode = "AUTO"
    info["blender_threads"] = scene.render.threads
    return info


def oidn(scene, args, result):
    """Cycles CPU render with the OpenImageDenoise denoiser (bundled with Blender)."""
    # Cycles fills its denoiser list at run time, so test it directly: selecting OPENIMAGEDENOISE
    # raises TypeError when Blender has no OIDN. Also list the bundled OIDN libraries.
    libdir = os.path.join(os.path.dirname(bpy.app.binary_path or "/opt/blender/blender"), "lib")
    libs = sorted(f for f in os.listdir(libdir) if f.startswith("libOpenImageDenoise")) if os.path.isdir(libdir) else []
    entry = {"built_in": False, "libs": [l for l in libs if l.endswith(".so") or ".so." in l][:6]}
    result["oidn"] = entry
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    try:
        scene.cycles.use_denoising = True
        try:
            scene.cycles.denoiser = "OPENIMAGEDENOISE"
            entry["built_in"] = scene.cycles.denoiser == "OPENIMAGEDENOISE"
        except TypeError:
            entry["built_in"] = False
        if hasattr(scene.cycles, "denoising_use_gpu"):
            scene.cycles.denoising_use_gpu = False
        entry["render_s"] = still(scene, os.path.join(args.output_dir, "cycles_cpu_oidn.png"))
        entry["ok"] = entry["built_in"]
        if not entry["built_in"]:
            entry["error"] = "Blender reports no OpenImageDenoise support"
    except Exception as exc:  # noqa: BLE001
        entry["ok"], entry["error"] = False, f"OIDN render failed: {exc}"
    finally:
        scene.cycles.use_denoising = False
    return entry["ok"]


def workbench(scene, args, result):
    entry = {}
    result["workbench"] = entry
    scene.render.engine = "BLENDER_WORKBENCH"
    try:
        path = os.path.join(args.output_dir, "workbench.png")
        entry["first_render_s"] = still(scene, path)
        entry["second_render_s"] = still(scene, path)
        entry["ok"] = True
    except Exception as exc:  # noqa: BLE001
        entry["ok"], entry["error"] = False, f"Workbench failed: {exc}"
    return entry["ok"]


def eevee(scene, args, result):
    import gpu
    scene.render.engine = "BLENDER_EEVEE"
    entry = {}
    result["eevee"] = entry
    try:
        path = os.path.join(args.output_dir, "eevee.png")
        entry["first_render_s"] = still(scene, path)  # includes shader compilation
        entry["second_render_s"] = still(scene, path)
        entry["gl_backend"] = gpu.platform.backend_type_get()
        entry["gl_vendor"] = gpu.platform.vendor_get()
        entry["gl_renderer"] = gpu.platform.renderer_get()
        # preview video: H.264 in MP4 through Blender's bundled ffmpeg
        im = scene.render.image_settings
        im.media_type = "VIDEO"
        im.file_format = "FFMPEG"
        ff = scene.render.ffmpeg
        ff.format, ff.codec, ff.constant_rate_factor = "MPEG4", "H264", "MEDIUM"
        scene.frame_start, scene.frame_end = 1, args.video_frames
        scene.render.fps = 24
        scene.render.filepath = os.path.join(args.output_dir, "eevee_preview_")
        video = scene.render.frame_path(frame=scene.frame_start)
        fresh(video)
        t0 = time.perf_counter()
        bpy.ops.render.render(animation=True, scene=scene.name)
        entry["video_s"] = round(time.perf_counter() - t0, 3)
        if not os.path.exists(video):
            raise RuntimeError(f"{video} was not written")
        entry["video"], entry["video_bytes"] = video, os.path.getsize(video)
        entry["video_frames"] = args.video_frames
        renderer = (entry["gl_renderer"] or "").lower()
        # an unknown (empty) renderer counts as software: fail closed
        software = not renderer or any(s in renderer for s in ("llvmpipe", "softpipe", "swrast", "lavapipe", "software"))
        entry["software_gl"] = software
        entry["ok"] = entry["video_bytes"] > 0 and (args.allow_cpu or not software)
        if software and not args.allow_cpu:
            entry["error"] = f"EEVEE did not run on the GPU (renderer '{entry['gl_renderer']}')"
    except Exception as exc:  # noqa: BLE001
        entry["ok"], entry["error"] = False, f"EEVEE failed: {exc}"
    return entry["ok"]


def main():
    args = parse_args()
    os.makedirs(args.output_dir, exist_ok=True)
    result = {"blender": bpy.app.version_string, "image_tag": os.environ.get("IMAGE_TAG", ""),
              "devices": cfb_gpu.list_devices(), "cycles": [], "ok": False}
    scene = build_scene(args.size, args.samples)
    result["resolution"], result["samples"] = [args.size, args.size], args.samples
    errors = []

    if args.cpu:
        # CPU image: no GPU expected. Software GL is the point here, not a failure.
        args.allow_cpu, args.device = True, "CPU"
        result["variant"] = "cpu"
        result["cpu"] = cpu_info(scene)
    if args.device == "auto":
        backends = [b for b in cfb_gpu.BACKENDS if result["devices"].get(b)]
    elif args.device == "CPU":
        backends = []
    else:
        backends = [args.device] if result["devices"].get(args.device) else []
        if not backends:
            errors.append(f"no {args.device} device found")
    gpu_ok = [b for b in backends if cycles(scene, b, args, result)]
    # a backend that has a device but cannot render is a failure, even when the other one works:
    # render jobs pick OptiX first and would fail on this host
    errors += [f"Cycles {b} render failed" for b in backends if b not in gpu_ok]
    if args.require_optix and "OPTIX" not in gpu_ok:
        errors.append("no working OptiX device")
    if not gpu_ok:
        if args.allow_cpu or args.device == "CPU":
            if not cycles(scene, "CPU", args, result):
                errors.append("Cycles CPU render failed")
        elif not backends and not errors:
            errors.append("no OptiX or CUDA device found (NVIDIA driver not mounted? "
                          "NVIDIA_DRIVER_CAPABILITIES needs compute,utility,graphics)")
    cpu_ok = any(e["backend"] == "CPU" and e["ok"] for e in result["cycles"])
    result["backend"] = gpu_ok[0] if gpu_ok else ("CPU" if cpu_ok else None)

    if args.cpu:
        if not oidn(scene, args, result):
            errors.append(result["oidn"].get("error", "OIDN failed"))
        if not workbench(scene, args, result):
            errors.append(result["workbench"].get("error", "Workbench failed"))
    if not args.no_eevee and not eevee(scene, args, result):
        errors.append(result["eevee"].get("error", "EEVEE failed"))

    result["ok"] = not errors
    if errors:
        result["errors"] = errors
    print("CFB_SELFTEST " + json.dumps(result), flush=True)
    sys.exit(0 if result["ok"] else 1)


try:
    main()
except SystemExit:
    raise
except Exception as exc:  # noqa: BLE001 - Blender would exit 0 on an uncaught exception
    print("CFB_SELFTEST " + json.dumps({"ok": False, "errors": [f"self-test crashed: {exc!r}"]}), flush=True)
    sys.exit(1)
