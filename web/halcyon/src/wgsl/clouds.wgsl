// clouds.wgsl: half-resolution ray-marched volumetric clouds (main layer + the Stone Forest cloud sea), one
// fullscreen pass with three targets: front clouds (rgb in-scatter incl. aerial perspective, a = opacity), clouds
// seen in the water mirror (same encoding, water pixels only), and the scene distance the pixel was marched to
// (for the depth-aware upsample in composite.wgsl). Needs clip.wgsl (terrain occlusion of sun light) and sky.wgsl.

@group(2) @binding(0) var<uniform> CU: CloudU;
@group(2) @binding(1) var baseT: texture_3d<f32>;
@group(2) @binding(2) var detT: texture_3d<f32>;
@group(2) @binding(3) var wxT: texture_2d<f32>;
@group(2) @binding(4) var wyT: texture_2d<f32>;
@group(2) @binding(5) var cDistT: texture_2d<f32>;
@group(2) @binding(6) var repS: sampler;
@group(2) @binding(7) var clS: sampler;
// march cost instrumentation (URL steps=1; dbg=17 shows it as a heat map): per-ray counters, summed with atomics
// [0] rays [1] main iterations [2] dense (lit) samples [3] light steps [4] veil samples [5] precip samples
// [6] mirror-march iterations [7] total, [8..71] histogram of the total per ray in bins of 16
// [72..79] count and total per ray class: sky, ground/water, near-horizon sky (d.y < 0.08), with a mirror march
// [80] empty-space map fetches
@group(2) @binding(8) var<storage, read_write> CST: array<atomic<u32>, 84>;
// empty-space maps (cloudskip.wgsl): fine 1/8 of the window per texel (mip 0), coarse 4x4 fine texels (mip 2)
@group(2) @binding(9) var skF: texture_2d<f32>;
// the squall field (common.wgsl wxCell) per window texel, x (cloudwx.wgsl): wxCellT
@group(2) @binding(10) var wzT: texture_2d<f32>;
@group(2) @binding(11) var skO: texture_2d<f32>; // finest: 128 m columns (cloudskip.wgsl csOcc)
var<private> gSp: f32; // the cumulonimbus share of the sample being shaded (marchSeg -> shade)
var<private> gCs: f32; // the share of densMain's density that is the storm tower's core (densMain -> marchSeg)
var<private> gSt: f32; // the squall field's storm share at the sample (marchSeg, csColumn -> densMain: its light steps reuse it)
var<private> gLM: bool; // densMain is called by the light march (lightOD): no carved flanks there
// the layer's type and erosion (wy) at the sample being lit: its light steps (within 2 km, where they change only
// across a realm border or round a squall) reuse it instead of fetching their own, a sixth of the light march's work
var<private> gWy: vec4f;
var<private> cIt: u32; var<private> cD: u32; var<private> cL: u32; var<private> cV: u32; var<private> cP: u32; var<private> cR: u32; var<private> cS: u32; var<private> cSea: u32; var<private> cNP: u32; var<private> cPE: u32;

const BASE_TILE: f32 = 3600.0;  // m per base-noise tile (128 texels, 4 mips)
const DET_TILE: f32 = 640.0;    // m per detail tile (64 texels)
const SEA_TILE: f32 = 640.0;
const SEA_DET: f32 = 130.0;
const EXT: f32 = 0.04;         // extinction per metre at density 1 (main layer)
const SEA_EXT: f32 = 0.05;      // cloud sea: ~80 m visibility inside at density 0.8

fn sat(x: f32) -> f32 { return clamp(x, 0.0, 1.0); }
fn remap(x: f32, a: f32, b: f32, c: f32, d: f32) -> f32 { return c + (x - a) / (b - a) * (d - c); }

// weather: wx = (coverage, base, top, density), wy = (type, erosion, sea amount, sea top)
fn wuv(xz: vec2f) -> vec2f { return (xz - CU.win.xy) / (CU.win.z * CU.win.w); }
// the textures are toroidal (common.wgsl wxTex): shift the window uv by the origin's texel in the torus (CU.dbg.zw,
// set by fx/clouds.js) and wrap
fn wtuv(uv: vec2f) -> vec2f { return uv + CU.dbg.zw; }
// (clamped half a texel inside the window: beyond it the edge texel, as the clamp-to-edge sampler gave before the
// window was toroidal, not the far side wrapped round)
fn wclamp(uv: vec2f) -> vec2f { return clamp(uv, vec2f(0.5 / CU.win.w), vec2f(1.0 - 0.5 / CU.win.w)); }
fn wxAt(xz: vec2f) -> vec4f {
  let uv = wuv(xz);
  var w = textureSampleLevel(wxT, repS, wtuv(wclamp(uv)), 0.0);
  let e = max(abs(uv.x - 0.5), abs(uv.y - 0.5));
  w.x *= sstep(0.5, 0.44, e);
  return w;
}
fn wyAt(xz: vec2f) -> vec4f { return textureSampleLevel(wyT, repS, wtuv(wclamp(wuv(xz))), 0.0); }
// the squall field wxCell(xz) from the window (one bilinear fetch for three value noises, 12 hashes; its 128 m texels
// are fine for a field of 5-16 km features and the pinned cell's 2.2 km wobble). The storm tower's outline (main and
// light march), the storm share of each march sample, the storm-shadow test of the lighting and every rain sample read
// it: with a squall in view these evaluations were most of the march's work. Beyond the window (+-32 km) no squall
// (0): cloud there has no coverage (wxAt), rain is marched within 16 km, and a storm-shadow test whose sun ray leaves
// the window finds none. (No branch to the analytic field: SwiftShader would time both sides.)
fn wxCellT(xz: vec2f) -> f32 {
  let uv = wuv(xz);
  let n = textureSampleLevel(wzT, repS, wtuv(wclamp(uv)), 0.0).x;
  return select(n, 0.0, any(abs(uv - 0.5) > vec2f(0.5)));
}

fn windOfs() -> vec2f { return CLOUD_WIND * FR.time.x; }

