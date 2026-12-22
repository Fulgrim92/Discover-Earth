// Renders pieces of a photo-scanned glTF tree (Poly Haven, CC0) as orthographic colour, normal and depth pictures:
// leafy branch clusters, one fir bough, whole firs. bake.mjs drives it, pack.py turns the pictures into src/scans.
import * as THREE from 'three';
import { GLTFLoader } from 'three/addons/loaders/GLTFLoader.js';
import { MeshoptSimplifier } from './node_modules/meshoptimizer/meshopt_simplifier.js';

const S = 2048;
const canvas = document.createElement('canvas');
const r = new THREE.WebGLRenderer({ canvas, antialias: false, alpha: true, preserveDrawingBuffer: true });
r.setSize(S, S, false); r.setClearColor(0, 0);
r.outputColorSpace = THREE.LinearSRGBColorSpace; // the maps' bytes go through unchanged

const mat = (map) => new THREE.ShaderMaterial({ side: THREE.DoubleSide, uniforms: { map: { value: map }, mode: { value: 0 }, zr: { value: new THREE.Vector2() } },
  vertexShader: 'varying vec2 u; varying vec3 n; varying float z; void main(){ u=uv; n=normalize(normalMatrix*normal); vec4 v=modelViewMatrix*vec4(position,1.); z=-v.z; gl_Position=projectionMatrix*v; }',
  fragmentShader: `uniform sampler2D map; uniform int mode; uniform vec2 zr; varying vec2 u; varying vec3 n; varying float z;
    void main(){ vec3 m=normalize(n); if(m.z<0.) m=-m;
      if(mode==0) gl_FragColor=vec4(texture2D(map,u).rgb,1.);
      else if(mode==1) gl_FragColor=vec4(m*.5+.5,1.);
      else gl_FragColor=vec4(vec3((z-zr.x)/(zr.y-zr.x)),1.); }` });

let tree = null;
async function load(url, node) {
  const g = await new GLTFLoader().loadAsync(url);
  tree = [];
  const src = g.scene.children[node] || g.scene;
  src.traverse((o) => { if (!o.isMesh) return;
    const m = mat(o.material.map); if (o.material.map) { o.material.map.colorSpace = THREE.NoColorSpace; o.material.map.anisotropy = 8; }
    const ix = o.geometry.index.array, P = o.geometry.attributes.position.array, nv = P.length / 3;
    // connected pieces (a leaf, a twig): kept or dropped whole, so no leaf is cut through
    const par = new Uint32Array(nv); for (let i = 0; i < nv; i++) par[i] = i;
    const find = (a) => { while (par[a] !== a) { par[a] = par[par[a]]; a = par[a]; } return a; };
    for (let i = 0; i < ix.length; i += 3) { const a = find(ix[i]); par[find(ix[i + 1])] = a; par[find(ix[i + 2])] = a; }
    const c = new Float32Array(nv * 4);
    for (let i = 0; i < nv; i++) { const k = find(i) * 4; c[k] += P[i * 3]; c[k + 1] += P[i * 3 + 1]; c[k + 2] += P[i * 3 + 2]; c[k + 3]++; }
    tree.push({ name: o.material.name, geo: o.geometry, m, ix, P, find, c, leaf: /lea|twig/.test(o.material.name) });
  });
  return tree.map((t) => [t.name, t.ix.length / 3]);
}

