// fx/terrain.js: one grid mesh per clip level, ring-shaped (hole where the finer level sits), CDLOD geomorph in
// the vertex shader, skirts on the outer edge. No vertex buffers: grid coordinates come from the vertex index.
import { G, H, shader, pipeline, bindGroup, buffer, FO, tsBoth, TS_TSHADE } from '../gpu.js';
import { recordCost } from '../perf.js';
import { LEVELS, T0, clip } from './clipmap.js';
import { scans } from './scans.js';
import CLIP from '../wgsl/clip.wgsl';
import TERRAIN from '../wgsl/terrain.wgsl';
import SKY from '../wgsl/sky.wgsl';

let pTerrain, pSky, pShade, bglShade, bgShade, shadeDesc;
// shading work instrumentation (URL tcost=1; bench and play only, it allocates): fsShade adds each pixel's gCost
// (terrain.wgsl: estimated work in 2D value-noise units) into TCS[0], counts terrain pixels in TCS[1], and keeps the
// largest cost of each 8x8 tile in TCS[2 + tile]: a GPU runs a 64-pixel wave through every branch any of its pixels
// takes, so the tile maximum is what the wave pays. Read back after the frame into perf.recordCost.
const TC_TILES = 1 << 18; // tiles: 2048x1280 at 8x8, or 640x360 emulating 1080p with fph=1080 (1x1 tiles at 320x180)
let tcOn = false, tcBuf = null;
const tcRead = [], tcFrame = new Int32Array(3), tcSize = new Float64Array(6), tcState = new Uint8Array(3); // 0 free, 1 copied, 2 mapping
// (with fph=<rows> a pixel stands for a block of a fph-row frame: the tile shrinks to keep 8x8 of those pixels)
const TC_INJECT = 'atomicAdd(&TCS[0],u32(gCost*16.0));atomicAdd(&TCS[1],1u);' +
  'let tcz=max(1u,u32(round(8.0*VW.skew.z)));let tct=vec2u(fpos.xy)/tcz;' +
  'atomicMax(&TCS[2u+tct.y*((u32(VW.size.x)+tcz-1u)/tcz)+tct.x],u32(gCost*16.0));';
const ib = [], ibCount = new Uint32Array(10);
const variant = new Uint8Array(LEVELS);
let GQ = 224, K = 2;

function buildIndices(Gq, hole, dx, dz) {
  const W = Gq + 3;
  const lo = Gq / 4, hi = (3 * Gq) / 4;
  const out = [];
  for (let qz = -1; qz <= Gq; qz++) {
    for (let qx = -1; qx <= Gq; qx++) {
      if (hole && qx >= lo + dx && qx < hi + dx && qz >= lo + dz && qz < hi + dz) continue;
      const a = (qz + 1) * W + (qx + 1), b = a + 1, c = a + W, d = c + 1;
      if (((qx + qz) & 1) === 0) out.push(a, c, b, b, c, d); else out.push(a, c, d, a, d, b);
    }
  }
  return new Uint32Array(out);
}