// ---- main layer density ----
fn densMain(p: vec3f, w: vec4f, y: vec4f, lod: f32, det: f32) -> f32 {
  let cov = w.x;
  if (cov < 0.004 || p.y <= w.y || p.y >= w.z) { return 0.0; }
  // the cells' own layer: a squall thickens the layer to 3-5.6 km round it (cloudwx.wgsl) and raises the coverage;
  // the cumulus profile, read as a fraction of that thick layer, made every storm-raised cell a solid prism from base
  // to top with the 2D coverage outline. Near a squall the cells keep a cumulus depth in metres (domes rounded by the
  // profile); the tower is its own term below. (gSt: the storm share where the march sample is, 0 with no squall
  // within 16 km; Mirror Salt's own 3.1 km layer is not a storm and keeps its towers.)
  let thick = w.z - w.y;
  let hl = mix(thick, min(thick, 1500.0), sstep(0.02, 0.2, gSt) * sstep(1550.0, 1700.0, thick));
  let hf = sat((p.y - w.y) / hl);
  let ty = y.x;
  // height profile. Cumulus (ty 1): crisp flat base, tops rise with coverage so each cloud is a dome or a tower.
  // Veil / stratus (ty 0): a thin lens in the middle of the layer.
  let topF = mix(0.75, mix(0.5, 1.0, cov), ty);
  let pc = sstep(0.0, 0.045, hf) * sstep(topF, topF * 0.55, hf);
  let vh = 0.5 * sqrt(cov);
  let pv = sstep(0.5 - vh, 0.5, hf) * sstep(0.5 + vh, 0.5, hf);
  let prof = mix(pv, pc, sstep(0.2, 0.6, ty));
  if (prof <= 0.001 && thick < 3300.0) { return 0.0; }
  let wo = windOfs();
  // veils are sheared flat along the wind; cumulus slightly tall
  let q = vec3f(p.x - wo.x, p.y * mix(2.6, 0.85, ty), (p.z - wo.y) * mix(0.55, 1.0, ty));
  let n = textureSampleLevel(baseT, repS, q * (1.0 / BASE_TILE), lod);
  let low = n.g * 0.625 + n.b * 0.25 + n.a * 0.125;
  // cumulus take the height profile before the coverage threshold (domes), veils after it (thin lenses)
  let pk = sstep(0.1, 0.5, ty);
  var base = sat(remap(n.r, low - 1.0, 1.0, 0.0, 1.0)) * mix(1.0, prof, pk);
  // cumulus narrow with height (domes and towers, not prisms): coverage shrinks toward the local top
  // a tower's flanks are not the weather map's outline extruded upward (on its 128 m texels, a tall cumulus was a
  // prism with straight vertical sides): the coverage is read once more at a point pushed ~250 m about by the base
  // noise's low octaves, which change with height, and the lower of the two holds, so lobes are carved into the
  // flanks and they bulge in and out up the tower; the cells round a storm too (they rose as flat-faced slabs).
  // (Main march samples of cumulus only, not the light march or the storm tower: one 2D fetch. The light march's first
  // step read it too, a dependent fetch in every light march: its shadow is from the plain outline, 300 m-scale lobes
  // that a 32 m light step cannot place anyway.)
  // and their sides billow: toward the cell's edge (coverage under ~0.7) the coverage is eaten by the base noise's
  // low octaves, which change with height, so a tower's flanks bulge in and out and thin into see-through wisps
  // instead of extruding the weather map's 2D outline into a vertical wall (the 128 m texels drew straight sides).
  // (Rises with the coverage: the column occupancy, cloudskip.wgsl, evaluated at a raised coverage stays a superset.)
  let shrink = 1.0 - 0.8 * ty * pow(hf, 1.5);
  var ce = min(cov, 0.78) * shrink * mix(1.0, sat((low - 0.42) * 2.6 + cov * 1.2), sstep(0.7, 0.2, cov) * pk);
  var c = sat(remap(base, 1.0 - ce, 1.0, 0.0, 1.0)) * ce * mix(prof, 1.0, pk);
  // the carve: the density rises with the coverage (ce and c both do), so where the uncarved cloud is empty the
  // carved one is too and the second fetch is skipped (exact): it is paid only inside cloud, not on every march step
  // through the clear air between cells (it was a dependent fetch on all of them: +21 % of a main step, ACO)
  let spE = sstep(3300.0, 3900.0, thick); // (the storm tower's own outline is the squall field, below)
  if (c > 0.0 && det > 0.0 && pk > 0.0 && spE < 1.0 && !gLM) {
    let wpo = p.xz + (vec2f(n.g, n.a) - 0.5) * 560.0;
    let covE = mix(cov, min(cov, wxAt(wpo).x), pk * (1.0 - spE));
    ce = min(covE, 0.78) * shrink * mix(1.0, sat((low - 0.42) * 2.6 + covE * 1.2), sstep(0.7, 0.2, covE) * pk);
    c = sat(remap(base, 1.0 - ce, 1.0, 0.0, 1.0)) * ce * mix(prof, 1.0, pk);
  }
  // luminous veils (emission > 0) are ribbed like noctilucent cloud: long parallel billows, slowly drifting
  let em = rowv(C4).w;
  if (em > 0.0 && c > 0.0) {
    let rb = sin(dot(q.xz, vec2f(0.017, 0.011)) + n.g * 6.0 + FR.time.x * 0.05);
    c *= mix(1.0, 0.45 + 0.55 * sstep(-0.7, 0.9, rb), sat(em * 4.0));
  }
  // a squall's cumulonimbus (cloudwx.wgsl: only a squall makes the layer this thick): one solid tower with billowed
  // flanks, widening into a flat anvil at the top, instead of a 5 km stack of popcorn
  let sp = sstep(3300.0, 5400.0, w.z - w.y);
  gCs = 0.0;
  if (sp > 0.0) {
    // heights in the whole storm (5.4 km), not in the local layer: the anvil is flat, not bent down into a lens
    let hs = (p.y - w.y) * (1.0 / 5400.0);
    let anvil = sstep(0.8, 0.9, hs);
    // the tower's outline is the squall field itself (common.wgsl wxCell, high in the cell's heart), read at a point
    // pushed about by 3D noise: big lobes (~1-2 km, the base noise) and turrets (~150-700 m, billows of the detail
    // noise) that change with height, so the flanks bulge in and out like cauliflower; the erosion below carves the
    // finer curls into the soft edge this leaves
    let bn = textureSampleLevel(detT, repS, q * vec3f(0.45, 1.1, 0.45) * (1.0 / DET_TILE), 0.0).rgb; // finer in height: no columns
    let wp = p.xz + (vec2f(n.g, n.b) - 0.5) * 1600.0 + (vec2f(bn.r, bn.g) - 0.5) * 900.0;
    let cn = wxCellT(wp);
    // narrow in the middle, wide in the anvil, a little wider at the base
    let need = mix(0.8, 0.64, anvil) + 0.03 * sstep(0.3, 0.7, hs) - 0.05 * sstep(0.12, 0.0, hs);
    // a nearly level base (as photographed under squall lines), ragged by ~150 m with a soft lower edge (no
    // ruler-straight line); the rain under it hides where it ends
    let bz = 0.016 + 0.028 * sat(0.5 + (low - 0.5) * 0.8 + (bn.b - 0.5) * 1.3);
    // (the tower's shell thins over a wider band of the field than before, sstep(need - 0.1, need + 0.16): its
    // edge is a soft, see-through fringe, not the speckle a hard edge dithers into on long steps)
    let core = sstep(need - 0.1, need + 0.16, cn) * sstep(bz - 0.016, bz + 0.024, hs) * sstep(1.0, 0.96, hs) * mix(1.0, 0.75, anvil) * sp;
    let ct = core * min(cov + 0.2, 1.0);
    gCs = sat(ct / max(c, 1e-4)); // (1 where the tower is all of it)
    c = max(c, ct);
  }
  if (c > 0.0 && det > 0.0) {
    let tm = FR.time.x;
    // a storm's edges are carved at 2.5x the scale: the fine erosion is undersampled by the long steps through a
    // 5 km tower and dithered into pixel speckle
    let dq = (q + vec3f(tm * 1.5, -tm * 0.9, tm * 0.6)) * (mix(1.0, 0.4, sp) / DET_TILE);
    let dn = textureSampleLevel(detT, repS, dq, 0.0).rgb;
    var hfb = dn.r * 0.625 + dn.g * 0.25 + dn.b * 0.125;
    if (det > 1.5) { // close up: a finer octave so near cloud edges keep their curls
      let d2 = textureSampleLevel(detT, repS, dq * 4.1 + 0.37, 0.0).rgb;
      hfb = mix(hfb, d2.r * 0.6 + d2.g * 0.4, 0.35 * sat(det - 1.5));
    }
    let md = mix(hfb, 1.0 - hfb, sat(hf * 4.0));
    // (veils erode relative to their own thin density, cumulus absolutely)
    let cm = mix(ce * mix(prof, 1.0, pk), 1.0, pk);
    c = sat(remap(c, md * max(y.y, 0.6 * sp) * 0.95 * min(det, 1.0) * cm, cm, 0.0, cm));
  }
  // cumulus are dense right behind the edge, veils stay soft; but a cumulus's outer shell is not a wall: liquid water
  // falls off over its last tens of metres (entrainment of dry air at the edge), so the edge thins out gradually and
  // light comes through it (backlit: a bright rim; front-lit: a soft, see-through fringe), instead of the cloud
  // starting opaque at a cut-out outline. The core keeps its density: only the shell (ck < 0.7) is thinned, ~cubic
  // at the outline.
  let ck = c * mix(1.3, 5.0, ty * ty);
  // (not the storm tower: its eroded core in partial density dithered into dark speckle on the long steps)
  c = sat(ck) * mix(1.0, sstep(0.0, 0.7, ck), sstep(0.5, 0.9, ty) * (1.0 - sp));
  // a storm cell is denser than fair-weather cumulus (water and ice loads of several g/m3): opaque whatever the
  // realm's own cloud density (the Painted dry storm read translucent at its 0.35). (Not 2.2x: at that density the
  // jittered first light step alone swung the light by e^3 from pixel to pixel, a speckled column.)
  return c * mix(w.w, max(w.w, 1.0) * 1.3, sp);
}

// ---- cloud sea (low flat layer) density ----
fn pillarNear(xz: vec2f, top: f32) -> f32 {
  // the coarse clip level, bilinearly filtered, gives a soft halo around the pillars
  let l = clipLevel(xz, 4u, 8.0);
  return sstep(top - 10.0, top + 120.0, clipH(l, xz));
}
fn densSea(p: vec3f, y: vec4f, lod: f32, det: f32) -> f32 {
  let amt = y.z;
  if (amt < 0.003) { return 0.0; }
  let base = CU.slab.z; let top = y.w;
  if (p.y < base || p.y > top + 40.0) { return 0.0; }
  let tm = FR.time.x;
  let wo = windOfs() * 0.6;
  let q = vec3f(p.x - wo.x, p.y * 2.0 - tm * 0.5, p.z - wo.y);
  let n = textureSampleLevel(baseT, repS, q * (1.0 / SEA_TILE), lod);
  let prox = pillarNear(p.xz, top);
  let th = top - base;
  // the upper surface heaves and climbs the pillar walls
  let surf = top + (n.r - 0.55) * 22.0 + (n.g - 0.5) * 14.0 + prox * 30.0;
  let hb = (p.y - base) / th;
  var c = sstep(0.0, 0.55, hb) * sstep(surf, surf - th * 0.55, p.y);
  c *= 0.65 + 0.35 * n.b;
  if (c > 0.0 && det > 0.0) {
    let dq = (vec3f(p.x - wo.x * 1.4, p.y - tm * 0.8, p.z - wo.y * 1.4)) * (1.0 / SEA_DET);
    let dn = textureSampleLevel(detT, repS, dq, 0.0).rgb;
    let hfb = dn.r * 0.625 + dn.g * 0.25 + dn.b * 0.125;
    let er = sstep(surf - th * 0.7, surf, p.y);
    c = sat(remap(c, hfb * (0.25 + 0.6 * er) * det, 1.0, 0.0, 1.0));
  }
  return c * amt;
}

