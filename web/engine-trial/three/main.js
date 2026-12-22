// Engine trial: the real Saksun valley (Copernicus DEM, Sentinel-2 albedo, ambientCG scans) in three.js r188
// WebGPURenderer, using only stock three.js parts (SkyMesh, WaterMesh, PMREM, shadows, bloom, FXAA).
// It answers one question: what does moving HALCYON onto three.js buy visually, and what does it not?
//
// URL: ?view=valley|lagoon|overview|tjornuvik|cliff  &light=gold|noon  &w=1920&h=1080  &webgl=1 (WebGL2 backend)
// window.trial.render(view, light) renders one frame and resolves when it is on the canvas.
import * as THREE from 'three/webgpu';
import {
	Fn, texture, uniform, vec2, vec3, vec4, float, mix, smoothstep, clamp, abs, pow, max, normalize,
	positionWorld, normalWorldGeometry, transformNormalToView, mx_fractal_noise_float, pass, renderOutput,
	fog, color, exp, length, cameraPosition, saturate, dot,
} from 'three/tsl';
import { SkyMesh } from 'three/addons/objects/SkyMesh.js';
import { bloom } from 'three/addons/tsl/display/BloomNode.js';
import { fxaa } from 'three/addons/tsl/display/FXAANode.js';

const q = new URLSearchParams(location.search);
const W = +(q.get('w') || 1920), H = +(q.get('h') || 1080);
const MAT = '../../../content/materials/';

const meta = await (await fetch('./data/meta.json')).json();
const N = meta.n, [EX, EZ] = meta.extent_m;
const heights = new Float32Array(await (await fetch('./data/height.f32')).arrayBuffer());

const SCENE = q.get('scene') || 'saksun';
const renderer = new THREE.WebGPURenderer({ antialias: false, logarithmicDepthBuffer: SCENE !== 'cove', forceWebGL: q.get('webgl') === '1' });
renderer.setPixelRatio(1);
renderer.setSize(W, H);
renderer.toneMapping = THREE.NeutralToneMapping;
renderer.toneMappingExposure = 1.0;
renderer.shadowMap.enabled = true;
renderer.shadowMap.type = THREE.PCFShadowMap;
document.body.appendChild(renderer.domElement);
await renderer.init();
renderer.backend.device?.lost.then((i) => console.log('DEVICE LOST', i.reason, i.message));

console.log('step init done');
const loader = new THREE.TextureLoader();
const tex = async (url, srgb) => {
	const t = await loader.loadAsync(url);
	t.wrapS = t.wrapT = THREE.RepeatWrapping;
	t.colorSpace = srgb ? THREE.SRGBColorSpace : THREE.NoColorSpace;
	t.anisotropy = 8;
	t.flipY = false;
	return t;
};
const [gA, gN, rA, rN, sA, sN, mA, mN, sat, waterN] = await Promise.all([
	tex(MAT + 'grass/albedo.jpg', true), tex(MAT + 'grass/normal.jpg'),
	tex(MAT + 'rock/albedo.jpg', true), tex(MAT + 'rock/normal.jpg'),
	tex(MAT + 'shore/albedo.jpg', true), tex(MAT + 'shore/normal.jpg'),
	tex(MAT + 'moss/albedo.jpg', true), tex(MAT + 'moss/normal.jpg'),
	tex('./data/satellite.jpg', true), tex('./data/waternormals.jpg'),
]);
sat.wrapS = sat.wrapT = THREE.ClampToEdgeWrapping;

console.log('step textures done');
const scene = new THREE.Scene();

// ---------- terrain mesh ----------
const geo = new THREE.BufferGeometry();
const pos = new Float32Array(N * N * 3);
for (let j = 0; j < N; j++) for (let i = 0; i < N; i++) {
	const k = (j * N + i) * 3;
	pos[k] = -EX / 2 + (i * EX) / (N - 1);
	pos[k + 1] = Math.max(heights[j * N + i], -8);
	pos[k + 2] = -EZ / 2 + (j * EZ) / (N - 1);
}
const idx = new Uint32Array((N - 1) * (N - 1) * 6);
let p = 0;
for (let j = 0; j < N - 1; j++) for (let i = 0; i < N - 1; i++) {
	const a = j * N + i, b = a + 1, c = a + N, d = c + 1;
	idx.set([a, c, b, b, c, d], p); p += 6;
}
geo.setAttribute('position', new THREE.BufferAttribute(pos, 3));
geo.setIndex(new THREE.BufferAttribute(idx, 1));
geo.computeVertexNormals();
const heightAt = (x, z) => {
	const fi = THREE.MathUtils.clamp((x + EX / 2) / EX * (N - 1), 0, N - 1.001);
	const fj = THREE.MathUtils.clamp((z + EZ / 2) / EZ * (N - 1), 0, N - 1.001);
	const i = Math.floor(fi), j = Math.floor(fj), u = fi - i, v = fj - j;
	const h = (a, b) => heights[b * N + a];
	return (h(i, j) * (1 - u) + h(i + 1, j) * u) * (1 - v) + (h(i, j + 1) * (1 - u) + h(i + 1, j + 1) * u) * v;
};

