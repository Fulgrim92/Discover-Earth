// tools/tcost.mjs: relative cost of the deferred terrain shading pass (tshade) at fixed cameras, before and after a
// change. Each camera of a step list is rendered as a static staged shot (main.js staged=1) and its terrain shade stage
// is submitted reps times on its own; the median wall time is compared (the minimum is kept in the JSON too). SwiftShader is a CPU rasteriser: absolute times
// mean nothing, ratios between two builds at the same camera do (run both in the same session, nothing else busy).
// fph=1080 (default here) scales the detail footprint so a small frame does the per-pixel work of a 1080p one.
//
// Usage: node tools/tcost.mjs <steps.json> [--pages a.html,b.html] [--only n1,n2] [--reps 7] [--w 320 --h 180]
//          [--set k=v;k=v] [--fph 1080] [--tvars 0,1,2] [--work] [--stage clouds] [--out out/tcost]
// --stage clouds: time the cloud march instead (main.js creps=: the march pass alone, reps times; median wall time).
// Without --pages it measures dist/index.html. --tvars: in each page, time the pass once per profiling mask
// (terrain.wgsl tprof, View.skew.w) in interleaved rounds: the steadiest comparison, as SwiftShader times of one
// build drift by 10-20 % from page to page.
// SwiftShader runs every branch of a shader for every pixel (a uniform early return costs as much as the code after
// it), so these times measure the code a pixel could run, not the branches a GPU wave takes. --work measures that
// instead: a static shot with tcost=1 (fx/terrain.js), printing the estimated work per screen pixel when each 8x8
// tile (a 64-wide wave) pays for its most expensive pixel, in terrain.wgsl gCost units (2D value noise = 1); the
// JSON adds the per-pixel ideal (no divergence) and the terrain share of the screen. Deterministic: one run is enough. Writes <out>/tcost.json and prints one row per camera (ms per page and
// the ratio of each page to the first).
import { readFile, mkdir, writeFile } from 'node:fs/promises';
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
import { launch } from './shot.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const args = process.argv.slice(2);
const opt = (k, d) => { const i = args.indexOf(k); return i >= 0 ? args[i + 1] : d; };
const list = args.find((a) => a.endsWith('.json') && !a.startsWith('--')) || path.join(root, 'tools/shots/tcost.json');
const pages = (opt('--pages') || path.join(root, 'dist/index.html')).split(',').map((p) => path.resolve(p));
const only = opt('--only') ? opt('--only').split(',') : null;
const reps = +opt('--reps', 7), W = +opt('--w', 320), Hh = +opt('--h', 180), fph = opt('--fph', '1080');
const tvars = opt('--tvars', ''), nv = tvars ? tvars.split(',').length : 1, work = args.includes('--work');
const stage = opt('--stage', 'terrain');
const out = path.resolve(opt('--out', path.join(root, 'out/tcost')));
const extra = {};
if (opt('--set')) for (const kv of opt('--set').split(';')) { const i = kv.indexOf('='); extra[kv.slice(0, i)] = kv.slice(i + 1); }

const spec = JSON.parse(await readFile(list, 'utf8'));
await mkdir(out, { recursive: true });
const browser = await launch();
const rows = [];
try {
  for (const s of spec.shots) {
    if (only && !only.includes(s.name)) continue;
    const row = { shot: s.name, ms: [] };
    for (const pg of pages) {
      const params = Object.assign({}, spec.defaults || {}, s.params || {}, work ? { w: W, h: Hh, tcost: 1, fph } : stage === 'clouds' ? { w: W, h: Hh, staged: 1, reps: 1, creps: reps } : { w: W, h: Hh, staged: 1, reps, fph }, extra);
      if (tvars) params.tvars = tvars;
      const q = new URLSearchParams({ shot: '1' });
      for (const k in params) q.set(k, String(params[k]));
      const page = await browser.newPage({ viewport: { width: W, height: Hh }, deviceScaleFactor: 1 });
      const errors = [];
      page.on('pageerror', (e) => errors.push(e.message));
      page.on('console', (m) => { if (m.type() === 'error') errors.push(m.text()); });
      await page.goto(pathToFileURL(pg).href + '?' + q.toString());
      await page.waitForFunction(() => window.__halcyon && (window.__halcyon.ready || window.__halcyon.error), null, { timeout: 900000, polling: 250 });
      if (work) await page.waitForFunction(() => window.__halcyon.tcost || window.__halcyon.error, null, { timeout: 120000, polling: 250 });
      const st = await page.evaluate(() => ({ e: window.__halcyon.error, s: window.__halcyon.stages, w: window.__halcyon.tcost }));
      await page.close();
      if (st.e || errors.length) { console.error('FAIL ' + s.name + ' ' + pg + ': ' + (st.e || errors.join(' | '))); process.exitCode = 1; for (let m = 0; m < nv; m++) row.ms.push(null); continue; }
      if (work) { row.ms.push(+st.w.wavePerPx.toFixed(2)); (row.ideal = row.ideal || []).push(+st.w.idealPerPx.toFixed(2)); (row.share = row.share || []).push(+st.w.terrainShare.toFixed(3)); continue; }
      if (stage === 'clouds') { row.ms.push(+st.s['clouds march'].toFixed(1)); (row.min = row.min || []).push(+st.s['clouds march min'].toFixed(1)); continue; }
      for (let m = 0; m < nv; m++) {
        const k = 'terrain shade' + (m ? ' ' + m : '');
        row.ms.push(+st.s[k].toFixed(1)); (row.min = row.min || []).push(+st.s[k + ' min'].toFixed(1));
      }
    }
    rows.push(row);
    const r0 = row.ms[0];
    console.log(s.name.padEnd(24) + row.ms.map((m) => String(m).padStart(9)).join('') +
      (row.ms.length > 1 ? row.ms.slice(1).map((m) => (m && r0 ? (m / r0).toFixed(3) : '-').padStart(8)).join('') : ''));
  }
} finally { await browser.close(); }
await writeFile(path.join(out, 'tcost.json'), JSON.stringify({ pages, reps, w: W, h: Hh, fph, rows }, null, 1) + '\n');
