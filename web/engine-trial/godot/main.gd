# Engine trial, Godot 4: the same two scenes as ../three (real Saksun DEM; Poly Haven scanned cove), rendered once
# and saved as PNG. Everything is built at runtime from the three.js trial's data, no editor import step needed.
#
#   godot --path . --rendering-driver vulkan|opengl3 --resolution 1920x1080 -- \
#         scene=saksun|cove view=valley light=gold|noon out=out/x.png frames=24
extends Node3D

var DATA := ProjectSettings.globalize_path("res://").path_join("../three/data/").simplify_path()
var MAT := ProjectSettings.globalize_path("res://").path_join("../../../content/materials/").simplify_path()
var args := {}
var compat := false

const LIGHTS := {
	"gold": {"elev": 12.0, "az": 250.0, "sun": Color(1.0, 0.80, 0.60), "I": 1.8, "haze": Color(0.62, 0.66, 0.70), "sun_haze": Color(0.96, 0.76, 0.52), "dens": 0.00010},
	"noon": {"elev": 38.0, "az": 190.0, "sun": Color(1.0, 0.96, 0.91), "I": 2.2, "haze": Color(0.66, 0.72, 0.78), "sun_haze": Color(0.88, 0.89, 0.90), "dens": 0.00008},
}

func tex(path: String) -> ImageTexture:
	var img := Image.load_from_file(path)
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)

func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		var kv := a.split("=", true, 1)
		if kv.size() == 2: args[kv[0]] = kv[1]
	compat = RenderingServer.get_current_rendering_method() == "gl_compatibility"
	var scene_name: String = args.get("scene", "saksun")
	var t0 := Time.get_ticks_msec()
	var views := {}
	var height_at: Callable
	if scene_name == "cove":
		var r = load("res://cove.gd").new().build(self, MAT, DATA)
		views = r.views; height_at = r.height_at
	else:
		var r := build_saksun()
		views = r.views; height_at = r.height_at
	add_sea(scene_name == "cove")
	var L: Dictionary = LIGHTS.get(args.get("light", "gold"), LIGHTS.gold)
	var sun_dir := setup_light_env(L, scene_name == "cove")
	var v: Dictionary = views.get(args.get("view", "valley"), views.values()[0])
	var cam := Camera3D.new()
	cam.fov = 55.0
	cam.near = 0.1 if scene_name == "cove" else 2.0
	cam.far = 70000.0
	add_child(cam)
	var p: Vector3 = v.pos
	p.y = max(p.y, height_at.call(p.x, p.z) + 2.0)
	cam.look_at_from_position(p, v.look_at, Vector3.UP)
	cam.make_current()
	var t_build := Time.get_ticks_msec() - t0
	var frames := int(args.get("frames", "24"))
	var tf := Time.get_ticks_msec()
	for i in frames:
		await RenderingServer.frame_post_draw
	var t_render := Time.get_ticks_msec() - tf
	var img := get_viewport().get_texture().get_image()
	var out: String = args.get("out", "out/shot.png")
	img.save_png(ProjectSettings.globalize_path("res://").path_join(out) if not out.begins_with("/") else out)
	print("TRIAL %s %s %s %s %dx%d build %d ms, %d frames %d ms (%.0f ms/frame)" % [RenderingServer.get_current_rendering_method(), scene_name, args.get("view", "?"), args.get("light", "gold"), img.get_width(), img.get_height(), t_build, frames, t_render, float(t_render) / frames])
	get_tree().quit()

