// Cove ground: olive Saksun grass on the plateau, dark sand/shingle below, from the ambientCG scans (port of ../three/cove.js).
shader_type spatial;

uniform sampler2D gA : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D gN : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D sA : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D sN : filter_linear_mipmap_anisotropic, repeat_enable;
uniform float plateau = 9.2;

// sRGB decoded by hand: Compatibility did not linearise runtime ImageTextures hinted source_color
vec3 lin(vec3 c) { return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(0.04045, c)); }
vec4 lin4(vec4 c) { return vec4(lin(c.rgb), c.a); }
varying vec3 wp;
varying vec3 wn;

float hash(vec3 p) { p = fract(p * 0.3183099 + 0.1); p *= 17.0; return fract(p.x * p.y * p.z * (p.x + p.y + p.z)); }
float vnoise(vec3 x) {
	vec3 i = floor(x), f = fract(x); f = f * f * (3.0 - 2.0 * f);
	return mix(mix(mix(hash(i), hash(i + vec3(1,0,0)), f.x), mix(hash(i + vec3(0,1,0)), hash(i + vec3(1,1,0)), f.x), f.y),
		mix(mix(hash(i + vec3(0,0,1)), hash(i + vec3(1,0,1)), f.x), mix(hash(i + vec3(0,1,1)), hash(i + vec3(1,1,1)), f.x), f.y), f.z) * 2.0 - 1.0;
}
float fbm(vec3 p) { float a = 0.5, s = 0.0; for (int i = 0; i < 3; i++) { s += a * vnoise(p); p *= 2.0; a *= 0.5; } return s; }

void vertex() {
	wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	wn = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}

void fragment() {
	float n1 = fbm(wp * 0.03) * 0.5 + 0.5;
	vec3 ga = mix(texture(gA, wp.xz / 1.6), texture(gA, vec2(wp.x * 0.8 - wp.z * 0.6, wp.x * 0.6 + wp.z * 0.8) / 4.3), smoothstep(0.35, 0.65, n1)).rgb;
	float lumG = dot(lin(ga), vec3(0.2126, 0.7152, 0.0722)) / 0.142;
	vec3 grassC = mix(vec3(0.062, 0.085, 0.022), vec3(0.11, 0.105, 0.035), n1) * clamp(lumG, 0.0, 2.5);
	vec3 sandC = vec3(0.05, 0.047, 0.042) * clamp(dot(lin(texture(sA, wp.xz / 1.2).rgb), vec3(0.33)) / 0.2, 0.0, 2.5);
	float landW = smoothstep(plateau - 4.0, plateau - 1.5, wp.y);
	ALBEDO = mix(sandC, grassC, landW);
	ROUGHNESS = 0.95;
	SPECULAR = 0.35;
	vec3 gn = texture(gN, wp.xz / 1.6).xyz * 2.0 - 1.0, sn = texture(sN, wp.xz / 1.2).xyz * 2.0 - 1.0;
	vec3 t = mix(sn, gn, landW);
	NORMAL = normalize((VIEW_MATRIX * vec4(normalize(normalize(wn) + vec3(t.x, 0.0, -t.y) * 0.7), 0.0)).xyz);
}
