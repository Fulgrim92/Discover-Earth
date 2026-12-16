// gpu.js: device, error surfacing, shader modules, layout helpers, uniform block layout.
import { wgslPreamble, ROW } from './realms.js';
import COMMON from './wgsl/common.wgsl';

export const H = (globalThis.__halcyon = globalThis.__halcyon || { ready: false, frame: 0, error: null });

export function fail(msg) {
  const m = String(msg);
  if (!H.error) H.error = m; else if (H.error.length < 20000) H.error += '\n' + m;
  console.error('[halcyon] ' + m);
}

export const G = { device: null, queue: null, adapter: null, f32filter: false, timestamp: false, clipFormat: '', paths: null, canvasFormat: 'bgra8unorm', p3: false, hdr: false, lost: null, xrCompatible: false };

// Errors that mean "this machine cannot run HALCYON" (shown as a friendly message, not a stack trace)
export class Unsupported extends Error {}

export async function initDevice(opts) {
  if (!navigator.gpu) throw new Unsupported('nogpu');
  let adapter = null;
  // VR (xr.js): an XR-compatible adapter (WebXR/WebGPU binding: GPURequestAdapterOptions.xrCompatible; there is no
  // makeXRCompatible for WebGPU, so it must be asked for up front). Falls back to a plain adapter if refused.
  if (opts && opts.xrCompatible) {
    try { adapter = await navigator.gpu.requestAdapter({ powerPreference: 'high-performance', xrCompatible: true }); } catch (e) { adapter = null; }
    G.xrCompatible = !!adapter;
  }
  if (!adapter) {
    try { adapter = await navigator.gpu.requestAdapter({ powerPreference: 'high-performance' }); } catch (e) { adapter = null; }
  }
  if (!adapter) throw new Unsupported('noadapter');
  const req = [];
  // f32=0 (opts.noF32) pretends the adapter lacks float32-filterable (the RX 6650 XT / D3D12 path) so the harness
  // runs what the target machine runs.
  // (not requested: nothing needs it any more; G.f32filter only records that it exists, for the report)
  if (adapter.features.has('float32-filterable') && !(opts && opts.noF32)) G.f32filter = true;
  if (adapter.features.has('timestamp-query') && !(opts && opts.noTimer)) { req.push('timestamp-query'); G.timestamp = true; }
  const device = await adapter.requestDevice({ requiredFeatures: req });
  device.addEventListener('uncapturederror', (e) => fail('GPU: ' + e.error.message));
  device.lost.then((i) => {
    if (i.reason === 'destroyed') return;
    fail('device lost: ' + i.message);
    if (G.lost) G.lost(i);
  });
  G.device = device; G.queue = device.queue; G.adapter = adapter;
  PIPES.async = !(opts && opts.syncPipelines);
  // Nothing renders differently without float32-filterable: the clipmap keeps heights in r32float and gathers them
  // (fx/clipmap.js). clipFormat only names the formats for the log and the bench report.
  G.clipFormat = 'r32float+rgba16float';
  if (G.timestamp) initTimestamps();
  // the paths taken on this adapter, for __halcyon.gpu, the bench report and the console
  const lim = device.limits;
  const info = adapter.info || {};
  G.paths = {
    adapter: [info.vendor, info.architecture, info.device, info.description].filter(Boolean).join(' / ') || 'unknown',
    available: ['float32-filterable', 'timestamp-query', 'float32-blendable', 'shader-f16', 'rg11b10ufloat-renderable']
      .filter((f) => adapter.features.has(f)),
    requested: req, forcedNoF32: !!(opts && opts.noF32), f32filter: G.f32filter,
    clip: G.clipFormat + ' (the same with and without float32-filterable)',
    timer: G.timestamp ? 'timestamp-query' : 'none',
    limits: { maxTextureDimension2D: lim.maxTextureDimension2D, maxColorAttachmentBytesPerSample: lim.maxColorAttachmentBytesPerSample,
      maxSampledTexturesPerShaderStage: lim.maxSampledTexturesPerShaderStage, maxStorageBuffersPerShaderStage: lim.maxStorageBuffersPerShaderStage,
      maxInterStageShaderVariables: lim.maxInterStageShaderVariables, maxComputeInvocationsPerWorkgroup: lim.maxComputeInvocationsPerWorkgroup },
  };
  console.info('halcyon gpu: ' + JSON.stringify(G.paths));
  return device;
}

