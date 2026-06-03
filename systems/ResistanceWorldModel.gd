class_name ResistanceWorldModel
extends RefCounted

# ============================================================================
# ResistanceWorldModel — the commander's picture of the battlefield.
#
# Built exclusively from delivered ResistanceReports.  No true game state is
# ever read directly.  Entries decay over time; the commander therefore
# naturally "forgets" stale intelligence.
#
# Covers:
#   known_guards       — confirmed visual contacts (guard_id → entry)
#   suspected_guards   — unconfirmed sounds / inferred positions
#   objective_status   — resistance mission objectives (found/complete/blocked)
#   building_status    — which buildings have been probed
#   friendly_status    — believed operative status (from upward reports)
#   known_routes       — safe approach paths filed by scouts
#   known_extraction   — extraction zone status
#   enemy_strength     — derived count of known living guards
#   enemy_readiness    — derived alert level estimate [0..1]
#   mission_estimate   — commander's best guess at current mission state
# ============================================================================

# ---- Decay tunables ---------------------------------------------------------
var guard_decay_per_tick:      float = 0.010   # visual contacts fade slowly
var suspected_decay_per_tick:  float = 0.020   # audio contacts fade faster
var useful_threshold:          float = 0.10    # below this → ignored by AI

# ---- Known guard contacts (confirmed visual) --------------------------------
# guard_id → {
#   "pos":          Vector2i,
#   "confidence":   float,
#   "alert_state":  String,
#   "tick_updated": int,
# }
var known_guards: Dictionary = {}

# ---- Suspected guard positions (heard but not seen) -------------------------
# Array of { "pos": Vector2i, "confidence": float, "tick_updated": int }
var suspected_guards: Array = []

# ---- Objective status -------------------------------------------------------
# obj_name → { "pos": Vector2i, "status": String, "tick_updated": int }
# status: "unknown" | "found" | "complete" | "blocked"
var objective_status: Dictionary = {}

# ---- Building status --------------------------------------------------------
# Vector2i → { "status": String, "confidence": float, "tick_updated": int }
# status: "unknown" | "searched" | "hostile" | "clear"
var building_status: Dictionary = {}

# ---- Friendly operative status ----------------------------------------------
# op_id → { "believed_alive": bool, "pos": Vector2i, "tick_updated": int,
#            "wounded": bool }
var friendly_status: Dictionary = {}

# ---- Known routes -----------------------------------------------------------
# Array of { "from": Vector2i, "to": Vector2i, "safety": float, "tick_updated": int }
var known_routes: Array = []

# ---- Extraction zone status -------------------------------------------------
# Array of { "pos": Vector2i, "blocked": bool, "confidence": float, "tick_updated": int }
var known_extraction: Array = []

# ---- Derived estimates (updated by _recompute) ------------------------------
var enemy_strength_estimate:   int   = 0   # count of known-alive guards
var enemy_readiness_estimate:  float = 0.0  # [0..1] average alert level
var mission_state_estimate:    String = "searching"
var casualties:                int   = 0   # friendly KIAs reported
var wounded_count:             int   = 0
var objectives_complete:       int   = 0
var objectives_found:          int   = 0

# ---- Discovered mission objectives (from TYPE_BUILDING_FOUND reports) ------
# objective_type → {
#   "access_tile":  Vector2i,
#   "position":     Vector2i,
#   "reward_value": float,
#   "tick_found":   int,
# }
var discovered_objectives: Dictionary = {}

## Objectives whose existence is known from pre-mission intel but whose map
## location has not yet been scouted.  type_string → {reward_value: float}.
## Entries stay here until a TYPE_BUILDING_FOUND report arrives; they are NOT
## removed — the commander uses both dicts to tell "known-but-unlocated" apart
## from "located" (check: known_objectives.has(t) and not discovered_objectives.has(t)).
var known_objectives: Dictionary = {}

# ---- Stats ------------------------------------------------------------------
var total_reports_ingested:    int   = 0
const RECENT_BUFFER:           int   = 32
var recent_reports:            Array = []   # Array[ResistanceReport]


# =============================================================================
# Update from delivered report
# =============================================================================

