class_name ActorBeliefMap
extends RefCounted

## Per-actor world belief map.
##
## Stores every actor's private, imperfect model of the world.
## Ground truth is NEVER read directly — all updates come through
## perception calls or BeliefReport ingestion.
##
## Coordinate system: flat 1-D arrays indexed by (y * width + x).
##
## Confidence semantics (match BeliefReport):
##   +1.0 = certain the thing is here
##    0.0 = unknown / no information
##   -1.0 = certain the thing is NOT here
##
## Dense arrays hold per-tile floats in [-1, +1] for four presence channels
## plus derived danger, and int ticks for recency bookkeeping.
##
## Sparse dicts hold richer per-entity / per-object records and are only
## populated when a specific entity or objective has been observed.

# ---- Owner identity ---------------------------------------------------------
var actor_id:      int    = -1
var actor_faction: String = ""   # "resistance" | "occupier" | "civilian" | ""

# ---- Grid dimensions --------------------------------------------------------
var width:  int = 0
var height: int = 0

# ---- Dense per-tile arrays --------------------------------------------------
## enemy_presence[i]   : float in [-1, +1] — enemy at tile i
## friendly_presence[i]: float in [-1, +1] — friendly at tile i
## building_presence[i]: float in [ 0, +1] — building at tile i (never goes negative)
## objective_presence[i]: float in [0, +1] — objective at tile i (never goes negative)
## danger_cache[i]     : float in [ 0, +1] — derived threat level (recomputed)
## cleared_tick[i]     : int tick when tile was last confirmed clear (-1 = never)
## seen_tick[i]        : int tick when tile was last seen by this actor (-1 = never)
var enemy_presence:    PackedFloat32Array = PackedFloat32Array()
var friendly_presence: PackedFloat32Array = PackedFloat32Array()
var building_presence: PackedFloat32Array = PackedFloat32Array()
var objective_presence: PackedFloat32Array = PackedFloat32Array()
var danger_cache:      PackedFloat32Array = PackedFloat32Array()
var cleared_tick:      PackedInt32Array   = PackedInt32Array()
var seen_tick:         PackedInt32Array   = PackedInt32Array()

# ---- Sparse per-entity records ----------------------------------------------
## entity_records[entity_id: String] -> Dictionary
##   Keys: entity_id, guard_id (int, -1 if not a guard), x, y, floor,
##         confidence, tick_observed, source_type, status, target_kind, type_hint
var entity_records:    Dictionary = {}

## building_records["bld_X_Y"] -> Dictionary
##   Keys: entity_id, x, y, floor, confidence, tick_observed, type_hint, status
var building_records:  Dictionary = {}

## objective_records[objective_id: String] -> Dictionary
##   Keys: entity_id, x, y, floor, confidence, tick_observed, status, type_hint
var objective_records: Dictionary = {}

## reports_received[report_id: String] -> BeliefReport (dedup guard)
var reports_received:  Dictionary = {}

# ---- Internal bookkeeping ---------------------------------------------------
var _initialized: bool = false

# Decay rates per channel per tick (fraction subtracted toward 0).
# Buildings and objectives decay 20× slower — physical structures persist.
const ENEMY_DECAY_RATE:     float = 0.005   # ~200 ticks to fully forget a sighting
const FRIENDLY_DECAY_RATE:  float = 0.003
const BUILDING_DECAY_RATE:  float = 0.0002  # structures persist a long time
const OBJECTIVE_DECAY_RATE: float = 0.0002

# How far a mark_tile_clear call pushes enemy_presence toward -1.
const CLEAR_PUSH_STRENGTH:  float = 0.25


# =============================================================================
# Lifecycle
# =============================================================================

## Must be called before any other method.
## owner_id / owner_faction identify the actor who owns this map.
func initialize(w: int, h: int, owner_id: int = -1,
		owner_faction: String = "") -> void:
	width          = w
	height         = h
	actor_id       = owner_id
	actor_faction  = owner_faction

	var n := w * h
	enemy_presence    = PackedFloat32Array()
	enemy_presence.resize(n)
	enemy_presence.fill(0.0)

	friendly_presence = PackedFloat32Array()
	friendly_presence.resize(n)
	friendly_presence.fill(0.0)

	building_presence = PackedFloat32Array()
	building_presence.resize(n)
	building_presence.fill(0.0)

	objective_presence = PackedFloat32Array()
	objective_presence.resize(n)
	objective_presence.fill(0.0)

	danger_cache = PackedFloat32Array()
	danger_cache.resize(n)
	danger_cache.fill(0.0)

	cleared_tick = PackedInt32Array()
	cleared_tick.resize(n)
	cleared_tick.fill(-1)

	seen_tick = PackedInt32Array()
	seen_tick.resize(n)
	seen_tick.fill(-1)

	entity_records    = {}
	building_records  = {}
	objective_records = {}
	reports_received  = {}

	_initialized = true


