// A 600 m stretch of Faroese-style coast built from Poly Haven photo-scanned assets (CC0): scanned coastal
// cliffs and rocks along the shore, scanned boulders and grass clumps on the plateau. This is the part a
// fully procedural single file cannot have, and the part three.js makes cheap (GLTFLoader, PBR, instancing).
import * as THREE from 'three/webgpu';
import { texture, vec2, vec3, float, mix, smoothstep, dot, clamp, positionWorld, normalWorldGeometry, normalize, transformNormalToView, mx_fractal_noise_float } from 'three/tsl';
import { GLTFLoader } from 'three/addons/loaders/GLTFLoader.js';

import { MeshoptSimplifier } from './node_modules/meshoptimizer/meshopt_simplifier.js';

const PH = './data/ph/';
// the scans are 0.4-1.8 M triangles; cut them to game size
async function simplify(root, tris) {
	await MeshoptSimplifier.ready;
	root.traverse((o) => {
		if (!o.isMesh) return;
		const g = o.geometry, idx = new Uint32Array(g.index.array);
		const [out] = MeshoptSimplifier.simplify(idx, g.attributes.position.array, 3, tris * 3, 0.05);
		g.setIndex(new THREE.BufferAttribute(out, 1));
	});
}
const load = (id) => new GLTFLoader().loadAsync(`${PH}${id}/${id}_1k.gltf`);

// seeded RNG (SplitMix32-style), so every capture is identical
function rng(seed) { let s = seed >>> 0; return () => { s = (s + 0x9e3779b9) >>> 0; let z = s; z = Math.imul(z ^ (z >>> 16), 0x85ebca6b); z = Math.imul(z ^ (z >>> 13), 0xc2b2ae35); return ((z ^ (z >>> 16)) >>> 0) / 4294967296; }; }

// shoreline: z = shore(x); land is z < shore(x) (north), sea south
const shore = (x) => 25 * Math.sin(x / 90) + 12 * Math.sin(x / 31 + 1.3);
const PLATEAU = 9.2;