// ---------- terrain material: satellite albedo at macro scale, scanned materials for detail ----------
// Mean linear albedo of each scan (measured from the 1K JPGs); detail = scan / mean, so the satellite sets
// the colour of every 15 m patch and the scan only adds structure below that.
const MEAN = { grass: [0.1217, 0.1559, 0.032], rock: [0.0063, 0.0121, 0.0145], shore: [0.2231, 0.2096, 0.1701], moss: [0.0703, 0.1339, 0.0104] };
const lum = (m) => 0.2126 * m[0] + 0.7152 * m[1] + 0.0722 * m[2];
// greyscale detail ratio: averages 1 over the scan, so the satellite keeps the colour
const detail = (sample, m) => vec3(clamp(dot(sample.rgb, vec3(0.2126, 0.7152, 0.0722)).div(lum(m)), 0, 3));

const terrainMat = new THREE.MeshStandardNodeMaterial({ roughness: 0.92, metalness: 0 });
const wp = positionWorld;
const Ng = normalWorldGeometry;
const satUV = vec2(wp.x.div(EX).add(0.5), wp.z.div(EZ).add(0.5));
// anti-tiling: two scales of each scan, blended by low-frequency noise
const n1 = mx_fractal_noise_float(wp.mul(0.012), 3, 2.0, 0.5).mul(0.5).add(0.5).toVar();
const n2 = mx_fractal_noise_float(wp.mul(0.11), 2, 2.0, 0.5).toVar();
const planar = (t, s, rot) => {
	const a = texture(t, wp.xz.div(s));
	const b = texture(t, vec2(wp.x.mul(0.8).sub(wp.z.mul(0.6)), wp.x.mul(0.6).add(wp.z.mul(0.8))).div(s * 2.7).add(rot));
	return mix(a, b, smoothstep(0.35, 0.65, n1));
};
const triW = pow(abs(Ng), vec3(4)).toVar();
const triWn = triW.div(triW.x.add(triW.y).add(triW.z));
const tri = (t, s) => texture(t, wp.zy.div(s)).mul(triWn.x).add(texture(t, wp.xz.div(s)).mul(triWn.y)).add(texture(t, wp.xy.div(s)).mul(triWn.z));

const slope = Ng.y;
// basalt: steep faces, plus the Faroese trap ledges (lava layers ~12-20 m thick) as bands on mid slopes
const band = abs(wp.y.div(15.0).add(n1.mul(1.6)).fract().sub(0.5)).mul(2.0);
const ledge = smoothstep(0.80, 0.92, band).mul(smoothstep(0.95, 0.80, slope)).mul(smoothstep(30.0, 80.0, wp.y));
const rockW = max(smoothstep(0.78, 0.60, slope.add(n2.mul(0.10))), ledge).toVar();
const shoreW = smoothstep(5.0, 1.5, wp.y.add(n2.mul(1.5))).mul(rockW.oneMinus()).toVar();
const mossW = smoothstep(0.45, 0.75, n1.add(n2.mul(0.2))).mul(0.6).toVar();

const satRaw = texture(sat, satUV).rgb;
// Sentinel-2 May median reads greyer than the summer photos: push chroma a little, keep luminance
const satC = mix(vec3(dot(satRaw, vec3(0.2126, 0.7152, 0.0722))), satRaw, 1.7).max(0.004).toVar();
const grassD = mix(detail(planar(gA, 2.5, 0.31), MEAN.grass), detail(planar(mA, 2.0, 0.71), MEAN.moss), mossW);
const vegC = satC.mul(mix(vec3(1), grassD, 0.85));
// cliffs: dark basalt, a little of the satellite colour so wet green ledges survive
const rockC = mix(vec3(0.045, 0.045, 0.043), satC, 0.35).mul(mix(vec3(1), detail(tri(rA, 7.0), MEAN.rock), 0.9));
const shoreC = vec3(0.09, 0.085, 0.075).mul(mix(vec3(1), detail(planar(sA, 1.6, 0.17), MEAN.shore), 0.8));
terrainMat.colorNode = mix(mix(vegC, shoreC, shoreW), rockC, rockW);
terrainMat.roughnessNode = mix(float(0.95), float(0.75), rockW);

