"""GPU setup for Cycles, shared by gpu.py, the self-test and the render job (runs inside Blender).

OptiX first, CUDA as fallback, every GPU of the chosen backend enabled. No silent CPU fallback:
callers get (None, []) when no GPU backend works and decide (gpu.py and the self-test fail loudly).
"""
import bpy

BACKENDS = ("OPTIX", "CUDA")


def list_devices():
    """{backend: [device names]} for every GPU backend Blender can see."""
    prefs = bpy.context.preferences.addons["cycles"].preferences
    found = {}
    for backend in BACKENDS:
        try:
            prefs.compute_device_type = backend
        except TypeError:  # backend not available in this build / driver
            found[backend] = []
            continue
        prefs.refresh_devices()
        found[backend] = [d.name for d in prefs.devices if d.type == backend]
    return found


def enable(backend=None, scene=None):
    """Select the given backend (or the first of OPTIX, CUDA that has a device), enable all its
    GPUs and set the Cycles device to GPU. Returns (backend, [device names]) or (None, [])."""
    prefs = bpy.context.preferences.addons["cycles"].preferences
    for b in ([backend] if backend else BACKENDS):
        try:
            prefs.compute_device_type = b
        except TypeError:
            continue
        prefs.refresh_devices()
        devs = [d for d in prefs.devices if d.type == b]
        if not devs:
            continue
        for d in prefs.devices:
            d.use = d.type == b
        for sc in ([scene] if scene else bpy.data.scenes):
            sc.cycles.device = "GPU"
        return b, [d.name for d in devs]
    return None, []
