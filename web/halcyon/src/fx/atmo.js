// fx/atmo.js: the physical sky, baked per frame (wgsl/atmo.wgsl) from the camera's blended realm row: a
// transmittance LUT and the sky-view LUT every shader reads through group 0 (common.wgsl atmoT / atmoS).
// Cost: 64x32x16 + 256x128x24 samples, two small dispatches (well under 0.1 ms on the reference GPU).
// Zero per-frame allocations: descriptors and bind groups are built once.
import { G, fail, shader, tex, buffer, tsBoth, TS_ATMO } from '../gpu.js';
import ATMO from '../wgsl/atmo.wgsl';

export const atmo = { view: null, sampler: null, csm: null };
// cloud-shadow map: CSM_N^2 texels of CSM_T m, top-down, centred on the camera (common.wgsl cloudShadowF)
const CSM_N = 512, CSM_T = 48;
let pC, bgF2;
const TW = 64, TH = 32, SW = 256, SH = 129;
let pT, pS, bgF, bgT, bgS, auBuf;
const AU = new Float32Array(4);

let CTX = null, SO = 0, FL = 0, OFFB = 0, CO = 0, baked = false;
// the map is toroidal (common.wgsl csmS): origin in texels last frame, row phase, valid; up to 3 rectangles of cells
// a frame (a quarter of the rows: the field drifts ~0.3 m in 4 frames, texels are 48 m; plus the strips the window
// moved onto), each in a 256-byte slot of srBuf with its own bind group
const MO = new Int32Array(4), SRR = new Float32Array(3 * 64), NSR = new Int32Array(1);
let srBuf, bgCR = [];
const FULL = new URLSearchParams(location.search).get('wxfull') === '1' ? 1 : 0; // A/B: the whole map every frame
// sunOfs: FO.sun in the frame uniforms (FR.sun.w is the drift); flagsOfs: FO.flags (yzw: the cloud-shadow map's
// origin and texel size); offBit: OFF_ATMO; realmBuf: the realm table (the shadow map blends realms); csmoOfs:
// FO.csmo (xy: the map origin's place in its torus as a uv shift)
export function init(ctx, sunOfs, flagsOfs, offBit, realmBuf, csmoOfs) {
  BDESC.timestampWrites = tsBoth(TS_ATMO); // perf timer (terrain-art: every pass in a frame is timed)
  CTX = ctx; SO = sunOfs; FL = flagsOfs; OFFB = offBit; CO = csmoOfs;
  const d = G.device;
  const U = GPUTextureUsage;
  const trans = tex(TW, TH, 'rgba16float', U.STORAGE_BINDING | U.TEXTURE_BINDING, { label: 'atmoTrans' });
  const sky = tex(SW, SH, 'rgba16float', U.STORAGE_BINDING | U.TEXTURE_BINDING, { label: 'atmoSky' });
  atmo.view = sky.createView();
  // repeats in v too: the cloud-shadow map is toroidal (common.wgsl csmS); the sky LUT's v never leaves its texel
  // centres 0.5 .. 127.5 (sky.wgsl atmoUV), so it reads the same as with clamp-to-edge
  atmo.sampler = d.createSampler({ magFilter: 'linear', minFilter: 'linear', addressModeU: 'repeat', addressModeV: 'repeat' });
  const clampS = d.createSampler({ magFilter: 'linear', minFilter: 'linear', addressModeU: 'clamp-to-edge', addressModeV: 'clamp-to-edge' });
  auBuf = buffer(16, GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST, 'atmoU');
  const C = GPUShaderStage.COMPUTE;
  const st = (b) => ({ binding: b, visibility: C, storageTexture: { access: 'write-only', format: 'rgba16float', viewDimension: '2d' } });
  const lF = d.createBindGroupLayout({ label: 'atmoF', entries: [{ binding: 0, visibility: C, buffer: { type: 'uniform' } }] });
  const lT = d.createBindGroupLayout({ label: 'atmoT', entries: [st(0), { binding: 3, visibility: C, buffer: { type: 'uniform' } }] });
  const lS = d.createBindGroupLayout({ label: 'atmoS', entries: [st(1),
    { binding: 2, visibility: C, texture: { sampleType: 'float', viewDimension: '2d' } },
    { binding: 3, visibility: C, buffer: { type: 'uniform' } },
    { binding: 4, visibility: C, sampler: { type: 'filtering' } }] });
  bgF = d.createBindGroup({ layout: lF, entries: [{ binding: 0, resource: { buffer: ctx.frameBuf } }] });
  bgT = d.createBindGroup({ layout: lT, entries: [{ binding: 0, resource: trans.createView() }, { binding: 3, resource: { buffer: auBuf } }] });
  bgS = d.createBindGroup({ layout: lS, entries: [{ binding: 1, resource: atmo.view }, { binding: 2, resource: trans.createView() },
    { binding: 3, resource: { buffer: auBuf } }, { binding: 4, resource: clampS }] });
  const mod = shader(ATMO, 'atmo');
  const cp = (l, entry) => {
    d.pushErrorScope('validation');
    const p = d.createComputePipeline({ label: entry, layout: d.createPipelineLayout({ bindGroupLayouts: [lF, l] }), compute: { module: mod, entryPoint: entry } });
    d.popErrorScope().then((e) => { if (e) fail('pipeline ' + entry + ': ' + e.message); });
    return p;
  };
  pT = cp(lT, 'csTrans'); pS = cp(lS, 'csSky');
  // cloud-shadow map: needs the realm table too
  const csm = tex(CSM_N, CSM_N, 'rgba16float', U.STORAGE_BINDING | U.TEXTURE_BINDING, { label: 'cloudShadowMap' });
  atmo.csm = csm.createView();
  const lF2 = d.createBindGroupLayout({ label: 'atmoF2', entries: [{ binding: 0, visibility: C, buffer: { type: 'uniform' } },
    { binding: 2, visibility: C, buffer: { type: 'read-only-storage' } }] });
  const lC = d.createBindGroupLayout({ label: 'atmoC', entries: [st(5), { binding: 6, visibility: C, buffer: { type: 'uniform' } }] });
  bgF2 = d.createBindGroup({ layout: lF2, entries: [{ binding: 0, resource: { buffer: ctx.frameBuf } }, { binding: 2, resource: { buffer: realmBuf } }] });
  srBuf = buffer(3 * 256, GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST, 'cloudShadowRect');
  for (let r = 0; r < 3; r++) {
    bgCR[r] = d.createBindGroup({ layout: lC, entries: [{ binding: 5, resource: atmo.csm }, { binding: 6, resource: { buffer: srBuf, offset: r * 256, size: 32 } }] });
  }
  d.pushErrorScope('validation');
  pC = d.createComputePipeline({ label: 'csCloudShadow', layout: d.createPipelineLayout({ bindGroupLayouts: [lF2, lC] }), compute: { module: mod, entryPoint: 'csCloudShadow' } });
  d.popErrorScope().then((e) => { if (e) fail('pipeline csCloudShadow: ' + e.message); });
}