export async function buildCove({ scene, tex, MAT }) {
	const R = rng(62);
	// ground: plateau that ends where the scanned cliffs stand, beach and seabed beyond
	const S = 700, G = 560;
	const geo = new THREE.PlaneGeometry(S, S, G, G);
	geo.rotateX(-Math.PI / 2);
	const p = geo.attributes.position;
	const hAt = (x, z) => {
		const d = shore(x) - z; // >0 on land
		const roll = 3.5 * Math.sin(x / 47 + z / 61) + 2.0 * Math.sin(x / 19 - z / 23) + 0.6 * Math.sin(x / 5.3 + z / 7.1);
		const land = PLATEAU + Math.max(0, -z) * 0.05 + roll * smooth(4, 40, d);
		const beach = -1.2 - Math.max(0, -d) * 0.08;
		return THREE.MathUtils.lerp(beach, land, smooth(-3, 4, d));
	};
	for (let i = 0; i < p.count; i++) p.setY(i, hAt(p.getX(i), p.getZ(i)));
	geo.computeVertexNormals();

	const [gA, gN, sA, sN] = await Promise.all([
		tex(MAT + 'grass/albedo.jpg', true), tex(MAT + 'grass/normal.jpg'), tex(MAT + 'shore/albedo.jpg', true), tex(MAT + 'shore/normal.jpg'),
	]);
	const wp = positionWorld, Ng = normalWorldGeometry;
	const n1 = mx_fractal_noise_float(wp.mul(0.03), 3, 2, 0.5).mul(0.5).add(0.5);
	const ga = mix(texture(gA, wp.xz.div(1.6)), texture(gA, vec2(wp.x.mul(0.8).sub(wp.z.mul(0.6)), wp.x.mul(0.6).add(wp.z.mul(0.8))).div(4.3)), smoothstep(0.35, 0.65, n1)).rgb;
	const lumG = dot(ga, vec3(0.2126, 0.7152, 0.0722)).div(0.142);
	// Saksun photo grass: olive-green, yellower on dry patches (measured from content/references/saksun)
	const grassC = mix(vec3(0.062, 0.085, 0.022), vec3(0.11, 0.105, 0.035), n1).mul(clamp(lumG, 0, 2.5));
	const sandC = vec3(0.05, 0.047, 0.042).mul(clamp(dot(texture(sA, wp.xz.div(1.2)).rgb, vec3(0.33)).div(0.2), 0, 2.5));
	const landW = smoothstep(PLATEAU - 4, PLATEAU - 1.5, wp.y);
	const mat = new THREE.MeshStandardNodeMaterial({ roughness: 0.95 });
	mat.colorNode = mix(sandC, grassC, landW);
	const gn = texture(gN, wp.xz.div(1.6)).xyz.mul(2).sub(1), sn = texture(sN, wp.xz.div(1.2)).xyz.mul(2).sub(1);
	const t = mix(sn, gn, landW);
	mat.normalNode = transformNormalToView(normalize(Ng.add(vec3(t.x, 0, t.y.negate()).mul(0.7))));
	const ground = new THREE.Mesh(geo, mat);
	ground.receiveShadow = ground.castShadow = true;
	scene.add(ground);

	const [cliff, rocks, boulder, grass] = await Promise.all(['coastal_cliff_02', 'coast_rocks_05', 'boulder_01', 'grass_medium_01'].map(load));
	const prep = (g) => { g.scene.traverse((o) => { if (o.isMesh) { o.castShadow = o.receiveShadow = true; } }); return g.scene; };
	prep(cliff); prep(rocks); prep(boulder);
	await simplify(cliff.scene, 60000); await simplify(rocks.scene, 15000); await simplify(boulder.scene, 6000);
	// the scans are pale limestone: pull them towards wet Faroese basalt
	for (const g of [cliff, rocks, boulder]) g.scene.traverse((o) => { if (o.isMesh) o.material.color.setRGB(0.30, 0.31, 0.33); });

	// scanned cliffs along the shore, face to the sea, base buried in the beach
	for (let x = -330; x <= 330; x += 13 + R() * 4) {
		const c = cliff.scene.clone();
		const slopeAng = Math.atan2(shore(x + 1) - shore(x - 1), 2);
		c.position.set(x, -1.5 - R(), shore(x) - 1);
		c.rotation.y = -slopeAng + (R() - 0.5) * 0.35 + (R() < 0.5 ? Math.PI : 0) * 0;
		c.scale.setScalar(0.95 + R() * 0.35);
		scene.add(c);
		if (R() < 0.8) {
			const r = rocks.scene.clone();
			r.position.set(x + (R() - 0.5) * 20, -1.0, shore(x) + 6 + R() * 10);
			r.rotation.y = R() * 6.28; r.scale.setScalar(1.2 + R() * 1.6);
			scene.add(r);
		}
	}
	// boulders on the plateau
	for (let i = 0; i < 60; i++) {
		const x = (R() - 0.5) * 600, z = shore(x) - 12 - R() * 250;
		const b = boulder.scene.clone();
		b.position.set(x, hAt(x, z) - 0.25, z); b.rotation.y = R() * 6.28; b.scale.setScalar(0.8 + R() * 2.5);
		scene.add(b);
	}
	// scanned grass clumps: instanced, dense near the cliff-top viewpoints
	const parts = [];
	grass.scene.updateMatrixWorld(true);
	grass.scene.traverse((o) => { if (o.isMesh && o.geometry.attributes.position.count < 1500) parts.push(o); });
	const COUNT = 26000, m4 = new THREE.Matrix4(), q = new THREE.Quaternion(), s = new THREE.Vector3(), v = new THREE.Vector3();
	for (const part of parts) {
		const geom = part.geometry.clone();
		geom.applyMatrix4(new THREE.Matrix4().makeTranslation(-part.matrixWorld.elements[12], 0, -part.matrixWorld.elements[14]));
		// blades take the ground's normal, so clumps are lit like the turf they stand in
		const nn = geom.attributes.normal; for (let i = 0; i < nn.count; i++) nn.setXYZ(i, 0, 1, 0);
		part.material.side = THREE.DoubleSide; part.material.transparent = false; part.material.alphaTest = 0.4; part.material.normalMap = null;
		part.material.metalnessMap = part.material.roughnessMap = null; part.material.metalness = 0; part.material.roughness = 0.9;
		part.material.color.setRGB(1.5, 1.6, 0.9);
		const im = new THREE.InstancedMesh(geom, part.material, Math.floor(COUNT / parts.length));
		for (let i = 0; i < im.count; i++) {
			const ang = R() * 6.28, rad = 1 + 70 * R() ** 1.3;
			const x = -55 + Math.cos(ang) * rad, z = -12 + Math.sin(ang) * rad;
			if (shore(x) - z < 3) { m4.makeScale(0, 0, 0); im.setMatrixAt(i, m4); continue; }
			q.setFromAxisAngle(v.set(0, 1, 0), R() * 6.28); s.setScalar(2.2 + R() * 2.0);
			m4.compose(v.set(x, hAt(x, z) - 0.03, z), q, s);
			im.setMatrixAt(i, m4);
		}
		im.castShadow = false; im.receiveShadow = true;
		scene.add(im);
	}

	return {
		heightAt: hAt,
		views: {
			// a low pass over the sea looking at the cliffs, and one from the cliff top over the grass
			cove: { pos: [-70, 7, 38], look_at: [0, 5, 2] },
			clifftop: { pos: [-62, 13.5, -12], look_at: [40, 5, 12] },
			coast: { pos: [-260, 45, 160], look_at: [80, 2, -20] },
		},
	};
}

function smooth(a, b, x) { const t = Math.min(1, Math.max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t); }
