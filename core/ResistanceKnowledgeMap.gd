class_name ResistanceKnowledgeMap
extends RefCounted

## Accumulated field intelligence held by one resistance operative and shared
## with squad-mates on physical contact (proximity whisper).
##
## Tracks:
##   guard_sightings — where guards were last seen, how confident, how alert.
##   objective_known — whether this operative has located the mission objective.
##
## Confidence decays over time so stale intel loses weight in decisions.
## Merging is asymmetric-by-age: we always keep whichever sighting is more recent.

# guard_id → { x, y, tick, conf, alert }
var guard_sightings: Dictionary = {}

var objective_known: bool     = false
var objective_tile:  Vector2i = Vector2i(-1, -1)

# After this many ticks without a fresh update, confidence starts to erode.
const DECAY_AFTER_TICKS: int   = 20
const DECAY_RATE:        float = 0.030   # conf lost per tick beyond DECAY_AFTER_TICKS
const PRUNE_AFTER_TICKS: int   = 120     # remove very stale entries entirely

# =============================================================================
# Recording
# =============================================================================

## Record a guard sighting.  Only overwrites an existing entry when the new
## observation is at least as recent (prevents old relayed intel degrading
## a fresh first-hand sighting).
func observe_guard(guard_id: int, gx: int, gy: int,
                   tick: int, conf: float, alert: String) -> void:
	var existing := guard_sightings.get(guard_id, {}) as Dictionary
	if existing.is_empty() or tick >= int(existing.get("tick", 0)):
		guard_sightings[guard_id] = {
			"x": gx, "y": gy, "tick": tick, "conf": conf, "alert": alert
		}

## Mark the mission objective as known.
func set_objective(tile: Vector2i) -> void:
	objective_known = true
	objective_tile  = tile

# =============================================================================
# Sharing
# =============================================================================

## Merge another operative's knowledge into this map.
## Most-recent sighting wins per guard; objective knowledge is one-way additive.
func merge_from(other: ResistanceKnowledgeMap, _sim_tick: int) -> void:
	for gid in other.guard_sightings:
		var s    := other.guard_sightings[gid] as Dictionary
		var mine := guard_sightings.get(gid, {}) as Dictionary
		if mine.is_empty() or int(s["tick"]) > int(mine.get("tick", 0)):
			guard_sightings[gid] = s.duplicate()
	if other.objective_known and not objective_known:
		objective_known = true
		objective_tile  = other.objective_tile

# =============================================================================
# Decay
# =============================================================================

## Reduce confidence of stale sightings and prune ancient ones.
## Call once per tick (via ResistanceCommandSystem.tick()).
func decay(sim_tick: int) -> void:
	var to_remove: Array = []
	for gid in guard_sightings:
		var s   := guard_sightings[gid] as Dictionary
		var age := sim_tick - int(s.get("tick", sim_tick))
		if age > PRUNE_AFTER_TICKS:
			to_remove.append(gid)
		elif age > DECAY_AFTER_TICKS:
			s["conf"] = maxf(0.0, float(s["conf"]) - DECAY_RATE * float(age - DECAY_AFTER_TICKS))
	for gid in to_remove:
		guard_sightings.erase(gid)

# =============================================================================
# Queries
# =============================================================================

## Returns the guard_id of the most recently seen alerted (hunting/sweeping)
## guard whose sighting is no older than max_age_ticks.  Returns -1 if none.
func most_threatening_guard(sim_tick: int, max_age: int = 25) -> int:
	var best_id:   int = -1
	var best_tick: int = -1
	for gid in guard_sightings:
		var s   := guard_sightings[gid] as Dictionary
		var age := sim_tick - int(s.get("tick", sim_tick))
		if age > max_age:
			continue
		if s.get("alert", "") in ["hunting", "sweeping"] \
				and int(s.get("tick", 0)) > best_tick:
			best_tick = int(s["tick"])
			best_id   = gid
	return best_id

## Returns sightings no older than max_age_ticks as an Array of Dictionaries.
func get_recent_sightings(max_age: int, sim_tick: int) -> Array:
	var out: Array = []
	for gid in guard_sightings:
		var s   := guard_sightings[gid] as Dictionary
		var age := sim_tick - int(s.get("tick", 0))
		if age <= max_age:
			out.append({
				"guard_id": gid,
				"x":        int(s["x"]),
				"y":        int(s["y"]),
				"conf":     float(s["conf"]),
				"alert":    String(s.get("alert", "patrol")),
				"age":      age,
			})
	return out

## How many guards are currently tracked with non-trivial confidence.
func tracked_guard_count() -> int:
	var n: int = 0
	for gid in guard_sightings:
		if float((guard_sightings[gid] as Dictionary).get("conf", 0.0)) >= 0.20:
			n += 1
	return n
