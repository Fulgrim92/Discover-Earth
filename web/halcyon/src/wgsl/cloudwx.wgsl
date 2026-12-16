// cloudwx.wgsl: per-frame weather window for the clouds (needs clip.wgsl for the orographic term).
fn sat(x: f32) -> f32 { return clamp(x, 0.0, 1.0); }
// ---- weather window (every frame): the shared coverage field with realm-blended layer parameters ----
@group(2) @binding(0) var outWx: texture_storage_2d<rgba16float, write>;
@group(2) @binding(1) var outWy: texture_storage_2d<rgba16float, write>;
@group(2) @binding(2) var<uniform> CW: CloudU;
@group(2) @binding(3) var<uniform> WR: WxR; // the cells to evaluate this dispatch (common.wgsl WxR, fx/clouds.js)
@group(2) @binding(4) var outWz: texture_storage_2d<rgba16float, write>; // the squall field (clouds.wgsl wxCellT)

@compute @workgroup_size(8, 8) fn csWeather(@builtin(global_invocation_id) g: vec3u) {
  if (f32(g.x) >= WR.a.z || f32(g.y) >= WR.a.w) { return; }
  let N = i32(CW.win.w);
  // world cell -> its window texel (the same position the untiled window used) and its texel in the torus
  let c = vec2i(WR.a.xy) + vec2i(i32(g.x), i32(g.y) * i32(WR.b.x));
  let q = c - vec2i(WR.b.yz);
  let id = vec2u(wxTorus(c, N));
  let xz = CW.win.xy + (vec2f(q) + 0.5) * CW.win.z;
  let rw = realmWeights(xz);
  let c0 = bf(rw, C0); let c1 = bf(rw, C1); let c2 = bf(rw, C2); let c3 = bf(rw, C3);
  let f = cloudFieldC(xz, c3);
  var cov = cloudCov(f, c0.x);
  // weather cells (common.wgsl wxCell): clear sky thins the realm's cover, a squall closes it and towers up
  let wn = wxCell(xz);
  let wst = select(wxStorm(wn), 0.0, isOff(OFF_RAIN));
  cov *= 1.0 - 0.75 * wxClear(wn);
  // cumulus grow taller the further the field is above the threshold: separate towers instead of one slab
  let tower = sat(0.2 + 2.2 * (f - (1.0 - c0.x)));
  // a squall towers (cumulonimbus) from a lower base
  // (a snow shower in the polar night is a low convective deck, not a 5 km tower: a third of the height)
  var tk = 0.0;
  for (var i = 0; i < 4; i++) { if (rw.id[i] >= 0) { tk += rw.w[i] * select(1.0, 0.33, wxKind(rw.id[i]) == 2); } }
  let top = max(c0.y + (c0.z - c0.y) * mix(1.0, tower, c3.y), c0.y + wst * 5200.0 * tk);
  let base = c0.y - wst * 100.0; // (a little lower: 250 m put the Fjords' 420 m base into every hill as a brown sheet)
  // orographic lift: cloud gathers on the high ground (the Fjords' low cloud snags on the peaks)
  let h = heightAny(xz);
  cov = max(cov, sstep(c0.y + 60.0, c0.y + 420.0, h) * sstep(0.3, 0.62, cloudField(xz * 1.9 + 900.0, 1.0)) * sstep(0.05, 0.35, c0.x));
  // each realm owns its sky: clouds of realms the camera is not in are thinned (borders blend smoothly because
  // both weight sets do), so the next realm still shows on the horizon without crowding this one
  var own = 0.0;
  for (var a = 0; a < 4; a++) {
    for (var b = 0; b < 4; b++) {
      if (rw.id[b] >= 0 && f32(rw.id[b]) == CW.camId[a]) { own += CW.camW[a] * rw.w[b]; }
    }
  }
  // under a moonlit night sky (Aurora Ice) the neighbours' day clouds would read as cut-outs: drop them
  let c5 = FR.row[S5];
  let moonR = sstep(0.5, 0.9, c5.w) * (1.0 - sstep(0.01, 0.2, c5.z));
  cov *= mix(mix(0.3, 0.0, moonR), 1.0, own);
  // squalls close the sky in any realm (also on the horizon), denser so the base is dark
  // the cell's edge is eroded by the cloud field (towers and gaps), its core is closed
  let fe = f; // the realm field already evaluated here (a second cloudField per texel cost 0.3 ms)
  // (separate cells round the storm, ~0.6 at most: at 0.7-1 they merged into one solid low deck that ran through the
  // hills; the tower itself, clouds.wgsl densMain, closes the sky over the cell's heart)
  cov = max(cov, sstep(0.05, 0.35, wst * 1.25 - 0.75 * (1.0 - fe)) * mix(0.4, 0.62, fe));
  textureStore(outWx, id.xy, vec4f(cov, base, max(top, base + 60.0), c0.w * (1.0 + 1.6 * wst)));
  textureStore(outWz, id.xy, vec4f(wn, 0.0, 0.0, 0.0));
  // the sea's own top and density are normalised by its weight, so the layer does not sag at realm borders
  let sw = max(c1.w, 1e-3);
  // ... but it thins out across the Drift band (weight squared): a neighbour's sea no longer lies as a grey fog band
  // on the horizon of the realm next door (Coral Atoll looking toward the Stone Forest)
  let sea = c1.w * c1.w * seaCov(xz) * (c2.z / sw);
  // a squall is cumulonimbus in any realm: cumulus type (a stratus deck's flat lens stacked into pancakes)
  textureStore(outWy, id.xy, vec4f(max(c3.y, wst), c3.z, sea, select(0.0, c2.y / sw, c1.w > 1e-3)));
}

