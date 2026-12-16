// perf.js: GPU pass timing (timestamp-query) read back without per-frame allocation, frame statistics for
// ?bench=1, and the dynamic-resolution controller.
//
// Timer: every frame writes begin/end timestamps of each timed pass (gpu.js TS_*) into a ring of TS_SLOTS frame
// slots and resolves its slot into one resolve buffer. Every READ_EVERY frames the finished half of the ring (a
// chunk) is copied into a free one of READ_BUFS preallocated readback buffers and mapped, together with a copy of
// what the CPU knows about those frames (frame number, views, which passes ran): the map can land hundreds of frames
// later (uncapped on the reference PC it did), long after the ring slots were reused, so the slot tables are read
// from the copy, never from the live ring. When every readback buffer is still waiting, the chunk is dropped
// (counted); the chunks that are read are spread over the run, because a buffer is taken again as soon as it lands.
// mapAsync()/then() return promises and getMappedRange() returns a fresh ArrayBuffer: those are platform allocations
// we cannot avoid, so they happen once per READ_EVERY frames (about 4 times a second at 60 Hz), never per frame.
// Without timestamp-query the frame delta drives the controller instead.
// A frame's timings are kept only if every pass that ran has end >= begin, the frame span (first begin -> last end)
// covers the sum of its passes, and its first begin is not more than 1 ms before the previous frame's (the GPU starts
// frames in order: an earlier begin is a stale query); else the frame counts as invalid and its times are dropped.
import { G, TS, TS_N, TS_SLOTS, TS_PER_FRAME, TS_PASSES, TS_ONCE } from './gpu.js';
import { dyn } from './dynres.js';

export const READ_EVERY = TS_SLOTS / 2;
export const READ_BUFS = 32;                // readback ring: READ_BUFS x READ_EVERY frames may wait on their maps
const HALF_Q = READ_EVERY * TS_PER_FRAME;   // queries per half ring
const HALF_BYTES = HALF_Q * 8;

const P = {
  resolve: null, read: [], state: new Uint8Array(READ_BUFS), // 0 idle, 1 copy queued, 2 mapping
  seq: new Int32Array(READ_BUFS + 1), next: 0, nextSeq: 0, doneSeq: -1, lastFb: new Float64Array(1), frameNow: 0,
  frameOfSlot: new Int32Array(TS_SLOTS), views: new Uint8Array(TS_SLOTS), ran: new Uint8Array(TS_SLOTS * TS_N),
  // the slot tables of each readback buffer's chunk, copied when its copy is queued
  // (one more entry, READ_BUFS: the end-of-bench flush, flushTimer)
  cFrame: new Int32Array((READ_BUFS + 1) * READ_EVERY), cViews: new Uint8Array((READ_BUFS + 1) * READ_EVERY),
  cRan: new Uint8Array((READ_BUFS + 1) * READ_EVERY * TS_N),
};
// latest per-frame GPU timings (ms): pass i of the most recent complete frame, plus totals
export const gpuMs = new Float64Array(TS_N + 2);  // [passes..., sum of passes, whole frame (first pass begin -> last pass end)]
// lag*: frames between the last frame of a chunk and the frame the CPU was on when its map landed
export const stats = { gpuFrames: 0, lastGpuFrame: -1, readbacks: 0, dropped: 0, invalid: 0, order: 0, lastBad: new Float64Array(3),
  lagSum: 0, lagMax: 0, mapFail: 0 };

// bench recording: per frame [cpu frame delta ms, cpu work ms, gpu frame ms, gpu sum of passes ms, gpu pass ms x TS_N]
export const REC_W = 4 + TS_N;
let rec = null, recN = 0, recMax = 0;
const recFrameIdx = new Int32Array(1); // frame index of record 0
// per-frame tags for the per-segment report: [script key, camera realm] and the camera position + internal scale
// (bench only; written through TAG_IN so no double crosses a call)
let recTag = null, recPos = null;
export const TAG_IN = new Float64Array(7); // frame, script key, realm, x, y, z, scale

