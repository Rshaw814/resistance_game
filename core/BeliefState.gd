class_name BeliefState
extends RefCounted

# Multi-evidence probabilistic model of player location.
#
# Guards accumulate discrete PerceptionEvents from four source types:
#   sight   — direct visual contact   (high conf, tight radius, moderate decay)
#   sound   — noise heard at a tile   (medium conf, wide radius, fast decay)
#   report  — intel from another guard (medium conf, medium radius, moderate decay)
#   corpse  — body found nearby        (low-medium conf, wide radius, slow decay)
#
# All active events are fused each update into the cached summary fields:
#   pos, confidence, radius, suspicion
# which all external code reads identically to the old single-blob BeliefState.

# ---- Inner evidence record --------------------------------------------------
class PerceptionEvent:
	var source:      String   # "sight" | "sound" | "report" | "corpse"
	var pos:         Vector2
	var confidence:  float
	var radius:      float    # uncertainty spread in tiles
	var decay_rate:  float    # confidence lost per tick
	var spread_rate: float    # radius growth per tick

	func _init(src: String, px: float, py: float, c: float, r: float,
			   dr: float, sr: float) -> void:
		source      = src
		pos         = Vector2(px, py)
		confidence  = c
		radius      = r
		decay_rate  = dr
		spread_rate = sr

# ---- Negative evidence record -----------------------------------------------
# A ClearedZone encodes definitive absence: the guard looked at this position
# and the target was not there.  Cleared zones:
#   • constrain positive-belief radius expansion (belief can't diffuse past them)
#   • bias sample_search_target() away from areas already confirmed empty
#   • decay slowly so a thorough sweep gradually rules out the whole area
class ClearedZone:
	var pos:        Vector2
	var confidence: float   # certainty that the target is NOT here (0–1)
	var radius:     float   # spatial extent of the cleared region (tiles)
	var decay_rate: float = 0.018  # fades over ~50 ticks (target could return)

	func _init(px: float, py: float, c: float, r: float) -> void:
		pos        = Vector2(px, py)
		confidence = c
		radius     = r

# ---- Source tuning ----------------------------------------------------------
# How much each source type contributes to derived suspicion (0–1 weight).
const SOURCE_WEIGHT: Dictionary = {
	"sight":  1.00,
	"report": 0.80,
	"sound":  0.65,
	"corpse": 0.50,
}
# Confidence lost per tick when there is no fresh evidence of this type.
# Confidence lost per tick when there is no fresh evidence of this type.
# Slowed sight decay (0.052 → 0.038): guards search ~25 ticks from full confidence
# before belief fades, up from ~18. Stops guards giving up unrealistically fast.
# Slowed sound decay (0.082 → 0.062): audio intel stays actionable long enough to pursue.
const SOURCE_DECAY: Dictionary = {
	"sight":  0.038,
	"sound":  0.062,
	"report": 0.060,
	"corpse": 0.035,
}
# Uncertainty radius growth per tick (player could have moved).
const SOURCE_SPREAD: Dictionary = {
	"sight":  0.40,
	"sound":  0.90,
	"report": 0.65,
	"corpse": 0.40,
}

const MAX_EVENTS:         int   = 10
const PRUNE_THRESHOLD:    float = 0.04
const MAX_RADIUS:         float = 14.0
const ACTIVE_THRESHOLD:   float = 0.08

const MAX_CLEARED_ZONES:  int   = 24
const CLEARED_MERGE_DIST: float = 1.8   # merge new clear zones within this range

# ---- Fused summary — external code reads these directly ---------------------
var pos:        Vector2 = Vector2.ZERO
var confidence: float   = 0.0
var radius:     float   = 0.0
# Derived threat level accumulated from all active sources.
# Unlike confidence (quality of the best single piece of evidence),
# suspicion grows when multiple independent sources corroborate each other.
var suspicion:  float   = 0.0
# Direction the player appeared to be moving when last seen — used to bias
# the sweep search area ahead of the last known position.
var last_move_dir: Vector2 = Vector2.ZERO

var events:        Array = []   # Array[PerceptionEvent]
var cleared_zones: Array = []   # Array[ClearedZone]

# ---- Floor probability distribution -----------------------------------------
# floor_probs[floor_index] = probability mass (0–1) that the player is on that floor.
# Updated on direct sighting; spreads to adjacent floors via registered staircases
# during tick_decay() so guards naturally start searching up/downstairs when their
# current-floor search comes up empty.
#
# Keys are floor indices (int); values are floats.  Sparse — only floors that have
# ever had non-trivial probability are stored.
var floor_probs: Dictionary = {0: 1.0}

## Floor index of the most-probable floor (argmax of floor_probs).
## PatrolVisual reads this to set the guard's 3D navigation target height.
var belief_floor: int = 0

