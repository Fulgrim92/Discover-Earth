// Saksun terrain: Sentinel-2 albedo for colour, ambientCG scans as greyscale detail, triplanar basalt on steep
// slopes and the trap-lava ledges. A port of the TSL material in ../three/main.js.
shader_type spatial;
render_mode cull_back;

uniform sampler2D sat : filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D gA : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D gN : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D mA : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D mN : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D rA : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D rN : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D sA : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D sN : filter_linear_mipmap_anisotropic, repeat_enable;
uniform vec2 extent = vec2(14708.624, 15801.142);
uniform float sat_chroma = 1.7;

// sRGB decoded by hand: Compatibility did not linearise runtime ImageTextures hinted source_color
vec3 lin(vec3 c) { return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(0.04045, c)); }
vec4 lin4(vec4 c) { return vec4(lin(c.rgb), c.a); }
varying vec3 wp;
varying vec3 wn;

const vec3 LUMA = vec3(0.2126, 0.7152, 0.0722);
const vec3 M_GRASS = vec3(0.1217, 0.1559, 0.032);
const vec3 M_ROCK = vec3(0.0063, 0.0121, 0.0145);
const vec3 M_SHORE = vec3(0.2231, 0.2096, 0.1701);
const vec3 M_MOSS = vec3(0.0703, 0.1339, 0.0104);

float hash(vec3 p) { p = fract(p * 0.3183099 + 0.1); p *= 17.0; return fract(p.x * p.y * p.z * (p.x + p.y + p.z)); }
float vnoise(vec3 x) {
	vec3 i = floor(x), f = fract(x); f = f * f * (3.0 - 2.0 * f);
	return mix(mix(mix(hash(i), hash(i + vec3(1,0,0)), f.x), mix(hash(i + vec3(0,1,0)), hash(i + vec3(1,1,0)), f.x), f.y),
		mix(mix(hash(i + vec3(0,0,1)), hash(i + vec3(1,0,1)), f.x), mix(hash(i + vec3(0,1,1)), hash(i + vec3(1,1,1)), f.x), f.y), f.z) * 2.0 - 1.0;
}
float fbm(vec3 p, int oct) { float a = 0.5, s = 0.0; for (int i = 0; i < oct; i++) { s += a * vnoise(p); p *= 2.0; a *= 0.5; } return s; }

void vertex() {
	wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	wn = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}

vec4 planar(sampler2D t, float s, float rot, float n1) {
	vec4 a = texture(t, wp.xz / s);
	vec4 b = texture(t, vec2(wp.x * 0.8 - wp.z * 0.6, wp.x * 0.6 + wp.z * 0.8) / (s * 2.7) + rot);
	return mix(a, b, smoothstep(0.35, 0.65, n1));
}
vec3 detail(vec3 c, vec3 m) { return vec3(clamp(dot(lin(c), LUMA) / dot(m, LUMA), 0.0, 3.0)); }
vec3 flatN(vec3 n) { return vec3(n.x, 0.0, -n.y); }

void fragment() {
	vec3 Ng = normalize(wn);
	float n1 = fbm(wp * 0.012, 3) * 0.5 + 0.5;
	float n2 = fbm(wp * 0.11, 2);
	vec3 triW = pow(abs(Ng), vec3(4.0)); triW /= (triW.x + triW.y + triW.z);
	float slope = Ng.y;
	float band = abs(fract(wp.y / 15.0 + n1 * 1.6) - 0.5) * 2.0;
	float ledge = smoothstep(0.80, 0.92, band) * smoothstep(0.95, 0.80, slope) * smoothstep(30.0, 80.0, wp.y);
	float rockW = max(smoothstep(0.78, 0.60, slope + n2 * 0.10), ledge);
	float shoreW = smoothstep(5.0, 1.5, wp.y + n2 * 1.5) * (1.0 - rockW);
	float mossW = smoothstep(0.45, 0.75, n1 + n2 * 0.2) * 0.6;

	vec2 satUV = vec2(wp.x / extent.x + 0.5, wp.z / extent.y + 0.5);
	vec3 satRaw = lin(texture(sat, satUV).rgb);
	vec3 satC = max(mix(vec3(dot(satRaw, LUMA)), satRaw, sat_chroma), vec3(0.004));

	vec3 grassD = mix(detail(planar(gA, 2.5, 0.31, n1).rgb, M_GRASS), detail(planar(mA, 2.0, 0.71, n1).rgb, M_MOSS), mossW);
	vec3 vegC = satC * mix(vec3(1.0), grassD, 0.85);
	float s = 7.0;
	vec3 rockTri = texture(rA, wp.zy / s).rgb * triW.x + texture(rA, wp.xz / s).rgb * triW.y + texture(rA, wp.xy / s).rgb * triW.z;
	vec3 rockC = mix(vec3(0.045, 0.045, 0.043), satC, 0.35) * mix(vec3(1.0), detail(rockTri, M_ROCK), 0.9);
	vec3 shoreC = vec3(0.09, 0.085, 0.075) * mix(vec3(1.0), detail(planar(sA, 1.6, 0.17, n1).rgb, M_SHORE), 0.8);
	ALBEDO = mix(mix(vegC, shoreC, shoreW), rockC, rockW);
	ROUGHNESS = mix(0.95, 0.75, rockW);
	SPECULAR = 0.35;

	vec3 vegN = mix(flatN(planar(gN, 2.5, 0.31, n1).xyz * 2.0 - 1.0), flatN(planar(mN, 2.0, 0.71, n1).xyz * 2.0 - 1.0), mossW);
	vec3 shN = flatN(planar(sN, 1.6, 0.17, n1).xyz * 2.0 - 1.0);
	vec3 x = texture(rN, wp.zy / s).xyz * 2.0 - 1.0, y = texture(rN, wp.xz / s).xyz * 2.0 - 1.0, z = texture(rN, wp.xy / s).xyz * 2.0 - 1.0;
	vec3 rkN = vec3(0.0, x.y, x.x) * triW.x + vec3(y.x, 0.0, y.y) * triW.y + vec3(z.x, z.y, 0.0) * triW.z;
	vec3 pert = mix(mix(vegN * 0.8, shN, shoreW), rkN * 1.4, rockW);
	NORMAL = normalize((VIEW_MATRIX * vec4(normalize(Ng + pert), 0.0)).xyz);
}