export function initTimer() {
  if (!G.timestamp) return;
  const U = GPUBufferUsage;
  P.resolve = G.device.createBuffer({ size: TS_SLOTS * TS_PER_FRAME * 8, usage: U.QUERY_RESOLVE | U.COPY_SRC, label: 'tsResolve' });
  for (let h = 0; h < READ_BUFS; h++) P.read[h] = G.device.createBuffer({ size: HALF_BYTES, usage: U.MAP_READ | U.COPY_DST, label: 'tsRead' + h });
}
// one named callback for every map (not an arrow): when V8 inlines onMapped into its caller, the readback's platform
// ArrayBuffer is attributed to the caller, and tools/alloc.mjs keys sites by function name (onMapped0 -> onMapped).
// It reads every buffer whose map has landed, oldest chunk first.
function onMapped0() { onMapped(); }

// call once per frame before encoding: which passes will run, and in how many views
export function frameBegin(frameNo, nViews) {
  const slot = frameNo % TS_SLOTS;
  if (GD.on) guardBegin();
  P.frameOfSlot[slot] = frameNo; P.views[slot] = nViews; P.frameNow = frameNo;
  for (let i = 0; i < TS_N; i++) P.ran[slot * TS_N + i] = 0;
  return slot;
}
export function markRan(slot, pass) { P.ran[slot * TS_N + pass] = 1; }

// after the last pass of the frame: resolve this slot, and when a half of the ring is complete, copy it out
export function frameEnd(enc, slot) {
  if (GD.on) guardEnd(slot);
  if (!P.resolve) return;
  enc.resolveQuerySet(TS.set, slot * TS_PER_FRAME, TS_PER_FRAME, P.resolve, slot * TS_PER_FRAME * 8);
  if ((slot + 1) % READ_EVERY !== 0) return;
  const half = slot < READ_EVERY ? 0 : 1;
  // the next idle readback buffer of the ring; if all are waiting on their maps, drop this chunk
  let h = -1;
  for (let k = 0; k < READ_BUFS; k++) { const j = (P.next + k) % READ_BUFS; if (P.state[j] === 0) { h = j; break; } }
  if (h < 0) { stats.dropped++; P.nextSeq++; return; }
  P.next = (h + 1) % READ_BUFS;
  enc.copyBufferToBuffer(P.resolve, half * HALF_BYTES, P.read[h], 0, HALF_BYTES);
  snapChunk(h, half, READ_EVERY);
  P.state[h] = 1; P.seq[h] = P.nextSeq++;
}
// copy the slot tables of ring half `half` for readback buffer h; frames from n on are not part of the chunk
function snapChunk(h, half, n) {
  const s0 = half * READ_EVERY, c0 = h * READ_EVERY;
  for (let k = 0; k < READ_EVERY; k++) {
    P.cFrame[c0 + k] = k < n ? P.frameOfSlot[s0 + k] : -1; P.cViews[c0 + k] = P.views[s0 + k];
    for (let i = 0; i < TS_N; i++) P.cRan[(c0 + k) * TS_N + i] = P.ran[(s0 + k) * TS_N + i];
  }
}
// end of a bench (allocates): read back the frames of the last, unfinished chunk too. Resolves once they are read,
// which is also when the GPU has finished the last frame (main.js: the bench's wall clock); null without a timer
export function flushTimer(lastFrame) {
  if (!P.resolve) return null;
  const slot = lastFrame % TS_SLOTS, n = (slot % READ_EVERY) + 1;
  if (n === READ_EVERY) return G.queue.onSubmittedWorkDone(); // that chunk was copied by frameEnd
  const half = slot < READ_EVERY ? 0 : 1, h = READ_BUFS;
  const buf = G.device.createBuffer({ size: HALF_BYTES, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST, label: 'tsFlush' });
  const enc = G.device.createCommandEncoder();
  enc.copyBufferToBuffer(P.resolve, half * HALF_BYTES, buf, 0, HALF_BYTES);
  G.queue.submit([enc.finish()]);
  snapChunk(h, half, n);
  P.seq[h] = P.nextSeq++;
  return buf.mapAsync(GPUMapMode.READ).then(() => {
    // the ring's maps of earlier chunks first (they were queued before this one)
    onMapped();
    readChunk(h, new Uint32Array(buf.getMappedRange(0, HALF_BYTES)), buf);
  });
}
// after submit: start the maps that were queued this frame (platform allocation: one promise chain per map)
export function afterSubmit() {
  for (let h = 0; h < READ_BUFS; h++) {
    if (P.state[h] !== 1) continue;
    P.state[h] = 2;
    P.read[h].mapAsync(GPUMapMode.READ).then(onMapped0, onMapped0);
  }
}

