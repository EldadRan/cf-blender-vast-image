#!/usr/bin/env python3
"""blender -b [file.blend] --python /opt/blender-setup/gpu.py [-- --backend OPTIX|CUDA]

Sets Cycles to OptiX if present, else CUDA, enables every GPU, prints the devices of both
backends, and exits non-zero with a clear line when no GPU is found (a silent CPU fallback would
bill a GPU rental for CPU work). Other scripts can run after it in the same Blender call.
"""
import json
import sys

sys.path.insert(0, "/opt/cfb/lib")
import cfb_gpu  # noqa: E402

argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
want = argv[argv.index("--backend") + 1] if "--backend" in argv else None
try:
    devices = cfb_gpu.list_devices()
    backend, names = cfb_gpu.enable(want)
except Exception as exc:  # noqa: BLE001 - Blender would exit 0 on an uncaught exception
    print(f"[gpu.py] FAILED: {exc!r}", file=sys.stderr, flush=True)
    sys.exit(1)
print("CFB_GPU " + json.dumps({"devices": devices, "selected": backend, "enabled": names}), flush=True)
if backend is None:
    print("[gpu.py] FAILED: no " + (want or "OptiX or CUDA") + " device found "
          "(NVIDIA driver not mounted, or NVIDIA_DRIVER_CAPABILITIES lacks compute/graphics)",
          file=sys.stderr, flush=True)
    sys.exit(1)
