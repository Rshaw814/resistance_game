class_name CoverTraversalGym
extends "res://gyms/GymBase.gd"

## Cover traversal scenario: operative moves start→goal minimising exposure.
##
## One operative navigates from a fixed start to a fixed goal across a map
## with varying cover and patrolling guards. The operative must balance speed
## (fewer ticks) against exposure (crossing open ground in front of guards).
##
## Training signal: what path-planning parameters (danger_path_limit,
## belief_map_danger_scale) lead to low exposure while still reaching the goal?
##
## Termination:
##   success  — operative reaches goal within max_ticks
##   failed   — operative captured (detected above threshold)
##   timeout  — max_ticks elapsed without reaching goal

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

var map_w:             int   = 24
var map_h:             int   = 24
var guard_count:       int   = 2
var capture_threshold: float = 0.80

# ---------------------------------------------------------------------------
# Operative parameters (loaded from action_params if provided)
# ---------------------------------------------------------------------------

var action_params = null
var _danger_path_limit:   float = 9.0
var _danger_tolerance:    float = 4.0

# ---------------------------------------------------------------------------
# Scoring weights
# ---------------------------------------------------------------------------

const REWARD_REACH_GOAL:      float = 15.0
const REWARD_PER_TICK:        float = -0.1    # encourage speed
const REWARD_STEP_TOWARD:     float = 0.2     # shaped distance reward
const REWARD_EXPOSURE:        float = -0.3    # entering a high-danger tile
const REWARD_CAPTURED:        float = -10.0

# ---------------------------------------------------------------------------
# Internal
# ---------------------------------------------------------------------------

var _operative:     GymActor  = null
var _guards:        Array     = []
var _goal_pos:      Vector2i  = Vector2i(-1, -1)
var _prev_dist:     int       = 999
var _detection_lvl: float     = 0.0
var _reached_goal:  bool      = false
var _captured:      bool      = false


func _init() -> void:
	super()
	gym_name = "CoverTraversalGym"


# =============================================================================
# GymBase implementation
# =============================================================================

func _do_reset(rng_seed: int) -> void:
	_rng.seed = rng_seed

	world.generate_rooms(map_w, map_h, rng_seed, 6, 4, 7)
	world.add_wall_adjacent_cover()
	world.add_cover_scatter(0.08, rng_seed + 3)

	actors.clear()
	_guards.clear()
	_detection_lvl = 0.0
	_reached_goal  = false
	_captured      = false

	if action_params != null:
		_danger_path_limit = float(action_params.danger_path_limit)
		_danger_tolerance  = float(action_params.danger_tolerance)

	# Start: top-left quadrant; goal: bottom-right quadrant (forced cross-map)
	var start := world.random_passable_far(
			map_w * 3 / 4, map_h * 3 / 4, map_w / 3, _rng)
	_goal_pos = world.random_passable_far(start.x, start.y, map_w / 2, _rng)

	_operative = GymActor.new()
	_operative.initialize(0, "resistance", "operative",
			start.x, start.y, world)
	_operative.vision_radius = 5
	_operative.state = "traverse"
	actors.append(_operative)

	# Initial path
	_operative.set_path_to(_goal_pos.x, _goal_pos.y, world)
	_prev_dist = world.manhattan(start.x, start.y, _goal_pos.x, _goal_pos.y)

	# Place guards patrolling key corridors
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

	# --- Guards perceive and patrol ---
	_detection_lvl = maxf(0.0, _detection_lvl - 0.03)
	for g_v in _guards:
		var g := g_v as GymActor
		g.perceive(world, actors, tick)
		_patrol_guard(g)
		var dr := _update_guard_detection(g)
		reward += dr

	# --- Operative perceive and move ---
	_operative.perceive(world, actors, tick)
	var op_reward := _step_operative()
	reward += op_reward

	# --- Capture check ---
	if _detection_lvl >= capture_threshold:
		_captured = true
		result    = "failed"
		reward   += REWARD_CAPTURED
		_operative.captured = true
		_operative.alive    = false

	# --- Goal check ---
	if world.chebyshev(_operative.pos.x, _operative.pos.y,
			_goal_pos.x, _goal_pos.y) == 0:
		_reached_goal = true
		result        = "success"
		reward       += REWARD_REACH_GOAL

	return reward


func _is_done() -> bool:
	return _reached_goal or _captured