fn terrOcc(q: vec3f) -> f32 {
  if (q.y > 1800.0) { return 0.0; }
  let l = clipLevel(q.xz, 2u, 8.0);
  return select(0.0, 1.0, clipH(l, q.xz) > q.y);
}

// optical depth toward the sun (density only, coarse), plus hard terrain occlusion
fn lightOD(p: vec3f, L: vec3f, sea: bool, n: i32, jit: f32) -> f32 {
  var od = 0.0;
  var t = 0.0;
  var stp = select(32.0, 3.5, sea);
  gLM = true;
  for (var i = 0; i < n; i++) {
    let s = stp * (0.92 + 0.16 * jit);
    t += s; cL++;
    let q = p + L * (t - s * 0.5);
    var d = 0.0;
    if (sea) { d = densSea(q, wyAt(q.xz), 1.0, select(0.0, 1.0, i < 2)) * SEA_EXT; }
    else { d = densMain(q, wxAt(q.xz), gWy, f32(i) * 0.5 + 0.5, select(0.0, 0.6, i < 1)) * EXT; }
    od += d * s;
    od += terrOcc(q) * 40.0;
    stp *= 2.0;
  }
  gLM = false;
  if (sea) {
    // long reach for pillar shadows across the sea
    for (var k = 0; k < 3; k++) {
      t += 140.0 + f32(k) * 260.0;
      od += terrOcc(p + L * t) * 40.0;
    }
  }
  return od;
}

// march state; the sample budget (dense samples nd, iterations it) is shared by the sea and the main layer, so a ray
// through both costs no more than one through either (the worst case was 2x before: the p99 spikes)
struct MS { scat: vec3f, T: f32, tw: f32, ww: f32, sw: f32, nd: i32, it: i32, cap: i32 } // sw: storm share (opacity-weighted)
// cost ablation: off=clouds, off=water (the mirror march), off=veil (common.wgsl OFF_*)
// stop once the clouds in front are this opaque (what is left behind would add < 3%)
const T_MIN: f32 = 0.03;

fn phaseC(mu: f32, c: f32) -> f32 {
  return hg(mu, 0.62 * c) * 0.62 + hg(mu, 0.9 * c) * 0.06 + hg(mu, -0.25 * c) * 0.32;
}

// Light for the clouds of one pixel: the realm blended where the ray first meets cloud, so a neighbouring realm's
// clouds are lit by its own sun and sky (the next realm on the horizon shows its own light).
struct CL { L: vec3f, sc: vec3f, zen: vec3f, hor: vec3f, sw: vec3f, night: vec3f, tint: vec3f, emis: vec3f, gnd: vec3f, amb: f32, aur: f32 }
var<private> gCL: CL;
var<private> gCLok: bool;
fn cloudLight(xz: vec2f) -> CL {
  let rw = realmWeights(xz);
  let s0 = bf(rw, S0); let s1 = bf(rw, S1); let s3 = bf(rw, S3);
  var o: CL;
  let kl = keyLight(s0, s1, bf(rw, S8), FR.sun.w);
  o.L = kl.dir;
  o.sc = kl.col;
  let I = s3.w;
  o.zen = bf(rw, S2).rgb * I; o.hor = s3.rgb * I; o.sw = bf(rw, S4).rgb * I;
  let s7 = bf(rw, S7); o.night = s7.rgb * s7.w;
  o.tint = bf(rw, C1).rgb;
  // luminous clouds glow only in their own sky (no cyan blobs in a neighbour's night)
  o.emis = rowv(C4).rgb * min(rowv(C4).w, bf(rw, C4).w); // and only the luminous realm's own clouds
  o.amb = bf(rw, S6).x;
  o.aur = bf(rw, S5).y;
  // light thrown up from below: a lagoon over white sand (the Coral Atoll, T9) is bright turquoise, and so are the
  // undersides of the cumulus above it (as in photographs of atolls)
  o.gnd = vec3f(0.22, 0.78, 0.74) * bf(rw, T9).x;
  // halfway to the camera realm's light: a neighbour's clouds keep their own sun but sit in this sky
  // (at night the neighbours' sun is mostly withheld: they stay dark shapes against this sky)
  // a moonlit realm (S5.w without a giant) counts as night here
  let moonR = sstep(0.5, 0.9, rowv(S5).w) * (1.0 - sstep(0.01, 0.2, rowv(S5).z));
  let k = 0.3 * sstep(-0.12, 0.08, FR.sun.y) * (1.0 - moonR);
  let I0 = rowv(S3).w;
  o.L = normalize(mix(FR.sun.xyz, o.L, k));
  o.sc = mix(sunCol(), o.sc, k);
  o.zen = mix(rowv(S2).rgb * I0, o.zen, k); o.hor = mix(rowv(S3).rgb * I0, o.hor, k); o.sw = mix(rowv(S4).rgb * I0, o.sw, k);
  o.night = mix(rowv(S7).rgb * rowv(S7).w, o.night, k);
  o.amb = mix(rowv(S6).x, o.amb, k);
  o.tint = mix(rowv(C1).rgb, o.tint, k);
  return o;
}

fn shade(p: vec3f, d: vec3f, hf: f32, od: f32, dens: f32, sea: bool) -> vec3f {
  let L = gCL.L;
  let mu = dot(d, L);
  // multiple scattering octaves (Wrenninge): extinction, energy and phase eccentricity fall off together
  var s = 0.0; var a = 1.0; var b = 1.0; var c = 1.0;
  for (var k = 0; k < 3; k++) { s += b * exp(-od * a) * phaseC(mu, c); a *= 0.42; b *= 0.6; c *= 0.55; }
  // powder: dark edges when facing away from the sun, none when looking into it
  let powder = mix(1.0, 1.0 - exp(-od * 2.2 - dens * 0.4), 0.55 * sat(0.6 - mu * 0.6));
  // physical light only: the key light as it arrives (sun or moon, already coloured by the air), the sky's
  // irradiance from above (S2, derived from the atmosphere) and the horizon band, and light bounced off the ground
  // below the base (albedo ~0.15); cloud colour comes from that light, not from a tint
  let sc = gCL.sc;
  let top = mix(gCL.hor, gCL.zen, 0.75) * 1.25;
  let bot = mix(gCL.hor, gCL.zen, 0.55) * 0.7 + sc * max(L.y, 0.0) * (0.15 * 0.5 + gCL.gnd * 0.1);
  var amb = mix(bot, top, sat(hf)) * mix(0.6, 1.0, sat(hf)) + gCL.night * 0.5;
  var sunK = 8.0;
  if (sea) {
    // inside the cloud sea: light from above dies off quickly, the forest below tints it green
    let h2 = sat(hf) * sat(hf);
    amb *= mix(0.07, 1.0, h2);
    amb = mix(amb * vec3f(0.62, 0.9, 0.7), amb, sat(hf));
    sunK = mix(0.25, 5.0, h2);
  }
  // Storms, lit physically (no grading): a cumulonimbus is kilometres of cloud with several g/m3 of water. Its sunlit
  // top and flanks come from the light march like any cloud; its base and deep interior are dark because little light
  // gets through that much cloud. Sky light from above reaches a point in the tower through the column over it:
  // two-stream diffuse transmittance 1 / (1 + 0.75 (1 - g) tau), g 0.85, with tau the column's optical depth (density
  // ~1.2 mean over the storm's 5.4 km layer). From the side and below only the horizon sky under the base and the
  // ground in the storm's shadow light it, so a base reads dark blue-grey from the sky's own colour, the deep core
  // darker, the anvil white. The sun's light that diffuses through the tower (beyond what the octaves above reach) is
  // neutral grey: the same transmittance of the light march's optical depth.
  let gs = select(gSp, 0.0, sea);
  if (gs > 0.0) {
    let tauUp = (1.0 - sat(hf)) * 5400.0 * EXT * 1.2;
    let tUp = 1.0 / (1.0 + 0.1125 * tauUp);
    // (the horizon under the base is the more distant the deeper under the cell: gSt, the squall field there)
    // (the whole horizon round the cell, not the sunward glow: between the horizon and the zenith colour)
    let side = mix(gCL.hor, gCL.zen, 0.4) * 0.16 * mix(1.0, 0.4, gSt) + gCL.night * 0.5;
    amb = mix(amb, top * tUp + side, gs);
    // (the light march resolves ~2 km toward the sun; the rest of the slant path out through the tower above,
    // (5.4 km (1 - hf) - 2 km L.y) / L.y, is added at the storm's mean density: a low sun's path is long)
    let tauS = od + max(5400.0 * (1.0 - sat(hf)) - 2000.0 * L.y, 0.0) / max(L.y, 0.1) * EXT * 1.2;
    s += gs * 0.3 * PI * hg(mu, 0.3) / (1.0 + 0.1125 * tauS);
  }
  // cloud in a storm's shadow beyond what the light march (~2 km) sees: the squall field where the sun ray from this
  // sample reaches the top of the tower (5.4 km over the layer base); a sample on the sunward flank sees open sky
  // there, scud under the base or the far flank of the tower sees the anvil. (Was the cloud-shadow map straight
  // above the sample: it took the sun off the sunlit lower flanks of the tower itself, a dark speckled column.)
  if (!sea && FR.wxp.w != 0.0 && gSt > 0.0) {
    let ly = max(L.y, 0.05);
    let xt = p.xz + L.xz * (max(CU.slab.x + 5400.0 - p.y, 0.0) / ly);
    let sm = wxStorm(wxCellT(xt)) * (1.0 - sstep(0.3, 0.75, hf)) * (1.0 - gs); // (the tower's own flanks: its light march)
    s *= 1.0 - 0.92 * sm;
    amb *= 1.0 - 0.5 * sm;
  }
  // aurora light on night clouds
  amb += vec3f(0.05, 0.4, 0.2) * gCL.aur * 0.08;
  // lightning (weather.js schedule): the cloud lit from inside around the strike, bluish white
  var bolt = vec3f(0.0);
  if (CU.bolt.z > 0.0 && !isOff(OFF_RAIN)) {
    let bd = length(p.xz - CU.bolt.xy);
    bolt = vec3f(0.78, 0.82, 1.0) * CU.bolt.z * 6.0 * exp(-bd / 1400.0) * exp(-od * 0.25);
  }
  return gCL.tint * (sc * s * powder * sunK + amb * gCL.amb * 0.95) + gCL.emis + bolt;
}

