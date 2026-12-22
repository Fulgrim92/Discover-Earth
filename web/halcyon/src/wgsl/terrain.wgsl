// terrain.wgsl: clipmap grid mesh (one draw per level, geomorphed, skirted) and the per-realm terrain material.
//
// Material model: every realm builds an albedo, a roughness, an emission and a detail height gradient `dg`
// (world-space metres per metre). Detail is procedural and band-limited by the pixel footprint `fp` (an octave
// fades out before its wavelength drops under ~4 pixels), so close ground has grain, cracks and pebbles and far
// ground never shimmers. Layer transitions are height-blended (the taller layer wins) instead of soft noise mixes.
// Cost control: realm rows read once when one realm owns the pixel, occlusion comes from the baked concavity
// (no per-pixel horizon search), shadow steps drop with distance, and micro detail only runs where it is visible.

struct VOut {
  @builtin(position) pos: vec4f,
  @location(0) wp: vec3f,
  @location(1) @interpolate(flat) lvl: u32,
}

@vertex fn vs(@builtin(vertex_index) vi: u32, @builtin(instance_index) li: u32) -> VOut {
  let G = i32(FR.misc.y);
  let W = u32(G + 3);
  var ix = i32(vi % W) - 1;
  var iz = i32(vi / W) - 1;
  let skirt = ix < 0 || iz < 0 || ix > G || iz > G;
  ix = clamp(ix, 0, G); iz = clamp(iz, 0, G);
  let mc = FR.mc[li];
  let s = mc.z;
  let hg = G / 2;
  let gp = mc.xy + vec2f(f32(ix - hg), f32(iz - hg)) * s;
  let half = f32(hg) * s;
  let cam = VW.cam.xyz;
  let dc = max(abs(gp.x - cam.x), abs(gp.y - cam.z)) / half;
  var m = clamp((dc - 0.62) / 0.26, 0.0, 1.0);
  if (li + 1u >= nLevels()) { m = 0.0; }
  let odd = vec2f(f32(ix & 1), f32(iz & 1));
  let p = gp - odd * s * m;
  // never sample a level whose baked square does not hold this vertex (stale or not baked yet after a jump):
  // FR.lv only moves when the level is rebaked, so clipLevel falls back to the coarser level until it is ready
  var h = 0.0;
  if (!isOff(OFF_TVERT)) {
    let lh = clipLevel(p, li, 1.0);
    h = clipH(lh, p);
    if (m > 0.0 && lh == li) { h = mix(h, clipH(clipLevel(p, li + 1u, 1.0), p), m); }
  }
  if (skirt) { h -= s * 1.5 + 2.0; }
  var o: VOut;
  o.wp = vec3f(p.x, h, p.y);
  o.pos = VW.vp * vec4f(o.wp - cam, 1.0);
  o.lvl = li;
  return o;
}

struct FOut { @location(0) c: vec4f, @location(1) d: vec4f }

// realm field: one row read when a single realm owns the point (most pixels), the full blend otherwise
fn bfx(r: RWt, f: u32) -> vec4f {
  if (r.id[1] < 0) { return RT[u32(r.id[0]) * ROW + f]; }
  return bf(r, f);
}

// profiling switches (View.skew.w; main.js staged tvars=, tools/tcost.mjs): 0 in play
fn tprof(b: u32) -> bool { return (u32(VW.skew.w) & b) != 0u; }

// Realm-group specialisation experiment (URL trg=<realm ids>, fx/terrain.js; bench only): the deferred shade pipeline
// is compiled with TRG holding only those realms' bits, so the other realms' material blocks are constant-false and
// the compiler drops them: if the shade pass is limited by register pressure (one VGPR budget for the largest of all
// realm paths), a frame that shows only those realms runs faster with the same picture. All bits set in play.
override TRG: u32 = 0xffffffffu;
fn trg(w: f32, r: u32) -> f32 { return select(0.0, w, ((TRG >> r) & 1u) != 0u); }
// the light rows of a pixel's realm blend (S0-S3, S5-S7); camP: the camera's own pure realm (the uniform block's
// rows). Far ground takes the light of the sky the camera sees (the camera realm's row): a neighbour realm on the
// horizon is not sunlit under this realm's night sky (no pale sunlit pillars on the Aurora Ice horizon)
fn lightRows(rw: RWt, camP: bool, dist: f32, s0: ptr<function, vec4f>, s1: ptr<function, vec4f>, s2: ptr<function, vec4f>,
    s3: ptr<function, vec4f>, s5: ptr<function, vec4f>, s6: ptr<function, vec4f>, s7: ptr<function, vec4f>) {
  var S0v = FR.row[S0]; var S1v = FR.row[S1]; var S2v = FR.row[S2]; var S3v = FR.row[S3];
  var S5v = FR.row[S5]; var S6v = FR.row[S6]; var S7v = FR.row[S7];
  if (!camP) {
    S0v = bfx(rw, S0); S1v = bfx(rw, S1); S2v = bfx(rw, S2); S3v = bfx(rw, S3);
    S5v = bfx(rw, S5); S6v = bfx(rw, S6); S7v = bfx(rw, S7);
  }
  let fcam = sstep(1500.0, 4000.0, dist);
  if (fcam > 0.0 && !camP) {
    S0v = mix(S0v, FR.row[S0], fcam); S1v = mix(S1v, FR.row[S1], fcam); S2v = mix(S2v, FR.row[S2], fcam);
    S3v = mix(S3v, FR.row[S3], fcam); S5v = mix(S5v, FR.row[S5], fcam); S6v = mix(S6v, FR.row[S6], fcam);
    S7v = mix(S7v, FR.row[S7], fcam);
  }
  *s0 = S0v; *s1 = S1v; *s2 = S2v; *s3 = S3v; *s5 = S5v; *s6 = S6v; *s7 = S7v;
}
// band-limit weight for a feature of wavelength lam (m) at pixel footprint fp (m)
fn bl(lam: f32, fp: f32) -> f32 { return sstep(1.5 * fp, 4.0 * fp, lam); }


// Counted noise (gCost, dbg=24 and the tcost=1 instrumentation): estimated work in units of one 2D value noise with
// gradient, the cost of four integer hashes and a quintic blend. On RDNA2 an integer multiply runs at a quarter rate,
// so a hash (5 multiplies, 7 shifts and xors) is ~0.22 units and an 8-hash 3D noise ~2.2.
fn cvnd(p: vec2f, s: u32) -> vec3f { gCost += 1.0; return vnoised(p, s); }
fn cvn(p: vec2f, s: u32) -> f32 { gCost += 1.0; return vnoised(p, s).x; }
fn chf(x: i32, y: i32, s: u32) -> f32 { gCost += 0.22; return hf(x, y, s); }
fn cfbm2(p: vec2f, s: u32) -> f32 { gCost += 2.0; return fbm(p, 2, s); }
// cvn(vec2f(x, f32(row)), s) for an integral row: there u.y = 0, so only the two corners of that row count (the same
// number; half the hashes)
fn cvnRow(x: f32, row: i32, s: u32) -> f32 {
  if (!KN_HASHV || !KN_SWALL) { return cvn(vec2f(x, f32(row)), s); } // bench knobs hashv=0, swall=0: as in 4763cd4
  gCost += 0.5;
  let i = floor(x); let f = x - i;
  let u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
  let x0 = u32(i32(i)) * HK1; let yk = (u32(row) * HK2) ^ (s * HK3);
  let a = hfFin(x0 ^ yk) * 2.0 - 1.0;
  let b = hfFin((x0 + HK1) ^ yk) * 2.0 - 1.0;
  return a + (b - a) * u;
}
// a noise term under a weight (band limit, mask): w x noise, not evaluated where w is 0 (same value)
fn wvn(p: vec2f, s: u32, w: f32) -> f32 { if (w <= 0.0) { return 0.0; } return cvn(p, s) * w; }

// 3D value noise with analytic gradient: (value in [-1,1], d/dx, d/dy, d/dz)
fn vn3d(p: vec3f) -> vec4f {
  gCost += 2.2;
  let i = floor(p); let f = p - i;
  let u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
  let du = 30.0 * f * f * (f * (f - 2.0) + 1.0);
  let hc = hf3Cell(i32(i.x), i32(i.y), i32(i.z)); // the 8 corner hashes, sharing their products (common.wgsl)
  let a = hc.a.x; let b = hc.a.y; let c = hc.a.z; let d = hc.a.w;
  let e = hc.b.x; let g = hc.b.y; let k = hc.b.z; let l = hc.b.w;
  let k1 = b - a; let k2 = c - a; let k3 = e - a; let k4 = a - b - c + d; let k5 = a - c - e + k; let k6 = a - b - e + g;
  let k7 = -a + b + c - d + e - g - k + l;
  let v = a + k1 * u.x + k2 * u.y + k3 * u.z + k4 * u.x * u.y + k5 * u.y * u.z + k6 * u.z * u.x + k7 * u.x * u.y * u.z;
  let gr = du * vec3f(k1 + k4 * u.y + k6 * u.z + k7 * u.y * u.z, k2 + k5 * u.z + k4 * u.x + k7 * u.z * u.x,
                      k3 + k6 * u.x + k5 * u.y + k7 * u.x * u.y);
  return vec4f(v * 2.0 - 1.0, gr * 2.0);
}

// ---- photo-scanned detail (fx/scans.js): what noise cannot draw, the joints and chipped faces of real rock ----
const SCAN_BEGIN: i32 = 0;
@group(2) @binding(7) var scanT: texture_2d_array<f32>; // cliff, rock, turf: normal xy, brightness / 2
@group(2) @binding(8) var scanS: sampler;
const SCAN: bool = true;
// One tap of a scan without a visible repeat: hex tiling after Mikkelsen, "Practical Real-Time Hex-Tiling" (JCGT 2022;
// demo code MIT). Each hexagon reads the scan at its own offset and the three nearest blend by sharpened weights. No
// rotation: joints stay vertical and beds level. Returns (slope along u, slope along -v, brightness ratio).
fn scanTap(l: i32, uv: vec2f, lod: f32) -> vec3f {
  let g = uv * 2.2;
  let sk = vec2f(g.x - g.y * 0.57735027, g.y * 1.15470054);
  let b = floor(sk); let f = sk - b;
  let z = 1.0 - f.x - f.y;
  let s = select(0.0, 1.0, z < 0.0); let s2 = 2.0 * s - 1.0;
  var w = pow(max(vec3f(-z * s2, s - f.y * s2, s - f.x * s2), vec3f(0.0)), vec3f(6.0));
  w /= w.x + w.y + w.z;
  let id = vec2i(b); let si = i32(s);
  var r = vec3f(0.0); var ws = 0.0;
  for (var i = 0; i < 3; i++) {
    if (w[i] < 0.05) { continue; }
    var c = id + vec2i(si, si);
    if (i == 1) { c = id + vec2i(si, 1 - si); } else if (i == 2) { c = id + vec2i(1 - si, si); }
    let o = vec2f(chf(c.x, c.y, 610u), chf(c.x, c.y, 611u));
    r += textureSampleLevel(scanT, scanS, uv + o, l, lod).xyz * w[i]; ws += w[i];
  }
  r /= ws; gCost += 3.0;
  let n = r.xy * 2.0 - 1.0;
  return vec3f(-n / sqrt(max(1.0 - dot(n, n), 0.09)), 2.0 * r.z);
}
const SCAN_END: i32 = 0;
var<private> gScanN: vec3f; // the ground normal (terrainShade), picks the projection planes
// a scan on any face, tile m wide: projected along the one to three axes the face looks down; (brightness, dH/dp)
fn scanTri(l: i32, p: vec3f, size: f32, fp: f32) -> vec4f {
  let lod = max(log2(fp * 1024.0 / size) - 0.5, 0.0);
  var w = pow(abs(gScanN), vec3f(5.0)); w /= w.x + w.y + w.z;
  w = max(w - 0.08, vec3f(0.0)); w /= w.x + w.y + w.z;
  var r = vec4f(0.0); let q = p / size;
  if (w.x > 0.0) { let t = scanTap(l, vec2f(q.z, -q.y), lod); r += vec4f(t.z, 0.0, t.y, t.x) * w.x; }
  if (w.z > 0.0) { let t = scanTap(l, vec2f(q.x, -q.y) + 0.37, lod); r += vec4f(t.z, t.x, t.y, 0.0) * w.z; }
  if (w.y > 0.0) { let t = scanTap(l, q.xz + 0.71, lod); r += vec4f(t.z, t.x, 0.0, -t.y) * w.y; }
  return r;
}
// rockDetail from the scans: the jointed face at 61 m (buttresses and ledges, read from hundreds of metres) and at
// 14 m, and the close surface at 2.7 m
var<private> gFir: f32 = 0.0; // Alpine Crown: share of the cells here that hold a fir (flora.wgsl place)
// sunlight left by the firs between p and the sun: each is a cone standing in its hashed cell
fn firShade(q: vec2f, L: vec3f, grad: vec2f, keep: f32, y: f32) -> f32 {
  if (L.y < 0.05 || FR.time.w < 0.5) { return 1.0; }
  let ll = max(length(L.xz), 1e-3); let Lh = L.xz / ll; let sd = vec2f(-Lh.y, Lh.x); let tn = L.y / ll;
  let hx = firHx(y); var s = 1.0;
  // walk the grid along its axis nearer the sun's bearing, three cells across at each step: every cell once (steps
  // along the bearing itself met some cells twice and skipped others, which showed as blocks in the shade)
  let ax = select(0, 1, abs(Lh.y) > abs(Lh.x)); let g = q / FIR_CELL; let base = vec2i(floor(g));
  let dir = select(-1, 1, Lh[ax] > 0.0); let rise = Lh[1 - ax] / abs(Lh[ax]);
  let n = min(i32(21.0 / tn * abs(Lh[ax]) / FIR_CELL) + 2, 7);
  for (var i = 0; i < n; i++) {
    let mid = i32(floor(g[1 - ax] + rise * f32(i)));
    for (var j = -1; j <= 1; j++) {
      var c = vec2i(0); c[ax] = base[ax] + dir * i; c[1 - ax] = mid + j;
      let h = hu(c.x, c.y, FIR_SEED);
      // (keep is this pixel's, not the tree's: a tree near the threshold fades its shadow instead of cutting it off)
      let on = clamp((keep - firRand(h, 4u)) * 10.0 + 0.5, 0.0, 1.0);
      if (on <= 0.0) { continue; }
      let d = (vec2f(c) + vec2f(firRand(h, 1u), firRand(h, 2u))) * FIR_CELL - q;
      let H = firTall(h, hx);
      let along = dot(d, Lh);
      let v = (along * tn - dot(grad, d)) / H;                       // where the sun ray passes the tree, 0 foot .. 1 top
      let w = min(H * 0.24 * (1.0 - v), 3.4);
      s *= 1.0 - 0.72 * on * sstep(w + 0.9, w - 1.1, abs(dot(d, sd))) * sstep(-0.04, 0.06, v) * sstep(1.0, 0.92, v) * sstep(36.0, 28.0, along);
    }
  }
  return s;
}

fn rockScan(p: vec3f, fp: f32, sc: f32, cr: f32) -> vec4f {
  let big = scanTri(0, p, 14.0 * sc, fp);
  var a = pow(max(big.x, 0.05), 1.35); var g = big.yzw * (0.7 + 0.5 * cr); // (joints read in shade by tone alone)
  let far = scanTri(0, p + vec3f(9.0, 23.0, 5.0), 61.0 * sc, fp);
  a *= pow(max(far.x, 0.05), 1.2); g += far.yzw * (0.8 + 0.5 * cr);
  let wf = bl(0.5 * sc, fp);
  if (wf > 0.0) {
    let s = scanTri(1, p, 2.7 * sc, fp);
    a *= mix(1.0, s.x, wf); g += s.yzw * wf;
  }
  return vec4f(clamp(a, 0.3, 1.5), g);
}

// rock surface: lumps, grain and cracks from 3D noise (no stretching on cliffs). Returns (albedo factor, dH/dp).
// sc scales the pattern (basalt fine, limestone coarse); cr is the crack strength.
// two fixed 3D rotations (orthonormal) that take value noise off the world axes: its lattice otherwise shows as
// rounded square tiles on flat faces (zero-contours of axis-aligned value noise), a jigsaw on lit pillar walls
const RQ1 = mat3x3f(0.6667, 0.6667, -0.3333, -0.3333, 0.6667, 0.6667, 0.6667, -0.3333, 0.6667);
const RQ2 = mat3x3f(0.36, 0.48, -0.8, -0.8, 0.6, 0.0, 0.48, 0.64, 0.6);
fn rockDetail(p: vec3f, fp: f32, sc: f32, cr: f32, fine: bool) -> vec4f {
  var a = 1.0; var g = vec3f(0.0);
  // mid-scale fracture at 30 m and 10 m: ridged facets. A height of 1 - |n| has a sharp crease where the noise
  // crosses zero, so the slope flips across it: blocky, fractured faces with lit and shaded planes and dark joints
  // where a cliff is tens to hundreds of pixels tall, instead of smooth plastic between the mesh's own folds. Each
  // facet takes its own tone (weathered or fresh rock). 3D and rotated: no streaks down a face, no lattice.
  let lF = 30.0 * sc; let wF = bl(lF, fp) * cr;
  if (wF > 0.0 && !SCAN) {
    let f0 = vn3d(RQ2 * (p / lF) + vec3f(11.0, 3.0, 7.0));
    g -= sign(f0.x) * (transpose(RQ2) * f0.yzw) * (0.32 * wF);
    a += (0.14 * f0.x - 0.2 * (1.0 - sstep(0.0, 0.18, abs(f0.x)))) * wF;
    let lG = 10.0 * sc; let wG = bl(lG, fp) * cr;
    if (wG > 0.0) {
      let g0 = vn3d(RQ1 * (p / lG) + f0.yzw * 0.15 + vec3f(3.0, 13.0, 5.0));
      g -= sign(g0.x) * (transpose(RQ1) * g0.yzw) * (0.28 * wG);
      a += (0.08 * g0.x - 0.16 * (1.0 - sstep(0.0, 0.15, abs(g0.x)))) * wG;
    }
  }
  if (SCAN) { let s = rockScan(p, fp, sc, cr); return vec4f(clamp(a * s.x, 0.25, 1.52), g + s.yzw); }
  let l0 = 3.1 * sc; let w0 = bl(l0, fp);
  if (w0 > 0.0) {
    let n0 = vn3d(RQ1 * (p / l0) + vec3f(0.0, 0.0, 17.0));
    let n = vec4f(n0.x, transpose(RQ1) * n0.yzw);  // gradient back to world axes
    g += n.yzw * (0.35 * w0);                 // lumps: 0.35 l0 amplitude
    a += n.x * 0.1 * w0;
    // cracks: thin dark grooves where a second, rotated and lump-warped noise crosses zero
    let m0 = vn3d(RQ2 * (p / (l0 * 0.8)) + n0.yzw * 0.25 + vec3f(31.0, 7.0, 0.0));
    let m = vec4f(m0.x, transpose(RQ2) * m0.yzw);
    let cw = 0.09;
    let inC = 1.0 - sstep(0.0, cw, abs(m.x));
    g += sign(m.x) * m.yzw * (0.6 * inC * cr * w0);
    a -= inC * 0.45 * cr * w0;
  }
  if (fine) {
  let l1 = 0.42 * sc; let w1 = bl(l1, fp);
  if (w1 > 0.0) {
    let n0 = vn3d(RQ2 * (p / l1));
    let n = vec4f(n0.x, transpose(RQ2) * n0.yzw);
    g += n.yzw * (0.09 * w1);
    a += n.x * 0.12 * w1;
  }
  let l2 = 0.11 * sc; let w2 = bl(l2, fp);
  if (w2 > 0.0) {
    let n0 = vn3d(RQ1 * (p / l2) + vec3f(5.0, 3.0, 1.0));
    let n = vec4f(n0.x, transpose(RQ1) * n0.yzw);
    g += n.yzw * (0.07 * w2);
    a += n.x * 0.08 * w2;
  }
  }
  return vec4f(a, g);
}
// Stone Forest walls (slope >= 0.75, a pure Stone pixel): the coarse fracture, lumps and cracks of rockDetail in 3D,
// the two fine grain octaves (1.1 m and 0.3 m at the pillars' scale 1.6) as 2D noise in the wall's own plane (u along
// the contour, h up, stretched like the 3D pattern): on a vertical face that is the same grain, from a 2D noise each
// (1 unit) instead of a 3D one (2.2). tg: the contour tangent (xz). p is the stretched point rockDetail takes.
fn rockStoneWall(p: vec3f, fp: f32, u: f32, tg: vec2f) -> vec4f {
  var r = rockDetail(p, fp, 1.6, 0.6, false);
  if (SCAN) { return r; }
  let l1 = 0.42 * 1.6; let w1 = bl(l1, fp);
  if (w1 > 0.0) {
    let n = cvnd(rotq(vec2f(u, p.y) * (1.0 / l1)) + vec2f(2.3, 8.1), 296u);
    let gq = rotT(n.yz);
    r += vec4f(n.x * 0.12, vec3f(tg.x * gq.x, gq.y, tg.y * gq.x) * 0.09) * w1;
  }
  let l2 = 0.11 * 1.6; let w2 = bl(l2, fp);
  if (w2 > 0.0) {
    let n = cvnd(rotq(rotq(vec2f(u, p.y) * (1.0 / l2))) + vec2f(5.0, 3.0), 297u);
    let gq = rotT(rotT(n.yz));
    r += vec4f(n.x * 0.08, vec3f(tg.x * gq.x, gq.y, tg.y * gq.x) * 0.07) * w2;
  }
  return r;
}