func is_initialized() -> bool:
	return _initialized


# =============================================================================
# Coordinate helpers
# =============================================================================

func in_bounds(x: int, y: int) -> bool:
	return x >= 0 and y >= 0 and x < width and y < height

func index_of(x: int, y: int) -> int:
	return y * width + x

## Returns -1 when out of bounds.
func safe_index(x: int, y: int) -> int:
	if not in_bounds(x, y):
		return -1
	return y * width + x

func is_grid_valid() -> bool:
	return _initialized and width > 0 and height > 0 and enemy_presence.size() == width * height


# =============================================================================
# Tile visibility / clearance
# =============================================================================

## Record that this actor directly saw tile (x, y) at tick.
## Does NOT change enemy_presence — call mark_tile_clear or mark_enemy_observed
## separately based on what was or wasn't seen.
func mark_tile_seen(x: int, y: int, tick: int) -> void:
	var i := safe_index(x, y)
	if i < 0:
		return
	seen_tick[i] = tick


## Record that tile (x, y) was directly observed and found empty of enemies.
## Pushes enemy_presence toward -1 without affecting buildings/objectives/friendlies.
## strength overrides the default CLEAR_PUSH_STRENGTH for partial-confidence clears.
func mark_tile_clear(x: int, y: int, tick: int,
		strength: float = CLEAR_PUSH_STRENGTH) -> void:
	var i := safe_index(x, y)
	if i < 0:
		return
	seen_tick[i]  = tick
	cleared_tick[i] = tick
	# Push enemy_presence toward -1, clamped; never affect other channels.
	var cur: float = enemy_presence[i]
	enemy_presence[i] = clampf(cur - strength, -1.0, cur)


# =============================================================================
# Observation: enemies
# =============================================================================

## Record a direct or reported enemy observation at (ex, ey).
## entity_id: canonical string key ("guard_5", "soldier_12", etc.)
## guard_int_id: integer guard id for known_guards back-compat (-1 if n/a)
## conf: observation confidence [0..1]
## source: "sight" | "sound" | "report" | "inference"
## status: "alive" | "dead" | "suspected" | "wounded" | "unknown"
## type_hint: "patrol" | "hunting" | "sniper" | etc.  (alert state for guards)
## unc_radius: spatial uncertainty — used when blending nearby tiles
func mark_enemy_observed(entity_id: String, ex: int, ey: int,
		tick: int, conf: float,
		source: String = "sight",
		status: String = "alive",
		type_hint: String = "",
		floor_n: int = 0,
		guard_int_id: int = -1,
		unc_radius: float = 1.5) -> void:
	if not _initialized:
		return
	# Update dense tile
	var i := safe_index(ex, ey)
	if i >= 0:
		seen_tick[i] = tick
		# Blend toward conf; never let the existing value push back above conf
		if status == "dead":
			enemy_presence[i] = clampf(enemy_presence[i] - conf * 0.5, -1.0, 1.0)
		else:
			enemy_presence[i] = clampf(maxf(enemy_presence[i], conf), -1.0, 1.0)

	# Update sparse entity record
	var rec: Dictionary = entity_records.get(entity_id, {})
	rec["entity_id"]     = entity_id
	rec["guard_id"]      = guard_int_id
	rec["x"]             = ex
	rec["y"]             = ey
	rec["floor"]         = floor_n
	rec["confidence"]    = clampf(conf, 0.0, 1.0)
	rec["tick_observed"] = tick
	rec["source_type"]   = source
	rec["status"]        = status
	rec["target_kind"]   = "enemy"
	rec["type_hint"]     = type_hint   # alert state for guards (patrol/hunting/sweeping)
	entity_records[entity_id] = rec


# =============================================================================
# Observation: friendlies
# =============================================================================

