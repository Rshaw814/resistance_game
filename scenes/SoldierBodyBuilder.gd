class_name SoldierBodyBuilder

## Builds a low-poly humanoid character body from primitive meshes.
##
## Returns a Node3D whose local origin sits at the body's vertical centre
## (same convention as CapsuleMesh: extend ±0.75 m either side → 1.5 m tall).
##
## All parts share the caller-supplied StandardMaterial3D, so a single
## material property change (e.g. albedo_color for guard alert state,
## emission for hit-flash) instantly updates the whole figure.
##
## Part names (accessible via get_node("Head") etc. once parented):
##   Head  Torso  ArmL  ArmR  LegL  LegR
##
## body_scale: uniform multiplier — commanders use 1.15, regulars 1.0.

static func build(mat: StandardMaterial3D, body_scale: float = 1.0,
		with_weapon: bool = true) -> Node3D:
	var root := Node3D.new()
	root.name = "SoldierBody"

	# ── Head ──────────────────────────────────────────────────────────────────
	var head_mesh       := SphereMesh.new()
	head_mesh.radius    = 0.14
	head_mesh.height    = 0.28
	head_mesh.material  = mat
	var head            := MeshInstance3D.new()
	head.name           = "Head"
	head.mesh           = head_mesh
	head.position       = Vector3(0.0, 0.60, 0.0)
	root.add_child(head)

	# ── Torso ─────────────────────────────────────────────────────────────────
	var torso_mesh      := BoxMesh.new()
	torso_mesh.size     = Vector3(0.38, 0.50, 0.20)
	torso_mesh.material = mat
	var torso           := MeshInstance3D.new()
	torso.name          = "Torso"
	torso.mesh          = torso_mesh
	torso.position      = Vector3(0.0, 0.15, 0.0)
	root.add_child(torso)

	# ── Arms (one pass each side) ─────────────────────────────────────────────
	for side: int in [-1, 1]:
		var arm_mesh       := CapsuleMesh.new()
		arm_mesh.radius    = 0.07
		arm_mesh.height    = 0.52
		arm_mesh.material  = mat
		var arm            := MeshInstance3D.new()
		arm.name           = "Arm" + ("L" if side < 0 else "R")
		arm.mesh           = arm_mesh
		arm.position       = Vector3(side * 0.27, 0.06, 0.0)
		arm.rotation       = Vector3(0.0, 0.0, side * -0.22)  # slight outward spread
		root.add_child(arm)

	# ── Legs ──────────────────────────────────────────────────────────────────
	for side: int in [-1, 1]:
		var leg_mesh       := CapsuleMesh.new()
		leg_mesh.radius    = 0.09
		leg_mesh.height    = 0.54
		leg_mesh.material  = mat
		var leg            := MeshInstance3D.new()
		leg.name           = "Leg" + ("L" if side < 0 else "R")
		leg.mesh           = leg_mesh
		leg.position       = Vector3(side * 0.10, -0.46, 0.0)
		root.add_child(leg)

	# ── Rifle prop (held in front of body, pointing in body's -Z forward) ────
	# Civilians and other unarmed figures pass with_weapon = false.
	if with_weapon:
		var rifle         := RifleMeshBuilder.build()
		# Position: right-hand side, at arm/hand level, slightly in front.
		# Rotation Y=PI flips +Z barrel to point in -Z (character's forward).
		rifle.position    = Vector3(0.18, -0.04, -0.14)
		rifle.rotation    = Vector3(0.0, PI, 0.0)
		rifle.scale       = Vector3(0.82, 0.82, 0.82)
		root.add_child(rifle)

	if body_scale != 1.0:
		root.scale = Vector3(body_scale, body_scale, body_scale)

	return root
