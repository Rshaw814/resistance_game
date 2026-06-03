class_name BeliefMap
extends RefCounted

## Gym-specific per-actor belief map with named layers.
##
## Cleaner ergonomic interface than ActorBeliefMap — designed for headless
## gym use where we want fast, convenient read/write access by layer name.
##
## Layers
## ------
##   enemy     — presence confidence of hostile entities  [-1, +1]
##   friendly  — presence confidence of allied entities   [-1, +1]
##   cover     — cover quality (0 = none, 1 = full cover) [0, 1]
##   building  — building presence                        [0, 1]
##   objective — objective presence                       [-1, +1]
##   danger    — derived danger score                     [0, ∞)
##
## Confidence semantics: +1.0 certain present, 0.0 unknown, -1.0 certain absent.
## Negative evidence (mark_clear) pushes presence toward -1 without disturbing
## other layers.
##
## All arrays are flat PackedFloat32Array indexed by  y * width + x.

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

const ENEMY_DECAY_RATE:     float = 0.006   # per tick decay on enemy confidence
const FRIENDLY_DECAY_RATE:  float = 0.004
const OBJECTIVE_DECAY_RATE: float = 0.002   # objectives are more static
const CLEAR_PUSH_STRENGTH:  float = 0.30    # how hard mark_clear pushes toward -1
const DANGER_SCALE:         float = 6.0     # maps [0,1] belief danger to danger score
const DANGER_LOS_BONUS:     float = 2.0
const DANGER_MIN_DIST:      float = 1.0
const DANGER_FALLOFF:       float = 3.0     # distance beyond which contribution drops fast

## Layer indices — used internally and by iterators.
enum Layer { ENEMY = 0, FRIENDLY = 1, COVER = 2, BUILDING = 3, OBJECTIVE = 4, DANGER = 5 }
const LAYER_COUNT: int = 6

# ---------------------------------------------------------------------------
# Identity
# ---------------------------------------------------------------------------

var actor_id:      int    = -1
var actor_faction: String = ""
var width:         int    = 0
var height:        int    = 0

# ---------------------------------------------------------------------------
# Grid data (flat arrays)
# ---------------------------------------------------------------------------

var _enemy:     PackedFloat32Array
var _friendly:  PackedFloat32Array
var _cover:     PackedFloat32Array
var _building:  PackedFloat32Array
var _objective: PackedFloat32Array
var _danger:    PackedFloat32Array

## Last tick each cell was positively observed (for age calculations).
var _seen_tick:    PackedInt32Array
## Last tick each cell was marked clear (negative evidence).
var _cleared_tick: PackedInt32Array

# ---------------------------------------------------------------------------
# Entity records (sparse, by string key)
# ---------------------------------------------------------------------------

## entity_key → {x, y, confidence, tick, faction, status, role}
var entity_records: Dictionary = {}

# ---------------------------------------------------------------------------
# Bookkeeping
# ---------------------------------------------------------------------------

var _initialized: bool = false
var _size:        int  = 0


# =============================================================================
# Initialisation
# =============================================================================

func initialize(w: int, h: int, owner_id: int, owner_faction: String) -> void:
	width         = w
	height        = h
	actor_id      = owner_id
	actor_faction = owner_faction
	_size         = w * h

	_enemy     = PackedFloat32Array()
	_friendly  = PackedFloat32Array()
	_cover     = PackedFloat32Array()
	_building  = PackedFloat32Array()
	_objective = PackedFloat32Array()
	_danger    = PackedFloat32Array()
	_seen_tick    = PackedInt32Array()
	_cleared_tick = PackedInt32Array()

	_enemy.resize(_size)
	_friendly.resize(_size)
	_cover.resize(_size)
	_building.resize(_size)
	_objective.resize(_size)
	_danger.resize(_size)
	_seen_tick.resize(_size)
	_cleared_tick.resize(_size)

	_enemy.fill(0.0)
	_friendly.fill(0.0)
	_cover.fill(0.0)
	_building.fill(0.0)
	_objective.fill(0.0)
	_danger.fill(0.0)
	_seen_tick.fill(-1)
	_cleared_tick.fill(-1)

	entity_records.clear()
	_initialized = true


func is_initialized() -> bool:
	return _initialized


func reset() -> void:
	if not _initialized:
		return
	_enemy.fill(0.0)
	_friendly.fill(0.0)
	_objective.fill(0.0)
	_danger.fill(0.0)
	_seen_tick.fill(-1)
	_cleared_tick.fill(-1)
	entity_records.clear()
	# cover and building are environment data — preserved across resets


# =============================================================================
# Bounds helpers
# =============================================================================

func _idx(x: int, y: int) -> int:
	return y * width + x


func in_bounds(x: int, y: int) -> bool:
	return x >= 0 and x < width and y >= 0 and y < height


# =============================================================================
# Read accessors
# =============================================================================

func enemy_at(x: int, y: int) -> float:
	if not in_bounds(x, y): return 0.0
	return _enemy[_idx(x, y)]


func friendly_at(x: int, y: int) -> float:
	if not in_bounds(x, y): return 0.0
	return _friendly[_idx(x, y)]


