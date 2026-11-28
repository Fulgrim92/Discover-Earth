// Minimal flight HUD: system font, small caps, 70% white, no boxes. Text changes at most 4x per second and only
// when the value changed, using string tables built at attach (no per-frame strings). Sticks and the compass tick
// are drawn on small 2D canvases with no per-frame allocations. Optional: ?hud=0, H key.

const FLIGHT = ['gps', 'angle', 'acro'];
const CAMS = ['fpv', 'chase', 'line of sight'];
const REALMS = ['home fjords', 'painted range', 'mirror salt', 'stone forest', 'aurora ice', 'lumen deep'];
// the compass names the next destination, not where the drone is: "to <realm>" (built once, no per-frame strings)
const DEST = REALMS.map((n) => 'to ' + n);
const STATUS = ['', 'crashed', 'transit', 'landed', 'all realms visited'];

const H = {
  root: null, mode: null, tele: null, spd: null, agl: null, vs: null, home: null, tapeSt: null, tapeLab: null, barUp: null, barDn: null,
  hsStr: null, vsStr: null, homeStr: null, tapeStr: null, tapeTy: null, barStr: null, compName: null, compDist: null, comp: null, compText: null, status: null, rings: null, help: null,
  sl: null, sr: null, cl: null, cr: null, cc: null, ccx: null,
  modeStr: null, speedStr: null, aglStr: null, distStr: null, ringStr: null,
};
const last = new Int32Array(20).fill(-999);
const T = new Float64Array(4); // timer, visible, dpr, helpShown
export const visible = new Uint8Array(1);

const SZ = 76; // stick box CSS px
const VS_MAX = 300;                    // vertical speed strings: -30.0 .. 30.0 m/s in tenths
const HOME_MIN = 999, HOME_MAX = 4000; // height above take-off strings, metres
const TAPE_W = 46, TAPE_H = 150, TAPE_PPM = 6, TAPE_VS = 7; // tape: px, px per metre, m/s at the bar's end
const TAPE_PER = 10 * TAPE_PPM, TAPE_STRIP = TAPE_H + TAPE_PER; // one tick period (10 m) and the strip's height
const TAPE_LMIN = 100, TAPE_LMAX = 400; // tape labels every 10 m: -1000 .. 4000 m