function onMapped() {
  // every buffer whose map has landed (or failed), oldest chunk first
  for (;;) {
    let h = -1;
    for (let j = 0; j < READ_BUFS; j++) {
      if (P.state[j] !== 2 || P.read[j].mapState === 'pending') continue;
      if (h < 0 || P.seq[j] < P.seq[h]) h = j;
    }
    if (h < 0) return;
    if (P.read[h].mapState !== 'mapped') { P.state[h] = 0; stats.mapFail++; continue; }
    readChunk(h, new Uint32Array(P.read[h].getMappedRange(0, HALF_BYTES))); // platform: new ArrayBuffer + view per map
  }
}
// (no allocation of its own: the mapped range comes from onMapped)
function readChunk(h, q, flushBuf) {
  const c0 = h * READ_EVERY;
  // the previous frame's first begin, for the order check (only across chunks that follow each other)
  let prevFb = P.seq[h] === P.doneSeq + 1 ? P.lastFb[0] : 0;
  for (let k = 0; k < READ_EVERY; k++) {
    const c = c0 + k, nv = P.cViews[c];
    if (P.cFrame[c] < 0) continue; // (past the end of a flushed chunk)
    let total = 0, ok = 1, fb = Infinity, fe = -Infinity;
    for (let i = 0; i < TS_N; i++) {
      let ms = 0;
      if (P.cRan[c * TS_N + i]) {
        const nvi = (TS_ONCE >> i) & 1 ? 1 : nv; // once-per-frame passes live in view 0's block
        for (let v = 0; v < nvi; v++) {
          const o = (k * TS_PER_FRAME + v * TS_N * 2 + i * 2) * 2;
          const b = q[o + 1] * 4294967296 + q[o], e = q[o + 3] * 4294967296 + q[o + 2];
          const d = (e - b) * 1e-6;
          if (d >= 0 && d < 60000) { ms += d; if (b < fb) fb = b; if (e > fe) fe = e; } // (a software GPU can take seconds per pass)
          else { ok = 0; stats.lastBad[0] = i; stats.lastBad[1] = b; stats.lastBad[2] = e; }
        }
      }
      gpuMs[i] = ms; total += ms;
    }
    gpuMs[TS_N] = total;
    // the whole frame: the first pass's begin to the final pass's end, gaps between passes included
    const fms = (fe - fb) * 1e-6;
    if (fms >= total * 0.999 && fms < 60000) gpuMs[TS_N + 1] = fms;
    else { ok = 0; stats.lastBad[0] = TS_N; stats.lastBad[1] = fb; stats.lastBad[2] = fe; }
    // (1 ms of slack: passes of neighbouring frames may overlap)
    if (ok && fb < prevFb - 1e6) { ok = 0; stats.order++; stats.lastBad[0] = TS_N + 1; stats.lastBad[1] = prevFb; stats.lastBad[2] = fb; }
    if (!ok) { stats.invalid++; continue; }
    prevFb = fb;
    const f = P.cFrame[c];
    if (f > stats.lastGpuFrame) stats.lastGpuFrame = f;
    stats.gpuFrames++;
    dyn.sample(fms, f);
    if (rec) {
      const r = f - recFrameIdx[0];
      if (r >= 0 && r < recMax) {
        const o = r * REC_W;
        rec[o + 2] = fms; rec[o + 3] = total;
        for (let i = 0; i < TS_N; i++) rec[o + 4 + i] = gpuMs[i];
      }
    }
  }
  P.lastFb[0] = prevFb; P.doneSeq = P.seq[h];
  if (flushBuf) { flushBuf.unmap(); flushBuf.destroy(); return; }
  const lag = P.frameNow - P.cFrame[c0 + READ_EVERY - 1];
  stats.lagSum += lag; if (lag > stats.lagMax) stats.lagMax = lag;
  P.read[h].unmap();
  P.state[h] = 0;
  stats.readbacks++;
}

