"""Camera walks for cfb render jobs (runs inside Blender).

Walk (version 1), a shared contract: whatever writes, previews or renders a walk reads it this way.
{
  "version": 1,
  "fps": 24,                          # frame f is at time (f - 1) / fps; default: the scene's fps
  "sensor_width": 36,                 # mm, horizontal sensor fit; default 36
  "keys": [                           # at least 2, strictly increasing "t"
    {"t": 0.0,                        # seconds
     "position": [x, y, z],           # Blender world coordinates: metres, Z up
     "target": [x, y, z],             # the point looked at (world up = +Z, no roll) ...
     "rotation": [rx, ry, rz],        # ... OR Euler XYZ in degrees, Blender camera convention
                                      #     ([90, 0, 0] looks along +Y); one of the two in every key
     "lens": 35}                      # focal length in mm
  ]
}
Interpolation (the one scheme): between keys i and i+1, u = (t - t_i) / (t_{i+1} - t_i).
position and target: uniform Catmull-Rom through the keys (the end keys are repeated as their
own neighbours); rotation: quaternion slerp; lens: linear. Before the first key and after the
last the camera holds. The camera is baked per frame for the frames this job renders (the
chunk's frame range; default: every frame of the walk), linear between baked frames, on a new
camera "cfb_walk_camera" (clip range from the spec's or the scene's camera, if any).

load(walk, spec_dir) -> parsed walk (raises WalkError on bad input)
pose(walk, t)        -> (position, rotation quaternion, lens) at t seconds
apply(scene, walk, frames, template_camera) -> the new camera, keyed at those frames
last_frame(walk, scene) -> the walk's last frame
"""
import json
import math
import os

import bpy
from mathutils import Euler, Vector


class WalkError(ValueError):
    """The walk is wrong (the job is refused)."""


def _num(x):
    """A finite number (not a bool, NaN or infinity)."""
    return isinstance(x, (int, float)) and not isinstance(x, bool) and math.isfinite(x)


def _vec3(v, what):
    if not (isinstance(v, (list, tuple)) and len(v) == 3 and all(_num(x) for x in v)):
        raise WalkError(f"walk: {what} must be [x, y, z] finite numbers")
    return Vector([float(x) for x in v])


def load(walk, spec_dir):
    if isinstance(walk, str):
        path = walk if os.path.isabs(walk) else os.path.join(spec_dir, walk)
        try:
            with open(path, encoding="utf-8") as fh:
                walk = json.load(fh)
        except (OSError, ValueError) as exc:
            raise WalkError(f"walk: cannot read {os.path.basename(path)}: {exc.__class__.__name__}")
    if not isinstance(walk, dict):
        raise WalkError("walk must be an object or a path to a JSON file")
    if walk.get("version", 1) != 1:
        raise WalkError(f"walk version {walk.get('version')!r} is not supported (1)")
    keys = walk.get("keys")
    if not isinstance(keys, list) or len(keys) < 2:
        raise WalkError("walk.keys needs at least 2 keys")
    out = []
    for i, k in enumerate(keys):
        if not isinstance(k, dict) or not _num(k.get("t")):
            raise WalkError(f"walk.keys[{i}]: needs a number t")
        if ("target" in k) == ("rotation" in k):
            raise WalkError(f"walk.keys[{i}]: give target or rotation, not both or neither")
        lens = k.get("lens")
        if not _num(lens) or lens <= 0:
            raise WalkError(f"walk.keys[{i}]: lens must be a positive number (mm)")
        key = {"t": float(k["t"]), "position": _vec3(k.get("position"), f"keys[{i}].position"), "lens": float(lens)}
        if "target" in k:
            key["target"] = _vec3(k["target"], f"keys[{i}].target")
        else:
            key["rotation"] = Euler([math.radians(a) for a in _vec3(k["rotation"], f"keys[{i}].rotation")], "XYZ").to_quaternion()
        if out and key["t"] <= out[-1]["t"]:
            raise WalkError(f"walk.keys[{i}]: t must increase")
        out.append(key)
    if len({"target" in k for k in out}) != 1:
        raise WalkError("walk: every key uses target, or every key uses rotation")
    fps = walk.get("fps")
    if fps is not None and (not _num(fps) or fps < 1):
        raise WalkError("walk.fps must be a number of at least 1")
    sensor = walk.get("sensor_width", 36)
    if not _num(sensor) or sensor <= 0:
        raise WalkError("walk.sensor_width must be a positive number (mm)")
    return {"keys": out, "fps": fps, "sensor_width": float(sensor)}


def _catmull_rom(p0, p1, p2, p3, u):
    u2, u3 = u * u, u * u * u
    return 0.5 * ((2 * p1) + (p2 - p0) * u + (2 * p0 - 5 * p1 + 4 * p2 - p3) * u2 + (3 * p1 - p0 - 3 * p2 + p3) * u3)


def pose(walk, t):
    """(position, rotation quaternion, lens) at time t (seconds)."""
    keys = walk["keys"]
    t = min(max(t, keys[0]["t"]), keys[-1]["t"])
    i = max(j for j in range(len(keys) - 1) if keys[j]["t"] <= t) if t < keys[-1]["t"] else len(keys) - 2
    k0, k1 = keys[max(i - 1, 0)], keys[i]
    k2, k3 = keys[i + 1], keys[min(i + 2, len(keys) - 1)]
    u = (t - k1["t"]) / (k2["t"] - k1["t"])
    pos = _catmull_rom(k0["position"], k1["position"], k2["position"], k3["position"], u)
    if "target" in k1:
        tgt = _catmull_rom(k0["target"], k1["target"], k2["target"], k3["target"], u)
        d = tgt - pos
        if d.length < 1e-9:
            raise WalkError(f"walk: target equals position at t={t:.3f}")
        rot = d.to_track_quat("-Z", "Y")
    else:
        rot = k1["rotation"].slerp(k2["rotation"], u)
    lens = k1["lens"] + (k2["lens"] - k1["lens"]) * u
    return pos, rot, lens


def apply(scene, walk, frames, template=None):
    """A new camera keyed at every frame in `frames`; it becomes the scene camera."""
    if walk["fps"]:
        scene.render.fps, scene.render.fps_base = int(round(walk["fps"])), int(round(walk["fps"])) / walk["fps"]
    fps = scene.render.fps / scene.render.fps_base
    data = template.data.copy() if template is not None and template.type == "CAMERA" else bpy.data.cameras.new("cfb_walk_camera")
    data.animation_data_clear()
    data.type, data.lens_unit, data.sensor_fit = "PERSP", "MILLIMETERS", "HORIZONTAL"
    data.sensor_width = walk["sensor_width"]
    cam = bpy.data.objects.new("cfb_walk_camera", data)
    scene.collection.objects.link(cam)
    cam.rotation_mode = "QUATERNION"
    # linear between the baked frames: motion blur sees the path's own motion, nothing invented
    bpy.context.preferences.edit.keyframe_new_interpolation_type = "LINEAR"
    for f in frames:
        pos, rot, lens = pose(walk, (f - 1) / fps)
        cam.location, cam.rotation_quaternion, data.lens = pos, rot, lens
        cam.keyframe_insert("location", frame=f)
        cam.keyframe_insert("rotation_quaternion", frame=f)
        data.keyframe_insert("lens", frame=f)
    scene.camera = cam
    return cam


def last_frame(walk, scene):
    fps = walk["fps"] or scene.render.fps / scene.render.fps_base
    return 1 + int(math.floor(walk["keys"][-1]["t"] * fps + 1e-6))
