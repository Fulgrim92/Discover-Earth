// node bake.mjs <dir with <asset>/m.gltf> <out dir> [name ...]: renders the pieces listed in pieces.json (headless).
import { createRequire } from 'node:module';
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
const require = createRequire(import.meta.url);
let pw; try { pw = require('playwright'); } catch { pw = require(require.resolve('playwright', { paths: ['/usr/lib/node_modules', '/usr/local/lib/node_modules'] })); }
const here = path.dirname(new URL(import.meta.url).pathname), root = path.resolve(here, '../../../..');
const [src, out, ...only] = process.argv.slice(2);
fs.mkdirSync(out, { recursive: true });
const types = { '.html': 'text/html', '.js': 'text/javascript', '.jpg': 'image/jpeg' };
const server = http.createServer((q, s) => {
  const u = decodeURIComponent(q.url.split('?')[0]), base = u.startsWith('/src/') ? src : root;
  const f = path.join(base, u.startsWith('/src/') ? u.slice(5) : u);
  if (!f.startsWith(path.resolve(base)) || !fs.existsSync(f)) { s.writeHead(404); return s.end(); }
  s.writeHead(200, { 'content-type': types[path.extname(f)] || 'application/octet-stream' }); fs.createReadStream(f).pipe(s);
}).listen(0);
const b = await pw.chromium.launch({ args: ['--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist'] });
const page = await b.newPage();
page.on('console', (m) => m.text().includes('_arm_') || m.text().includes('404') || m.text().includes('GL Driver') || console.log('[page]', m.text())); page.on('pageerror', (e) => console.log('[error]', e.message));
await page.goto(`http://localhost:${server.address().port}/web/halcyon/tools/flora-bake/bake.html`);
await page.waitForFunction(() => window.bake);
for (const g of JSON.parse(fs.readFileSync(path.join(here, 'pieces.json'), 'utf8'))) {
  const shots = g.shots.filter((s) => !only.length || only.includes(s.name)); if (!shots.length && !(g.k && !only.length)) continue;
  console.log(g.asset, JSON.stringify(await page.evaluate(([u, n]) => bake.load(u, n), [`/src/${g.asset}/m.gltf`, g.node])));
  if (g.k) {
    const c = await page.evaluate((k) => bake.clusters(k), g.k);
    fs.writeFileSync(`${out}/${g.asset}.json`, JSON.stringify({ clusters: c, wood: await page.evaluate((n) => bake.wood(n), g.wood) }));
    console.log(g.asset, c.length, 'clusters, radius', c.map((q) => q.r.toFixed(2)).slice(0, 8).join(' '));
  }
  for (const s of shots) {
    const o = await page.evaluate((q) => bake.shot(q), s);
    o.png.forEach((p, i) => fs.writeFileSync(`${out}/${s.name}_${['col', 'nor', 'dep'][i]}.png`, Buffer.from(p.split(',')[1], 'base64')));
    console.log(s.name, o.n, 'triangles, half size', o.hw.toFixed(2), o.hh.toFixed(2), 'depth', o.dz.toFixed(2), 'cluster r', o.r.toFixed(2));
  }
}
await b.close(); server.close();
