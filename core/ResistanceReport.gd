class_name ResistanceReport
extends RefCounted

# ============================================================================
# ResistanceReport — a field observation filed by a resistance operative.
#
# Reports travel upward through the command hierarchy:
#   operative  →  (channel)  →  squad leader  →  (channel)  →  commander
#
# The same communication constraints apply as for enemy CommandReport:
# delay, loss, and confidence degradation during transit.  The commander
# builds its ResistanceWorldModel exclusively from delivered reports — it
# never reads true game state directly.
# ============================================================================

# ---- Report type constants --------------------------------------------------
const TYPE_GUARD_SPOTTED:      String = "guard_spotted"      # visual contact with a guard
const TYPE_GUARD_LOST:         String = "guard_lost"         # contact broken
const TYPE_GUARD_ALERTED:      String = "guard_alerted"      # guard changed to hunting/alerted
const TYPE_GUARD_KIA:          String = "guard_kia"          # guard confirmed killed
const TYPE_OBJECTIVE_FOUND:    String = "objective_found"    # mission objective located
const TYPE_OBJECTIVE_COMPLETE: String = "objective_complete" # objective secured/done
const TYPE_OBJECTIVE_BLOCKED:  String = "objective_blocked"  # objective inaccessible
const TYPE_OPERATIVE_KIA:      String = "operative_kia"      # friendly killed
const TYPE_OPERATIVE_WOUNDED:  String = "operative_wounded"  # friendly wounded
const TYPE_OPERATIVE_EXTRACTED:String = "operative_extracted"# friendly safely out
const TYPE_BUILDING_SEARCHED:  String = "building_searched"  # building cleared (no contact)
const TYPE_BUILDING_HOSTILE:   String = "building_hostile"   # building has guards inside
const TYPE_BUILDING_CLEAR:     String = "building_clear"     # building confirmed empty
const TYPE_ROUTE_FOUND:        String = "route_found"        # safe approach route found
const TYPE_EXTRACTION_FOUND:   String = "extraction_found"   # extraction zone located
const TYPE_EXTRACTION_BLOCKED: String = "extraction_blocked" # extraction zone covered by guards
const TYPE_REQUESTING_SUPPORT: String = "requesting_support" # operative needs help urgently
const TYPE_CONTACT_LOST:       String = "contact_lost"       # lost track of guards in area
const TYPE_ENEMY_PATROL_HEARD: String = "enemy_patrol_heard" # heard but not seen guard movement
const TYPE_BUILDING_FOUND:    String = "building_found"     # strategic building discovered nearby
# Payload: {"objective_type": String, "access_tile": Vector2i, "reward_value": float}

# ---- Identity ---------------------------------------------------------------
var report_id:    int    = 0
var source_op:    int    = -1   # operative ID who filed this report
var squad_id:     int    = -1   # squad of the reporter
var tick_created: int    = 0

var report_type:  String = TYPE_GUARD_SPOTTED

# ---- Positional estimate ----------------------------------------------------
var location:     Vector2i = Vector2i(-1, -1)
var confidence:   float    = 0.5
var uncertainty:  float    = 3.0

# ---- Communication tracking (same semantics as CommandReport) ---------------
var tick_sent:     int  = -1
var tick_received: int  = -1
var was_lost:      bool = false

# ---- Type-specific payload --------------------------------------------------
# guard_spotted/lost/alerted: {"guard_id": int, "alert_state": String}
# guard_kia:                  {"guard_id": int}
# objective_found/complete:   {"objective_name": String}
# operative_kia/wounded:      {"operative_id": int}
# building_*:                 {"building_pos": Vector2i}
# route_found:                {"route_from": Vector2i, "route_to": Vector2i, "safety": float}
# requesting_support:         {"urgency": float, "threat_count": int}
var payload: Dictionary = {}

# =============================================================================
# Derived helpers
# =============================================================================

func event_age(current_tick: int) -> int:
	return current_tick - tick_created

func debug_label(current_tick: int) -> String:
	return "%s  src:Op%d  loc:(%d,%d)  c:%.0f%%  age:%dt" % [
		report_type.replace("_", " ").left(14),
		source_op, location.x, location.y,
		confidence * 100.0, event_age(current_tick)]