// normals: whiteout-style blend of the scans' tangent normals onto the geometric normal (world space)
const tsn = (t, s, rot) => planar(t, s, rot).xyz.mul(2).sub(1);
const flatN = (n) => vec3(n.x, float(0), n.y.negate());
const triN = (t, s) => {
	const x = texture(t, wp.zy.div(s)).xyz.mul(2).sub(1), y = texture(t, wp.xz.div(s)).xyz.mul(2).sub(1), z = texture(t, wp.xy.div(s)).xyz.mul(2).sub(1);
	return vec3(0, x.y, x.x).mul(triWn.x).add(vec3(y.x, 0, y.y).mul(triWn.y)).add(vec3(z.x, z.y, 0).mul(triWn.z));
};
const vegN = mix(flatN(tsn(gN, 2.5, 0.31)), flatN(tsn(mN, 2.0, 0.71)), mossW);
const pert = mix(mix(vegN.mul(0.8), flatN(tsn(sN, 1.6, 0.17)), shoreW), triN(rN, 7.0).mul(1.4), rockW);
terrainMat.normalNode = transformNormalToView(normalize(Ng.add(pert)));

const terrain = new THREE.Mesh(geo, q.get('mat') === '0' ? new THREE.MeshStandardNodeMaterial({ color: 0x557744 }) : terrainMat);
terrain.receiveShadow = terrain.castShadow = true;
let ground = { heightAt, views: {} };
if (SCENE === 'cove') ground = await (await import('./cove.js')).buildCove({ scene, tex, MAT });
else scene.add(terrain);

// ---------- sea ----------
const waterMat = new THREE.MeshPhysicalNodeMaterial({ color: 0x0a2a33, roughness: 0.16, metalness: 0, ior: 1.33 });
{
	const a = texture(waterN, wp.xz.div(23.0)).xyz.mul(2).sub(1), b = texture(waterN, vec2(wp.z, wp.x.negate()).div(71.0)).xyz.mul(2).sub(1);
	const d = smoothstep(9000.0, 300.0, length(wp.sub(cameraPosition))).mul(SCENE === 'cove' ? 0.10 : 0.06).add(0.03); // calmer with distance (no aliasing)
	waterMat.normalNode = transformNormalToView(normalize(vec3(0, 1, 0).add(vec3(a.x.add(b.x), 0, a.y.add(b.y)).mul(d))));
}
// rotate the geometry, not the mesh: transformNormalToView() expects object space = world space
const water = new THREE.Mesh(new THREE.PlaneGeometry(60000, 60000).rotateX(-Math.PI / 2), waterMat);
water.receiveShadow = true;
water.position.y = 0.4;
if (q.get('water') !== '0') scene.add(water);

// ---------- sky, sun, image-based light ----------
const sky = new SkyMesh();
sky.scale.setScalar(80000);
sky.rayleigh.value = 1.0;
sky.mieCoefficient.value = 0.004;
sky.mieDirectionalG.value = 0.8;
sky.cloudCoverage.value = 0.45;
sky.cloudDensity.value = 0.5;
if (q.get('sky') !== '0') scene.add(sky);

const sun = new THREE.DirectionalLight(0xffffff, 3.2);
sun.castShadow = q.get('shadow') !== '0';
const SM = +(q.get('sm') || 4096);
sun.shadow.mapSize.set(SM, SM);
sun.shadow.bias = -0.0004;
sun.shadow.normalBias = 2;
const sc = sun.shadow.camera;
const SR = SCENE === 'cove' ? 160 : 9000;
sc.left = sc.bottom = -SR; sc.right = sc.top = SR; sc.near = 100; sc.far = 40000;
if (SCENE === 'cove') { sun.shadow.normalBias = 0.05; sun.shadow.bias = -0.0002; }
scene.add(sun, sun.target);

const pmrem = new THREE.PMREMGenerator(renderer);
const envScene = new THREE.Scene();
const envSky = new SkyMesh();
envSky.scale.setScalar(1000);
// the glow round the sun overflows the filtered cube map; the DirectionalLight carries that energy anyway
envSky.material.colorNode = vec4(clamp(vec4(envSky.material.colorNode).rgb, 0, 1.5), 1);
envScene.add(envSky);
let envRT = null;