export function init(ctx) {
  const d = G.device;
  if (ctx.quality === 0 || (ctx.off & 524288)) { GQ = 112; K = 4; } // low quality, or off=tgrid
  ctx.frame[FO.misc] = LEVELS; ctx.frame[FO.misc + 1] = GQ; ctx.frame[FO.misc + 2] = K;
  for (let v = 0; v < 10; v++) {
    const arr = v === 9 ? buildIndices(GQ, false, 0, 0) : buildIndices(GQ, true, (v % 3) - 1, ((v / 3) | 0) - 1);
    const b = d.createBuffer({ size: arr.byteLength, usage: GPUBufferUsage.INDEX, mappedAtCreation: true });
    new Uint32Array(b.getMappedRange()).set(arr); b.unmap();
    ib[v] = b; ibCount[v] = arr.length;
  }
  const targets = [{ format: 'rgba16float' }, { format: 'rg16float' }];
  const ms = ctx.msaa > 1;
  tcOn = new URLSearchParams(location.search).get('tcost') === '1';
  let tsrc = TERRAIN;
  if (tcOn) {
    const re = /return vec4f\(c, ?0\.0\);/;
    if (!re.test(tsrc)) throw new Error('terrain.wgsl: fsShade return not found (tcost=1)');
    tsrc = tsrc.replace(re, TC_INJECT + 'return vec4f(c,0.0);') + '\n@group(2) @binding(6) var<storage, read_write> TCS: array<atomic<u32>>;\n';
    tcBuf = buffer((2 + TC_TILES) * 4, GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC | GPUBufferUsage.COPY_DST, 'tcost');
    for (let i = 0; i < 3; i++) tcRead[i] = buffer((2 + TC_TILES) * 4, GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST, 'tcostRead' + i);
  }
  // trg=<realm ids> (bench experiment, terrain.wgsl TRG): the shade pipeline compiled for those realms only. Without
  // it TRG is a plain const, so the play build carries no pipeline-overridable constant at all
  const trgQ = new URLSearchParams(location.search).get('trg');
  if (!trgQ) tsrc = tsrc.replace(/override TRG\b/, 'const TRG');
  if (new URLSearchParams(location.search).get('scan') === '0') tsrc = tsrc.replace(/const SCAN: ?bool ?= ?true/, 'const SCAN: bool=false');
  const src = ms ? tsrc : tsrc.replace('texture_multisampled_2d<f32>', 'texture_2d<f32>')
    .replace('texture_depth_multisampled_2d', 'texture_depth_2d').replace('const TNS: i32 = 4;', 'const TNS: i32 = 1;');
  const mod = shader(CLIP + src, 'terrain');
  pTerrain = pipeline({ label: 'terrain', module: mod, layouts: [ctx.bgl0, clip.bgl], targets, samples: ctx.msaa,
    depth: { format: 'depth32float', depthWriteEnabled: true, depthCompare: 'greater' } });
  // deferred terrain shading (terrain.wgsl fsShade): adds terrain colour x coverage into the resolved scene
  const vis = GPUShaderStage.FRAGMENT;
  bglShade = d.createBindGroupLayout({ label: 'terrain shade', entries: [
    { binding: 0, visibility: vis, texture: { sampleType: 'unfilterable-float', viewDimension: '2d', multisampled: ms } },
    { binding: 1, visibility: vis, texture: { sampleType: 'depth', viewDimension: '2d', multisampled: ms } },
    // the baked macro material (clipmap.js, terrain.wgsl matFetch)
    ...[2, 3, 4, 5].map((b) => ({ binding: b, visibility: vis, texture: { sampleType: 'float', viewDimension: '2d-array' } })),
    { binding: 7, visibility: vis, texture: { sampleType: 'float', viewDimension: '2d-array' } }, // scans.js
    { binding: 8, visibility: vis, sampler: {} },
    ...(tcOn ? [{ binding: 6, visibility: vis, buffer: { type: 'storage' } }] : [])] });
  const add = { color: { srcFactor: 'one', dstFactor: 'one', operation: 'add' }, alpha: { srcFactor: 'zero', dstFactor: 'one', operation: 'add' } };
  let trgMask = 0xffffffff;
  if (trgQ) { trgMask = 0; for (const r of trgQ.split(',')) trgMask |= 1 << (+r); trgMask >>>= 0; }
  pShade = pipeline({ label: 'terrain shade', module: mod, vs: 'vsFull', fs: 'fsShade', layouts: [ctx.bgl0, clip.bgl, bglShade],
    targets: [{ format: 'rgba16float', blend: add }], constants: trgQ ? { TRG: trgMask } : undefined });
  // the material bake (terrain.wgsl fsMatBake, encoded by clipmap.js bakeLevel): the same source with matFetch
  // stubbed out, since that pass writes the textures matFetch reads
  const a = src.indexOf(';', src.indexOf('MAT_FETCH_BEGIN')) + 1, b = src.lastIndexOf('const', src.indexOf('MAT_FETCH_END'));
  if (a <= 0 || b < a) throw new Error('terrain.wgsl: MAT_FETCH markers missing');
  const bsrc = src.slice(0, a) + 'fn matFetch(l: u32, e: f32, xz: vec2f) -> MatS { var m: MatS; return m; }\n' + src.slice(b);
  // (its group 2 is empty: no scans there either, the noise detail is what bakes)
  const sa = bsrc.indexOf(';', bsrc.indexOf('SCAN_BEGIN')) + 1, sb = bsrc.lastIndexOf('const', bsrc.indexOf('SCAN_END'));
  if (sa <= 0 || sb < sa) throw new Error('terrain.wgsl: SCAN markers missing');
  const bsrc2 = bsrc.slice(0, sa) + 'const SCAN: bool=false;fn scanTap(l: i32, uv: vec2f, lod: f32) -> vec3f { return vec3f(0.0); }\n' + bsrc.slice(sb);
  const bmod = shader(CLIP + bsrc2, 'terrain material bake');
  const empty = d.createBindGroupLayout({ label: 'empty', entries: [] });
  const bglMat = d.createBindGroupLayout({ label: 'material bake', entries: [{ binding: 0, visibility: vis, buffer: { type: 'uniform' } }] });
  // (only when the baked path is on: off=tlive, the default until tbake=1, skips the bake pass entirely)
  if (!(ctx.off & 8388608)) clip.pMat = pipeline({ label: 'material bake', module: bmod, vs: 'vsMat', fs: 'fsMatBake', layouts: [ctx.bgl0, clip.bgl, empty, bglMat],
    targets: clip.matFormats.map((format) => ({ format })) });
  clip.matEmpty = d.createBindGroup({ layout: empty, entries: [] });
  for (let i = 0; i < LEVELS; i++) clip.matBG[i] = bindGroup(bglMat, [clip.bakeBuf[i]]);
  const smod = shader(SKY, 'sky');
  pSky = pipeline({ label: 'sky', module: smod, vs: 'vsSky', fs: 'fsSky', layouts: [ctx.bgl0], targets, samples: ctx.msaa,
    depth: { format: 'depth32float', depthWriteEnabled: false, depthCompare: 'greater-equal' } });
}

