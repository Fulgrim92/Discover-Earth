# Engine trial (2026-12-22)

Would HALCYON look better on three.js or Godot? The same scanned coast and the same Saksun valley, built in both.
This is comparison code, not part of the simulator.

- `three/`: three.js r188. `npm install && python3 fetch.py && python3 ../../../scripts/materials/fetch.py && python3 prep.py 512`,
  then `WEBGL=1 Q=scene=cove node shot.mjs out cove:gold clifftop:gold`.
- `godot/`: Godot 4.8. Uses `three/data`; `render_all.sh` renders the desktop (Forward+) and browser (Compatibility) renderers.
- `sheet.py`: labelled comparison sheet.

Known limits: three.js was rendered only through its WebGL2 backend (its WebGPU backend lost the device on the
software GPU here); nothing was timed on a real GPU; no headset was tested; the grass clumps are poor in both.

Credits: Poly Haven models (CC0), ambientCG textures (CC0), three.js (MIT) and its water normal map, Copernicus DEM
and Sentinel-2 data as credited in `content/islands/saksun`.