func ingest_report(report: ResistanceReport, current_tick: int) -> void:
	total_reports_ingested += 1
	_add_to_ring_buffer(report)

	match report.report_type:

		ResistanceReport.TYPE_GUARD_SPOTTED, \
		ResistanceReport.TYPE_GUARD_ALERTED:
			var gid: int = report.payload.get("guard_id", -1)
			var alert: String = report.payload.get("alert_state", "patrol")
			if gid >= 0:
				known_guards[gid] = {
					"pos":          report.location,
					"confidence":   report.confidence,
					"alert_state":  alert,
					"tick_updated": current_tick,
				}

		ResistanceReport.TYPE_GUARD_LOST:
			var gid: int = report.payload.get("guard_id", -1)
			if gid >= 0 and known_guards.has(gid):
				(known_guards[gid] as Dictionary)["confidence"] *= 0.35

		ResistanceReport.TYPE_GUARD_KIA:
			var gid: int = report.payload.get("guard_id", -1)
			if gid >= 0:
				known_guards.erase(gid)

		ResistanceReport.TYPE_ENEMY_PATROL_HEARD:
			# Low-confidence suspected position
			suspected_guards.append({
				"pos":          report.location,
				"confidence":   report.confidence,
				"tick_updated": current_tick,
			})

		ResistanceReport.TYPE_OBJECTIVE_FOUND:
			var oname: String = report.payload.get("objective_name", "unknown")
			objective_status[oname] = {
				"pos":          report.location,
				"status":       "found",
				"tick_updated": current_tick,
			}
			objectives_found += 1

		ResistanceReport.TYPE_OBJECTIVE_COMPLETE:
			var oname: String = report.payload.get("objective_name", "unknown")
			objective_status[oname] = {
				"pos":          report.location,
				"status":       "complete",
				"tick_updated": current_tick,
			}
			objectives_complete += 1
			# Mirror the completion flag into discovered_objectives so that
			# _boost_mission_objectives() in ResistanceCommanderAI can correctly
			# skip already-completed objectives and apply strategic score feedback.
			# Without this, the commander re-scores completed objectives every tick
			# and never shifts strategy toward assault_command_center.
			if discovered_objectives.has(oname):
				(discovered_objectives[oname] as Dictionary)["completed"] = true

		ResistanceReport.TYPE_OBJECTIVE_BLOCKED:
			var oname: String = report.payload.get("objective_name", "unknown")
			if objective_status.has(oname):
				(objective_status[oname] as Dictionary)["status"] = "blocked"

		ResistanceReport.TYPE_OPERATIVE_KIA:
			var oid: int = report.payload.get("operative_id", -1)
			if oid >= 0:
				var entry := friendly_status.get(oid, {}) as Dictionary
				entry["believed_alive"] = false
				entry["pos"]            = report.location
				entry["tick_updated"]   = current_tick
				entry["wounded"]        = false
				friendly_status[oid]    = entry
			casualties += 1

		ResistanceReport.TYPE_OPERATIVE_WOUNDED:
			var oid: int = report.payload.get("operative_id", -1)
			if oid >= 0:
				var entry := friendly_status.get(oid, {}) as Dictionary
				entry["believed_alive"] = true
				entry["wounded"]        = true
				entry["tick_updated"]   = current_tick
				friendly_status[oid]    = entry
			wounded_count += 1

		ResistanceReport.TYPE_OPERATIVE_EXTRACTED:
			var oid: int = report.payload.get("operative_id", -1)
			if oid >= 0:
				friendly_status[oid] = {
					"believed_alive": true,
					"pos":            report.location,
					"tick_updated":   current_tick,
					"wounded":        false,
					"extracted":      true,
				}

		ResistanceReport.TYPE_BUILDING_SEARCHED:
			building_status[report.location] = {
				"status":     "searched",
				"confidence": report.confidence,
				"tick_updated": current_tick,
			}

		ResistanceReport.TYPE_BUILDING_HOSTILE:
			building_status[report.location] = {
				"status":     "hostile",
				"confidence": report.confidence,
				"tick_updated": current_tick,
			}

		ResistanceReport.TYPE_BUILDING_CLEAR:
			building_status[report.location] = {
				"status":     "clear",
				"confidence": report.confidence,
				"tick_updated": current_tick,
			}

		ResistanceReport.TYPE_EXTRACTION_FOUND:
			_update_extraction(report.location, false, report.confidence, current_tick)

		ResistanceReport.TYPE_EXTRACTION_BLOCKED:
			_update_extraction(report.location, true, report.confidence, current_tick)

		ResistanceReport.TYPE_ROUTE_FOUND:
			known_routes.append({
				"from":         report.payload.get("route_from", report.location),
				"to":           report.payload.get("route_to", report.location),
				"safety":       report.payload.get("safety", 0.5),
				"tick_updated": current_tick,
			})

		ResistanceReport.TYPE_BUILDING_FOUND:
			var obj_type: String = report.payload.get("objective_type", "")
			if obj_type != "" and not discovered_objectives.has(obj_type):
				discovered_objectives[obj_type] = {
					"access_tile":  report.payload.get("access_tile", Vector2i(-1, -1)),
					"position":     report.location,
					"reward_value": report.payload.get("reward_value", 0.0),
					"tick_found":   current_tick,
				}

	_recompute_estimates()