func mark_friendly_observed(entity_id: String, fx: int, fy: int,
		tick: int, conf: float = 1.0,
		status: String = "alive",
		type_hint: String = "operative",
		floor_n: int = 0) -> void:
	if not _initialized:
		return
	var i := safe_index(fx, fy)
	if i >= 0:
		seen_tick[i] = tick
		if status == "dead":
			friendly_presence[i] = clampf(friendly_presence[i] - conf * 0.5, -1.0, 1.0)
		else:
			friendly_presence[i] = clampf(maxf(friendly_presence[i], conf), -1.0, 1.0)
	var rec: Dictionary = entity_records.get(entity_id, {})
	rec["entity_id"]     = entity_id
	rec["guard_id"]      = -1
	rec["x"]             = fx
	rec["y"]             = fy
	rec["floor"]         = floor_n
	rec["confidence"]    = clampf(conf, 0.0, 1.0)
	rec["tick_observed"] = tick
	rec["source_type"]   = "sight"
	rec["status"]        = status
	rec["target_kind"]   = "friendly"
	rec["type_hint"]     = type_hint
	entity_records[entity_id] = rec


# =============================================================================
# Observation: buildings
# =============================================================================

func mark_building_observed(bx: int, by: int, tick: int,
		conf: float = 1.0,
		type_hint: String = "unknown",
		floor_n: int = 0) -> void:
	if not _initialized:
		return
	var i := safe_index(bx, by)
	if i >= 0:
		seen_tick[i] = tick
		building_presence[i] = clampf(maxf(building_presence[i], conf), 0.0, 1.0)
	var bid := "bld_%d_%d" % [bx, by]
	building_records[bid] = {
		"entity_id":     bid,
		"x":             bx,
		"y":             by,
		"floor":         floor_n,
		"confidence":    clampf(conf, 0.0, 1.0),
		"tick_observed": tick,
		"type_hint":     type_hint,
		"status":        "known",
	}


# =============================================================================
# Observation: objectives
# =============================================================================

func mark_objective_observed(objective_id: String, ox: int, oy: int,
		tick: int, conf: float = 1.0,
		status: String = "known",
		type_hint: String = "",
		floor_n: int = 0) -> void:
	if not _initialized:
		return
	var i := safe_index(ox, oy)
	if i >= 0:
		seen_tick[i] = tick
		if status == "completed":
			objective_presence[i] = clampf(maxf(objective_presence[i], conf), 0.0, 1.0)
		else:
			objective_presence[i] = clampf(maxf(objective_presence[i], conf), 0.0, 1.0)
	objective_records[objective_id] = {
		"entity_id":     objective_id,
		"x":             ox,
		"y":             oy,
		"floor":         floor_n,
		"confidence":    clampf(conf, 0.0, 1.0),
		"tick_observed": tick,
		"status":        status,
		"type_hint":     type_hint,
	}


# =============================================================================
# Report ingestion
# =============================================================================

## Ingest a BeliefReport into this map.
## De-duplicates by report_id; ignores nil.
## current_tick used for confidence decay on old reports.
func ingest_report(report: BeliefReport, current_tick: int) -> void:
	if report == null or not _initialized:
		return
	if reports_received.has(report.report_id):
		return   # already processed
	reports_received[report.report_id] = report

	# Use decayed confidence so stale reports don't overwrite fresh observations
	var conf := report.decayed_confidence(current_tick)

	match report.target_kind:
		"enemy":
			if report.target_id != "":
				# Parse guard_id from "guard_N" if present
				var gid := -1
				if report.target_id.begins_with("guard_"):
					gid = int(report.target_id.substr(6))
				mark_enemy_observed(
					report.target_id,
					report.x, report.y,
					report.tick_observed,
					conf,
					report.source_type,
					report.status,
					report.type_hint,
					report.floor,
					gid,
					report.uncertainty_radius,
				)

		"friendly":
			if report.target_id != "":
				mark_friendly_observed(
					report.target_id,
					report.x, report.y,
					report.tick_observed,
					conf,
					report.status,
					report.type_hint,
					report.floor,
				)

		"building":
			mark_building_observed(
				report.x, report.y,
				report.tick_observed,
				conf,
				report.type_hint,
				report.floor,
			)

		"objective":
			if report.target_id != "":
				mark_objective_observed(
					report.target_id,
					report.x, report.y,
					report.tick_observed,
					conf,
					report.status,
					report.type_hint,
					report.floor,
				)

		"cleared_area":
			mark_tile_clear(report.x, report.y, report.tick_observed, conf * CLEAR_PUSH_STRENGTH)
			mark_tile_seen(report.x, report.y, report.tick_observed)


