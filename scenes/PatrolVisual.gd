extends Node3D

# Speed (m/s) by alert state
const SPEED: Dictionary = {
	"patrol":          1.6,
	"curious":         1.9,   # slightly faster than patrol — guard is investigating
	"hunting":         4.5,   # fast pursuit
	"sweeping":        2.2,   # methodical area search
	"cautious_return": 1.3,   # slow, wary return to route
}

var patrol_id: int
var _agent_ref: PatrolAgent = null
var _mat: StandardMaterial3D
var _target: Vector3
# Breadcrumb trail of tile centres the guard has stepped through — walked in
# order so the body follows the actual (wall-respecting) grid path instead of
# beelining through buildings toward a far target.
var _crumbs:    Array    = []
var _last_tile: Vector2i = Vector2i(-9999, -9999)
const CRUMB_MAX: int = 16
var _alert_state: String = "patrol"
var _facing_dx: int = 1
var _facing_dy: int = 0
var _is_crouching: bool = false
var _is_aiming:    bool = false
var _prev_is_aiming: bool = false   # detect changes to refresh cone cheaply

var _label: Label3D
var _vision_cone: Node3D
var _cone_inst: MeshInstance3D
var _cone_mat: StandardMaterial3D
var _nav_agent: NavigationAgent3D
var _hp_bar_bg: MeshInstance3D
var _hp_bar_fg: MeshInstance3D
const _HP_BAR_W: float = 0.70

var _sus_bar_bg: MeshInstance3D
var _sus_bar_fg: MeshInstance3D
var _sus_mat: StandardMaterial3D

# ---- Logical tile position (synced from agent each tick) ---------------------
var _agent_x: int = 0
var _agent_y: int = 0

# ---- Debug path marker (toggled with B) -------------------------------------
var _debug_marker:    Node3D              = null
var _debug_disc_mat:  StandardMaterial3D = null

# ---- Setup ------------------------------------------------------------------

func setup(agent: PatrolAgent) -> void:
	_agent_ref = agent
	patrol_id     = agent.id
	_alert_state  = agent.alert_state
	_facing_dx    = agent.facing_dx
	_facing_dy    = agent.facing_dy
	_agent_x      = agent.x
	_agent_y      = agent.y

	_build_body()
	_add_collision()
	_build_label()
	_build_vision_cone()
	_build_nav_agent()
	_build_hp_bar()
	_build_sus_bar()
	_build_debug_marker()

	var ts = Constants.TILE_SIZE
	position = Vector3(agent.x * ts + ts * 0.5,
		_ground_y(agent.x, agent.y) + 0.75, agent.y * ts + ts * 0.5)
	_target  = position


# Terrain surface height at a tile (matches the rendered ground); 0 if World3D
# isn't available yet.
func _ground_y(gx: int, gy: int) -> float:
	if GameWorld.world_3d != null:
		return GameWorld.world_3d.ground_surface_y(gx, gy)
	return 0.0

	_refresh_label()
	_refresh_cone()

func _build_body() -> void:
	_mat = StandardMaterial3D.new()
	_mat.albedo_color = _state_color(_alert_state)

	# Commander gets a slightly larger body.
	var agent_type := ""
	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if p.id == patrol_id:
			agent_type = p.guard_type
			break
	var body_scale: float = 1.15 if agent_type == "commander" else 1.0
	add_child(SoldierBodyBuilder.build(_mat, body_scale))

func _add_collision() -> void:
	var area   = Area3D.new()
	area.name             = "HitArea"
	area.collision_layer  = 2
	area.collision_mask   = 0
	var cs  = CollisionShape3D.new()
	var cap = CapsuleShape3D.new()
	cap.radius = 0.38
	cap.height = 1.6
	cs.shape   = cap
	area.add_child(cs)
	add_child(area)

func _build_label() -> void:
	_label                 = Label3D.new()
	_label.position        = Vector3(0, 1.5, 0)
	_label.font_size       = 32
	_label.outline_size    = 6
	_label.outline_modulate= Color.BLACK
	_label.billboard       = BaseMaterial3D.BILLBOARD_ENABLED
	_label.no_depth_test   = true
	add_child(_label)

func _build_nav_agent() -> void:
	_nav_agent = NavigationAgent3D.new()
	_nav_agent.path_desired_distance  = 0.4
	_nav_agent.target_desired_distance = 0.5
	_nav_agent.path_max_distance      = 3.0
	add_child(_nav_agent)