# ---------- Saksun valley from the DEM ----------
func build_saksun() -> Dictionary:
	var meta = JSON.parse_string(FileAccess.get_file_as_string(DATA.path_join("meta.json")))
	var N: int = int(meta.n)
	var EX: float = meta.extent_m[0]
	var EZ: float = meta.extent_m[1]
	var hb := FileAccess.get_file_as_bytes(DATA.path_join("height.f32"))
	var H := hb.to_float32_array()
	var verts := PackedVector3Array(); verts.resize(N * N)
	for j in N:
		for i in N:
			verts[j * N + i] = Vector3(-EX / 2 + i * EX / (N - 1), max(H[j * N + i], -8.0), -EZ / 2 + j * EZ / (N - 1))
	var idx := PackedInt32Array(); idx.resize((N - 1) * (N - 1) * 6)
	var k := 0
	for j in N - 1:
		for i in N - 1:
			var a := j * N + i
			# Godot front faces are clockwise seen from the front: a, b, c (b = east, c = south)
			idx[k] = a; idx[k + 1] = a + 1; idx[k + 2] = a + N
			idx[k + 3] = a + 1; idx[k + 4] = a + N + 1; idx[k + 5] = a + N
			k += 6
	# normals from central differences of the height grid
	var nrm := PackedVector3Array(); nrm.resize(N * N)
	var dx := EX / (N - 1); var dz := EZ / (N - 1)
	for j in N:
		for i in N:
			var hl := verts[j * N + max(i - 1, 0)].y; var hr := verts[j * N + min(i + 1, N - 1)].y
			var hu := verts[max(j - 1, 0) * N + i].y; var hd := verts[min(j + 1, N - 1) * N + i].y
			nrm[j * N + i] = Vector3((hl - hr) / (2 * dx), 1.0, (hu - hd) / (2 * dz)).normalized()
	var arr := []; arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = verts; arr[Mesh.ARRAY_NORMAL] = nrm; arr[Mesh.ARRAY_INDEX] = idx
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
	var sm := ShaderMaterial.new()
	sm.shader = load("res://terrain.gdshader")
	sm.set_shader_parameter("sat", tex(DATA.path_join("satellite.jpg")))
	for m in [["g", "grass"], ["m", "moss"], ["r", "rock"], ["s", "shore"]]:
		sm.set_shader_parameter(m[0] + "A", tex(MAT.path_join(m[1] + "/albedo.jpg")))
		sm.set_shader_parameter(m[0] + "N", tex(MAT.path_join(m[1] + "/normal.jpg")))
	sm.set_shader_parameter("extent", Vector2(EX, EZ))
	mesh.surface_set_material(0, sm)
	var mi := MeshInstance3D.new(); mi.mesh = mesh
	add_child(mi)
	var views := {}
	for v in meta.views:
		views[v.name] = {"pos": Vector3(v.pos[0], v.pos[1], v.pos[2]), "look_at": Vector3(v.look_at[0], v.look_at[1], v.look_at[2])}
	var height_at := func(x: float, z: float) -> float:
		var fi: float = clamp((x + EX / 2) / EX * (N - 1), 0, N - 1.001)
		var fj: float = clamp((z + EZ / 2) / EZ * (N - 1), 0, N - 1.001)
		var i := int(fi); var j := int(fj); var u := fi - i; var w := fj - j
		return lerp(lerp(H[j * N + i], H[j * N + i + 1], u), lerp(H[(j + 1) * N + i], H[(j + 1) * N + i + 1], u), w)
	return {"views": views, "height_at": height_at}

func add_sea(cove: bool) -> void:
	var pm := PlaneMesh.new(); pm.size = Vector2(60000, 60000)
	var sm := ShaderMaterial.new(); sm.shader = load("res://water.gdshader")
	sm.set_shader_parameter("wN", tex(DATA.path_join("waternormals.jpg")))
	if cove:
		sm.set_shader_parameter("scale_a", 6.0); sm.set_shader_parameter("scale_b", 19.0)
		sm.set_shader_parameter("calm_far", 900.0); sm.set_shader_parameter("calm_near", 30.0)
	pm.material = sm
	var w := MeshInstance3D.new(); w.mesh = pm; w.position.y = 0.4
	add_child(w)

