#!/usr/bin/env python3
"""Download the Poly Haven scans (CC0, 1K glTF) and the three.js water normal map into data/."""
import json, os, urllib.request
D = os.path.join(os.path.dirname(os.path.abspath(__file__)), "data")
def get(url):
    return urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "engine-trial"})).read()
def save(path, url):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    open(path, "wb").write(get(url))
save(f"{D}/waternormals.jpg", "https://raw.githubusercontent.com/mrdoob/three.js/r175/examples/textures/waternormals.jpg")
for a in ["coastal_cliff_02", "coast_rocks_05", "boulder_01", "grass_medium_01"]:
    g = json.loads(get(f"https://api.polyhaven.com/files/{a}"))["gltf"]["1k"]["gltf"]
    save(f"{D}/ph/{a}/{a}_1k.gltf", g["url"])
    for rel, f in g["include"].items():
        path = os.path.normpath(f"{D}/ph/{a}/{rel}")
        assert path.startswith(f"{D}/ph/{a}/"), rel
        save(path, f["url"])
