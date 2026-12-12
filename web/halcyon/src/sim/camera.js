// Cameras: FPV (gimbal in GPS, fixed uptilt in Angle/Acro), chase, line-of-sight. Writes sim.cam.
// No allocations per frame: scalar inputs come in the ARG slots, terrain through terrain.js.

import { qmul, qyawA, qlook, vrot, qheadingA } from './qmath.js';
import * as T from './terrain.js';

export const CAM_FPV = 0, CAM_CHASE = 1, CAM_LOS = 2, N_CAM = 3;
const DEG = Math.PI / 180;
const TWO_PI = 6.283185307179586;

export const FOV_GPS = 50 * DEG;    // DJI Mini class: 82 deg diagonal at 16:9 ~ 50 deg vertical
export const FOV_ANGLE = 70 * DEG;
export const FOV_ACRO = 80 * DEG;   // wide FPV look (~112 deg horizontal at 16:9)
export const FOV_CHASE = 65 * DEG;
export const UPTILT_ACRO = 25 * DEG, UPTILT_ANGLE = 10 * DEG;
export const EYE = 1.7;             // pilot eye height in line of sight
export const LOS_REANCHOR = 300;    // m: beyond this the pilot walks up to 40 m behind the drone
export const LOS_EMAX = 30 * DEG;   // the screen's line-of-sight view never looks up more than this (steps back)

// update(): [dt, gimbal pitch (rad), ground height under the drone (m), -, drone vertical acceleration (m/s^2),
// vortex-ring buffet -1..1];
// anchorPilot(): [x, z, yaw]
export const ARG = new Float64Array(6);
export const pilot = new Float64Array(3); // line-of-sight eye position (world)
const chaseOff = new Float64Array(3);
const S = new Float64Array(20);
const S_CHASEYAW = 0, S_INIT = 1, S_LOSFOV = 2, S_PSI = 3, S_ANG = 4, S_CY = 5, S_CVY = 6, S_GB = 7, S_GBV = 8, S_AZF = 9, S_GANG = 10;
// S_LOW: chase near-ground share; S_LBACK: line-of-sight step back (m), S_LHX/Z its direction, S_LGX/Z/Y: where and
// how high the ground was last queried behind the pilot (a query only when the view has moved 4 m)
const S_LOW = 11, S_LBACK = 12, S_LHX = 13, S_LHZ = 14, S_LGX = 15, S_LGZ = 16, S_LGY = 17;
// S_CY/S_CVY: chase camera height and its vertical speed (spring-damper); S_GB/S_GBV: gimbal nod (rad) and its rate;
// S_AZF: the vertical acceleration the gimbal feels (smoothed)
export const CHASE_W = 4.2, CHASE_Z = 0.72, CHASE_VFF = 0.8; // rad/s, damping ratio, share of the drone's climb fed forward
export const GIMBAL_W = 14, GIMBAL_Z = 0.45, GIMBAL_K = 0.0011; // the gimbal's nod on vertical acceleration (rad per m/s^2)
const qa = new Float64Array(4), qb = new Float64Array(4), qc = new Float64Array(4), t3 = new Float64Array(3);

export function init() { S.fill(0); pilot.fill(0); chaseOff.fill(0); }

// put the line-of-sight pilot on the ground behind and beside the drone (the take-off spot); ARG = [x, z, yaw]
export function anchorPilot() {
  const yaw = ARG[2];
  const fx = -Math.sin(yaw), fz = -Math.cos(yaw), rx = Math.cos(yaw), rz = -Math.sin(yaw);
  pilot[0] = ARG[0] - fx * 9 + rx * 3; pilot[2] = ARG[1] - fz * 9 + rz * 3;
  T.TQ[0] = pilot[0]; T.TQ[1] = pilot[2]; T.query(1);
  pilot[1] = (T.TG[0] > 0 ? T.TG[0] : 0) + EYE;
}

export function snap() { S[S_INIT] = 0; }

