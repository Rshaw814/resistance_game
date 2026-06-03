class_name GymActor
extends RefCounted

const BeliefMap = preload("res://gyms/BeliefMap.gd")
const GymWorld  = preload("res://gyms/GymWorld.gd")

## Lightweight actor for headless gym scenarios.
##
## Holds position, faction, vision parameters, and a BeliefMap.
## Perception runs against a GymWorld — no scene-tree or GameWorld dependency.
##
## Used as both operative (resistance) and guard (occupier) in gym scenarios.

# ---------------------------------------------------------------------------
# Identity
# ---------------------------------------------------------------------------

var actor_id:  int    = -1
var faction:   String = ""       # "resistance", "occupier", etc.
var role:      String = "agent"  # "operative", "guard", "squad_leader"

# ---------------------------------------------------------------------------
# Position & movement
# ---------------------------------------------------------------------------

var pos:      Vector2i = Vector2i(0, 0)
var prev_pos: Vector2i = Vector2i(0, 0)
var alive:    bool     = true
var captured: bool     = false

# ---------------------------------------------------------------------------
# Vision
# ---------------------------------------------------------------------------

var vision_radius:       int   = 6
var detection_threshold: float = 0.25   # min confidence to "know" an entity
var cover_penalty:       float = 0.3    # cover reduces detected confidence by this fraction

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

var state:         String = "idle"   # free-form state label for logging
var alert_level:   float  = 0.0      # [0,1]
var current_tick:  int    = 0
var ticks_alive:   int    = 0

# ---------------------------------------------------------------------------
# Belief
# ---------------------------------------------------------------------------

var belief: BeliefMap = null

# ---------------------------------------------------------------------------
# Path (simple queue for heuristic movement)
# ---------------------------------------------------------------------------

var _path:      Array  = []
var _path_step: int    = 0

# ---------------------------------------------------------------------------
# Custom data (gyms can store extra state here)
# ---------------------------------------------------------------------------

var data: Dictionary = {}


# =============================================================================
# Initialisation
# =============================================================================

func initialize(id: int, fac: String, rl: String,
		x: int, y: int, world: GymWorld) -> void:
	actor_id = id
	faction  = fac
	role     = rl
	pos      = Vector2i(x, y)
	prev_pos = pos
	alive    = true
	captured = false
	state    = "idle"

	belief = BeliefMap.new()
	belief.initialize(world.width, world.height, id, fac)

	# Prime cover and building layers from world (environment is known)
	for wy in range(world.height):
		for wx in range(world.width):
			belief.set_cover(wx, wy, world.cover_at(wx, wy))
			belief.set_building(wx, wy, 1.0 if world.is_building(wx, wy) else 0.0)


# =============================================================================
# Perception
# =============================================================================

## Run one perception pass: update belief_map from world observation.
## other_actors: Array[GymActor] — all other actors in the scene.
## tick: current simulation tick.
func perceive(world: GymWorld, other_actors: Array, tick: int) -> void:
	if not alive: return
	current_tick = tick

	# Get all cells in LOS
	var visible := world.get_visible_cells(pos.x, pos.y, vision_radius, cover_penalty)

	# Mark all visible cells as seen (potential negative evidence first)
	for cell_v in visible:
		var cell := cell_v as Dictionary
		var cx := int(cell["x"])
		var cy := int(cell["y"])
		var conf := float(cell["confidence"])
		# Negative evidence — nothing seen in this cell
		belief.mark_clear(cx, cy, tick, conf)

	# Now add positive observations for visible actors
	for other_v in other_actors:
		var other := other_v as GymActor
		if other.actor_id == actor_id: continue
		if not other.alive: continue

		var dx := other.pos.x - pos.x
		var dy := other.pos.y - pos.y
		var dist2 := dx * dx + dy * dy
		if dist2 > vision_radius * vision_radius: continue
		if not world.has_los(pos.x, pos.y, other.pos.x, other.pos.y): continue

		var dist   := sqrt(float(dist2))
		var cov    := world.cover_at(other.pos.x, other.pos.y)
		var conf   := clampf(1.0 - cov * cover_penalty - dist / float(vision_radius) * 0.2,
				0.15, 1.0)

		var ekey := "%s_%d" % [other.faction, other.actor_id]

		if other.faction != faction:
			# Enemy
			belief.mark_enemy(other.pos.x, other.pos.y, tick, conf,
					ekey, other.role, "alive",
					_alert_state_string(other.alert_level))
		else:
			# Friendly
			belief.mark_friendly(other.pos.x, other.pos.y, tick, conf, ekey, other.role)

	# Periodic decay
	if tick % 5 == 0:
		belief.decay(tick)
	if tick % 10 == 0:
		belief.recompute_danger()


