"""Load ARCapture folders (scan / light probe / take) with numpy.

    python read_capture.py <path/to/scan_001 | probe_001 | take_001_x>

Poses are ARKit camera-to-world 4x4 (column-major in the JSON). AR_TO_BLENDER converts the world to Blender's Z-up.
"""
import json
import os
import sys

import numpy as np

AR_TO_BLENDER = np.array([[1, 0, 0, 0], [0, 0, -1, 0], [0, 1, 0, 0], [0, 0, 0, 1]], dtype=np.float64)  # +90 deg about X


def mat4(a):
    return np.array(a, dtype=np.float64).reshape(4, 4).T  # column-major -> row-major


def mat3(a):
    return np.array(a, dtype=np.float64).reshape(3, 3).T


def frames(folder):
    with open(os.path.join(folder, "frames.jsonl")) as f:
        return [json.loads(line) for line in f if line.strip()]


def take_depth(folder, meta=None):
    """All depth frames of a take as (N, H, W) float32 metres (0 = invalid)."""
    meta = meta or json.load(open(os.path.join(folder, "meta.json")))
    w, h = meta["depth"]["wh"]
    raw = np.fromfile(os.path.join(folder, "depth.u16"), dtype="<u2")
    return raw.reshape(-1, h, w).astype(np.float32) / 1000.0


def keyframe_depth(folder, fr):
    w, h = fr["depth_wh"]
    return np.fromfile(os.path.join(folder, fr["depth"]), dtype="<u2").reshape(h, w).astype(np.float32) / 1000.0


def summary(folder):
    kind = "scan" if os.path.exists(os.path.join(folder, "mesh.obj")) else (
        "light_probe" if os.path.exists(os.path.join(folder, "probe.json")) else "take")
    fr = frames(folder)
    print(f"{kind}: {folder}\n  {len(fr)} frames")
    if fr:
        poses = np.stack([mat4(f["pose_c2w"]) for f in fr])
        span = np.ptp(poses[:, :3, 3], axis=0)
        print(f"  camera travel span (m): {np.round(span, 2).tolist()}")
        print(f"  image {fr[0]['image_wh']}, fx={mat3(fr[0]['intrinsics'])[0, 0]:.1f}")
        exp = sorted({round(f['exposure_duration'], 6) for f in fr})
        print(f"  exposures (s): {exp[:6]}{' ...' if len(exp) > 6 else ''}")
    if kind == "light_probe":
        p = json.load(open(os.path.join(folder, "probe.json")))
        done = sum(t["done"] for t in p["targets"])
        print(f"  probe centre {np.round(p['probe_center'], 3).tolist()}, {done}/{len(p['targets'])} directions, EVs {p['evs']}")
    if kind == "take":
        m = json.load(open(os.path.join(folder, "meta.json")))
        print(f"  dropped {m['dropped_video_frames']}, audio offset {m.get('audio_offset_s')}, world {m['world']}")


if __name__ == "__main__":
    summary(sys.argv[1])
