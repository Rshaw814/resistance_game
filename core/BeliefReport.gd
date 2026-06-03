class_name BeliefReport
extends RefCounted

## Unified, faction-agnostic belief report.
##
## Unlike ResistanceReport (resistance-specific operational comms), BeliefReport
## is the currency of the new per-actor belief system — guards, operatives, cells,
## and commanders all speak it.
##
## Confidence semantics match ActorBeliefMap:
##   +1.0 = certain the thing is here
##    0.0 = unknown
##   (negative values not used on reports; negative evidence uses target_kind "cleared_area")

# ---- Identity ---------------------------------------------------------------
var report_id:       String = ""
var source_actor_id: int    = -1
var source_faction:  String = ""   # "resistance" | "occupier" | "civilian" | ""

# ---- Subject ----------------------------------------------------------------
var target_kind:        String = ""   # "enemy"|"friendly"|"building"|"objective"|"danger"|"cleared_area"
var target_id:          String = ""   # entity_id, building_id, objective_id, or ""
var x:                  int    = 0
var y:                  int    = 0
var floor:              int    = 0    # reserved for multi-floor; always 0 in Phase 1

# ---- Epistemic quality ------------------------------------------------------
var confidence:          float = 0.5
var uncertainty_radius:  float = 1.0

# ---- Timing -----------------------------------------------------------------
var tick_observed: int = 0
var tick_sent:     int = 0
var tick_received: int = -1   # -1 until actually received

# ---- Classification ---------------------------------------------------------
var source_type: String = "sight"    # "sight"|"sound"|"report"|"inference"|"cleared"
var status:      String = "unknown"  # "unknown"|"alive"|"dead"|"completed"|"cleared"|"suspected"|"wounded"
var type_hint:   String = ""         # "soldier"|"sniper"|"patrol"|"command_center"|etc.

# ---- Overflow payload -------------------------------------------------------
var extra: Dictionary = {}

# =============================================================================
# Queries
# =============================================================================

func age(current_tick: int) -> int:
	return current_tick - tick_observed

## Confidence after exponential half-life decay from time of observation.
## half_life: ticks until confidence halves.  Default 60 ticks ≈ 1 minute of sim time.
func decayed_confidence(current_tick: int, half_life: float = 60.0) -> float:
	var elapsed := float(current_tick - tick_observed)
	if elapsed <= 0.0:
		return confidence
	var decay_factor := pow(0.5, elapsed / half_life)
	return clampf(confidence * decay_factor, 0.0, 1.0)

# =============================================================================
# Transmission
# =============================================================================

## Returns a copy as-if transmitted with delay ticks and optional confidence noise.
## Simulates radio uncertainty: longer delay → wider uncertainty radius.
func duplicate_for_transmission(delay: int, loss_noise: float = 0.0) -> BeliefReport:
	var copy              := BeliefReport.new()
	copy.report_id         = report_id
	copy.source_actor_id   = source_actor_id
	copy.source_faction    = source_faction
	copy.target_kind       = target_kind
	copy.target_id         = target_id
	copy.x                 = x
	copy.y                 = y
	copy.floor             = floor
	copy.confidence        = clampf(confidence * (1.0 - loss_noise * randf()), 0.0, 1.0)
	copy.uncertainty_radius = uncertainty_radius + float(delay) * 0.1
	copy.tick_observed     = tick_observed
	copy.tick_sent         = tick_sent
	copy.tick_received     = -1   # not yet received
	copy.source_type       = source_type
	copy.status            = status
	copy.type_hint         = type_hint
	copy.extra             = extra.duplicate()
	return copy

# =============================================================================
# Factory helpers
# =============================================================================

## Create a report about an observed enemy at (ex, ey).
static func make_enemy(source_id: int, faction: String,
		entity_id: String, ex: int, ey: int, tick: int,
		conf: float, src: String, etype: String,
		unc_radius: float = 1.5) -> BeliefReport:
	var r              := BeliefReport.new()
	r.report_id         = "%d_%d_%s" % [source_id, tick, entity_id]
	r.source_actor_id   = source_id
	r.source_faction    = faction
	r.target_kind       = "enemy"
	r.target_id         = entity_id
	r.x                 = ex
	r.y                 = ey
	r.confidence        = clampf(conf, 0.0, 1.0)
	r.uncertainty_radius = unc_radius
	r.tick_observed     = tick
	r.tick_sent         = tick
	r.source_type       = src
	r.status            = "alive"
	r.type_hint         = etype
	return r

## Create a report about a cleared tile (enemy confirmed NOT here).
static func make_cleared(source_id: int, faction: String,
		cx: int, cy: int, tick: int, conf: float = 0.8) -> BeliefReport:
	var r              := BeliefReport.new()
	r.report_id         = "%d_%d_clr_%d_%d" % [source_id, tick, cx, cy]
	r.source_actor_id   = source_id
	r.source_faction    = faction
	r.target_kind       = "cleared_area"
	r.target_id         = ""
	r.x                 = cx
	r.y                 = cy
	r.confidence        = clampf(conf, 0.0, 1.0)
	r.uncertainty_radius = 1.0
	r.tick_observed     = tick
	r.tick_sent         = tick
	r.source_type       = "cleared"
	r.status            = "cleared"
	return r

