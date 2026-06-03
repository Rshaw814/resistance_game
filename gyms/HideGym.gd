class_name HideGym
extends "res://gyms/GymBase.gd"

## Hide scenario: one operative survives against 2–4 guards.
##
## Operative must stay undetected for max_ticks ticks.
## Guards patrol using belief maps; if they enter LOS and see the operative,
## detection escalates toward capture.
##
## Training signal: how do operative parameters (danger_tolerance,
## max_hide_ticks, belief_map_danger_scale, etc.) affect survival?
## Dataset rows capture operative decision-points + whether the episode
## succeeded. Used by train_action_params.py for behavioral cloning.
##
## Termination:
##   success  — operative survives max_ticks undetected
##   failed   — operative detected (confidence ≥ capture_threshold) by any guard

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

var map_w:              int   = 24
var map_h:              int   = 24
var guard_count:        int   = 2
var capture_threshold:  float = 0.75    # guard confidence → capture
var detection_decay:    float = 0.06    # per tick decay on guard detection conf

# ---------------------------------------------------------------------------
# Operative action parameters (drive the heuristic, logged for training)
# ---------------------------------------------------------------------------

## Use an ActionParamSet if available (set externally before reset).
var action_params = null    # ActionParamSet or null → use defaults

# Default stand-ins when action_params not set
var _danger_tolerance:   float = 4.0
var _max_hide_ticks:     int   = 60
var _danger_path_limit:  float = 9.0

# ---------------------------------------------------------------------------
# Scoring weights
# ---------------------------------------------------------------------------

const REWARD_SURVIVE_TICK:   float = 0.1
const REWARD_SURVIVE_BONUS:  float = 5.0
const REWARD_DETECTED:       float = -2.0
const REWARD_CAPTURED:       float = -10.0
const REWARD_IN_COVER:       float = 0.05

# ---------------------------------------------------------------------------
# Internal
# ---------------------------------------------------------------------------

var _operative:          GymActor = null
var _guards:             Array    = []
var _detection_level:    float    = 0.0   # aggregate across all guards
var _hide_ticks:         int      = 0     # consecutive ticks in hiding state
var _captured:           bool     = false
var _alerted_guards:     int      = 0


func _init() -> void:
	super()
	gym_name = "HideGym"


# =============================================================================
# GymBase implementation
# =============================================================================

func _do_reset(rng_seed: int) -> void:
	_rng.seed = rng_seed

	world.generate_rooms(map_w, map_h, rng_seed, 5, 3, 6)
	world.add_wall_adjacent_cover()
	world.add_cover_scatter(0.07, rng_seed + 7)

	actors.clear()
	_guards.clear()
	_detection_level = 0.0
	_hide_ticks      = 0
	_captured        = false
	_alerted_guards  = 0

	# Read params if provided
	if action_params != null:
		_danger_tolerance  = float(action_params.danger_tolerance)
		_max_hide_ticks    = int(  action_params.max_hide_ticks)
		_danger_path_limit = float(action_params.danger_path_limit)

	# Place operative near cover
	var op_pos := _find_high_cover_tile(_rng)
	_operative = GymActor.new()
	_operative.initialize(0, "resistance", "operative",
			op_pos.x, op_pos.y, world)
	_operative.vision_radius = 5
	_operative.state = "hide"
	actors.append(_operative)

	# Place guards at perimeter / spread positions
	for i in range(guard_count):
		var g_pos := world.random_passable_far(op_pos.x, op_pos.y, 5, _rng)
		var guard := GymActor.new()
		guard.initialize(i + 1, "occupier", "guard",
				g_pos.x, g_pos.y, world)
		guard.vision_radius = 6
		guard.state = "patrol"
		guard.alert_level = 0.1
		_guards.append(guard)
		actors.append(guard)


func _do_step() -> float:
	var reward := REWARD_SURVIVE_TICK

	# --- Operative: perceive, decide, move ---
	_operative.perceive(world, actors, tick)
	var op_reward := _step_operative()
	reward += op_reward

	# --- Guards: perceive, move, update detection ---
	_detection_level = maxf(0.0, _detection_level - detection_decay)
	_alerted_guards  = 0
	for g_v in _guards:
		var g := g_v as GymActor
		g.perceive(world, actors, tick)
		_step_guard(g)
		var gr := _update_guard_detection(g)
		reward += gr

	# --- Capture check ---
	if _detection_level >= capture_threshold:
		_captured = true
		result    = "failed"
		reward   += REWARD_CAPTURED
		_operative.captured = true
		_operative.alive    = false

	# --- Cover reward ---
	if world.cover_at(_operative.pos.x, _operative.pos.y) >= 0.5:
		reward += REWARD_IN_COVER

	return reward


func _is_done() -> bool:
	if _captured:
		return true
	if tick >= max_ticks - 1:
		result = "success"
		return true
	return false


func _collect_ground_truth() -> Dictionary:
	return {
		"operative_x":     _operative.pos.x,
		"operative_y":     _operative.pos.y,
		"operative_alive": _operative.alive,
		"detection_level": snappedf(_detection_level, 0.001),
		"alerted_guards":  _alerted_guards,
		"guard_positions": _guard_positions_gt(),
		"tick":            tick,
	}


# =============================================================================
# Actor heuristics
# =============================================================================