// ground surface (soil, turf): 2D bumps in xz, band-limited. Returns (height-ish value, dH/dx, dH/dz, 0)
fn groundDetail(xz: vec2f, fp: f32) -> vec4f {
  var v = 0.0; var g = vec2f(0.0);
  if (SCAN) { // the turf scan at two sizes, so neither tile shows
    let wa = bl(0.6, fp);
    if (wa > 0.0) { let s = scanTap(2, xz * (1.0 / 2.1), max(log2(fp * 1024.0 / 2.1) - 0.5, 0.0)); g += vec2f(s.x, -s.y) * (0.4 * wa); v += (s.z - 1.0) * 1.6 * wa; }
    let wb = bl(2.0, fp);
    if (wb > 0.0) { let s = scanTap(2, rotq(xz) * (1.0 / 9.3), max(log2(fp * 1024.0 / 9.3) - 0.5, 0.0)); g += rotT(vec2f(s.x, -s.y)) * (0.15 * wb); v += (s.z - 1.0) * 1.0 * wb; }
    return vec4f(clamp(v, -1.5, 1.8), g, 0.0);
  }
  let w0 = bl(1.7, fp);
  // rotated domains (rotq, ~37 deg; its transpose brings the gradient back), never on world axes
  if (w0 > 0.0) { let n = cvnd(rotq(xz * (1.0 / 1.7)), 230u); g += rotT(n.yz) * (0.07 * w0); v += n.x * 0.5 * w0; }
  let w1 = bl(0.55, fp);
  if (w1 > 0.0) { let n = cvnd(rotq(rotq(xz * (1.0 / 0.55))), 231u); g += rotT(rotT(n.yz)) * (0.07 * w1); v += n.x * 0.3 * w1; }
  let w2 = bl(0.16, fp);
  if (w2 > 0.0) { let n = cvnd(rotq(xz * (1.0 / 0.16)) + vec2f(3.7, 1.3), 232u); g += rotT(n.yz) * (0.05 * w2); v += n.x * 0.2 * w2; }
  return vec4f(v, g, 0.0);
}

// pebbles / scree: domed stones on a jittered grid (cell c in m). Returns (stone height 0..1, dH/dx, dH/dz, tone)
// (only the cells whose stone can reach q are visited: a stone's centre lies 0.15-0.85 into its cell and its radius
// is under 0.72, so the row or column of cells on the far side of q is out of reach unless q is within 0.42-0.58 of
// its cell, and a centre 0.72 or more away needs no radius hash; same result as the full 3x3, about half the hashes)
fn pebbles(xz: vec2f, c: f32) -> vec4f {
  let q = xz / c;
  let g = floor(q);
  let f = q - g;
  var best = vec4f(0.0, 0.0, 0.0, 0.5);
  let i0 = select(-1, 0, f.x > 0.58); let i1 = select(1, 0, f.x < 0.42);
  let j0 = select(-1, 0, f.y > 0.58); let j1 = select(1, 0, f.y < 0.42);
  for (var j = j0; j <= j1; j++) {
    for (var i = i0; i <= i1; i++) {
      let ci = i32(g.x) + i; let cj = i32(g.y) + j;
      let pt = vec2f(f32(ci), f32(cj)) + 0.15 + 0.7 * vec2f(chf(ci, cj, 400u), chf(ci, cj, 401u));
      let e = q - pt;
      if (dot(e, e) < 0.5185) {
        let r = 0.42 + 0.3 * chf(ci, cj, 402u);
        let d = e / r;
        let dd = dot(d, d);
        if (dd < 1.0) {
          let s = sqrt(1.0 - dd);
          let hh = s * r;
          if (hh > best.x) { best = vec4f(hh, -d / max(s, 0.15) * 0.9, chf(ci, cj, 403u)); }
        }
      }
    }
  }
  return best;
}

// mixed stone sizes for scree and talus: blocks of ~1.2 m (rotated lattice) among cobbles of ~0.35 m, the blocks where
// big is 1; returns (height above the gaps, gradient xz in world axes, tone 0..1) and the band-limit weight in .w of o2
// (the blocks do not depend on big: the base scree and the Home talus of one pixel share them through gBlk)
var<private> gBlk: vec4f;
var<private> gBlkOK: bool = false;
var<private> gRag: f32;
var<private> gRagOK: bool = false;
fn stones(xz: vec2f, fp: f32, big: f32, o2: ptr<function, f32>) -> vec4f {
  if (!gBlkOK) { let b = pebbles(rotq(xz) + 31.7, 1.2); gBlk = vec4f(b.x, rotT(b.yz), b.w); gBlkOK = true; }
  var st = gBlk;
  var pw = bl(1.2, fp);
  if (fp < 0.12 && (st.x < 0.05 || big < 0.5)) {
    let ws = bl(0.35, fp) * (1.0 - big * sstep(0.0, 0.08, st.x));
    if (ws > 0.0) { st = mix(st, pebbles(xz, 0.35), ws); pw = mix(pw, bl(0.35, fp), ws); }
  }
  *o2 = pw;
  return st;
}

// ragged-edge noise of scree and talus rims (one evaluation per pixel, shared)
fn ragged(xz: vec2f) -> f32 {
  if (!gRagOK) { gRag = cvn(rotq(xz * (1.0 / 1.3)) + 4.7, 267u); gRagOK = true; }
  return gRag;
}

// irregular salt polygons (1-3 m): distance to the nearest cell edge in cell units (mirrored in composite.wgsl)
fn saltEdge(xz: vec2f) -> f32 {
  let q = xz * (1.0 / 2.1);
  let g = floor(q);
  var d1 = 9.0; var d2 = 9.0;
  for (var j = -1; j <= 1; j++) {
    for (var i = -1; i <= 1; i++) {
      let ci = i32(g.x) + i; let cj = i32(g.y) + j;
      let pt = vec2f(f32(ci), f32(cj)) + 0.1 + 0.8 * vec2f(chf(ci, cj, 410u), chf(ci, cj, 411u));
      let d = length(q - pt);
      if (d < d1) { d2 = d1; d1 = d; } else if (d < d2) { d2 = d; }
    }
  }
  return (d2 - d1) * 0.5;
}

fn ggx(n: vec3f, v: vec3f, l: vec3f, rough: f32, f0: f32) -> f32 {
  let hv = normalize(v + l);
  let nh = max(dot(n, hv), 0.0); let nl = max(dot(n, l), 0.0); let nv = max(dot(n, v), 1e-3);
  let a = max(rough * rough, 0.002); let a2 = a * a;
  let dd = nh * nh * (a2 - 1.0) + 1.0;
  let D = a2 / (PI * dd * dd);
  let k = a * 0.5;
  let Gv = nv / (nv * (1.0 - k) + k); let Gl = nl / (nl * (1.0 - k) + k);
  let F = f0 + (1.0 - f0) * pow(1.0 - max(dot(hv, v), 0.0), 5.0);
  return D * Gv * Gl * F / (4.0 * nv + 1e-3) ;
}

// ---- Painted Range strata ----
// same as terrfn.wgsl strataTilt (the terrain module does not include terrfn): keep the two in step
fn strataTilt(p: vec2f) -> f32 {
  return 0.035 * (p.x * 0.83 + p.y * 0.55) + 80.0 * cvn(p * (1.0 / 1900.0), 34u) + 18.0 * cvn(p * (1.0 / 560.0), 35u);
}
// Beds: each 6.5 m cycle holds three beds of hashed thickness. The formation tone drifts slowly up the section
// (rust and ochre dominate, buff and cream are accents) and the thinnest bed of a cycle is sometimes a teal or plum
// seam. Saturation is mineral: chroma in the midtones, never candy.
fn danxia(t: f32) -> vec3f {
  let x = clamp(t, 0.0, 1.0) * 5.0;
  let i = floor(x); let f = x - i;
  // measured-style albedos of Zhangye sandstones: maroon mudstone, brick red, orange, ochre, buff (r/g 1.2-2.6)
  var c0 = vec3f(0.17, 0.075, 0.055); var c1 = vec3f(0.3, 0.12, 0.08);
  if (i >= 1.0) { c0 = c1; c1 = vec3f(0.4, 0.19, 0.11); }
  if (i >= 2.0) { c0 = c1; c1 = vec3f(0.45, 0.29, 0.16); }
  if (i >= 3.0) { c0 = c1; c1 = vec3f(0.47, 0.38, 0.25); }
  if (i >= 4.0) { c0 = c1; c1 = vec3f(0.55, 0.49, 0.38); }
  return mix(c0, c1, sstep(0.0, 1.0, f));
}
// the strata tone over a height span fwh (two taps; a cycle-averaged tone once beds are sub-pixel)
fn strataFar(s: f32) -> vec3f { return danxia(0.4 + 0.42 * (cvn(vec2f(floor(s / 6.5) * 0.23, 3.7), 312u))); }
fn strataSpan(s: f32, fwh: f32) -> vec3f {
  let sp = min(fwh, 2.0) * 0.35;
  let sc = 0.5 * (strataAt(s - sp) + strataAt(s + sp));
  return mix(sc, strataFar(s) * 1.05, sstep(1.2, 4.0, fwh));
}
fn strataAt(s: f32) -> vec3f {
  let x = s * (1.0 / 6.5);
  let k = floor(x); let fr = x - k;
  let ki = i32(k);
  let b1 = 0.14 + 0.32 * chf(ki, 1, 310u);
  let b2 = min(b1 + 0.1 + 0.42 * chf(ki, 2, 311u), 0.93);
  var bed = 0; var th = b1;
  if (fr > b1) { bed = 1; th = b2 - b1; }
  if (fr > b2) { bed = 2; th = 1.0 - b2; }
  let F = cvn(vec2f(k * 0.23, 3.7), 312u) + 0.35 * cvn(vec2f(k * 0.9, 1.3), 316u);
  let off = chf(ki, 3 + bed, 313u) - 0.5;
  var c = danxia(0.4 + 0.42 * F + off * 0.32);
  // rare mineral seams in thin beds
  let sh = chf(ki, 10 + bed, 314u);
  if (th < 0.24 && sh < 0.3) {
    c = select(vec3f(0.08, 0.16, 0.13), vec3f(0.19, 0.075, 0.11), sh < 0.13);
  }
  return c * (0.9 + 0.2 * chf(ki, 20 + bed, 315u));
}


// Everything read from a level other than l0 is cross-faded by the same edge weight e as the l0 data, so no
// material or shading input switches at a level boundary (no hard seams where blurry meets sharp ground).
// concavity (per texel) at the first level >= lmin covering p
fn concL(lmin: u32, l0: u32, e: f32, p: vec2f) -> f32 {
  let a = clipLevel(p, max(l0, lmin), 4.0);
  var c = clipS(a, p).w / FR.lv[a].z;
  if (e > 0.0 && l0 + 1u >= lmin && l0 + 1u < nLevels()) {
    let b = clipLevel(p, l0 + 1u, 4.0);
    c = mix(c, clipS(b, p).w / FR.lv[b].z, e);
  }
  return c;
}
// baked shade `off` levels above l0
fn shadeL(off: u32, l0: u32, e: f32, p: vec2f) -> vec4f {
  let n = nLevels() - 1u;
  var s = clipSH(clipLevel(p, min(l0 + off, n), 4.0), p);
  if (e > 0.0 && l0 + off < n) { s = mix(s, clipSH(clipLevel(p, l0 + off + 1u, 4.0), p), e); }
  return s;
}
// pure rotation by ~36.9 deg (rot2 in common.wgsl also scales by 2.03): takes value noise off the world axes
fn rotq(q: vec2f) -> vec2f { return vec2f(0.8 * q.x - 0.6 * q.y, 0.6 * q.x + 0.8 * q.y); }
fn rotT(q: vec2f) -> vec2f { return vec2f(0.8 * q.x + 0.6 * q.y, -0.6 * q.x + 0.8 * q.y); } // inverse of rotq
fn lvlColor(l: u32) -> vec3f {
  var c = array<vec3f, 9>(vec3f(1.0), vec3f(1.0, 0.1, 0.1), vec3f(1.0, 0.55, 0.1), vec3f(1.0, 1.0, 0.1), vec3f(0.2, 1.0, 0.2),
    vec3f(0.1, 1.0, 1.0), vec3f(0.2, 0.3, 1.0), vec3f(0.7, 0.2, 1.0), vec3f(0.45));
  return c[min(l, 8u)];
}

// ---- deferred terrain shading ----
// The terrain mesh is dense (sliver triangles at grazing angles) and the material is heavy, so the raster pass only
// marks coverage (fs: colour 0, dist.y = 1) and fsShade, a full-screen pass after the opaque pass, shades each pixel
// once from a terrain sample's depth and adds colour x terrain coverage into the resolved scene. Flora, fauna and the
// drone stay in the MSAA pass, so edges against them and the sky keep their sample coverage. Where the terrain
// samples of a pixel lie at clearly different depths (a ridge in front of far ground) both are shaded and weighted.
@fragment fn fs(in: VOut) -> FOut {
  var o: FOut;
  o.c = vec4f(0.0, 0.0, 0.0, 1.0);
  o.d = vec4f(length(VW.cam.xyz - in.wp), 1.0, 0.0, 1.0);
  return o;
}

@group(2) @binding(0) var tDistMS: texture_multisampled_2d<f32>; // the opaque pass's dist target (y: terrain mark)
@group(2) @binding(1) var tDepthMS: texture_depth_multisampled_2d;
const TNS: i32 = 4; // samples (terrain.js rewrites these three declarations for msaa 1)

@vertex fn vsFull(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  let uv = vec2f(f32((i << 1u) & 2u), f32(i & 2u));
  return vec4f(uv * 2.0 - 1.0, 0.0, 1.0);
}
fn unproject(fragXY: vec2f, z: f32) -> vec3f {
  let uv = fragXY * VW.size.zw;
  let r = VW.ivp * vec4f(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, z, 1.0);
  return VW.cam.xyz + r.xyz / r.w;
}
@fragment fn fsShade(@builtin(position) fpos: vec4f) -> @location(0) vec4f {
  let px = vec2i(fpos.xy);
  var n0 = 0.0; var n1 = 0.0; var z0 = -1.0; var z1 = -1.0;
  for (var s = 0; s < TNS; s++) {
    if (textureLoad(tDistMS, px, s).y > 0.5) {
      let z = textureLoad(tDepthMS, px, s);
      if (z0 < 0.0) { z0 = z; n0 = 1.0; }
      else if (abs(z - z0) <= 0.02 * z0) { n0 += 1.0; }  // same surface (reverse-Z: relative depth)
      else { if (z1 < 0.0) { z1 = z; } n1 += 1.0; }
    }
  }
  if (n1 > n0) { let zt = z0; z0 = z1; z1 = zt; let nt = n0; n0 = n1; n1 = nt; } // the majority surface first
  let p0 = unproject(fpos.xy, max(z0, 1e-9));
  let fwh = min(fwidth(p0.y) * VW.skew.z, 4.0); // uniform control flow here (skew.z: main.js writeView, fph=)
  if (n0 == 0.0) { return vec4f(0.0); }
  let inv = 1.0 / f32(TNS);
  var c = terrainShade(p0, fpos.xy, fwh).c.rgb * (n0 * inv);
  // a second terrain surface in the pixel (a ridge over farther ground) is shaded on its own only when it holds at
  // least two samples and lies clearly behind (or before) the first (> 6 % in depth); a single stray sample is folded
  // into the main surface, so few pixels pay for two shadings (baked path for it when tbake=1)
  if (n1 >= 2.0 && n0 >= 2.0 && abs(z1 - z0) > 0.06 * max(z0, z1)) {
    gForceBake = true; c += terrainShade(unproject(fpos.xy, z1), fpos.xy, fwh).c.rgb * (n1 * inv);
  } else { c *= (n0 + n1) / max(n0, 1.0); }
  return vec4f(c, 0.0);
}

// ---- baked macro material (terrain-art) ----
// Each clip level bakes its material (fsMatBake, run by clipmap.js bakeLevel after the level's shade pass): the full
// material function below, band-limited to the baked texel, without the animated and view-dependent parts.
// MATN: baked material texels per level side (fx/terrain.js sets it; 512 = the clip grid).
const MATN: f32 = 512.0;
struct MatS { a: vec4f, b: vec4f, c: vec4f, d: vec4f }
var<private> gBakeL: i32 = -1;       // >= 0: baking this level's material (terrainShade returns after the material)
var<private> gForceBake: bool = false; // the second surface of a silhouette pixel: baked path only (a cost cap)
var<private> gMat: MatS;
var<private> gPath: u32 = 0u;          // 0 baked, 1 live (dbg=23)
var<private> gWallN: vec4f = vec4f(0.0); // Slot Canyons: the wall's smooth sculpted normal (xyz) and its weight (w)
var<private> gWallD: f32 = 0.0;           // Slot Canyons: depth of the wall pixel below the rim (m)
var<private> gWallL: f32 = 0.0;           // Slot Canyons: weight of the slot's own light (walls and floor)
var<private> gBounce: vec3f = vec3f(0.0);  // Slot Canyons: light bounced off the sunlit walls into the slot (albedo x this x sun)
var<private> gCost: f32 = 0.0;         // dbg=24, tcost=1: estimated work in 2D value-noise units (cvnd, cvn, chf, vn3d count it)
// (replaced by a stub in the bake module, which writes these textures; the markers survive minification)
const MAT_FETCH_BEGIN: i32 = 0;
@group(2) @binding(2) var tMatA: texture_2d_array<f32>; // sqrt(albedo), roughness
@group(2) @binding(3) var tMatB: texture_2d_array<f32>; // detail gradient, f0
@group(2) @binding(4) var tMatC: texture_2d_array<f32>; // emission, grain (max of rock and scree cover)
@group(2) @binding(5) var tMatD: texture_2d_array<f32>; // wetness, flat, snow on ice, thin ice
fn matAt(l: u32, xz: vec2f) -> MatS {
  let uv = clipUV(l, xz);
  var m: MatS;
  m.a = textureSampleLevel(tMatA, clipSm, uv, l, 0.0);
  m.b = textureSampleLevel(tMatB, clipSm, uv, l, 0.0);
  m.c = textureSampleLevel(tMatC, clipSm, uv, l, 0.0);
  m.d = textureSampleLevel(tMatD, clipSm, uv, l, 0.0);
  return m;
}
fn matFetch(l: u32, e: f32, xz: vec2f) -> MatS {
  var m = matAt(l, xz);
  if (e > 0.0 && l + 1u < nLevels()) {
    let n = matAt(l + 1u, xz);
    m.a = mix(m.a, n.a, e); m.b = mix(m.b, n.b, e); m.c = mix(m.c, n.c, e); m.d = mix(m.d, n.d, e);
  }
  return m;
}
const MAT_FETCH_END: i32 = 0;
// One detail set under the baked texel mt (two rotated octaves at 1.5 mt and 0.6 mt, each faded out under a few
// pixels): albedo tone (returned, multiplicative) and a detail gradient added to dg, scaled by the cover: rock and
// scree rough and contrasty, turf soft. Costs 2 value-noise evaluations at most.
fn matDetail(p: vec3f, fp: f32, mt: f32, grain: f32, dg: ptr<function, vec3f>) -> f32 {
  let l1 = mt * 1.5; let l2 = mt * 0.6;
  let w1 = bl(l1, fp);
  if (w1 <= 0.0) { return 0.0; }
  let ampA = mix(0.14, 0.26, grain); // albedo contrast
  let ampN = mix(0.03, 0.12, grain); // detail slope
  let n1 = cvnd(rotq(p.xz / l1), 611u);
  var a = n1.x * w1;
  var g = rotT(n1.yz) * (w1 / l1);
  let w2 = bl(l2, fp);
  if (w2 > 0.0) {
    let n2 = cvnd(rotq(rotq(p.xz / l2) + 7.1), 612u);
    a += 0.6 * n2.x * w2;
    g += rotT(rotT(n2.yz)) * (0.6 * w2 / l2);
  }
  *dg += vec3f(g.x, 0.0, g.y) * ampN * l1;
  return a * ampA;
}
// Lumen Deep's animated and view-dependent light: veins pulsing out of the sinkholes, the crystals' inner glow,
// twinkling glints (live on both paths)
fn lumenLive(p: vec3f, fp: f32, tm: f32, mA: vec4f, mB: vec4f, M5v: vec4f, M6v: vec4f, gn: vec3f, V: vec3f) -> vec3f {
  let rho = mA.x * 6.0;
  let vein = mA.w;
  let pulse = 0.25 + 0.75 * pow(0.5 + 0.5 * sin(rho * 3.2 - tm * 0.9), 5.0);
  let core = sstep(0.55, 0.95, vein);
  let vcol = mix(M6v.rgb, vec3f(0.75, 1.0, 0.95), core * 0.6);
  var em = vcol * (vein * vein * 0.7 + core * 0.5) * pulse * M6v.w * 0.6;
  let cr = mB.y * M5v.y;
  let inner = 0.2 + 0.8 * pow(1.0 - max(dot(gn, V), 0.0), 2.0);
  em += M6v.rgb * cr * M6v.w * inner * 0.28;
  if (fp < 0.1) {
    let sc = floor(p.xz * 2.0);
    let sh = chf(i32(sc.x), i32(sc.y), 301u);
    let sp = sstep(0.25, 0.05, length(p.xz * 2.0 - sc - 0.5)) * select(0.0, 1.0, sh < 0.03) * bl(0.5, fp);
    em += vec3f(0.6, 0.9, 1.0) * sp * (0.5 + 0.5 * sin(tm * 3.0 + sh * 600.0)) * 0.6;
  }
  return em;
}

