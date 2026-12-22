// composite.wgsl: water, cloud-sea slab and fog/cloud composite over the resolved opaque scene (sky.wgsl first).

@group(2) @binding(0) var sceneT: texture_2d<f32>;
@group(2) @binding(1) var distT: texture_2d<f32>;
@group(2) @binding(2) var cloudT: texture_2d<f32>;
@group(2) @binding(3) var linS: sampler;

@group(2) @binding(4) var cloudR: texture_2d<f32>;
@group(2) @binding(5) var cloudD: texture_2d<f32>;

// ---- clouds: depth-aware upsample of the half-res (1/3 in VR) cloud pass (front clouds + clouds in the mirror) ----
var<private> gRC: vec4f; // mirrored clouds for this pixel, read by reflectRay's sky branch
var<private> gJit: f32;  // per-pixel noise for reflectRay's start (set in the fragment entry)

struct CUp { front: vec4f, refl: vec4f }
// 3x3 low-res neighbourhood: a smooth Gaussian (it also averages out the march's ray and step jitter) times a depth
// weight that only rejects taps across a real silhouette (a jump in depth), not along smoothly receding ground or
// water, where the old per-texel weight degenerated to nearest-neighbour blocks
// wantR: the pixel is water (the fragment entry's water test), the only place the mirrored clouds are read; elsewhere
// their nine loads are skipped (the same picture)
fn cloudUp(pix: vec2f, dist: f32, wantR: bool) -> CUp {
  let hs = vec2i(textureDimensions(cloudT));
  let S = max(round(VW.size.x / f32(hs.x)), 1.0); // 2 (half res), 4 (quarter, quality=low) or 3 (VR)
  let ic = vec2i(floor(pix / S));
  var o: CUp;
  o.front = vec4f(0.0); o.refl = vec4f(0.0);
  var ws = 0.0; var wr = 0.0; var best = 1e9; var wbs = 0.0;
  var nf = vec4f(0.0); var nr = vec4f(0.0);
  // texels whose mirror march was skipped (a = -1, clouds.wgsl mirrorReuse): the front target at this pixel's mirrored
  // direction (flat mirror, as marched), bilinear, read once
  var nm = 0; var mf = vec4f(0.0); var um = vec2f(0.0);
  for (var k = 0; k < 9; k++) {
    let off = vec2i(k % 3 - 1, k / 3 - 1);
    let q = clamp(ic + off, vec2i(0), hs - 1);
    let dp = ((vec2f(q) + 0.5) * S - pix) / S;
    let wb = exp(-dot(dp, dp) * 0.9);
    let dq = textureLoad(cloudD, q, 0).x;
    let rel = abs(dq - dist) / max(min(dq, dist), 1.0);
    let wd = 1.0 - sstep(0.08, 0.45, rel);
    let w = wb * wd * wd;
    // the mirrored clouds hardly depend on how far the water is: along grazing water the depth of neighbouring
    // rows differs a lot, and the depth weight made the reflection nearest-neighbour blocky (Aurora Ice); only a
    // jump to land or sky rejects a tap here
    let wrf = wb * (1.0 - sstep(0.7, 3.0, rel)); wbs += wb;
    let cf = textureLoad(cloudT, q, 0);
    var cr = vec4f(0.0);
    if (wantR) {
      cr = textureLoad(cloudR, q, 0);
      if (cr.a < 0.0) {
        if (nm == 0) {
          let dv = viewRay(pix);
          um = clamp(viewPix(vec3f(dv.x, -dv.y, dv.z)).xy / (S * vec2f(hs)), vec2f(0.0), vec2f(1.0));
          mf = textureSampleLevel(cloudT, linS, um, 0.0);
        }
        nm++; cr = mf;
      }
    }
    o.front += cf * w; o.refl += cr * wrf; ws += w; wr += wrf;
    if (rel < best) { best = rel; nf = cf; nr = cr; }
  }
  if (ws < 0.01) { o.front = nf; } else { o.front /= ws; }
  if (wr < 0.01) { o.refl = nr; } else { o.refl /= wr; }
  // the mirrored clouds once more over a ring twice as wide (six bilinear taps, turned by a per-pixel hash so the
  // ring prints no pattern): a brine film or a ruffled lake never mirrors as sharply as glass, and a cloud's eroded
  // base, seen this far through the mirror, is finer than the cloud pass resolves (one 3x3 per pixel left it
  // mottled); only where some mirrored cloud is near and no tap of the 3x3 crossed a silhouette
  // (all nine taps from the front target: the ring round the mirrored pixel there; some: none, a seam texel)
  if (o.refl.a > 0.004 && wr > 0.97 * wbs && (nm == 0 || nm == 9)) {
    let uc = select(pix / (S * vec2f(hs)), um, nm == 9);
    let a0 = hf(i32(pix.x), i32(pix.y), 821u) * 1.0472;
    var r2 = vec4f(0.0);
    for (var k = 0; k < 6; k++) {
      let an = a0 + f32(k) * 1.0472;
      let ut = uc + vec2f(cos(an), sin(an)) * (1.8 / vec2f(hs));
      if (nm == 9) { r2 += textureSampleLevel(cloudT, linS, ut, 0.0); } else { r2 += textureSampleLevel(cloudR, linS, ut, 0.0); }
    }
    // (a mirror realm's march now runs on most of the front budget, clouds.wgsl fsC: its mirrored clouds are clean
    // enough to keep sharper, as the glassy brine film shows them)
    o.refl = mix(o.refl, r2 * (1.0 / 6.0), mix(0.6, 0.35, sstep(0.3, 0.5, rowv(W2).w)));
  }
  return o;
}