## How strongly the floor belief is pinned to the last confirmed sighting.
## Decays with confidence; controls how quickly floor probs spread through stairs.
var floor_certainty: float = 0.0

# ---- Queries ----------------------------------------------------------------
func is_active() -> bool:
	return confidence > ACTIVE_THRESHOLD

# Net belief after subtracting cleared-zone confidence at the belief centre.
# Use this for action scoring so a guard who has cleared the search area
# correctly de-escalates rather than endlessly hunting an empty building.
func effective_confidence() -> float:
	return maxf(0.0, confidence - cleared_confidence_at(pos.x, pos.y) * 0.7)

# Returns true when there is still un-cleared belief worth acting on.
func is_meaningful() -> bool:
	return effective_confidence() > ACTIVE_THRESHOLD

# Total cleared-zone confidence at world position (px, py).
# 1.0 means this spot has been thoroughly confirmed empty.
func cleared_confidence_at(px: float, py: float) -> float:
	var total: float = 0.0
	for zone_obj in cleared_zones:
		var zone := zone_obj as ClearedZone
		var d := Vector2(px, py).distance_to(zone.pos)
		var falloff := maxf(0.0, 1.0 - d / maxf(0.1, zone.radius))
		total += zone.confidence * falloff
	return minf(1.0, total)

# ---- Negative evidence input ------------------------------------------------

# Record that the target was NOT at (px, py) with the given certainty.
# Nearby existing cleared zones are merged rather than stacked.
func add_cleared_zone(px: float, py: float, conf: float, rad: float) -> void:
	var new_pos := Vector2(px, py)
	for zone_obj in cleared_zones:
		var zone := zone_obj as ClearedZone
		if zone.pos.distance_to(new_pos) <= CLEARED_MERGE_DIST:
			zone.confidence = maxf(zone.confidence, conf)
			zone.radius     = maxf(zone.radius, rad)
			return
	if cleared_zones.size() >= MAX_CLEARED_ZONES:
		_drop_weakest_cleared()
	cleared_zones.append(ClearedZone.new(px, py, conf, rad))

# ---- Evidence input ---------------------------------------------------------

# Generalised visual evidence — confidence and radius scale with clarity.
# Use this for long-range/occluded sightings, through-cover glimpses, etc.
func add_visual_contact(px: int, py: int, conf: float, rad: float) -> void:
	_add_or_merge("sight", px, py, clampf(conf, 0.0, 1.0), maxf(0.3, rad))

# Convenience wrapper for close, unambiguous visual contact.
func add_sight(px: int, py: int) -> void:
	add_visual_contact(px, py, 1.0, 0.4)

func add_sound(sx: int, sy: int, noise_level: int) -> void:
	var conf = clampf(float(noise_level) / 12.0, 0.15, 0.90)
	var rad  = maxf(1.5, float(noise_level) * 0.50)
	_add_or_merge("sound", sx, sy, conf, rad)

func add_report(rx: int, ry: int, conf: float, rad: float = 2.5) -> void:
	_add_or_merge("report", rx, ry, clampf(conf, 0.0, 0.92), rad)

func add_corpse(cx: int, cy: int) -> void:
	_add_or_merge("corpse", cx, cy, 0.60, 3.5)

# ---- Tick advance -----------------------------------------------------------
# Call once per tick before adding any fresh evidence.
# Decays all events and cleared zones, prunes exhausted ones, and re-fuses.
func tick_decay() -> void:
	# Decay cleared zones (slowly — absence persists longer than positive evidence).
	var alive_clear: Array = []
	for zone_obj in cleared_zones:
		var zone := zone_obj as ClearedZone
		zone.confidence = maxf(0.0, zone.confidence - zone.decay_rate)
		if zone.confidence > 0.05:
			alive_clear.append(zone)
	cleared_zones = alive_clear

	var alive: Array = []
	for ev_obj in events:
		var ev := ev_obj as PerceptionEvent
		ev.confidence = maxf(0.0, ev.confidence - ev.decay_rate)
		# Constrain radius growth: the belief cannot diffuse past cleared zones.
		# This is the key mechanism that traps belief inside a building when the
		# guard can see both exits — each exit is a cleared zone, and the radius
		# can't expand beyond them.
		var raw_radius := minf(ev.radius + ev.spread_rate, MAX_RADIUS)
		ev.radius = minf(raw_radius, _min_cleared_distance(ev.pos))
		if ev.confidence > PRUNE_THRESHOLD:
			alive.append(ev)
	events = alive
	_fuse()

	# Spread floor probability through nearby staircases while belief is active.
	if is_active():
		spread_floor_via_stairs()

