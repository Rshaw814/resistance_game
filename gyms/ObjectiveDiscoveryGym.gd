class_name ObjectiveDiscoveryGym
extends "res://gyms/GymBase.gd"

## Objective discovery scenario: operative searches buildings for an unknown objective.
##
## The operative starts with no knowledge of where the objective is.
## It must search building interiors to discover it, then signal extraction.
## Guards patrol the map; the operative must avoid detection.
##
## Training signal: recon parameter (recon_duration_mult), belief_conf_threshold,
## and how effectively the operative narrows the search area using belief maps.
##
## Termination:
##   success  — operative reaches objective tile and signals
##   failed   — operative captured
##   timeout  — max_ticks elapsed without finding objective

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

var map_w:             int   = 28
var map_h:             int   = 28
var guard_count:       int   = 3
var capture_threshold: float = 0.80
var recon_duration:    int   = 8    # ticks at objective tile needed to "signal"

# ---------------------------------------------------------------------------
# Operative parameters
# ---------------------------------------------------------------------------

var action_params = null
var _recon_duration_mult:   float      = 1.0
var _belief_conf_threshold: float      = 0.10

# ---------------------------------------------------------------------------
# Scoring weights
# ---------------------------------------------------------------------------

const REWARD_OBJ_FOUND:      float = 10.0
const REWARD_OBJ_SIGNAL:     float = 20.0
const REWARD_PER_TICK:       float = -0.05
const REWARD_NEW_ROOM:       float = 0.5    # exploring an unseen room
const REWARD_CAPTURED:       float = -10.0

# ---------------------------------------------------------------------------
# Internal
# ---------------------------------------------------------------------------

var _operative:       GymActor = null
var _guards:          Array    = []
var _objective_pos:   Vector2i = Vector2i(-1, -1)
var _objective_found: bool     = false
var _signal_ticks:    int      = 0     # ticks spent at objective
var _signal_done:     bool     = false
var _captured:        bool     = false
var _detection_lvl:   float    = 0.0
var _explored_rooms:  Array    = []    # room centres already visited
var _recon_target:    Vector2i = Vector2i(-1, -1)


func _init() -> void:
	super()
	gym_name = "ObjectiveDiscoveryGym"
	max_ticks = 300


# =============================================================================
# GymBase implementation
# =============================================================================

func _do_reset(rng_seed: int) -> void:
	_rng.seed = rng_seed

	world.generate_rooms(map_w, map_h, rng_seed, 7, 4, 7)
	world.add_wall_adjacent_cover()
	world.add_cover_scatter(0.05, rng_seed + 11)

	actors.clear()
	_guards.clear()
	_detection_lvl    = 0.0
	_objective_found  = false
	_signal_ticks     = 0
	_signal_done      = false
	_captured         = false
	_explored_rooms.clear()
	_recon_target     = Vector2i(-1, -1)

	if action_params != null:
		_recon_duration_mult   = float(action_params.recon_duration_mult)
		_belief_conf_threshold = float(action_params.belief_conf_threshold)

	# Pick a random objective tile (one of the building obj_tile markers)
	var obj_tiles := _collect_obj_tiles()
	if obj_tiles.is_empty():
		# Fallback: random building tile
		var bt := _random_building_tile(_rng)
		_objective_pos = bt
	else:
		_objective_pos = obj_tiles[_rng.randi_range(0, obj_tiles.size() - 1)] as Vector2i
	# Mark it on the world (not on the operative's belief — must be discovered)
	world.set_obj_tile(_objective_pos.x, _objective_pos.y, true)

	# Operative starts at map perimeter, far from objective
	var start := world.random_passable_far(_objective_pos.x, _objective_pos.y,
			map_w / 2, _rng)
	_operative = GymActor.new()
	_operative.initialize(0, "resistance", "operative",
			start.x, start.y, world)
	_operative.vision_radius = 5
	_operative.state = "search"
	actors.append(_operative)

	# Guards patrol building interiors
	for i in range(guard_count):
		var g_pos := world.random_passable(_rng)
		var guard := GymActor.new()
		guard.initialize(i + 1, "occupier", "guard",
				g_pos.x, g_pos.y, world)
		guard.vision_radius = 5
		guard.state = "patrol"
		_guards.append(guard)
		actors.append(guard)


func _do_step() -> float:
	var reward := REWARD_PER_TICK

	# Guards
	_detection_lvl = maxf(0.0, _detection_lvl - 0.025)
	for g_v in _guards:
		var g := g_v as GymActor
		g.perceive(world, actors, tick)
		_patrol_guard(g)
		reward += _update_guard_detection(g)

	# Operative
	_operative.perceive(world, actors, tick)
	reward += _step_operative()

	# Capture check
	if _detection_lvl >= capture_threshold:
		_captured = true
		result    = "failed"
		reward   += REWARD_CAPTURED
		_operative.captured = true
		_operative.alive    = false

	return reward


func _is_done() -> bool:
	return _signal_done or _captured


func _collect_ground_truth() -> Dictionary:
	return {
		"operative_x":      _operative.pos.x,
		"operative_y":      _operative.pos.y,
		"objective_x":      _objective_pos.x,
		"objective_y":      _objective_pos.y,
		"obj_dist":         world.manhattan(_operative.pos.x, _operative.pos.y,
				_objective_pos.x, _objective_pos.y),
		"objective_found":  _objective_found,
		"signal_ticks":     _signal_ticks,
		"signal_done":      _signal_done,
		"detection_level":  snappedf(_detection_lvl, 0.001),
		"rooms_explored":   _explored_rooms.size(),
		"tick":             tick,
	}


