class_name RoomClearingGym
extends "res://gyms/GymBase.gd"

## Room clearing scenario: systematic indoor search of a building.
##
## One or two operatives must clear (observe) every room of an indoor map.
## Guards are present inside; operatives must clear rooms without being captured.
## A room is cleared when all its floor tiles have been seen this episode.
##
## Training signal: how does systematic vs random search strategy perform?
## Which belief parameters (belief_conf_threshold, recon_duration_mult) lead
## to complete clearance? Dataset rows capture per-tick operative decisions.
##
## Termination:
##   success  — all rooms cleared
##   failed   — all operatives captured
##   timeout  — max_ticks elapsed

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

var map_w:             int   = 20
var map_h:             int   = 20
var guard_count:       int   = 2
var operative_count:   int   = 1
var capture_threshold: float = 0.80

# ---------------------------------------------------------------------------
# Operative parameters
# ---------------------------------------------------------------------------

var action_params = null
var _belief_conf_threshold: float      = 0.10

# ---------------------------------------------------------------------------
# Scoring weights
# ---------------------------------------------------------------------------

const REWARD_TILE_SEEN:      float = 0.1
const REWARD_ROOM_CLEARED:   float = 2.0
const REWARD_ALL_CLEARED:    float = 15.0
const REWARD_PER_TICK:       float = -0.05
const REWARD_CAPTURED:       float = -8.0

# ---------------------------------------------------------------------------
# Internal — rooms
# ---------------------------------------------------------------------------

## Room dict: {x, y, w, h, tiles: Array[Vector2i], cleared: bool}
var _rooms:         Array = []
var _operatives:    Array = []
var _guards:        Array = []
var _detection_lvl: float = 0.0
var _all_cleared:   bool  = false
var _all_captured:  bool  = false

## Flat set of tile keys "x,y" already seen this episode by any operative.
var _seen_tiles:    Dictionary = {}


func _init() -> void:
	super()
	gym_name = "RoomClearingGym"
	max_ticks = 250


# =============================================================================
# GymBase implementation
# =============================================================================

func _do_reset(rng_seed: int) -> void:
	_rng.seed = rng_seed

	world.generate_rooms(map_w, map_h, rng_seed, 5, 3, 6)
	world.add_wall_adjacent_cover()

	actors.clear()
	_guards.clear()
	_operatives.clear()
	_rooms.clear()
	_seen_tiles.clear()
	_detection_lvl = 0.0
	_all_cleared   = false
	_all_captured  = false

	if action_params != null:
		_belief_conf_threshold = float(action_params.belief_conf_threshold)

	# Build room list from world building tiles (approximate grid of rooms)
	_rooms = _extract_rooms()

	# Place operatives at room entrances (map perimeter buildings)
	for i in range(operative_count):
		var start := _room_entrance(_rooms, i, _rng)
		var op := GymActor.new()
		op.initialize(i, "resistance", "operative",
				start.x, start.y, world)
		op.vision_radius = 4
		op.state = "clear"
		op.data["room_target"] = -1   # index into _rooms
		_operatives.append(op)
		actors.append(op)

	# Place guards inside rooms
	for i in range(guard_count):
		var room := _rooms[_rng.randi_range(0, _rooms.size() - 1)] as Dictionary
		var g_pos := _random_room_tile(room, _rng)
		var guard := GymActor.new()
		guard.initialize(operative_count + i, "occupier", "guard",
				g_pos.x, g_pos.y, world)
		guard.vision_radius = 4
		guard.state = "patrol"
		_guards.append(guard)
		actors.append(guard)


func _do_step() -> float:
	var reward := REWARD_PER_TICK

	# Guards
	_detection_lvl = maxf(0.0, _detection_lvl - 0.03)
	for g_v in _guards:
		var g := g_v as GymActor
		if not g.alive: continue
		g.perceive(world, actors, tick)
		_patrol_guard(g)

	# Operatives perceive and clear
	var all_ops_dead := true
	for op_v in _operatives:
		var op := op_v as GymActor
		if not op.alive: continue
		all_ops_dead = false
		op.perceive(world, actors, tick)
		reward += _step_operative(op)
		reward += _update_detection(op)

	if all_ops_dead:
		_all_captured = true
		result        = "failed"

	# Tile accounting
	reward += _account_new_tiles()

	# Room clearance
	var all_done := true
	for room_v in _rooms:
		var room := room_v as Dictionary
		if not bool(room.get("cleared", false)):
			all_done = false
			if _room_is_cleared(room):
				room["cleared"] = true
				reward += REWARD_ROOM_CLEARED

	if all_done:
		_all_cleared = true
		result       = "success"
		reward      += REWARD_ALL_CLEARED

	return reward