func _collect_ground_truth() -> Dictionary:
	return {
		"operative_x":     _operative.pos.x,
		"operative_y":     _operative.pos.y,
		"goal_x":          _goal_pos.x,
		"goal_y":          _goal_pos.y,
		"dist_to_goal":    world.manhattan(_operative.pos.x, _operative.pos.y,
				_goal_pos.x, _goal_pos.y),
		"detection_level": snappedf(_detection_lvl, 0.001),
		"reached_goal":    _reached_goal,
		"captured":        _captured,
		"tick":            tick,
	}


# =============================================================================
# Actor heuristics
# =============================================================================

func _step_operative() -> float:
	var reward := 0.0

	var cur_danger := _operative.belief.danger_at(_operative.pos.x, _operative.pos.y)
	var cur_dist   := world.manhattan(_operative.pos.x, _operative.pos.y,
			_goal_pos.x, _goal_pos.y)

	if cur_danger > _danger_path_limit:
		# Reroute: temporarily move to a safe detour waypoint
		_operative.state = "reroute"
		var detour := _find_detour_waypoint()
		if detour != _operative.pos:
			if not _operative.has_path():
				_operative.set_path_to(detour.x, detour.y, world)
			_operative.follow_path(world)
		else:
			# No detour found — proceed anyway (emergency)
			_operative.set_path_to(_goal_pos.x, _goal_pos.y, world)
			_operative.follow_path(world)
	elif cur_danger > _danger_tolerance:
		# Slow down — stay put or step toward low-danger adjacent tile
		_operative.state = "cautious"
		var safe := _safe_step_toward_goal()
		if safe != _operative.pos:
			_operative.step_toward(safe.x, safe.y, world)
	else:
		# Proceed on path
		_operative.state = "traverse"
		if not _operative.has_path():
			_operative.set_path_to(_goal_pos.x, _goal_pos.y, world)
		_operative.follow_path(world)

	# Shaped distance reward
	var new_dist := world.manhattan(_operative.pos.x, _operative.pos.y,
			_goal_pos.x, _goal_pos.y)
	if new_dist < _prev_dist:
		reward += REWARD_STEP_TOWARD
	_prev_dist = new_dist

	# Exposure penalty for high-danger tile
	if cur_danger > 2.0:
		reward += REWARD_EXPOSURE * minf(cur_danger / 5.0, 1.0)

	return reward


func _update_guard_detection(g: GymActor) -> float:
	var in_los := world.has_los(g.pos.x, g.pos.y,
			_operative.pos.x, _operative.pos.y)
	var dist   := world.chebyshev(g.pos.x, g.pos.y,
			_operative.pos.x, _operative.pos.y)
	if in_los and dist <= g.vision_radius:
		var cov  := world.cover_at(_operative.pos.x, _operative.pos.y)
		var conf := clampf(1.0 - cov * 0.4 - float(dist) / float(g.vision_radius) * 0.3,
				0.1, 1.0)
		_detection_lvl = minf(1.0, _detection_lvl + conf * 0.12)
		g.alert_level  = minf(1.0, g.alert_level + 0.15)
		return -conf * 0.2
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
		var dest := world.random_passable(_rng)
		g.set_path_to(dest.x, dest.y, world)
	g.follow_path(world)


# =============================================================================
# Helpers
# =============================================================================

func _find_detour_waypoint() -> Vector2i:
	# Find a passable tile with low danger that's between current pos and goal
	var best    := _operative.pos
	var best_score := -999.0
	var radius  := 5
	for dy in range(-radius, radius + 1):
		for dx in range(-radius, radius + 1):
			var cx := _operative.pos.x + dx
			var cy := _operative.pos.y + dy
			if not world.is_passable(cx, cy): continue
			var danger  := _operative.belief.danger_at(cx, cy)
			var gdist   := world.manhattan(cx, cy, _goal_pos.x, _goal_pos.y)
			# Score: low danger, not going too far from goal
			var score := -danger * 2.0 - float(gdist) * 0.1
			if score > best_score:
				best_score = score
				best       = Vector2i(cx, cy)
	return best


func _safe_step_toward_goal() -> Vector2i:
	# One step toward goal with minimum danger
	var best      := _operative.pos
	var best_score := -999.0
	for d in [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]:
		var dv := d as Vector2i
		var nx := _operative.pos.x + dv.x
		var ny := _operative.pos.y + dv.y
		if not world.is_passable(nx, ny): continue
		var danger  := _operative.belief.danger_at(nx, ny)
		var gdist   := world.manhattan(nx, ny, _goal_pos.x, _goal_pos.y)
		var score := -float(gdist) * 0.5 - danger
		if score > best_score:
			best_score = score
			best       = Vector2i(nx, ny)
	return best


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