// screen-space sun shafts: radial march toward the sun over the open sky left by clouds and terrain
fn sunShafts(uv: vec2f, jit: f32) -> f32 {
  let L = FR.sun.xyz;
  if (L.y < -0.04) { return 0.0; }
  let cs = VW.vp * vec4f(L * 1000.0, 1.0);
  if (cs.w <= 0.0) { return 0.0; }
  let su = vec2f(cs.x / cs.w * 0.5 + 0.5, 0.5 - cs.y / cs.w * 0.5);
  var dl = su - uv;
  let len = length(dl * vec2f(VW.size.x * VW.size.w, 1.0));
  if (len > 1.4) { dl *= 1.4 / len; }
  let NS = 20;
  let st = dl / f32(NS);
  var p = uv + st * jit;
  var acc = 0.0; var wsum = 0.0; var dec = 1.0;
  for (var i = 0; i < NS; i++) {
    let q = clamp(p, vec2f(0.001), vec2f(0.999));
    let sky = sstep(30000.0, 55000.0, textureSampleLevel(distT, linS, q, 0.0).x);
    let cl = textureSampleLevel(cloudT, linS, q, 0.0).a;
    acc += sky * (1.0 - cl) * dec; wsum += dec;
    dec *= 0.95;
    p += st;
  }
  // with the sun well off the screen the march runs into the clamped border: what lies along the screen's edge
  // printed straight-sided panes into clear sky (a high sun over the Coral Atoll). Fade the shafts out there.
  let off = max(max(-su.x, su.x - 1.0), max(-su.y, su.y - 1.0));
  return acc / wsum * sstep(0.5, 0.1, off);
}

// ---- water ----
// slope variance of the wave octaves filtered out at this pixel: added to the sun-glint roughness, so the
// glitter path keeps its energy and width at distance instead of shrinking to a few aliased sparkles
var<private> WVAR: f32 = 0.0;

fn waveN(p: vec2f, amp: f32, foot: f32) -> vec3f {
  // band-limited: each octave fades out once its wavelength nears the pixel footprint (no moire)
  let tm = FR.time.x;
  var g = vec2f(0.0);
  var a = 1.0; var f = 0.06;
  var dir = vec2f(0.8, 0.6);
  var lost = 0.0;
  for (var i = 0; i < 7; i++) {
    let wl = 6.2832 / f;
    let bl = sstep(6.0 * foot, 2.0 * foot, wl);
    let ph = dot(p, dir) * f + tm * sqrt(9.8 * f);
    g += dir * cos(ph) * a * f * (1.0 - bl);
    let sa = a * f * 0.3 * amp;
    lost += sa * sa * 0.5 * bl;
    dir = vec2f(dir.x * -0.737 - dir.y * 0.676, dir.x * 0.676 - dir.y * 0.737);
    a *= 0.7; f *= 1.73;
  }
  let nb = sstep(0.5, 0.15, foot);
  let nd = vnoised(p * 0.9 + vec2f(tm * 0.4, tm * 0.25), 540u).yz * 0.06 * nb;
  lost += (0.06 * amp) * (0.06 * amp) * 0.3 * (1.0 - nb);
  WVAR = lost;
  g = (g * 0.3 + nd) * amp;
  return normalize(vec3f(-g.x, 1.0, -g.y));
}

// irregular salt polygons (same pattern as terrain.wgsl saltEdge): distance to the cell edge in cell units
fn saltEdgeW(xz: vec2f) -> f32 {
  let q = xz * (1.0 / 2.1);
  let g = floor(q);
  var d1 = 9.0; var d2 = 9.0;
  for (var j = -1; j <= 1; j++) {
    for (var i = -1; i <= 1; i++) {
      let ci = i32(g.x) + i; let cj = i32(g.y) + j;
      let pt = vec2f(f32(ci), f32(cj)) + 0.1 + 0.8 * vec2f(hf(ci, cj, 410u), hf(ci, cj, 411u));
      let d = length(q - pt);
      if (d < d1) { d2 = d1; d1 = d; } else if (d < d2) { d2 = d; }
    }
  }
  return (d2 - d1) * 0.5;
}