// Weather for the ground and water (DESIGN 12): [0] rain intensity 0..1 (set by the weather system; a stub fed from
// the rain= URL parameter until sky-clouds' rain field arrives), [1] ground wetness 0..1, integrated here: soaks in
// over about a minute of rain and dries over about ten minutes. Shaders read them as FR.mc[0].w and FR.mc[1].w.
export const weather = new Float32Array(2);
const WET_IN = 1 / 60, WET_OUT = 1 / 600;

// per frame: snap mesh centres, pick the ring variant for each level
export function setup(ctx, camX, camZ) {
  const dt = Math.min(ctx.frame[FO.time + 1], 0.1);
  weather[1] += dt * (weather[0] * (1 - weather[1]) * WET_IN - (1 - weather[0]) * weather[1] * WET_OUT);
  weather[1] = weather[1] < 0 ? 0 : weather[1] > 1 ? 1 : weather[1];
  for (let i = 0; i < LEVELS; i++) {
    const s = K * T0 * (1 << i);
    const o = FO.mc + i * 4;
    ctx.frame[o] = Math.round(camX / (2 * s)) * 2 * s;
    ctx.frame[o + 1] = Math.round(camZ / (2 * s)) * 2 * s;
    ctx.frame[o + 2] = s;
  }
  ctx.frame[FO.mc + 3] = weather[0]; ctx.frame[FO.mc + 7] = weather[1];
  variant[0] = 9;
  for (let i = 1; i < LEVELS; i++) {
    const s = K * T0 * (1 << i);
    const a = FO.mc + (i - 1) * 4, b = FO.mc + i * 4;
    let dx = Math.round((ctx.frame[a] - ctx.frame[b]) / s), dz = Math.round((ctx.frame[a + 1] - ctx.frame[b + 1]) / s);
    dx = dx < -1 ? -1 : dx > 1 ? 1 : dx; dz = dz < -1 ? -1 : dz > 1 ? 1 : dz;
    variant[i] = (dx + 1) + (dz + 1) * 3;
  }
}

