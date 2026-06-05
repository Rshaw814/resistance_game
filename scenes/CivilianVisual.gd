extends Node3D

# Lightweight 3D body for a civilian.  Kinematic — it lerps toward the logical
# agent's grid tile each frame (same approach as PatrolVisual) and follows the
# terrain height.  No vision cones / HP bars — civilians are simple.

var _agent = null
var _mat: StandardMaterial3D
var _home_interior: Vector3 = Vector3.ZERO   # standing spot inside the home
var _work_interior: Vector3 = Vector3.ZERO   # standing spot inside the workplace

# Breadcrumb trail of tile centres the agent has stepped through, walked in
# order so the body follows the actual (wall-respecting) path instead of cutting
# straight across corners/walls toward a far target.
var _crumbs:     Array    = []
var _last_tile:  Vector2i = Vector2i(-9999, -9999)
var _go_indoor:  bool     = false
var _indoor_target: Vector3 = Vector3.ZERO

const _DIRS: Array = [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]
const CRUMB_MAX: int = 14
const CULL_DIST: int = 42   # tiles — beyond this the body isn't drawn/animated

const STAND_H: float = 0.75
# Match the logical agent's pace (1 tile / sim-tick ≈ 4 m/s) so the trail stays
# short and the body never lags far enough to cut a corner.
const WALK_SPEED:  float = 4.0
const PANIC_SPEED: float = 6.0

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


# Called each sim tick with the latest agent state.
func update(agent) -> void:
	_agent = agent
	if not agent.is_alive():
		visible = false
		return
	var ts: float = Constants.TILE_SIZE
	# Distance cull — only render/animate civilians near the player.  Logical
	# simulation (movement, traffic field, social) keeps running regardless.
	var pl = GameWorld.player
	var near: bool = pl != null and \
		(abs(agent.x - pl.x) + abs(agent.y - pl.y)) <= CULL_DIST
	if not near:
		visible = false
		# Keep the body tracking the agent so it's correct when it re-appears.
		position = Vector3(agent.x * ts + ts * 0.5,
			_ground_y(agent.x, agent.y) + STAND_H, agent.y * ts + ts * 0.5)
		_crumbs.clear()
		_last_tile = Vector2i(agent.x, agent.y)
		return
	visible = true
	# Drop a breadcrumb whenever the agent steps to a new (passable) tile.
	var tile := Vector2i(agent.x, agent.y)
	if tile != _last_tile:
		_last_tile = tile
		_crumbs.append(Vector3(tile.x * ts + ts * 0.5,
			_ground_y(tile.x, tile.y) + STAND_H, tile.y * ts + ts * 0.5))
		if _crumbs.size() > CRUMB_MAX:
			_crumbs.pop_front()
	# Once the trail is walked out, step indoors for home/work/hide states.
	# Home/work/hiding put the body inside its own building; bar/church/market/
	# park leave it outdoors at the venue door (it gathered there via breadcrumbs).
	_go_indoor = agent.state in ["at_home", "at_work", "hide", "cower"]
	if _go_indoor:
		_indoor_target = _work_interior if agent.state == "at_work" else _home_interior
	# Subtle fear tint — calm colour shifts toward pale when panicking.
	if agent.fear >= 0.35:
		_mat.albedo_color = COLORS[agent.id % COLORS.size()].lerp(
			Color(0.85, 0.80, 0.78), clampf(agent.fear, 0.0, 1.0) * 0.5)
	else:
		_mat.albedo_color = COLORS[agent.id % COLORS.size()]


func _process(delta: float) -> void:
	if not visible:
		return
	# Next goal: the front breadcrumb, else the indoor spot, else hold.
	var tgt: Vector3
	if not _crumbs.is_empty():
		tgt = _crumbs[0]
	elif _go_indoor:
		tgt = _indoor_target
	else:
		tgt = position

	var spd: float = WALK_SPEED
	if _agent != null and (_agent.state == "flee" or _agent.state == "fight"):
		spd = PANIC_SPEED

	var horiz := Vector3(tgt.x - position.x, 0.0, tgt.z - position.z)
	if horiz.length() > 0.02:
		var dir := horiz.normalized()
		var step := dir * spd * delta
		if step.length() >= horiz.length():
			position.x = tgt.x
			position.z = tgt.z
			if not _crumbs.is_empty():
				_crumbs.pop_front()   # reached this breadcrumb; advance
		else:
			position.x += step.x
			position.z += step.z
		var yaw := atan2(-dir.x, -dir.z)
		rotation.y = lerp_angle(rotation.y, yaw, delta * 10.0)
	position.y = lerpf(position.y, tgt.y, delta * 6.0)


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