func _step_operative() -> float:
	var reward := 0.0

	# Assess local danger from belief map
	var cur_danger := _operative.belief.danger_at(_operative.pos.x, _operative.pos.y)

	if cur_danger > _danger_tolerance:
		# Move to lower-danger tile
		_operative.state = "evade"
		_hide_ticks = 0
		var safe := _find_safe_tile()
		if safe != _operative.pos:
			_operative.step_toward(safe.x, safe.y, world)
	else:
		# Stay in place or move to better cover
		_hide_ticks += 1
		if _hide_ticks >= _max_hide_ticks:
			# Forced reposition after too long in one spot
			_operative.state = "reposition"
			_hide_ticks = 0
			var better := _find_high_cover_tile(_rng)
			_operative.step_toward(better.x, better.y, world)
		else:
			_operative.state = "hide"

	return reward


func _step_guard(g: GymActor) -> void:
	# Guards use patrol/sweep pattern; escalate on detection
	if g.alert_level > 0.6:
		# Active pursuit: move toward last known operative position
		var lead := _belief_enemy_lead(g)
		if lead != Vector2i(-1, -1):
			g.state = "pursue"
			g.step_toward(lead.x, lead.y, world)
		else:
			g.state = "sweep"
			_patrol_move(g)
	elif g.alert_level > 0.2:
		g.state = "cautious"
		_cautious_move(g)
	else:
		g.state = "patrol"
		_patrol_move(g)


func _update_guard_detection(g: GymActor) -> float:
	var reward := 0.0
	var in_los := world.has_los(g.pos.x, g.pos.y,
			_operative.pos.x, _operative.pos.y)
	var dist   := world.chebyshev(g.pos.x, g.pos.y,
			_operative.pos.x, _operative.pos.y)

	if in_los and dist <= g.vision_radius:
		var cov  := world.cover_at(_operative.pos.x, _operative.pos.y)
		var conf := clampf(1.0 - cov * 0.4 - float(dist) / float(g.vision_radius) * 0.3,
				0.15, 1.0)
		_detection_level = minf(1.0, _detection_level + conf * 0.05)
		g.alert_level    = minf(1.0, g.alert_level + 0.2)
		if g.alert_level >= 0.6:
			_alerted_guards += 1
		reward += REWARD_DETECTED * conf
	else:
		g.alert_level = maxf(0.0, g.alert_level - 0.03)

	return reward


# =============================================================================
# Movement helpers
# =============================================================================

func _find_safe_tile() -> Vector2i:
	var best       := _operative.pos
	var best_score := 999.0
	var radius     := 4
	for dy in range(-radius, radius + 1):
		for dx in range(-radius, radius + 1):
			var cx := _operative.pos.x + dx
			var cy := _operative.pos.y + dy
			if not world.is_passable(cx, cy): continue
			var danger := _operative.belief.danger_at(cx, cy)
			var cov    := world.cover_at(cx, cy)
			var score  := danger - cov * 0.5
			if score < best_score:
				best_score = score
				best       = Vector2i(cx, cy)
	return best


func _find_high_cover_tile(rng: RandomNumberGenerator) -> Vector2i:
	var best     := world.random_passable(rng)
	var best_cov := world.cover_at(best.x, best.y)
	for _i in range(30):
		var t := world.random_passable(rng)
		var c := world.cover_at(t.x, t.y)
		if c > best_cov:
			best_cov = c
			best     = t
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


func _patrol_move(g: GymActor) -> void:
	if not g.has_path():
		var dest := world.random_passable(_rng)
		g.set_path_to(dest.x, dest.y, world)
	g.follow_path(world)


func _cautious_move(g: GymActor) -> void:
	# Move toward last known threat area, short-range
	var lead := _belief_enemy_lead(g)
	if lead != Vector2i(-1, -1):
		g.step_toward(lead.x, lead.y, world)
	else:
		if not g.has_path():
			var dest := world.random_passable(_rng)
			g.set_path_to(dest.x, dest.y, world)
		g.follow_path(world)


# =============================================================================
# Dataset helpers
# =============================================================================

## Build a feature dict for the operative that matches train_action_params.py columns.
func operative_feature_row() -> Dictionary:
	if _operative == null: return {}
	var known_enemies := _operative.belief.get_known_guards(0.15)
	var alerted_n := 0
	for g_d in known_enemies:
		var gd := g_d as Dictionary
		if str(gd.get("alert","")) in ["hunting", "sweeping"]:
			alerted_n += 1
	return {
		"danger_cur":     snappedf(_operative.belief.danger_at(_operative.pos.x, _operative.pos.y), 0.001),
		"next_tile_danger": 0.0,
		"confidence":     1.0,
		"known_guards_n": known_enemies.size(),
		"alerted_n":      alerted_n,
		"belief_tracked": _operative.belief.known_enemy_count(0.15),
		"belief_spread":  0.0,
		"obj_complete":   0,
		"hp_frac":        1.0,
		"turns_elapsed":  tick,
		"personality_risk": 0.5,
		"alive_guards":   _guards.size(),
		"obj_dist":       -1,
		"ext_dist":       -1,
		"path_len":       _operative.path_remaining(),
	}


func _guard_positions_gt() -> Array:
	var out: Array = []
	for g_v in _guards:
		var g := g_v as GymActor
		out.append({"id": g.actor_id, "x": g.pos.x, "y": g.pos.y,
			"state": g.state, "alert": g.alert_level})
	return out
