class_name CommandPicture
extends RefCounted

# ============================================================================
# CommandPicture — the commander's imperfect, time-lagged view of the
# battlefield.
#
# It is populated EXCLUSIVELY from delivered CommandReports.  The commander
# NEVER reads true world state.  Every entry here is therefore potentially
# wrong, stale, or missing — and that is by design.
#
# Structure
# ---------
# believed_contacts  — where the commander thinks operatives are (or were)
# area_assessments   — per-tile confidence about zones (searched, unsafe, clear)
# guard_status       — commander's belief about its own guards (from KIA reports)
# recent_reports     — ring buffer of the last N delivered reports (for debug)
#
# Decay
# -----
# Each tick, contact confidence degrades at contact_decay_per_tick so old
# sightings naturally fade.  The commander should stop acting on a contact
# whose confidence has fallen below the useful_threshold.
# ============================================================================

# ---- Tunables ---------------------------------------------------------------
## Confidence drop per tick for each believed contact.
var contact_decay_per_tick: float = 0.008

## Below this confidence the commander considers the contact stale.
var useful_threshold: float = 0.12

## How many recent reports to keep for the debug ring buffer.
const RECENT_REPORT_BUFFER: int = 24

# ---- Believed contacts -------------------------------------------------------
# Array of BelievedContact dicts:
# {
#   "pos":          Vector2i,
#   "confidence":   float,
#   "uncertainty":  float,    # positional uncertainty radius (tiles)
#   "tick_updated": int,      # last tick this entry was refreshed
#   "report_type":  String,   # the report type that created/updated this
# }
var believed_contacts: Array = []

# ---- Area assessments -------------------------------------------------------
# Dictionary: Vector2i → {
#   "status":       String,   # "searched" | "unsafe" | "clear"
#   "confidence":   float,
#   "tick_updated": int,
#   "radius":       float,
# }
var area_assessments: Dictionary = {}

# ---- Guard status (commander's belief) --------------------------------------
# commander knows its own guards via KIA / shot reports
# Dictionary: guard_id (int) → {
#   "believed_alive": bool,
#   "last_known_pos": Vector2i,
#   "tick_updated":   int,
#   "alert_state":    String,  # last reported alert state (may be stale)
# }
var guard_status: Dictionary = {}

# ---- Recent reports ring buffer (debug) ------------------------------------
var recent_reports: Array = []   # Array[CommandReport]

# ---- Stats ------------------------------------------------------------------
var total_reports_processed: int = 0

# =============================================================================
# Update from a delivered CommandReport
# =============================================================================

func ingest_report(report: CommandReport, current_tick: int) -> void:
	total_reports_processed += 1
	_add_to_ring_buffer(report)

	match report.report_type:

		CommandReport.TYPE_CONTACT_SIGHTED, \
		CommandReport.TYPE_CONTACT_HEARD:
			_update_contact(report.location, report.confidence,
					report.uncertainty, report.report_type, current_tick)

		CommandReport.TYPE_GUARD_SHOT:
			# The attacker was approximately here — treat as a low-confidence contact
			_update_contact(report.location, report.confidence * 0.75,
					report.uncertainty + 1.0, report.report_type, current_tick)

		CommandReport.TYPE_GUARD_KIA:
			var victim_id: int = report.payload.get("victim_id", -1)
			if victim_id >= 0:
				_update_guard_status(victim_id, false, report.location, current_tick, "kia")
			# Operative was nearby — high-confidence contact
			_update_contact(report.location, 0.90,
					report.uncertainty, report.report_type, current_tick)

		CommandReport.TYPE_CORPSE_FOUND:
			# Operative was here at some point — weak positional update
			_update_contact(report.location, 0.4,
					report.uncertainty + 2.0, report.report_type, current_tick)

		CommandReport.TYPE_AREA_SEARCHED:
			area_assessments[report.location] = {
				"status":       "searched",
				"confidence":   report.confidence,
				"tick_updated": current_tick,
				"radius":       report.payload.get("area_radius", 4.0),
			}

		CommandReport.TYPE_AREA_UNSAFE:
			area_assessments[report.location] = {
				"status":       "unsafe",
				"confidence":   report.confidence,
				"tick_updated": current_tick,
				"radius":       report.payload.get("area_radius", 4.0),
			}
			_update_contact(report.location, report.confidence,
					report.uncertainty, report.report_type, current_tick)

		CommandReport.TYPE_AREA_CLEAR:
			area_assessments[report.location] = {
				"status":       "clear",
				"confidence":   report.confidence,
				"tick_updated": current_tick,
				"radius":       report.payload.get("area_radius", 4.0),
			}
			# Clear assessment weakens any existing contact near here
			_decay_contacts_near(report.location, 3, 0.4, current_tick)

		CommandReport.TYPE_OBJECTIVE_THREATENED:
			_update_contact(report.location, report.confidence,
					report.uncertainty, report.report_type, current_tick)

		CommandReport.TYPE_REQUEST_SUPPORT:
			# The reporting guard is in trouble at this location — note as unsafe
			area_assessments[report.location] = {
				"status":       "unsafe",
				"confidence":   0.85,
				"tick_updated": current_tick,
				"radius":       3.0,
			}


