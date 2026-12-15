# tools/pdiff.py: same-camera before|after parity of two shot folders (look parity for performance changes).
# Usage: python3 tools/pdiff.py <before dir> <after dir> [--out <dir>] [--names a,b,...]
# For every PNG in both folders: mean and max absolute difference (8-bit RGB), the share of pixels that differ by more
# than 2 and 8 levels (of 255), and a sheet before | after | difference x8 written to <out>/<name>.diff.png.
# Exit 1 if a file is missing from <after> or the sizes differ. The numbers are the evidence; read the sheets too.
import sys, os, json
import numpy as np
from PIL import Image

args = sys.argv[1:]
def opt(k, d=None):
    return args[args.index(k) + 1] if k in args else d
a, b = args[0], args[1]
out = opt('--out', os.path.join(b, 'diff'))
names = opt('--names')
os.makedirs(out, exist_ok=True)
files = sorted(f for f in os.listdir(a) if f.endswith('.png') and '.diff' not in f and '.crop' not in f)
if names: files = [f for f in files if f[:-4] in names.split(',')]
rows, bad = [], 0
for f in files:
    pb = os.path.join(b, f)
    if not os.path.exists(pb): print('missing ' + pb); bad += 1; continue
    A = np.asarray(Image.open(os.path.join(a, f)).convert('RGB')).astype(np.int16)
    B = np.asarray(Image.open(pb).convert('RGB')).astype(np.int16)
    if A.shape != B.shape: print('size differs ' + f); bad += 1; continue
    d = np.abs(A - B)
    m = d.max(axis=2)
    r = {'shot': f[:-4], 'mean': round(float(d.mean()), 4), 'max': int(d.max()), 'gt2': round(float((m > 2).mean() * 100), 3),
         'gt8': round(float((m > 8).mean() * 100), 3)}
    rows.append(r)
    heat = np.clip(m * 8, 0, 255).astype(np.uint8)
    H = np.stack([heat, heat // 2, np.zeros_like(heat)], axis=2)
    S = np.concatenate([A.astype(np.uint8), B.astype(np.uint8), H], axis=1)
    Image.fromarray(S).save(os.path.join(out, f[:-4] + '.diff.png'))
print('%-26s %8s %5s %8s %8s' % ('shot', 'mean', 'max', '%>2', '%>8'))
for r in rows: print('%-26s %8.4f %5d %8.3f %8.3f' % (r['shot'], r['mean'], r['max'], r['gt2'], r['gt8']))
with open(os.path.join(out, 'pdiff.json'), 'w') as fh: json.dump(rows, fh, indent=1)
sys.exit(1 if bad else 0)