// ---- empty-space skipping: from t, cross whole map cells in which no cloud can be (coarse 4 km cells first, then
// fine 1 km ones; a cell is empty when its max coverage is zero, or the ray's whole stretch through it is above its
// highest top or below its lowest base). At most six fetches per call; returns where the march should resume.
fn cellExit(ro: vec3f, d: vec3f, lo: vec2f, size: f32, bs: f32) -> f32 {
  let o = (ro.xz - CU.win.xy) / bs; let dv = d.xz / bs;
  var tx = 1e9; var tz = 1e9;
  if (abs(dv.x) > 1e-9) { tx = (select(lo.x, lo.x + size, dv.x > 0.0) - o.x) / dv.x; }
  if (abs(dv.y) > 1e-9) { tz = (select(lo.y, lo.y + size, dv.y > 0.0) - o.y) / dv.y; }
  return min(tx, tz);
}
fn cellEmpty(s: vec4f, y0: f32, y1: f32, sea: bool) -> bool {
  if (sea) { return s.w <= 0.003; }
  return s.x <= 0.004 || max(y0, y1) < s.y - 30.0 || min(y0, y1) > s.z + 30.0;
}
// returns (resume t, end of the non-empty fine cell it stopped in: no need to ask again before that)
fn skipEmpty(ro: vec3f, d: vec3f, t: f32, t1: f32, sea: bool) -> vec2f {
  let nf = f32(textureDimensions(skF).x);
  let bs = CU.win.z * CU.win.w / nf; // metres per fine cell
  var tt = t;
  for (var k = 0; k < 6; k++) {
    if (tt >= t1) { return vec2f(tt, 1e9); }
    let p = ro + d * tt;
    let b = (p.xz - CU.win.xy) / bs;
    if (any(b < vec2f(0.0)) || any(b >= vec2f(nf))) { return vec2f(tt, 1e9); } // beyond the window: no map
    cS++;
    let bc = floor(b * 0.25) * 4.0;
    var te = max(cellExit(ro, d, bc, 4.0, bs), tt);
    if (cellEmpty(textureLoad(skF, vec2i(bc * 0.25), 2), p.y, ro.y + d.y * min(te, t1), sea)) { tt = te + 0.5; continue; }
    let bf = floor(b);
    te = max(cellExit(ro, d, bf, 1.0, bs), tt);
    if (cellEmpty(textureLoad(skF, vec2i(bf), 0), p.y, ro.y + d.y * min(te, t1), sea)) { tt = te + 0.5; continue; }
    return vec2f(tt, te);
  }
  return vec2f(tt, tt);
}
// finest level: walk the 128 m columns (one fetch each) to the first one whose cloud could touch the ray there.
// A 1 km fine cell (8x8 columns) that the fine map calls empty for the ray's stretch through it is crossed in one
// step: its texel holds the max coverage, min base and max top over a superset of every column texel inside it (the
// columns' 3x3 dilation stays within its 10x10), so every column the walk would visit there is empty too, and the
// cell's exit is computed in column units from the same face as the last column's (the same number): the walk ends
// where the column-by-column walk ends, with a fetch per empty kilometre instead of up to 15.
// known: the end of the fine cell skipEmpty last found non-empty (no need to ask the fine map before it)
fn skipCols(ro: vec3f, d: vec3f, t: f32, t1: f32, sea: bool, known: f32) -> f32 {
  let nf = f32(textureDimensions(skO).x);
  let bs = CU.win.z;
  let B = nf / f32(textureDimensions(skF).x); // columns per fine cell (8)
  var tt = t;
  var fineAt = select(-1.0, known, t < known); // the walk is inside a fine cell known to hold cloud until this t
  for (var k = 0; k < 160; k++) {
    if (tt >= t1) { return tt; }
    let p = ro + d * tt;
    let b = (p.xz - CU.win.xy) / bs;
    if (any(b < vec2f(0.0)) || any(b >= vec2f(nf))) { return tt; }
    cS++;
    if (tt >= fineAt) {
      let bF = floor(b / B) * B;
      let teF = max(cellExit(ro, d, bF, B, bs), tt);
      if (cellEmpty(textureLoad(skF, vec2i(bF / B), 0), p.y, ro.y + d.y * min(teF, t1), sea)) { tt = teF + 0.05; continue; }
      fineAt = teF;
      cS++;
    }
    let bf = floor(b);
    let te = max(cellExit(ro, d, bf, 1.0, bs), tt);
    if (!cellEmpty(textureLoad(skO, vec2i(bf), 0), p.y, ro.y + d.y * min(te, t1), sea)) { return tt; }
    tt = te + 0.05;
  }
  return tt;
}

// ---- column occupancy (compute, in the weather pass): could cloud be anywhere in this 128 m column? Base-noise
// density at 8 heights through the local layer, without the detail erosion (it only removes density) and with the
// coverage relaxed (x1.6 + 0.1), so it errs on the side of cloud; the empty-space maps are built from it ----
@group(3) @binding(0) var colOut: texture_storage_2d<r32float, write>;
@group(3) @binding(1) var<uniform> CR: WxR; // the cells to evaluate (the weather pass's rectangle, fx/clouds.js)
@compute @workgroup_size(8, 8) fn csColumn(@builtin(global_invocation_id) g: vec3u) {
  // the cells the weather pass just evaluated (a quarter of the rows, plus the strips the window moved onto)
  if (f32(g.x) >= CR.a.z || f32(g.y) >= CR.a.w) { return; }
  let c = vec2i(CR.a.xy) + vec2i(i32(g.x), i32(g.y) * i32(CR.b.x));
  let q = c - vec2i(CR.b.yz);
  let id = vec2u(wxTorus(c, i32(CU.win.w)));
  let w = textureLoad(wxT, id, 0);
  var m = 0.0;
  if (w.x > 0.004) {
    let y = textureLoad(wyT, id, 0);
    let xz = CU.win.xy + (vec2f(q) + 0.5) * CU.win.z;
    let wr = vec4f(min(w.x * 1.6 + 0.1, 1.0), w.y, w.z, max(w.w, 1e-3));
    // (the same cumulus-depth cap as the march: the same density function)
    gSt = 0.0;
    if (FR.wxp.w != 0.0 && w.z - w.y > 1550.0) { gSt = wxStorm(textureLoad(wzT, id, 0).x); }
    for (var k = 0; k < 8; k++) {
      let h = mix(w.y, w.z, (f32(k) + 0.5) / 8.0);
      m = max(m, densMain(vec3f(xz.x, h, xz.y), wr, y, 2.0, 0.0));
    }
  }
  textureStore(colOut, id, vec4f(m, 0.0, 0.0, 0.0));
}