// (each branch writes out[7] itself: a variable fed by a constant in one branch and a typed-array read in
// another can make the optimiser box the double)
// rp, rq: interpolated drone pose; vel: velocity; out: sim.cam (Float32Array 8). ARG[0] = dt, ARG[1] = gimbal
export function update(out, camMode, flightMode, rp, rq, vel, crashed) {
  const dt = ARG[0];
  const k6 = 1 - Math.exp(-6 * dt), k4 = 1 - Math.exp(-4 * dt), k3 = 1 - Math.exp(-3 * dt);
  qheadingA(rq, S, S_PSI);
  const psi = S[S_PSI];
  if (S[S_INIT] === 0) {
    S[S_CHASEYAW] = psi; S[S_LOSFOV] = 50 * DEG;
    chaseOff[0] = Math.sin(psi) * 3.2; chaseOff[1] = 1.0; chaseOff[2] = Math.cos(psi) * 3.2;
    S[S_CY] = rp[1] + (flightMode === 2 ? 0.8 : 1.0); S[S_CVY] = vel[1]; S[S_GB] = 0; S[S_GBV] = 0; S[S_AZF] = 0;
    S[S_LOW] = 0; S[S_LGX] = 1e9; S[S_LGY] = 0;
    S[S_INIT] = 1;
  }
  let e = psi - S[S_CHASEYAW]; e -= TWO_PI * Math.round(e / TWO_PI);
  let cy = S[S_CHASEYAW] + e * k4; cy -= TWO_PI * Math.round(cy / TWO_PI);
  S[S_CHASEYAW] = cy;

  // gimbal: a 3-axis gimbal holds the horizon, but its pitch motor is a stiff spring, not a wall: a hard climb or
  // brake makes the picture nod a fraction of a degree and settle; the vortex-ring buffet shakes it a little
  const dts = Math.min(dt, 0.05); // (Math.min, not a ternary: a phi of a constant and a typed-array read boxes)
  S[S_AZF] += (ARG[4] - S[S_AZF]) * (1 - Math.exp(-30 * dts));
  const gacc = -GIMBAL_W * GIMBAL_W * (S[S_GB] + GIMBAL_K * S[S_AZF]) - 2 * GIMBAL_Z * GIMBAL_W * S[S_GBV];
  S[S_GBV] += gacc * dts; S[S_GB] += S[S_GBV] * dts;
  if (S[S_GB] > 0.03) S[S_GB] = 0.03; else if (S[S_GB] < -0.03) S[S_GB] = -0.03;
  S[S_GANG] = ARG[1] + S[S_GB] + 0.0025 * ARG[5]; // (computed here, read in the FPV branch: see the note above it)
  // chase height: spring-damper toward the drone, with most of its climb fed forward, so a punch-out or a drop
  // shows as the drone moving in the frame before the camera catches up (and a constant climb as a small lead)
  const cyT = rp[1] + chaseOff[1];
  const cacc = CHASE_W * CHASE_W * (cyT - S[S_CY]) + 2 * CHASE_Z * CHASE_W * (CHASE_VFF * vel[1] - S[S_CVY]);
  S[S_CVY] += cacc * dts; S[S_CY] += S[S_CVY] * dts;
  if (S[S_CY] > cyT + 3) S[S_CY] = cyT + 3; else if (S[S_CY] < cyT - 3) S[S_CY] = cyT - 3;

  let px = 0, py = 0, pz = 0;
  if (camMode === CAM_FPV) {
    if (flightMode === 0 && !crashed) {
      // 3-axis gimbal: level, follows heading, pitch from the gimbal control
      // = qaxisA(qb, 1, 0, 0, ARG, 1), written out: reached only in FPV, qaxisA was compiled by V8's mid tier with
      // generic Math.sin/cos calls that boxed both results every frame (here the Math calls are inlined)
      const h = 0.5 * S[S_GANG], s = Math.sin(h);
      qyawA(qa, S, S_PSI); qb[0] = s; qb[1] = 0 * s; qb[2] = 0 * s; qb[3] = Math.cos(h); qmul(qc, qa, qb);
      out[7] = FOV_GPS;
    } else {
      S[S_ANG] = flightMode === 2 ? UPTILT_ACRO : UPTILT_ANGLE;
      const h = 0.5 * S[S_ANG], s = Math.sin(h); // = qaxisA(qb, 1, 0, 0, S, S_ANG)
      qb[0] = s; qb[1] = 0 * s; qb[2] = 0 * s; qb[3] = Math.cos(h);
      qmul(qc, rq, qb);
      out[7] = flightMode === 2 ? FOV_ACRO : FOV_ANGLE;
    }
    t3[0] = 0; t3[1] = -0.03; t3[2] = -0.07;
    vrot(t3, rq, t3);
    px = rp[0] + t3[0]; py = rp[1] + t3[1]; pz = rp[2] + t3[2];
  } else if (camMode === CAM_CHASE) {
    const dist = flightMode === 2 ? 2.8 : 3.2;
    // the offset lives in the drone's frame of reference, so it never lags behind at speed
    chaseOff[0] += (Math.sin(cy) * dist - chaseOff[0]) * k6;
    chaseOff[1] += ((flightMode === 2 ? 0.8 : 1.0) - chaseOff[1]) * k6;
    chaseOff[2] += (Math.cos(cy) * dist - chaseOff[2]) * k6;
    px = rp[0] + chaseOff[0]; py = S[S_CY]; pz = rp[2] + chaseOff[2];
    // near the ground (take-off, landing, skimming) the camera rises over the grass and looks down at the drone
    // from closer, the way a person stands over a drone on its pad: from 0.6 m it sat among the grass blades with
    // the drone a dark dot between them. Height above the ground under the drone (ARG[2], from the sim: no extra
    // terrain query): 0 m -> 1.3 m behind and 1.4 m above it with a 50 deg lens, fading out by 6 m
    const lowK = Math.min(1, Math.max(0, 1 - (rp[1] - Math.max(ARG[2], 0)) / 6)); // (no ternary with a constant arm: it boxes)
    const low = lowK * lowK * (3 - 2 * lowK);
    S[S_LOW] += (low - S[S_LOW]) * k3;
    px -= chaseOff[0] * 0.6 * S[S_LOW]; pz -= chaseOff[2] * 0.6 * S[S_LOW]; py += 0.4 * S[S_LOW];
    T.TQ[0] = px; T.TQ[1] = pz; T.query(1);
    const g = (T.TG[0] > 0 ? T.TG[0] : 0) + 0.6 + 0.6 * S[S_LOW];
    if (py < g) { py = g; S[S_CY] = g; if (S[S_CVY] < 0) S[S_CVY] = 0; }
    // look a little ahead of the drone along its velocity
    t3[0] = rp[0] + vel[0] * 0.08 - px; t3[1] = rp[1] + 0.25 * (1 - S[S_LOW]) + vel[1] * 0.04 - py; t3[2] = rp[2] + vel[2] * 0.08 - pz;
    qlook(qc, t3);
    out[7] = FOV_CHASE - 15 * DEG * S[S_LOW]; // and a longer lens there: the drone fills ~15 % of the frame height
  } else {
    // line of sight: re-anchor when the drone is too far to read
    const dx = rp[0] - pilot[0], dz = rp[2] - pilot[2];
    const dh = Math.sqrt(dx * dx + dz * dz);
    if (dh > LOS_REANCHOR) {
      pilot[0] = rp[0] - dx / dh * 40; pilot[2] = rp[2] - dz / dh * 40;
      T.TQ[0] = pilot[0]; T.TQ[1] = pilot[2]; T.query(1);
      pilot[1] = (T.TG[0] > 0 ? T.TG[0] : 0) + EYE;
    }
    // the screen view stands at the pilot, or steps back behind them while the drone is high and close, so it never
    // looks up more than LOS_EMAX: the land under the horizon stays in the frame as a reference for height and
    // distance (straight up, the old view was all sky with a 2-pixel drone). sim.pilot itself does not move: the
    // VR line of sight stands at the pilot spot as before
    const ex = rp[0] - pilot[0], ez = rp[2] - pilot[2];
    const hd0 = Math.sqrt(ex * ex + ez * ez) + 1e-6;
    const hk = Math.min(1, Math.max(0, hd0 - 0.5)); // keeps the last direction while the drone is over the pilot
    S[S_LHX] += (ex / hd0 - S[S_LHX]) * hk; S[S_LHZ] += (ez / hd0 - S[S_LHZ]) * hk;
    const hl = Math.sqrt(S[S_LHX] * S[S_LHX] + S[S_LHZ] * S[S_LHZ]) + 1e-9;
    const back = Math.max(0, (rp[1] - pilot[1]) / Math.tan(LOS_EMAX) - hd0);
    S[S_LBACK] += (back - S[S_LBACK]) * k3;
    px = pilot[0] - S[S_LHX] / hl * S[S_LBACK]; pz = pilot[2] - S[S_LHZ] / hl * S[S_LBACK];
    // the ground behind the pilot: queried again only when the view has moved 4 m (a terrain query costs)
    const mq = Math.abs(px - S[S_LGX]) + Math.abs(pz - S[S_LGZ]);
    if (mq > 4) { T.TQ[0] = px; T.TQ[1] = pz; T.query(1); S[S_LGX] = px; S[S_LGZ] = pz; S[S_LGY] = Math.max(T.TG[0], 0) + EYE; }
    py = Math.max(pilot[1], S[S_LGY] * Math.min(1, S[S_LBACK]));
    t3[0] = rp[0] - px; t3[1] = rp[1] - py; t3[2] = rp[2] - pz;
    const hd = Math.sqrt(t3[0] * t3[0] + t3[2] * t3[2]) + 1e-6;
    const d = Math.sqrt(hd * hd + t3[1] * t3[1]);
    const el = Math.atan2(t3[1], hd);
    // field of view: wide enough to keep ~18 m of scene round the drone, and to reach down to the horizon when the
    // drone is up in the sky (fx/drone.js draws a far drone larger so it stays a shape at that width), 8-55 deg
    const want = Math.min(55 * DEG, Math.max(8 * DEG, 2 * Math.atan(9 / Math.max(d, 0.1)), (el + 3 * DEG) / 0.85));
    S[S_LOSFOV] += (want - S[S_LOSFOV]) * k3;
    const fv = S[S_LOSFOV];
    // aim: at the drone, or lower so the bottom of the frame holds the horizon, with the drone kept in the upper part
    const c = Math.max(el - 0.35 * fv, Math.min(el, 0.5 * fv - 3 * DEG));
    const cc = Math.cos(c) / hd;
    t3[0] *= cc; t3[2] *= cc; t3[1] = Math.sin(c);
    qlook(qc, t3);
    out[7] = fv;
  }
  out[0] = px; out[1] = py; out[2] = pz;
  out[3] = qc[0]; out[4] = qc[1]; out[5] = qc[2]; out[6] = qc[3];
}