# =============================================================================
# Tick decay
# =============================================================================

func tick_decay(_current_tick: int) -> void:
	# Decay known guard confidence
	for gid in known_guards.keys():
		var g := known_guards[gid] as Dictionary
		g["confidence"] -= guard_decay_per_tick
	# Remove very stale guard entries
	var to_remove: Array = []
	for gid in known_guards.keys():
		if (known_guards[gid] as Dictionary).get("confidence", 0.0) < 0.01:
			to_remove.append(gid)
	for gid in to_remove:
		known_guards.erase(gid)

	# Decay suspected guards
	for s in suspected_guards:
		(s as Dictionary)["confidence"] -= suspected_decay_per_tick
	suspected_guards = suspected_guards.filter(
		func(s): return (s as Dictionary).get("confidence", 0.0) >= 0.01)

	_recompute_estimates()


# =============================================================================
# Query helpers (used by ResistanceCommanderAI)
# =============================================================================

## Count of known guards with confidence above threshold.
func active_guard_count() -> int:
	var n: int = 0
	for gid in known_guards:
		if (known_guards[gid] as Dictionary).get("confidence", 0.0) >= useful_threshold:
			n += 1
	return n


## Best estimate position of the nearest known guard to pos, or (-1,-1).
func nearest_known_guard_pos(pos: Vector2i) -> Vector2i:
	var best_pos: Vector2i = Vector2i(-1, -1)
	var best_dist: int = 9999
	for gid in known_guards:
		var g := known_guards[gid] as Dictionary
		if g.get("confidence", 0.0) < useful_threshold:
			continue
		var gpos: Vector2i = g["pos"]
		var dist: int = abs(gpos.x - pos.x) + abs(gpos.y - pos.y)
		if dist < best_dist:
			best_dist = dist
			best_pos  = gpos
	return best_pos


## True if any known guard is hunting/alerted.
func enemy_is_alerted() -> bool:
	for gid in known_guards:
		var g := known_guards[gid] as Dictionary
		var alert: String = g.get("alert_state", "patrol")
		if alert in ["hunting", "sweeping", "cautious_return"]:
			return true
	return false


## Known extraction position (not blocked), or (-1,-1).
func best_extraction_pos() -> Vector2i:
	for e in known_extraction:
		var entry := e as Dictionary
		if not entry.get("blocked", false) and \
				entry.get("confidence", 0.0) >= useful_threshold:
			return entry["pos"]
	return Vector2i(-1, -1)


## True if primary mission objective is found in the world model.
func primary_objective_found() -> bool:
	for oname in objective_status:
		var s: String = (objective_status[oname] as Dictionary).get("status", "unknown")
		if s in ["found", "complete"]:
			return true
	return false


## True if primary mission objective is complete.
func primary_objective_complete() -> bool:
	for oname in objective_status:
		if (objective_status[oname] as Dictionary).get("status", "") == "complete":
			return true
	return false


## Count of operatives believed alive.
func believed_alive_count() -> int:
	var n: int = 0
	for oid in friendly_status:
		var f := friendly_status[oid] as Dictionary
		if f.get("believed_alive", true) and not f.get("extracted", false):
			n += 1
	return n


