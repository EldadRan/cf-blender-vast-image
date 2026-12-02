"""CPU-image checks for cfb-selftest --cpu (only in the CPU image; imported by selftest.py).

cpu_info: CPU model, threads, cgroup limits, memory, the threads Blender uses.
oidn:     Cycles CPU render with OpenImageDenoise (bundled with Blender).
workbench: Workbench render (software OpenGL here).
"""
import os

import bpy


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


def oidn(scene, args, result, still):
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


def workbench(scene, args, result, still):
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