// k-means of the leaf pieces: K leaf clusters {c: centre, r: 80th percentile radius, n: pieces}, deterministic
let clus = null;
function clusters(K) {
  const Q = [];
  for (const t of tree) { if (!t.leaf) continue; for (let i = 0; i < t.c.length; i += 4) { const w = t.c[i + 3]; if (w) Q.push(t.c[i] / w, t.c[i + 1] / w, t.c[i + 2] / w); } }
  const N = Q.length / 3, C = new Float64Array(K * 3), who = new Uint16Array(N);
  for (let k = 0; k < K; k++) { const i = Math.floor((k + 0.5) * N / K); C[k * 3] = Q[i * 3]; C[k * 3 + 1] = Q[i * 3 + 1]; C[k * 3 + 2] = Q[i * 3 + 2]; }
  for (let it = 0; it < 14; it++) {
    const S3 = new Float64Array(K * 4);
    for (let i = 0; i < N; i++) { const x = Q[i * 3], y = Q[i * 3 + 1], z = Q[i * 3 + 2]; let b = 1e9, bk = 0;
      for (let k = 0; k < K; k++) { const a = C[k * 3] - x, c = C[k * 3 + 1] - y, d = C[k * 3 + 2] - z, e = a * a + c * c + d * d; if (e < b) { b = e; bk = k; } }
      who[i] = bk; S3[bk * 4] += x; S3[bk * 4 + 1] += y; S3[bk * 4 + 2] += z; S3[bk * 4 + 3]++; }
    for (let k = 0; k < K; k++) if (S3[k * 4 + 3]) for (let j = 0; j < 3; j++) C[k * 3 + j] = S3[k * 4 + j] / S3[k * 4 + 3];
  }
  const D = Array.from({ length: K }, () => []);
  for (let i = 0; i < N; i++) { const k = who[i]; D[k].push(Math.hypot(Q[i * 3] - C[k * 3], Q[i * 3 + 1] - C[k * 3 + 1], Q[i * 3 + 2] - C[k * 3 + 2])); }
  clus = D.map((d, k) => { d.sort((a, b) => a - b); return { c: [C[k * 3], C[k * 3 + 1], C[k * 3 + 2]], r: d[Math.floor(d.length * 0.8)] || 0, n: d.length }; });
  return clus;
}
const nearest = (x, y, z) => { let b = 1e9, bk = 0; clus.forEach(({ c }, k) => { const e = (c[0] - x) ** 2 + (c[1] - y) ** 2 + (c[2] - z) ** 2; if (e < b) { b = e; bk = k; } }); return bk; };
// the wood (trunk and thick limbs) in `tris` triangles, unindexed: [x, y, z, nx, ny, nz] per corner
async function wood(tris) {
  await MeshoptSimplifier.ready;
  const P = [], I = [];
  for (const t of tree) { if (t.leaf) continue; const o = P.length / 3; for (const v of t.P) P.push(v); for (const i of t.ix) I.push(i + o); }
  const pos = new Float32Array(P), [ix] = MeshoptSimplifier.simplifySloppy(new Uint32Array(I), pos, 3, null, tris * 3, 1);
  const g = new THREE.BufferGeometry(); g.setAttribute('position', new THREE.BufferAttribute(pos, 3)); g.setIndex(new THREE.BufferAttribute(ix, 1)); g.computeVertexNormals();
  const n = g.attributes.normal.array, out = [];
  for (const i of ix) for (const a of [pos, n]) for (let j = 0; j < 3; j++) out.push(a[i * 3 + j]);
  return out;
}

