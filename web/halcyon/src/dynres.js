// dynres.js: the dynamic-resolution controller (perf.js feeds it GPU frame times from the timestamp readback).
// No GPU or DOM imports: tools/dyntest.mjs drives it in node with synthetic GPU-time feeds.
import { CLK, C_DT, C_FRAME_MS } from './clock.js';

// Holds a GPU-time target by scaling the internal render targets between MIN and MAX in STEP steps.
// Hysteresis: step down after DOWN_HOLD s over target; step up only after upHold s under UP_FRAC of target, where the
// predicted time at the larger scale also fits. A step up that is followed by a step down within 4 s doubles upHold
// (up to 64 s), so the controller settles instead of oscillating. Samples from frames rendered before a change are
// ignored. Without timestamps (timer = false) the frame delta is used against vsyncTarget (60 Hz by default; an XR session
// sets it from its display rate).
// A step down must pay: once the new scale has been measured, the time saved is compared with what the pixel count
// predicts. GPUs lower their clocks when a frame leaves them idle (the RX 6650 XT on the bench route: atmo and
// weather, whose work does not depend on the resolution, took twice as long at scale 0.6, and the whole frame saved
// 1.2 ms instead of ~6), so a GPU time over target does not always mean too many pixels. A step that saved less than
// a quarter of its prediction is undone, and the scale it came from becomes a floor for floorHold seconds (doubling
// each time, up to 120 s), so the controller no longer sinks to MIN trading sharpness for nothing.
export const dyn = {
  enabled: false, timer: false, target: 11, vsyncTarget: 17.5, scale: 1, MIN: 0.6, MAX: 1, STEP: 0.05, changes: 0,
  minSeen: 1, scaleSum: 0, scaleN: 0,
  over: 0, under: 0, cool: 0, upHold: 2, lastUp: -1e9, ignoreBefore: 0, ema: 0, emaN: 0, pending: 0, now: 0,
  check: 0, preEma: 0, preScale: 1, floor: 0, floorUntil: 0, floorHold: 15, unpaid: 0,
  sample(ms, frame) {
    if (!this.enabled || frame < this.ignoreBefore) return;
    this.ema = this.emaN < 4 ? ms : this.ema + (ms - this.ema) * 0.15;
    this.emaN++;
  },
  // once per frame (dt and the frame delta from the clock). Returns 1 when the scale changed (the caller rebuilds the targets).
  tick(frame) {
    if (!this.enabled) return 0;
    const dt = CLK[C_DT], frameMs = CLK[C_FRAME_MS];
    this.now += dt;
    this.scaleSum += this.scale; this.scaleN++;
    if (!this.timer && frameMs > 0) this.sample(frameMs, frame);
    if (this.emaN < 8) return 0;
    if (this.cool > 0) { this.cool -= dt; return 0; }
    const t = this.timer ? this.target : this.vsyncTarget; // no GPU timer: hold vsync
    const s = this.scale, up = s + this.STEP;
    // did the last step down pay? (judged on 12 samples at the new scale; nothing else moves until then)
    if (this.check) {
      if (this.emaN < 12) return 0;
      this.check = 0;
      const want = this.preEma * (1 - (s * s) / (this.preScale * this.preScale));
      if (this.preEma - this.ema < 0.25 * want) {
        this.floor = this.preScale; this.floorUntil = this.now + this.floorHold;
        this.floorHold = Math.min(120, this.floorHold * 2); this.unpaid++;
        return this.apply(this.preScale, frame);
      }
    }
    const lo = this.now < this.floorUntil ? Math.max(this.MIN, this.floor) : this.MIN;
    const predicted = this.ema * (up * up) / (s * s);
    if (this.ema > t * 1.04) { this.over += dt; this.under = 0; }
    else if (this.ema < t * 0.82 && predicted < t * 0.95) { this.under += dt; this.over = 0; }
    else { this.over = 0; this.under = 0; }
    let ns = s;
    if (this.over > 0.3 && s > lo + 1e-6) {
      ns = Math.max(lo, s - (this.ema > t * 1.35 ? 2 : 1) * this.STEP);
      if (this.now - this.lastUp < 4) this.upHold = Math.min(64, this.upHold * 2);
      this.check = 1; this.preEma = this.ema; this.preScale = s;
    } else if (this.under > this.upHold && s < this.MAX - 1e-6) {
      ns = up; this.lastUp = this.now;
    }
    if (ns === s) { this.check = 0; return 0; }
    return this.apply(ns, frame);
  },
  apply(ns, frame) {
    ns = Math.round(Math.min(this.MAX, Math.max(this.MIN, ns)) * 20) / 20;
    if (ns === this.scale) { this.check = 0; return 0; }
    this.scale = ns; this.changes++;
    if (ns < this.minSeen) this.minSeen = ns;
    this.over = 0; this.under = 0; this.emaN = 0; this.cool = 0.75;
    this.ignoreBefore = frame + 2;
    return 1;
  },
  meanScale() { return this.scaleN ? Math.round((this.scaleSum / this.scaleN) * 1000) / 1000 : this.scale; },
};
