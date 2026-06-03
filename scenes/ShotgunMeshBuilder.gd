class_name ShotgunMeshBuilder

## Builds a low-poly pump-action shotgun from BoxMesh primitives.
## Same axis convention: +Z = toward muzzle.
## Named children: Receiver, Barrel, PumpGrip, Stock, Grip, Muzzle (marker).

static func build() -> Node3D:
	var root  := Node3D.new()
	root.name = "Shotgun"

	var metal := StandardMaterial3D.new()
	metal.albedo_color = Color(0.14, 0.13, 0.14)

	var wood := StandardMaterial3D.new()
	wood.albedo_color = Color(0.28, 0.18, 0.10)   # warm walnut wood

	# ── Receiver — wide, blocky action ───────────────────────────────────────
	_box(root, metal, "Receiver",  Vector3(0.0,  0.000,  0.00), Vector3(0.072, 0.070, 0.22))

	# ── Barrel — noticeably wider than rifle barrel ───────────────────────────
	_box(root, metal, "Barrel",    Vector3(0.0,  0.010,  0.30), Vector3(0.042, 0.042, 0.46))

	# ── Pump grip (slid forward under barrel for pump-action look) ────────────
	_box(root, wood,  "PumpGrip",  Vector3(0.0,  0.008,  0.16), Vector3(0.056, 0.056, 0.14))

	# ── Pistol grip ───────────────────────────────────────────────────────────
	_box(root, wood,  "Grip",      Vector3(0.0, -0.072, -0.06), Vector3(0.046, 0.10, 0.052))

	# ── Stock — long solid wood stock ─────────────────────────────────────────
	_box(root, wood,  "Stock",     Vector3(0.0, -0.014, -0.24), Vector3(0.054, 0.068, 0.30))

	# ── Butt plate (metal end-cap on stock) ───────────────────────────────────
	_box(root, metal, "ButtPlate", Vector3(0.0, -0.014, -0.39), Vector3(0.056, 0.072, 0.014))

	# ── Muzzle marker ─────────────────────────────────────────────────────────
	var muzzle      := Node3D.new()
	muzzle.name     = "Muzzle"
	muzzle.position = Vector3(0.0, 0.010, 0.53)
	root.add_child(muzzle)

	return root


static func _box(parent: Node3D, mat: StandardMaterial3D,
		part_name: String, pos: Vector3, size: Vector3) -> void:
	var mesh      := BoxMesh.new()
	mesh.size     = size
	mesh.material = mat
	var inst      := MeshInstance3D.new()
	inst.name     = part_name
	inst.mesh     = mesh
	inst.position = pos
	parent.add_child(inst)