// help: false skips the centred key help (the page shows its own start overlay)
export function attach(canvas, show, help) {
  if (typeof document === 'undefined') return;
  const parent = canvas && canvas.parentElement ? canvas.parentElement : document.body;
  const root = document.createElement('div');
  root.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:10;font:500 13px system-ui,-apple-system,"Segoe UI",sans-serif;' +
    'font-variant:all-small-caps;letter-spacing:0.08em;color:rgba(255,255,255,0.7);text-shadow:0 0 3px rgba(0,0,0,0.45);user-select:none';
  const el = (css) => { const d = document.createElement('div'); d.style.cssText = 'position:absolute;white-space:pre;' + css; root.appendChild(d); return d; };
  H.mode = el('left:18px;top:14px');
  H.status = el('left:0;right:0;top:44px;text-align:center;font-size:15px');
  H.rings = el('right:18px;top:14px');
  H.tele = el('left:50%;bottom:18px;transform:translateX(-50%);text-align:center;font-size:15px');
  H.compText = el('left:0;right:0;top:30px;text-align:center;font-size:11px');
  const span = (p, css) => { const d = document.createElement('span'); d.style.cssText = css; p.appendChild(d); return d; };
  // DJI Fly style telemetry: horizontal speed, vertical speed with its arrow, height above take-off, above ground
  H.spd = span(H.tele, ''); H.vs = span(H.tele, 'margin-left:2.2em'); H.home = span(H.tele, 'margin-left:2.2em');
  H.agl = span(H.tele, 'margin-left:2.2em');
  H.compName = span(H.compText, ''); H.compDist = span(H.compText, 'margin-left:1em');
  const dpr = Math.min(2, (globalThis.devicePixelRatio || 1));
  T[2] = dpr;
  const cv = (css, w, h) => {
    const c = document.createElement('canvas'); c.width = Math.round(w * dpr); c.height = Math.round(h * dpr);
    c.style.cssText = 'position:absolute;width:' + w + 'px;height:' + h + 'px;' + css; root.appendChild(c);
    const x = c.getContext('2d'); x.setTransform(dpr, 0, 0, dpr, 0, 0); return x;
  };
  H.cl = cv('left:18px;bottom:16px', SZ, SZ);
  H.cr = cv('right:18px;bottom:16px', SZ, SZ);
  H.ccx = cv('left:50%;top:12px;margin-left:-90px', 180, 16);
  // altitude tape (height above take-off, 6 px per metre) with the climb-rate bar beside it. The ticks repeat every
  // 10 m, so they are drawn once on a strip one period taller than the box; the strip and its four labels scroll
  // by prebuilt transform strings and the bars scale the same way: no canvas drawing (whose number arguments
  // allocate) on the frame path
  const tb = el('right:22px;top:50%;margin-top:-' + (TAPE_H >> 1) + 'px;width:' + TAPE_W + 'px;height:' + TAPE_H + 'px;overflow:hidden');
  const mv = document.createElement('div');
  mv.style.cssText = 'position:absolute;left:0;top:0;width:' + TAPE_W + 'px;height:' + TAPE_STRIP + 'px;will-change:transform';
  tb.appendChild(mv);
  const strip = (p, css, w, h) => {
    const c = document.createElement('canvas'); c.width = Math.round(w * dpr); c.height = Math.round(h * dpr);
    c.style.cssText = 'position:absolute;left:0;top:0;width:' + w + 'px;height:' + h + 'px;' + css; p.appendChild(c);
    const x = c.getContext('2d'); x.setTransform(dpr, 0, 0, dpr, 0, 0); return x;
  };
  const tc = strip(mv, '', TAPE_W, TAPE_STRIP);
  tc.fillStyle = 'rgba(255,255,255,0.4)';
  for (let j = 0; j * TAPE_PPM < TAPE_STRIP; j++) {
    const w = j % 10 === 0 ? 14 : j % 5 === 0 ? 10 : 6;
    tc.fillRect(TAPE_W - w, j * TAPE_PPM, w, 1);
  }
  H.tapeLab = [];
  for (let i = 0; i < 4; i++) {
    const d = document.createElement('div');
    d.style.cssText = 'position:absolute;right:16px;top:' + (i * TAPE_PER - 6) + 'px;font-size:10px;line-height:12px;letter-spacing:0';
    mv.appendChild(d); H.tapeLab.push(d);
  }
  H.tapeSt = mv.style;
  const mid = TAPE_H >> 1;
  const fc = strip(tb, '', TAPE_W, TAPE_H);
  fc.fillStyle = 'rgba(255,255,255,0.85)'; fc.fillRect(TAPE_W - 20, mid, 20, 1);
  fc.fillStyle = 'rgba(255,255,255,0.3)'; fc.fillRect(1, mid - 70, 5, 1); fc.fillRect(1, mid + 70, 5, 1);
  const bar = (top, origin) => {
    const d = document.createElement('div');
    d.style.cssText = 'position:absolute;left:2px;top:' + top + 'px;width:3px;height:70px;background:rgba(255,255,255,0.85);' +
      'transform-origin:50% ' + origin + ';transform:scaleY(0)';
    tb.appendChild(d); return d.style;
  };
  H.barUp = bar(mid - 70, '100%'); H.barDn = bar(mid, '0');
  H.help = el('left:50%;top:50%;transform:translate(-50%,-50%);text-align:left;font-size:14px;line-height:1.7;' +
    'transition:opacity 1.5s ease;opacity:' + (help === false ? '0' : '1'));
  H.help.textContent =
    'left stick: w climb / throttle up, s descend, a d yaw      right stick: arrows forward, back, left, right\n' +
    'keys are spring-centred sticks: tap to nudge, hold to ramp, let go to centre      shift  fine control\n' +
    'f  flight mode (gps / angle / acro)      x  normal / sport      space  boost (gps)\n' +
    'c  camera (fpv / chase / line of sight)      q e  gimbal tilt      r  reset\n' +
    '1-6  jump to a realm      n  next realm      h  hud      m  mute      p  controller settings\n' +
    'gamepads and usb rc transmitters work; map them in settings (p). mode 2 by default.';
  parent.appendChild(root);
  H.root = root;
  setTimeout(() => { if (H.help) H.help.style.opacity = '0'; }, 12000);

  // string tables
  H.modeStr = [];
  for (let f = 0; f < 3; f++) for (let s = 0; s < 2; s++) for (let c = 0; c < 3; c++) {
    const sub = f === 0 ? (s ? ' sport' : ' normal') : '';
    H.modeStr.push(FLIGHT[f] + sub + '   ' + CAMS[c]);
  }
  H.speedStr = []; H.aglStr = [];
  for (let i = 0; i <= 999; i++) { H.speedStr.push('h.s ' + i + ' m/s'); H.aglStr.push('agl ' + i + ' m'); }
  H.hsStr = [];
  for (let i = 0; i <= 300; i++) H.hsStr.push('h.s ' + (i / 10).toFixed(1) + ' m/s');
  H.vsStr = [];
  for (let i = -VS_MAX; i <= VS_MAX; i++) H.vsStr.push('v.s ' + (i > 0 ? '\u2191 ' : i < 0 ? '\u2193 ' : '') + (Math.abs(i) / 10).toFixed(1) + ' m/s');
  H.homeStr = [];
  for (let i = -HOME_MIN; i <= HOME_MAX; i++) H.homeStr.push('h ' + i + ' m');
  H.tapeStr = [];
  for (let i = -TAPE_LMIN; i <= TAPE_LMAX; i++) H.tapeStr.push(String(i * 10));
  H.tapeTy = []; H.barStr = [];
  for (let r = 0; r < TAPE_PER; r++) H.tapeTy.push('translateY(' + (r - TAPE_PER) + 'px)');
  for (let i = 0; i <= 70; i++) H.barStr.push('scaleY(' + (i / 70).toFixed(4) + ')');
  H.distStr = [];
  for (let i = 0; i <= 300; i++) H.distStr.push((i / 10).toFixed(1) + ' km');
  H.ringStr = [];
  for (let i = 0; i <= 999; i++) H.ringStr.push('rings ' + i);
  visible[0] = show ? 1 : 0;
  last.fill(-999);
  root.style.display = show ? 'block' : 'none';
}