// ---------- GPU pass timer (timestamp-query) ----------
// Each timed pass names a slot in TS_PASSES. Modules put tsBoth/tsBegin/tsEnd(slot) into their pass descriptors
// at init (undefined when the feature is missing, which WebGPU treats as absent). The objects are mutated in place
// by setTimerBase() before each view, so no descriptor is rebuilt per frame. perf.js resolves and reads them back.
// TS_FLORA / TS_FAUNA only run with ?split=1, which splits the opaque pass into terrain (+ sky, drone) / flora / fauna.
// Every pass encoded between perf.frameBegin and perf.frameEnd must carry a timer (its own pair, or lie between a
// begin-only and an end-only pass of the same slot); ?bench=1 checks this and fails loudly (perf.js pass guard).
// gpuFrameMs (dynres, the bench headline) needs no queries of its own: it is the latest end stamp minus the earliest
// begin stamp of the frame's passes (the first pass's begin is the frame's begin, the final pass's end its end).
export const TS_BAKE = 0, TS_OPAQUE = 1, TS_CLOUDS = 2, TS_COMPOSITE = 3, TS_FX = 4, TS_BLOOM = 5, TS_FINAL = 6, TS_LIFE = 7,
  TS_WEATHER = 8, TS_FLORA = 9, TS_FAUNA = 10, TS_TSHADE = 11, TS_ATMO = 12, TS_RMAP = 13, TS_FPREP = 14, TS_N = 15;
export const TS_PASSES = ['bake', 'opaque', 'clouds', 'composite', 'fx', 'bloom', 'final', 'life', 'weather', 'flora', 'fauna', 'tshade',
  'atmo', 'realmmap', 'floraprep'];
// passes encoded once per frame (in the first view's timer block), not once per view
export const TS_ONCE = (1 << TS_BAKE) | (1 << TS_WEATHER) | (1 << TS_ATMO) | (1 << TS_RMAP) | (1 << TS_FPREP); // flora's prepass: first view only
export const TS_SLOTS = 32;                 // frames in the query ring
export const TS_PER_FRAME = 64;             // >= passes x (begin, end) x 2 views = 60, in 32-query (256-byte) steps: resolve offsets must be 256-byte aligned
export const TS = { set: null, both: [], begin: [], end: [] };

function initTimestamps() {
  TS.set = G.device.createQuerySet({ type: 'timestamp', count: TS_SLOTS * TS_PER_FRAME, label: 'timer' });
  for (let i = 0; i < TS_N; i++) {
    TS.both[i] = { querySet: TS.set, beginningOfPassWriteIndex: i * 2, endOfPassWriteIndex: i * 2 + 1 };
    TS.begin[i] = { querySet: TS.set, beginningOfPassWriteIndex: i * 2 };
    TS.end[i] = { querySet: TS.set, endOfPassWriteIndex: i * 2 + 1 };
  }
}
export function tsBoth(i) { return TS.set ? TS.both[i] : undefined; }
export function tsBegin(i) { return TS.set ? TS.begin[i] : undefined; }
export function tsEnd(i) { return TS.set ? TS.end[i] : undefined; }
// point every timed pass at frame slot `slot`, view `view` (called before each view is encoded)
export function setTimerBase(slot, view) {
  if (!TS.set) return;
  const base = slot * TS_PER_FRAME + view * TS_N * 2;
  for (let i = 0; i < TS_N; i++) {
    const b = base + i * 2;
    TS.both[i].beginningOfPassWriteIndex = b; TS.both[i].endOfPassWriteIndex = b + 1;
    TS.begin[i].beginningOfPassWriteIndex = b; TS.end[i].endOfPassWriteIndex = b + 1;
  }
}