func _build_vision_cone() -> void:
	_vision_cone          = Node3D.new()
	_vision_cone.position = Vector3(0, -0.72, 0)  # ground level
	add_child(_vision_cone)

	_cone_mat = StandardMaterial3D.new()
	_cone_mat.transparency   = BaseMaterial3D.TRANSPARENCY_ALPHA
	_cone_mat.shading_mode   = BaseMaterial3D.SHADING_MODE_UNSHADED
	_cone_mat.cull_mode      = BaseMaterial3D.CULL_DISABLED

	_cone_inst          = MeshInstance3D.new()
	_cone_inst.position = Vector3.ZERO
	_vision_cone.add_child(_cone_inst)

# ---- Per-tick update (called by PatrolManager3D) ----------------------------

func update(agent: PatrolAgent) -> void:
	_agent_ref = agent
	_alert_state  = agent.alert_state
	_facing_dx    = agent.facing_dx
	_facing_dy    = agent.facing_dy
	_is_crouching = agent.is_crouching
	_is_aiming    = agent.is_aiming
	_agent_x      = agent.x
	_agent_y      = agent.y

	var ts = Constants.TILE_SIZE
	# Drop a breadcrumb whenever the guard steps to a new tile (its grid path is
	# wall-respecting, so following the trail never crosses a building).
	var tile := Vector2i(agent.x, agent.y)
	if tile != _last_tile:
		_last_tile = tile
		_crumbs.append(Vector3(tile.x * ts + ts * 0.5, 0.0, tile.y * ts + ts * 0.5))
		if _crumbs.size() > CRUMB_MAX:
			_crumbs.pop_front()

	_mat.albedo_color = _state_color(_alert_state)
	visible = agent.is_alive()
	_refresh_label()
	_refresh_cone()
	_update_hp_bar(agent)
	_update_sus_bar(agent)

# ---- Per-frame --------------------------------------------------------------

func _process(delta: float) -> void:
	if not visible:
		return

	# XZ follows the breadcrumb trail (the guard's actual traced path tiles), so
	# the body never cuts through buildings toward a far target.  The nav agent is
	# kept only for floor Y (stair climbing while hunting).
	var ts: float = Constants.TILE_SIZE
	var tgt_floor_y: float = 0.0
	if _agent_ref != null:
		if _alert_state == "hunting":
			tgt_floor_y = maxf(GameWorld.player_body_3d_y - 0.88, 0.0)
		else:
			var bfloor: int = _agent_ref.belief.belief_floor
			if bfloor > 0 and bfloor < GameWorld.floor_heights.size():
				tgt_floor_y = float(GameWorld.floor_heights[bfloor])

	# Next XZ goal = front breadcrumb (else hold position).
	var goal := Vector3(position.x, 0.0, position.z)
	if not _crumbs.is_empty():
		goal = _crumbs[0]
	_nav_agent.target_position = Vector3(goal.x, tgt_floor_y, goal.z)

	var to_target = Vector3(goal.x - position.x, 0.0, goal.z - position.z)
	var dist      = to_target.length()
	var move_dir  = Vector3.ZERO

	if dist > 0.04:
		var speed: float = SPEED.get(_alert_state, 2.0)
		var dir: Vector3 = to_target.normalized()
		var step = dir * speed * delta
		if step.length() >= dist:
			position.x = goal.x
			position.z = goal.z
			if not _crumbs.is_empty():
				_crumbs.pop_front()   # reached this breadcrumb; advance
		else:
			position.x += step.x
			position.z += step.z
		move_dir = dir

	# Body rotation: face actual travel direction for smooth, free-angle rotation.
	# When stationary, settle toward the logical waypoint facing at a slower rate.
	if move_dir.length_squared() > 0.001:
		var target_yaw = atan2(-move_dir.x, -move_dir.z)
		rotation.y = lerp_angle(rotation.y, target_yaw, delta * 12.0)
	elif _facing_dx != 0 or _facing_dy != 0:
		var facing_3d  = Vector3(_facing_dx, 0.0, _facing_dy).normalized()
		var target_yaw = atan2(-facing_3d.x, -facing_3d.z)
		rotation.y     = lerp_angle(rotation.y, target_yaw, delta * 4.0)

	# Vision cone inherits body rotation automatically as a child node —
	# no explicit look_at needed; it always points where the guard faces.

	# Y follows the navmesh/link path height so guards climb stairs and follow
	# terrain.  Default: hold the current surface.  Only adopt the nav sample as
	# ground when it's a GENUINE waypoint ahead (non-zero horizontal distance) —
	# when the navmesh has no path yet (e.g. the region's async bake is still in
	# progress) get_next_path_position() returns our own body position, and
	# trusting its Y would add stand_h every frame → the guard floats away.
	# Body origin sits ~0.75 m above the feet, so keep the node 0.75 above the
	# surface in every stance — dropping it for crouch buries the legs.
	# (Crouch is conveyed by the agent's state/animation, not by sinking.)
	var stand_h: float = 0.75
	# Default: sit on the terrain surface at the guard's current tile (so guards
	# follow hills and never sink underground on elevated ground).  A genuine
	# nav waypoint ahead overrides it (for stair climbing).
	# Sample the ground at the body's ACTUAL position (continuous) so it follows
	# slopes smoothly while moving instead of floating/sinking between tiles.
	var surface_y: float = position.y - stand_h
	if GameWorld.world_3d != null:
		surface_y = GameWorld.world_3d.ground_surface_y_world(position.x, position.z)
	# Only consult the navmesh for Y while actively chasing (the one time stair
	# climbing matters) and only when the world actually has upper floors.  This
	# skips the per-frame NavigationServer query for every patrolling guard.
	if _alert_state in ["hunting", "sweeping"] and GameWorld.floor_heights.size() > 1 \
			and not _nav_agent.is_navigation_finished():
		var np := _nav_agent.get_next_path_position()
		var horiz: float = Vector2(np.x - global_position.x,
								   np.z - global_position.z).length()
		if horiz > 0.15:
			surface_y = np.y
	position.y = lerpf(position.y, surface_y + stand_h, delta * 6.0)

	# ADS: rebuild vision cone whenever aiming state changes so the cone
	# tightens instantly when the guard stops to aim
	if _is_aiming != _prev_is_aiming:
		_prev_is_aiming = _is_aiming
		_refresh_cone()