# =============================================================================
# Decay  (call periodically, not every tick — every 5 ticks is fine)
# =============================================================================

## Decay all presence channels toward 0.
## Buildings and objectives decay much more slowly than mobile entities.
## current_tick is stored but not currently used for per-tick step computation
## — caller is responsible for calling at the right cadence.
func decay(current_tick: int) -> void:
	if not _initialized:
		return
	var n := width * height
	for i in range(n):
		# Enemy presence: decay toward 0
		var ep: float = enemy_presence[i]
		if ep > 0.0:
			ep = maxf(0.0, ep - ENEMY_DECAY_RATE)
		elif ep < 0.0:
			ep = minf(0.0, ep + ENEMY_DECAY_RATE)   # negative evidence also fades
		enemy_presence[i] = ep

		# Friendly presence
		var fp: float = friendly_presence[i]
		if fp > 0.0:
			fp = maxf(0.0, fp - FRIENDLY_DECAY_RATE)
		elif fp < 0.0:
			fp = minf(0.0, fp + FRIENDLY_DECAY_RATE)
		friendly_presence[i] = fp

		# Buildings — only decay positive; structures don't un-exist
		var bp: float = building_presence[i]
		if bp > 0.0:
			building_presence[i] = maxf(0.0, bp - BUILDING_DECAY_RATE)

		# Objectives — same as buildings
		var op: float = objective_presence[i]
		if op > 0.0:
			objective_presence[i] = maxf(0.0, op - OBJECTIVE_DECAY_RATE)

	# Also decay entity record confidences
	for key in entity_records.keys():
		var rec := entity_records[key] as Dictionary
		var age_ticks: int = current_tick - int(rec.get("tick_observed", current_tick))
		if age_ticks <= 0:
			continue
		var decayed: float = float(rec.get("confidence", 0.0)) * pow(0.5, float(age_ticks) / 120.0)
		rec["confidence"] = clampf(decayed, 0.0, 1.0)
		entity_records[key] = rec


# =============================================================================
# Danger cache  (call after decay / after major ingestion)
# =============================================================================

## Recompute danger_cache from the current enemy_presence values.
## danger = max of nearby enemy_presence values, weighted by proximity.
## Radius 2 neighbourhood; only positive (enemy-present) values contribute.
func recompute_danger(radius: int = 2) -> void:
	if not _initialized:
		return
	# Clear first
	danger_cache.fill(0.0)
	for cy in range(height):
		for cx in range(width):
			var ep: float = enemy_presence[index_of(cx, cy)]
			if ep <= 0.0:
				continue
			# Spread contribution outward
			for dy in range(-radius, radius + 1):
				for dx in range(-radius, radius + 1):
					var nx := cx + dx
					var ny := cy + dy
					var ni := safe_index(nx, ny)
					if ni < 0:
						continue
					var dist := float(abs(dx) + abs(dy))
					var weight := ep / (1.0 + dist)
					if weight > danger_cache[ni]:
						danger_cache[ni] = weight
	# Clamp to [0, 1]
	for i in range(width * height):
		danger_cache[i] = clampf(danger_cache[i], 0.0, 1.0)


## Returns cached danger at (x, y).  0.0 if out of bounds or uninitialized.
func cached_danger_at(x: int, y: int) -> float:
	var i := safe_index(x, y)
	if i < 0:
		return 0.0
	return danger_cache[i]


# =============================================================================
# Queries
# =============================================================================

## Returns enemy_presence at tile, or 0.0 if out of bounds.
func enemy_at(x: int, y: int) -> float:
	var i := safe_index(x, y)
	if i < 0:
		return 0.0
	return enemy_presence[i]


## Returns friendly_presence at tile, or 0.0 if out of bounds.
func friendly_at(x: int, y: int) -> float:
	var i := safe_index(x, y)
	if i < 0:
		return 0.0
	return friendly_presence[i]


## Returns building_presence at tile, or 0.0 if out of bounds.
func building_at(x: int, y: int) -> float:
	var i := safe_index(x, y)
	if i < 0:
		return 0.0
	return building_presence[i]