export function toggle() {
  if (!H.root) return;
  visible[0] = visible[0] ? 0 : 1;
  last.fill(-999);
  H.root.style.display = visible[0] ? 'block' : 'none';
}
export function hideHelp() { if (H.help) H.help.style.opacity = '0'; }

// x, y: dot centre in integer pixels (Smis: nothing is boxed for the canvas calls)
function drawStick(c, x, y) {
  c.clearRect(0, 0, SZ, SZ);
  c.strokeStyle = 'rgba(255,255,255,0.45)';
  c.lineWidth = 1;
  c.beginPath(); c.arc(SZ * 0.5, SZ * 0.5, SZ * 0.5 - 2, 0, 6.2832); c.stroke();
  c.beginPath(); c.moveTo(SZ * 0.5, 6); c.lineTo(SZ * 0.5, SZ - 6); c.moveTo(6, SZ * 0.5); c.lineTo(SZ - 6, SZ * 0.5);
  c.strokeStyle = 'rgba(255,255,255,0.18)'; c.stroke();
  c.fillStyle = 'rgba(255,255,255,0.8)';
  c.beginPath(); c.arc(x, y, 4, 0, 6.2832); c.fill();
}

// x: tick position in integer pixels; has: target exists
function drawCompass(x, has) {
  const c = H.ccx;
  c.clearRect(0, 0, 180, 16);
  c.fillStyle = 'rgba(255,255,255,0.35)';
  c.fillRect(10, 8, 160, 1);
  c.fillRect(89.5, 4, 1, 9);
  if (!has) return;
  c.fillStyle = 'rgba(255,255,255,0.85)';
  c.fillRect(x - 1, 2, 2, 12);
}

export const ARG = new Float64Array(8); // [dt, speed m/s, height above ground m, distance km, compass rel rad, vertical speed m/s, height above take-off m]