# ---- Hit flash --------------------------------------------------------------

func flash_hit() -> void:
	_mat.emission_enabled             = true
	_mat.emission                     = Color(1.0, 1.0, 1.0)
	_mat.emission_energy_multiplier   = 6.0
	get_tree().create_timer(0.12).timeout.connect(func() -> void:
		_mat.emission_enabled = false
	)
	# Force HP bar visible immediately after hit
	if _hp_bar_bg != null:
		_hp_bar_bg.visible = true
		_hp_bar_fg.visible = true

# ---- Internal refresh helpers -----------------------------------------------

func _refresh_label() -> void:
	match _alert_state:
		"curious":
			_label.text     = "?"
			_label.modulate = Color(0.95, 0.85, 0.1, 1)
		"hunting":
			_label.text     = "!!"
			_label.modulate = Color(1.0, 0.15, 0.15, 1)
		"sweeping":
			_label.text     = "?"
			_label.modulate = Color(0.9, 0.5, 0.15, 1)
		"cautious_return":
			_label.text     = "…"
			_label.modulate = Color(0.75, 0.55, 0.95, 0.85)
		_:
			_label.text = ""

func _refresh_cone() -> void:
	var arc: float
	var radius: int
	var alpha: float
	match _alert_state:
		"patrol":
			arc    = Constants.PATROL_VISION_ARC_DEG
			radius = Constants.PATROL_VISION_RADIUS
			alpha  = 0.09
			_cone_mat.albedo_color = Color(1.0, 0.9, 0.2, alpha)
		"curious":
			# Wider cone: guard is actively scanning
			arc    = Constants.PATROL_VISION_ARC_DEG + 40.0
			radius = Constants.PATROL_VISION_RADIUS + 1
			alpha  = 0.18
			_cone_mat.albedo_color = Color(1.0, 0.7, 0.1, alpha)
		"hunting":
			if _is_aiming:
				# ADS: tight, bright red cone — guard has sights on the player
				arc    = 40.0
				radius = Constants.PATROL_ALERT_VISION_RADIUS
				alpha  = 0.40
				_cone_mat.albedo_color = Color(1.0, 0.02, 0.02, alpha)
			else:
				arc    = Constants.PATROL_ALERT_ARC_DEG
				radius = Constants.PATROL_ALERT_VISION_RADIUS
				alpha  = 0.24
				_cone_mat.albedo_color = Color(1.0, 0.15, 0.15, alpha)
		"sweeping":
			# Wide sweep — guard is searching an area
			arc    = 190.0
			radius = Constants.PATROL_VISION_RADIUS
			alpha  = 0.14
			_cone_mat.albedo_color = Color(1.0, 0.5, 0.1, alpha)
		_:  # cautious_return and any future states
			# Slightly wider than patrol — still wary
			arc    = Constants.PATROL_VISION_ARC_DEG + 15.0
			radius = Constants.PATROL_VISION_RADIUS
			alpha  = 0.11
			_cone_mat.albedo_color = Color(0.65, 0.35, 0.90, alpha)

	_cone_inst.mesh = _make_cone_mesh(arc, radius * Constants.TILE_SIZE)

