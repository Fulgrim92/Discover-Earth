#!/usr/bin/env python3
"""Labelled two-column comparison sheet: sheet.py out.jpg "label=path" ..."""
import sys
from PIL import Image, ImageDraw, ImageFont
W, H = 1280, 720
out, items = sys.argv[1], [a.split("=", 1) for a in sys.argv[2:]]
rows = (len(items) + 1) // 2
sheet = Image.new("RGB", (2 * W + 8, rows * (H + 8) - 8), "white")
d = ImageDraw.Draw(sheet)
f = ImageFont.load_default(30)
for i, (label, path) in enumerate(items):
    im = Image.open(path).convert("RGB")
    print(label, im.size)
    s = max(W / im.width, H / im.height)
    im = im.resize((round(im.width * s), round(im.height * s)), Image.LANCZOS)
    l, t = (im.width - W) // 2, (im.height - H) // 2
    x, y = (i % 2) * (W + 8), (i // 2) * (H + 8)
    sheet.paste(im.crop((l, t, l + W, t + H)), (x, y))
    d.rectangle([x, y, x + d.textlength(label, f) + 24, y + 46], fill="black")
    d.text((x + 12, y + 6), label, fill="white", font=f)
sheet.save(out, quality=90)