// once per frame (all views and both XR eyes share it), before the frame uniforms are uploaded (it sets the
// shadow map's window in them) and before any view draws. cam: main.js cam (x, y, z in m); arrays only, a double
// argument would be boxed every frame. off=atmo: bake the LUTs once, then keep them (bench ablation)
const BDESC = { label: 'atmo', timestampWrites: undefined };
export function bake(enc, cam) {
  const fr = CTX.frame;
  fr[FL + 1] = Math.round(cam[0] / CSM_T) * CSM_T - CSM_N * 0.5 * CSM_T;
  fr[FL + 2] = Math.round(cam[2] / CSM_T) * CSM_T - CSM_N * 0.5 * CSM_T;
  fr[FL + 3] = CSM_T;
  // the cells to evaluate this frame (texels from the world origin; the window origin is fr[FL + 1, 2] / CSM_T)
  // (an int via |0, not Math.round: a builtin's double return gets boxed in a frame not fully optimised)
  const ox = ((fr[FL + 1] / CSM_T + 1048576.5) | 0) - 1048576, oz = ((fr[FL + 2] / CSM_T + 1048576.5) | 0) - 1048576;
  const dx = ox - MO[0], dz = oz - MO[1], q = CSM_N / 4;
  let n = 0;
  if (!MO[3] || FULL || dx > q || dx < -q || dz > q || dz < -q) n = rect(n, ox, oz, CSM_N, CSM_N, 1, ox, oz);
  else {
    MO[2] = (MO[2] + 1) & 3;
    n = rect(n, ox, oz + ((((MO[2] - oz) % 4) + 4) % 4), CSM_N, q, 4, ox, oz);
    if (dx > 0) n = rect(n, MO[0] + CSM_N, oz, dx, CSM_N, 1, ox, oz); else if (dx < 0) n = rect(n, ox, oz, -dx, CSM_N, 1, ox, oz);
    if (dz > 0) n = rect(n, ox, MO[1] + CSM_N, CSM_N, dz, 1, ox, oz); else if (dz < 0) n = rect(n, ox, oz, CSM_N, -dz, 1, ox, oz);
  }
  MO[0] = ox; MO[1] = oz; MO[3] = 1; NSR[0] = n;
  // the origin's texel in the torus as a uv shift (common.wgsl csmS; once here instead of integer modulos per fetch)
  fr[CO] = (((ox % CSM_N) + CSM_N) % CSM_N) / CSM_N; fr[CO + 1] = (((oz % CSM_N) + CSM_N) % CSM_N) / CSM_N;
  G.queue.writeBuffer(srBuf, 0, SRR);
  const c = enc.beginComputePass(BDESC);
  // cloud shadows move with the wind: a quarter of the map every frame (0.07 M texels, one coverage lookup each)
  c.setBindGroup(0, bgF2); c.setPipeline(pC);
  for (let r = 0; r < n; r++) { c.setBindGroup(1, bgCR[r]); c.dispatchWorkgroups((SRR[r * 64 + 2] + 7) >> 3, (SRR[r * 64 + 3] + 7) >> 3); }
  if (baked && (CTX.off & OFFB)) { c.end(); return; }
  baked = true;
  AU[0] = cam[1]; AU[1] = fr[SO + 3];
  G.queue.writeBuffer(auBuf, 0, AU);
  c.setBindGroup(0, bgF);
  c.setPipeline(pT); c.setBindGroup(1, bgT); c.dispatchWorkgroups(TW / 8, TH / 8);
  c.setPipeline(pS); c.setBindGroup(1, bgS); c.dispatchWorkgroups(SW / 8, Math.ceil(SH / 8));
  c.end();
}

// rectangle k: world cells x0.. (w wide), rows z0, z0 + step, ... (h of them); window origin ox, oz (all in texels)
function rect(k, x0, z0, w, h, step, ox, oz) {
  const o = k * 64;
  SRR[o] = x0; SRR[o + 1] = z0; SRR[o + 2] = w; SRR[o + 3] = h; SRR[o + 4] = step; SRR[o + 5] = ox; SRR[o + 6] = oz;
  return k + 1;
}