func _make_cone_mesh(arc_deg: float, range_m: float) -> ArrayMesh:
	var half  = deg_to_rad(arc_deg * 0.5)
	var steps = 14
	var verts = PackedVector3Array()
	verts.append(Vector3.ZERO)
	for i in range(steps + 1):
		var a = -half + 2.0 * half * i / steps
		verts.append(Vector3(sin(a) * range_m, 0.0, -cos(a) * range_m))
	var idx = PackedInt32Array()
	for i in range(steps):
		idx.append(0); idx.append(i + 1); idx.append(i + 2)
	var arrays = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_INDEX]  = idx
	var mesh = ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	mesh.surface_set_material(0, _cone_mat)
	return mesh

func _build_hp_bar() -> void:
	var bar_h = 0.07

	var bg_mat = StandardMaterial3D.new()
	bg_mat.albedo_color  = Color(0.12, 0.04, 0.04)
	bg_mat.shading_mode  = BaseMaterial3D.SHADING_MODE_UNSHADED
	bg_mat.no_depth_test = true
	bg_mat.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	var bg_mesh = BoxMesh.new()
	bg_mesh.size     = Vector3(_HP_BAR_W, bar_h, 0.01)
	bg_mesh.material = bg_mat
	_hp_bar_bg          = MeshInstance3D.new()
	_hp_bar_bg.mesh     = bg_mesh
	_hp_bar_bg.position = Vector3(0, 2.05, 0)
	_hp_bar_bg.visible  = false
	add_child(_hp_bar_bg)

	var fg_mat = StandardMaterial3D.new()
	fg_mat.albedo_color  = Color(0.88, 0.12, 0.12)
	fg_mat.shading_mode  = BaseMaterial3D.SHADING_MODE_UNSHADED
	fg_mat.no_depth_test = true
	fg_mat.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	var fg_mesh = BoxMesh.new()
	fg_mesh.size     = Vector3(_HP_BAR_W, bar_h, 0.01)
	fg_mesh.material = fg_mat
	_hp_bar_fg          = MeshInstance3D.new()
	_hp_bar_fg.mesh     = fg_mesh
	_hp_bar_fg.position = Vector3(0, 2.05, 0)
	_hp_bar_fg.visible  = false
	add_child(_hp_bar_fg)

func _update_hp_bar(agent: PatrolAgent) -> void:
	if _hp_bar_bg == null:
		return
	var alive   = agent.is_alive()
	var damaged = agent.hp < agent.max_hp
	_hp_bar_bg.visible = alive and damaged
	_hp_bar_fg.visible = alive and damaged
	if alive and damaged:
		var pct = float(agent.hp) / float(agent.max_hp)
		_hp_bar_fg.scale.x   = maxf(pct, 0.001)
		_hp_bar_fg.position.x = (_HP_BAR_W * 0.5) * (pct - 1.0)

func _build_sus_bar() -> void:
	var bar_h = 0.07
	var bg_mat = StandardMaterial3D.new()
	bg_mat.albedo_color   = Color(0.08, 0.08, 0.0)
	bg_mat.shading_mode   = BaseMaterial3D.SHADING_MODE_UNSHADED
	bg_mat.no_depth_test  = true
	bg_mat.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	var bg_mesh = BoxMesh.new()
	bg_mesh.size     = Vector3(_HP_BAR_W, bar_h, 0.01)
	bg_mesh.material = bg_mat
	_sus_bar_bg          = MeshInstance3D.new()
	_sus_bar_bg.mesh     = bg_mesh
	_sus_bar_bg.position = Vector3(0, 2.18, 0)
	_sus_bar_bg.visible  = false
	add_child(_sus_bar_bg)

	_sus_mat = StandardMaterial3D.new()
	_sus_mat.albedo_color   = Color(1.0, 0.85, 0.0)
	_sus_mat.shading_mode   = BaseMaterial3D.SHADING_MODE_UNSHADED
	_sus_mat.no_depth_test  = true
	_sus_mat.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	var fg_mesh = BoxMesh.new()
	fg_mesh.size     = Vector3(_HP_BAR_W, bar_h, 0.01)
	fg_mesh.material = _sus_mat
	_sus_bar_fg          = MeshInstance3D.new()
	_sus_bar_fg.mesh     = fg_mesh
	_sus_bar_fg.position = Vector3(0, 2.18, 0)
	_sus_bar_fg.visible  = false
	add_child(_sus_bar_fg)