# =============================================================================
# Operative heuristic
# =============================================================================

func _step_operative() -> float:
	var reward := 0.0

	# Check if objective is now within LOS
	if not _objective_found:
		if world.has_los(_operative.pos.x, _operative.pos.y,
				_objective_pos.x, _objective_pos.y) \
				and world.chebyshev(_operative.pos.x, _operative.pos.y,
					_objective_pos.x, _objective_pos.y) <= _operative.vision_radius:
			_objective_found = true
			_operative.belief.mark_objective(_objective_pos.x, _objective_pos.y,
					tick, 1.0, "primary")
			reward += REWARD_OBJ_FOUND

	if _objective_found:
		# Move to objective and signal
		_operative.state = "signal"
		if _operative.pos == _objective_pos:
			_signal_ticks += 1
			var needed := roundi(float(recon_duration) * _recon_duration_mult)
			if _signal_ticks >= needed:
				_signal_done = true
				result       = "success"
				reward      += REWARD_OBJ_SIGNAL
		else:
			if not _operative.has_path() or tick % 20 == 0:
				_operative.set_path_to(_objective_pos.x, _objective_pos.y, world)
			_operative.follow_path(world)
	else:
		# Search: visit building rooms in order
		reward += _search_step()

	return reward


func _search_step() -> float:
	var reward := 0.0

	# If we're in a new room, note it
	if world.is_building(_operative.pos.x, _operative.pos.y):
		var room_key := "%d,%d" % [_operative.pos.x / 4, _operative.pos.y / 4]
		if not room_key in _explored_rooms:
			_explored_rooms.append(room_key)
			reward += REWARD_NEW_ROOM

	# Pick next recon target if needed
	if _recon_target == Vector2i(-1, -1) \
			or _operative.pos == _recon_target \
			or not world.is_passable(_recon_target.x, _recon_target.y):
		_recon_target = _next_search_target()
		if _recon_target != Vector2i(-1, -1):
			_operative.set_path_to(_recon_target.x, _recon_target.y, world)

	if not _operative.follow_path(world):
		# Path exhausted or blocked — pick new target next tick
		_recon_target = Vector2i(-1, -1)
		_operative.state = "search"
	else:
		_operative.state = "search_move"

	return reward


func _next_search_target() -> Vector2i:
	# Prefer building tiles the operative has NOT recently seen.
	var best     := Vector2i(-1, -1)
	var best_age := -1
	for y in range(world.height):
		for x in range(world.width):
			if not world.is_building(x, y): continue
			var age := _operative.belief.age_at(x, y, tick)
			if age > best_age:
				best_age = age
				best     = Vector2i(x, y)
	if best == Vector2i(-1, -1):
		best = world.random_passable(_rng)
	return best


# =============================================================================
# Guard heuristic
# =============================================================================

func _update_guard_detection(g: GymActor) -> float:
	var in_los := world.has_los(g.pos.x, g.pos.y,
			_operative.pos.x, _operative.pos.y)
	var dist   := world.chebyshev(g.pos.x, g.pos.y,
			_operative.pos.x, _operative.pos.y)
	if in_los and dist <= g.vision_radius:
		var cov  := world.cover_at(_operative.pos.x, _operative.pos.y)
		var conf := clampf(1.0 - cov * 0.4 - float(dist) / float(g.vision_radius) * 0.3,
				0.1, 1.0)
		_detection_lvl = minf(1.0, _detection_lvl + conf * 0.10)
		g.alert_level  = minf(1.0, g.alert_level + 0.15)
		return -conf * 0.15
	else:
		g.alert_level = maxf(0.0, g.alert_level - 0.02)
		return 0.0


func _patrol_guard(g: GymActor) -> void:
	if g.alert_level > 0.5:
		var lead := _belief_enemy_lead(g)
		if lead != Vector2i(-1, -1):
			g.step_toward(lead.x, lead.y, world)
			return
	if not g.has_path():
		# Prefer patrolling inside buildings
		var dest := _random_building_tile(_rng)
		g.set_path_to(dest.x, dest.y, world)
	g.follow_path(world)


func _belief_enemy_lead(g: GymActor) -> Vector2i:
	var best_pos  := Vector2i(-1, -1)
	var best_conf := 0.10
	for y in range(world.height):
		for x in range(world.width):
			var e := g.belief.enemy_at(x, y)
			if e > best_conf:
				best_conf = e
				best_pos  = Vector2i(x, y)
	return best_pos


# =============================================================================
# Helpers
# =============================================================================

func _collect_obj_tiles() -> Array:
	var out: Array = []
	for y in range(world.height):
		for x in range(world.width):
			if world.is_obj_tile(x, y):
				out.append(Vector2i(x, y))
	return out


func _random_building_tile(rng: RandomNumberGenerator) -> Vector2i:
	for _i in range(200):
		var x := rng.randi_range(0, world.width - 1)
		var y := rng.randi_range(0, world.height - 1)
		if world.is_building(x, y) and world.is_passable(x, y):
			return Vector2i(x, y)
	return world.random_passable(rng)