# ---- Backward-compat wrappers (drop-in for old BeliefState API) -------------
func update_sighting(px: int, py: int)       -> void: add_sight(px, py)
func update_sound(sx: int, sy: int, nl: int) -> void: add_sound(sx, sy, nl)
func update_report(rx: int, ry: int)         -> void: add_report(rx, ry, 0.75)
func update_corpse(cx: int, cy: int)         -> void: add_corpse(cx, cy)
func decay()                                 -> void: tick_decay()

# ---- Search target sampling -------------------------------------------------
func sample_search_target(id_bias: float = 0.0) -> Vector2i:
	if not is_active():
		return Vector2i(roundi(pos.x), roundi(pos.y))
	var spread_frac := 1.0 - clampf(confidence / 0.6, 0.0, 1.0)
	var effective_r := maxf(0.5, radius * lerpf(0.2, 1.0, spread_frac))
	# Directional bias: offset the sample centre ahead of the player's last known
	# heading. Bias strength fades with confidence so it only matters while the
	# guard has fresh intel about where the player was going.
	var dir_bias := last_move_dir * clampf(confidence, 0.0, 0.9) * 3.5
	var cx := pos.x + dir_bias.x
	var cy := pos.y + dir_bias.y

	# Try several samples and pick the one least covered by cleared zones.
	# This prevents guards from repeatedly searching areas already confirmed empty.
	var best_pos   := Vector2i(roundi(cx), roundi(cy))
	var best_clear := cleared_confidence_at(cx, cy)
	for i in range(7):
		var angle := (randf() + (id_bias + float(i) * 0.314) * 0.618) * TAU
		var dist  := randf_range(0.0, effective_r)
		var sx    := cx + cos(angle) * dist
		var sy    := cy + sin(angle) * dist
		var c     := cleared_confidence_at(sx, sy)
		if c < 0.25:
			return Vector2i(roundi(sx), roundi(sy))   # good: not cleared
		if c < best_clear:
			best_clear = c
			best_pos   = Vector2i(roundi(sx), roundi(sy))
	return best_pos   # return least-cleared of all attempts

# ---- Internal ---------------------------------------------------------------

# Minimum distance from from_pos to the effective boundary of any cleared zone.
# Returned value is the maximum radius a belief at from_pos can have before it
# would overlap a cleared zone.  Returns MAX_RADIUS when no zones constrain it.
func _min_cleared_distance(from_pos: Vector2) -> float:
	var min_dist: float = MAX_RADIUS
	for zone_obj in cleared_zones:
		var zone := zone_obj as ClearedZone
		if zone.confidence < 0.25:
			continue   # weak zones don't constrain radius
		var d: float = from_pos.distance_to(zone.pos)
		# Effective boundary = distance to zone centre minus zone's own radius,
		# scaled back by confidence (a 50%-confident clear is a softer wall).
		var boundary := maxf(0.5, d - zone.radius)
		var effective := lerpf(MAX_RADIUS, boundary, zone.confidence)
		if effective < min_dist:
			min_dist = effective
	return min_dist

func _drop_weakest_cleared() -> void:
	if cleared_zones.is_empty():
		return
	var min_c: float = (cleared_zones[0] as ClearedZone).confidence
	var min_i: int   = 0
	for i in range(1, cleared_zones.size()):
		var c: float = (cleared_zones[i] as ClearedZone).confidence
		if c < min_c:
			min_c = c
			min_i = i
	cleared_zones.remove_at(min_i)

func _add_or_merge(source: String, px: int, py: int, conf: float, rad: float) -> void:
	var dr: float = SOURCE_DECAY.get(source, 0.06)
	var sr: float = SOURCE_SPREAD.get(source, 0.7)

	# Find existing event of same type; one slot per source type.
	var existing: PerceptionEvent = null
	for ev_obj in events:
		var ev = ev_obj as PerceptionEvent
		if ev.source == source:
			existing = ev
			break

	if existing != null:
		if conf >= existing.confidence:
			# Fresh evidence is at least as strong — adopt the new position.
			# Track movement direction for sight events so search can be biased
			# ahead of where the player was heading.
			if source == "sight":
				var delta = Vector2(float(px), float(py)) - existing.pos
				if delta.length_squared() > 0.25:   # moved at least 0.5 tiles
					last_move_dir = delta.normalized()
			existing.pos        = Vector2(float(px), float(py))
			existing.confidence = conf
			existing.radius     = rad
		else:
			# Weaker corroborating evidence — blend position, keep best confidence.
			existing.pos        = existing.pos.lerp(Vector2(float(px), float(py)), 0.35)
			existing.radius     = maxf(existing.radius, rad)
			existing.confidence = maxf(existing.confidence, conf * 0.88)
	else:
		if events.size() >= MAX_EVENTS:
			_drop_weakest()
		events.append(PerceptionEvent.new(source, float(px), float(py), conf, rad, dr, sr))

	_fuse()

