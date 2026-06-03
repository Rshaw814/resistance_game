class_name PistolMeshBuilder

## Builds a low-poly semi-automatic pistol from BoxMesh primitives.
## Same axis convention as RifleMeshBuilder: +Z = toward muzzle.
## Named children: Slide, Barrel, Grip, TriggerGuard, Muzzle (marker).

static func build() -> Node3D:
	var root  := Node3D.new()
	root.name = "Pistol"

	var metal := StandardMaterial3D.new()
	metal.albedo_color = Color(0.15, 0.15, 0.16)

	var grip_mat := StandardMaterial3D.new()
	grip_mat.albedo_color = Color(0.12, 0.10, 0.09)   # dark textured grip

	# ── Slide / receiver ─────────────────────────────────────────────────────
	_box(root, metal, "Slide",   Vector3(0.0,  0.015, 0.06), Vector3(0.038, 0.052, 0.22))

	# ── Barrel (protrudes slightly beyond slide) ──────────────────────────────
	_box(root, metal, "Barrel",  Vector3(0.0,  0.010, 0.19), Vector3(0.018, 0.018, 0.10))

	# ── Grip ──────────────────────────────────────────────────────────────────
	_box(root, grip_mat, "Grip", Vector3(0.0, -0.095, -0.04), Vector3(0.036, 0.16, 0.048))

	# ── Trigger guard (thin horizontal bar below slide) ───────────────────────
	_box(root, metal, "Guard",   Vector3(0.0, -0.022,  0.04), Vector3(0.030, 0.012, 0.10))

	# ── Magazine base (small nub at bottom of grip) ───────────────────────────
	_box(root, metal, "Mag",     Vector3(0.0, -0.175, -0.036), Vector3(0.034, 0.016, 0.044))

	# ── Muzzle marker ─────────────────────────────────────────────────────────
	var muzzle      := Node3D.new()
	muzzle.name     = "Muzzle"
	muzzle.position = Vector3(0.0, 0.010, 0.24)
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
