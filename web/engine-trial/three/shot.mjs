// Headless capture of the three.js trial (SwiftShader WebGPU, or ?webgl=1).
//   node shot.mjs out/dir view:light [view:light ...]   e.g. node shot.mjs out valley:gold lagoon:noon
// Env: W, H (default 1920x1080), WEBGL=1 for the WebGL2 backend.
import { createRequire } from 'node:module';
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';

const require = createRequire(import.meta.url);
let pw; try { pw = require('playwright'); } catch { pw = require(require.resolve('playwright', { paths: ['/usr/lib/node_modules', '/usr/local/lib/node_modules'] })); }
const { chromium } = pw;
const root = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../../..');
const [outDir, ...shots] = process.argv.slice(2);
fs.mkdirSync(outDir, { recursive: true });
const types = { '.html': 'text/html', '.js': 'text/javascript', '.json': 'application/json', '.jpg': 'image/jpeg', '.png': 'image/png' };
const server = http.createServer((req, res) => {
	const f = path.join(root, decodeURIComponent(req.url.split('?')[0]));
	if (!f.startsWith(root) || !fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.writeHead(404); return res.end(); }
	res.writeHead(200, { 'content-type': types[path.extname(f)] || 'application/octet-stream' });
	fs.createReadStream(f).pipe(res);
}).listen(0);
const port = server.address().port;
const W = +(process.env.W || 1920), H = +(process.env.H || 1080);
const browser = await chromium.launch({ args: ['--enable-unsafe-webgpu', '--enable-features=Vulkan', '--use-angle=swiftshader', '--use-webgpu-adapter=swiftshader', '--ignore-gpu-blocklist'] });
const page = await browser.newPage({ viewport: { width: W, height: H } });
page.on('console', (m) => console.log('[page]', m.text()));
page.on('pageerror', (e) => console.log('[pageerror]', e.message));
await page.goto(`http://localhost:${port}/web/engine-trial/three/index.html?w=${W}&h=${H}${process.env.Q ? '&' + process.env.Q : ''}${process.env.WEBGL ? '&webgl=1' : ''}`);
await page.waitForFunction(() => window.trialReady, null, { timeout: 300000 });
for (const s of shots) {
	const [view, light] = s.split(':');
	const t = Date.now();
	const info = await page.evaluate(([v, l]) => window.trial.render(v, l), [view, light]);
	const file = path.join(outDir, `${view}-${light}.png`);
	fs.writeFileSync(file, Buffer.from(info.png.split(',')[1], 'base64'));
	console.log(file, info.backend, ((Date.now() - t) / 1000).toFixed(1) + 's');
}
await browser.close();
server.close();
