// Sea: dark PBR water with two scales of the three.js water normal map, calmer with distance.
shader_type spatial;
render_mode cull_disabled;

uniform sampler2D wN : filter_linear_mipmap_anisotropic, repeat_enable;
uniform vec3 deep : source_color = vec3(0.024, 0.078, 0.102);
uniform float scale_a = 23.0;
uniform float scale_b = 71.0;
uniform float calm_far = 9000.0;
uniform float calm_near = 300.0;

varying vec3 wp;

void vertex() { wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz; }

void fragment() {
	vec3 a = texture(wN, wp.xz / scale_a).xyz * 2.0 - 1.0;
	vec3 b = texture(wN, vec2(wp.z, -wp.x) / scale_b).xyz * 2.0 - 1.0;
	vec3 cam = (INV_VIEW_MATRIX * vec4(0.0, 0.0, 0.0, 1.0)).xyz;
	float d = smoothstep(calm_far, calm_near, length(wp - cam)) * 0.35 + 0.05;
	vec3 n = normalize(vec3(0.0, 1.0, 0.0) + vec3(a.x + b.x, 0.0, a.y + b.y) * d);
	ALBEDO = deep;
	ROUGHNESS = 0.06;
	METALLIC = 0.0;
	SPECULAR = 0.25; // F0 0.02, water IOR 1.33
	NORMAL = normalize((VIEW_MATRIX * vec4(n, 0.0)).xyz);
}
