# A 600 m stretch of Faroese-style coast from Poly Haven scanned glTF assets (CC0), mirroring ../three/cove.js:
# same shoreline, plateau, seeded placement (same SplitMix32 stream, so the layout matches the three.js renders).
extends RefCounted

const PLATEAU := 9.2
var s: int = 0

func rng_seed(seed: int) -> void: s = seed & 0xFFFFFFFF
func imul(a: int, b: int) -> int: # Math.imul, low 32 bits
	return (a * (b & 0xFFFF) + (((a * (b >> 16)) & 0xFFFF) << 16)) & 0xFFFFFFFF
func R() -> float:
	s = (s + 0x9e3779b9) & 0xFFFFFFFF
	var z := s
	z = imul(z ^ (z >> 16), 0x85ebca6b)
	z = imul(z ^ (z >> 13), 0xc2b2ae35)
	return float((z ^ (z >> 16)) & 0xFFFFFFFF) / 4294967296.0

static func shore(x: float) -> float: return 25.0 * sin(x / 90.0) + 12.0 * sin(x / 31.0 + 1.3)
static func smooth(a: float, b: float, x: float) -> float:
	var t: float = clamp((x - a) / (b - a), 0.0, 1.0); return t * t * (3.0 - 2.0 * t)
static func h_at(x: float, z: float) -> float:
	var d := shore(x) - z
	var roll := 3.5 * sin(x / 47.0 + z / 61.0) + 2.0 * sin(x / 19.0 - z / 23.0) + 0.6 * sin(x / 5.3 + z / 7.1)
	var land: float = PLATEAU + maxf(0.0, -z) * 0.05 + roll * smooth(4, 40, d)
	var beach: float = -1.2 - maxf(0.0, -d) * 0.08
	return lerpf(beach, land, smooth(-3, 4, d))

func tex(path: String) -> ImageTexture:
	var img := Image.load_from_file(path); img.generate_mipmaps(); return ImageTexture.create_from_image(img)

func load_gltf(dir: String, id: String) -> Node3D:
	var doc := GLTFDocument.new(); var st := GLTFState.new()
	var err := doc.append_from_file(dir.path_join("ph/%s/%s_1k.gltf" % [id, id]), st)
	assert(err == OK, "gltf " + id)
	return doc.generate_scene(st)