// Adaptive march: coarse steps through empty air (cheap coverage test), fine steps once inside cloud, back to
// coarse after a few empty samples. Step length grows with distance (far clouds are small on screen).
fn marchSeg(ro: vec3f, d: vec3f, t0: f32, t1: f32, n: i32, jit: f32, sea: bool, nl: i32, ms: ptr<function, MS>) {
  if (t1 <= t0) { return; }
  let kf = select(0.006, 0.004, sea);
  let fmin = select(10.0, 1.6, sea);
  let fmax = select(260.0, 30.0, sea);
  var t = t0 + clamp(t0 * kf, fmin, fmax) * jit * 2.0;
  var empty = 8;
  var lastDt = 0.0;
  var askAt = 0.0; // the empty-space map is asked again only past the non-empty cell it last stopped in
  loop {
    // a shared budget of dense (lit) samples, twice that in iterations; it shrinks when the ray starts inside cloud
    // hard ceiling: n + 16 iterations per ray over both layers (was 2n: grazing rays through empty sky hit it)
    if (t >= t1 || (*ms).nd >= (*ms).cap || (*ms).it >= n + 16 || (*ms).T < T_MIN) { break; }
    // out of cloud: jump over map cells where no cloud can be (resume jittered inside the next cell: no slicing)
    if (empty > 0 && t >= askAt && CU.dbg.y != 1.0) {
      let sk = skipEmpty(ro, d, t, t1, sea);
      let tn = sk.x; askAt = sk.y;
      if (tn > t + 0.5) {
        t = tn + clamp(tn * kf, fmin, fmax) * jit; lastDt = 0.0;
        if (t >= t1) { break; }
      }
    }
    // then column by column inside the non-empty cell (most of a fair-weather cumulus cell is clear air)
    if (empty > 0 && CU.dbg.y == 0.0) {
      let tn = skipCols(ro, d, t, t1, sea, askAt);
      if (tn > t + 0.5) {
        t = tn + clamp(tn * kf, fmin, fmax) * jit; lastDt = 0.0;
        if (t >= t1) { break; }
      }
    }
    (*ms).it++; cIt++;
    let p = ro + d * t;
    let dtf = clamp(t * kf, fmin, fmax);
    let y = wyAt(p.xz);
    var dens = 0.0;
    var hf = 0.0;
    let det = sstep(select(16000.0, 3000.0, sea), select(4000.0, 700.0, sea), t) + select(sstep(700.0, 250.0, t), 0.0, sea) * 2.0;
    let lod = clamp(log2(dtf / select(28.0, 6.0, sea)), 0.0, 3.0);
    var possible = true;
    if (sea) {
      possible = y.z > 0.003;
      if (possible) { dens = densSea(p, y, lod, det) * SEA_EXT; cSea++; }
      hf = (p.y - CU.slab.z) / max(y.w - CU.slab.z, 1.0);
    } else {
      let w = wxAt(p.xz);
      possible = w.x > 0.004 && p.y > w.y - 30.0 && p.y < w.z + 30.0;
      if (possible) {
        // shading share: full early in the thickness ramp (the core exists, density-boosted, from 3.3 km on; at the
        // storm's rim a share that followed the ramp left its lower lobes sunlit white)
        gSp = sstep(3300.0, 3900.0, w.z - w.y);
        gSt = 0.0; var sn = 0.0;
        if (FR.wxp.w != 0.0 && w.z - w.y > 1550.0) { sn = wxCellT(p.xz); gSt = wxStorm(sn); }
        dens = densMain(p, w, y, lod, det) * EXT;
        // lit as storm only where the tower makes the cloud: the ordinary cells round a squall (and Mirror Salt's
        // own cumulus round the lone shaft) stand in a layer thickened to 3-5 km, and lit as storm base they were dark
        // slabs with flat tops and straight sides beside the tower; they are sunlit cumulus, shaded by the tower only
        // where its shadow falls (shade's storm-shadow test). Under the tower's heart (squall field over ~0.7, where the
        // tower stands overhead) all cloud is storm base: scud under a cumulonimbus is dark.
        gSp *= max(sstep(0.25, 0.75, gCs), sstep(0.62, 0.78, sn));
        hf = (p.y - w.y) / max(w.z - w.y, 1.0);
      }
    }
    var dt = dtf;
    if (dens > 1e-5) {
      if (lastDt > dtf * 1.6) {
        // came in on a coarse step: back up and enter the cloud with fine steps
        t -= lastDt - dtf; lastDt = dtf; empty = 0;
        continue;
      }
      empty = 0; (*ms).nd++; cD++;
      if (!gCLok) {
        gCL = cloudLight(p.xz); gCLok = true;
        // starting inside cloud: visibility is short, so a smaller budget is enough (the inside-the-sea spikes)
        if (t < dtf * 3.0) { (*ms).cap = min((*ms).cap, n * 3 / 5); }
      }
      // deep samples matter little: fewer light steps once the pixel is half opaque
      gWy = y;
      let od = lightOD(p, gCL.L, sea, select(nl, max(nl / 2, 2), (*ms).T < 0.5), jit);
      let Ls = shade(p, d, hf, od, dens / select(EXT, SEA_EXT, sea), sea);
      let ddt = min(dt, t1 - t);
      let a = 1.0 - exp(-dens * ddt);
      (*ms).scat += (*ms).T * Ls * a;
      (*ms).tw += (*ms).T * a * t; (*ms).ww += (*ms).T * a; (*ms).sw += (*ms).T * a * select(gSp, 0.0, sea);
      (*ms).T *= 1.0 - a;
    } else {
      empty++; if (!possible) { cNP++; } else if (!sea) { cPE++; }
      // no cloud possible here (window coverage 0 or outside the layer): stride over it; 7% of the distance per
      // step keeps a grazing ray through 30 km of clear sky to ~40 iterations instead of ~100; where there is no cloud
      // sea at all (most of the planet) its slab, which hugs the height the drone flies at, is crossed in 900 m strides
      if (!possible) { dt = max(dtf * 5.0, min(t * 0.07, select(3000.0, 900.0, sea))); }
      // gaps between clouds: widen the stride the longer the gap (the back-up above re-enters a cloud finely)
      else if (empty > 4) { dt = max(dtf * 4.0, t * select(0.06, 0.012, sea)); }
      else if (empty > 1) { dt = max(dtf * 2.0, t * select(0.025, 0.008, sea)); }
    }
    lastDt = dt;
    t += dt;
  }
}

// ray/slab interval [a, b] clipped to [0, tmax]
fn slab(ro: vec3f, d: vec3f, y0: f32, y1: f32, tmax: f32) -> vec2f {
  if (y1 <= y0) { return vec2f(1.0, 0.0); }
  if (abs(d.y) < 1e-5) {
    if (ro.y > y0 && ro.y < y1) { return vec2f(0.0, tmax); }
    return vec2f(1.0, 0.0);
  }
  let ta = (y0 - ro.y) / d.y; let tb = (y1 - ro.y) / d.y;
  return vec2f(max(min(ta, tb), 0.0), min(max(ta, tb), tmax));
}

fn marchAll(ro: vec3f, d: vec3f, tmax: f32, n: i32, nl: i32, jit: f32) -> vec4f {
  var ms: MS;
  gCLok = false;
  ms.scat = vec3f(0.0); ms.T = 1.0; ms.tw = 0.0; ms.ww = 0.0; ms.sw = 0.0; ms.nd = 0; ms.it = 0; ms.cap = n;
  // a nearly transparent deck (Aurora Ice's veil of cloud) never turns a ray opaque: it would spend the whole budget
  // on clouds that barely show, so the budget follows the camera realm's cloud opacity
  ms.cap = max(i32(f32(n) * mix(0.45, 1.0, sstep(0.03, 0.4, rowv(C0).w))), 8);
  // 24 km: beyond it clouds are melted into the sky colour anyway (below), and grazing rays stop paying for them
  let maxD = min(min(tmax, CU.q.z), 24000.0);
  let sS = slab(ro, d, CU.slab.z, CU.slab.w, min(maxD, 9000.0));
  let sM = slab(ro, d, CU.slab.x, CU.slab.y, maxD);
  let hasS = sS.y > sS.x; let hasM = sM.y > sM.x;
  if (hasS && (!hasM || sS.x <= sM.x)) {
    marchSeg(ro, d, sS.x, sS.y, n, jit, true, nl, &ms);
    if (hasM) { marchSeg(ro, d, sM.x, sM.y, n, jit, false, nl, &ms); }
  } else {
    if (hasM) { marchSeg(ro, d, sM.x, sM.y, n, jit, false, nl, &ms); }
    if (hasS) { marchSeg(ro, d, sS.x, sS.y, n, jit, true, nl, &ms); }
  }
  // what the early exit left behind: count it as fully absorbed (no visible step at the stop)
  let op = select(1.0 - ms.T, 1.0, ms.T < T_MIN);
  if (op < 1e-4) { return vec4f(0.0); }
  // aerial perspective at the opacity-weighted depth of the clouds
  let tm = ms.tw / max(ms.ww, 1e-6);
  let raw = ms.scat / op;
  var c = applyFog(raw, ro, d, tm);
  // far clouds (often a neighbour realm's weather) melt into the sky colour behind them: no hard cut-outs or
  // foreign colours on the horizon; they still hide the stars and aurora behind them
  // (not a storm: a cumulonimbus 10-20 km off is a dense wall that stands out of the haze in photographs; its
  // aerial perspective above is all it takes, no further melt)
  let ss = ms.sw / max(ms.ww, 1e-6);
  // the air under and around a storm lies in its shadow and scatters little sunlight: applyFog's in-scatter assumes
  // sunlit air, so storm cloud keeps half of it (an extinction-only haze would be the physical limit; with the full
  // sunlit-air haze a storm 5 km off read as a pale translucent sheet). No colour or luma pull: its own light only.
  c = mix(c, mix(raw, c, 0.5), ss);
  c = mix(c, skyBase(d), 0.75 * sstep(6000.0, 22000.0, tm) * (1.0 - 0.75 * ss));
  return vec4f(c * op, op);
}