const V = (a) => new THREE.Vector3(...a);
const hash = (x, y, z) => { const s = Math.sin(x * 127.1 + y * 311.7 + z * 74.7) * 43758.5453; return s - Math.floor(s); };
// keep(p): amount inside the wanted region (> 0 keeps a piece); wood is cut per triangle, leaves by piece
function regions(o) {
  const c = V(o.c || [0, 0, 0]);
  const d = new THREE.Vector3();
  if (o.type === 'ball') return (x, y, z) => { d.set(x, y, z).sub(c); const l = d.length(); d.normalize();
    const lob = 0.78 + 0.22 * Math.sin(d.x * 5 + o.seed) * Math.sin(d.y * 6 + o.seed * 2) + 0.1 * (hash(x, y, z) - 0.5); return o.r * lob - l; };
  if (o.type === 'wedge') { const az = o.az * Math.PI / 180, w = o.w * Math.PI / 180;
    return (x, y, z) => { const R = Math.hypot(x - c.x, z - c.z); let a = Math.atan2(z - c.z, x - c.x) - az; a -= 2 * Math.PI * Math.round(a / (2 * Math.PI));
      const h = y - c.y - R * o.rise; return R > o.r0 && Math.abs(h) < o.h && Math.abs(a) < w * (0.55 + 0.45 * Math.min(1, 0.4 / Math.max(R, 0.05))) ? 1 : -1; }; }
  if (o.type === 'cluster') return (x, y, z) => (nearest(x, y, z) === o.k ? 1 : -1);
  return () => 1;
}
// o: {type, ..., eye: direction to the camera, up, center, hw, hh}
async function shot(o) {
  if (o.type === 'cluster') { // the o.nth fullest leaf cluster, seen from outside the crown
    const m = [0, 0, 0]; for (const q of clus) for (let j = 0; j < 3; j++) m[j] += q.c[j] / clus.length;
    const byN = clus.map((q, k) => [q.n, k]).sort((a, b) => b[0] - a[0]);
    o.k = byN[o.nth][1]; const q = clus[o.k].c; o.eye = [q[0] - m[0], Math.max(q[1] - m[1], 0) + 0.3, q[2] - m[2]]; o.up = [0, 1, 0]; o.square = true;
  }
  const keep = regions(o), sc = new THREE.Scene(), box = new THREE.Box3(), v = new THREE.Vector3();
  const f = V(o.eye).normalize(), rt = V(o.up).cross(f).normalize(), up = f.clone().cross(rt);
  let n = 0;
  const ext = [1e9, -1e9, 1e9, -1e9, 1e9, -1e9];
  for (const t of tree) {
    const { ix, P, c, find } = t, out = [], memo = new Map();
    for (let i = 0; i < ix.length; i += 3) {
      let k;
      if (t.leaf && o.type !== 'all') { const q = find(ix[i]); k = memo.get(q); if (k === undefined) { const j = q * 4, w = c[j + 3]; k = keep(c[j] / w, c[j + 1] / w, c[j + 2] / w); memo.set(q, k); } }
      else { const a = ix[i] * 3; k = keep(P[a], P[a + 1], P[a + 2]) - (o.wood || 0); }
      if (k > 0) { out.push(ix[i], ix[i + 1], ix[i + 2]);
        const a = ix[i] * 3; v.set(P[a], P[a + 1], P[a + 2]); const X = v.dot(rt), Y = v.dot(up), Z = v.dot(f);
        ext[0] = Math.min(ext[0], X); ext[1] = Math.max(ext[1], X); ext[2] = Math.min(ext[2], Y); ext[3] = Math.max(ext[3], Y); ext[4] = Math.min(ext[4], Z); ext[5] = Math.max(ext[5], Z); }
    }
    if (!out.length) continue; n += out.length / 3;
    const g = new THREE.BufferGeometry(); for (const a of ['position', 'normal', 'uv']) g.setAttribute(a, t.geo.attributes[a]); g.setIndex(new THREE.BufferAttribute(new Uint32Array(out), 1));
    const me = new THREE.Mesh(g, t.m); me.frustumCulled = false; sc.add(me);
  }
  let cx = (ext[0] + ext[1]) / 2, cy = (ext[2] + ext[3]) / 2, hw = (ext[1] - ext[0]) / 2 * 1.03, hh = (ext[3] - ext[2]) / 2 * 1.03;
  if (o.square) hw = hh = Math.max(hw, hh);
  if (o.axis !== undefined) { cx = V(o.axis).dot(rt); hw = Math.max(ext[1] - cx, cx - ext[0]) * 1.03; } // trunk or bough axis on the tile's middle
  const dz = ext[5] - ext[4] + 0.2;
  const cam = new THREE.OrthographicCamera(-hw, hw, hh, -hh, 0, dz);
  cam.position.copy(rt).multiplyScalar(cx).addScaledVector(up, cy).addScaledVector(f, ext[5] + 0.1);
  cam.up.copy(up); cam.lookAt(cam.position.clone().sub(f)); cam.updateMatrixWorld();
  const png = [];
  for (let mode = 0; mode < 3; mode++) { for (const t of tree) { t.m.uniforms.mode.value = mode; t.m.uniforms.zr.value.set(0, dz); } r.render(sc, cam); png.push(canvas.toDataURL('image/png')); }
  sc.traverse((m) => m.isMesh && m.geometry.dispose());
  return { n, hw, hh, dz, png, r: o.type === 'cluster' ? clus[o.k].r : 0 };
}
window.bake = { load, shot, clusters, wood };
