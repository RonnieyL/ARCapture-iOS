"""Merge an ARCapture light probe into an equirectangular HDRI (Radiance .hdr) for Blender.

    python probe_hdri.py <path/to/light/probe_001> [out.hdr] [--width 1024]

ARKit frames are ISP-processed, so a bracket's real brightness ratio is not always 2^ev
(before global tone mapping was enabled, -6 EV came out only ~2-12x darker instead of 64x).
This script measures the ratio between brackets from pixels that are well exposed in both
(falling back to ARKit's reported exposure_offset when the measurement is implausible),
merges each target's brackets into linear radiance, and splats every image onto the sphere
by its pose. The world is ARKit's (+Y up); the map's centre column looks down ARKit -Z.
Blender (Z-up) users: ARKit -Z is Blender +Y, so rotate the world texture -90 deg about Z if needed.
"""
import argparse
import json
import os
import re
from collections import defaultdict

import cv2
import numpy as np


def lin(img):
    return (img.astype(np.float32) / 255.0) ** 2.2


def mat4(a):
    return np.array(a, dtype=np.float64).reshape(4, 4).T


def mat3(a):
    return np.array(a, dtype=np.float64).reshape(3, 3).T


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("probe")
    ap.add_argument("out", nargs="?")
    ap.add_argument("--width", type=int, default=1024)
    a = ap.parse_args()
    out = a.out or os.path.join(a.probe, "probe.hdr")
    meta = {f["image"]: f for f in (json.loads(l) for l in open(os.path.join(a.probe, "frames.jsonl")) if l.strip())}
    by_t = defaultdict(dict)
    for name, f in meta.items():
        if os.path.exists(os.path.join(a.probe, name)):
            by_t[f["target"]][f["ev"]] = name

    sw, sh = 640, 360
    ew, eh = a.width, a.width // 2
    acc = np.zeros((eh, ew, 3), np.float64)
    wsum = np.zeros((eh, ew), np.float64)
    ratios = defaultdict(list)
    fallbacks = defaultdict(int)

    for t, evs in sorted(by_t.items()):
        order = sorted(evs, reverse=True)  # 0, -3, -6, -9
        if not order:
            continue
        imgs = {e: lin(cv2.resize(cv2.imread(os.path.join(a.probe, evs[e]))[:, :, ::-1], (sw, sh), interpolation=cv2.INTER_AREA)) for e in order}
        # Measured ratio between consecutive brackets (relative to the brightest), from well-exposed overlap.
        scale = {order[0]: 1.0}
        for hi, lo in zip(order, order[1:]):
            x, y = imgs[hi].mean(-1), imgs[lo].mean(-1)
            m = (x > 0.05) & (x < 0.6) & (y > 0.01)
            nominal = 2.0 ** (hi - lo)
            r = float(np.median(x[m] / y[m])) if m.sum() > 200 else nominal
            ratios[(hi, lo)].append(r)
            if not (0.5 * nominal <= r <= 2 * nominal):
                # Locally tone-mapped frames (captures made before global tone mapping was enabled):
                # pixel ratios are meaningless, so fall back to ARKit's own exposure-offset change.
                fallbacks[(hi, lo)] += 1
                r = 2.0 ** (meta[evs[hi]]["exposure_offset"] - meta[evs[lo]]["exposure_offset"])
            scale[lo] = scale[hi] * r
        # Merge: per pixel, use the brightest bracket that isn't clipped.
        L = imgs[order[-1]] * scale[order[-1]]
        for e in reversed(order[:-1]):
            ok = imgs[e].max(-1, keepdims=True) < 0.85
            L = np.where(ok, imgs[e] * scale[e], L)
        f = meta[evs[order[0]]]
        W, H = f["image_wh"]
        K = mat3(f["intrinsics"]); K[0] *= sw / W; K[1] *= sh / H
        v, u = np.mgrid[0:sh, 0:sw] + 0.5
        d = np.stack([(u - K[0, 2]) / K[0, 0], -(v - K[1, 2]) / K[1, 1], -np.ones_like(u)], -1) @ mat4(f["pose_c2w"])[:3, :3].T
        d /= np.linalg.norm(d, axis=-1, keepdims=True)
        lon = np.arctan2(d[..., 0], -d[..., 2])
        lat = np.arcsin(np.clip(d[..., 1], -1, 1))
        x = ((lon / (2 * np.pi) + 0.5) * ew).astype(int) % ew
        y = np.clip(((0.5 - lat / np.pi) * eh).astype(int), 0, eh - 1)
        w = np.clip(1 - np.hypot(u / sw - 0.5, v / sh - 0.5) * 1.6, 0.05, 1)  # trust image centres more
        np.add.at(acc, (y, x), L * w[..., None])
        np.add.at(wsum, (y, x), w)

    cov = wsum > 0
    env = np.zeros_like(acc)
    env[cov] = acc[cov] / wsum[cov][:, None]
    # Fill small gaps (usually straight down, under the phone) by normalised blurring.
    m = cov.astype(np.float32)
    for _ in range(80):
        if m.min() > 0:
            break
        b = cv2.GaussianBlur((env * m[..., None]).astype(np.float32), (0, 0), 3)
        bm = cv2.GaussianBlur(m, (0, 0), 3)
        env = np.where(m[..., None] > 0, env, b / np.maximum(bm, 1e-6)[..., None])
        m = np.maximum(m, (bm > 1e-3).astype(np.float32))
    cv2.imwrite(out, env[:, :, ::-1].astype(np.float32))
    print(f"wrote {out}  ({ew}x{eh}, {cov.mean() * 100:.1f}% directly covered)")
    for (hi, lo), rs in sorted(ratios.items(), reverse=True):
        fb = f"   ({fallbacks[(hi, lo)]}/{len(rs)} used ARKit exposure_offset instead)" if fallbacks[(hi, lo)] else ""
        print(f"  {hi:+.0f} -> {lo:+.0f} EV: measured {np.median(rs):6.1f}x   nominal {2 ** (hi - lo):6.1f}x{fb}")
    if fallbacks:
        print("  warning: brackets don't scale with exposure (local tone mapping). Re-capture with the current app,")
        print("           which locks a global tone curve during probes, for a radiometrically correct HDRI.")


if __name__ == "__main__":
    main()