// ------------------------------------------------------------------------------------------------ bench record
export function recordStart(frameNo, maxFrames) {
  rec = new Float64Array(maxFrames * REC_W).fill(NaN); recMax = maxFrames; recN = 0; recFrameIdx[0] = frameNo;
  recTag = new Int16Array(maxFrames * 2).fill(-1); recPos = new Float32Array(maxFrames * 4);
  recCost = new Float64Array(maxFrames * 3).fill(NaN);
}
// terrain shading work estimate (tcost=1, fx/terrain.js): per frame [units per screen pixel with every pixel paying
// only its own branches, units per screen pixel with every 8x8 tile (a 64-wide wave) paying the most expensive pixel
// in it, share of the screen that is terrain]; written when the readback lands (instrumentation: it allocates)
let recCost = null;
export function recordCost(frameNo, ideal, wave, share) {
  if (!recCost) return;
  const r = frameNo - recFrameIdx[0];
  if (r < 0 || r >= recMax) return;
  recCost[r * 3] = ideal; recCost[r * 3 + 1] = wave; recCost[r * 3 + 2] = share;
}
function costStats(keep) {
  if (!recCost) return null;
  const s = [0, 0, 0]; let n = 0;
  for (let r = 0; r < recN; r++) {
    if ((keep && !keep(r)) || !(recCost[r * 3] === recCost[r * 3])) continue;
    for (let k = 0; k < 3; k++) s[k] += recCost[r * 3 + k];
    n++;
  }
  if (!n) return null;
  let mx = 0;
  for (let r = 0; r < recN; r++) if ((!keep || keep(r)) && recCost[r * 3 + 1] > mx) mx = recCost[r * 3 + 1];
  const r2 = (x) => Math.round(x * 100) / 100;
  return { frames: n, idealPerPx: r2(s[0] / n), wavePerPx: r2(s[1] / n), waveMaxPerPx: r2(mx), terrainShare: r2(s[2] / n) };
}
export function recordTag() {
  if (!rec) return;
  const r = TAG_IN[0] - recFrameIdx[0];
  if (r < 0 || r >= recMax) return;
  recTag[r * 2] = TAG_IN[1]; recTag[r * 2 + 1] = TAG_IN[2];
  for (let i = 0; i < 4; i++) recPos[r * 4 + i] = TAG_IN[3 + i];
}
export function record(frameNo, frameMs, cpuMs) {
  if (!rec) return;
  const r = frameNo - recFrameIdx[0];
  if (r < 0 || r >= recMax) return;
  rec[r * REC_W] = frameMs; rec[r * REC_W + 1] = cpuMs;
  if (!G.timestamp) rec[r * REC_W + 2] = NaN;
  if (r + 1 > recN) recN = r + 1;
}
function summarise(col, keep) {
  const a = [];
  for (let r = 0; r < recN; r++) { if (keep && !keep(r)) continue; const v = rec[r * REC_W + col]; if (v === v) a.push(v); }
  if (!a.length) return null;
  a.sort((x, y) => x - y);
  const pick = (p) => a[Math.min(a.length - 1, Math.floor(p * (a.length - 1) + 0.5))];
  let sum = 0; for (const v of a) sum += v;
  const r3 = (x) => Math.round(x * 1000) / 1000;
  return { avg: r3(sum / a.length), p50: r3(pick(0.5)), p99: r3(pick(0.99)), max: r3(a[a.length - 1]), n: a.length };
}
// 1 - GPU frame / frame interval over the frames after frame 0 that have both (benchReport gpuIdleShare)
function idleShare() {
  let f = 0, g = 0;
  for (let r = 1; r < recN; r++) { const gv = rec[r * REC_W + 2], fv = rec[r * REC_W]; if (gv === gv && fv > 0) { f += fv; g += gv; } }
  return f > 0 ? Math.round((1 - g / f) * 1000) / 1000 : null;
}
// (end of bench only: allocates)
export function benchReport(meta) {
  const passes = {};
  for (let i = 0; i < TS_N; i++) { const s = summarise(4 + i); if (s && s.max > 0) passes[TS_PASSES[i]] = s; }
  const errors = timerErrors();
  for (const e of errors) console.error('HALCYON_BENCH timer: ' + e);
  const frame = G.timestamp ? summarise(2) : null;
  // per route segment (script keys named by meta.segNames) and per camera realm: GPU frame and pass times, so a
  // p99 can be traced to where it happens; worst: the slowest GPU frames with where they were
  const segs = {}, realms = {};
  const names = meta.segNames || [], realmNames = meta.realmNames || [];
  delete meta.segNames; delete meta.realmNames;
  const group = (out, label, keep) => {
    const g = { frames: 0, gpuFrameMs: G.timestamp ? summarise(2, keep) : null, frameMs: summarise(0, keep), passes: {} };
    const tc = costStats(keep);
    if (tc) g.tshadeWork = tc;
    for (let r = 0; r < recN; r++) if (keep(r)) g.frames++;
    if (G.timestamp) g.timerCoverage = g.frames ? Math.round(((g.gpuFrameMs ? g.gpuFrameMs.n : 0) / g.frames) * 1000) / 1000 : 0;
    if (G.timestamp) for (let i = 0; i < TS_N; i++) { const s = summarise(4 + i, keep); if (s && s.max > 0) g.passes[TS_PASSES[i]] = s; }
    out[label] = g;
  };
  if (recTag) {
    const segOf = (r) => (r === 0 ? 'first frame (bakes everything)' : names[recTag[r * 2]] || 'key ' + recTag[r * 2]);
    const seen = [];
    for (let r = 0; r < recN; r++) { const k = segOf(r); if (!seen.includes(k)) seen.push(k); }
    for (const k of seen) group(segs, k, (r) => segOf(r) === k);
    const rs = [];
    for (let r = 1; r < recN; r++) if (!rs.includes(recTag[r * 2 + 1])) rs.push(recTag[r * 2 + 1]);
    for (const id of rs) group(realms, realmNames[id] || 'realm ' + id, (r) => r > 0 && recTag[r * 2 + 1] === id);
  }
  const worst = [];
  if (G.timestamp && recTag) {
    const idx = [];
    for (let r = 0; r < recN; r++) if (rec[r * REC_W + 2] === rec[r * REC_W + 2]) idx.push(r);
    idx.sort((a, b) => rec[b * REC_W + 2] - rec[a * REC_W + 2]);
    for (const r of idx.slice(0, 12)) {
      const p = {};
      for (let i = 0; i < TS_N; i++) { const v = rec[r * REC_W + 4 + i]; if (v > 0.005) p[TS_PASSES[i]] = Math.round(v * 1000) / 1000; }
      worst.push({ frame: r, gpuFrameMs: Math.round(rec[r * REC_W + 2] * 1000) / 1000, segment: r === 0 ? 'first frame' : names[recTag[r * 2]] || recTag[r * 2],
        realm: realmNames[recTag[r * 2 + 1]], pos: Array.from(recPos.subarray(r * 4, r * 4 + 3), (v) => Math.round(v)), scale: recPos[r * 4 + 3], passes: p });
    }
  }
  return Object.assign({
    frames: recN,
    frameMs: summarise(0), cpuMs: summarise(1),
    // gpuFrameMs: the whole frame on the GPU (one timestamp pair: start of the first pass, end of the last), the
    // headline and what dynres reads. gpuPassSumMs: the sum of the timed passes; the difference is GPU time between
    // passes (barriers, copies, clears outside passes). gpuMs is kept as an alias of gpuFrameMs.
    gpuFrameMs: frame, gpuMs: frame, gpuPassSumMs: G.timestamp ? summarise(3) : null, gpuPassMs: G.timestamp ? passes : null,
    // the share of the frame interval the GPU sat idle (1 - GPU frame / frame interval, averages): well above 0 the
    // loop waited on vsync, the GPU had slack and may have clocked down, so pass times are not comparable between
    // runs (a cheaper pass makes the others slower); bench uncapped (DESIGN 9) where this is not near 0
    gpuIdleShare: G.timestamp && rec ? idleShare() : null,
    timer: G.timestamp ? 'timestamp-query' : 'none (frame delta only)',
    timerOk: errors.length === 0, timerErrors: errors,
    timerReadbacks: stats.readbacks, timerDropped: stats.dropped, timerInvalidFrames: stats.invalid, timerFrames: stats.gpuFrames,
    // the share of the recorded frames with GPU timings (here and per segment); the chunks of READ_EVERY frames
    // dropped because all READ_BUFS readback buffers were still waiting; timerOrder: frames dropped because a begin
    // came before the previous frame's (a stale query); timerLag: frames the CPU had moved on when a map landed
    // (avg, max): far above READ_EVERY the CPU runs well ahead of the GPU (see wallFrameMs)
    timerCoverage: G.timestamp && rec ? Math.round((coverN() / Math.max(1, recN)) * 1000) / 1000 : null,
    timerOrder: stats.order, timerMapFail: stats.mapFail, timerBuffers: READ_BUFS, timerChunk: READ_EVERY,
    timerLag: stats.readbacks ? { avg: Math.round(stats.lagSum / stats.readbacks), max: stats.lagMax } : null,
    timerLastBad: stats.invalid ? { pass: stats.lastBad[0] < TS_N ? TS_PASSES[stats.lastBad[0]] : stats.lastBad[0] === TS_N ? 'frame' : 'order (prev begin, begin)', begin: stats.lastBad[1], end: stats.lastBad[2] } : null,
    dynres: { enabled: dyn.enabled, target: dyn.target, finalScale: dyn.scale, changes: dyn.changes, minScale: dyn.minSeen, meanScale: dyn.meanScale(), unpaidStepsUndone: dyn.unpaid },
    // everything after frame 0 (which bakes every clip level and the realm map at once: a load, not a hitch)
    afterFirst: { gpuFrameMs: G.timestamp ? summarise(2, (r) => r > 0) : null, frameMs: summarise(0, (r) => r > 0) },
    // tcost=1: the terrain shading work estimate (terrain.wgsl gCost units: one 2D value noise with gradient = 1)
    tshadeWork: costStats((r) => r > 0),
    segments: segs, realms, worst,
  }, meta);
}