# =============================================================================
# Factory helpers
# =============================================================================

static func make_guard_spotted(source: int, squad: int, pos: Vector2i,
		guard_id: int, alert_state: String, conf: float,
		tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_GUARD_SPOTTED
	r.location     = pos
	r.confidence   = clampf(conf, 0.05, 1.0)
	r.uncertainty  = 1.5
	r.payload      = {"guard_id": guard_id, "alert_state": alert_state}
	return r


static func make_guard_lost(source: int, squad: int, last_pos: Vector2i,
		guard_id: int, tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_GUARD_LOST
	r.location     = last_pos
	r.confidence   = 0.50
	r.uncertainty  = 4.0
	r.payload      = {"guard_id": guard_id}
	return r


static func make_guard_alerted(source: int, squad: int, pos: Vector2i,
		guard_id: int, alert_state: String, tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_GUARD_ALERTED
	r.location     = pos
	r.confidence   = 0.90
	r.uncertainty  = 2.0
	r.payload      = {"guard_id": guard_id, "alert_state": alert_state}
	return r


static func make_guard_kia(source: int, squad: int, pos: Vector2i,
		guard_id: int, tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_GUARD_KIA
	r.location     = pos
	r.confidence   = 1.0
	r.uncertainty  = 0.5
	r.payload      = {"guard_id": guard_id}
	return r


static func make_objective_found(source: int, squad: int, pos: Vector2i,
		obj_name: String, tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_OBJECTIVE_FOUND
	r.location     = pos
	r.confidence   = 0.95
	r.uncertainty  = 1.0
	r.payload      = {"objective_name": obj_name}
	return r


static func make_objective_complete(source: int, squad: int, pos: Vector2i,
		obj_name: String, tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_OBJECTIVE_COMPLETE
	r.location     = pos
	r.confidence   = 1.0
	r.uncertainty  = 0.0
	r.payload      = {"objective_name": obj_name}
	return r


static func make_operative_kia(source: int, squad: int, pos: Vector2i,
		op_id: int, tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_OPERATIVE_KIA
	r.location     = pos
	r.confidence   = 1.0
	r.uncertainty  = 0.5
	r.payload      = {"operative_id": op_id}
	return r


static func make_operative_wounded(source: int, squad: int, pos: Vector2i,
		op_id: int, tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_OPERATIVE_WOUNDED
	r.location     = pos
	r.confidence   = 1.0
	r.uncertainty  = 0.5
	r.payload      = {"operative_id": op_id}
	return r


static func make_extraction_found(source: int, squad: int, pos: Vector2i,
		tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_EXTRACTION_FOUND
	r.location     = pos
	r.confidence   = 0.95
	r.uncertainty  = 1.0
	r.payload      = {}
	return r


static func make_extraction_blocked(source: int, squad: int, pos: Vector2i,
		tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_EXTRACTION_BLOCKED
	r.location     = pos
	r.confidence   = 0.80
	r.uncertainty  = 2.0
	r.payload      = {}
	return r


static func make_requesting_support(source: int, squad: int, pos: Vector2i,
		urgency: float, threat_count: int, tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_REQUESTING_SUPPORT
	r.location     = pos
	r.confidence   = 0.95
	r.uncertainty  = 2.0
	r.payload      = {"urgency": urgency, "threat_count": threat_count}
	return r


static func make_enemy_patrol_heard(source: int, squad: int, approx_pos: Vector2i,
		tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_ENEMY_PATROL_HEARD
	r.location     = approx_pos
	r.confidence   = 0.45
	r.uncertainty  = 5.0
	r.payload      = {}
	return r


static func make_building_found(source: int, squad: int, building_center: Vector2i,
		objective_type: String, access_tile: Vector2i, reward_value: float,
		tick: int, rid: int) -> ResistanceReport:
	var r          := ResistanceReport.new()
	r.report_id    = rid
	r.source_op    = source
	r.squad_id     = squad
	r.tick_created = tick
	r.report_type  = TYPE_BUILDING_FOUND
	r.location     = building_center
	r.confidence   = 0.95
	r.uncertainty  = 1.5
	r.payload      = {
		"objective_type": objective_type,
		"access_tile":    access_tile,
		"reward_value":   reward_value,
	}
	return r
