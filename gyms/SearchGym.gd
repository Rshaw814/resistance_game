class_name SearchGym
extends "res://gyms/GymBase.gd"

## Search scenario: guards hunt a hiding operative.
##
## Layout: small open map (12–20 tiles), 1 hiding operative, 2–4 guards.
##
## Training signal: how well do guards use belief maps to locate the operative?
## The operative uses simple cover-seeking; guards use belief-map-driven search.
##
## Dataset rows capture guard decision-points: what the guard believed, where
## it moved, and whether it eventually found the operative.
##
## Termination:
##   success  — any guard captures the operative (same tile or adjacent)
##   failed   — operative survives to max_ticks

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

var map_w:        int = 16
var map_h:        int = 16
var guard_count:  int = 3
var capture_dist: int = 1    # Chebyshev distance for capture

# ---------------------------------------------------------------------------
# Scoring weights
# ---------------------------------------------------------------------------

const REWARD_CAPTURE:     float = 10.0
const REWARD_PER_TICK:    float = -0.05   # encourage speed
const REWARD_BELIEF_GAIN: float = 0.5     # guard updated belief toward operative

# ---------------------------------------------------------------------------
# Internal
# ---------------------------------------------------------------------------

var _operative: GymActor = null
var _guards:    Array    = []   # Array[GymActor]
var _captured:  bool     = false
var _operative_start: Vector2i = Vector2i(0, 0)


func _init() -> void:
	super()
	gym_name = "SearchGym"


# =============================================================================
# GymBase implementation
# =============================================================================

func _do_reset(rng_seed: int) -> void:
	_rng.seed = rng_seed

	# Build map
	world.generate_rooms(map_w, map_h, rng_seed, 4, 3, 5)
	world.add_wall_adjacent_cover()
	world.add_cover_scatter(0.06, rng_seed + 1)

	actors.clear()
	_guards.clear()
	_captured = false

	# Place operative at a random high-cover spot
	var op_pos := _find_cover_tile(_rng)
	_operative = GymActor.new()
	_operative.initialize(0, "resistance", "operative",
			op_pos.x, op_pos.y, world)
	_operative.vision_radius = 5
	_operative.state = "hiding"
	_operative_start = op_pos
	actors.append(_operative)

	# Place guards spread around the map
	for i in range(guard_count):
		var g_pos := world.random_passable_far(op_pos.x, op_pos.y, 6, _rng)
		var guard := GymActor.new()
		guard.initialize(i + 1, "occupier", "guard",
				g_pos.x, g_pos.y, world)
		guard.vision_radius = 6
		guard.state = "search"
		guard.alert_level = 0.3   # start cautious
		_guards.append(guard)
		actors.append(guard)


func _do_step() -> float:
	var reward := REWARD_PER_TICK

	# --- Operative heuristic: move to cover, avoid guards ---
	_step_operative()

	# --- Guards: perceive then decide ---
	for g_v in _guards:
		var g := g_v as GymActor
		if not g.alive: continue
		g.perceive(world, actors, tick)
		var extra := _step_guard(g)
		reward += extra

	# --- Capture check ---
	for g_v in _guards:
		var g := g_v as GymActor
		if not g.alive: continue
		if world.chebyshev(g.pos.x, g.pos.y,
				_operative.pos.x, _operative.pos.y) <= capture_dist:
			_captured = true
			result    = "success"
			reward   += REWARD_CAPTURE
			_operative.captured = true
			_operative.alive    = false

	return reward


func _is_done() -> bool:
	return _captured


func _collect_ground_truth() -> Dictionary:
	return {
		"operative_x": _operative.pos.x,
		"operative_y": _operative.pos.y,
		"operative_alive": _operative.alive,
		"guard_positions": _guard_positions(),
		"tick": tick,
	}


# =============================================================================
# Actor heuristics
# =============================================================================

func _step_operative() -> void:
	# Move to highest-cover reachable tile away from nearest guard
	var nearest_guard := _nearest_guard_pos()
	# Seek cover while maintaining distance from guards
	var best_tile  := _operative.pos
	var best_score := -999.0
	var radius     := 3
	for dy in range(-radius, radius + 1):
		for dx in range(-radius, radius + 1):
			var cx := _operative.pos.x + dx
			var cy := _operative.pos.y + dy
			if not world.is_passable(cx, cy): continue
			var cov   := world.cover_at(cx, cy)
			var gdist := world.manhattan(cx, cy, nearest_guard.x, nearest_guard.y)
			var score := cov * 3.0 + float(gdist) * 0.3
			if score > best_score:
				best_score = score
				best_tile  = Vector2i(cx, cy)
	if best_tile != _operative.pos:
		_operative.step_toward(best_tile.x, best_tile.y, world)
	_operative.perceive(world, actors, tick)


func _step_guard(g: GymActor) -> float:
	var reward := 0.0

	# Check if guard has direct LOS to operative
	if world.has_los(g.pos.x, g.pos.y, _operative.pos.x, _operative.pos.y) \
			and world.chebyshev(g.pos.x, g.pos.y,
				_operative.pos.x, _operative.pos.y) <= g.vision_radius:
		# Seen — move directly toward operative
		g.state = "pursue"
		g.alert_level = 1.0
		var moved := g.step_toward(_operative.pos.x, _operative.pos.y, world)
		if moved:
			reward += REWARD_BELIEF_GAIN * 0.5
	else:
		# Use belief map cold lead
		var lead := _belief_cold_lead(g)
		if lead != Vector2i(-1, -1):
			g.state = "search_lead"
			g.step_toward(lead.x, lead.y, world)
			reward += REWARD_BELIEF_GAIN * 0.1
		else:
			# Random patrol within sector
			g.state = "patrol"
			_patrol_move(g)

	return reward


func _belief_cold_lead(g: GymActor) -> Vector2i:
	# Find highest-confidence enemy cell in belief map
	var best_pos  := Vector2i(-1, -1)
	var best_conf := 0.10   # minimum threshold
	for y in range(world.height):
		for x in range(world.width):
			var e := g.belief.enemy_at(x, y)
			if e > best_conf:
				best_conf = e
				best_pos  = Vector2i(x, y)
	return best_pos


func _patrol_move(g: GymActor) -> void:
	if not g.has_path() or g.data.get("patrol_dest", Vector2i(-1,-1)) == g.pos:
		var dest := world.random_passable(_rng)
		g.set_path_to(dest.x, dest.y, world)
		g.data["patrol_dest"] = dest
	g.follow_path(world)


# =============================================================================
# Helpers
# =============================================================================

func _find_cover_tile(rng: RandomNumberGenerator) -> Vector2i:
	var best    := world.random_passable(rng)
	var best_cov := world.cover_at(best.x, best.y)
	for _i in range(20):
		var t := world.random_passable(rng)
		var c := world.cover_at(t.x, t.y)
		if c > best_cov:
			best_cov = c
			best     = t
	return best


func _nearest_guard_pos() -> Vector2i:
	var best := Vector2i(world.width / 2, world.height / 2)
	var best_dist := 9999
	for g_v in _guards:
		var g := g_v as GymActor
		var d := world.manhattan(_operative.pos.x, _operative.pos.y, g.pos.x, g.pos.y)
		if d < best_dist:
			best_dist = d
			best = g.pos
	return best


func _guard_positions() -> Array:
	var out: Array = []
	for g_v in _guards:
		var g := g_v as GymActor
		out.append({"id": g.actor_id, "x": g.pos.x, "y": g.pos.y,
			"state": g.state, "alert": g.alert_level})
	return out