func _alert_state_string(level: float) -> String:
	if level >= 0.9: return "hunting"
	if level >= 0.6: return "sweeping"
	if level >= 0.3: return "cautious_return"
	if level >= 0.1: return "curious"
	return "patrol"


# =============================================================================
# Movement helpers
# =============================================================================

## Move one step toward (tx, ty). Returns true if position changed.
func step_toward(tx: int, ty: int, world: GymWorld) -> bool:
	if not alive: return false
	var dx := tx - pos.x
	var dy := ty - pos.y
	if dx == 0 and dy == 0: return false

	# Try the preferred axis first, fall back to the other
	var candidates: Array = []
	if absi(dx) >= absi(dy):
		candidates.append(Vector2i(pos.x + sign(dx), pos.y))
		candidates.append(Vector2i(pos.x, pos.y + sign(dy)))
	else:
		candidates.append(Vector2i(pos.x, pos.y + sign(dy)))
		candidates.append(Vector2i(pos.x + sign(dx), pos.y))

	for c in candidates:
		var cv := c as Vector2i
		if world.is_passable(cv.x, cv.y):
			prev_pos = pos
			pos = cv
			return true
	return false


## Follow the precomputed _path. Returns true if moved.
func follow_path(world: GymWorld) -> bool:
	if _path.is_empty() or _path_step >= _path.size():
		return false
	var next := _path[_path_step] as Vector2i
	if world.is_passable(next.x, next.y):
		prev_pos = pos
		pos = next
		_path_step += 1
		return true
	# Path blocked — clear it
	_path.clear()
	_path_step = 0
	return false


## Set a new BFS path to (tx, ty).
func set_path_to(tx: int, ty: int, world: GymWorld) -> bool:
	_path = world.find_path(pos.x, pos.y, tx, ty)
	_path_step = 1   # step 0 is current position
	return not _path.is_empty()


## Clear current path.
func clear_path() -> void:
	_path.clear()
	_path_step = 0


func has_path() -> bool:
	return not _path.is_empty() and _path_step < _path.size()


func path_remaining() -> int:
	if _path.is_empty(): return 0
	return _path.size() - _path_step


# =============================================================================
# Feature vector (for dataset export)
# =============================================================================

## Build a flat feature dictionary suitable for ML training.
## other_actors: Array[GymActor]
func build_features(world: GymWorld, other_actors: Array,
		objective_pos: Vector2i = Vector2i(-1, -1)) -> Dictionary:
	var known_enemies := belief.get_known_guards(0.15) as Array
	var alerted_n := 0
	for g in known_enemies:
		var gd := g as Dictionary
		var al := str(gd.get("alert", "patrol"))
		if al in ["hunting", "sweeping"]:
			alerted_n += 1

	var obj_dist := -1
	if objective_pos != Vector2i(-1, -1):
		obj_dist = world.manhattan(pos.x, pos.y, objective_pos.x, objective_pos.y)

	var danger := belief.danger_at(pos.x, pos.y)
	var next_danger := 0.0
	if has_path() and _path_step < _path.size():
		var np := _path[_path_step] as Vector2i
		next_danger = belief.danger_at(np.x, np.y)

	return {
		"pos_x":          pos.x,
		"pos_y":          pos.y,
		"state":          state,
		"faction":        faction,
		"role":           role,
		"danger_cur":     snappedf(danger, 0.001),
		"next_tile_danger": snappedf(next_danger, 0.001),
		"known_enemies_n": known_enemies.size(),
		"alerted_n":      alerted_n,
		"obj_dist":       obj_dist,
		"path_len":       path_remaining(),
		"cover_cur":      world.cover_at(pos.x, pos.y),
		"alert_level":    snappedf(alert_level, 0.001),
		"ticks_alive":    ticks_alive,
	}


# =============================================================================
# Serialisation
# =============================================================================

func to_dict() -> Dictionary:
	return {
		"id":       actor_id,
		"faction":  faction,
		"role":     role,
		"x":        pos.x,
		"y":        pos.y,
		"state":    state,
		"alive":    alive,
		"captured": captured,
		"alert":    snappedf(alert_level, 0.001),
		"ticks":    ticks_alive,
	}