// march the height clipmaps along a reflected ray; returns hit colour or sky
fn reflectRay(P: vec3f, R: vec3f, rw: RWt, pix: f32) -> vec3f {
  // geometric steps (28 of them reach ~4 km; at 1.2x they ended at ~1.3 km, on a ragged line where a mountain stood
  // beyond) from a per-pixel jittered start (step shells become grain), then bisection between the last
  // miss and the first hit, so the reflected shore line is not a staircase of step shells
  var t = (1.0 + length(P - VW.cam.xyz) * 0.003) * (1.0 + 0.2 * gJit);
  var lv = clipLevel(P.xz, 0u, 8.0);
  var hit = false; var hp = vec3f(0.0);
  var tp = 0.0; var pen = 0.0;
  var nr = 1e9; var na = 0.0; var nb = 0.0; // closest miss: clearance as a share of its step, and the steps around it
  for (var i = 0; i < 28; i++) {
    let q = P + R * t;
    if (q.y > 1200.0) { break; }
    lv = clipLevel(q.xz, lv, 8.0);
    let h = clipH(lv, q.xz);
    if (q.y < h) { hit = true; pen = h - q.y; break; }
    let st = t * 0.25 + 1.0; let cl = (q.y - h) / st;
    if (cl < nr) { nr = cl; na = tp; nb = t + st; }
    tp = t;
    t = t + st;
  }
  // The jittered steps hop over a ridge top in some pixels and catch it in the next, and a first hit just inside it
  // reads as a graze: both printed white dots and a dithered edge on still water. So look again, finely, round the
  // closest miss, and take the depth of a hit from the deepest of a few taps past it.
  if (!hit && nr < 0.6) {
    var pt = na;
    for (var k = 1; k <= 6; k++) {
      let tm = mix(na, nb, f32(k) / 7.0); let q = P + R * tm;
      let dp = clipH(clipLevel(q.xz, lv, 8.0), q.xz) - q.y;
      if (dp > 0.0) { if (!hit) { hit = true; tp = pt; t = tm; } pen = max(pen, dp); }
      pt = tm;
    }
  } else if (hit) {
    for (var k = 1; k <= 3; k++) {
      let q = P + R * (tp + (t - tp) * (0.55 + 0.45 * f32(k))); // from inside the last step to one step past the hit
      pen = max(pen, clipH(clipLevel(q.xz, lv, 8.0), q.xz) - q.y);
    }
  }
  var cover = 0.0; // how much of the pixel the reflected land covers (soft at grazing silhouettes)
  if (hit) {
    var a = tp; var b = t;
    for (var k = 0; k < 5; k++) {
      let m = 0.5 * (a + b); let q = P + R * m;
      if (q.y < clipH(clipLevel(q.xz, lv, 8.0), q.xz)) { b = m; } else { a = m; }
    }
    t = b; hp = P + R * t;
    // a shallow first hit is a grazing silhouette: part land, part sky
    cover = sstep(0.0, max(0.015 * t * max(abs(R.y), 0.05), 0.4), pen);
  }
  var c = vec3f(0.0);
  if (cover < 1.0) {
    c = skyFull(R, pix);
    c = c * (1.0 - gRC.a) + gRC.rgb; // clouds in the mirror (marched by the cloud pass)
  }
  let skyC = c;
  if (hit) {
    // cheap terrain shade in the reflection
    let l = clipLevel(hp.xz, 0u, 8.0);
    let cd = clipS(l, hp.xz);
    let n = normalize(vec3f(-cd.y, 1.0, -cd.z));
    let rq = realmWeightsMap(hp.xz);
    let m0 = bf(rq, M0).rgb; let m1 = bf(rq, M1).rgb;
    let mb = clipMB(l, hp.xz); let ma = clipMA(l, hp.xz);
    var alb = mix(m0, m1, sstep(0.25, 0.5, 1.0 - n.y));
    let m4 = bf(rq, M4);
    let m2 = bf(rq, M2);
    // uplands (terrain.wgsl: a soft altitude blend towards the drier upland tone, not the raw M2 colour)
    alb = mix(alb, mix(alb, m2.rgb * 0.62, 0.3), sstep(m2.w - 140.0, m2.w + 90.0, hp.y));
    // Painted strata: rust and ochre beds
    alb = mix(alb, mix(vec3f(0.33, 0.07, 0.025), vec3f(0.5, 0.3, 0.12), 0.5 + 0.5 * sin(hp.y * 0.95)), m4.x * 0.8);
    // Mirror cones: dark volcanic rock
    alb = mix(alb, vec3f(0.034, 0.027, 0.026), sstep(0.15, 0.6, mb.z) * m4.y);
    // Stone Forest: limestone walls, green canopy on the tops
    alb = mix(alb, mix(m1, vec3f(0.09, 0.16, 0.05), sstep(-4.0, -1.0, hp.y - ma.y * 600.0) * step(0.002, ma.y)), m4.z);
    // Aurora Ice: cyan glacier ice, snow above, white bergs; the nunataks keep the dark rock
    let iceC = mix(vec3f(0.4, 0.64, 0.75), vec3f(0.86, 0.92, 0.98), sstep(110.0, 240.0, hp.y));
    alb = mix(alb, iceC, mb.w * m4.w);
    alb = mix(alb, vec3f(0.75, 0.88, 0.95), sstep(0.5, 0.6, mb.z) * m4.w);
    // Lumen: near-black indigo
    alb = mix(alb, vec3f(0.018, 0.014, 0.045), bf(rq, M5).x * 0.6);
    // Coral Atoll: the motus are white sand up to ~2 m, palms above (terrain.wgsl), not lawn
    alb = mix(alb, mix(bf(rq, M3).rgb, alb * 0.7, sstep(1.0, 2.2, hp.y)), bf(rq, M7).x);
    let KLr = keyLight(bf(rq, S0), bf(rq, S1), bf(rq, S8), FR.sun.w);
    let L = KLr.dir;
    let sc = KLr.col;
    let I = rowv(S3).w;
    let amb = mix(rowv(S3).rgb, rowv(S2).rgb, 0.55) * I * rowv(S6).x + rowv(S7).rgb * rowv(S7).w;
    // with the terrain's baked sun shadow and sky visibility (one fetch): unshadowed, a cliff in its own shade
    // mirrored as sunlit turf, and wave normals swapping it with the sky marbled shallow coves green and white
    let shd = clipSH(l, hp.xz);
    c = alb * (sc * max(dot(n, L), 0.0) * 0.8 * shd.x + amb * mix(0.45, 1.0, shd.y));
    let m6 = bf(rq, M6);
    c += m6.rgb * m6.w * (mb.y + mb.x + ma.w * 0.5) * 0.8;
    c = mix(skyC, applyFog(c, P, R, t), cover);
  }
  return c;
}

struct VO { @builtin(position) pos: vec4f }
@vertex fn vs(@builtin(vertex_index) i: u32) -> VO {
  var o: VO;
  let uv = vec2f(f32((i << 1u) & 2u), f32(i & 2u));
  o.pos = vec4f(uv * 2.0 - 1.0, 0.0, 1.0);
  return o;
}