// ------------------------------------------------------------------------------------------------ pass guard
// ?bench=1 only: every render/compute pass begun between frameBegin and frameEnd must be timed, either by its own
// timestampWrites or by lying between a begin-only and an end-only pass of the same slot; a timed slot
// must be marked as ran (else its time is dropped from the report) and a slot marked as ran must have been timed. A
// violation is an error in the bench report (timerErrors, timerOk false) and fails tools/bench.mjs.
const GD = { on: false, active: false, open: new Uint8Array(TS_N), used: new Uint8Array(TS_N), errors: new Map() };
function guardErr(msg) { GD.errors.set(msg, (GD.errors.get(msg) || 0) + 1); }
function guardPass(desc) {
  if (!GD.active) return;
  const tw = desc && desc.timestampWrites;
  if (tw) {
    const hasB = tw.beginningOfPassWriteIndex !== undefined, hasE = tw.endOfPassWriteIndex !== undefined;
    const q = (hasB ? tw.beginningOfPassWriteIndex : tw.endOfPassWriteIndex) % TS_PER_FRAME;
    const i = (q % (TS_N * 2)) >> 1;
    GD.used[i] = 1;
    if (hasB && !hasE) GD.open[i] = 1; else if (hasE && !hasB) GD.open[i] = 0;
  } else {
    let any = 0;
    for (let i = 0; i < TS_N; i++) any |= GD.open[i];
    if (!any) guardErr('untimed pass "' + ((desc && desc.label) || '(no label)') + '"');
  }
}
function guardBegin() { GD.active = true; GD.open.fill(0); GD.used.fill(0); }
function guardEnd(slot) {
  GD.active = false;
  for (let i = 0; i < TS_N; i++) {
    const ran = P.ran[slot * TS_N + i];
    if (GD.open[i]) guardErr('timer bracket ' + TS_PASSES[i] + ' left open');
    if (GD.used[i] && !ran) guardErr('pass ' + TS_PASSES[i] + ' is timed but not marked as ran: its time is dropped (perf.markRan)');
    if (!GD.used[i] && ran) guardErr('pass ' + TS_PASSES[i] + ' is marked as ran but wrote no timestamps');
  }
}
export function guardInstall() {
  if (!G.timestamp || GD.on || typeof GPUCommandEncoder === 'undefined') return;
  GD.on = true;
  const E = GPUCommandEncoder.prototype, rp = E.beginRenderPass, cp = E.beginComputePass;
  E.beginRenderPass = function (d) { guardPass(d); return rp.call(this, d); };
  E.beginComputePass = function (d) { guardPass(d); return cp.call(this, d); };
}
function coverN() { let n = 0; for (let r = 0; r < recN; r++) if (rec[r * REC_W + 2] === rec[r * REC_W + 2]) n++; return n; }
function timerErrors() { const a = []; for (const [m, n] of GD.errors) a.push(m + ' (' + n + ' frames)'); return a; }

// ------------------------------------------------------------------------------------------------ dynamic resolution
// The controller lives in dynres.js (no GPU imports, so tools/dyntest.mjs runs it in node with synthetic timings).
export { dyn };
