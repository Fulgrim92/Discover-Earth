#!/usr/bin/env python3
"""Prepare the Saksun data for the three.js trial: data/height.f32 (N x N float32 metres, row 0 = north)
plus data/satellite.jpg. Heights are the Copernicus DEM from content/islands/saksun upsampled bicubically
with a few metres of seeded fBm detail, so the 30 m grid does not read as facets up close.

    python3 prep.py [N=1024]
"""
import json, os, sys
import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
ISLAND = os.path.join(HERE, "../../../content/islands/saksun")
N = int(sys.argv[1]) if len(sys.argv) > 1 else 1024

meta = json.load(open(os.path.join(ISLAND, "terrain.json")))
lo, hi = meta["height_range_m"]
raw = np.array(Image.open(os.path.join(ISLAND, "height.png")), dtype=np.float32)
h = lo + raw * (hi - lo) / 65535.0
big = np.array(Image.fromarray(h, mode="F").resize((N, N), Image.BICUBIC), dtype=np.float32)

# Seeded value-noise fBm, rotated per octave so no axis grid shows.
rng = np.random.default_rng(62)
yy, xx = np.mgrid[0:N, 0:N].astype(np.float32)
detail = np.zeros((N, N), np.float32)
amp, freq = 3.0, 1.0 / 24.0
for o in range(5):
    a = rng.uniform(0, np.pi)
    u = (xx * np.cos(a) - yy * np.sin(a)) * freq + rng.uniform(0, 100)
    v = (xx * np.sin(a) + yy * np.cos(a)) * freq + rng.uniform(0, 100)
    g = rng.standard_normal((64, 64)).astype(np.float32)
    iu, iv = np.floor(u).astype(int), np.floor(v).astype(int)
    fu, fv = u - iu, v - iv
    fu, fv = fu * fu * (3 - 2 * fu), fv * fv * (3 - 2 * fv)
    s = lambda di, dj: g[(iv + dj) % 64, (iu + di) % 64]
    n = (s(0, 0) * (1 - fu) + s(1, 0) * fu) * (1 - fv) + (s(0, 1) * (1 - fu) + s(1, 1) * fu) * fv
    detail += amp * n
    amp *= 0.5
    freq *= 2.0
land = np.clip(big / 4.0, 0, 1)  # keep the sea flat and the shoreline where the DEM puts it
big = np.where(big > 0.5, big + detail * land, big)

os.makedirs(os.path.join(HERE, "data"), exist_ok=True)
big.astype("<f4").tofile(os.path.join(HERE, "data/height.f32"))
Image.open(os.path.join(ISLAND, "satellite.png")).convert("RGB").save(os.path.join(HERE, "data/satellite.jpg"), quality=92)
ext = [(meta["size_px"][0] - 1) * meta["metres_per_px"][0], (meta["size_px"][1] - 1) * meta["metres_per_px"][1]]
json.dump({"n": N, "extent_m": ext, "views": meta["views"]}, open(os.path.join(HERE, "data/meta.json"), "w"))
print("height", N, "x", N, "extent", ext, "max", float(big.max()))
