#!/usr/bin/env python3
"""Pack photo-scanned materials for the terrain shader (src/fx/scans.js): one 1024x1024 JPEG per layer.

R, G: tangent-space normal x, y (OpenGL, y up). B: brightness relative to the scan's own local mean (0.5 = mean), so
the realm row keeps the colour and the scan brings structure only. Layers, in order: cliff (jointed rock face),
rock (close rock surface), turf.

    python3 tools/scans.py <dir>   # <dir> holds <name>_diff.jpg and <name>_nor.jpg for the names below

Sources, all CC0: Poly Haven marble_cliff_01 and rock_face_03; ambientCG Grass004 (content/materials/grass).
"""
import os, sys
import numpy as np
from PIL import Image, ImageFilter

src, here = sys.argv[1], os.path.dirname(os.path.abspath(__file__))
for out, name in (("cliff", "marble_cliff_01"), ("rock", "rock_face_03"), ("turf", "turf")):
    a = np.asarray(Image.open(f"{src}/{name}_diff.jpg").convert("RGB"), np.float32) / 255
    lum = (a ** 2.2) @ np.array([0.2126, 0.7152, 0.0722], np.float32)
    # flatten blotches wider than ~1/6 of the tile: they are what gives a repeat away (wrapped blur)
    top = float(lum.max())
    t = Image.fromarray((np.tile(np.sqrt(lum / top), (3, 3)) * 255).astype(np.uint8)).resize((384, 384), Image.BOX)
    low = np.asarray(t.filter(ImageFilter.GaussianBlur(20)).resize((3072, 3072), Image.BICUBIC), np.float32)[1024:2048, 1024:2048]
    low = (low / 255) ** 2 * top
    ratio = lum / np.maximum(low, 1e-3)
    ratio /= ratio.mean()
    n = np.asarray(Image.open(f"{src}/{name}_nor.jpg").convert("RGB"))
    b = np.clip(ratio * 0.5 * 255, 0, 255).astype(np.uint8)
    p = os.path.join(here, f"../src/scans/{out}.jpg")
    Image.fromarray(np.dstack([n[..., 0], n[..., 1], b])).save(p, quality=80, keep_rgb=True, subsampling=0)
    print(out, os.path.getsize(p), "bytes, tone clipped:", round(float((ratio > 2).mean()), 4))