func cover_at(x: int, y: int) -> float:
	if not in_bounds(x, y): return 0.0
	return _cover[_idx(x, y)]


func building_at(x: int, y: int) -> float:
	if not in_bounds(x, y): return 0.0
	return _building[_idx(x, y)]


func objective_at(x: int, y: int) -> float:
	if not in_bounds(x, y): return 0.0
	return _objective[_idx(x, y)]


func danger_at(x: int, y: int) -> float:
	if not in_bounds(x, y): return 0.0
	return _danger[_idx(x, y)]


## Return the raw layer value given a Layer enum value.
func layer_at(layer: int, x: int, y: int) -> float:
	match layer:
		Layer.ENEMY:     return enemy_at(x, y)
		Layer.FRIENDLY:  return friendly_at(x, y)
		Layer.COVER:     return cover_at(x, y)
		Layer.BUILDING:  return building_at(x, y)
		Layer.OBJECTIVE: return objective_at(x, y)
		Layer.DANGER:    return danger_at(x, y)
	return 0.0


## Last tick this cell was positively seen (−1 = never).
func seen_tick_at(x: int, y: int) -> int:
	if not in_bounds(x, y): return -1
	return _seen_tick[_idx(x, y)]


## Age in ticks since last positive observation (999 = never seen).
func age_at(x: int, y: int, current_tick: int) -> int:
	var t := seen_tick_at(x, y)
	if t < 0: return 999
	return current_tick - t


# =============================================================================
# Write: positive observations
# =============================================================================

## Record a positive enemy observation at (x,y).
## confidence: [0,1]  source: e.g. "los", "audio", "report"
func mark_enemy(x: int, y: int, tick: int, confidence: float,
		entity_key: String = "", role: String = "", status: String = "alive",
		alert_state: String = "") -> void:
	if not in_bounds(x, y): return
	var idx := _idx(x, y)
	_enemy[idx] = clampf(maxf(_enemy[idx], confidence), -1.0, 1.0)
	_seen_tick[idx] = tick
	if entity_key != "":
		entity_records[entity_key] = {
			"x": x, "y": y, "confidence": confidence,
			"tick": tick, "faction": "enemy",
			"role": role, "status": status, "alert": alert_state,
		}


## Record a positive friendly observation.
func mark_friendly(x: int, y: int, tick: int, confidence: float,
		entity_key: String = "", role: String = "") -> void:
	if not in_bounds(x, y): return
	var idx := _idx(x, y)
	_friendly[idx] = clampf(maxf(_friendly[idx], confidence), -1.0, 1.0)
	_seen_tick[idx] = tick
	if entity_key != "":
		entity_records[entity_key] = {
			"x": x, "y": y, "confidence": confidence,
			"tick": tick, "faction": "friendly", "role": role,
		}


## Record cover quality at a cell (environment data, persists across resets).
func set_cover(x: int, y: int, quality: float) -> void:
	if not in_bounds(x, y): return
	_cover[_idx(x, y)] = clampf(quality, 0.0, 1.0)


## Record building presence (environment data).
func set_building(x: int, y: int, present: float) -> void:
	if not in_bounds(x, y): return
	_building[_idx(x, y)] = clampf(present, 0.0, 1.0)


## Record an objective observation.
func mark_objective(x: int, y: int, tick: int, confidence: float,
		obj_key: String = "") -> void:
	if not in_bounds(x, y): return
	var idx := _idx(x, y)
	_objective[idx] = clampf(maxf(_objective[idx], confidence), -1.0, 1.0)
	_seen_tick[idx] = tick
	if obj_key != "":
		entity_records["obj_" + obj_key] = {
			"x": x, "y": y, "confidence": confidence,
			"tick": tick, "type": "objective",
		}


# =============================================================================
# Write: negative evidence
# =============================================================================

## Mark a tile as clear — pushes enemy/objective presence toward -1.
## Does NOT affect cover, building, or friendly layers.
func mark_clear(x: int, y: int, tick: int, strength: float = 1.0) -> void:
	if not in_bounds(x, y): return
	var idx := _idx(x, y)
	var push := CLEAR_PUSH_STRENGTH * clampf(strength, 0.0, 1.0)
	_enemy[idx]     = clampf(_enemy[idx]     - push, -1.0, 1.0)
	_objective[idx] = clampf(_objective[idx] - push, -1.0, 1.0)
	_cleared_tick[idx] = tick


## Mark a rectangular region clear (e.g. the field-of-view sweep area).
func mark_region_clear(x0: int, y0: int, x1: int, y1: int,
		tick: int, strength: float = 1.0) -> void:
	for cy in range(y0, y1 + 1):
		for cx in range(x0, x1 + 1):
			mark_clear(cx, cy, tick, strength)


# =============================================================================
# Decay
# =============================================================================