// Uniform block sizes (bytes). Offsets in floats, matching common.wgsl Frame/View.
export const FRAME_FLOATS = 4 * 3 + 4 * 12 * 2 + ROW * 4 + 4 + 4 + 4 + 4 + 4 + 4 + 4 + 4;
export const FO = { time: 0, sun: 4, misc: 8, lv: 12, mc: 12 + 48, row: 12 + 96, flags: 12 + 96 + ROW * 4, sky: 12 + 96 + ROW * 4 + 4, wx: 12 + 96 + ROW * 4 + 8, wxp: 12 + 96 + ROW * 4 + 12, ske: 12 + 96 + ROW * 4 + 16, bolt: 12 + 96 + ROW * 4 + 20, dw: 12 + 96 + ROW * 4 + 24, csmo: 12 + 96 + ROW * 4 + 28 };
export const VIEW_FLOATS = 16 * 2 + 4 * 8;
export const VO = { vp: 0, ivp: 16, cam: 32, size: 36, fwd: 40, ofs: 44, right: 48, up: 52, skew: 56, anc: 60 };

// Bench knobs (URL, default 1 = the current code): compile-time switches that put back one earlier version of a
// shader change each, picture-identical (swall=0 excepted: the Stone Forest walls of 4763cd4), so one build can A/B
// them on the reference PC. The compiler drops the branch a const switch never takes.
//   hashv=0  (default since bench 14: 0.6 ms less cloud time on the reference PC) per-corner lattice hashes (common.wgsl vnoised, hf3Cell; terrain.wgsl cvnRow) instead of shared products
//   lrow=0   the terrain shade's light rows read before the material instead of before the lighting
//   swall=0  the Stone Forest code of 4763cd4 (no wall-plane grain path, turf bumps on the walls, unguarded noises)
const KQ = typeof location !== 'undefined' ? new URLSearchParams(location.search) : null;
const knob = (k, d = 1) => { const v = KQ && KQ.get(k); return (v === null || v === undefined ? d : +v) ? 'true' : 'false'; };
const KNOBS = 'const KN_HASHV:bool=' + knob('hashv', 0) + ';const KN_LROW:bool=' + knob('lrow') + ';const KN_SWALL:bool=' + knob('swall') + ';';
const PRE = KNOBS + wgslPreamble() + COMMON;

export function shader(code, label) {
  const src = PRE + '\n' + code;
  const m = G.device.createShaderModule({ code: src, label });
  m.getCompilationInfo().then((info) => {
    for (const msg of info.messages) {
      if (msg.type === 'error') {
        const lines = src.split('\n');
        fail('WGSL ' + label + ':' + msg.lineNum + ':' + msg.linePos + ' ' + msg.message + '  >> ' + (lines[msg.lineNum - 1] || '').trim());
      }
    }
  });
  return m;
}

// bind group layout from a compact list: 'u' uniform, 'r' read-only storage, 'b' read-write storage (compute), 'f' float texture 2d, 'a' float 2d-array,
// 'n' unfilterable-float 2d, 'N' unfilterable-float 2d-array, 'd' depth 2d, 'F' float 3d, 's' filtering sampler, 'S' non-filtering sampler
export function bgl(spec, label) {
  const entries = [];
  for (let i = 0; i < spec.length; i++) {
    const c = spec[i];
    const e = { binding: i, visibility: GPUShaderStage.VERTEX | GPUShaderStage.FRAGMENT | GPUShaderStage.COMPUTE };
    if (c === 'u') e.buffer = { type: 'uniform' };
    else if (c === 'r') e.buffer = { type: 'read-only-storage' };
    else if (c === 'b') e.buffer = { type: 'storage' };
    else if (c === 'B') e.buffer = { type: 'storage' }; // writable in fragment shaders too (instrumentation)
    else if (c === 'f') e.texture = { sampleType: 'float', viewDimension: '2d' };
    else if (c === 'a') e.texture = { sampleType: 'float', viewDimension: '2d-array' };
    else if (c === 'n') e.texture = { sampleType: 'unfilterable-float', viewDimension: '2d' };
    else if (c === 'N') e.texture = { sampleType: 'unfilterable-float', viewDimension: '2d-array' };
    else if (c === 'F') e.texture = { sampleType: 'float', viewDimension: '3d' };
    else if (c === 's') e.sampler = { type: 'filtering' };
    else if (c === 'S') e.sampler = { type: 'non-filtering' };
    else if (c === 'w') e.storageTexture = { access: 'write-only', format: 'rgba8unorm', viewDimension: '3d' };
    if (c === 'w' || c === 'b') e.visibility = GPUShaderStage.COMPUTE;
    if (c === 'B') e.visibility = GPUShaderStage.FRAGMENT;
    entries.push(e);
  }
  return G.device.createBindGroupLayout({ entries, label });
}