## Sum of reward_value for completed discovered objectives.
## Used by the commander to compute the combo multiplier.
func completed_score() -> float:
	var total: float = 0.0
	for obj_type in discovered_objectives:
		var entry := discovered_objectives[obj_type] as Dictionary
		if entry.get("completed", false):
			total += float(entry.get("reward_value", 0.0))
	return total


## Sum of reward_value for discovered objectives not yet completed.
## Represents the score still available to be earned this mission.
func available_score() -> float:
	var total: float = 0.0
	for obj_type in discovered_objectives:
		var entry := discovered_objectives[obj_type] as Dictionary
		if not entry.get("completed", false):
			total += float(entry.get("reward_value", 0.0))
	return total


## Count of objectives known to exist but not yet scouted to a location.
## Drives early-mission recon weighting in ResistanceCommanderAI.
func unlocated_known_count() -> int:
	var n: int = 0
	for obj_type in known_objectives:
		if not discovered_objectives.has(obj_type):
			n += 1
	return n


## True when the commander's picture shows a specific secondary complete.
## Uses the discovered_objectives dict (keyed by objective_type string).
func is_secondary_complete(obj_type: String) -> bool:
	if not discovered_objectives.has(obj_type):
		return false
	return bool((discovered_objectives[obj_type] as Dictionary).get("completed", false))


## Returns Array of objective_type strings the commander believes are complete.
func completed_secondary_types() -> Array:
	var out: Array = []
	for obj_type in discovered_objectives:
		if obj_type == MissionObjective.TYPE_CAPTURE_COMMAND:
			continue   # primary objective — excluded from secondary list
		if bool((discovered_objectives[obj_type] as Dictionary).get("completed", false)):
			out.append(obj_type)
	return out


## One-line summary for debug overlay.
func debug_summary(current_tick: int) -> String:
	return ("world  guards:%d  suspected:%d  objs:%d/%d  ext:%s  "
		+ "cas:%d  rdy:%.0f%%  reports:%d") % [
		active_guard_count(), suspected_guards.size(),
		objectives_complete, objectives_found,
		"known" if best_extraction_pos() != Vector2i(-1,-1) else "?",
		casualties, enemy_readiness_estimate * 100.0,
		total_reports_ingested]


# =============================================================================
# Internal helpers
# =============================================================================

func _recompute_estimates() -> void:
	# Enemy strength = active guard count + half suspected
	enemy_strength_estimate = active_guard_count() + suspected_guards.size() / 2

	# Readiness = average alert level of known guards
	var total_alert: float = 0.0
	var count: int = 0
	for gid in known_guards:
		var g := known_guards[gid] as Dictionary
		if g.get("confidence", 0.0) < useful_threshold:
			continue
		count += 1
		match g.get("alert_state", "patrol"):
			"patrol":           total_alert += 0.1
			"curious":          total_alert += 0.4
			"cautious_return":  total_alert += 0.5
			"sweeping":         total_alert += 0.7
			"hunting":          total_alert += 1.0
	enemy_readiness_estimate = (total_alert / float(maxi(1, count)))

	# Mission estimate from objective status
	if primary_objective_complete():
		mission_state_estimate = "extracting"
	elif primary_objective_found():
		mission_state_estimate = "has_intel"
	elif objectives_found > 0:
		mission_state_estimate = "on_objective"
	else:
		mission_state_estimate = "searching"


func _update_extraction(pos: Vector2i, blocked: bool,
		conf: float, tick: int) -> void:
	for e in known_extraction:
		var entry := e as Dictionary
		if abs((entry["pos"] as Vector2i).x - pos.x) + \
				abs((entry["pos"] as Vector2i).y - pos.y) <= 3:
			entry["blocked"]    = blocked
			entry["confidence"] = conf
			entry["tick_updated"] = tick
			return
	known_extraction.append({
		"pos":          pos,
		"blocked":      blocked,
		"confidence":   conf,
		"tick_updated": tick,
	})


func _add_to_ring_buffer(report: ResistanceReport) -> void:
	recent_reports.append(report)
	if recent_reports.size() > RECENT_BUFFER:
		recent_reports.pop_front()