func _update_sus_bar(agent: PatrolAgent) -> void:
	if _sus_bar_bg == null:
		return
	var sus = agent.suspicion
	var show = sus > 0.02 and agent.is_alive()
	_sus_bar_bg.visible = show
	_sus_bar_fg.visible = show
	if show:
		_sus_bar_fg.scale.x    = maxf(sus, 0.001)
		_sus_bar_fg.position.x = (_HP_BAR_W * 0.5) * (sus - 1.0)
		# Yellow → orange → red
		_sus_mat.albedo_color = Color(1.0, lerpf(0.1, 0.85, 1.0 - sus), 0.0)

func _build_debug_marker() -> void:
	_debug_marker            = Node3D.new()
	_debug_marker.top_level  = true   # world-space positioning, ignores parent transform
	add_child(_debug_marker)

	_debug_disc_mat               = StandardMaterial3D.new()
	_debug_disc_mat.shading_mode  = BaseMaterial3D.SHADING_MODE_UNSHADED
	_debug_disc_mat.transparency  = BaseMaterial3D.TRANSPARENCY_ALPHA
	_debug_disc_mat.no_depth_test = true
	_debug_disc_mat.albedo_color  = Color(0.3, 0.9, 1.0, 0.8)

	# Flat disc on the ground to mark the target tile.
	var dm             = CylinderMesh.new()
	dm.top_radius      = 0.22
	dm.bottom_radius   = 0.22
	dm.height          = 0.05
	dm.radial_segments = 8
	dm.material        = _debug_disc_mat
	var disc      = MeshInstance3D.new()
	disc.mesh     = dm
	_debug_marker.add_child(disc)

	# Thin beacon pole so the marker is visible from a distance.
	var pm             = CylinderMesh.new()
	pm.top_radius      = 0.035
	pm.bottom_radius   = 0.035
	pm.height          = 1.4
	pm.radial_segments = 6
	pm.material        = _debug_disc_mat
	var pole      = MeshInstance3D.new()
	pole.mesh     = pm
	pole.position = Vector3(0.0, 0.7, 0.0)
	_debug_marker.add_child(pole)

	_debug_marker.visible = false

# Called by PatrolManager3D every tick when the debug overlay is active.
func update_debug(show: bool, agent: PatrolAgent) -> void:
	if _debug_marker == null:
		return
	_debug_marker.visible = show and agent.is_alive()
	if not show or not agent.is_alive():
		return

	var tgt = agent.get_logical_target()
	var ts  = Constants.TILE_SIZE
	_debug_marker.global_position = Vector3(
		float(tgt.x) * ts + ts * 0.5,
		0.05,
		float(tgt.y) * ts + ts * 0.5
	)

	# Color the beacon by current action so you can read intent at a glance.
	var col: Color
	match agent.current_action:
		"patrol":      col = Color(0.55, 0.55, 0.55, 0.65)
		"return":      col = Color(0.55, 0.25, 0.88, 0.70)
		"investigate": col = Color(1.00, 0.85, 0.10, 0.85)
		"pursue":      col = Color(1.00, 0.15, 0.10, 0.90)
		"engage":      col = Color(1.00, 0.00, 0.00, 1.00)
		"sweep":       col = Color(1.00, 0.50, 0.10, 0.85)
		_:             col = Color(1.00, 1.00, 1.00, 0.65)
	_debug_disc_mat.albedo_color = col

func _state_color(state: String) -> Color:
	# Commander uses purple-tinted palette
	var is_commander = false
	for p_obj in GameWorld.patrols:
		var p = p_obj as PatrolAgent
		if p.id == patrol_id and p.guard_type == "commander":
			is_commander = true
			break
	if is_commander:
		match state:
			"patrol":          return Color(0.58, 0.10, 0.82)
			"curious":         return Color(0.72, 0.55, 0.92)
			"hunting":         return Color(0.90, 0.10, 0.90)
			"sweeping":        return Color(0.75, 0.30, 0.85)
			"cautious_return": return Color(0.50, 0.10, 0.70)
		return Color(0.58, 0.10, 0.82)
	match state:
		"patrol":          return Color(0.80, 0.18, 0.18)
		"curious":         return Color(0.90, 0.70, 0.08)
		"hunting":         return Color(1.00, 0.04, 0.04)
		"sweeping":        return Color(0.90, 0.38, 0.08)
		"cautious_return": return Color(0.58, 0.18, 0.78)
	return Color(0.80, 0.18, 0.18)