## Returns objective_presence at tile, or 0.0 if out of bounds.
func objective_at(x: int, y: int) -> float:
	var i := safe_index(x, y)
	if i < 0:
		return 0.0
	return objective_presence[i]


## Ticks since tile (x, y) was last seen by this actor.  -1 if never seen.
func ticks_since_seen(x: int, y: int, current_tick: int) -> int:
	var i := safe_index(x, y)
	if i < 0:
		return -1
	var t: int = seen_tick[i]
	if t < 0:
		return -1
	return current_tick - t


## Returns all entity records where target_kind == "enemy".
func get_enemy_records() -> Array:
	var out: Array = []
	for key in entity_records.keys():
		var rec := entity_records[key] as Dictionary
		if rec.get("target_kind", "") == "enemy":
			out.append(rec)
	return out


## Returns all entity records where target_kind == "friendly".
func get_friendly_records() -> Array:
	var out: Array = []
	for key in entity_records.keys():
		var rec := entity_records[key] as Dictionary
		if rec.get("target_kind", "") == "friendly":
			out.append(rec)
	return out


## Count of tracked entities above confidence threshold.
func tracked_count(min_conf: float = 0.1) -> int:
	var n := 0
	for key in entity_records.keys():
		if float((entity_records[key] as Dictionary).get("confidence", 0.0)) >= min_conf:
			n += 1
	return n


## Mean spatial spread of enemy records (average Manhattan distance between
## each enemy and all others).  Returns 0.0 when fewer than 2 enemies known.
func mean_spread() -> float:
	var enemies := get_enemy_records()
	if enemies.size() < 2:
		return 0.0
	var total := 0.0
	var count := 0
	for i in range(enemies.size()):
		for j in range(i + 1, enemies.size()):
			var a := enemies[i] as Dictionary
			var b := enemies[j] as Dictionary
			total += float(abs(int(a.get("x", 0)) - int(b.get("x", 0)))
				+ abs(int(a.get("y", 0)) - int(b.get("y", 0))))
			count += 1
	return total / float(count) if count > 0 else 0.0


## Returns the entity record for entity_id, or {} if unknown.
func get_entity(entity_id: String) -> Dictionary:
	return entity_records.get(entity_id, {})


## Returns true if this actor has any record of entity_id above min_conf.
func knows_entity(entity_id: String, min_conf: float = 0.1) -> bool:
	var rec := entity_records.get(entity_id, {}) as Dictionary
	return float(rec.get("confidence", 0.0)) >= min_conf


# =============================================================================
# Backward-compat: known_guards format
# =============================================================================

## Returns an Array of Dicts matching the existing known_guards format:
##   {id, x, y, alert, conf, source, last_tick}
## Only includes enemy entities with guard_id >= 0 and confidence > min_conf.
func get_known_guards_from_belief(min_conf: float = 0.05) -> Array:
	var out: Array = []
	for key in entity_records.keys():
		var rec := entity_records[key] as Dictionary
		if rec.get("target_kind", "") != "enemy":
			continue
		var gid: int = int(rec.get("guard_id", -1))
		if gid < 0:
			continue
		var conf: float = float(rec.get("confidence", 0.0))
		if conf < min_conf:
			continue
		out.append({
			"id":        gid,
			"x":         int(rec.get("x", 0)),
			"y":         int(rec.get("y", 0)),
			"alert":     rec.get("type_hint", "patrol"),   # type_hint stores alert state
			"conf":      conf,
			"source":    rec.get("source_type", "sight"),
			"last_tick": int(rec.get("tick_observed", 0)),
		})
	return out


# =============================================================================
# Debug
# =============================================================================

## Returns a concise one-line summary for logging.
func to_debug_summary(current_tick: int) -> String:
	if not _initialized:
		return "ActorBeliefMap[uninitialized]"
	var enemy_recs   := get_enemy_records()
	var friendly_recs := get_friendly_records()
	var high_danger := 0
	for i in range(width * height):
		if danger_cache[i] > 0.5:
			high_danger += 1
	return (
		"BeliefMap[actor=%d faction=%s] enemies=%d friendlies=%d buildings=%d objectives=%d high_danger_tiles=%d tick=%d"
		% [actor_id, actor_faction,
		   enemy_recs.size(), friendly_recs.size(),
		   building_records.size(), objective_records.size(),
		   high_danger, current_tick]
	)