## Create a report about a friendly operative.
static func make_friendly(source_id: int, faction: String,
		entity_id: String, fx: int, fy: int, tick: int,
		conf: float = 1.0, st: String = "alive") -> BeliefReport:
	var r              := BeliefReport.new()
	r.report_id         = "%d_%d_%s" % [source_id, tick, entity_id]
	r.source_actor_id   = source_id
	r.source_faction    = faction
	r.target_kind       = "friendly"
	r.target_id         = entity_id
	r.x                 = fx
	r.y                 = fy
	r.confidence        = clampf(conf, 0.0, 1.0)
	r.uncertainty_radius = 0.5
	r.tick_observed     = tick
	r.tick_sent         = tick
	r.source_type       = "sight"
	r.status            = st
	r.type_hint         = "operative"
	return r

## Translate a ResistanceReport into a BeliefReport for the new belief system.
## Returns null for report types that don't map cleanly to a belief update.
static func from_resistance_report(rr: ResistanceReport, current_tick: int) -> BeliefReport:
	if rr == null:
		return null
	var r              := BeliefReport.new()
	r.report_id         = "rr_%d" % rr.report_id
	r.source_actor_id   = rr.source_op
	r.source_faction    = "resistance"
	r.x                 = rr.location.x
	r.y                 = rr.location.y
	r.confidence        = rr.confidence
	r.uncertainty_radius = rr.uncertainty
	r.tick_observed     = rr.tick_created
	r.tick_sent         = rr.tick_sent if rr.tick_sent >= 0 else rr.tick_created
	r.tick_received     = rr.tick_received if rr.tick_received >= 0 else current_tick
	r.source_type       = "report"
	r.extra             = rr.payload.duplicate() if not rr.payload.is_empty() else {}

	match rr.report_type:
		ResistanceReport.TYPE_GUARD_SPOTTED:
			r.target_kind = "enemy"
			r.target_id   = "guard_%d" % int(rr.payload.get("guard_id", -1))
			r.status      = "alive"
			r.type_hint   = String(rr.payload.get("alert_state", "patrol"))
			r.source_type = "sight"

		ResistanceReport.TYPE_GUARD_ALERTED:
			r.target_kind = "enemy"
			r.target_id   = "guard_%d" % int(rr.payload.get("guard_id", -1))
			r.status      = "alive"
			r.type_hint   = String(rr.payload.get("alert_state", "hunting"))
			r.source_type = "report"

		ResistanceReport.TYPE_GUARD_LOST:
			r.target_kind = "enemy"
			r.target_id   = "guard_%d" % int(rr.payload.get("guard_id", -1))
			r.status      = "unknown"
			r.source_type = "inference"
			r.confidence  = rr.confidence * 0.5   # lower confidence — last known position only

		ResistanceReport.TYPE_GUARD_KIA:
			r.target_kind = "enemy"
			r.target_id   = "guard_%d" % int(rr.payload.get("guard_id", -1))
			r.status      = "dead"
			r.type_hint   = "guard"
			r.confidence  = 1.0

		ResistanceReport.TYPE_OPERATIVE_KIA:
			r.target_kind = "friendly"
			r.target_id   = "op_%d" % int(rr.payload.get("operative_id", -1))
			r.status      = "dead"
			r.type_hint   = "operative"

		ResistanceReport.TYPE_OPERATIVE_WOUNDED:
			r.target_kind = "friendly"
			r.target_id   = "op_%d" % int(rr.payload.get("operative_id", -1))
			r.status      = "wounded"
			r.type_hint   = "operative"

		ResistanceReport.TYPE_OBJECTIVE_FOUND:
			r.target_kind = "objective"
			r.target_id   = String(rr.payload.get("objective_name", "unknown"))
			r.status      = "known"

		ResistanceReport.TYPE_OBJECTIVE_COMPLETE:
			r.target_kind = "objective"
			r.target_id   = String(rr.payload.get("objective_name", "unknown"))
			r.status      = "completed"
			r.confidence  = 1.0

		ResistanceReport.TYPE_BUILDING_FOUND:
			r.target_kind = "building"
			r.target_id   = "bld_%d_%d" % [rr.location.x, rr.location.y]
			r.type_hint   = String(rr.payload.get("objective_type", "unknown"))
			r.status      = "known"

		ResistanceReport.TYPE_BUILDING_CLEAR:
			r.target_kind = "cleared_area"
			r.target_id   = ""
			r.source_type = "cleared"
			r.status      = "cleared"

		ResistanceReport.TYPE_ENEMY_PATROL_HEARD:
			r.target_kind = "enemy"
			r.target_id   = "unknown_guard_%d_%d" % [rr.location.x, rr.location.y]
			r.source_type = "sound"
			r.status      = "suspected"
			r.confidence  = rr.confidence   # already low (0.45) in the report factory

		_:
			return null   # no useful belief update for this report type

	return r