# ---------- sun, sky, fog, post ----------
func setup_light_env(L: Dictionary, cove: bool) -> Vector3:
	var phi := deg_to_rad(90.0 - L.elev); var th := deg_to_rad(L.az)
	var dir := Vector3(sin(th) * sin(phi), cos(phi), -cos(th) * sin(phi)) # towards the sun; +X east, +Z south
	var sun := DirectionalLight3D.new()
	add_child(sun)
	sun.look_at_from_position(Vector3.ZERO, -dir, Vector3.UP)
	sun.light_color = L.sun
	sun.light_energy = float(args.get("sunI", str(L.I)))
	sun.shadow_enabled = true
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_4_SPLITS
	sun.directional_shadow_max_distance = 600.0 if cove else 16000.0
	sun.directional_shadow_blend_splits = true
	sun.shadow_bias = float(args.get("sbias", "0.03" if cove else "0.5"))
	sun.shadow_normal_bias = 1.0 if cove else 2.0
	sun.light_angular_distance = 0.5

	var sky_mat := PhysicalSkyMaterial.new()
	sky_mat.rayleigh_coefficient = 2.0
	sky_mat.mie_coefficient = 0.006
	sky_mat.mie_eccentricity = 0.8
	sky_mat.turbidity = 8.0
	sky_mat.sun_disk_scale = 1.5
	sky_mat.ground_color = Color(0.1, 0.11, 0.1)
	sky_mat.energy_multiplier = float(args.get("skyE", "3.0"))
	if compat: sky_mat.energy_multiplier = float(args.get("skyE", "3.0")) * float(args.get("compat_sky", "2.0"))
	var sky := Sky.new(); sky.sky_material = sky_mat
	sky.radiance_size = Sky.RADIANCE_SIZE_256
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	env.ambient_light_energy = 1.0
	env.tonemap_mode = Environment.TONE_MAPPER_AGX
	env.tonemap_exposure = float(args.get("exposure", "1.3" if compat else "1.0"))
	# aerial perspective: exponential distance fog in the sky's colour, tinted towards the sun
	env.fog_enabled = args.get("fog", "1") == "1"
	env.fog_mode = Environment.FOG_MODE_EXPONENTIAL
	env.fog_light_color = L.haze
	env.fog_density = float(args.get("fdens", str((L.dens * 8.0) if cove else L.dens)))
	env.fog_sun_scatter = float(args.get("scatter", "0.15" if compat else "0.35"))
	env.fog_aerial_perspective = 0.6
	env.fog_sky_affect = 0.0
	env.fog_height = 400.0 if not cove else 40.0
	env.fog_height_density = float(args.get("hdens", "0.00003" if not cove else "0.0003"))
	env.glow_enabled = true
	env.glow_intensity = 0.4
	env.glow_bloom = 0.05
	env.glow_hdr_threshold = 1.2
	if not compat and args.get("fx", "1") == "1":
		env.ssao_enabled = true
		env.ssao_radius = 2.0 if cove else 12.0
		env.ssao_intensity = 2.0
		env.ssao_power = 1.5
		env.ssil_enabled = true
		env.ssil_radius = 4.0 if cove else 40.0
		env.ssr_enabled = true
		env.ssr_max_steps = 96
		env.ssr_fade_in = 0.15
		env.ssr_fade_out = 2.0
		env.ssr_depth_tolerance = 0.5 if cove else 4.0
		env.volumetric_fog_enabled = true
		env.volumetric_fog_density = float(args.get("vdens", "0.0015" if cove else "0.00008"))
		env.volumetric_fog_albedo = Color(0.9, 0.92, 0.95)
		env.volumetric_fog_anisotropy = 0.6
		env.volumetric_fog_length = 400.0 if cove else 4000.0
		env.volumetric_fog_detail_spread = 2.0
		env.volumetric_fog_gi_inject = 0.5
		env.volumetric_fog_sky_affect = 0.0
	if compat:
		# Compatibility has no aerial perspective and fogs the tonemapped image; its sky ambient is weaker
		env.fog_light_color = L.haze * float(args.get("cfog", "0.45"))
		env.ambient_light_energy = float(args.get("camb", "3.0"))
	var we := WorldEnvironment.new(); we.environment = env
	add_child(we)
	return dir