// (re)bind to the view targets: the opaque pass's dist target (MSAA when on) and depth, and the resolved scene
export function bind(ctx, t) {
  const e = [t.distSV, t.depthSV, ...clip.matViews].map((resource, binding) => ({ binding, resource }));
  e.push({ binding: 7, resource: scans.view }, { binding: 8, resource: scans.sampler });
  if (tcOn) e.push({ binding: 6, resource: { buffer: tcBuf } });
  bgShade = G.device.createBindGroup({ layout: bglShade, entries: e });
  tcSize[0] = t.w; tcSize[1] = t.h;
  shadeDesc = { colorAttachments: [{ view: t.sceneV, loadOp: 'load', storeOp: 'store' }], timestampWrites: tsBoth(TS_TSHADE) };
}

// the deferred terrain shading pass, right after the opaque pass
export function shade(ctx, enc, view) {
  const tc = tcOn && view === ctx.views[0];
  if (tc) enc.clearBuffer(tcBuf);
  const p = enc.beginRenderPass(shadeDesc);
  p.setPipeline(pShade);
  p.setBindGroup(0, view.bg0); p.setBindGroup(1, clip.bg); p.setBindGroup(2, bgShade);
  p.draw(3); p.end();
  if (tc) {
    for (let i = 0; i < 3; i++) {
      if (tcState[i] !== 0) continue;
      enc.copyBufferToBuffer(tcBuf, 0, tcRead[i], 0, (2 + TC_TILES) * 4);
      tcState[i] = 1; tcFrame[i] = ctx.frame[FO.time + 2] | 0; tcSize[2 + i] = tcSize[0] * 65536 + tcSize[1];
      break;
    }
  }
}

// after the frame's submit (main.js, tcost=1 only): map the copies and record the work estimate of their frames
export function afterSubmit() {
  if (!tcOn) return;
  for (let i = 0; i < 3; i++) {
    if (tcState[i] !== 1) continue;
    tcState[i] = 2;
    const b = tcRead[i], f = tcFrame[i], w = Math.floor(tcSize[2 + i] / 65536), h = tcSize[2 + i] % 65536;
    b.mapAsync(GPUMapMode.READ).then(() => {
      const a = new Uint32Array(b.getMappedRange());
      const fph = +(new URLSearchParams(location.search).get('fph') || 0);
      const z = Math.max(1, Math.round(8 * (fph > 0 ? h / fph : 1))); // terrain.wgsl tcz
      const tw = Math.ceil(w / z), th = Math.ceil(h / z);
      let wave = 0;
      for (let y = 0; y < th; y++) for (let x = 0; x < tw; x++) wave += a[2 + y * tw + x];
      const px = w * h;
      recordCost(f, a[0] / 16 / px, wave * z * z / 16 / px, a[1] / px);
      H.tcost = { frame: f, idealPerPx: a[0] / 16 / px, wavePerPx: wave * z * z / 16 / px, terrainShare: a[1] / px }; // shots: tools/tcost.mjs --work
      b.unmap(); tcState[i] = 0;
    }, () => { tcState[i] = 0; });
  }
}

export function draw(ctx, pass, view) {
  pass.setPipeline(pTerrain);
  pass.setBindGroup(0, view.bg0);
  pass.setBindGroup(1, clip.bg);
  const nl = ctx.off & 65536 ? 5 : LEVELS; // off=tgeo
  for (let i = 0; i < nl; i++) {
    const v = variant[i];
    pass.setIndexBuffer(ib[v], 'uint32');
    pass.drawIndexed(ibCount[v], 1, 0, 0, i);
  }
  pass.setPipeline(pSky);
  pass.draw(3);
}