// The clouds in a still mirror seen from near the water are the clouds of the sky pixel at the mirrored direction,
// already marched for the front target: the eye's mirror image sits 2 h below the eye, which moves a cloud at distance
// D by 2 h / D, under ~2 px at 1080p wherever 2 h R.y is under 0.002 of the height up to the camera realm's cloud
// base (a squall's 100 m lower; the cloud sea's base where there is one). Where that pixel is on screen, clear of the edges by the upsample's footprint and open sky
// around it (scene distance; a drone or an island there cut the front march short), the mirror march is skipped
// (o.refl.a = -1) and composite.wgsl cloudUp reads the front target there instead: the mirrored clouds then have the
// front's full budget and light steps for nothing (Mirror Salt's mirror march cost as much as its front).
fn mirrorReuse(R: vec3f, h: f32, S: i32) -> bool {
  let lo = select(rowv(C0).y - 100.0, min(rowv(C0).y - 100.0, CU.slab.z), rowv(C1).w > 0.001);
  if (2.0 * h * R.y > 0.002 * max(lo - h, 0.0)) { return false; }
  let pm = viewPix(R);
  let m = 4.0 * f32(S);
  if (pm.z < 0.05 || any(pm.xy < vec2f(m)) || any(pm.xy > VW.size.xy - m)) { return false; }
  let c = vec2i(pm.xy);
  let k = 3 * S;
  let dm = min(min(textureLoad(cDistT, c, 0).x, textureLoad(cDistT, c + vec2i(k, 0), 0).x),
               min(min(textureLoad(cDistT, c - vec2i(k, 0), 0).x, textureLoad(cDistT, c + vec2i(0, k), 0).x), textureLoad(cDistT, c - vec2i(0, k), 0).x));
  return dm > 50000.0;
}

struct CVO { @builtin(position) pos: vec4f }
@vertex fn vsC(@builtin(vertex_index) i: u32) -> CVO {
  var o: CVO;
  let uv = vec2f(f32((i << 1u) & 2u), f32(i & 2u));
  o.pos = vec4f(uv * 2.0 - 1.0, 0.0, 1.0);
  return o;
}
struct CF { @location(0) front: vec4f, @location(1) refl: vec4f, @location(2) dist: vec4f }

@fragment fn fsC(in: CVO) -> CF {
  let hp = vec2i(in.pos.xy);
  let full = vec2i(VW.size.xy);
  // cloud resolution: half (2), quarter (4, quality=low) or a third (3, VR) of the view
  let S = max(i32(round(VW.size.x * CU.misc.z)), 1);
  // nearest of the corners of the SxS full-res block: the march stops at the closest surface, the upsample sorts
  // out edges
  let b = hp * S; let e = S - 1;
  let d00 = textureLoad(cDistT, min(b, full - 1), 0).x;
  let d10 = textureLoad(cDistT, min(b + vec2i(e, 0), full - 1), 0).x;
  let d01 = textureLoad(cDistT, min(b + vec2i(0, e), full - 1), 0).x;
  let d11 = textureLoad(cDistT, min(b + vec2i(e, e), full - 1), 0).x;
  let dist = min(min(d00, d10), min(d01, d11));
  // each low-res ray goes through a jittered point of its block: a hard cloud edge turns into fine dither that the
  // upsample's filter averages out, instead of a staircase of SxS blocks
  // (hashed white noise, which the upsample's Gaussian turns into a fine grain: the interleaved gradient noise used
  // before repeats every ~2 low-res pixels along x, and with no temporal filter to average it a cloud read as a
  // lattice of dots with stair-stepped edges, a blocky mosaic in the Mirror Salt sky and its reflection. Stratifying
  // per 3x3 block left a 3-pixel grid wherever a filter did not line up with the blocks.)
  let hp2 = vec2i(in.pos.xy);
  let sj = vec2f(hf(hp2.x, hp2.y, 811u), hf(hp2.x, hp2.y, 812u)) - 0.5;
  let pp = (in.pos.xy + sj * select(0.85, 0.0, VW.cam.w == 13.0)) * f32(S);
  let d = viewRay(pp);
  let ro = VW.cam.xyz;
  var jit = hf(hp2.x, hp2.y, 813u);
  if (VW.cam.w == 13.0) { jit = 0.5; }
  let n = i32(CU.q.x); let nl = i32(CU.q.y);
  var tmax = select(dist, 1e9, dist > 50000.0);
  var o: CF;
  o.refl = vec4f(0.0);
  o.dist = vec4f(dist, 0.0, 0.0, 1.0);
  if (isOff(OFF_CLOUDS)) { o.front = vec4f(0.0); return o; } // ablation (common.wgsl)
  // the water plane: march the mirrored ray for the reflection, the front only up to the water
  if (ro.y > 0.0 && d.y < 0.0 && !isOff(OFF_WATER)) {
    let tw = ro.y / -d.y;
    if (tw < tmax + max(0.6, tmax * 0.0015)) {
      tmax = tw;
      let P = ro + d * tw;
      let R = vec3f(d.x, -d.y, d.z);
      // skip the mirror march where the water reflects little (Fresnel at this angle and the realm's mirror floor,
      // as composite.wgsl weighs it): most water seen from above in all realms but Mirror Salt and Aurora Ice
      let wr = max(0.02 + 0.98 * pow(1.0 - min(-d.y, 1.0), 5.0), rowv(W2).w);
      // a mirror realm (Mirror Salt: reflectance floor W2.w 0.55) shows the sky's clouds twice, so its mirror march
      // gets most of the front budget and the front's light steps: on the 28-sample budget the rays through a cloud
      // ran out before it turned opaque, a different sample count per pixel, and the mirrored clouds were mottled.
      // Elsewhere (reflectance a few per cent off the open water) the short march stays.
      let mrr = sstep(0.3, 0.5, rowv(W2).w);
      let nm = i32(mix(CU.q.w, CU.q.x * 0.8, mrr));
      if (wr > 0.12 && mirrorReuse(R, ro.y, S)) { o.refl = vec4f(0.0, 0.0, 0.0, -1.0); }
      else if (wr > 0.12) {
        o.refl = marchAll(P, R, 1e9, nm, select(max(nl - 2, 2), nl, mrr > 0.5), jit);
        // a mirror realm doubles the rain shafts too: the precipitation along the mirrored ray, in front of the
        // mirrored clouds (only with a squall within 16 km: precipMarch returns at once otherwise)
        if (mrr > 0.5) {
          let pm = precipMarch(P, R, 1e9, jit);
          o.refl = vec4f(pm.rgb + o.refl.rgb * (1.0 - pm.a), 1.0 - (1.0 - pm.a) * (1.0 - o.refl.a));
        }
      }
      cR = cIt; cIt = 0u;
    }
  }
  o.front = marchAll(ro, d, tmax, n, nl, jit);
  // the veil of a Drift, in front of the clouds (it hugs the ground)
  let vl = veilMarch(ro, d, tmax, jit);
  // rain shafts, snow showers, virga and spore storms under the squalls, in front of the clouds behind them
  let pr = precipMarch(ro, d, tmax, jit);
  o.front = vec4f(pr.rgb + o.front.rgb * (1.0 - pr.a), 1.0 - (1.0 - pr.a) * (1.0 - o.front.a));
  o.front = vec4f(vl.rgb + o.front.rgb * (1.0 - vl.a), 1.0 - (1.0 - vl.a) * (1.0 - o.front.a));
  if (VW.cam.w == 16.0 && d.y > 0.01) { // dbg=16: layer probe at mid-height of the camera realm's main layer
    let ym = (rowv(C0).y + rowv(C0).z) * 0.5;
    let P = ro + d * ((ym - ro.y) / d.y);
    let w = wxAt(P.xz); let y = wyAt(P.xz);
    o.front = vec4f(w.x, densMain(P, w, y, 0.0, 1.0) * 4.0, (w.z - w.y) / 4000.0, 0.95);
  }
  if (VW.cam.w == 10.0) { // dbg=10: weather coverage (red) and orographic base (green) painted on the ground
    let P = ro + d * min(dist, 30000.0);
    o.front = vec4f(wxAt(P.xz).x, sstep(0.0, 1.0, wyAt(P.xz).z), 0.0, 0.85);
  }
  // cost of this ray in density evaluations (main iterations, light steps, veil, precip, mirror)
  let tot = cIt + cL + cV + cP + cR;
  if (VW.cam.w == 17.0) { // dbg=17: march cost heat map, blue 0 .. green 150 .. red 300 .. white 450+ evaluations
    let h = f32(tot) / 150.0;
    o.front = vec4f(sat(h - 1.0) + sat(h - 2.0), sat(h) * (1.0 - sat(h - 1.0)) + sat(h - 2.0), sat(1.0 - h) + sat(h - 2.0), 1.0);
  }
  if (CU.dbg.x > 0.0) {
    atomicAdd(&CST[0], 1u); atomicAdd(&CST[1], cIt); atomicAdd(&CST[2], cD); atomicAdd(&CST[3], cL);
    atomicAdd(&CST[4], cV); atomicAdd(&CST[5], cP); atomicAdd(&CST[6], cR); atomicAdd(&CST[7], tot);
    atomicAdd(&CST[8u + min(tot / 16u, 63u)], 1u); atomicAdd(&CST[80], cS);
    atomicAdd(&CST[81], cSea); atomicAdd(&CST[82], cNP); atomicAdd(&CST[83], cPE);
    let cls = select(74u, 72u, dist > 50000.0);
    atomicAdd(&CST[cls], 1u); atomicAdd(&CST[cls + 1u], tot);
    if (dist > 50000.0 && d.y < 0.08) { atomicAdd(&CST[76], 1u); atomicAdd(&CST[77], tot); }
    if (cR > 0u) { atomicAdd(&CST[78], 1u); atomicAdd(&CST[79], tot); }
  }
  return o;
}