func _is_done() -> bool:
	return _all_cleared or _all_captured


func _collect_ground_truth() -> Dictionary:
	var cleared_count := 0
	for room_v in _rooms:
		var room := room_v as Dictionary
		if bool(room.get("cleared", false)):
			cleared_count += 1
	var op_alive := 0
	for op_v in _operatives:
		var op := op_v as GymActor
		if op.alive: op_alive += 1
	return {
		"rooms_total":    _rooms.size(),
		"rooms_cleared":  cleared_count,
		"tiles_seen":     _seen_tiles.size(),
		"operatives_alive": op_alive,
		"detection_level": snappedf(_detection_lvl, 0.001),
		"all_cleared":    _all_cleared,
		"tick":           tick,
	}


# =============================================================================
# Operative heuristic
# =============================================================================

func _step_operative(op: GymActor) -> float:
	var reward := 0.0

	# Pick a room to target (one not yet cleared, least explored)
	var rt_idx: int = int(op.data.get("room_target", -1))
	if rt_idx < 0 or rt_idx >= _rooms.size() \
			or bool((_rooms[rt_idx] as Dictionary).get("cleared", false)):
		rt_idx = _pick_next_room(op)
		op.data["room_target"] = rt_idx

	if rt_idx < 0:
		op.state = "idle"
		return reward

	var target_room := _rooms[rt_idx] as Dictionary
	var room_tiles  := target_room.get("tiles", []) as Array

	if room_tiles.is_empty():
		op.data["room_target"] = -1
		return reward

	# Move toward the least-seen tile in target room
	var target_tile := _least_seen_room_tile(room_tiles, op)
	if target_tile == op.pos:
		# At a room tile — pick next
		target_tile = _least_seen_room_tile(room_tiles, op)
		if target_tile == op.pos:
			op.data["room_target"] = -1   # room done
			return reward

	op.state = "clearing"
	if not op.has_path() or tick % 15 == 0:
		op.set_path_to(target_tile.x, target_tile.y, world)
	op.follow_path(world)

	return reward


func _update_detection(op: GymActor) -> float:
	var reward := 0.0
	for g_v in _guards:
		var g := g_v as GymActor
		if not g.alive: continue
		var in_los := world.has_los(g.pos.x, g.pos.y, op.pos.x, op.pos.y)
		var dist   := world.chebyshev(g.pos.x, g.pos.y, op.pos.x, op.pos.y)
		if in_los and dist <= g.vision_radius:
			var cov  := world.cover_at(op.pos.x, op.pos.y)
			var conf := clampf(1.0 - cov * 0.4 - float(dist) / float(g.vision_radius) * 0.3,
					0.1, 1.0)
			_detection_lvl = minf(1.0, _detection_lvl + conf * 0.10)
			g.alert_level  = minf(1.0, g.alert_level + 0.15)
			if _detection_lvl >= capture_threshold:
				op.captured = true
				op.alive    = false
				result      = "failed"
				reward     += REWARD_CAPTURED
		else:
			g.alert_level = maxf(0.0, g.alert_level - 0.02)
	return reward


func _account_new_tiles() -> float:
	var reward := 0.0
	for op_v in _operatives:
		var op := op_v as GymActor
		if not op.alive: continue
		# All tiles in LOS this tick count as seen
		var vis := world.get_los_set(op.pos.x, op.pos.y, op.vision_radius)
		for tv in vis:
			var t := tv as Vector2i
			var key := "%d,%d" % [t.x, t.y]
			if not _seen_tiles.has(key) and world.is_building(t.x, t.y):
				_seen_tiles[key] = tick
				reward += REWARD_TILE_SEEN
	return reward


# =============================================================================
# Guard heuristic
# =============================================================================

func _patrol_guard(g: GymActor) -> void:
	if g.alert_level > 0.5:
		var lead := _belief_enemy_lead(g)
		if lead != Vector2i(-1, -1):
			g.step_toward(lead.x, lead.y, world)
			return
	if not g.has_path():
		var room := _rooms[_rng.randi_range(0, _rooms.size() - 1)] as Dictionary
		var dest := _random_room_tile(room, _rng)
		g.set_path_to(dest.x, dest.y, world)
	g.follow_path(world)


