class_name RifleMeshBuilder

## Builds a low-poly assault rifle from BoxMesh primitives.
##
## Local axes convention (matches SoldierBodyBuilder orientation):
##   +Z = toward muzzle   +Y = up   +X = right
##
## Named children:
##   Receiver  Barrel  Magazine  Stock  Muzzle
##
## "Muzzle" is an invisible Node3D at the barrel tip — use its
## global_position as the shot origin for tracers / hit detection.

static func build() -> Node3D:
	var root := Node3D.new()
	root.name = "Rifle"

	var metal := StandardMaterial3D.new()
	metal.albedo_color = Color(0.13, 0.13, 0.14)

	var polymer := StandardMaterial3D.new()
	polymer.albedo_color = Color(0.17, 0.13, 0.10)

	# ── Receiver / main body ──────────────────────────────────────────────────
	_box(root, metal, "Receiver", Vector3(0.0,  0.000,  0.00), Vector3(0.058, 0.060, 0.20))

	# ── Barrel ────────────────────────────────────────────────────────────────
	_box(root, metal, "Barrel",   Vector3(0.0,  0.008,  0.27), Vector3(0.024, 0.024, 0.36))

	# ── Handguard (around forward half of barrel) ─────────────────────────────
	_box(root, polymer, "Handguard", Vector3(0.0, 0.006, 0.17), Vector3(0.038, 0.038, 0.18))

	# ── Magazine ──────────────────────────────────────────────────────────────
	_box(root, metal, "Magazine", Vector3(0.0, -0.105, 0.01), Vector3(0.038, 0.14, 0.052))

	# ── Pistol grip ───────────────────────────────────────────────────────────
	_box(root, polymer, "Grip",   Vector3(0.0, -0.072, -0.06), Vector3(0.038, 0.10, 0.050))

	# ── Stock ─────────────────────────────────────────────────────────────────
	_box(root, polymer, "Stock",  Vector3(0.0, -0.016, -0.21), Vector3(0.046, 0.056, 0.22))

	# ── Sight (tiny rail-mounted box on top) ─────────────────────────────────
	_box(root, metal, "Sight",    Vector3(0.0,  0.040,  0.04), Vector3(0.016, 0.028, 0.080))

	# ── Muzzle marker — barrel tip, used for tracer / shot origin ────────────
	var muzzle          := Node3D.new()
	muzzle.name         = "Muzzle"
	muzzle.position     = Vector3(0.0, 0.008, 0.45)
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