// ---- the veil (DESIGN 11.1): thin luminous mist in the middle of a Drift, carrying both realms' colours ----
// Densest where two realms weigh the same (1 - sum w^2), hugging the ground with a faint tall tail so that from
// outside the zone it reads as a soft glowing seam of weather between the worlds. Each realm's colour (its sunward
// horizon tone and its night light) shows in slow drifting tongues. 8 samples, densest near the camera, only on
// rays that meet a zone.
const VEIL_D: f32 = 0.0008;      // extinction per m at the heart of a Drift, at the ground
fn realmTone(id: i32) -> vec3f {
  let s4 = RT[u32(id) * ROW + S4].rgb;
  let s7 = RT[u32(id) * ROW + S7];
  let a = s4 / max(luma(s4), 1e-4);
  let b = s7.rgb / max(luma(s7.rgb), 1e-4);
  return mix(a, b, sat(s7.w * 4.0) * 0.6);
}
// the baked Drift zone weight (fx/atmo.js cloud-shadow map .z), or the realm blend itself beyond the map
fn veilZone(xz: vec2f) -> f32 {
  let uv = csmUV(xz);
  if (csmIn(uv)) { return csmS(uv).z; }
  let rw = realmWeights(xz);
  return sat(2.0 * (1.0 - dot(rw.w, rw.w)));
}
// density only (per m): the zone weight from the map, drifting noise, hugging the ground
fn veilDens(p: vec3f, tm: f32) -> f32 {
  let z = veilZone(p.xz);
  if (z < 0.02) { return 0.0; }
  let q = p.xz * (1.0 / 380.0) + vec2f(tm * 0.011, -tm * 0.007);
  let n = fbm(q, 3, 640u) * 0.5 + 0.5;
  let ha = max(p.y - heightAny(p.xz), 0.0);
  // it hugs the ground: the thin upper tail is short, or every sky ray from inside a Drift band picked up a pale
  // wash over 9 km of rising path (the whole sky of a small realm went milky)
  return VEIL_D * z * z * (0.3 + 0.7 * n) * (exp(-ha / 160.0) + 0.03 * exp(-ha / 350.0));
}
// the realms' colours in slow tongues, once per ray at its densest sample
fn veilTone(p: vec3f, tm: f32) -> vec3f {
  let rw = realmWeights(p.xz);
  let q = p.xz * (1.0 / 380.0) + vec2f(tm * 0.011, -tm * 0.007);
  let n2 = fbm(q * 2.3 + 11.0, 2, 641u);
  var col = vec3f(0.0); var ws = 0.0;
  for (var i = 0; i < 4; i++) {
    if (rw.id[i] < 0) { continue; }
    let w = pow(rw.w[i], 1.0 + 2.0 * sat(0.5 + n2 * select(1.0, -1.0, (i & 1) == 1)));
    col += realmTone(rw.id[i]) * w; ws += w;
  }
  return col / max(ws, 1e-4);
}
fn veilMarch(ro: vec3f, d: vec3f, tmax: f32, jit: f32) -> vec4f {
  if (isOff(OFF_VEIL)) { return vec4f(0.0); } // ablation (common.wgsl)
  let tEnd = min(tmax, 9000.0);
  // outside the Drift zones (nearly every ray): four fetches of the baked zone weight along the ray, then nothing
  var zm = veilZone(ro.xz);
  zm = max(zm, veilZone(ro.xz + d.xz * (tEnd * 0.3)));
  zm = max(zm, veilZone(ro.xz + d.xz * (tEnd * 0.62)));
  zm = max(zm, veilZone(ro.xz + d.xz * tEnd));
  if (zm < 0.015) { return vec4f(0.0); }
  let N = 8;
  var T = 1.0; var acc = 0.0;
  let tm = FR.time.x;
  var t0 = 0.0; var best = -1.0; var bt = 0.0;
  for (var i = 0; i < N; i++) {
    let u = f32(i + 1) / f32(N);
    let t1 = tEnd * u * u;
    let tm1 = mix(t0, t1, jit);
    cV++;
    let dn = veilDens(ro + d * tm1, tm);
    if (dn > 0.0) {
      let a = 1.0 - exp(-dn * (t1 - t0));
      acc += T * a; T *= 1.0 - a;
      if (dn > best) { best = dn; bt = tm1; }
    }
    t0 = t1;
  }
  if (best <= 0.0) { return vec4f(0.0); }
  // it glows a little above the light around it: sky light, key light (forward scattered) and its own shine
  let sc = luma(sunCol());
  let ph = hg(dot(d, FR.sun.xyz), 0.6) * 4.0 * PI;
  let lit = luma(mix(rowv(S3).rgb, rowv(S2).rgb, 0.5)) * 1.3 + sc * (0.05 + 0.04 * ph);
  // fade in with the probes' zone weight: no straight-edged pane where the probes start or stop finding the zone
  let zf = sstep(0.015, 0.12, zm);
  // the realm colours show only near (inside the band, within ~1.5 km): from afar a Drift reads as neutral haze, or
  // a Lumen neighbour laid a flat violet sheet along every horizon that faced it (tones are luma-normalised: 1 = grey)
  let far = sstep(1200.0, 5000.0, bt);
  let tone = mix(veilTone(ro + d * bt, tm), vec3f(1.0), far * 0.85);
  return vec4f(tone * lit * acc, 1.0 - T) * zf;
}