func build(root: Node3D, MAT: String, DATA: String) -> Dictionary:
	rng_seed(62)
	# ground
	var S := 700.0; var G := 560; var n := G + 1
	var verts := PackedVector3Array(); verts.resize(n * n)
	for j in n:
		for i in n:
			var x := -S / 2 + i * S / G; var z := -S / 2 + j * S / G
			verts[j * n + i] = Vector3(x, h_at(x, z), z)
	var idx := PackedInt32Array(); idx.resize(G * G * 6)
	var k := 0
	for j in G:
		for i in G:
			var a := j * n + i
			idx[k] = a; idx[k + 1] = a + 1; idx[k + 2] = a + n
			idx[k + 3] = a + 1; idx[k + 4] = a + n + 1; idx[k + 5] = a + n
			k += 6
	var st := SurfaceTool.new()
	var arr := []; arr.resize(Mesh.ARRAY_MAX); arr[Mesh.ARRAY_VERTEX] = verts; arr[Mesh.ARRAY_INDEX] = idx
	st.create_from_arrays(arr); st.generate_normals()
	var mesh := st.commit()
	var gm := ShaderMaterial.new(); gm.shader = load("res://cove_ground.gdshader")
	gm.set_shader_parameter("gA", tex(MAT.path_join("grass/albedo.jpg"))); gm.set_shader_parameter("gN", tex(MAT.path_join("grass/normal.jpg")))
	gm.set_shader_parameter("sA", tex(MAT.path_join("shore/albedo.jpg"))); gm.set_shader_parameter("sN", tex(MAT.path_join("shore/normal.jpg")))
	mesh.surface_set_material(0, gm)
	var gi := MeshInstance3D.new(); gi.mesh = mesh; root.add_child(gi)

	print("cove ground ", Time.get_ticks_msec())
	var cliff := load_gltf(DATA, "coastal_cliff_02"); var rocks := load_gltf(DATA, "coast_rocks_05")
	var boulder := load_gltf(DATA, "boulder_01"); var grass := load_gltf(DATA, "grass_medium_01")
	for g in [cliff, rocks, boulder]: # same basalt tint as cove.js
		for mi in g.find_children("*", "MeshInstance3D", true, false):
			var bm = mi.mesh.surface_get_material(0)
			if bm is BaseMaterial3D: bm.albedo_color = Color(0.30, 0.31, 0.33).linear_to_srgb()
	print("cove gltf ", Time.get_ticks_msec())
	var x := -330.0
	while x <= 330.0:
		var c := cliff.duplicate() as Node3D
		var slope_ang := atan2(shore(x + 1) - shore(x - 1), 2.0)
		c.position = Vector3(x, -1.5 - R(), shore(x) - 1)
		c.rotation.y = -slope_ang + (R() - 0.5) * 0.35
		R() # cove.js draws (R() < 0.5 ? PI : 0) * 0
		c.scale = Vector3.ONE * (0.95 + R() * 0.35)
		root.add_child(c)
		if R() < 0.8:
			var r := rocks.duplicate() as Node3D
			r.position = Vector3(x + (R() - 0.5) * 20, -1.0, shore(x) + 6 + R() * 10)
			r.rotation.y = R() * 6.28; r.scale = Vector3.ONE * (1.2 + R() * 1.6)
			root.add_child(r)
		x += 13 + R() * 4
	for i in 60:
		var bx := (R() - 0.5) * 600; var bz := shore(bx) - 12 - R() * 250
		var b := boulder.duplicate() as Node3D
		b.position = Vector3(bx, h_at(bx, bz) - 0.25, bz); b.rotation.y = R() * 6.28; b.scale = Vector3.ONE * (0.8 + R() * 2.5)
		root.add_child(b)
	print("cove placed ", Time.get_ticks_msec())
	# scanned grass clumps as MultiMesh, one per small clump mesh (as cove.js: parts under 1500 vertices)
	var parts := []
	for mi in grass.find_children("*", "MeshInstance3D", true, false):
		if mi.mesh.surface_get_array_len(0) < 1500: parts.append(mi)
	var COUNT := 6000
	for part in parts:
		var pm: Mesh = part.mesh
		var mat := pm.surface_get_material(0)
		if mat is BaseMaterial3D: # glTF says BLEND, but the JPG has no alpha: draw it opaque so it shadows and sorts
			mat = mat.duplicate(); mat.transparency = BaseMaterial3D.TRANSPARENCY_DISABLED
			mat.cull_mode = BaseMaterial3D.CULL_DISABLED
		var local: Transform3D = part.transform
		local.origin = Vector3(0, local.origin.y, 0)
		var mm := MultiMesh.new(); mm.transform_format = MultiMesh.TRANSFORM_3D; mm.mesh = pm
		mm.instance_count = COUNT / parts.size()
		for i in mm.instance_count:
			var ang := R() * 6.28; var rad := sqrt(R()) * 140
			var gx := -40 + cos(ang) * rad; var gz := -40 + sin(ang) * rad * 0.7
			if shore(gx) - gz < 3:
				mm.set_instance_transform(i, Transform3D(Basis().scaled(Vector3.ZERO), Vector3.ZERO)); continue
			var rot := R() * 6.28; var sc := 2.2 + R() * 2.0
			# three.js Quaternion.setFromAxisAngle(+Y, rot): same handedness in Godot
			mm.set_instance_transform(i, Transform3D(Basis(Vector3.UP, rot).scaled(Vector3.ONE * sc), Vector3(gx, h_at(gx, gz) - 0.03, gz)) * local)
		var mmi := MultiMeshInstance3D.new(); mmi.multimesh = mm; mmi.material_override = mat
		mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		root.add_child(mmi)
	print("cove grass ", Time.get_ticks_msec())
	return {
		"height_at": h_at,
		"views": {
			"cove": {"pos": Vector3(-70, 7, 38), "look_at": Vector3(0, 5, 2)},
			"clifftop": {"pos": Vector3(-62, 13.5, -12), "look_at": Vector3(40, 5, 12)},
			"coast": {"pos": Vector3(-260, 45, 160), "look_at": Vector3(80, 2, -20)},
		},
	}
