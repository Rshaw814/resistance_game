extends Node3D

# Lightweight 3D body for a civilian.  Kinematic — it lerps toward the logical
# agent's grid tile each frame (same approach as PatrolVisual) and follows the
# terrain height.  No vision cones / HP bars — civilians are simple.

var _agent = null
var _mat: StandardMaterial3D
var _target: Vector3 = Vector3.ZERO
var _home_interior: Vector3 = Vector3.ZERO   # standing spot inside the home
var _work_interior: Vector3 = Vector3.ZERO   # standing spot inside the workplace

const _DIRS: Array = [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]

const STAND_H: float = 0.75
const WALK_SPEED:  float = 3.0
const PANIC_SPEED: float = 5.5

# Muted civilian clothing tones — distinct from guards (alert-coloured) and
# operatives (bright).  Index by id for per-person variety.
const COLORS: Array = [
	Color(0.55, 0.45, 0.35),   # tan
	Color(0.35, 0.42, 0.52),   # slate blue
	Color(0.45, 0.50, 0.40),   # olive grey
	Color(0.58, 0.52, 0.48),   # warm grey
	Color(0.40, 0.35, 0.45),   # dusty plum
	Color(0.50, 0.48, 0.36),   # khaki
]


func setup(agent) -> void:
	_agent = agent
	_mat = StandardMaterial3D.new()
	_mat.albedo_color = COLORS[agent.id % COLORS.size()]
	_mat.roughness    = 0.9
	# Unarmed (with_weapon = false), slightly smaller than soldiers.
	add_child(SoldierBodyBuilder.build(_mat, 0.92, false))
	# Cache the interior standing spots (a tile inside the building, not the
	# street-side access tile) so "at home" / "at work" puts them indoors.
	_home_interior = _interior_pos(agent.home_tile)
	_work_interior = _interior_pos(agent.work_tile)
	position = _home_interior   # civilians start the day at home (inside)
	_target  = position


# Called each sim tick with the latest agent state.
func update(agent) -> void:
	_agent  = agent
	visible = agent.is_alive()
	if not visible:
		return
	# Indoors when home/working/hiding; otherwise at the live grid position.
	if agent.state == "at_home" or agent.state == "hide" or agent.state == "cower":
		_target = _home_interior
	elif agent.state == "at_work":
		_target = _work_interior
	else:
		var ts: float = Constants.TILE_SIZE
		_target = Vector3(agent.x * ts + ts * 0.5,
			_ground_y(agent.x, agent.y) + STAND_H, agent.y * ts + ts * 0.5)
	# Subtle fear tint — calm colour shifts toward pale when panicking.
	if agent.fear >= 0.35:
		_mat.albedo_color = COLORS[agent.id % COLORS.size()].lerp(
			Color(0.85, 0.80, 0.78), clampf(agent.fear, 0.0, 1.0) * 0.5)
	else:
		_mat.albedo_color = COLORS[agent.id % COLORS.size()]


func _process(delta: float) -> void:
	if not visible:
		return
	var to := _target - position
	var horiz := Vector3(to.x, 0.0, to.z)
	if horiz.length() > 0.02:
		var dir := horiz.normalized()
		var spd: float = WALK_SPEED
		if _agent != null and (_agent.state == "flee" or _agent.state == "fight"):
			spd = PANIC_SPEED
		var step := dir * spd * delta
		if step.length() >= horiz.length():
			position.x = _target.x
			position.z = _target.z
		else:
			position.x += step.x
			position.z += step.z
		var yaw := atan2(-dir.x, -dir.z)
		rotation.y = lerp_angle(rotation.y, yaw, delta * 10.0)
	position.y = lerpf(position.y, _target.y, delta * 6.0)


# World position one tile inside the building adjacent to `anchor` (the access
# tile).  Falls back to the anchor itself if no building neighbour is found.
func _interior_pos(anchor: Vector2i) -> Vector3:
	var ts: float = Constants.TILE_SIZE
	if anchor.x < 0 or GameWorld.world.is_empty():
		return Vector3(anchor.x * ts + ts * 0.5, STAND_H, anchor.y * ts + ts * 0.5)
	for d in _DIRS:
		var n: Vector2i = anchor + (d as Vector2i)
		if n.x < 0 or n.x >= GameWorld.width or n.y < 0 or n.y >= GameWorld.height:
			continue
		if not (GameWorld.world[n.y][n.x] as Tile).is_passable():
			return Vector3(n.x * ts + ts * 0.5,
				_ground_y(n.x, n.y) + STAND_H, n.y * ts + ts * 0.5)
	return Vector3(anchor.x * ts + ts * 0.5,
		_ground_y(anchor.x, anchor.y) + STAND_H, anchor.y * ts + ts * 0.5)


func _ground_y(gx: int, gy: int) -> float:
	if gy < 0 or gy >= GameWorld.height or gx < 0 or gx >= GameWorld.width:
		return 0.0
	# Prefer the smoothed mesh surface (matches what the player/world renders on);
	# fall back to raw tile height if World3D isn't available.
	if GameWorld.world_3d != null:
		return GameWorld.world_3d.ground_surface_y(gx, gy)
	if GameWorld.world.is_empty():
		return 0.0
	return (GameWorld.world[gy][gx] as Tile).height * Constants.HILL_SCALE