// aerial perspective: distance haze tinted towards the sun, thicker low down
const hazeCol = uniform(new THREE.Color(0xb8c4cf));
const sunHazeCol = uniform(new THREE.Color(0xf2d2a8));
const sunDirU = uniform(new THREE.Vector3(0, 1, 0));
const hazeDensity = uniform(0.00009);
const fogNode = Fn(() => {
	const d = length(wp.sub(cameraPosition));
	const vdir = wp.sub(cameraPosition).div(d);
	const hfall = exp(max(wp.y, 0).mul(-1 / 900)).mul(0.8).add(0.2);
	const f = exp(d.mul(hazeDensity).mul(hfall).negate()).oneMinus();
	const toward = pow(saturate(dot(vdir, sunDirU)), 6);
	return fog(mix(hazeCol, sunHazeCol, toward), f);
})();
if (q.get('fog') !== '0') scene.fogNode = fogNode;

const LIGHTS = {
	// golden hour like HALCYON's Home Fjords (sun 12 deg) from the west-south-west
	gold: { elev: 12, az: 250, sun: 0xffd6a8, I: 4.5, haze: 0xbfc5c9, sunHaze: 0xf5c896, dens: 0.00010, cover: 0.45 },
	// soft Faroese noon under broken cloud
	noon: { elev: 38, az: 190, sun: 0xfff4e8, I: 3.4, haze: 0xb6c3cf, sunHaze: 0xdfe3e6, dens: 0.00008, cover: 0.55 },
};
const setLight = (name) => {
	const L = LIGHTS[name] || LIGHTS.gold;
	const phi = THREE.MathUtils.degToRad(90 - L.elev), th = THREE.MathUtils.degToRad(L.az);
	// azimuth from north, clockwise; +X east, +Z south
	const dir = new THREE.Vector3().setFromSphericalCoords(1, phi, 0);
	dir.set(Math.sin(th) * Math.sin(phi), Math.cos(phi), -Math.cos(th) * Math.sin(phi));
	for (const s of [sky, envSky]) { s.sunPosition.value.copy(dir); s.cloudCoverage.value = L.cover; s.showSunDisc.value = s === sky ? 1 : 0; }
	sunDirU.value.copy(dir);
	sun.color.set(L.sun); sun.intensity = L.I;
	sun.position.copy(dir).multiplyScalar(SCENE === 'cove' ? 2000 : 20000); sun.target.position.set(0, 0, 0);
	hazeCol.value.set(L.haze); sunHazeCol.value.set(L.sunHaze); hazeDensity.value = L.dens;
	if (envRT) envRT.dispose();
	if (q.get('env') !== '0') { envRT = pmrem.fromScene(envScene, 0, 1, 2000); scene.environment = envRT.texture; }
	scene.environmentIntensity = 0.6;
};

// ---------- camera and views ----------
const camera = new THREE.PerspectiveCamera(55, W / H, SCENE === 'cove' ? 0.3 : 2, 70000);
const VIEWS = Object.fromEntries(meta.views.map((v) => [v.name, v]));
// a low oblique over the Tjornuvik cliffs, framed like HALCYON's Home Fjords shot
VIEWS.cliff = { pos: [3400, 520, -2600], look_at: [400, 80, -6200] };
Object.assign(VIEWS, ground.views);
const setView = (name) => {
	const v = VIEWS[name] || VIEWS.valley;
	camera.position.fromArray(v.pos);
	camera.position.y = Math.max(camera.position.y, ground.heightAt(v.pos[0], v.pos[2]) + 2);
	camera.lookAt(new THREE.Vector3().fromArray(v.look_at));
	camera.updateMatrixWorld();
};

// ---------- post ----------
const pipe = new THREE.RenderPipeline(renderer);
const sp = pass(scene, camera);
const sceneColor = sp.getTextureNode('output');
const lit = sceneColor.add(bloom(sceneColor, 0.12, 0.35, 0.85));
pipe.outputColorTransform = false;
pipe.outputNode = fxaa(renderOutput(lit));

window.trial = {
	async render(view, light) {
		console.log('step render');
		setLight(light || q.get('light') || 'gold');
		console.log('step light');
		setView(view || q.get('view') || 'valley');
		await renderer.compileAsync(scene, camera);
		if (q.get('post') === '0') renderer.render(scene, camera); else pipe.render();
		const png = renderer.domElement.toDataURL('image/png');
		return { png, backend: renderer.backend.isWebGPUBackend ? 'webgpu' : 'webgl2' };
	},
	heightAt,
};
console.log('step ready');
window.trialReady = true;