@fragment fn fs(in: VO) -> @location(0) vec4f {
  let px = vec2i(in.pos.xy);
  let uv = in.pos.xy * VW.size.zw;
  let ndc = vec2f(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
  let d = viewRay(in.pos.xy);
  let ro = VW.cam.xyz;
  let pix = 2.0 * VW.fwd.w * VW.size.w;
  let jit = ign(in.pos.xy);
  var dist = textureLoad(distT, px, 0).x;
  let dist0 = dist;
  let isSky = dist > 50000.0;
  if (isSky) { dist = 1e9; }
  // water plane at sea level
  let waterOn = ro.y > 0.0 && d.y < 0.0 && (VW.cam.w == 0.0 || VW.cam.w >= 5.0) && !isOff(OFF_WATER);
  let tw = ro.y / -d.y;
  // r16float distance is quantised (0.5 m at 1 km): allow for it, or 4 cm of water flickers in and out
  let isWater = waterOn && tw < dist + max(0.6, dist * 0.0015);
  var cu = cloudUp(in.pos.xy, dist0, isWater);
  if (VW.cam.w == 9.0) { cu.front = vec4f(0.0); cu.refl = vec4f(0.0); } // dbg=9: no clouds
  gRC = cu.refl;
  gJit = ign(in.pos.xy + vec2f(31.0, 17.0));
  var col = textureLoad(sceneT, px, 0).rgb;

  var tEnd = dist;
  if (waterOn) {
    if (isWater) {
      tEnd = tw;
      let P = ro + d * tw;
      let rw = realmWeightsMap(P.xz);
      let rwd = driftWM(P.xz, rw); // water colour and surface drift with the skin (The Drift)
      let w0 = bf(rwd, W0); let w1 = bf(rwd, W1); let w2 = bf(rwd, W2);
      let foot = tw * pix / max(-d.y, 0.05);
      var n = waveN(P.xz, w0.w, foot);
      // splashes, wakes and ripples from living things (fx/lifefx.js; a zero stub until it is wired, see composite.js)
      let lf = lfWater(P.xz, FR.time.x);
      n = normalize(n + vec3f(-lf.x, 0.0, -lf.y));
      // the drone's own downwash: rings and chop under it, spray foam when it is low
      let dwr = dwWater(P.xz, FR.time.x, foot);
      n = normalize(n + vec3f(-dwr.x, 0.0, -dwr.y));
      // water depth from the height clipmap (r16 scene depth is too coarse for 4 cm of water)
      let depth = max(-heightAny(P.xz), 0.0);
      // surf (clip.wgsl): swell steepening and breaking toward exposed shores; per-realm strength from the foam row
      let surfAmt = min(bf(rw, G3).w * 1.6, 1.0);
      var surf = vec3f(0.0);
      if (depth < 18.0 && tw < 2500.0 && surfAmt > 0.01) {
        let sfr = shoreFrame(P.xz);
        surf = surfWave(P.xz, depth, sfr, surfAmt, FR.time.x);
        n = normalize(n + vec3f(-sfr.sea.x, 0.0, -sfr.sea.y) * surf.x);
      }
      // rain on the water: fine rings roughen the surface
      let rn = rainNow();
      if (rn > 0.01 && tw < 250.0) {
        let rr = vnoised(P.xz * 3.0 + vec2f(0.0, FR.time.x * 4.0), 568u).yz;
        n = normalize(n + vec3f(rr.x, 0.0, rr.y) * 0.12 * rn * sstep(250.0, 30.0, tw));
      }
      let V = -d;
      // Mirror Salt: raised polygon rims of salt just under the sheet, seen with a few cm of parallax;
      // the meniscus over each rim breaks the mirror slightly
      var saltRim = 0.0;
      if (w2.w > 0.45 && tw < 140.0) {
        let depth0 = 0.03;
        let off = d.xz / max(-d.y, 0.08) * depth0 * 0.75;
        let pr = P.xz + off;
        let ed = saltEdgeW(pr);
        let ew = max(0.035, foot * 0.6 / 2.1);
        saltRim = (1.0 - sstep(ew * 0.4, ew, ed)) * (0.035 / ew) * sstep(140.0, 40.0, tw);
        let e1 = saltEdgeW(pr + vec2f(0.05, 0.0)); let e2 = saltEdgeW(pr + vec2f(0.0, 0.05));
        let gr = vec2f(e1 - ed, e2 - ed) * (1.0 / 0.05);
        n = normalize(n + vec3f(gr.x, 0.0, gr.y) * saltRim * 0.05);
      }
      let ndv = max(dot(n, V), 0.0);
      let fr = 0.02 + 0.98 * pow(1.0 - ndv, 5.0);
      let refl = max(fr, w2.w * (1.0 - 0.3 * saltRim));
      var R = reflect(d, n);
      R.y = abs(R.y);
      var rc = reflectRay(P, R, rw, pix);
      // sun glitter: base roughness widened by the filtered wave slopes (a path under the sun, sparkles close up)
      let L = FR.sun.xyz;
      let hv = normalize(L + V);
      let r0 = max(w1.w, 0.02);
      let a2 = r0 * r0 * r0 * r0 + WVAR * 2.0;
      let nh = max(dot(n, hv), 0.0);
      let dd = nh * nh * (a2 - 1.0) + 1.0;
      rc += sunCol() * min(a2 / (PI * dd * dd) * 0.25, 60.0) * sstep(0.0, 0.05, L.y) * cloudShadow(P, L, rw);
      // refraction + absorption
      // never negative: within the distance quantisation margin the floor can sit just in front of the surface, and a
      // negative path made transmission > 1 and subtracted the scatter colour (magenta / cyan strokes along shores)
      let thick = max(min(dist - tw, depth / max(-d.y, 0.02)), 0.0);
      let ruv = clamp(uv + n.xz * 0.04 * min(depth, 4.0) / (1.0 + tw * 0.02), vec2f(0.0), vec2f(1.0));
      var under = textureSampleLevel(sceneT, linS, ruv, 0.0).rgb;
      let dist2 = textureSampleLevel(distT, linS, ruv, 0.0).x;
      // the shifted sample must be under this water too: in front of the surface, or far behind this pixel's floor
      // (land beyond the shore seen through clear deep water: green flecks), it falls back to the unshifted floor
      if (dist2 + max(0.6, dist2 * 0.0015) < tw || dist2 > dist + max(4.0, dist - tw)) { under = col; }
      if (isSky) { under = vec3f(0.0); }
      // Coral Atoll: the clear lagoon shows its floor: sand ripples (1.1 m) and moving caustics, fading with depth
      // and with the floor's pixel footprint (a real branch on the atoll weight)
      let wAt = bf(rw, M7).x;
      if (wAt > 0.01 && depth < 25.0 && tw < 400.0 && !isSky) {
        let Pf = P.xz + d.xz * thick;
        let fpF = foot + thick * pix;
        let ph = dot(Pf, vec2f(0.8, 0.6)) * (6.2832 / 1.1) + 3.0 * vn(Pf * (1.0 / 6.0), 491u);
        let rip = 0.14 * sin(ph) * sstep(0.6, 0.15, fpF);
        let tt = FR.time.x;
        let c1 = 1.0 - abs(vn(Pf * 0.55 + vec2f(tt * 0.21, tt * 0.13), 592u));
        let c2 = 1.0 - abs(vn(Pf * 0.7 - vec2f(tt * 0.17, -tt * 0.19), 593u));
        let cau = pow(c1 * c2, 6.0) * 2.2 * sstep(1.2, 0.3, fpF) * exp(-0.12 * depth) * sstep(0.0, 0.2, L.y);
        under *= 1.0 + (rip + cau) * wAt;
      }
      let path = min(thick, 400.0);
      let tr = exp(-w0.rgb * path);
      // the floor is lit through the water above it: the sun's path down is absorbed too (reds go first, so a
      // shallow sandy floor turns aqua and a deeper one blue-green instead of keeping its dry colour)
      let trDown = exp(-w0.rgb * min(depth / max(L.y, 0.25), 400.0));
      under *= trDown;
      let I = rowv(S3).w;
      // in-water scattering: lit by the sky dome and the sun (a lit body of water, not a black hole); the light
      // scattered back up leaves through the surface into a wider cone, so its radiance drops by 1 / n^2 (n = 1.33)
      let scat = w1.rgb * (mix(rowv(S3).rgb, rowv(S2).rgb, 0.5) * I * 1.1 + sunCol() * max(L.y, 0.0) * 0.6 + rowv(S7).rgb * rowv(S7).w) * 0.565;
      var wcol = under * tr + (scat + w2.rgb * 0.6) * (1.0 - tr);
      wcol = mix(wcol, vec3f(0.75, 0.73, 0.7) * (mix(rowv(S3).rgb, rowv(S2).rgb, 0.4) * I + sunCol() * max(L.y, 0.0) * 0.5), saltRim * 0.25);
      // foam at the shore
      let foamAmt = rowv(G3).w;
      let fz = sstep(1.2, 0.0, depth + 0.3 * vn(P.xz * 0.3 + vec2f(FR.time.x * 0.3, 0.0), 550u));
      let fn1 = sstep(0.1, 0.6, vn(P.xz * 1.7 + vec2f(0.0, FR.time.x * 0.5), 551u) * 0.5 + 0.5 * fz);
      // (on an atoll the reef flat is awash everywhere: shore foam only where it is nearly dry, the surf is the crest)
      let foam = max(max(fz * fn1 * foamAmt * bf(rw, G3).w * (1.0 - 0.85 * wAt), clamp(lf.z + dwr.z, 0.0, 1.0)), surf.y);
      wcol = mix(wcol, vec3f(0.8) * (sunCol() * 0.25 + mix(rowv(S3).rgb, rowv(S2).rgb, 0.5) * I), foam * 0.6);
      // Coral Atoll surf: a bright broken white band where the swell breaks on the algal ridge of the reef edge
      var crest = 0.0;
      if (wAt > 0.01) {
        let br = vn(P.xz * 0.11 + vec2f(FR.time.x * 0.35, 0.0), 594u) * 0.5 + 0.5 + 0.25 * vn(P.xz * 0.8 + vec2f(0.0, FR.time.x * 0.6), 595u);
        crest = wAt * sstep(0.34, 0.14, depth) * sstep(0.35, 0.7, br);
        wcol = mix(wcol, vec3f(0.95) * (sunCol() * 0.55 + mix(rowv(S3).rgb, rowv(S2).rgb, 0.5) * I), crest * 0.9);
      }
      col = mix(wcol, rc, refl * (1.0 - max(foam, crest)));
      if (VW.cam.w == 5.0) { col = rc; }
      if (VW.cam.w == 6.0) { col = wcol; }
      if (VW.cam.w == 7.0) { col = n * 0.5 + 0.5; }
          }
  }

  // cliff spray (clip.wgsl surfSpray): white bursts and drifting mist on exposed cliff feet and skerries
  if (!isSky && tEnd == dist && dist < 2500.0) {
    let P = ro + d * dist;
    if (P.y < 32.0 && P.y > -0.5) {
      let rw = realmWeightsMap(P.xz);
      let amt = min(bf(rw, G3).w * 1.6, 1.0);
      if (amt > 0.01) {
        let sp = surfSpray(P.xz, P.y, shoreFrame(P.xz), amt, FR.time.x);
        let I = rowv(S3).w;
        let sc = vec3f(0.9) * (sunCol() * max(FR.sun.y, 0.0) * 0.55 + mix(rowv(S3).rgb, rowv(S2).rgb, 0.5) * I);
        col = mix(col, sc, sp * 0.6);
      }
    }
  }
  // fog over the visible distance (sky gets it toward the horizon only)
  // under a squall the sky light is mostly gone too (the sun is in the cloud-shadow map): flat, dim light
  if (tEnd < 1e8 && !isOff(OFF_RAIN) && FR.wxp.w > 0.0) { let Pw = ro + d * tEnd; col *= 1.0 - 0.5 * wxStorm(wxCell(Pw.xz)); }
  if ((!isSky || tEnd < 1e8) && VW.cam.w != 8.0) { col = applyFog(col, ro, d, tEnd); }
  else if (VW.cam.w != 8.0) { col = rainFog(col, ro, d, 1e9); }
  // under the cloud sea: the sky light is mostly gone (sun is handled by cloudShadow in the terrain)
  let c1 = rowv(C1);
  if (c1.w > 0.01 && !isSky) {
    let P = ro + d * tEnd;
    let sb = rowv(C2).x / c1.w;
    let us = sstep(sb + 25.0, sb - 15.0, P.y) * c1.w;
    col *= mix(vec3f(1.0), vec3f(0.5, 0.56, 0.52), us);
  }
  // sky encounters drawn behind the clouds: a meteor, the other sky through the veil (sky programmer)
  if (isSky && VW.cam.w != 8.0) { col = encSky(col, d, pix); }
  // the other sky through the veil; far land takes it too, through its haze (no bright day rim on a night ridge)
  if (VW.cam.w != 8.0) {
    let wv = select(sstep(2500.0, 30000.0, tEnd) * 0.9, 1.0, isSky);
    if (wv > 0.0) { col = encVeil(col, select(normalize(vec3f(d.x, max(d.y, 0.0), d.z)), d, isSky), pix, wv); }
  }
  // a lightning channel under the cloud base, behind the clouds and rain in front of it
  if (FR.bolt.z > 0.0 && VW.cam.w != 8.0 && !isOff(OFF_RAIN)) { col = boltChannel(col, ro, d, tEnd, pix); }
  // volumetric clouds in front of whatever we hit (aerial perspective is already in them)
  col = col * (1.0 - cu.front.a) + cu.front.rgb;
  // the Brocken spectre on the cloud below: a glory round the drone's shadow
  if (VW.cam.w != 8.0) { col = encGlory(col, d, cu.front, pix); }
  // sun shafts: in-scattered sun along open lines of sight toward the sun, scaled by the air in front
  let mu = dot(d, FR.sun.xyz);
  let ph = hg(mu, 0.8) * 0.5;
  if (ph > 0.004 && VW.cam.w != 8.0) {
    let air = 1.0 - exp(-min(tEnd, 30000.0) * (rowv(F0).w * 3.0 + rowv(F1).w * 0.2));
    let sh = sunShafts(uv, jit);
    // the air's sunlit in-scatter is already in the fog and the sky; shafts are where it is missing: the shadows
    // of ridges and clouds cut darker rays into it (adding a lit-air glow on top doubled the glare round the sun)
    let shaft = sunCol() * ph * sstep(0.004, 0.03, ph) * air * rowv(F2).w * 0.35;
    col = max(col - shaft * (1.0 - sh), col * 0.4);
    // open sky round the sun keeps half the old glow: the aerosol aureole (and a lens's veiling glare) that the
    // LUT's clean air lacks; without it a low sun just off frame left the sky beside it flat
    if (isSky) { col += shaft * sh * 0.5; }
  }
  col = rainNear(col, d, pix);
  return vec4f(col, 1.0);
}

// ---- sky encounters (sky programmer, encounters.js 16, 21, 25; skyenc.js) ----
fn envOf(ph: vec4f) -> f32 { // 0..1: rising through the build-up, full at the peak, falling in the afterimage
  if (ph.x < 0.0) { return 0.0; }
  if (ph.x == 0.0) { return 0.1 * ph.y; }
  if (ph.x == 1.0) { return 0.1 + 0.9 * sstep(0.0, 1.0, ph.y); }
  if (ph.x == 2.0) { return 1.0; }
  return 1.0 - sstep(0.0, 1.0, ph.y);
}
// angle of d across (x) and along (y, from A) the great circle A -> B
fn arcCoord(d: vec3f, A: vec3f, B: vec3f) -> vec2f {
  let n = normalize(cross(A, B));
  let t = cross(n, A);
  return vec2f(asin(clamp(dot(d, n), -1.0, 1.0)), atan2(dot(d, t), dot(d, A)));
}
fn encSky(c0: vec3f, d: vec3f, pix: f32) -> vec3f {
  var c = c0;
  let unit = 0.9 * 8.3e-6; // a magnitude-0 star (sky.wgsl skyFull)
  // 16 meteor: a fireball crossing ~35 degrees high over the place it was set, green-white head, orange wake, a
  // flare as it breaks up, then a faint glowing train that drifts and fades
  let sm = lfSlot(16.0);
  if (sm >= 0) {
    let ph = lfPhase(sm);
    let a = LFX.enc[sm * 2]; let b = LFX.enc[sm * 2 + 1];
    let hz = normalize(vec2f(a.y - VW.cam.x, a.w - VW.cam.z) + vec2f(1e-4, 0.0));
    let sg = select(-1.0, 1.0, fract(b.z * 0.137) > 0.5);
    let az = atan2(hz.x, -hz.y);
    let A = dirAzEl(degrees(az) - 14.0 * sg, 52.0);
    let B = dirAzEl(degrees(az) + 22.0 * sg, 18.0);
    let ac = arcCoord(d, A, B);
    let L = acos(clamp(dot(A, B), -1.0, 1.0));
    // flight: from the end of the cue to the end of the peak (4 s), easing in
    let p = LFX.ph[sm];
    let u = clamp((ph.z - p.x) / max(p.z - p.x, 1e-3), 0.0, 1.0);
    let head = L * (u * (0.6 + 0.4 * u));
    let w = max(pix * 0.7, 2.5e-4);
    let gx = exp(-ac.x * ac.x / (2.0 * w * w));
    if (ph.x >= 1.0 && ph.x <= 2.0) {
      let flare = 1.0 + 5.0 * sstep(0.78, 0.92, u) * sstep(1.0, 0.94, u);
      let fl = 400.0 * flare * unit; // about magnitude -6.5, a fireball (brighter as it breaks up)
      let dh = ac.y - head;
      let r2 = ac.x * ac.x + dh * dh;
      // head: a point with a soft glow round it (the air it lights, and the lens)
      let hd = exp(-r2 / (2.0 * w * w)) / (2.0 * PI * w * w) + 0.15 * exp(-sqrt(r2) / (w * 5.0)) / (2.0 * PI * 25.0 * w * w);
      // wake: up to 9 degrees behind the head, tapering, about as much light as the head in all
      let tl = radians(9.0) * (0.3 + 0.7 * u);
      let wk = gx * sstep(-tl, 0.0, dh) * sstep(0.002, -0.001, dh) * pow(clamp(1.0 + dh / tl, 0.0, 1.0), 2.0) / (2.5066 * w);
      c += (vec3f(0.75, 1.0, 0.8) * hd + vec3f(1.0, 0.7, 0.4) * wk * 10.0) * fl * sstep(0.0, 0.08, u);
    }
    // the train: where the fireball flew, glowing faintly, widening and drifting with the high wind
    if (ph.x >= 2.0) {
      let age = max(ph.z - p.z, 0.0); // since the fireball went out
      let tw = max(w * 3.0 + age * 0.0008, 6e-4);
      let off = ac.x - age * 0.00025 - 0.0008 * sin(ac.y * 40.0 + age * 0.3);
      let tr = exp(-off * off / (2.0 * tw * tw)) * sstep(0.0, 0.02, ac.y) * sstep(head + 0.002, head - 0.03, ac.y);
      c += vec3f(0.5, 1.0, 0.75) * tr * 160.0 * unit / (2.5066 * tw) * exp(-age / 3.5) * select(0.0, 1.0, ph.x >= 2.0);
    }
  }
  return c;
}
fn encVeil(c0: vec3f, d: vec3f, pix: f32, wt: f32) -> vec3f {
  var c = c0;
  let unit = 0.9 * 8.3e-6; // a magnitude-0 star (sky.wgsl skyFull)
  // 25 both skies (the Drift): across the dome the day sky gives way to the other realm's night, a deep blue with its
  // stars, the Milky Way and an aurora, over some 50 degrees: no edge anywhere, the stars come out as the day fades
  let sv = lfSlot(25.0);
  if (sv >= 0) {
    let e = envOf(lfPhase(sv));
    let dv = lfDir(sv);
    let n = normalize(vec3f(dv.x, 0.0, dv.y));
    let ds = starFrame(d);
    let wob = 0.06 * vn(vec2f(atan2(d.x, d.z) * 1.5, d.y * 2.0 + FR.time.x * 0.05), 590u);
    let side = dot(d, n) + wob - (1.0 - e) * 1.4; // the other sky spreads in from one side as the event builds
    let m = sstep(-0.42, 0.42, side) * sstep(-0.02, 0.12, max(d.y, 0.0) + 0.02 * (1.0 - wt)) * wt;
    if (m > 0.0) {
      let day = luma(skyBase(vec3f(0.0, 1.0, 0.0)));
      // the other realm's night, lifted to read against this day (a window, not an exposure)
      var o = vec3f(0.012, 0.022, 0.065) * day * (1.6 - d.y) * 6.0;
      let k = day * 260.0;
      o += (stars(ds, pix, unit) + milkyWay(ds) * 1.5) * k / max(unit * 9e3, 1e-9) * 2e-5;
      o += aurora(d) * k * 0.0012;
      // the day light thins out first; the stars only show once it is mostly gone
      c = c * (1.0 - m) + o * m * m;
    }
  }
  return c;
}
// lightning (weather.js schedule, the dry-storm encounter walks it along a line): a jagged channel from the cloud base
// to the ground at the strike, three octaves of kinks and one short branch, a pixel wide or more, with a faint glow of
// lit air round it; the clouds' own flash is clouds.wgsl shade's job
fn boltLat(y: f32, seed: u32) -> f32 {
  var x = 0.0; var L = 420.0; var A = 170.0;
  for (var k = 0; k < 3; k++) {
    let g = y / L; let i = i32(floor(g)); let f = g - floor(g);
    x += (mix(hf(i, k, seed), hf(i + 1, k, seed), f) - 0.5) * 2.0 * A;
    L *= 0.3; A *= 0.28;
  }
  return x;
}
fn boltChannel(c0: vec3f, ro: vec3f, d: vec3f, tEnd: f32, pix: f32) -> vec3f {
  let hl = length(d.xz);
  if (hl < 1e-3) { return c0; }
  let h = d.xz / hl;
  let rel = FR.bolt.xy - ro.xz;
  let s = dot(rel, h);
  if (s < 50.0) { return c0; }
  let t = s / hl;
  if (t > tEnd) { return c0; } // behind the ground
  let y = ro.y + d.y * t;
  let base = max(rowv(C0).y, 600.0);
  if (y < -20.0 || y > base + 150.0) { return c0; }
  let e = h.x * rel.y - h.y * rel.x; // lateral offset of the ray from the strike (m)
  let seed = 960u + u32(abs(FR.bolt.x * 0.013 + FR.bolt.y * 0.029)) % 4096u;
  let w = max(pix * t * 0.7, 2.5);
  let dx = e - boltLat(base - y, seed);
  var core = exp(-dx * dx / (w * w)) * min(3.0 / w, 1.0);
  // a branch: leaves the channel a third of the way down and dies out over 700 m
  let yb = base * 0.66;
  if (y < yb && y > yb - 700.0) {
    let db = e - boltLat(base - yb, seed) - (yb - y) * 0.55 - boltLat(yb - y, seed + 7u) * 0.4;
    core += exp(-db * db / (w * w)) * min(2.0 / w, 1.0) * 0.5 * sstep(yb - 700.0, yb - 100.0, y);
  }
  core *= sstep(base + 150.0, base - 60.0, y) * sstep(-20.0, 10.0, y);
  let glow = exp(-abs(dx) / 90.0) * 0.04 * sstep(base + 150.0, base - 60.0, y);
  // as bright as a few times the day sky's zenith, never lost at night
  let I = max(luma(skyBase(vec3f(0.0, 1.0, 0.0))) * 8.0, 2.0) * FR.bolt.z;
  return c0 + vec3f(0.82, 0.86, 1.0) * I * (core + glow);
}

// 21 Brocken spectre: with the sun behind the drone and cloud below, the drone's shadow on the cloud (a dark, slightly
// blurred cross) sits in a glory: coloured rings 1-4 degrees round the antisolar point, red outside
fn encGlory(c0: vec3f, d: vec3f, cf: vec4f, pix: f32) -> vec3f {
  let sb = lfSlot(21.0);
  if (sb < 0 || cf.a < 0.05) { return c0; }
  let e = envOf(lfPhase(sb));
  let L = sunDirFrom(rowv(S0), 0.0);
  let th = acos(clamp(dot(d, -L), -1.0, 1.0));
  if (th > 0.12 || e <= 0.0) { return c0; }
  // the rings scale with wavelength (red widest); two orders, fading out
  let k = vec3f(1.0, 0.86, 0.72) * 0.021; // ring spacing, rad
  let q = th / k;
  var g = (0.5 + 0.5 * cos(q * 6.2832)) * exp(-q * 0.55) * smoothstep(vec3f(0.35), vec3f(0.9), q);
  g += vec3f(1.0) * exp(-th * th / 2e-5) * 0.8; // the bright heart behind the shadow
  // drone shadow: a cross of two arms on the diagonals of the view, softened by the sun's disc
  let up = vec3f(0.0, 1.0, 0.0);
  let ex = normalize(cross(-L, up)); let ey = cross(ex, -L);
  let pq = vec2f(dot(d, ex), dot(d, ey)) / 0.0045;
  let r1 = vec2f(pq.x + pq.y, pq.x - pq.y) * 0.7071;
  let arm = min(max(abs(r1.x) - 1.0, abs(r1.y) - 0.12), max(abs(r1.y) - 1.0, abs(r1.x) - 0.12));
  let body = length(pq) - 0.32;
  let sh = 1.0 - sstep(-0.1, 0.25, min(arm, body));
  let lit = cf.rgb / max(cf.a, 1e-3);
  var c = c0 + lit * g * 1.6 * e * cf.a;
  c = mix(c, c * 0.35, sh * e * cf.a);
  return c;
}

// ---- precipitation around the camera (sky programmer): three shells of drops at 1.5, 4 and 10 m, anchored in the
// world and falling; each drop is a streak along its velocity relative to the drone during a 1/60 s exposure, so
// flying fast slants and lengthens them like a real camera; snow falls slowly as soft flakes, spores drift ----
fn rainNear(col: vec3f, d: vec3f, pix: f32) -> vec3f {
  let amt = FR.sky.w;
  if (amt < 0.01 || isOff(OFF_RAIN)) { return col; }
  let kind = i32(FR.wx.w + 0.5);
  let hl = length(d.xz);
  if (hl < 0.08) { return col; }
  let hd = d.xz / hl;
  let tang = vec2f(-hd.y, hd.x);
  let fall = select(select(8.0, 1.1, kind == 2), 0.35, kind == 3);
  let rel = vec3f(0.0, -fall, 0.0) - FR.wx.xyz; // drop velocity seen from the drone
  let vu = dot(rel.xz, tang); let vv = rel.y;
  let sp = max(length(vec2f(vu, vv)), 0.3);
  let dir = vec2f(vu, vv) / sp;
  // drops and flakes are lit by the sky, the key light (flakes scatter the moon strongly: snow reads at night) and the
  // realm's night light (aurora)
  let s7 = rowv(S7);
  let lit = luma(mix(rowv(S3).rgb, rowv(S2).rgb, 0.5) * rowv(S3).w) * 0.9 + luma(sunCol()) * select(0.06, 0.3, kind == 2)
    + select(0.0, luma(s7.rgb) * s7.w * 0.8, kind == 2);
  var acc = 0.0;
  for (var k = 0; k < 3; k++) {
    let R = 1.5 * pow(2.6, f32(k));
    let t = R / hl;
    // cylinder coordinates around the camera: arc length and height (m), moving with the drops
    let ang = atan2(hd.y, hd.x);
    let uv = vec2f(ang * R, d.y * t) - vec2f(vu, vv) * FR.time.x;
    let cs = select(vec2f(0.22, 1.2), vec2f(0.3, 0.3), kind >= 2) * (0.6 + 0.4 * f32(k));
    let g = uv / cs;
    let ci = floor(g);
    let f = (g - ci) * cs;
    let ix = i32(ci.x); let iy = i32(ci.y);
    if (hf(ix, iy, 900u + u32(k)) > amt * 0.55) { continue; }
    let c = vec2f(hf(ix, iy, 903u), hf(ix, iy, 906u)) * cs * vec2f(0.8, 0.6) + cs * vec2f(0.1, 0.2);
    // streak: a segment along the relative motion, as long as the motion during the exposure
    let len = select(sp / 60.0, 0.012, kind >= 2);
    let q = f - c;
    let along = clamp(dot(q, dir), -len * 0.5, len * 0.5);
    let dist = length(q - dir * along);
    let wpx = pix * t;                                // one pixel at this shell
    let wid = max(select(0.0012, 0.006, kind >= 2), wpx * 0.7);
    let core = exp(-(dist * dist) / (wid * wid));
    // thin or far drops cover less than a pixel: keep their energy, not their width
    acc += core * min(select(0.0012, 0.006, kind >= 2) / wid, 1.0) * select(0.5, 0.9, kind >= 2) * (1.0 - 0.25 * f32(k));
  }
  acc = min(acc, 1.0) * sstep(0.0, 0.3, amt);
  var tint = vec3f(1.0);
  if (kind == 3) { tint = rowv(S7).rgb / max(luma(rowv(S7).rgb), 1e-3) * 1.5; }
  // against a background brighter than the drops (open sky, sunlit snow) they read as grey streaks, darker than it:
  // with the same blend they all but vanished there
  let tg = vec3f(lit) * tint * select(1.0, 1.4, kind == 2);
  let bright = sstep(1.2, 3.0, luma(col) / max(luma(tg), 1e-6));
  return mix(col, mix(tg, col * 0.6, bright), acc * mix(0.35, 0.6, bright));
}
