# flora-bake

Makes `src/scans/tree_col.webp`, `tree_nor.jpg` and `trees.bin` from Poly Haven trees (CC0):

1. For each asset in `pieces.json`, put its 1K glTF (`https://api.polyhaven.com/files/<asset>`) in `<dir>/<asset>/`, the
   `.gltf` renamed to `m.gltf`.
2. `npm i && node bake.mjs <dir> <out>` renders the pieces headless: leaf clusters, boughs, whole trees.
3. `python3 pack.py <out> <dir>` packs them, then build as usual.