## Decay all contacts each tick.  Call once per sim tick.
func tick_decay(current_tick: int) -> void:
	for contact in believed_contacts:
		contact["confidence"] -= contact_decay_per_tick
		contact["uncertainty"] = minf(contact["uncertainty"] + 0.05, 15.0)

	# Remove contacts that have decayed below a floor
	believed_contacts = believed_contacts.filter(
		func(c): return c["confidence"] > 0.01
	)


# =============================================================================
# Query helpers — used by EnemyCommanderAI
# =============================================================================

## Returns the single highest-confidence believed contact, or null.
func best_contact() -> Dictionary:
	var best: Dictionary = {}
	var best_conf: float = -1.0
	for c in believed_contacts:
		if c["confidence"] > best_conf:
			best_conf = c["confidence"]
			best = c
	return best


## Returns all believed contacts above the useful_threshold.
func active_contacts() -> Array:
	return believed_contacts.filter(
		func(c): return c["confidence"] >= useful_threshold
	)


## Returns true if the commander believes there is an active contact.
func has_active_contact() -> bool:
	return not active_contacts().is_empty()


## Returns the area assessment dict for a position, or {}.
func area_status(pos: Vector2i) -> Dictionary:
	return area_assessments.get(pos, {})


## Returns believed alive status for a guard, or true if never seen a KIA report.
func is_guard_believed_alive(guard_id: int) -> bool:
	if guard_id in guard_status:
		return guard_status[guard_id]["believed_alive"]
	return true   # no news → assumed alive


## Age in ticks of the freshest contact that covers a position.
## Returns 9999 if no covering contact.
func contact_age_at(pos: Vector2i, current_tick: int) -> int:
	var best_age: int = 9999
	for c in believed_contacts:
		var dist: int = abs(c["pos"].x - pos.x) + abs(c["pos"].y - pos.y)
		if dist <= int(c["uncertainty"]) + 1:
			var age: int = current_tick - c["tick_updated"]
			if age < best_age:
				best_age = age
	return best_age


## Summary string for debug overlay.
func debug_summary(current_tick: int) -> String:
	var ac: int = active_contacts().size()
	var bc: Dictionary = best_contact()
	var bc_str: String = ""
	if not bc.is_empty():
		bc_str = "best:(<%d,%d> c:%.0f%% age:%dt)" % [
			bc["pos"].x, bc["pos"].y,
			bc["confidence"] * 100.0,
			current_tick - bc["tick_updated"]]
	return "picture  contacts:%d(active:%d)  areas:%d  reports:%d  %s" % [
		believed_contacts.size(), ac,
		area_assessments.size(),
		total_reports_processed, bc_str]


# =============================================================================
# Internal helpers
# =============================================================================

func _update_contact(pos: Vector2i, conf: float, uncertainty: float,
		rtype: String, tick: int) -> void:
	# Find an existing nearby contact to merge with
	for c in believed_contacts:
		var dist: int = abs(c["pos"].x - pos.x) + abs(c["pos"].y - pos.y)
		if dist <= 3:   # within 3 tiles → same contact
			# Take the more confident estimate; blend positions
			if conf > c["confidence"]:
				c["pos"]  = pos
				c["confidence"]   = clampf(conf, 0.01, 1.0)
				c["uncertainty"]  = uncertainty
				c["tick_updated"] = tick
				c["report_type"]  = rtype
			else:
				c["confidence"] = clampf(maxf(c["confidence"], conf), 0.01, 1.0)
			return

	# New contact
	believed_contacts.append({
		"pos":          pos,
		"confidence":   clampf(conf, 0.01, 1.0),
		"uncertainty":  uncertainty,
		"tick_updated": tick,
		"report_type":  rtype,
	})


func _update_guard_status(guard_id: int, alive: bool, pos: Vector2i,
		tick: int, alert: String) -> void:
	guard_status[guard_id] = {
		"believed_alive": alive,
		"last_known_pos": pos,
		"tick_updated":   tick,
		"alert_state":    alert,
	}


func _decay_contacts_near(pos: Vector2i, radius: int,
		decay_mult: float, _tick: int) -> void:
	for c in believed_contacts:
		var dist: int = abs(c["pos"].x - pos.x) + abs(c["pos"].y - pos.y)
		if dist <= radius:
			c["confidence"] *= (1.0 - decay_mult)


func _add_to_ring_buffer(report: CommandReport) -> void:
	recent_reports.append(report)
	if recent_reports.size() > RECENT_REPORT_BUFFER:
		recent_reports.pop_front()