fn terrainShade(p: vec3f, fragXY: vec2f, fwh: f32) -> FOut {
  let cam = VW.cam.xyz;
  let toCam = cam - p;
  let dist = length(toCam);
  let V = toCam / dist;
  let tm = FR.time.x;
  let q = FR.time.w;
  gCost += 10.0; // fetches, realm rows, shadows, lighting
  gBlkOK = false; gRagOK = false; // per-surface caches (a silhouette pixel shades two points)
  if (isOff(OFF_TFLAT)) { var ob: FOut; ob.c = vec4f(0.12, 0.14, 0.1, 1.0); ob.d = vec4f(dist, 0.0, 0.0, 1.0); return ob; }

  // clipmap data at the finest covering level, cross-faded to the next at its edge
  var l0 = clipLevel(p.xz, 0u, 6.0);
  var e = clipEdge(l0, p.xz);
  if (gBakeL >= 0) { l0 = u32(gBakeL); e = 0.0; } // material bake (fsMatBake): this level's own data
  var cd = clipS(l0, p.xz);
  var mA = clipMA(l0, p.xz);
  var mB = clipMB(l0, p.xz);
  var sd0 = clipSH(l0, p.xz); // baked shade: sun shadow, sky visibility, nL, nM
  if (e > 0.0 && l0 + 1u < nLevels()) {
    cd = mix(cd, clipS(l0 + 1u, p.xz), e);
    mA = mix(mA, clipMA(l0 + 1u, p.xz), e);
    mB = mix(mB, clipMB(l0 + 1u, p.xz), e);
    sd0 = mix(sd0, clipSH(l0 + 1u, p.xz), e);
  }
  // baked occlusion: ring concavity at fixed coarse scales (4 m, 16 m, 64 m texels)
  let lb = clipLevel(p.xz, max(l0, 5u), 4.0);
  // the three coincide once l0 reaches their levels (concL takes max(l0, lmin)): fetch each distinct level once
  let cc = concL(7u, l0, e, p.xz);
  var cb = cc; if (l0 < 7u) { cb = concL(5u, l0, e, p.xz); }
  var ca = cb; if (l0 < 5u) { ca = concL(3u, l0, e, p.xz); }
  // texel size at this pixel, continuous across the level fade
  var tx = FR.lv[l0].z;
  if (e > 0.0 && l0 + 1u < nLevels()) { tx = mix(tx, FR.lv[l0 + 1u].z, e); }
  let conc = cb; // broad concavity (+ = gully, - = ridge)
  // height span of the pixel (fsShade: fwidth); in the material bake, of the baked texel
  var fwhv = fwh;
  if (gBakeL >= 0) { fwhv = min(length(cd.yz) * tx * (512.0 / MATN), 4.0); }
  let gn = normalize(vec3f(-cd.y, 1.0, -cd.z));
  gScanN = gn;
  let slope = 1.0 - gn.y;
  let h = p.y;
  let ndvG = max(dot(gn, V), 0.04);
  var fp = dist * 2.0 * VW.fwd.w * VW.size.w * VW.skew.z * inverseSqrt(ndvG); // pixel footprint on the surface (m)
  if (gBakeL >= 0) { fp = 1.5 * FR.lv[l0].z * (512.0 / MATN); } // material bake: band-limit to the baked texel

  // realm blend
  var rw: RWt;
  if (isOff(OFF_TREALM)) { rw.id = vec4i(i32(FR.mc[4].w), -1, -1, -1); rw.w = vec4f(1.0, 0.0, 0.0, 0.0); rw.near = vec4f(0.0); }
  else { rw = realmWeightsMap(p.xz); }
  // the skin drifts (common.wgsl driftW): materials come from flow-displaced, sharpened weights; light does not
  var rwm = driftWM(p.xz, rw);
  // Mirror Salt seeks the low ground in a border: salt crust and brine creep along hollows between the neighbour's
  // tussocks and ridges instead of averaging into a pale mid tone
  if (rwm.id[1] >= 0) {
    let lowG = sstep(-0.12, 0.2, conc + 0.12 * (sd0.w * 2.0 - 1.0));
    var sw = 0.0;
    for (var s = 0; s < 4; s++) {
      if (rwm.id[s] == 2) { rwm.w[s] *= 0.25 + 1.75 * lowG; }
      sw += rwm.w[s];
    }
    rwm.w /= max(sw, 1e-6);
  }
  let M4v = bfx(rwm, M4); let M5v = bfx(rwm, M5); let M6v = bfx(rwm, M6); let M7v = bfx(rwm, M7);
  // a pixel of the camera's own pure realm (main.js FR.mc[9].w) has the camera row's light: read once per frame from
  // the uniform block, key light included (no per-pixel sun and moon trig)
  let camP = rw.id[1] < 0 && f32(rw.id[0]) == FR.mc[9].w;
  // the realm rows of the light (lightRows): read just before the lighting (bench knob lrow=0: here, as in 4763cd4)
  var S0v: vec4f; var S1v: vec4f; var S2v: vec4f; var S3v: vec4f; var S5v: vec4f; var S6v: vec4f; var S7v: vec4f;
  if (!KN_LROW) { lightRows(rw, camP, dist, &S0v, &S1v, &S2v, &S3v, &S5v, &S6v, &S7v); }
  // breakup noise at three scales
  // (nL and nM are baked into the shade layer: 0 noise evaluations here)
  let nL = sd0.z * 2.0 - 1.0;
  let nM = sd0.w * 2.0 - 1.0;
  var nS = 0.0;
  let wS = bl(3.1, fp);
  if (wS > 0.0) { nS = cvn(p.xz * (1.0 / 3.1), 220u) * wS; }

  // tangent frame along the contour (for streaks, flutes and rills)
  let gl2 = length(cd.yz);
  let down = select(vec2f(1.0, 0.0), -cd.yz / gl2, gl2 > 1e-4); // downhill in xz
  let tng = vec2f(-down.y, down.x);
  // On a face, u runs along the nearest of eight fixed bearings: with the exact contour direction, metres from the
  // origin times the slightest turn of the face is many wavelengths of any pattern in u, which broke the limestone
  // streaks into white speckle and bent the thread waterfalls into loops.
  let uA = round(atan2(tng.y, tng.x) * (4.0 / 3.14159265)) * (3.14159265 / 4.0);
  let u = dot(p.xz, select(tng, vec2f(cos(uA), sin(uA)), slope > 0.3));

  // realm skin weights: already shaped into drifting tongues by driftW (no thresholds, no outcrop noise)
  let wPaint = trg(M4v.x, 1u);
  let wSalt = trg(M4v.y, 2u);
  let wStone = trg(M4v.z, 3u);
  let wIce = trg(M4v.w, 4u);
  let wLum = trg(M5v.x, 5u);
  let wHome = trg(M5v.z, 0u);
  let wAtoll = trg(M7v.x, 6u); let wCanyon = trg(M7v.y, 7u); let wAlp = trg(M7v.z, 8u); // wave 1 realms (DESIGN 13)

  // material outputs (off=tmat leaves them at these constants and skips the whole material section)
  var dg = vec3f(0.0); // detail height gradient (world)
  var alb = vec3f(0.15, 0.17, 0.12);
  var rough = 0.88;
  var f0 = 0.03;
  var emis = vec3f(0.0);
  var sheen = 0.0;
  var flatN = 0.0; // 1: shade as a level surface (pool water over terraced ground)
  var iceSnow = 0.0; var iceThin = 0.0;
  var rockW = 0.0; var screeW = 0.0; var wet = 0.0;
  gBounce = vec3f(0.0); gWallN = vec4f(0.0); gWallL = 0.0;
  if (!isOff(OFF_TMAT)) {
  // Two paths (a real branch). Baked: the macro material of this clip level, baked with it (fsMatBake), plus one
  // detail set for the scales under the baked texel and the live Lumen light: a fixed cost. Live: the full material
  // below where two realms blend (the Drift moves those weights every frame), in the slot canyons (their walls and
  // floor take their own light, set in the material), on steep faces (a top-down texel
  // spans metres of wall height there: baked, a wall's bands and joints smear into vertical streaks), and when baking.
  let useBake = gBakeL < 0 && !isOff(OFF_TLIVE) && (gForceBake || (rwm.id[1] < 0 && slope < 0.42 && !(wCanyon > 0.01 && mB.z > 0.02)));
  gPath = select(1u, 0u, useBake);
  if (useBake) {
    let bm = matFetch(l0, e, p.xz);
    alb = bm.a.rgb * bm.a.rgb; rough = bm.a.w;
    dg = bm.b.xyz; f0 = bm.b.w;
    emis = bm.c.rgb; rockW = bm.c.w; // (grain: rock or scree)
    wet = bm.d.x; flatN = bm.d.y; iceSnow = bm.d.z; iceThin = bm.d.w;
    let mt = tx * (512.0 / MATN); // baked texel (m)
    // one detail set (a real branch): the Painted beds re-drawn at the pixel's own height span (the bake holds them
    // averaged over its texel: scale by sharp / averaged), else the generic set
    let fwT = min(gl2 * mt, 4.0);
    if (wPaint > 0.3 && fwhv < 0.7 * fwT && slope > 0.04) {
      let sP = h - strataTilt(p.xz);
      let rr = clamp(strataSpan(sP, fwhv) / max(strataSpan(sP, fwT), vec3f(0.02)), vec3f(0.4), vec3f(2.5));
      alb *= mix(vec3f(1.0), rr, wPaint * (1.0 - 0.65 * sstep(0.13, 0.04, slope)));
    } else {
      alb *= 1.0 + matDetail(p, fp, mt, rockW, &dg);
    }
    if (wLum > 0.01) {
      emis += lumenLive(p, fp, tm, mA, mB, M5v, M6v, gn, V) * wLum;
      sheen = wLum * (1.0 - mB.y * M5v.y);
    }
  } else {
  let M0v = bfx(rwm, M0); let M1v = bfx(rwm, M1); let M2v = bfx(rwm, M2); let M3v = bfx(rwm, M3); let T3v = bfx(rwm, T3);
  // ---- base: grass / soil / scree / rock, height-blended ----
  var gd = vec4f(0.0);
  // a Stone Forest wall (pure Stone, wall weight 1 below) has no ground cover: the 2D turf bumps there only streaked
  // the face down the fall line (the floor colour they also tone is mixed out by the wall)
  let stoneWall = KN_SWALL && M4v.z > 0.99 && slope >= 0.75; // (bench knob swall=0: never, as in 4763cd4)
  if (!isOff(OFF_TDETAIL) && !stoneWall) { gd = groundDetail(p.xz, fp); }
  dg += vec3f(gd.y, 0.0, gd.z);
  var rd = vec4f(1.0, 0.0, 0.0, 0.0);
  let rockMask = clamp(sstep(0.2, 0.42, slope + 0.1 * nM) + sstep(-0.05, -0.25, conc) * sstep(0.08, 0.2, slope) * 0.8, 0.0, 1.0);
  // a pure Stone Forest pixel evaluates one rock detail, with the pillar walls' own scale (vertically stretched
  // beds, softer cracks), shared by the generic rock blend here and the walls below
  let stoneOnly = M4v.z > 0.99;
  let gH = 0.5 + 0.15 * gd.x;
  let tw = 0.06 + min(fp * 0.02, 0.2);
  let wBaseA = 1.0 - min(wPaint + wSalt + wStone + wIce + wLum + wAtoll + wCanyon + wAlp, 1.0);
  // Skip the rock detail where nothing reads it (same picture, fewer 3D noises on turf): rockW below is 0 whatever
  // the detail when even the palest rock tone it can make (rd.x <= 1.52, so rH <= its value at rd.x = 1 plus 0.21)
  // cannot lift the rock over the turf, and then only these read rd: the base cover's rock tone (weighted by the
  // scree it would have, or by the bare ground of a realm with little grass), the Home tide line, the Ice nunataks,
  // the Alpine granite on steep ground (and wherever Home's knoll outcrops reach the Alpine or Atoll rock), salt
  // cones and slot masks (mB.z) and the Stone Forest walls (stoneOnly)
  let rockCan = (rockMask - 0.5) * 1.7 + (0.71 + 0.3 * nM + 0.15 * nS - gH) * 0.8 > -tw - 0.01;
  let screeCan = sstep(0.12, 0.3, slope + 0.1 * nM) * sstep(-0.1, 0.35, nS + 0.6 * conc + 0.3 * nM) > 0.0;
  let rdRead = rockCan || mB.z > 0.1 || stoneOnly || (wBaseA > 0.01 && (screeCan || M0v.w < 0.999)) ||
    (wHome > 0.01 && h < 2.6) || (wIce > 0.01 && h > 8.0) || (wAlp > 0.01 && slope + 0.06 * nM > 0.42) ||
    (wHome > 0.01 && (wAlp > 0.01 || wAtoll > 0.01)); // (Home's outcrops raise rockW later: Alpine, Atoll read it)
  if ((rockMask > 0.02 || mB.z > 0.1 || stoneOnly) && rdRead && !isOff(OFF_TDETAIL)) {
    if (stoneWall) { rd = rockStoneWall(p * vec3f(1.0, 0.6, 1.0), fp, u, tng); }
    else if (stoneOnly) { rd = rockDetail(p * vec3f(1.0, 0.6, 1.0), fp, 1.6, 0.6, true); }
    // Slot Canyons: the sandstone's detail is its own (flowing beds and scallops in the canyon block below)
    else if (M7v.y > 0.5) { }
    else { rd = rockDetail(p, fp, 1.0, 1.0, true); }
  }
  let rH = 0.5 + 0.3 * nM + 0.4 * (rd.x - 1.0) + 0.15 * nS;
  rockW = sstep(-tw, tw, (rockMask - 0.5) * 1.7 + (rH - gH) * 0.8) * step(0.02, rockMask);
  // scree collects in hollows under rock; soil shows at the edges of the turf
  let rockNear = sstep(0.12, 0.3, slope + 0.1 * nM);
  screeW = (1.0 - rockW) * rockNear * sstep(-0.1, 0.35, nS + 0.6 * conc + 0.3 * nM);
  // ragged rim: turf tufts reach into the partly covered edge of a scree patch
  if (screeW > 0.01 && screeW < 0.99 && fp < 0.5) {
    screeW = clamp(screeW + 1.4 * screeW * (1.0 - screeW) * ragged(p.xz) * bl(1.3, fp), 0.0, 1.0);
  }
  let soilW = (1.0 - rockW) * (1.0 - screeW) * sstep(0.3, 0.6, rockMask + 0.25 * nS) * 0.55;

  // grass: wind-swept lighter ridges, darker damp hollows, heather and ochre patches on the slopes
  let ridge = sstep(0.0, -0.25, conc);
  let hollow = sstep(0.02, 0.35, conc);
  // the base cover's albedo (turf, soil, scree, uplands): only where some realm shows it (Home, and blends into
  // Home); every other realm replaces the albedo with its own (a real branch: no turf noise under salt or ice)
  var heather = 0.0;
  dg += rd.yzw * rockW;
  if (wBaseA > 0.01) {
  var grass = M0v.rgb * (0.85 + 0.22 * nL + select(0.12, 0.3, SCAN) * gd.x);
  // pasture is never one green: drier, yellower sward and lusher, bluer-green patches tens of metres across
  grass *= mix(vec3f(0.92, 0.98, 1.06), vec3f(1.14, 1.04, 0.8), sstep(-0.45, 0.45, nM + 0.35 * nL));
  grass = mix(grass, grass * vec3f(1.22, 1.28, 0.8), ridge * 0.6); // yellow-green on the dry crests
  grass = mix(grass, grass * vec3f(0.62, 0.78, 0.72), hollow * 0.7);
  // heather and dry ochre grass: drifts elongated along the contours, muted, never blotches
  let along0 = dot(p.xz, down);
  let patchN = cvn(vec2f(u * (1.0 / 140.0), along0 * (1.0 / 45.0)), 255u) + 0.2 * cvn(p.xz * (1.0 / 17.0), 256u) + 0.25 * nM;
  let onSlope = sstep(0.05, 0.14, slope) * sstep(0.42, 0.26, slope) * (1.0 - hollow);
  heather = sstep(0.25, 0.6, patchN) * onSlope * M5v.w;
  let ochre = sstep(0.25, 0.6, 0.7 * ridge - 0.4 * patchN) * M5v.w;
  // heather: dark brown-green, darker than the grass rather than redder (no orange blotches under a low sun)
  grass = mix(grass, mix(grass * 0.55, vec3f(0.07, 0.05, 0.055), 0.5) * (0.85 + 0.3 * gd.x), heather * 0.3);
  grass = mix(grass, mix(grass, vec3f(0.16, 0.14, 0.06), 0.6) * (0.85 + 0.3 * gd.x), ochre * 0.18); // ochre and heather only as accents
  // close turf: blade-scale tone so the ground under the flora is never a smear
  // (rotated domains: value noise on the world axes, thresholded or not, reads as a mosaic of axis-aligned
  // rectangles at 1080p, where these octaves are a few pixels across or more)
  let wT = bl(0.08, fp);
  if (wT > 0.0) { grass *= 1.0 + 0.25 * cvn(rotq(p.xz * (1.0 / 0.08)), 236u) * wT; }
  // mid distance (30-500 m): clump mottling (1-3 m) and wind streaks (grass bent the same way, 2 m wide, 25 m long),
  // each fading to its mean as it drops under a few pixels, so the turf keeps a grain instead of a smear
  let wCl = bl(2.2, fp);
  if (wCl > 0.0 && M0v.w > 0.0) {
    let cl1 = cvn(rotq(p.xz * (1.0 / 2.2)), 238u) + 0.5 * wvn(rotq(rotq(p.xz * (1.0 / 0.9))), 239u, bl(0.9, fp));
    grass *= 1.0 + 0.16 * cl1 * wCl;
  }
  let wWs = bl(2.5, fp);
  if (wWs > 0.0 && M0v.w > 0.0) {
    let wd = vec2f(0.83, 0.55);
    let st = cvn(vec2f(dot(p.xz, vec2f(-wd.y, wd.x)) * (1.0 / 2.5), dot(p.xz, wd) * (1.0 / 25.0)), 234u);
    grass = mix(grass, grass * vec3f(1.22, 1.2, 1.05), sstep(0.1, 0.6, st) * 0.6 * wWs); // sheen where blades lean
  }
  let wC = bl(0.35, fp);
  if (wC > 0.0) {
    // soil between tufts: two rotated, offset octaves so no lattice cell edge survives the threshold, and a soft one
    let q = p.xz * (1.0 / 0.35);
    let sn = 0.65 * cvn(rotq(q), 237u) + 0.35 * cvn(rotq(rotq(q * 0.61 + 17.3)), 235u);
    grass *= 1.0 - 0.3 * sstep(0.0, 0.7, sn) * wC;
  }
  // grazed pasture on steep slopes (Faroe, Lofoten): terracettes, sheep tracks along the contours every ~0.7 m of
  // height, each a thin darker riser of bare soil under a lip of turf; they wander with the ground (warped height),
  // break off along the slope, and fade to their mean tone once a step drops under ~2 pixels of height span, so
  // 30-300 m away a slope reads as grazed turf instead of a flat green fill
  let wTr = sstep(0.06, 0.12, slope) * sstep(0.42, 0.3, slope) * (1.0 - hollow) * M5v.w * M0v.w;
  if (wTr > 0.01) {
    let sT = (h + 0.5 * nS + 1.6 * nM) * (1.0 / 0.7);
    let bT = sstep(1.2, 0.45, fwhv / 0.7);
    let brk = sstep(-0.25, 0.25, cvn(vec2f(u * (1.0 / 9.0), sT * (1.0 / 3.0)), 241u) + 0.3 * nM);
    let ph = fract(sT);
    let riser = sstep(0.62, 0.8, ph) * sstep(1.0, 0.86, ph);
    let tr = mix(0.11, riser, bT) * brk * wTr;
    grass = mix(grass, mix(grass * 0.62, vec3f(0.09, 0.075, 0.05), 0.35), tr);
  }

  let soil = mix(vec3f(0.085, 0.07, 0.05), M1v.rgb * 1.4, 0.4) * (0.85 + 0.3 * gd.x);
  var scree = M1v.rgb * 1.35;
  var screeD = vec3f(0.0);
  if (screeW > 0.01 && fp < 0.4) {
    var pw = 0.0;
    let pb = stones(p.xz, fp, sstep(-0.2, 0.45, cvn(rotq(p.xz * (1.0 / 6.0)) + 3.3, 268u) + 0.3 * nS), &pw);
    scree = mix(soil * 0.7, M1v.rgb * (1.0 + 0.9 * pb.w), sstep(0.02, 0.12, pb.x) * pw + (1.0 - pw) * 0.6);
    screeD = vec3f(pb.y, 0.0, pb.z) * 0.6 * pw;
  }
  let rock = M1v.rgb * (0.75 + 0.3 * nM * sstep(0.5, 0.3, slope)) * rd.x; // (nM is baked top-down: it streaks a steep face)

  alb = grass;
  alb = mix(alb, soil, soilW * M0v.w * 0.6);
  alb = mix(alb, scree, screeW);
  alb = mix(alb, rock, max(rockW, 1.0 - M0v.w * (1.0 - screeW)));
  dg += screeD * screeW;
  // uplands: one coherent cover by exposure and slope (drier paler grass in the shelter, dark heather on the exposed
  // convex ground, bare rock on the steep), with a broad altitude transition instead of khaki blotches
  let hi = sstep(M2v.w - 140.0, M2v.w + 90.0, h + 30.0 * nL) * (1.0 - rockW);
  let upl = mix(grass * vec3f(1.04, 1.0, 0.86), M2v.rgb * 0.62 * (0.9 + 0.2 * nM), 0.3);
  let expo = sstep(-0.02, -0.22, conc + 0.04 * nM);
  let upland = mix(upl, mix(upl * 0.55, vec3f(0.065, 0.05, 0.05), 0.5) * (0.85 + 0.3 * gd.x + 0.15 * nM), expo * 0.35 * M5v.w);
  alb = mix(alb, upland, hi);
  }
  let shore = sstep(M3v.w + 1.2, M3v.w - 0.6, h + nS * 0.6 + nM * 0.5);
  alb = mix(alb, M3v.rgb * (0.85 + 0.3 * nM), shore);
  wet = shore * 0.6 + hollow * 0.25 * M0v.w;

  // ---- Home Fjords: dark basalt with green ledges, waterfalls with spray, a pale tide line ----
  if (wHome > 0.01) {
    // basalt flows (only evaluated where there is rock: grass pixels skip all of this)
    if (rockW > 0.01) {
    // Faroese lava pile: flows 5-22 m thick (hashed per flow, three to a 38 m cycle), each a dark massive basalt
    // with a browner rubbly top, separated by a thin red-brown tuff/scoria bed that weathers back into a shadowed
    // recess; grass holds on the ledge the recess leaves. Columnar joints only in the thick flows. The contacts wander
    // in height along the face so no flow line reads as a contour.
    let lay = h + 3.0 * cvn(p.xz * (1.0 / 140.0), 32u) + 1.6 * cvn(vec2f(u * (1.0 / 40.0), h * (1.0 / 17.0)), 246u);
    let cy = lay * (1.0 / 38.0);
    let ck = floor(cy); let cf = cy - ck; let cki = i32(ck);
    let f1 = 0.15 + 0.3 * chf(cki, 1, 244u);
    let f2 = min(f1 + 0.15 + 0.35 * chf(cki, 2, 244u), 0.9);
    var lo = 0.0; var hi = f1; var fid = 0;
    if (cf > f1) { lo = f1; hi = f2; fid = 1; }
    if (cf > f2) { lo = f2; hi = 1.0; fid = 2; }
    let thick = (hi - lo) * 38.0;               // this flow's thickness (m)
    let z = (cf - lo) * 38.0;                   // height above its base (m)
    let flowT = 0.75 + 0.4 * chf(cki * 3 + fid, 5, 248u);
    let tb = 0.8 + 1.2 * chf(cki * 3 + fid, 6, 249u); // tuff bed at the base
    let aaH = max(fwhv, 0.15);
    let tuff = sstep(tb + aaH, tb - aaH * 0.5, z);
    let topR = sstep(thick - 2.5, thick - 0.6, z);  // rubbly, browner flow top
    var bas = M1v.rgb * select(1.0, 1.3, SCAN) * flowT * rd.x * vec3f(0.92, 0.95, 1.02);
    bas = mix(bas, bas * vec3f(1.2, 1.06, 0.92), topR * 0.4);
    bas = mix(bas, vec3f(0.085, 0.055, 0.045) * (0.8 + 0.4 * rd.x), tuff * select(0.8, 0.35, SCAN));
    // the recess: the soft tuff weathers back under the massive flow above, a set-back band, not a painted line.
    // Its profile s(z) (0 on the face, 1 at full depth) steps in from the flow below and out under the overhang:
    // where s rises with height the rock faces up (a rubbly tread), where it falls it faces down (the dark underside
    // of the flow above); the back of the recess sees little sky and no sun
    let stp = sstep(0.0, max(0.35, aaH), z) * tuff;
    let zr = z + max(0.25, aaH);
    let stp2 = sstep(0.0, max(0.35, aaH), zr) * sstep(tb + aaH, tb - aaH * 0.5, zr);
    let dsdz = (stp2 - stp) / max(0.25, aaH); // d(setback)/d(height)
    let onWall = sstep(0.3, 0.6, slope);
    // (a recess comes and goes along the face; at full strength everywhere it drew a pale line round the cliff)
    let recess = select(1.0, 0.1 + 0.5 * sstep(-0.2, 0.5, cvn(vec2f(u * (1.0 / 34.0), f32(cki * 3 + fid) * 1.7), 247u)), SCAN);
    bas *= 1.0 - recess * (0.6 * stp + 0.2 * max(-dsdz, 0.0)) * onWall;
    // (dg.y > 0 tips the wall's normal down: dg.y = -ds/dz with a recess ~1.2 m deep)
    dg += vec3f(0.0, -1.2 * recess * clamp(dsdz, -1.5, 1.5), 0.0) * onWall * bl(1.0, fp);
    dg += vec3f(down.x, 0.0, down.y) * (-topR * 0.25) * onWall * bl(1.5, fp);
    // columns: vertical joints in flows thicker than 9 m
    let wcol = bl(2.0, fp) * sstep(8.0, 12.0, thick) * (1.0 - tuff) * (1.0 - topR);
    if (wcol > 0.0) {
      let cj = cvn(vec2f(u * (1.0 / 1.9), (ck * 3.0 + f32(fid)) * 1.7), 254u);
      bas *= 1.0 + 0.18 * cj * wcol;
      bas = mix(bas, bas * 0.6, (1.0 - sstep(0.0, 0.12, abs(cj) - 0.02)) * wcol * 0.6);
    }
    // ledges: grass on the flow tops above each tuff recess and on gentle treads
    let tread = sstep(0.5, 0.3, slope) * rockMask * sstep(4.0, 1.0, tx);
    let onTop = sstep(1.6, 0.4, z) * sstep(0.75, 0.45, slope);
    let broken = sstep(-0.25, 0.35, cvn(vec2f(u * (1.0 / 9.0), h * 0.1), 245u) + 0.3 * nS);
    let ledgeG = clamp(sstep(0.35, 0.6, onTop * T3v.z * 6.0 + tread * 0.6 + 0.3 * (gH - 0.5) + 0.2 * nS) * broken, 0.0, 1.0);
    let homeRock = mix(bas, M0v.rgb * (0.65 + 0.4 * nS + 0.2 * gd.x), ledgeG * 0.9);
    alb = mix(alb, homeRock, rockW * wHome);
    }
    // talus: grey basalt scree in cones and aprons at the cliff foot (moderate slope, concave ground below the faces),
    // patchy, grassing over at its edges; pebble grain close up
    let apron = sstep(0.15, 0.24, slope) * sstep(0.5, 0.36, slope) * sstep(-0.02, 0.1, conc + 0.04 * nM) * sstep(3.0, 10.0, h);
    var tal = apron * sstep(-0.15, 0.25, 0.6 * nM + 0.4 * nS + 0.25) * wHome;
    if (tal > 0.01) {
      // ragged edge: turf tufts reach into the partly covered rim instead of a clean outline
      let wE = bl(1.3, fp);
      if (wE > 0.0) { tal = clamp(tal + 1.4 * tal * (1.0 - tal) * ragged(p.xz) * wE, 0.0, 1.0); }
      var talus = M1v.rgb * 1.55 * (0.85 + 0.3 * gd.x + 0.15 * nS);
      if (fp < 0.4) {
        // mixed sizes: blocks of ~1.2 m among cobbles of ~0.35 m, the blocks gathered where the apron is coarse (the
        // foot of a fall), grit and soil in the gaps
        let big = sstep(-0.2, 0.45, cvn(rotq(p.xz * (1.0 / 7.0)) + 1.9, 268u) + 0.3 * nS);
        var pw = 0.0;
        let st = stones(p.xz, fp, big, &pw);
        let gap = 1.0 - sstep(0.03, 0.12, st.x); // between stones: dark grit
        talus *= (1.0 + (0.55 * st.w - 0.18) * pw) * (1.0 - 0.35 * gap * pw);
        dg += vec3f(st.y, 0.0, st.z) * 0.5 * pw * tal;
      }
      alb = mix(alb, talus, tal * 0.85);
      screeW = max(screeW, tal);
    }
    // the plateau at 5-80 m (not a smooth lawn): lush and dry swards, heather on the exposed rises, moss and peat in
    // the shallow hollows with a stream thread winding through some, low lichen-grey outcrops on the knolls. All on
    // rotated domains with soft edges (no axis-aligned value noise, no hard thresholds).
    let flatH = sstep(0.24, 0.1, slope) * (1.0 - rockW) * wHome;
    if (flatH > 0.01) {
      let q1 = rotq(p.xz * (1.0 / 55.0));
      let m1 = cvn(q1, 261u) + 0.5 * cvn(rotq(q1 * 2.6 + vec2f(3.1, 7.7)), 262u);
      let w9 = bl(9.0, fp);
      let m2 = cvn(rotq(rotq(p.xz * (1.0 / 9.0))), 263u) * w9;
      // swards: lush deep green vs dry yellow-green
      let dry = sstep(-0.3, 0.5, m1 + 0.35 * m2 - 0.6 * conc);
      var g2 = mix(alb * vec3f(0.9, 0.97, 0.88), alb * vec3f(1.12, 1.1, 0.84), dry);
      // heather and crowberry on the exposed rises
      let hth = sstep(0.55, 0.9, m1 - 1.2 * conc + 0.3 * m2) * 0.3;
      g2 = mix(g2, mix(g2 * 0.5, vec3f(0.075, 0.055, 0.05), 0.5), hth);
      // moss and peat in the hollows, wetter
      let bog = sstep(0.08, 0.25, conc + 0.05 * m2);
      g2 = mix(g2, g2 * vec3f(0.62, 0.72, 0.5), bog * 0.45);
      wet = max(wet, bog * 0.3 * flatH);
      // stream threads: water runs down the axis of each hollow. The axis is found in the terrain itself: across the
      // slope (along the contour) the baked 4 m concavity peaks there, so the distance to it is |c'/c''| from three
      // taps. Threads follow the fall line, join where hollows join, widen as the hollow deepens (more catchment) and
      // run on into the fjord or a tarn; where the hollow is shallow there is no thread at all
      let ws = bl(1.5, fp);
      if (ws > 0.0 && ca > 0.02 && gl2 > 0.03) { // flat floors (tarns, bogs) pool instead
        gCost += 1.0; // two concavity lookups
        let dT = 3.0;
        let cL = concL(3u, l0, e, p.xz - tng * dT);
        let cR = concL(3u, l0, e, p.xz + tng * dT);
        let c1 = (cR - cL) / (2.0 * dT);
        let c2 = (cR + cL - 2.0 * ca) / (dT * dT);
        if (c2 < -1e-4) {
          let dAx = abs(c1 / c2);                                   // m to the hollow's axis, across the slope
          let wid = 0.35 + 1.1 * sstep(0.03, 0.2, cb + 0.5 * ca);   // wider where the hollow is broad and deep
          let wv = max(wid, fp * 0.8);
          let thread = sstep(wv, wv * 0.35, dAx) * (wid / wv) * sstep(0.02, 0.08, ca) * ws;
          g2 = mix(g2, vec3f(0.03, 0.045, 0.035), thread * 0.75);
          wet = max(wet, thread * flatH);
        }
      }
      // low outcrops on the knolls: lichen-grey basalt breaking the turf
      let oc = sstep(0.55, 0.8, wvn(rotq(p.xz * (1.0 / 16.0) + vec2f(5.5, 2.2)), 266u, bl(16.0, fp)) + 0.25 * m2 - 0.6 * conc) * sstep(0.0, 0.5, m1);
      g2 = mix(g2, vec3f(0.11, 0.11, 0.1) * (0.85 + 0.3 * gd.x), oc * 0.75); // lichen-grey
      rockW = max(rockW, oc * 0.7 * flatH);
      alb = mix(alb, g2, flatH);
    }
    // steep meadow: short parallel rills straight down the fall line (5 m apart, 6-20 m long), damp darker sward,
    // never loops; none on the dry convex crests
    let rillW = sstep(0.18, 0.28, slope) * sstep(0.5, 0.4, slope) * (1.0 - rockW) * (1.0 - tal) * sstep(-0.06, 0.0, conc) * wHome * bl(1.2, fp);
    if (rillW > 0.01) {
      let rc = floor(u * 0.2); let rci = i32(rc);
      let ru = u - (rc + 0.3 + 0.4 * chf(rci, 7, 269u)) * 5.0;
      let sg = (dot(p.xz, down) + 37.0 * chf(rci, 8, 269u)) * (1.0 / 14.0);
      let sgi = i32(floor(sg)); let sf = fract(sg);
      let len = 0.4 + 0.5 * chf(rci, sgi, 270u);
      let on = select(0.0, 1.0, chf(rci, sgi, 271u) < 0.45) * sstep(0.0, 0.1, sf) * sstep(len, len - 0.15, sf);
      let rw0 = 0.18 + 0.12 * sf; // widening downhill
      let rwv = max(rw0, fp * 0.8);
      let rill = sstep(rwv, rwv * 0.3, abs(ru)) * (rw0 / rwv) * on * rillW;
      alb = mix(alb, alb * vec3f(0.62, 0.74, 0.66), rill * 0.5);
      wet = max(wet, rill * 0.5);
    }
    // thread-thin waterfalls on steep concave faces (coverage-preserving: thin threads stay visible far away)
    let steep = sstep(0.35, 0.6, slope);
    let gully = sstep(0.02, 0.25, conc);
    if (slope > 0.2) {
    let cell = floor(u / 26.0);
    let cu = u - cell * 26.0 - 4.0 - 18.0 * chf(i32(cell), i32(floor(h / 400.0)), 240u);
    let present = select(0.0, 1.0, chf(i32(cell), 3, 241u) < 0.35);
    let wid = 0.25 + 0.4 * chf(i32(cell), 4, 242u);
    let wv = max(wid, fp * 0.7);
    let strk = sstep(wv, wv * 0.3, abs(cu)) * present * (wid / wv);
    var flow = 0.55;
    if (gBakeL < 0 && strk > 0.0) { flow += 0.45 * cvn(vec2f(u * 0.5, (h + tm * 7.0) * 0.25), 243u); } // (flow only scales the thread)
    let fall = strk * steep * max(gully, 0.25) * wHome * flow * sstep(1.0, 8.0, h);
    // spray: a wider wet halo around each thread and a white mist at the foot of the drop
    let halo = sstep(6.0, 0.5, abs(cu)) * present * max(gully, 0.25) * wHome;
    let foot = halo * sstep(16.0, 2.0, h) * sstep(0.2, 0.5, slope);
    wet = max(wet, halo * steep * 0.55);
    alb = mix(alb, alb * 0.6, sstep(0.0, 0.3, conc) * steep * wHome * 0.6);
    alb = mix(alb, vec3f(0.82, 0.86, 0.88), clamp(fall + foot * 0.45 * (0.6 + 0.4 * nS), 0.0, 1.0));
    }
    // pale tide line on the rock just above the sea, dark wet rock below it
    let tl = h + 0.25 * nS + 0.3 * nM;
    let tide = sstep(0.1, 0.5, tl) * sstep(2.0, 1.3, tl) * wHome;
    alb = mix(alb, vec3f(0.42, 0.42, 0.38) * (0.8 + 0.3 * rd.x), tide * 0.8);
    wet = max(wet, sstep(0.6, 0.0, tl) * wHome);
    // meadow flowers (yellow, white, violet): sparse dots under the flora
    if (M5v.w > 0.01 && fp < 0.12 && dist > 20.0) {
      let fc = floor(p.xz * 3.0);
      let fh = chf(i32(fc.x), i32(fc.y), 250u);
      let fpp = p.xz * 3.0 - fc - 0.5;
      // (dens <= 1: the density noise only where this cell's hash can pass it)
      var dens = 0.0;
      if (fh < 0.22) { dens = sstep(0.1, 0.5, cvn(p.xz * (1.0 / 23.0), 251u)) * (1.0 - rockW) * (1.0 - shore) * (1.0 - heather); }
      if (fh < 0.22 * dens) {
        let dot1 = sstep(0.22, 0.1, length(fpp)) * bl(0.33, fp) * M5v.w * sstep(20.0, 35.0, dist); // real flowers take over near
        let k = chf(i32(fc.x), i32(fc.y), 252u);
        var fcol = vec3f(0.85, 0.62, 0.05);
        if (k > 0.55) { fcol = vec3f(0.85, 0.85, 0.8); }
        if (k > 0.82) { fcol = vec3f(0.32, 0.16, 0.6); }
        alb = mix(alb, fcol, dot1);
      }
    }
  }

  // ---- Painted Range: dipping, folded strata with sub-bands, rills across the beds, prismatic pools ----
  if (wPaint > 0.01) {
    var s = h - strataTilt(p.xz);
    // erosion rills run downhill across the beds; beds sag into them
    var rill = 0.0;
    let wr = bl(5.0, fp) * sstep(0.1, 0.28, slope) * (1.0 - sstep(0.2, 0.4, mA.z));
    if (wr > 0.0) {
      let rn = cvnd(vec2f(u * (1.0 / 5.0), dot(p.xz, down) * (1.0 / 45.0)), 317u);
      let ar = abs(rn.x);
      rill = (1.0 - sstep(0.0, 0.2, ar)) * wr;
      s += rill * 1.4;
      let gu = sign(rn.x) * rn.y * (1.0 / 5.0) * 1.2 * (1.0 - sstep(0.0, 0.2, ar)) * wr;
      dg += vec3f(tng.x, 0.0, tng.y) * gu;
    }
    // two taps across the pixel's height span, a cycle-averaged tone when beds get sub-pixel
    var sc = strataSpan(s, fwhv);
    // gentle ground is mantled by sand washed off the beds: bands show on the faces, not as marbling on the flats
    sc = mix(sc, mix(strataFar(s), vec3f(0.42, 0.2, 0.08), 0.4) * (0.95 + 0.1 * nM), sstep(0.13, 0.04, slope) * 0.65);
    // fine sub-banding and sandy grain
    let sb = bl(0.6, fwhv * 3.0 + fp);
    sc *= 1.0 + 0.09 * sb * cvn(vec2f(s * (1.0 / 0.33), u * 0.02), 318u);
    sc *= 0.92 + 0.12 * nS + 0.08 * gd.x;
    sc *= 1.0 - 0.28 * rill;
    // sediment fans in the hollows, sparse dry turf on the treads
    sc = mix(sc, vec3f(0.5, 0.3, 0.15), hollow * 0.45);
    let veg = sstep(0.16, 0.05, slope) * sstep(0.15, 0.55, nM + 0.25 * gd.x) * M0v.w;
    let painted = mix(sc, vec3f(0.17, 0.17, 0.07) * (0.85 + 0.3 * gd.x), veg * 0.8);
    alb = mix(alb, painted, wPaint);
    rough = mix(rough, 0.95, wPaint);
    dg += vec3f(gd.y, 0.0, gd.z) * 0.5 * wPaint; // sandier
    // hot pools: rho 0 centre .. 1 water edge .. 2.4 mat tips
    if (mA.z > 0.01) {
      let rho = (1.0 - mA.z) * 2.4;
      var pc = vec3f(0.62, 0.58, 0.5); // sinter crust between the fingers
      pc = mix(pc, vec3f(0.3, 0.085, 0.025), sstep(2.35, 1.9, rho));   // rust mats
      pc = mix(pc, vec3f(0.55, 0.2, 0.03), sstep(1.6, 1.35, rho));     // orange
      pc = mix(pc, vec3f(0.62, 0.45, 0.08), sstep(1.22, 1.08, rho));   // yellow
      pc = mix(pc, vec3f(0.2, 0.36, 0.1), sstep(1.04, 0.97, rho));     // green edge
      pc = mix(pc, vec3f(0.05, 0.32, 0.4), sstep(0.97, 0.85, rho));    // cyan
      pc = mix(pc, vec3f(0.005, 0.06, 0.26), sstep(0.8, 0.5, rho));    // deep blue
      let pw = sstep(2.4, 2.2, rho) * wPaint;
      let mats = sstep(0.0, 0.25, mA.z);
      alb = mix(alb, pc * (0.9 + 0.15 * nS), pw * mats);
      let water = sstep(1.02, 0.96, rho) * wPaint;
      rough = mix(rough, 0.04, water);
      f0 = mix(f0, 0.02, water);
      dg *= 1.0 - water;
      flatN = max(flatN, sstep(1.15, 0.95, rho) * wPaint);
      wet = max(wet, sstep(1.4, 1.0, rho) * 0.5 * wPaint);
      emis += pc * water * 0.04;
    }
  }

  // ---- Mirror Salt: salt polygons; cone islands of dark volcanic rock, ochre lichen, salt crust ----
  if (wSalt > 0.01) {
    var salt = RT[2u * ROW + M0].rgb * (0.9 + 0.08 * nM); // the salt's own colour, not the blended M0 (no beige mix)
    if (fp < 0.3) {
      let ed = saltEdge(p.xz);
      let rim = (1.0 - sstep(0.0, 0.06, ed)) * bl(2.0, fp);
      salt *= 1.0 + 0.12 * rim - 0.05 * nS;
    }
    let cone = sstep(0.15, 0.6, mB.z);
    let crd = rd;
    var volc = vec3f(0.034, 0.027, 0.026) * (0.8 + 0.5 * nM) * crd.x;
    let lich = sstep(0.15, 0.4, cfbm2(p.xz * (1.0 / 11.0), 262u) + 0.3 * nM) * sstep(0.45, 0.15, slope);
    volc = mix(volc, vec3f(0.3, 0.17, 0.035) * (0.8 + 0.3 * crd.x), lich * 0.85);
    let crust = sstep(2.6, 0.6, h + 0.8 * nS + 0.6 * nM);
    volc = mix(volc, vec3f(0.78, 0.72, 0.66), crust);
    let sa = mix(salt, volc, cone);
    alb = mix(alb, sa, wSalt);
    dg += rd.yzw * cone * wSalt * (1.0 - rockW);
    rough = mix(rough, mix(0.75, 0.9, cone), wSalt);
    // brine: in a border the salt in the hollows is wet and glassy (a thin sheet creeping between the tussocks)
    let brine = wSalt * (1.0 - cone) * sstep(0.04, 0.25, conc) * (1.0 - M4v.y);
    wet = max(wet, min(brine * 3.0, 0.55));
    rough = mix(rough, 0.2, clamp(brine * 3.0, 0.0, 0.8));
  }

  // ---- Stone Forest: fluted, bedded limestone pillars; canopy crowns that spill over the rims; jungle floor ----
  if (wStone > 0.01) {
    // pillar top height: max over the bilinear footprint, so walls never see a top blurred with the ground
    let tg = textureGather(1, clipA, clipSm, clipUV(l0, p.xz), l0);
    let topH = max(max(tg.x, tg.y), max(tg.z, tg.w)) * 600.0;
    let below = topH - h; // m under the pillar top
    let wf = select(0.0, clamp(1.0 - below / max(topH - 40.0, 20.0), 0.0, 1.0), topH > 1.0); // ~0 foot .. 1 top
    let fineGeo = sstep(4.0, 1.0, tx); // slope is trustworthy only on fine levels
    let onPillar = sstep(1.0, 3.0, topH) * sstep(1.5, 4.0, below) * sstep(0.02, 0.1, wf);
    let wall = max(sstep(0.4, 0.75, slope), onPillar * sstep(0.15, 0.35, slope));
    var sd = rd;
    if (!stoneOnly) { sd = rockDetail(p * vec3f(1.0, 0.6, 1.0), fp, 1.6, 0.6, true); }
    // vertical fluting: grooves across the contour direction
    let wfl = bl(2.4, fp) * wall;
    var flute = 0.0;
    if (wfl > 0.0) {
      let fl = cvnd(vec2f(u * (1.0 / 2.4), h * (1.0 / 60.0)), 285u);
      flute = fl.x;
      dg += vec3f(tng.x, 0.0, tng.y) * fl.y * (1.0 / 2.4) * 0.5 * wfl;
    }
    // bedding cracks: thin horizontal dark lines of irregular spacing
    let bedS = h + 1.5 * cvnRow(u * (1.0 / 30.0), 2, 286u); // (cvn at y = 2: the same number)
    let bk = floor(bedS / 4.0);
    let bedPos = 4.0 * (bk + 0.3 + 0.4 * chf(i32(bk), 2, 287u));
    let bw = max(0.12, fp * 0.6);
    let crack = (1.0 - sstep(bw * 0.4, bw, abs(bedS - bedPos))) * (0.12 / bw) * bl(1.0, fp) * wall
      * select(1.0, 0.7 * sstep(0.1, 0.7, cvn(vec2f(u * (1.0 / 13.0), bk * 2.3), 295u)), SCAN); // (each opens only in stretches: whole rings at 4 m read as brickwork)
    // rillenkarren: sharp-crested runnels of ~0.7 m cut by rain into the upper walls, crests pale, troughs dark
    let wkr = bl(select(0.7, 0.3, SCAN), fp) * wall * select(1.0, 0.5, SCAN); // (the scan brings its own runnels)
    var karr = 0.0;
    if (wkr > 0.0) {
      let kr = cvnd(vec2f(u * (1.0 / 0.7), h * (1.0 / 18.0)), 292u);
      karr = (0.5 - abs(kr.x)) * wkr * mix(0.5, 1.0, sstep(40.0, 5.0, below)); // crest +0.5 .. trough -0.5, strongest high up
      dg += vec3f(tng.x, 0.0, tng.y) * (-sign(kr.x) * kr.y * (1.0 / 0.7)) * 0.45 * wkr;
    }
    // each bed its own tone (horizontal breakup of the walls), slightly darker near the cracks; grey limestone,
    // paler on the flute and karren crests
    var lime = M1v.rgb * select(1.0, 1.25, SCAN) * (1.0 + 0.25 * flute + 0.45 * karr + 0.15 * nS) * sd.x * (0.84 + 0.3 * chf(i32(bk), 5, 287u) * bl(3.0, fp));
    lime = mix(lime, lime * vec3f(1.12, 0.97, 0.78), sstep(0.25, 0.75, cvn(vec2f(u * 0.04, h * 0.01), 284u)) * 0.45); // rare ochre stain
    // runoff biofilm: long blue-black streaks from the rims down, the darkest just below the canopy lip
    let streak = cvn(vec2f(u * 0.3, h * 0.015), 280u) * 0.5 + cvn(vec2f(u * 1.1, h * 0.05), 281u) * 0.3;
    let runoff = sstep(0.0, 0.4, -streak) * mix(0.55, 0.95, sstep(30.0, 4.0, below));
    lime = mix(lime, luma(lime) * vec3f(0.5, 0.51, 0.53), runoff);
    lime *= 1.0 - 0.6 * min(crack, 1.0);
    // ledges with clinging green: any less-steep spot on a wall, and the lips of bedding cracks
    let ledgeV = sstep(0.5, 0.3, slope) * onPillar * fineGeo;
    // (the noise only where a crack lip holds it: the same number)
    var lip = 0.0;
    if (crack > 0.0 || !KN_SWALL) { lip = 0.5 * min(crack, 1.0) * sstep(0.1, 0.5, cvn(vec2f(u * 0.12, h * 0.25), 289u)); }
    let cling = sstep(0.45, 0.7, ledgeV + lip + 0.25 * nS);
    lime = mix(lime, M0v.rgb * (0.7 + 0.4 * nS), cling * 0.85);
    // ferns in the cracks: tufts along the bedding cracks, hanging a little below them
    let wfe = bl(0.8, fp) * wall;
    if (wfe > 0.0) {
      let fb = 1.0 - sstep(0.2, 0.9, abs(bedS - bedPos + 0.25));
      if (fb > 0.0 || !KN_SWALL) { // (only near a bed: the same picture)
        let fern = fb * sstep(select(0.15, 0.5, SCAN), select(0.55, 0.8, SCAN), cvn(vec2f(u * (1.0 / 0.9), bk * 3.1), 291u));
        lime = mix(lime, M0v.rgb * vec3f(0.8, 0.95, 0.6) * (0.7 + 0.5 * nS), fern * wfe * 0.9);
      }
    }
    // canopy: rounded crowns (geometry) shaded from their own normals; green spills down the rim in strands
    // canopy: far, patches of olive, green and yellow-green; near, every crown (the 5.5 m domes of terrfn) has its
    // own green, a few are rust or in flower, with leaf clumps and dark gaps between the crowns
    // (subtropical broadleaf and pine from a few hundred metres is a dark green, a broken one: the old far mix of
    // up to 0.19-0.24 lime read as a smooth moss cushion on every pillar)
    var canopy = mix(vec3f(0.04, 0.07, 0.025), vec3f(0.075, 0.13, 0.042), sstep(-0.5, 0.3, nM));
    canopy = mix(canopy, vec3f(0.13, 0.17, 0.05), sstep(0.25, 0.75, nL + 0.35 * nM) * 0.35);
    let top = sstep(2.5, 0.5, below) * sstep(1.0, 3.0, topH);
    // the vines reach sl <= 20 m down: further below there is no spill whatever the noise (the same picture)
    var spill = 0.0;
    if (below < 20.0 || !KN_SWALL) {
      let sl = 3.0 + 17.0 * sstep(-0.3, 0.6, cvn(vec2f(u * (1.0 / 4.3), 1.5), 288u) + 0.45 * cvn(vec2f(u * (1.0 / 1.2), 3.1), 290u));
      spill = sstep(sl, sl * 0.55, below) * sstep(1.0, 3.0, topH);
    }
    // crown clusters at 14 m, where the single 5.5 m crowns are under a pixel: a bumpy canopy (a normal, so it shades
    // in the low sun) with dark gaps between the clusters
    var crownG = vec3f(0.0);
    let wcc = bl(14.0, fp) * (1.0 - bl(5.5, fp));
    if (wcc > 0.0 && max(top, spill * wall) > 0.01) {
      let cn = cvnd(rotq(p.xz * (1.0 / 14.0)) + 2.7, 294u);
      let cg2 = rotT(cn.yz) * (5.0 / 14.0) * wcc;
      crownG = vec3f(cg2.x, 0.0, cg2.y);
      canopy *= 1.0 + (0.3 * cn.x - 0.25 * sstep(-0.2, -0.6, cn.x)) * wcc;
    }
    let cfp = bl(5.5, fp);
    if (cfp > 0.0 && max(top, spill * wall) > 0.01) {
      let cg = floor(p.xz * (1.0 / 5.5));
      var bdd = 9.0; var bid = vec2i(0);
      for (var j = -1; j <= 1; j++) {
        for (var i = -1; i <= 1; i++) {
          let ci = i32(cg.x) + i; let cj = i32(cg.y) + j;
          let pt = (vec2f(f32(ci), f32(cj)) + 0.2 + 0.6 * vec2f(chf(ci, cj, 160u), chf(ci, cj, 161u))) * 5.5;
          let d = length(p.xz - pt) / (5.5 * (0.62 + 0.35 * chf(ci, cj, 162u)));
          if (d < bdd) { bdd = d; bid = vec2i(ci, cj); }
        }
      }
      let k = chf(bid.x, bid.y, 170u);
      var cc = mix(vec3f(0.045, 0.08, 0.026), vec3f(0.08, 0.15, 0.045), chf(bid.x, bid.y, 171u));
      cc = mix(cc, vec3f(0.11, 0.17, 0.05), sstep(0.7, 0.95, chf(bid.x, bid.y, 172u)) * 0.7); // fresh leaves, not lime
      if (k < 0.02) { cc = mix(cc, vec3f(0.2, 0.11, 0.05), 0.6); }       // rare rust crown
      else if (k < 0.032) { cc = mix(cc, vec3f(0.36, 0.3, 0.32), 0.45); } // rare pale flowering crown, half blended
      else if (k < 0.045) { cc = mix(cc, vec3f(0.3, 0.28, 0.1), 0.45); }
      let lc = 1.0 + 0.35 * wvn(p.xz * (1.0 / 0.9), 173u, bl(0.9, fp)) + 0.15 * gd.x;
      let gap = sstep(0.7, 1.05, bdd);
      canopy = mix(canopy, cc * lc * (1.0 - 0.8 * gap), cfp);
    }
    // jungle floor: dark, damp, mossy; darker still at the pillar feet
    var floorC = M3v.rgb * (0.7 + 0.4 * gd.x + 0.2 * nM);
    floorC = mix(floorC, M0v.rgb * 0.55, sstep(-0.2, 0.4, nM + 0.3 * gd.x) * 0.7);
    var sf = mix(floorC, lime, wall);
    sf = mix(sf, canopy * mix(1.0, 0.75, sstep(0.0, 6.0, below)), max(top, spill * wall)); // vines darker below the rim
    sf = mix(sf, canopy * 0.8, sstep(0.55, 0.3, slope) * sstep(30.0, 8.0, below) * onPillar * fineGeo);
    alb = mix(alb, sf, wStone);
    dg += sd.yzw * wall * wStone;
    dg += crownG * max(top, spill * wall) * wStone;
    rough = mix(rough, 0.95, wStone);
    let low = sstep(70.0, 30.0, h) * (1.0 - wall);
    wet = max(wet, low * 0.6 * wStone);
  }

  // ---- Aurora Ice: a broad glacier tongue between dark nunataks, snowfields (the brightest ground), bare cyan ice
  //      with medial moraines, crevasse and serac fields, a blue calving cliff, black-sand outwash, bergs ----
  if (wIce > 0.01) {
    let gl = mB.w;
    // flow: the broad downhill direction (64 m level), moraines run along it, ogives across it
    let cl = clipS(lb, p.xz);
    let fl2 = length(cl.yz);
    let bd = select(vec2f(1.0, 0.0), -cl.yz / max(fl2, 1e-4), fl2 > 1e-4);
    let acr = dot(p.xz, vec2f(-bd.y, bd.x)) + 40.0 * nL + 9.0 * nM;
    let along = dot(p.xz, bd) + 18.0 * nM;
    // snow: wind-packed on the gentle upper ice and in hollows on the nunataks; scoured off the lower tongue
    let snowN = nM * 0.6 + 0.4 * nS + 0.5 * nL;
    let upper = sstep(110.0, 240.0, h + 60.0 * nL);
    let snowIce = sstep(-0.2, 0.25, snowN + 1.1 * upper - 0.75) * sstep(0.3, 0.12, slope);
    let snowRock = sstep(0.0, 0.3, snowN + 0.6 * max(conc, 0.0) * 4.0 + 0.4 * upper - 0.2) * sstep(0.45, 0.2, slope) * sstep(6.0, 30.0, h);
    // bare glacier ice: deep cyan, paler where weathered, darker blue on the steep faces (cliff, serac walls)
    var ice = mix(vec3f(0.3, 0.56, 0.68), vec3f(0.55, 0.74, 0.82), sstep(-0.4, 0.6, nM + 0.5 * nS));
    let og = sstep(0.6, 0.95, 0.5 + 0.5 * sin(along * (6.2832 / 90.0))) * bl(30.0, fp) * (1.0 - upper);
    ice = mix(ice, ice * vec3f(0.7, 0.74, 0.8), og * 0.5);
    // foliation: blue and white streaks drawn out along the flow
    let wfo = bl(6.0, fp);
    if (wfo > 0.0) {
      let fo = cvn(vec2f(acr * (1.0 / 6.0), along * (1.0 / 140.0)), 319u);
      ice = mix(ice, mix(ice * vec3f(0.75, 0.88, 1.0), ice * vec3f(1.2, 1.12, 1.05), sstep(-0.4, 0.4, fo)), 0.6 * wfo);
    }
    // medial moraines: dark rock-debris stripes along the flow, broken and of varied width
    let mw = 0.025 + 0.03 * (0.5 + 0.5 * nL);
    let mr = (1.0 - sstep(mw * 0.5, mw, abs(fract(acr * (1.0 / 260.0)) - 0.5))) * sstep(-0.3, 0.2, nM + 0.5);
    let mor = mr * (1.0 - upper * 0.8) * sstep(0.35, 0.15, slope);
    ice = mix(ice, vec3f(0.055, 0.05, 0.048) * (0.8 + 0.5 * gd.x + 0.3 * nS), mor * 0.85);
    let steepI = sstep(0.35, 0.75, slope);
    ice = mix(ice, vec3f(0.1, 0.36, 0.55) * (0.85 + 0.3 * nS), steepI * (1.0 - mor));
    // seracs: blue-white blocks with fresh snow caps; crevasses: rim cyan -> deep blue
    let ser = mB.y;
    ice = mix(ice, vec3f(0.62, 0.8, 0.9), ser * (1.0 - steepI) * 0.6);
    let crev = mB.x;
    ice = mix(ice, vec3f(0.08, 0.4, 0.62), sstep(0.08, 0.45, crev));
    ice = mix(ice, vec3f(0.01, 0.05, 0.18), sstep(0.45, 0.95, crev));
    let snowC = vec3f(0.8, 0.84, 0.88) * (0.96 + 0.06 * nS); // snow albedo 0.8-0.9
    let snowOnIce = snowIce * (1.0 - crev) * (1.0 - mor);
    ice = mix(ice, snowC, snowOnIce);
    // sastrugi on the snow: fine elongated wind ridges
    let ws = bl(0.9, fp) * snowOnIce;
    if (ws > 0.0) {
      let sq = vec2f(p.x * 0.8 + p.z * 0.6, -p.x * 0.6 + p.z * 0.8) * vec2f(1.0 / 0.9, 1.0 / 5.0);
      let sn = cvnd(sq, 292u);
      dg += vec3f(sn.y * (0.8 / 0.9) - sn.z * (0.6 / 5.0), 0.0, sn.y * (0.6 / 0.9) + sn.z * (0.8 / 5.0)) * 0.12 * ws * gl;
      ice *= 1.0 + 0.04 * sn.x * ws;
    }
    // nunataks: near-black basalt, frost-shattered, snow in their hollows and ledges
    var nun = M1v.rgb * (0.7 + 0.4 * nM) * rd.x;
    nun = mix(nun, snowC * 0.97, snowRock);
    // black-sand outwash: braided wet channels, stranded ice chunks near the water
    var sand = M3v.rgb * (0.8 + 0.4 * gd.x + 0.3 * nM);
    let braid = 1.0 - sstep(0.04, 0.12, abs(cvn(vec2f(acr * (1.0 / 35.0), along * (1.0 / 220.0)), 295u)));
    let plain = sstep(4.0, 1.5, h) * sstep(-0.2, 0.3, h) * (1.0 - gl);
    let wetS = max(sstep(1.2, 0.2, h + 0.3 * nS), braid * plain * 0.8);
    var chunk = 0.0;
    if (fp < 0.2 && h > 0.05 && h < 3.0) {
      let pb = pebbles(p.xz + vec2f(13.0, 7.0), 1.2);
      let has = select(0.0, 1.0, pb.w < 0.1) * sstep(0.05, 0.2, pb.x) * bl(1.2, fp);
      chunk = has;
      dg += vec3f(pb.y, 0.0, pb.z) * 1.4 * has;
    }
    sand = mix(sand, vec3f(0.62, 0.8, 0.88), chunk);
    var land = mix(sand, nun, max(rockW, sstep(8.0, 18.0, h)));
    var ia = mix(land, ice, gl);
    // bergs: blue-white with cyan translucent rims and faces, a pale turquoise shelf under the water
    let bergM = mB.z;
    let berg = sstep(0.5, 0.6, bergM);
    let shelf = sstep(0.0, 0.08, bergM) * (1.0 - berg);
    let thin = (1.0 - sstep(0.5, 0.8, bergM)) * berg; // thin rim of the berg
    var bc = mix(vec3f(0.6, 0.8, 0.9), vec3f(0.88, 0.94, 0.98), sstep(-0.2, 0.4, cvn(vec2f(h * (1.0 / 0.7), u * 0.05), 293u)));
    bc = mix(bc, vec3f(0.18, 0.6, 0.76), max(thin, sstep(0.5, 0.85, slope)) * 0.7);
    ia = mix(ia, bc, berg);
    ia = mix(ia, vec3f(0.3, 0.75, 0.82), shelf);
    alb = mix(alb, ia, wIce);
    iceSnow = (snowOnIce * gl + snowRock * (1.0 - gl) * (1.0 - plain) + berg * (1.0 - thin) * 0.6) * wIce;
    iceThin = (thin + steepI * gl * 0.7 + crev * 0.5 + ser * 0.3 + shelf * 0.5) * wIce;
    let glow = crev * crev * 0.55 + berg * (thin * 0.35 + sstep(0.5, 0.9, slope) * 0.12) + shelf * 0.5 + gl * steepI * 0.08;
    let gcol = mix(M6v.rgb, vec3f(0.05, 0.3, 0.9), crev * 0.6);
    emis += gcol * M6v.w * glow * wIce * 0.6;
    let iceR = mix(0.3, 0.16, steepI);
    rough = mix(rough, mix(mix(mix(0.85, 0.3, chunk), iceR, gl), 0.7, max(iceSnow, 0.0)), wIce);
    rough = mix(rough, 0.14, wetS * (1.0 - gl) * wIce);
    f0 = mix(f0, mix(0.03, 0.05, max(chunk, gl * (1.0 - snowOnIce))), wIce);
    wet = max(wet, (1.0 - gl) * wetS * 0.7 * wIce);
    dg *= 1.0 - shelf;
  }

  // ---- Lumen Deep: near-black velvet ground, delta veins pulsing out of glowing sinkholes, amber lichen,
  //      pale teal faceted crystals with inner glow ----
  if (wLum > 0.01) {
    // near-black indigo velvet
    var lg = mix(M1v.rgb, vec3f(0.012, 0.01, 0.032), 0.7) * (0.75 + 0.35 * gd.x + 0.25 * nM);
    // amber-gold lichen: large soft patches (tens of metres) with a speckled edge: the complementary accent
    let lichN = 0.7 * nM + 0.55 * nL + 0.25 * nS;
    let lich = sstep(0.25, 0.7, lichN) * (1.0 - sstep(0.3, 0.5, slope)) * (0.75 + 0.25 * sstep(-0.3, 0.4, gd.x + nS));
    lg = mix(lg, vec3f(0.26, 0.13, 0.02) * (0.75 + 0.5 * gd.x), lich * 0.9);
    emis += vec3f(0.45, 0.22, 0.03) * lich * 0.035 * wLum;
    // veins: bold, branching, pulsing outward from the nearest sinkhole
    let rho = mA.x * 6.0;
    let vein = mA.w;
    lg = mix(lg, vec3f(0.02, 0.1, 0.1), vein);
    // crystals
    let cr = mB.y * M5v.y;
    let ccol = vec3f(0.3, 0.68, 0.64);
    lg = mix(lg, ccol, cr);
    // the pools at the delta sources: bright cyan water and a glowing rim
    let underL = sstep(0.0, -4.0, h);
    emis += mix(M6v.rgb, vec3f(0.4, 1.0, 0.95), 0.4) * underL * 1.2 * M6v.w * wLum;
    let rim = sstep(0.9, 0.98, rho) * sstep(1.08, 1.0, rho) * sstep(-0.5, 0.6, h);
    emis += M6v.rgb * rim * 0.35 * M6v.w * wLum;
    lg = mix(lg, vec3f(0.05, 0.25, 0.24), rim * 0.5);
    // the pulsing veins, the crystals' inner glow and the glints: animated or view-dependent, never baked
    if (gBakeL < 0) { emis += lumenLive(p, fp, tm, mA, mB, M5v, M6v, gn, V) * wLum; }
    alb = mix(alb, lg, wLum);
    rough = mix(rough, mix(0.9, 0.18, cr), wLum);
    f0 = mix(f0, mix(0.03, 0.08, cr), wLum);
    sheen = wLum * (1.0 - cr);
    if (fp < 0.1) { let fz = cvnd(p.xz * (1.0 / 0.07), 303u); dg += vec3f(fz.y, 0.0, fz.z) * 0.04 * bl(0.07, fp) * wLum; }
  }


  // ---- Coral Atoll: white coral sand above and under the lagoon, a mottled coral reef flat and patch reefs
  //      (ochre, mauve, olive algae), darker coral down the drop-off, palm-green motus and a jungle volcanic core ----
  if (wAtoll > 0.01) {
    let sand = M3v.rgb * (0.92 + 0.1 * gd.x + 0.06 * nM);
    // (sand ripples and caustics on the lagoon floor are drawn through the water: composite.wgsl)
    var at = sand;
    // coral heads on the lagoon floor: dark blotches 3-15 m across
    let chd = sstep(0.42, 0.7, cvn(rotq(p.xz * (1.0 / 9.0)), 490u) + 0.3 * nS) * sstep(-1.0, -2.0, h) * sstep(-20.0, -8.0, h);
    at = mix(at, vec3f(0.2, 0.15, 0.11) * (0.8 + 0.4 * gd.x), chd * 0.85);
    // reef: the shallow hard ground (reef flat, patch reef tops) between ~-3 m and the surface, mottled ochre-brown
    // at 2-20 m (the water over it turns it turquoise)
    let reefZ = sstep(-3.2, -1.4, h) * sstep(0.4, -0.2, h);
    let cm = 0.6 * nM + 0.5 * nS + 0.4 * gd.x;
    var coral = mix(vec3f(0.5, 0.36, 0.2), vec3f(0.3, 0.2, 0.13), sstep(-0.3, 0.4, nL + 0.5 * nS)); // ochre .. brown
    coral = mix(coral, vec3f(0.22, 0.26, 0.13), sstep(0.3, 0.8, cm) * 0.4); // olive turf algae
    coral = mix(coral, sand * 0.95, sstep(-0.2, -0.7, cm) * 0.5); // sand channels through the flat
    let rz = reefZ * sstep(-0.35, 0.15, cm + 0.3 * sstep(-1.0, -0.5, h));
    at = mix(at, coral * (0.8 + 0.3 * gd.x), rz);
    // the drop-off: below ~6 m outside the lagoon sand gives way to darker coral slope
    let deep = sstep(-6.0, -22.0, h) * sstep(0.04, 0.12, slope);
    at = mix(at, vec3f(0.16, 0.15, 0.14) * (0.8 + 0.4 * gd.x), deep * 0.8);
    // land: beach sand up to ~1.5 m, a light coconut fringe along the shore, darker forest up the core's ridges
    let land = sstep(1.0, 2.2, h + 0.6 * nS);
    var veg = M0v.rgb * (0.75 + 0.3 * nM + 0.25 * gd.x);
    veg = mix(veg, veg * vec3f(1.25, 1.2, 0.75), sstep(0.3, 0.8, nL) * 0.4); // sun-yellowed palms
    veg = mix(veg, vec3f(0.36, 0.42, 0.14) * (0.85 + 0.3 * nM), sstep(7.0, 2.5, h) * 0.7); // coconut fringe
    veg *= mix(1.0, 0.55, sstep(8.0, 60.0, h));                                // dense dark forest higher up
    veg = mix(veg, veg * 0.6, sstep(0.0, 0.25, conc) * 0.7);              // dark gullies
    at = mix(at, veg, land * (1.0 - rockW));
    at = mix(at, M1v.rgb * (0.75 + 0.3 * nM) * rd.x, rockW * sstep(5.0, 15.0, h)); // basalt crags on the core
    alb = mix(alb, at, wAtoll);
    rough = mix(rough, mix(0.75, 0.9, land), wAtoll);
    wet = max(wet, sstep(1.2, 0.2, h) * wAtoll * 0.8);
  }

  // ---- Slot Canyons: Navajo sandstone. Slot walls are smooth flowing scallops with fine beds that follow the
  //      curves, pale gold at the rim through orange to red-violet in the depths; the mesa is cream slickrock domes
  //      with cross-bed sets, cracks, potholes, sand pockets and juniper; the slot floors are soft orange sand ----
  if (wCanyon > 0.01) {
    let T10v = bfx(rwm, T10);
    // the local mesa surface (terrfn's hm without the dome swell): depth below it drives colour and the lip
    let hmL = T10v.w + 22.0 * cvn(p.xz * (1.0 / 300.0), 411u) + 5.0 * cvn(p.xz * (1.0 / 60.0), 412u);
    let rimD = M7v.y * max(hmL - h, 0.0);
    // how far down the slot this pixel is (0 rim .. 1 floor), from its own height: the baked slot mask steps from
    // texel to texel down a wall a few metres across
    let depL = T10v.z * (0.85 + 0.3 * cvn(p.xz * (1.0 / 420.0), 418u));
    let fr = rimD / max(depL, 1.0);
    let slot = sstep(0.04, 0.2, fr) * sstep(0.02, 0.1, mB.z) * wCanyon;
    // the wall is told by the slot mask (terrfn's cut: 0 on the mesa, 1 on the floor), not by the slope, which
    // swings from texel to texel on a near-vertical heightfield wall
    let wallW = sstep(0.5, 2.5, rimD) * sstep(0.97, 0.88, fr) * sstep(0.02, 0.1, mB.z) * sstep(0.06, 0.2, slope);
    // on a wall, xz noise would draw vertical streaks: the wall's own noise runs along it (u) and along the beds
    dg -= vec3f(gd.y, 0.0, gd.z) * wallW * wCanyon;
    // (sections by where they show, all to the same picture: the slot's facing only where the wall normal is used
    // (wallN), the slot walls' beds and colour only where the slickrock does not cover them (top < 1) or the wall and
    // floor read them, the slickrock and juniper only where it shows (top > 0): a mesa pixel skips the slot noises,
    // a wall pixel the slickrock ones)
    let wallN = sstep(0.5, 2.5, rimD) * sstep(0.02, 0.1, mB.z) * max(sstep(0.06, 0.2, slope), sstep(0.8, 0.95, fr));
    let top = sstep(0.36, 0.18, slope) * (1.0 - wallW);
    var hd = vec2f(1.0, 0.0); var wFace = 1.0;
    if (wallN > 0.0) {
      // the mesh's own tilt on a near-vertical heightfield wall is facet noise: keep only its facing, and take the
      // lean from the scallops (+ lean tips the normal down, under an overhang)
      // the facing comes from the slot's own centre line (terrfn's noise zero lines), not the baked gradient, which
      // turns from texel to texel on a wall a few texels across
      let mqv = 0.045 * vec2f(cvn(p.xz * (1.0 / 85.0), 478u), cvn(p.xz * (1.0 / 85.0) + vec2f(5.0, 3.0), 479u));
      let sq1 = p.xz * (1.0 / 520.0) + 0.35 * vec2f(cvn(p.xz * (1.0 / 900.0), 413u), cvn(p.xz * (1.0 / 900.0) + vec2f(3.0, 1.0), 414u)) + mqv;
      let sn1 = cvnd(sq1, 415u);
      let sq2 = p.xz * (1.0 / 210.0) + 0.3 * vec2f(cvn(p.xz * (1.0 / 380.0), 423u), cvn(p.xz * (1.0 / 380.0) + vec2f(7.0, 2.0), 424u)) + mqv * 2.4;
      let sn2 = cvnd(sq2, 425u);
      let sd1 = abs(sn1.x) / max(length(sn1.yz) * (1.0 / 520.0), 1e-5);
      let sd2 = abs(sn2.x) / max(length(sn2.yz) * (1.0 / 210.0), 1e-5);
      let use2 = sd2 < sd1 && cvn(p.xz * (1.0 / 450.0), 426u) > 0.17;
      let sg = select(sn1.yz * sign(sn1.x), sn2.yz * sign(sn2.x), use2);
      hd = -sg / max(length(sg), 1e-6);
      // how squarely the wall faces the eye: seen along a slot, any family of bed lines converges on its vanishing
      // point as rays, so the fine beds fade where the wall is seen edge-on (their spacing on screen collapses there)
      wFace = sstep(0.08, 0.35, abs(dot(vec3f(hd.x, 0.0, hd.y), V)));
    }
    var wN = 0.0; var bw = h; var sB = 0.0; var bwA = 0.0; var bwB = 0.0; var nearF = 1.0; var lipZ = 0.0;
    var lean = 0.0; var grv = 0.0; var ss = vec3f(0.0); var grain = 0.0; var grainN = vec3f(0.0);
    if (top < 1.0 || wallN > 0.0 || slot > 0.0) {
      // (3D: the contour coordinate u turns with the baked gradient, texel by texel, and would print blocks)
      wN = vn3d(p * vec3f(1.0 / 12.0, 1.0 / 3.0, 1.0 / 12.0) + vec3f(31.0, 0.0, 17.0)).x;
      // beds: height warped by a slow wave along the wall, so the lines flow round the curves
      bw = h + 2.5 * cvn(p.xz * (1.0 / 30.0), 470u) + 0.6 * wvn(p.xz * (1.0 / 14.0), 471u, bl(14.0, fp));
      // cross-bedded, as Navajo sandstone is: the laminae of one set dip one way, those of the next another way, and
      // each set is a few metres thick and wanders in 3D, its base truncating the lines under it. Level beds running
      // the length of a slot are straight lines that all converge on the vanishing point: seen down the slot they drew
      // the walls as rays of a zoom blur. (Each set's band is made on its own and the bands are blended: blending the
      // dips would pack the lines into the boundary.)
      let setN = vn3d(p * vec3f(1.0 / 8.0, 1.0 / 3.5, 1.0 / 8.0) + vec3f(2.0, 9.0, 4.0)).x;
      sB = sstep(-0.15, 0.15, setN);
      bwA = bw + dot(p.xz, vec2f(0.83, 0.56)) * 0.22 + 0.9 * wN;
      bwB = bw + dot(p.xz, vec2f(-0.6, 0.8)) * 0.3 - 0.7 * wN;
      let trunc = sstep(0.0, 0.6, abs(2.0 * sB - 1.0)); // the lines thin out towards a set boundary
      let bf = mix(sstep(0.55, 0.95, sin(bwA * (6.2832 / 0.9))), sstep(0.55, 0.95, sin(bwB * (6.2832 / 0.8))), sB) * trunc * bl(0.9, fp * 2.0) - 0.15; // fine beds: thin pale lines
      let bm = mix(sin(bwA * (6.2832 / 2.6)), sin(bwB * (6.2832 / 2.2)), sB) * (0.4 + 0.6 * trunc) * bl(2.6, fp);
      // depth colour: pale gold at the rim, orange, then deep red-violet where no sky reaches
      let gold = vec3f(0.84, 0.6, 0.36);
      let rv = vec3f(0.46, 0.19, 0.25);
      ss = mix(gold, M1v.rgb, sstep(3.0, 20.0, rimD + 3.0 * wN));
      ss = mix(ss, rv, sstep(18.0, 38.0, rimD + 4.0 * wN));
      // (the sharp bed lines soften within a few metres of the eye, where they would trace the zigzag of the wall's
      // 0.5 m mesh facets; there a world-space grain stretched along the beds keeps the rock textured: thin wavy
      // laminae from a 3D noise, which no facet bends into a line)
      nearF = mix(0.35, 1.0, sstep(4.0, 16.0, dist));
      let wgr = bl(0.5, fp) * (1.0 - sstep(10.0, 30.0, dist));
      if (wgr > 0.0) {
        let g1 = vn3d(vec3f(p.x, bw, p.z) * vec3f(1.0 / 1.6, 1.0 / 0.22, 1.0 / 1.6));
        grain = (g1.x * 0.7 + vn3d(p * vec3f(1.0 / 0.5, 1.0 / 0.12, 1.0 / 0.5) + vec3f(5.0, 1.0, 3.0)).x * 0.3) * wgr;
        // (and the wall's relief: the laminae stand out as fine ribs, so a near wall is not a smooth plaster sheet;
        // the wall's normal is its own sculpted one, gWallN, so the relief goes there)
        grainN = g1.yzw * vec3f(1.0 / 1.6, 1.0 / 0.22, 1.0 / 1.6) * (0.02 * wgr);
      }
      ss *= (0.93 + (0.12 * bf + 0.07 * bm) * nearF * mix(1.0, wFace, wallW) + 0.05 * wN + 0.12 * grain) * mix(1.0, 0.75, sstep(15.0, 40.0, rimD));
      ss = mix(ss, ss * vec3f(1.08, 0.92, 0.85), sstep(0.3, 0.8, cvn(vec2f(p.x * 0.011 + bw * 0.12, p.z * 0.011), 472u)) * 0.5); // redder beds
      // scallops: the wall bulges and hollows in long flowing S-curves (a heightfield can't overhang, so the normal
      // does: a + y gradient tips the normal down), with fine grooves along the beds
      lipZ = sstep(1.0, 4.0, rimD) * sstep(18.0, 7.0, rimD);
      let flute = sin((rimD + 0.15 * dot(p.xz, vec2f(0.6, 0.8)) + 2.0 * wN) * (6.2832 / 11.0) + 1.5 * cvn(p.xz * (1.0 / 40.0), 482u)); // (dipping and wavering: level flutes ran down the slot as rays)
      lean = wallW * (0.55 * lipZ * (0.6 + 0.4 * cvn(p.xz * (1.0 / 25.0), 483u)) + 0.55 * flute * sstep(6.0, 14.0, rimD) * mix(0.4, 1.0, wFace));
      grv = wallW * (0.12 * mix(cos(bwA * (6.2832 / 1.7)), cos(bwB * (6.2832 / 1.5)), sB) * bl(1.7, fp) + 0.04 * mix(cos(bwA * (6.2832 / 0.45)), cos(bwB * (6.2832 / 0.45)), sB) * bl(0.45, fp * 2.5));
      dg += vec3f(0.0, (lean + grv) * wCanyon, 0.0);
      // under the lip: no sky, darker
      ss *= 1.0 - 0.3 * wallW * lipZ;
    }
    // (and it rounds into the floor at the base, so the floor's sawtooth edge meets a wall lit like the floor)
    let wny = 0.12 - 0.9 * (lean + grv * nearF * wFace) + 1.6 * sstep(0.78, 0.97, fr) + 5.0 * sstep(0.94, 1.0, fr);
    gWallD = rimD;
    // (its weight runs on down to the floor, where wny has turned it up: the wall mask's own cut-offs, by depth
    // fraction and by the per-texel slope, let the mesh's texel facets through at the foot of the wall as stair-step
    // blocks)
    gWallN = vec4f(normalize(normalize(vec3f(hd.x, wny, hd.y)) - grainN), wallN * wCanyon);
    gWallL = max(gWallN.w, slot * sstep(6.0, 12.0, rimD));
    // slickrock: cream with a pale orange cast in broad patches; cross-bed sets in two directions, the boundary
    // between sets truncating the lines; cracks, potholes, sand pockets and juniper
    var sr = vec3f(0.0); var sandP = 0.0;
    if (top > 0.0) {
      // cross-bed sets (Coyote Buttes): each set's laminae dip one way, so on the rock they are the contours of the
      // height plus that dip: lines that wrap round the domes, a few metres to tens of metres apart, soft, and worn away
      // in places. Two sets with their own dips meet at a wavy boundary that truncates the lines. (Each set's band is
      // made on its own and the bands are blended: blending the dips would pack hundreds of lines into the boundary.)
      let setS = sstep(-0.12, 0.12, cvn(p.xz * (1.0 / 110.0), 496u));
      let xw = 1.0 * cvn(p.xz * (1.0 / 40.0), 498u) + 2.0 * cvn(p.xz * (1.0 / 160.0), 497u);
      let lamA = h + dot(p.xz, vec2f(0.83, 0.56)) * 0.09 + xw;
      let lamB = h + dot(p.xz, vec2f(-0.6, 0.8)) * 0.12 + xw;
      let xB = 0.5 + 0.5 * mix(sin(lamA * (6.2832 / 3.6)), sin(lamB * (6.2832 / 2.9)), setS);
      let xb = 0.5 + 0.5 * mix(sin(lamA * (6.2832 / 0.9)), sin(lamB * (6.2832 / 0.8)), setS);
      let crust = sstep(0.1, 0.7, cvn(p.xz * (1.0 / 45.0), 602u) + 0.3 * nM);
      let wear = sstep(-0.3, 0.4, cvn(p.xz * (1.0 / 70.0), 604u)) * (1.0 - 0.7 * crust);
      let orng = sstep(-0.3, 0.7, cvn(p.xz * (1.0 / 140.0), 475u));
      sr = mix(M2v.rgb * 0.92, mix(M2v.rgb, M1v.rgb, 0.7),
        clamp(0.12 + 0.5 * orng + wear * (0.42 * xB * bl(30.0, fp) + 0.12 * xb * bl(8.0, fp)) - 0.14, 0.0, 1.0));
      sr *= 0.95 + 0.1 * gd.x + 0.08 * nM;
      sr = mix(sr, sr * vec3f(0.74, 0.66, 0.62), crust * 0.55); // weathered grey-brown crust
      var crk = 0.0; let kN = sstep(-0.2, 0.3, nM); let wk1 = bl(4.0, fp); let wk2 = bl(1.5, fp);
      if (kN > 0.0 && wk1 > 0.0) { crk += sstep(0.05, 0.0, abs(cvn(p.xz * (1.0 / 18.0), 499u))) * wk1; }
      if (kN > 0.0 && wk2 > 0.0) { crk += 0.6 * sstep(0.04, 0.0, abs(cvn(rotq(p.xz * (1.0 / 6.0)), 477u))) * wk2; }
      crk *= kN;
      sr *= 1.0 - 0.4 * min(crk, 1.0);
      var pot = 0.0; let wpo = sstep(0.0, 0.4, nS) * bl(2.0, fp);
      if (wpo > 0.0) { pot = sstep(0.62, 0.72, cvn(rotq(p.xz * (1.0 / 5.0)) + 2.3, 473u)) * wpo; }
      sr = mix(sr, M1v.rgb * 0.45, pot * 0.8);
      sandP = sstep(0.04, 0.22, conc + 0.12 * nS);
      sr = mix(sr, M3v.rgb * (0.95 + 0.1 * gd.x), sandP);
    }
    var cc = mix(ss, sr, top);
    // slot floors: soft sand, banked a few metres up the wall base in a ragged drift
    cc = mix(cc, M3v.rgb * (0.82 + 0.2 * gd.x), slot * max(sstep(0.8 + 0.06 * wN, 0.97, fr), sstep(0.2, 0.06, slope) * sstep(0.6, 0.85, fr))); // (the slope term only low in the slot: per texel, it drew the floor's edge as a sawtooth up the wall)
    if (top > 0.0) {
      // juniper: round dark crowns 2-5 m across, one at most per 11 m cell, each with a soft shadow on the sun's far
      // side; thicker where sand gathers
      let jq = p.xz * (1.0 / 11.0);
      let jc = floor(jq);
      let ci = i32(jc.x); let cj = i32(jc.y);
      let jo = vec2f(chf(ci, cj, 605u), chf(ci, cj, 606u)) * 0.7 + 0.15;
      let jr = (0.1 + 0.11 * chf(ci, cj, 607u)) * 11.0;
      let jd = length((jq - jc - jo) * 11.0);
      let jOn = step(chf(ci, cj, 608u), 0.32 * sstep(-0.5, 0.2, cvn(p.xz * (1.0 / 200.0), 474u)) + 0.3 * sandP) * top * (1.0 - slot);
      let Ls = FR.sun.xz / max(length(FR.sun.xz), 1e-3);
      let jsd = length((jq - jc - jo) * 11.0 + Ls * jr * 0.9);
      let jSh = sstep(jr * 1.15, jr * 0.6, jsd) * jOn * bl(2.0 * jr, fp);
      cc *= 1.0 - 0.45 * jSh;
      let jun = sstep(jr, jr * 0.75, jd) * jOn * bl(2.0 * jr, fp);
      cc = mix(cc, vec3f(0.035, 0.05, 0.025), jun);
    }
    alb = mix(alb, cc, wCanyon);
    rough = mix(rough, 0.85, wCanyon);
    // deep in a slot the walls glow with light bounced off the sunlit upper walls (warm, strongest mid-depth)
    // (weaker in the depths, which see more of the blue slit of sky: that turns the red rock violet)
    let deepS = sstep(3.0, 12.0, rimD) * mix(0.45, 1.0, sstep(42.0, 20.0, rimD)) * slot;
    gBounce = vec3f(1.0, 0.72, 0.45) * deepS * 0.4;
  }

  // ---- Alpine Crown: belts by altitude and slope. Grey gravel shores on the turquoise lakes, flower meadows,
  //      larch and pine forest on the lower slopes, granite (pale grey-orange, vertical joints) above, snow on the
  //      gentle high ground and blue-white hanging glaciers ----
  if (wAlp > 0.01) {
    let hz = h + 40.0 * nL + 15.0 * nM;
    // meadow
    var mead = M0v.rgb * (0.85 + 0.2 * nL + 0.15 * gd.x);
    mead = mix(mead, mead * vec3f(1.2, 1.15, 0.8), sstep(0.2, 0.7, nM) * 0.35);
    mead = mix(mead, mead * vec3f(1.35, 1.15, 0.65), sstep(0.1, 0.6, nL + 0.5 * nS) * 0.45); // dry, flowering patches
    mead = mix(mead, mead * 0.72, sstep(0.15, 0.5, conc) * 0.5);                         // damp hollows
    let wb = bl(2.5, fp);
    if (wb > 0.0) { // scattered boulders
      let bd = sstep(0.7, 0.8, cvn(rotq(p.xz * (1.0 / 2.5)), 487u) + 0.15 * nS);
      mead = mix(mead, M1v.rgb * (1.05 + 0.2 * gd.x), bd * wb * 0.85);
    }
    // (hay meadow, not a lawn: seed heads and dry stalks grey the green, in patches the size of a field and of a stride)
    mead = mix(vec3f(luma(mead)) * vec3f(1.08, 1.0, 0.78), mead, 0.62) * (0.8 + 0.14 * nS * bl(3.1, fp) + 0.16 * wvn(rotq(p.xz * (1.0 / 11.0)), 488u, bl(11.0, fp)));
    // forest: dense dark conifer clumps with gaps, a few golden larch
    // (slope = 1 - n.y: 0.2 is ~37 deg, 0.5 is 60 deg); a ragged tree line around 500 m
    var forest = vec3f(0.035, 0.06, 0.03);
    let wtr = bl(14.0, fp);
    if (wtr > 0.0 && dist > 470.0) {
      let cl = cvn(rotq(p.xz * (1.0 / 14.0)), 480u) + 0.35 * wvn(p.xz * (1.0 / 5.0), 484u, bl(5.0, fp));
      forest = mix(vec3f(0.06, 0.09, 0.04), vec3f(0.025, 0.04, 0.02), sstep(-0.5, 0.6, cl) * wtr);
      forest = mix(forest, vec3f(0.3, 0.24, 0.07), sstep(0.7, 0.95, cvn(rotq(p.xz * (1.0 / 22.0)) + 3.0, 481u)) * 0.3 * wtr); // larch
    }
    // the trees themselves stand to ~700 m (flora layers 10, 11); the painted canopy takes over beyond them, and under
    // them lies a forest floor: needles, moss, bare earth
    let fdA = alpForest(nL, nM, slope, h);
    let fd = fdA * sstep(480.0, 720.0, dist);
    gFir = firKeep(fdA, slope, h);
    mead = mix(mead, mix(vec3f(0.05, 0.06, 0.028), vec3f(0.085, 0.068, 0.042), sstep(-0.3, 0.5, nS + 0.6 * gd.x)), fdA * 0.75);
    // a bumpy canopy: crowns catch light on their sun side (a normal, so it reads at distance too)
    let wcn = bl(7.0, fp);
    if (wcn > 0.0 && fd > 0.01) { let cn = cvnd(rotq(p.xz * (1.0 / 7.0)), 486u); dg += vec3f(cn.y, 0.0, cn.z) * 0.35 * fd * wcn; }
    var ac = mix(mead, forest, fd);
    // granite: grey with a faint warm cast and dark water streaks down the fall line
    var gr = M1v.rgb * (0.8 + 0.2 * nM * sstep(0.5, 0.3, slope) + 0.15 * gd.x) * mix(1.0, rd.x, 0.8);
    gr = mix(gr, gr * vec3f(1.12, 1.0, 0.88), sstep(0.0, 0.7, nL) * 0.25);
    // (blocky jointing comes from rockDetail's 10 m and 30 m fracture facets and their dark creases, which reach
    // the far faces too: the three 3D noises of the old near-only joint sets are not drawn on top any more)
    gr *= mix(1.0, 0.5, sstep(0.0, 0.35, conc) * sstep(0.6, 0.3, slope)); // gullies and couloirs in shadow (not on the steep faces, where the baked concavity smears down the wall into soft dark blotches)
    let rockA = max(rockW * (1.0 - fd), sstep(0.42, 0.54, slope + 0.06 * nM));
    ac = mix(ac, gr, rockA);
    // ribs and runnels down the faces at 10-40 m (a normal: reads where the mesh is too coarse for them)
    let wrb = bl(24.0, fp);
    if (wrb > 0.0 && rockA > 0.01) {
      let rn = cvnd(rotq(p.xz * (1.0 / 24.0)) + vec2f(0.0, p.y * (1.0 / 60.0)), 447u);
      dg += vec3f(rn.y, 0.0, rn.z) * 0.6 * rockA * wrb * wAlp; // (the 10 m runnels are the fracture's 10 m octave now)
    }
    // scree fans and moraine at the foot of the walls
    let scr = sstep(0.08, 0.14, slope) * sstep(0.36, 0.28, slope) * sstep(250.0, 380.0, hz) * sstep(-0.1, 0.3, conc + 0.2 * nS);
    ac = mix(ac, M1v.rgb * 1.4 * (0.85 + 0.3 * gd.x), scr * 0.85); // pale grey scree fans under the walls
    // snow on the gentle high ground; glacier ice (the terrain's hanging glaciers)
    // snow: white above the line, reaching down the gullies with a ragged edge; rock ribs show through on the
    // steep faces
    let wsn = bl(20.0, fp);
    var sR = 0.0; // ragged edge: snow holds in hollows and on ledges at 5-20 m
    if (wsn > 0.0) { sR = (cvn(p.xz * (1.0 / 20.0) + vec2f(p.y * (1.0 / 25.0), 0.0), 449u) + 0.5 * wvn(p.xz * (1.0 / 6.0), 450u, bl(6.0, fp)) +
      0.25 * wvn(rotq(p.xz * (1.0 / 2.5)), 609u, bl(2.5, fp))) * wsn; }
    // (the edge follows the gullies: concavity at two scales, and on the faces a noise stretched down the fall line
    // that draws couloir fingers and bare ribs between them, not the round outline of a broad height noise)
    var sV = 0.0;
    let wsv = bl(28.0, fp) * sstep(0.15, 0.35, slope);
    if (wsv > 0.0) {
      var s9 = 0.0; let w9 = bl(9.0, fp);
      if (w9 > 0.0) { s9 = vn3d(p * vec3f(1.0 / 9.0, 1.0 / 60.0, 1.0 / 9.0) + vec3f(1.0, 3.0, 7.0)).x * w9; }
      sV = (vn3d(p * vec3f(1.0 / 28.0, 1.0 / 160.0, 1.0 / 28.0) + vec3f(4.0, 0.0, 9.0)).x + 0.5 * s9) * wsv;
    }
    // (and the large couloirs and ragged lobes at 45-120 m, which still read from far off and in the coarse bake)
    let sR45 = wvn(rotq(p.xz * (1.0 / 45.0)) + vec2f(0.0, p.y * (1.0 / 40.0)), 610u, bl(45.0, fp)) +
      0.8 * vn3d(p * vec3f(1.0 / 70.0, 1.0 / 320.0, 1.0 / 70.0) + vec3f(2.0, 5.0, 3.0)).x * sstep(0.15, 0.35, slope) +
      0.6 * cvn(rotq(p.xz * (1.0 / 120.0)) + 1.7, 611u);
    // a wide margin of thinning cover, broken by the small-scale noise into a dusting with rock showing through
    // (the cover itself is altitude with a gully reach: its outline must not be the shape of the snow, or the
    // noise in it prints round patches; the shapes come from the ledges, couloirs and caps below)
    let cover = sstep(M2v.w - 60.0, M2v.w + 40.0, h + 15.0 * nL + 8.0 * nM + 120.0 * conc + 40.0 * sR45);
    // Where snow lies is read from the terrain's shape at fixed scales, from the clip heights themselves (24 m and
    // 80 m baselines), not from this level's normal: a coarse level's normal smooths a face into gentle patches, which
    // took snow as round spots mid-face. Early-summer granite (Dolomites, Patagonia): a full cap only on the gentle
    // summit shoulders; on the faces, thin bands on the ledges between rock bands (where the face is locally flatter
    // than its 80 m trend) and long streaks down the couloirs; bare rock on the steep walls.
    var snowF = 0.0;
    if (cover > 0.01) {
      let ex = vec2f(1.0, 0.0); let ez = vec2f(0.0, 1.0);
      gCost += 1.0; // four height gathers
      let g80 = vec2f(clipH(l0, p.xz + ex * 80.0) - clipH(l0, p.xz - ex * 80.0), clipH(l0, p.xz + ez * 80.0) - clipH(l0, p.xz - ez * 80.0)) * (1.0 / 160.0);
      let s80 = length(g80); // tangent of the slope over 80 m
      // (the 24 m slope is the clip level's own gradient now: the ledges come from the rock's facets, so the 24 m
      // taps only told the sheerest walls apart, and four height gathers per snowy pixel paid for that)
      let s24 = length(cd.yz);
      // (a cap only on the convex shoulders: a gentle bench mid-face is a ledge, not a summit)
      let cap = sstep(0.5, 0.3, s80 + 0.3 * sR45 + 0.1 * sR) * sstep(0.08, -0.06, conc + 0.05 * sR45);
      // ledges: snow holds where the broken rock itself turns flatter, the mesh plus the fracture facets and ribs of
      // this pixel (~50 deg and gentler), more readily where the face is flatter than its 80 m trend (a slope break).
      // So a patch takes the outline of its shelf and stops at the crease above and below it. (The old ledges were
      // sine bands of warped height every 24 m, laid on the face regardless of its shape: across a couloir they drew
      // the white rungs of a ladder.)
      let nR = normalize(gn - (dg - gn * dot(dg, gn)));
      let bench = sstep(-0.25, 0.1, s80 - s24 + 0.15 * sR45);
      let ledge = sstep(0.45, 0.62, nR.y + 0.06 * sR + 0.1 * bench);
      // couloirs: long streaks down the gullies (concavity plus the fall-line noise)
      // (a 40 m x 260 m noise stretched down the fall line, unfiltered: it must survive the coarse bake far off)
      // (its zero sheets cut the faces in thin lines down the fall line; the gullies widen them)
      let coulN = vn3d(p * vec3f(1.0 / 40.0, 1.0 / 300.0, 1.0 / 40.0) + vec3f(6.0, 2.0, 8.0)).x;
      let coul = sstep(0.8, 0.93, 1.0 - abs(coulN) + 2.0 * max(conc, 0.0) + 1.2 * max(ca, 0.0) + 0.15 * sV);
      let face = max(ledge, coul) * sstep(5.5, 4.0, s24); // the sheerest walls (over ~78 deg) hold nothing
      snowF = sstep(0.3, 0.7, cover + 0.3 * sR + 0.15 * sV) * max(cap, face);
    }
    // snow is a pack, not paint: it fills the joints and runnels of the rock under it and takes its own surface,
    // wind-shaped: drifts tens of metres long across the wind with scoured, harder crests (a little greyer and glazed)
    // and, close up, sastrugi ridges along the wind. These are what give a snowfield its shading: a flat white
    // albedo on a smooth surface reads as paper.
    var scour = 0.0; var snowAt = 1.0;
    if (snowF > 0.01) {
      // (on a steep face the pack is thin: the rock's relief shows through, and the snow is fluted: spindrift and
      // sloughs cut grooves a few metres apart down the fall line)
      let steepS = sstep(0.2, 0.45, slope);
      dg *= 1.0 - 0.85 * snowF; // (the rock's sharp joints under it would crumple the snow like paper)
      let wFl = bl(7.0, fp) * steepS;
      var flv = 0.0;
      if (wFl > 0.0) {
        let fl = vn3d(p * vec3f(1.0 / 7.0, 1.0 / 50.0, 1.0 / 7.0) + vec3f(8.0, 1.0, 3.0));
        // (ridged: sharp crests between the grooves)
        dg -= sign(fl.x) * fl.yzw * vec3f(1.0 / 7.0, 1.0 / 50.0, 1.0 / 7.0) * (2.2 * snowF * wFl);
        flv = fl.x * wFl;
      }
      // ragged, streaky edges on the faces: the pack thins out down the grooves first, and bare rock shows in some
      // runnels inside it (no clean outline pasted on the rock)
      snowF *= sstep(-0.35, 0.25, flv + 1.6 * (snowF - 0.5));
      // (and the pack is not one white: older firn and wind-blown grit in streaks and patches, fresher snow in the
      // hollows; mid-summer mountain snow is ~0.6-0.8, not the 0.9 of a fresh fall, which sat on the tone curve's
      // shoulder where a sunlit field has no detail left)
      snowAt = (1.0 + 0.12 * flv + 0.05 * nS) * (0.86 + 0.14 * sstep(-0.7, 0.7, sR + 0.4 * max(conc, 0.0) * 4.0));
      let wd = vec2f(0.83, 0.55); let wp = vec2f(-wd.y, wd.x);
      let wDr = bl(26.0, fp);
      if (wDr > 0.0) {
        let dn = cvnd(vec2f(dot(p.xz, wp) * (1.0 / 70.0), dot(p.xz, wd) * (1.0 / 26.0)), 452u);
        let gD = (wp * (dn.y / 70.0) + wd * (dn.z / 26.0)) * 4.0;
        dg += vec3f(gD.x, 0.0, gD.y) * snowF * wDr;
        scour = sstep(0.25, 0.75, dn.x + 0.3 * nS) * wDr;
      }
      let wSg = bl(2.2, fp);
      if (wSg > 0.0) {
        let sg = cvnd(vec2f(dot(p.xz, wp) * (1.0 / 2.2), dot(p.xz, wd) * (1.0 / 9.0)), 453u);
        let gS = (wp * (sg.y / 2.2) + wd * (sg.z / 9.0)) * 0.16;
        dg += vec3f(gS.x, 0.0, gS.y) * snowF * wSg * (0.4 + 0.6 * scour);
      }
    }
    let snowC = M2v.rgb * snowAt * (0.84 + 0.08 * nS - 0.08 * sstep(0.7, 0.3, cover)) * mix(vec3f(1.0), vec3f(0.9, 0.94, 0.98), scour * 0.7);
    ac = mix(ac, snowC, snowF);
    // glacier ice: grey-white with blue crevasse lines across the flow
    let gl = mB.w * wAlp;
    var ice = mix(vec3f(0.62, 0.72, 0.8), M2v.rgb * 0.9, sstep(0.0, 0.6, nM + 0.3 * nS));
    let wcv = bl(9.0, fp);
    if (wcv > 0.0 && gl > 0.01) {
      let cv = cvn(vec2f(u * (1.0 / 60.0), dot(p.xz, down) * (1.0 / 9.0)), 485u);
      ice = mix(ice, vec3f(0.16, 0.26, 0.36), (1.0 - sstep(0.02, 0.07, abs(cv))) * wcv * 0.8);
    }
    ac = mix(ac, ice, gl);
    // lake shores: grey gravel just around the water
    let shoreA = sstep(4.0, 1.0, h + 1.5 * nS);
    ac = mix(ac, M3v.rgb * (0.8 + 0.3 * gd.x), shoreA);
    alb = mix(alb, ac, wAlp);
    rough = mix(rough, mix(0.9, 0.45 - 0.12 * scour * snowF, max(snowF, gl)), wAlp);
    iceSnow = max(iceSnow, max(snowF, gl) * wAlp * 0.6);
    wet = max(wet, shoreA * 0.5 * wAlp);
  }

  } // live material path
  if (gBakeL >= 0) { // material bake: store the macro material (before coast, weather and wetness darkening)
    gMat.a = vec4f(sqrt(max(alb, vec3f(0.0))), rough);
    gMat.b = vec4f(dg, f0);
    gMat.c = vec4f(emis, max(rockW, screeW));
    gMat.d = vec4f(wet, flatN, iceSnow, iceThin);
    var ob: FOut; return ob;
  }

  // ---- coast and weather (DESIGN 12) ----
  // surf on the beach (clip.wgsl): the swash sheet runs up and drains back with a foam lace at its edge, leaving wet
  // sand up to the run-up; tide pools sit in rock shelves just above the water. 3 clip fetches, near the shore only.
  var foamS = 0.0;
  let surfAmt = min(bfx(rw, G3).w * 1.6, 1.0);
  if (h < 3.0 && h > -0.6 && surfAmt > 0.01 && dist < 1500.0) {
    gCost += 4.0;
    let sw = surfSwash(p.xz, h, shoreFrame(p.xz), surfAmt, tm);
    wet = max(wet, max(sw.z * 0.75, sw.x));
    rough = mix(rough, 0.06, sw.x);
    flatN = max(flatN, sw.x * 0.6);
    foamS = sw.y;
    let pool = rockW * sstep(0.3, 0.12, slope) * sstep(-0.2, 0.3, h) * sstep(1.8, 1.2, h)
             * sstep(0.2, 0.45, cvn(p.xz * (1.0 / 3.5), 569u) + 0.35 * nS);
    alb = mix(alb, vec3f(0.015, 0.035, 0.04) + alb * 0.35, pool);
    wet = max(wet, pool); rough = mix(rough, 0.04, pool); flatN = max(flatN, pool);
  }
  // rain (weather stub, fx/terrain.js): ground darkens with the wetness, puddles gather on flat hollows and dry out
  // as the wetness falls; rain roughens their surface. Snow, ice and salt crust are left alone.
  let gw = groundWet() * (1.0 - wIce) * (1.0 - wSalt);
  if (gw > 0.01) {
    wet = max(wet, gw * (0.6 + 0.4 * sstep(0.0, 0.3, conc)));
    let pud = sstep(0.08, 0.025, slope) * sstep(0.55, 0.8, gw + 0.5 * conc + 0.25 * cvn(p.xz * (1.0 / 4.0), 570u) + 0.1 * nS);
    alb = mix(alb, alb * 0.5, pud);
    wet = max(wet, pud); flatN = max(flatN, pud);
    rough = mix(rough, mix(0.03, 0.2, rainNow()), pud);
  }

  // underwater: darker, wet
  let under = sstep(0.3, -0.5, h);
  wet = max(wet, under);
  alb *= 1.0 - 0.45 * clamp(wet, 0.0, 1.0);
  rough = mix(rough, 0.25, clamp(wet, 0.0, 1.0) * 0.7);
  alb = mix(alb, vec3f(0.8, 0.82, 0.82), foamS); // swash foam sits on top of the wet sand
  } // material section (off=tmat)

  // snow relief that reads in the light whatever the material path: wind drifts ~14 m across and ~45 m along the
  // wind, and sastrugi ~3 m across, evaluated per pixel here (the baked material keeps only what its texel holds,
  // so from a few hundred metres on a snowfield was a flat white sheet). Front-lit, it is mostly the view-dependent
  // snow light below that shows them; these give it a surface to work on. (Only on snow: 1-2 noises a snow pixel.)
  if (gBakeL < 0 && iceSnow > 0.05 && !isOff(OFF_TDETAIL)) {
    let sk = clamp(iceSnow * 1.7, 0.0, 1.0);
    let wd = vec2f(0.83, 0.55); let wq = vec2f(-wd.y, wd.x);
    let pr = vec2f(dot(p.xz, wq), dot(p.xz, wd));
    // the pack's own albedo: older firn (~0.7) and fresher snow (~0.8) in patches, wind-packed crests, grit streaks
    var tone = 1.0 - 0.08 * sstep(-0.3, 0.5, nM + 0.5 * nL);
    // (large wind drifts and lips ~40 x 120 m, which still read from a few kilometres, and ~9 x 30 m ones)
    let wR0 = bl(40.0, fp);
    if (wR0 > 0.0) {
      let r0 = cvnd(pr * vec2f(1.0 / 40.0, 1.0 / 120.0) + vec2f(3.1, 0.4 * nM), 454u);
      let gR = (wq * (r0.y / 40.0) + wd * (r0.z / 120.0)) * 4.5;
      dg += vec3f(gR.x, 0.0, gR.y) * (sk * wR0);
      tone -= 0.09 * sstep(-0.4, 0.6, r0.x) * wR0; // wind-packed crests: denser, a little greyer
    }
    // on steep snow, runnels of grit and old meltwater darken streaks down the fall line
    let wSt = bl(6.0, fp) * sstep(0.15, 0.4, slope);
    if (wSt > 0.0) { tone -= 0.14 * sstep(-0.1, 0.7, cvn(vec2f(u * (1.0 / 6.0), h * (1.0 / 70.0)), 457u)) * wSt; }
    let wR1 = bl(9.0, fp);
    if (wR1 > 0.0) {
      let r1 = cvnd(pr * vec2f(1.0 / 9.0, 1.0 / 30.0) + vec2f(0.0, 0.31 * nM), 455u);
      let gR = (wq * (r1.y / 9.0) + wd * (r1.z / 30.0)) * 1.1;
      dg += vec3f(gR.x, 0.0, gR.y) * (sk * wR1);
    }
    let wR2 = bl(3.2, fp);
    if (wR2 > 0.0) { // sastrugi: sharp crests (ridged), elongated along the wind
      let r2 = cvnd(pr * vec2f(1.0 / 3.2, 1.0 / 11.0) + 7.3, 456u);
      let gS = (wq * (r2.y / 3.2) + wd * (r2.z / 11.0)) * (-sign(r2.x) * 0.22);
      dg += vec3f(gS.x, 0.0, gS.y) * (sk * wR2);
    }
    alb *= mix(1.0, tone, sk);
  }
  // detail normal: remove the part of the detail gradient along the normal, tilt against it
  var n = normalize(gn - (dg - gn * dot(dg, gn)));
  n = normalize(mix(n, vec3f(0.0, 1.0, 0.0), flatN));
  if (gWallN.w > 0.0) { n = normalize(mix(n, gWallN.xyz, gWallN.w)); }
  if (dot(n, V) < 0.02) { n = normalize(n + V * (0.02 - dot(n, V))); }

  // the realm rows of the light, read here and not before the material: held through it they were 28 more live
  // registers in the largest stretch of the shader (same values)
  if (KN_LROW) { lightRows(rw, camP, dist, &S0v, &S1v, &S2v, &S3v, &S5v, &S6v, &S7v); }

  // ---- light ----
  // key light: the sun or the moon (common.wgsl keyLight; they set and rise across a Drift)
  var KLv: KL; KLv.dir = FR.sun.xyz; KLv.col = FR.mc[9].xyz;
  if (!camP) { KLv = keyLight(S0v, S1v, bfx(rw, S8), FR.sun.w); gCost += 2.0; }
  let L = KLv.dir;
  let horizon = select(0.0, 1.0, max(KLv.col.r, max(KLv.col.g, KLv.col.b)) > 1e-4);
  let sunC = KLv.col;
  let jit = ign(fragXY);
  var sh = 0.0;
  let ndl = dot(n, L);
  // baked shadow: each level marched its own heights toward the sun at bake time; near casters come from the fine
  // level, ridges and mountains from the coarser two (2 extra fetches, no per-pixel march)
  // the coarse levels are looked up one of their texels towards the sun: a coarse texel straddling a ridge would
  // otherwise print the shadowed side's value onto the lit face as a saw-tooth edge along the crest
  let Lh = L.xz / max(length(L.xz), 1e-3);
  let nL1 = min(l0 + 2u, nLevels() - 1u); let nL2 = min(l0 + 4u, nLevels() - 1u);
  let sd1 = shadeL(2u, l0, e, p.xz + Lh * FR.lv[nL1].z);
  var vis = sd0.y * mix(1.0, sd1.y, 0.7);
  if (isOff(OFF_TAO)) { vis = 1.0; }
  if (horizon > 0.0 && dot(gn, L) > -0.1) {
    sh = min(sd0.x, sd1.x);
    // the mountain-scale level only where the near two leave light (a min: a shadowed pixel stays shadowed)
    if (sh > 0.0) { sh = min(sh, shadeL(4u, l0, e, p.xz + Lh * FR.lv[nL2].z).x); }
    if (isOff(OFF_TSHADOW)) { sh = 1.0; }
    sh *= cloudShadow(p, L, rw); // cloud shadows (common.wgsl, same coverage field as the cloud pass)
  }
  // the firs' own shadows (the trees are drawn by flora.wgsl; the ground works out where each one stands)
  let wFir = trg(M7v.z, 8u);
  if (sh > 0.01 && wFir > 0.5 && dist < 420.0 && gFir > 0.0) { sh *= mix(firShade(p.xz, L, cd.yz, gFir, h), 1.0, sstep(260.0, 420.0, dist)); }
  // occlusion from the baked ring concavity at three scales and the baked sky visibility
  let occ = max(ca, 0.0) * 0.9 + max(cb, 0.0) * 1.6 + max(cc, 0.0) * 2.2;
  var ao = select(clamp(1.0 - occ, 0.3, 1.0) * clamp(1.0 - max(conc, 0.0) * 0.5, 0.55, 1.0) * mix(0.5, 1.0, vis), 1.0, isOff(OFF_TAO));

  // a cliff in the open still sees about half the sky: the ring concavity is measured across the wall's own drop, so
  // at its foot the three factors multiplied to a tenth and shaded walls went black
  ao = max(ao, 0.5 * sstep(0.35, 0.7, slope) * mix(0.6, 1.0, vis));

  // Slot Canyons: on a wall every baked per-texel term (shadow, sky visibility, concavity) is one value down a whole
  // texel column, so it prints vertical stripes; the wall's light follows its depth in the slot instead: the sky
  // slit closes with depth, the sun reaches only the top of the wall that faces it
  if (gWallL > 0.0) {
    let aoW = mix(1.0, 0.3, sstep(0.0, 36.0, gWallD));
    let sunF = select(1.0, sstep(-0.05, 0.25, dot(gWallN.xz, Lh)), gWallN.w > 0.5 * gWallL);
    let litD = 9.0 * L.y / max(length(L.xz), 0.05) + 2.0;
    let shW = sstep(litD + 3.0, litD - 2.0, gWallD) * sunF * select(0.0, 1.0, horizon > 0.0) * cloudShadow(p, L, rw);
    ao = mix(ao, aoW, gWallL);
    sh = mix(sh, shW, gWallL);
  }
  let zen = S2v.rgb * S3v.w;
  let hor = S3v.rgb * S3v.w;
  let skyUp = mix(hor, zen, 0.55) * S6v.x + S7v.rgb * S7v.w;
  let ground = (hor * 0.25 + alb * sunC * max(L.y, 0.0) * 0.6) * S6v.w;
  // the sky is brighter on the sun's side, so relief still reads in the shade: a facet turned toward it is lighter,
  // one turned away darker, than the face it sits on (without this a shaded cliff was one flat tone)
  let skySide = vec3f(Lh.x * 0.8, 0.6, Lh.y * 0.8);
  let relief = clamp(1.0 + 1.1 * dot(n - gn, skySide) + 0.15 * dot(gn, skySide), 0.45, 1.7);
  let amb = mix(ground, skyUp, 0.5 + 0.5 * n.y) * ao * relief;
  // energy conserving: what the surface reflects specularly (Schlick at the view angle) does not also diffuse
  let fr = f0 + (1.0 - f0) * pow(1.0 - max(dot(n, V), 0.0), 5.0);
  let kd = 1.0 - fr * (1.0 - 0.6 * rough);
  var col = alb * kd * (sunC * max(ndl, 0.0) * sh + amb);
  // snow: light walks through the grains before it leaves and loses red on the way (ice absorbs it), so the
  // terminator on a drift or a ridge softens into a blue-white band instead of Lambert's hard edge. (Wrapped
  // diffuse minus Lambert: zero where the sun is square on, none in a cast shadow.)
  let snowK = clamp(iceSnow * 1.7, 0.0, 1.0);
  if (snowK > 0.01) {
    let wrapS = clamp((ndl + 0.35) * (1.0 / 1.35), 0.0, 1.0);
    col += alb * sunC * sh * max(wrapS * wrapS - max(ndl, 0.0), 0.0) * vec3f(0.42, 0.7, 1.0) * (0.6 * snowK);
    // Snow is not Lambertian. Its sunlit radiance follows Kokhanovsky's semi-infinite snow reflectance
    // (Kokhanovsky and Zege 2004, Kokhanovsky and Breon 2012): R0 = (A + B (m0 + m) + C m0 m + P(theta)) / (4 (m0 + m)),
    // A 1.247, B 1.186, C 5.157, P(theta) = 11.1 exp(-0.087 theta) + 1.1 exp(-0.014 theta), theta the scattering angle
    // in degrees: about 1 (Lambert) in most geometries, a broad forward lobe looking toward a low sun across a slope
    // (the sheen on snow against the light), a little dimmer than Lambert seen at a grazing angle with the sun behind.
    // Clamped at 2 so a grazing forward view cannot blow out. The sub-pixel roughness (grains, sastrugi) casts tiny
    // shadows that show only when the view is away from the sun's direction and the light is grazing; the sky and the
    // light that came through the grains fill them (blue). Exposure-safe: front-lit (R0 ~ 1.05-1.1 at m0 = m = 1, the
    // brightest a field gets) the sun term rises by at most ~10 % against Lambert, and only where it faces the sun
    // square on, which is under the tone curve's shoulder for Alpine (DESIGN 5: snow at 0.6-0.8, 0.3 EV down).
    let m0 = max(ndl, 0.0);
    let mv = max(dot(n, V), 0.02);
    let vl = dot(V, L); // 1: the sun right behind the camera, -1: looking into it
    let th = degrees(acos(clamp(-vl, -1.0, 1.0)));
    let pth = 11.1 * exp(-0.087 * th) + 1.1 * exp(-0.014 * th);
    let r0k = min((1.247 + 1.186 * (m0 + mv) + 5.157 * m0 * mv + pth) / (4.0 * (m0 + mv) + 1e-3), 2.0);
    // (normalised to its value with the sun and the view straight down the normal, 1.108: a front-lit field keeps
    // the brightness the look was tuned at, the anisotropy only shapes it)
    let ani = r0k * (1.0 / 1.108);
    // visible micro-shadow: grows with the light's grazing angle and with the angle between the view and the sun
    let msh = 0.45 * pow(1.0 - m0, 1.5) * clamp(0.3 + 0.7 * (1.0 - vl), 0.0, 1.0);
    let sunS = alb * sunC * m0 * sh * kd;
    col += snowK * (sunS * (ani * (1.0 - msh) - 1.0) + sunS * msh * vec3f(0.3, 0.5, 0.85) * 0.45);
  }
  // Slot Canyons: the sunlit upper walls fill the slot with warm bounced light (the glow of Antelope Canyon)
  // strongest on the wall that faces the sunlit one (its normal points away from the sun)
  if (gBounce.r > 0.0) {
    // (the floor between takes the glow of both walls)
    let face = mix(1.3, mix(0.6, 1.7, sstep(0.1, -0.6, dot(n.xz, Lh))), sstep(0.3, 0.6, 1.0 - n.y));
    col += alb * gBounce * face * (sunC * max(L.y, 0.0) + skyUp * 0.15) * mix(0.6, 1.0, ao);
  }
  // Lumen: the ringed giant and the moons light the dunes from the sky; velvet sheen at grazing angles
  if (sheen > 0.0) {
    let Gd = vec3f(0.553, 0.438, -0.708);
    let gcol = vec3f(0.5, 0.36, 0.42) * S5v.z;
    let wrapG = clamp((dot(n, Gd) + 0.3) / 1.3, 0.0, 1.0);
    col += alb * kd * gcol * wrapG * 1.2 * ao; // (no painted rim light: photoreal pass)
  }
  // Aurora Ice under the low moon and the aurora: snow glitters (per-crystal glints that twinkle as the view moves,
  // lit by the key light and by the sky), thin ice glows cyan from light scattered through it, and snow and ice
  // brighten looking towards the light (forward scattering)
  if (iceSnow + iceThin > 0.01) {
    let fwd = pow(max(dot(-V, L), 0.0), 6.0) * horizon;
    col += alb * sunC * fwd * (0.15 * iceSnow + 0.4 * iceThin) * mix(0.5, 1.0, sh);
    let wrap = clamp((dot(n, L) + 0.6) / 1.6, 0.0, 1.0);
    col += vec3f(0.1, 0.55, 0.7) * iceThin * (sunC * wrap * 0.25 + skyUp * 0.3) * ao; // light through thin ice
    if (iceSnow > 0.01 && fp < 0.25) {
      let gc = floor(p.xz * 6.0);
      let gh = chf(i32(gc.x), i32(gc.y), 296u);
      let gpos = length(p.xz * 6.0 - gc - 0.5);
      let vb = floor(dot(V, vec3f(37.0, 23.0, 29.0)) * 2.0); // view bucket: glints switch as the camera moves
      let tw = chf(i32(gc.x) + i32(vb), i32(gc.y), 297u);
      let gl1 = select(0.0, 1.0, gh < 0.06) * sstep(0.22, 0.05, gpos) * bl(0.17, fp) * step(0.82, tw);
      let gn2 = normalize(n + 0.5 * vec3f(chf(i32(gc.x), i32(gc.y), 298u) - 0.5, 0.0, chf(i32(gc.x), i32(gc.y), 299u) - 0.5));
      let spk = pow(max(dot(reflect(-V, gn2), L), 0.0), 24.0) * sh * horizon;
      col += (sunC * spk * 6.0 + skyUp * 0.3) * gl1 * iceSnow; // crystal facets mirroring the key light
    }
  }
  // specular: sun + sky reflection for smooth surfaces
  let sp = ggx(n, V, L, rough, f0) * max(ndl, 0.0) * sh;
  col += sunC * sp;
  let R = reflect(-V, n);
  col += mix(hor, zen, clamp(R.y, 0.0, 1.0)) * fr * (1.0 - rough) * ao;
  col += emis;

  var o: FOut;
  o.c = vec4f(col, 1.0);
  if (VW.cam.w == 2.0) { o.c = vec4f(alb, 1.0); }
  if (VW.cam.w == 3.0) { o.c = vec4f(vec3f(sh * ao), 1.0); }
  if (VW.cam.w == 4.0) { o.c = vec4f(n * 0.5 + 0.5, 1.0); }
  if (VW.cam.w == 9.0) { o.c = vec4f(mA.xyw, 1.0); }  // masks A: sink distance, pillar wall, veins
  if (VW.cam.w == 10.0) { o.c = vec4f(mB.xyz, 1.0); } // masks B: crevasse, crystal, cone/berg
  // dbg=20: clip level sampled here (0 white, 1 red, 2 orange, 3 yellow, 4 green, 5 cyan, 6 blue, 7 violet, 8 grey),
  // darkened inside the cross-fade; dbg=21: the mesh ring drawing this pixel, same colours; dbg=22: age of the
  // sampled level's bake (green just baked -> red 10 s+; a level re-baked every frame stays bright green)
  if (VW.cam.w == 20.0) { o.c = vec4f(lvlColor(l0) * (1.0 - 0.5 * e), 1.0); }
  if (VW.cam.w == 21.0) { o.c = vec4f(lvlColor(l0), 1.0); } // (deferred: the drawn level is not known here)
  // dbg=23: material path (green baked, red live, blue: the baked second surface of a silhouette pixel)
  if (VW.cam.w == 23.0) { o.c = vec4f(select(select(vec3f(0.1, 0.8, 0.2), vec3f(0.9, 0.15, 0.1), gPath == 1u), vec3f(0.15, 0.3, 1.0), gForceBake), 1.0); }
  // dbg=24: estimated cost heat (blue 10 .. green 30 .. red 60+ noise units; both shadings of a silhouette pixel)
  if (VW.cam.w == 24.0) { let k = clamp((gCost - 10.0) / 50.0, 0.0, 1.0); o.c = vec4f(sstep(0.4, 0.8, k), sstep(0.0, 0.4, k) * sstep(1.0, 0.7, k), sstep(0.4, 0.0, k), 1.0); }
  if (VW.cam.w == 22.0) { let ag = clamp((FR.time.x - FR.lv[l0].w) / 10.0, 0.0, 1.0); o.c = vec4f(ag, 1.0 - ag, 0.0, 1.0); }
  o.d = vec4f(dist, 0.0, 0.0, 1.0);
  return o;
}

// MAT_BAKE_BEGIN: the material bake (clipmap.js bakeLevel); its module has matFetch stubbed (it writes those textures)
@group(3) @binding(0) var<uniform> MBK: vec4f; // the level's texel-0 centre x, z, its texel (m), the level
struct MatOut { @location(0) a: vec4f, @location(1) b: vec4f, @location(2) c: vec4f, @location(3) d: vec4f }
@vertex fn vsMat(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  let uv = vec2f(f32((i << 1u) & 2u), f32(i & 2u));
  return vec4f(uv * 2.0 - 1.0, 0.0, 1.0);
}
@fragment fn fsMatBake(@builtin(position) fpos: vec4f) -> MatOut {
  let l = u32(MBK.w); let t = MBK.z;
  let xz = MBK.xy - 0.5 * t + (floor(fpos.xy) + 0.5) * (t * 512.0 / MATN);
  gBakeL = i32(l);
  _ = terrainShade(vec3f(xz.x, clipH(l, xz), xz.y), fpos.xy, 0.0);
  var o: MatOut;
  o.a = gMat.a; o.b = gMat.b; o.c = gMat.c; o.d = gMat.d;
  return o;
}
// MAT_BAKE_END