// ---- precipitation under the squalls (DESIGN 12.1): rain shafts and virga seen from afar, snow over the Ice, spore
// storms in Lumen; the rainbow where sunlit rain meets the antisolar point (42 degree primary, faint secondary) ----
// a narrow band: angle a (deg) around centre c with half width w
fn bowBand(a: f32, c: f32, w: f32) -> f32 { let x = (a - c) / w; return exp(-x * x); }
fn rainbow(d: vec3f, L: vec3f) -> vec3f {
  let a = degrees(acos(clamp(dot(d, -L), -1.0, 1.0)));
  if (a < 36.0 || a > 56.0) { return vec3f(0.0); }
  // red outside on the primary, inside on the secondary (dispersion of water, ~1.7 degrees across the bow)
  let p = vec3f(bowBand(a, 42.3, 0.75), bowBand(a, 41.4, 0.75), bowBand(a, 40.6, 0.75));
  let s = vec3f(bowBand(a, 50.2, 1.1), bowBand(a, 51.1, 1.1), bowBand(a, 52.0, 1.1)) * 0.2;
  // (the darker sky between the bows, Alexander's band, darkens the rain's own light in precipMarch)
  return p + s;
}
fn precipMarch(ro: vec3f, d: vec3f, tmax: f32, jit: f32) -> vec4f {
  if (isOff(OFF_RAIN) || FR.wxp.w == 0.0) { return vec4f(0.0); } // no squall within 16 km
  var tEnd = min(tmax, 16000.0);
  // rain is only under the cloud base: a ray climbing out of that height meets none beyond it (the probes and the
  // march window are spent where the rain is, so the upper half of a rainbow has rain behind it too)
  if (d.y > 0.0) { tEnd = min(tEnd, max(rowv(C0).y + 800.0 - ro.y, 200.0) / d.y); }
  // only rays that pass a squall: five probes of the weather field along the ray
  // the march window is centred on the storm-weighted mean of the probes: continuous from pixel to pixel (an argmax
  // jumps between probes and cut the curtains along straight lines)
  var smax = 0.0; var sw = 0.0; var stw = 0.0;
  for (var k = 0; k < 5; k++) {
    let tk = tEnd * (0.04 + 0.24 * f32(k));
    let sk = wxStorm(wxCellT(ro.xz + d.xz * tk));
    cP++;
    smax = max(smax, sk); sw += sk; stw += sk * tk;
  }
  // a pinned cell (a lone shaft far out) can sit between the probes: probe where the ray passes closest to it too
  var tpin = -1.0;
  if (FR.wxp.z > 0.0) {
    let hl2 = max(dot(d.xz, d.xz), 1e-6);
    let tk = clamp(dot(FR.wxp.xy - ro.xz, d.xz) / hl2, 0.0, tEnd);
    let sk = wxStorm(wxCellT(ro.xz + d.xz * tk));
    cP++;
    smax = max(smax, sk); sw += sk * 2.0; stw += sk * 2.0 * tk;
    // a narrow pinned cell (a lone shaft, the dry storm) is marched round where the ray passes it: the probe mean
    // shifted from row to row (the probes sit at fractions of a pitch-dependent tEnd) and cut its side into steps
    if (FR.wxp.z < 3500.0 && sk > 0.0) { tpin = tk; }
  }
  if (smax < 0.02) { return vec4f(0.0); }
  let tb = select(stw / sw, tpin, tpin >= 0.0);
  // what falls here: the realm at the squall the ray meets (one blend per ray); a pinned encounter's cell is the
  // camera realm's weather (the dry storm's rays that crossed into the neighbour realm switched to its snow)
  let rw = realmWeights(select(ro.xz + d.xz * tb, ro.xz, tpin >= 0.0));
  var amt = 0.0; var kind = 0; var kw = 0.0;
  for (var i = 0; i < 4; i++) {
    if (rw.id[i] < 0) { continue; }
    amt += rw.w[i] * wxPrecip(rw.id[i]);
    if (rw.w[i] > kw) { kw = rw.w[i]; kind = wxKind(rw.id[i]); }
  }
  let tm = FR.time.x;
  let L = FR.sun.xyz;
  let sc = sunCol();
  let sunUp = sstep(0.0, 0.04, L.y);
  let hor = rowv(S3).rgb * rowv(S3).w;
  let amb = mix(rowv(S3).rgb, rowv(S2).rgb, 0.5) * rowv(S3).w;
  let mu = dot(d, L);
  // bows belong to rain: the squall's realm and the camera's (no bow hanging over Painted virga or Lumen spores)
  var bow = select(vec3f(0.0), rainbow(d, L), (kind == 0) && FR.wx.w < 0.5 && L.y > 0.0);
  // by moonlight the bow is real but the eye sees it colourless and faint (a moonbow)
  let sunShare = sstep(-0.035, 0.06, sunDirFrom(rowv(S0), FR.sun.w).y);
  bow = mix(vec3f(luma(bow)) * 0.35, bow, sunShare);
  // Alexander's band: between the bows the drops send no light back toward the eye (none of the reflected light
  // leaves at 42-51 degrees), so the rain there reads darker; inside the primary it is a little brighter
  let aB = degrees(acos(clamp(-mu, -1.0, 1.0)));
  let alex = 1.0 + (0.18 * sstep(30.0, 41.0, aB) * sstep(42.5, 41.5, aB) - 0.3 * sstep(42.3, 43.5, aB) * sstep(51.0, 49.8, aB)) * sunShare * sunUp * select(0.0, 1.0, kind == 0);
  // the drops' phase function (mm drops: a strong diffraction peak forward, g ~0.85, plus a weak isotropic part
  // from refraction): rain against the light is bright, a shaft with the sun behind the viewer is grey
  let ph = 0.6 * hg(mu, 0.85) + 0.03;
  // where the sun ray from a drop crosses the cloud base (metres sideways per metre of rise)
  let ly = max(L.y, 0.03);
  let fall = select(select(select(9.0, 7.0, kind == 1), 1.2, kind == 2), 0.5, kind == 3);
  // march a window around the squall the probes found, in even steps: on u^2 steps the far segments were kilometres
  // long, a curtain was hit or missed per pixel and the low-res dither showed as a mesh
  let N = 12;
  let wa = max(tb - 4500.0, 0.0); let wb = min(tb + 4500.0, tEnd);
  var T = 1.0; var acc = vec3f(0.0); var bw = 0.0;
  var t0 = wa;
  for (var i = 0; i < N; i++) {
    let t1 = mix(wa, wb, f32(i + 1) / f32(N));
    let p = ro + d * mix(t0, t1, jit);
    let wn = wxCellT(p.xz);
    let st = wxStorm(wn);
    cP++;
    if (st > 0.01) {
      let w = wxAt(p.xz);
      let base = w.y;
      if (p.y < base) {
        // the rain thickens toward the cell's heart over most of its radius (soft-sided shafts, no wall), and the
        // shaft tapers toward the ground (the heaviest rain falls from the heart); not virga, which never lands
        let tp = select(sat((base - p.y) * (1.0 / 2500.0)), 0.0, kind == 1);
        let sr = sstep(0.45 + 0.1 * tp, 0.96 + 0.01 * tp, wn);
        // falling streaks and shafts: curtains lean with the wind shear and wander with height (not vertical bars)
        let sh = p.xz + CLOUD_WIND * (base - p.y) * 0.35;
        let cur = sstep(-0.45, 0.45, vn(sh * (1.0 / 700.0) + vec2f(tm * 0.002, p.y * (1.0 / 1400.0)), 760u));
        // one jittered sample per long segment: keep the structure broad, or it turns into dither the upsample cannot
        // resolve (fine streaks are composite.wgsl rainNear's job)
        let stk = 0.78 + 0.22 * vn(vec2f((p.x + p.z * 0.7) * (1.0 / 160.0), (p.y + tm * fall * 6.0) * (1.0 / 900.0)), 761u);
        // virga evaporates on the way down; rain grows out of the base over 300 m (no hard top line)
        var fade = (sstep(base - 2600.0, base - 300.0, p.y) * 0.3 + 0.7) * sstep(base, base - 300.0, p.y);
        if (kind == 1) { fade = sstep(base - 900.0, base - 150.0, p.y); }
        // heavy rain: ~1-2 km visibility in the heart (extinction ~2e-3 per m), thinner between the curtains
        let dn = 0.0024 * sr * amt * (0.3 + 0.7 * cur) * stk * fade * select(1.0, 1.3, kind == 2);
        let a = 1.0 - exp(-dn * (t1 - t0));
        // the bow is scattered by every drop on the line of sight, the thin rain between the curtains too (over the
        // cell's whole wet footprint: the arc stays continuous, faint at the edges)
        let ab = 1.0 - exp(-0.0011 * mix(0.3, 1.0, sr) * sstep(0.12, 0.75, wn) * amt * (0.45 + 0.55 * cur) * fade * (t1 - t0));
        // sun on the drop: in the storm's own shadow where its ray toward the sun meets the storm at the base
        // (the squall field itself: smooth, no cloud-shadow-map texels hanging under the base as lit blocks); a low
        // sun gets under the base from the side and lights the shafts
        let xb = p.xz + L.xz * ((base - p.y) / ly);
        let sv = (1.0 - 0.97 * wxStorm(wxCellT(xb))) * sunUp;
        // sky light: under the tower the sky above is the storm, only the horizon sky under the base reaches the rain
        // (half the sphere for a snow shower or spores, low decks; under a tower ~5 km across and 1 km up only the
        // band within ~12 degrees of the horizon, a tenth of the sphere, and the dim ground in its shadow)
        var lit = mix(amb, hor * select(0.15, 0.45, kind >= 2), st) + sc * sv * ph;
        bw = max(bw, T * sv * (1.0 - exp(-ab * 12.0))); // (a bow only where the sun reaches the drops)
        if (kind == 3) { lit += rowv(S7).rgb * (0.4 + rowv(S7).w * 4.0); } // spores glow
        if (kind == 1) { lit *= vec3f(1.05, 0.92, 0.95); }                // virga takes the dust's tint
        acc += T * lit * alex * a; T *= 1.0 - a;
      }
    }
    t0 = t1;
  }
  // one bow per ray: as soon as there is rain on the line of sight it shows, evenly faint, not by its depth
  acc += sc * sunUp * bow * 0.35 * bw;
  // mm drops scatter half the light they intercept into the diffraction peak, within a degree of its path: a curtain
  // dims what is behind it by about half its optical depth by day, and not at all by night (no dark slashes over the
  // stars)
  let hide = mix(0.12, 0.6, sstep(-0.04, 0.15, L.y));
  return vec4f(acc, (1.0 - T) * hide);
}