export function bindGroup(layout, resources, label) {
  const entries = [];
  for (let i = 0; i < resources.length; i++) {
    const r = resources[i];
    entries.push({ binding: i, resource: r instanceof GPUBuffer ? { buffer: r } : r });
  }
  return G.device.createBindGroup({ layout, entries, label });
}

export function tex(w, h, format, usage, opts) {
  const d = { size: [w, h, (opts && opts.layers) || 1], format, usage, label: opts && opts.label };
  if (opts && opts.samples) d.sampleCount = opts.samples;
  if (opts && opts.dim) d.dimension = opts.dim;
  if (opts && opts.mips) d.mipLevelCount = opts.mips;
  return G.device.createTexture(d);
}

export function buffer(size, usage, label) {
  return G.device.createBuffer({ size: (size + 15) & ~15, usage, label });
}

// render pipeline helper: fullscreen-triangle or custom.
// Start-up: the first batch of pipelines compiles in parallel off the main thread. While PIPES.async is set (from
// initDevice until pipelinesReady() resolves) pipeline() starts createRenderPipelineAsync and returns a stand-in
// { real } that GPURenderPassEncoder.setPipeline unwraps (patched once below), so no module has to change how it
// keeps its pipelines. Pipelines made later (HDR toggle, XR format) are created synchronously as before.
export const PIPES = { async: false, list: [], done: 0, failed: 0 };
let patched = false;
function patchSetPipeline() {
  if (patched) return;
  patched = true;
  const proto = GPURenderPassEncoder.prototype, orig = proto.setPipeline;
  proto.setPipeline = function (p) { orig.call(this, p.real !== undefined ? p.real : p); };
}
export function pipeline(o) {
  const d = {
    label: o.label,
    layout: G.device.createPipelineLayout({ bindGroupLayouts: o.layouts }),
    vertex: { module: o.module, entryPoint: o.vs || 'vs' },
    fragment: { module: o.module, entryPoint: o.fs || 'fs', targets: o.targets },
    primitive: { topology: o.topology || 'triangle-list', cullMode: o.cull || 'none' },
  };
  if (o.depth) d.depthStencil = o.depth;
  if (o.constants) d.fragment.constants = o.constants; // pipeline-overridable constants of the fragment stage
  if (o.samples) d.multisample = { count: o.samples, alphaToCoverageEnabled: !!o.a2c };
  if (PIPES.async && G.device.createRenderPipelineAsync) {
    patchSetPipeline();
    const stand = { real: null, label: o.label };
    PIPES.list.push(G.device.createRenderPipelineAsync(d).then(
      (p) => { stand.real = p; PIPES.done++; },
      (e) => { PIPES.failed++; PIPES.done++; fail('pipeline ' + o.label + ': ' + (e && e.message)); }));
    return stand;
  }
  G.device.pushErrorScope('validation');
  const p = G.device.createRenderPipeline(d);
  G.device.popErrorScope().then((e) => { if (e) fail('pipeline ' + o.label + ': ' + e.message); });
  return p;
}
// resolves when every pipeline started by pipeline() so far has compiled; progress(done, total) after each one
export async function pipelinesReady(progress) {
  const n = PIPES.list.length;
  if (progress) {
    progress(PIPES.done, n);
    for (const pr of PIPES.list) pr.then(() => progress(PIPES.done, n));
  }
  await Promise.all(PIPES.list);
  PIPES.async = false; PIPES.list.length = 0;
  if (PIPES.failed) throw new Error(PIPES.failed + ' pipeline(s) failed to compile (see the errors above)');
}

export function computePipeline(module, layouts, label) {
  G.device.pushErrorScope('validation');
  const p = G.device.createComputePipeline({ label, layout: G.device.createPipelineLayout({ bindGroupLayouts: layouts }), compute: { module, entryPoint: 'cs' } });
  G.device.popErrorScope().then((e) => { if (e) fail('pipeline ' + label + ': ' + e.message); });
  return p;
}
