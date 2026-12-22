#!/usr/bin/env python3
"""Pack bake.mjs's pictures for src/fx/trees.js: src/scans/tree_col.webp and tree_nor.jpg (a column of 512x512
tiles, order TILES) and trees.bin (wood triangles and leaf clusters of the three broadleaf trees).

    python3 pack.py <bake dir> <dir with the Poly Haven assets>

Colour tile: scan colour (sRGB bytes), darkened where a leaf sits deep behind its neighbours (from the depth picture).
Normal tile: R, G = normal x, y in the picture's plane, B = coverage (kept out of an alpha channel, so that the browser
never premultiplies the colour away).
"""
import json, os, struct, sys
import numpy as np
from PIL import Image, ImageFilter

bake, assets = sys.argv[1:3]
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../src/scans")
TILES = ["leafA", "leafA3", "leafB2", "leafB3", "farA", "farB", "firA", "firB", "firC", "boughA", "boughB"]
N = 512


def small(a, w):
    """coverage-weighted 4x4 mean of float32 (H, W, C) with weights (H, W)"""
    s = 2048 // N
    f = lambda x: x.reshape(N, s, N, s, -1).mean((1, 3))
    c = f(w[..., None])
    return f(a * w[..., None]) / np.maximum(c, 1e-4), c[..., 0]


def fill(a, c):
    """spread colour into the empty area (push-pull), so filtering never pulls in the background"""
    lv = [(a * c[..., None], c)]
    while lv[-1][1].shape[0] > 1:
        x, w = lv[-1]; h = w.shape[0] // 2
        lv.append((x.reshape(h, 2, h, 2, -1).sum((1, 3)), w.reshape(h, 2, h, 2).sum((1, 3))))
    r = lv[-1][0] / lv[-1][1][..., None]
    for x, w in lv[-2::-1]:
        r = r.repeat(2, 0).repeat(2, 1); k = np.clip(w, 0, 1)[..., None]
        r = r * (1 - k) + x / np.maximum(w, 1e-4)[..., None] * k
    return r


col = Image.new("RGB", (N, N * (len(TILES) + 1))); nor = Image.new("RGB", col.size)
for i, t in enumerate(TILES):
    im = np.asarray(Image.open(f"{bake}/{t}_col.png").convert("RGBA"), np.float32) / 255
    a = (im[..., 3] > 0.5).astype(np.float32); rgb = im[..., :3]
    good = a * (rgb.max(-1) > 0.13)  # the scan's leaf maps have a black surround that shows as an ink outline
    c, _ = small(rgb, good); _, cov = small(rgb, a); _, gcov = small(rgb, good)
    c = fill(c, gcov)
    n = np.asarray(Image.open(f"{bake}/{t}_nor.png").convert("RGB"), np.float32) / 255
    z = np.asarray(Image.open(f"{bake}/{t}_dep.png").convert("L"), np.float32) / 255
    n, _ = small(n, a); z, _ = small(z[..., None], a); z = fill(z, cov)[..., 0]; n = fill(n, cov)
    # openness: a spot well behind its neighbourhood's front leaves is in their shade
    im8 = Image.fromarray((np.where(cov > 0.3, z, 1) * 255).astype(np.uint8))
    front = np.asarray(im8.filter(ImageFilter.MinFilter(9)).filter(ImageFilter.GaussianBlur(5)), np.float32) / 255
    span = np.percentile(z[cov > 0.3], 95) - np.percentile(z[cov > 0.3], 5)
    ao = np.clip(1 - np.maximum(z - front, 0) / max(span, 1e-3) * 1.6, 0.0, 1)
    b = lambda x: (np.clip(x, 0, 1) * 255 + 0.5).astype(np.uint8)
    col.paste(Image.fromarray(b(c * (0.3 + 0.7 * ao[..., None]) ** (1 / 2.2))), (0, i * N))
    nor.paste(Image.fromarray(np.dstack([b(n[..., 0]), b(n[..., 1]), b(cov)])), (0, i * N))
    print(t, "cover", round(float(cov.mean()), 3), "mean", (c[cov > 0.5].mean(0) * 255).round())
bark = f"{assets}/island_tree_02/textures/island_tree_02_branches"
i = len(TILES) * N
col.paste(Image.open(bark + "_diff_1k.jpg").convert("RGB").resize((N, N), Image.LANCZOS).convert("RGB"), (0, i))
bn = np.asarray(Image.open(bark + "_nor_gl_1k.jpg").convert("RGB").resize((N, N), Image.LANCZOS)).copy(); bn[..., 2] = 255
nor.paste(Image.fromarray(bn), (0, i))
col.save(f"{out}/tree_col.webp", quality=82, method=6)
nor.save(f"{out}/tree_nor.jpg", quality=82, subsampling=0)

# trees.bin: per tree 456 wood corners (x, y, z int16 mm; normal int8 x3; pad) then 90 clusters (x, y, z, radius int16 mm)
buf = b""
for t in ("tree_small_02", "island_tree_01", "island_tree_03"):
    d = json.load(open(f"{bake}/{t}.json")); w = np.array(d["wood"], np.float32).reshape(-1, 6)
    assert len(w) <= 456 and len(d["clusters"]) == 90
    w = np.vstack([w, np.zeros((456 - len(w), 6), np.float32)])
    for p in w:
        buf += struct.pack("<3h3bx", *(int(round(v * 1000)) for v in p[:3]), *(int(round(v * 127)) for v in p[3:]))
    for c in d["clusters"]:
        buf += struct.pack("<4h", *(int(round(v * 1000)) for v in (*c["c"], c["r"])))
open(f"{out}/trees.bin", "wb").write(buf)
for f in ("tree_col.webp", "tree_nor.jpg", "trees.bin"):
    print(f, os.path.getsize(f"{out}/{f}"), "bytes")