## Apply time-based decay to confidence layers.
## Call once per tick (or every N ticks with scale = N).
func decay(tick: int, scale: float = 1.0) -> void:
	if not _initialized: return
	var enemy_d     := ENEMY_DECAY_RATE     * scale
	var friendly_d  := FRIENDLY_DECAY_RATE  * scale
	var objective_d := OBJECTIVE_DECAY_RATE * scale
	for i in range(_size):
		if _enemy[i] > 0.0:
			_enemy[i] = maxf(0.0, _enemy[i] - enemy_d)
		if _friendly[i] > 0.0:
			_friendly[i] = maxf(0.0, _friendly[i] - friendly_d)
		if _objective[i] > 0.0:
			_objective[i] = maxf(0.0, _objective[i] - objective_d)


# =============================================================================
# Danger recomputation
# =============================================================================

## Rebuild the danger cache from the enemy layer.
## radius: neighbourhood radius to spread danger around each known enemy cell.
func recompute_danger(radius: int = 2) -> void:
	if not _initialized: return
	_danger.fill(0.0)
	for y in range(height):
		for x in range(width):
			var ep: float = _enemy[_idx(x, y)]
			if ep <= 0.001: continue
			# Spread danger to neighbours
			for dy in range(-radius, radius + 1):
				for dx in range(-radius, radius + 1):
					var nx := x + dx
					var ny := y + dy
					if not in_bounds(nx, ny): continue
					var dist := maxf(DANGER_MIN_DIST,
						sqrt(float(dx * dx + dy * dy)))
					var contrib := ep * DANGER_SCALE / dist
					var nidx := _idx(nx, ny)
					_danger[nidx] = maxf(_danger[nidx], contrib)


# =============================================================================
# Entity record access
# =============================================================================

func get_entity(key: String) -> Dictionary:
	return entity_records.get(key, {}) as Dictionary


func has_entity(key: String) -> bool:
	return entity_records.has(key)


## Return all entity records whose confidence exceeds min_conf.
func get_entities_above(min_conf: float) -> Array:
	var out: Array = []
	for rec in entity_records.values():
		var r := rec as Dictionary
		if float(r.get("confidence", 0.0)) >= min_conf:
			out.append(r)
	return out


## Return known-guard-compatible dicts for all enemy entities above min_conf.
## Matches the format ResistanceOperativeAgent.known_guards uses:
##   {id, x, y, alert, conf, source, last_tick}
func get_known_guards(min_conf: float = 0.15) -> Array:
	var out: Array = []
	var idx := 0
	for key in entity_records:
		var rec := entity_records[key] as Dictionary
		if rec.get("faction", "") != "enemy": continue
		if float(rec.get("confidence", 0.0)) < min_conf: continue
		out.append({
			"id":        idx,
			"x":         int(rec.get("x", 0)),
			"y":         int(rec.get("y", 0)),
			"alert":     str(rec.get("alert", "patrol")),
			"conf":      float(rec.get("confidence", 0.0)),
			"source":    "belief_map",
			"last_tick": int(rec.get("tick", -1)),
		})
		idx += 1
	return out


## Count enemy cells above confidence threshold.
func known_enemy_count(min_conf: float = 0.20) -> int:
	var n := 0
	for rec in entity_records.values():
		var r := rec as Dictionary
		if r.get("faction", "") == "enemy" and float(r.get("confidence", 0.0)) >= min_conf:
			n += 1
	return n


# =============================================================================
# Snapshot / export
# =============================================================================

## Return a flat Array of all six layer values for every cell.
## Layout: [ [enemy, friendly, cover, building, objective, danger] × (w*h) ]
## Row-major: cell 0 = (0,0), cell 1 = (1,0), ...
func to_tensor() -> Array:
	var out: Array = []
	out.resize(_size)
	for i in range(_size):
		out[i] = [
			_enemy[i], _friendly[i], _cover[i],
			_building[i], _objective[i], _danger[i],
		]
	return out


## Return a compact dict snapshot for delta-logging.
## Only cells where any presence layer is non-zero are included.
func to_sparse_snapshot() -> Dictionary:
	var cells: Dictionary = {}
	for y in range(height):
		for x in range(width):
			var idx := _idx(x, y)
			var e  := _enemy[idx]
			var fr := _friendly[idx]
			var ob := _objective[idx]
			var d  := _danger[idx]
			if absf(e) > 0.001 or absf(fr) > 0.001 or absf(ob) > 0.001 or d > 0.001:
				cells["%d,%d" % [x, y]] = {
					"e": snappedf(e, 0.001),
					"f": snappedf(fr, 0.001),
					"o": snappedf(ob, 0.001),
					"d": snappedf(d, 0.001),
				}
	return cells


## Human-readable summary for debug output.
func to_debug_summary(tick: int) -> String:
	var enemy_cells    := 0
	var friendly_cells := 0
	var danger_cells   := 0
	for i in range(_size):
		if _enemy[i] > 0.10: enemy_cells += 1
		if _friendly[i] > 0.10: friendly_cells += 1
		if _danger[i] > 1.0: danger_cells += 1
	return ("[BeliefMap actor=%d faction=%s tick=%d size=%dx%d "
		+ "enemy_cells=%d friendly_cells=%d danger_cells=%d entities=%d]") % [
		actor_id, actor_faction, tick, width, height,
		enemy_cells, friendly_cells, danger_cells, entity_records.size()]