func _belief_enemy_lead(g: GymActor) -> Vector2i:
	var best_pos  := Vector2i(-1, -1)
	var best_conf := _belief_conf_threshold
	for y in range(world.height):
		for x in range(world.width):
			var e := g.belief.enemy_at(x, y)
			if e > best_conf:
				best_conf = e
				best_pos  = Vector2i(x, y)
	return best_pos


# =============================================================================
# Room utilities
# =============================================================================

func _extract_rooms() -> Array:
	## Approximate rooms by scanning connected building regions.
	## Uses a flood-fill partition at 4×4 grid cells — fast and stable.
	var room_dict: Dictionary = {}
	for y in range(world.height):
		for x in range(world.width):
			if not world.is_building(x, y) or not world.is_passable(x, y): continue
			var rx := x / 4
			var ry := y / 4
			var key := "%d,%d" % [rx, ry]
			if not room_dict.has(key):
				room_dict[key] = {
					"x": rx * 4, "y": ry * 4,
					"w": 4, "h": 4,
					"tiles": [],
					"cleared": false,
				}
			(room_dict[key]["tiles"] as Array).append(Vector2i(x, y))

	var rooms: Array = []
	for v in room_dict.values():
		var room := v as Dictionary
		if (room["tiles"] as Array).size() >= 2:
			rooms.append(room)
	if rooms.is_empty():
		# Fallback: treat whole passable area as one room
		var tiles: Array = []
		for y in range(world.height):
			for x in range(world.width):
				if world.is_passable(x, y):
					tiles.append(Vector2i(x, y))
		rooms.append({"x": 0, "y": 0, "w": world.width, "h": world.height,
			"tiles": tiles, "cleared": false})
	return rooms


func _room_is_cleared(room: Dictionary) -> bool:
	var tiles := room.get("tiles", []) as Array
	if tiles.is_empty(): return true
	var threshold := int(tiles.size() * 0.75)   # 75% of tiles seen = cleared
	var seen := 0
	for tv in tiles:
		var t := tv as Vector2i
		if _seen_tiles.has("%d,%d" % [t.x, t.y]):
			seen += 1
	return seen >= threshold


func _pick_next_room(op: GymActor) -> int:
	var best_idx   := -1
	var best_score := -999.0
	for i in range(_rooms.size()):
		var room := _rooms[i] as Dictionary
		if bool(room.get("cleared", false)): continue
		var tiles  := room.get("tiles", []) as Array
		var cx     := int(room.get("x", 0)) + int(room.get("w", 4)) / 2
		var cy     := int(room.get("y", 0)) + int(room.get("h", 4)) / 2
		var dist   := world.manhattan(op.pos.x, op.pos.y, cx, cy)
		# Count unseen tiles in room
		var unseen := 0
		for tv in tiles:
			var t := tv as Vector2i
			if not _seen_tiles.has("%d,%d" % [t.x, t.y]):
				unseen += 1
		if unseen == 0: continue
		var score := float(unseen) * 2.0 - float(dist) * 0.1
		if score > best_score:
			best_score = score
			best_idx   = i
	return best_idx


func _least_seen_room_tile(tiles: Array, op: GymActor) -> Vector2i:
	var best     := op.pos
	var best_age := -1
	for tv in tiles:
		var t := tv as Vector2i
		if not world.is_passable(t.x, t.y): continue
		var age := op.belief.age_at(t.x, t.y, tick)
		if age > best_age:
			best_age = age
			best     = t
	return best


func _room_entrance(rooms: Array, op_idx: int, rng: RandomNumberGenerator) -> Vector2i:
	if rooms.is_empty():
		return world.random_passable(rng)
	var ridx := op_idx % rooms.size()
	var room := rooms[ridx] as Dictionary
	var tiles := room.get("tiles", []) as Array
	if not tiles.is_empty():
		return tiles[0] as Vector2i
	return world.random_passable(rng)


func _random_room_tile(room: Dictionary, rng: RandomNumberGenerator) -> Vector2i:
	var tiles := room.get("tiles", []) as Array
	if tiles.is_empty(): return world.random_passable(rng)
	return tiles[rng.randi_range(0, tiles.size() - 1)] as Vector2i