// per frame. phys: physical sticks [LX, LY, RX, RY]
export function update(phys, flight, sport, cam, status, realm, rings) {
  if (!H.root || !visible[0]) return;
  const dt = ARG[0], speed = ARG[1], agl = ARG[2], distKm = ARG[3], rel = ARG[4];
  const r0 = SZ * 0.5 - 7;
  const xl = (SZ * 0.5 + phys[0] * r0) | 0, yl = (SZ * 0.5 - phys[1] * r0) | 0;
  const xr = (SZ * 0.5 + phys[2] * r0) | 0, yr = (SZ * 0.5 - phys[3] * r0) | 0;
  if (xl !== last[6] || yl !== last[7]) { last[6] = xl; last[7] = yl; drawStick(H.cl, xl, yl); }
  if (xr !== last[8] || yr !== last[9]) { last[8] = xr; last[9] = yr; drawStick(H.cr, xr, yr); }
  let cx = 90 - rel / (Math.PI * 0.5) * 80;
  cx = (cx < 10 ? 10 : cx > 170 ? 170 : cx) | 0;
  if (cx !== last[10] || realm !== last[11]) { last[10] = cx; last[11] = realm; drawCompass(cx, realm >= 0); }
  // tape: every frame it moves a pixel (the climb you see in the picture, read off the side)
  const vz = ARG[5], home = ARG[6];
  // (clamps with Math.min/max: an if that assigns a constant to a Math.round result makes a tagged phi, which
  // boxes the double every frame)
  const ho = Math.max(-999 * TAPE_PPM, Math.min(4000 * TAPE_PPM, Math.round(home * TAPE_PPM)));
  const vb = Math.max(-70, Math.min(70, Math.round(vz / TAPE_VS * 70)));
  if (ho !== last[12]) {
    last[12] = ho;
    // the strip's row 0 is a 10 m tick; put it r - PER px above the box top so the metre at the centre line is ho
    const a = ho + (TAPE_H >> 1), r = ((a % TAPE_PER) + TAPE_PER) % TAPE_PER;
    if (r !== last[16]) { last[16] = r; H.tapeSt.transform = H.tapeTy[r]; }
    const k0 = ((a - r) / TAPE_PER | 0) + 1; // label i (strip row i * PER) reads (k0 - i) * 10 m
    if (k0 !== last[17]) {
      last[17] = k0;
      for (let i = 0; i < 4; i++) {
        const li = k0 - i;
        H.tapeLab[i].textContent = li >= -TAPE_LMIN && li <= TAPE_LMAX ? H.tapeStr[li + TAPE_LMIN] : '';
      }
    }
  }
  if (vb !== last[13]) { last[13] = vb; H.barUp.transform = H.barStr[vb > 0 ? vb : 0]; H.barDn.transform = H.barStr[vb < 0 ? -vb : 0]; }
  T[0] += dt;
  if (T[0] < 0.25) return;
  T[0] = 0;
  const mi = (flight * 2 + (sport ? 1 : 0)) * 3 + cam;
  if (mi !== last[0]) { last[0] = mi; H.mode.textContent = H.modeStr[mi]; }
  let s = Math.round(speed * 10); if (s > 9990) s = 9990; if (s < 0) s = 0;
  let a = Math.round(agl); if (a > 999) a = 999; if (a < 0) a = 0;
  if (s !== last[1]) { last[1] = s; H.spd.textContent = s <= 300 ? H.hsStr[s] : H.speedStr[(s / 10) | 0]; }
  if (a !== last[2]) { last[2] = a; H.agl.textContent = H.aglStr[a]; }
  const v = Math.max(-VS_MAX, Math.min(VS_MAX, Math.round(vz * 10)));
  if (v !== last[14]) { last[14] = v; H.vs.textContent = H.vsStr[v + VS_MAX]; }
  const hh = Math.max(-HOME_MIN, Math.min(HOME_MAX, Math.round(home)));
  if (hh !== last[15]) { last[15] = hh; H.home.textContent = H.homeStr[hh + HOME_MIN]; }
  if (status !== last[3]) { last[3] = status; H.status.textContent = STATUS[status]; }
  let d = Math.round(distKm * 10); if (d > 300) d = 300;
  const ck = realm < 0 ? -1 : realm * 1000 + d;
  if (ck !== last[4]) {
    last[4] = ck;
    H.compName.textContent = realm < 0 ? '' : DEST[realm];
    H.compDist.textContent = realm < 0 ? '' : H.distStr[d];
  }
  let r = rings > 999 ? 999 : rings;
  if (r !== last[5]) { last[5] = r; H.rings.textContent = H.ringStr[r]; }
}