func _drop_weakest() -> void:
	if events.is_empty():
		return
	var min_c: float = (events[0] as PerceptionEvent).confidence
	var min_i: int   = 0
	for i in range(1, events.size()):
		var c: float = (events[i] as PerceptionEvent).confidence
		if c < min_c:
			min_c = c
			min_i = i
	events.remove_at(min_i)

# =============================================================================
# Floor probability management
# =============================================================================

## Record a direct sighting at a known floor.
## Concentrates floor_probs on observed_floor; other floors are diluted.
func set_observed_floor(observed_floor: int, conf: float) -> void:
	# Strengthen the observed floor — take the max so a re-sighting never weakens it.
	var current: float = float(floor_probs.get(observed_floor, 0.0))
	floor_probs[observed_floor] = maxf(current, conf)

	# Dilute all other floors proportional to confidence.
	for f in floor_probs.keys():
		if f != observed_floor:
			floor_probs[f] = float(floor_probs[f]) * (1.0 - conf * 0.75)

	floor_certainty = maxf(floor_certainty, conf)
	_normalise_floor_probs()

## Spread floor probability through nearby registered staircases.
## Called each tick_decay so uncertainty diffuses realistically across floors.
## Only spreads meaningfully when floor_certainty is low (belief is stale).
func spread_floor_via_stairs() -> void:
	if GameWorld.floor_stairs.is_empty() or GameWorld.floor_heights.size() < 2:
		return

	# Spread rate: fast when confidence is low (position very uncertain),
	# slow when the guard just saw the player clearly.
	var base_rate: float = 0.05 * (1.0 - clampf(floor_certainty, 0.0, 0.9))
	if base_rate < 0.002:
		return   # nothing to spread

	for stair_obj in GameWorld.floor_stairs:
		var stair_tile: Vector2i = stair_obj["tile"]
		var stair_2d    := Vector2(float(stair_tile.x), float(stair_tile.y))
		var d: float     = pos.distance_to(stair_2d)
		var reach: float = radius + 2.0
		if d > reach:
			continue   # staircase not within belief cloud

		# Proximity bonus: closer staircase → faster spread.
		var prox: float  = 1.0 - clampf(d / reach, 0.0, 1.0)
		var rate: float  = base_rate * prox

		var from_f: int  = GameWorld.floor_index_at_y(float(stair_obj["from_y"]))
		var to_f:   int  = GameWorld.floor_index_at_y(float(stair_obj["to_y"]))

		# Spread mass bidirectionally (uncertainty about which floor they took).
		_transfer_floor_mass(from_f, to_f, rate)
		_transfer_floor_mass(to_f,   from_f, rate)

	_normalise_floor_probs()

func _transfer_floor_mass(from_f: int, to_f: int, rate: float) -> void:
	var from_p: float = float(floor_probs.get(from_f, 0.0))
	if from_p < 0.01:
		return
	var delta: float = from_p * rate
	floor_probs[from_f] = maxf(0.0, from_p - delta)
	floor_probs[to_f]   = float(floor_probs.get(to_f, 0.0)) + delta

func _normalise_floor_probs() -> void:
	# Remove dead entries, then update belief_floor to the argmax.
	var best_f: int   = 0
	var best_p: float = -1.0
	var to_remove: Array = []
	for f in floor_probs.keys():
		var p: float = float(floor_probs[f])
		if p < 0.005:
			to_remove.append(f)
			continue
		if p > best_p:
			best_p = p
			best_f = f
	for f in to_remove:
		floor_probs.erase(f)
	belief_floor = best_f
	# Decay floor certainty toward zero each call (it's refreshed by set_observed_floor).
	floor_certainty = maxf(0.0, floor_certainty - 0.015)

func _fuse() -> void:
	if events.is_empty():
		confidence = 0.0
		suspicion  = 0.0
		return

	var total_w:  float = 0.0
	var fused_x:  float = 0.0
	var fused_y:  float = 0.0
	var sus_acc:  float = 0.0
	var best_conf: float = 0.0
	var best_rad:  float = 0.0

	for ev_obj in events:
		var ev = ev_obj as PerceptionEvent
		var w: float = ev.confidence * SOURCE_WEIGHT.get(ev.source, 0.7)
		total_w  += w
		fused_x  += ev.pos.x * w
		fused_y  += ev.pos.y * w
		sus_acc  += w
		if ev.confidence > best_conf:
			best_conf = ev.confidence
			best_rad  = ev.radius

	if total_w > 0.0:
		pos        = Vector2(fused_x / total_w, fused_y / total_w)
		confidence = best_conf
		radius     = best_rad
		suspicion  = minf(sus_acc, 1.0)
	else:
		confidence = 0.0
		suspicion  = 0.0
