class_name ResistanceObjectiveContract
extends RefCounted

# ============================================================================
# ResistanceObjectiveContract — a mission order at one of three levels.
#
# Level hierarchy:
#   STRATEGIC (commander → squad)  — "destroy the barracks"
#   SQUAD     (squad leader → op)  — "breach and clear building"
#   INDIVIDUAL (squad → operative) — "move, attack, evade, …"
#
# Each contract carries the same execution-quality measurements as
# ObjectiveContract (completion_fraction, recent_progress, failed_attempts,
# reassignments) so training data naturally captures all three decision layers.
# ============================================================================

# ---- Level constants --------------------------------------------------------
const LEVEL_STRATEGIC:  String = "strategic"
const LEVEL_SQUAD:      String = "squad"
const LEVEL_INDIVIDUAL: String = "individual"

# ---- Strategic objective types (commander issues these to squads) -----------
const STRAT_ASSAULT_COMMAND:   String = "assault_command_center"
const STRAT_DESTROY_BARRACKS:  String = "destroy_barracks"
const STRAT_SABOTAGE_ARMORY:   String = "sabotage_armory"
const STRAT_CAPTURE_ARMORY:    String = "capture_armory"
const STRAT_RESCUE_PRISONERS:  String = "rescue_prisoners"
const STRAT_DISABLE_COMMS:     String = "disable_comms"
const STRAT_DISABLE_POWER:     String = "disable_power"
const STRAT_SECURE_EXTRACTION: String = "secure_extraction"
const STRAT_RECON_SECTOR:      String = "recon_sector"
const STRAT_AVOID_CONTACT:     String = "avoid_contact"
const STRAT_REGROUP:           String = "regroup"
const STRAT_EXTRACT:           String = "extract"

# ---- Squad objective types (squad leader issues these to operatives) --------
const SQUAD_MOVE_TO_TARGET:    String = "move_to_target"
const SQUAD_BREACH_BUILDING:   String = "breach_building"
const SQUAD_CLEAR_BUILDING:    String = "clear_building"
const SQUAD_ESCORT_PRISONERS:  String = "escort_prisoners"
const SQUAD_HOLD_POSITION:     String = "hold_position"
const SQUAD_PROVIDE_OVERWATCH: String = "provide_overwatch"
const SQUAD_CREATE_DIVERSION:  String = "create_diversion"
const SQUAD_ASSAULT_TARGET:    String = "assault_target"
const SQUAD_DEFEND_EXTRACTION: String = "defend_extraction"

# ---- Individual objective types (assigned to a single operative) ------------
const IND_MOVE:    String = "ind_move"
const IND_ATTACK:  String = "ind_attack"
const IND_EVADE:   String = "ind_evade"
const IND_HIDE:    String = "ind_hide"
const IND_RECON:   String = "ind_recon"
const IND_HEAL:    String = "ind_heal"
const IND_RESCUE:  String = "ind_rescue"
const IND_BREACH:  String = "ind_breach"
const IND_ESCORT:  String = "ind_escort"

# ---- Identity ---------------------------------------------------------------
var contract_id:     int    = 0
var level:           String = LEVEL_STRATEGIC
var objective_type:  String = STRAT_RECON_SECTOR
var squad_id:        int    = -1
var assigned_op:     int    = -1   # operative this was assigned to (-1 = whole squad)
var tick_issued:     int    = 0
var tick_expires:    int    = -1   # -1 = no hard expiry

# ---- Target -----------------------------------------------------------------
var target_position: Vector2i = Vector2i(-1, -1)
var target_radius:   float    = 4.0
var priority:        int      = 1   # 1 (low) .. 3 (critical)

# ---- Commander's belief snapshot at issue time ------------------------------
var believed_enemy_strength: int   = 0
var believed_readiness:      float = 0.0
var commander_confidence:    float = 0.5   # how confident the commander was

# ---- Execution tracking (same interface as ObjectiveContract) ---------------
var score_so_far:     float = 0.0
var ticks_active:     int   = 0
var ticks_on_target:  int   = 0
var ticks_no_progress:int   = 0
var completed:        bool  = false
var cancelled:        bool  = false
var outcome:          String = ""
var tick_closed:      int   = -1

# ---- Progress measurements --------------------------------------------------
var reassignments:    int   = 0
var failed_attempts:  int   = 0
const PROGRESS_WINDOW: int  = 5
var _recent_deltas:   Array = []


# =============================================================================
# Scoring (per-type tick)
# =============================================================================

## Called every sim tick. Returns score delta for this tick.
## op_on_target     — operative is within target_radius of target_position
## progress_event   — something positive happened toward this objective this tick
## setback_event    — something negative (spotted, wounded, blocked)
## contact_conf     — confidence of nearest known enemy contact (0 if none)
func tick_score(op_on_target: bool, progress_event: bool,
		setback_event: bool, contact_conf: float) -> float:

	ticks_active += 1
	if op_on_target:
		ticks_on_target += 1

	if progress_event:
		ticks_no_progress = 0
	else:
		ticks_no_progress += 1

	var delta: float = 0.0

	match level:
		LEVEL_STRATEGIC:
			delta = _score_strategic(op_on_target, progress_event, setback_event, contact_conf)
		LEVEL_SQUAD:
			delta = _score_squad(op_on_target, progress_event, setback_event, contact_conf)
		LEVEL_INDIVIDUAL:
			delta = _score_individual(op_on_target, progress_event, setback_event)

	score_so_far += delta

	if delta < -1.0:
		failed_attempts += 1

	_recent_deltas.append(delta)
	if _recent_deltas.size() > PROGRESS_WINDOW:
		_recent_deltas.pop_front()

	return delta


func _score_strategic(on_target: bool, progress: bool,
		setback: bool, contact_conf: float) -> float:
	var d: float = 0.0

	match objective_type:
		STRAT_RECON_SECTOR:
			d += 1.0 if on_target else -0.3
			d += 2.0 if progress else 0.0
			d -= 1.5 if setback else 0.0

		STRAT_ASSAULT_COMMAND, STRAT_DESTROY_BARRACKS, \
		STRAT_SABOTAGE_ARMORY, STRAT_CAPTURE_ARMORY, \
		STRAT_DISABLE_COMMS, STRAT_DISABLE_POWER:
			d += 1.5 if on_target else -0.5
			d += 3.0 if progress else 0.0
			d -= 2.5 if setback else 0.0
			# High enemy presence penalises offensive objectives
			d -= contact_conf * 1.5

		STRAT_RESCUE_PRISONERS:
			d += 1.5 if on_target else -0.4
			d += 4.0 if progress else 0.0   # rescue events are high value
			d -= 3.0 if setback else 0.0

		STRAT_SECURE_EXTRACTION, STRAT_EXTRACT:
			d += 2.0 if on_target else -1.0
			d += 2.0 if progress else 0.0
			d -= 2.0 if setback else 0.0

		STRAT_AVOID_CONTACT:
			# Progress = no contact; setback = detected
			d += 1.0 if not setback else -3.0
			d += 0.5 if not on_target else 0.0   # moving is progress

		STRAT_REGROUP:
			d -= 0.2   # time cost
			d += 5.0 if on_target else -0.3
			if on_target:
				completed = true

	return d


func _score_squad(on_target: bool, progress: bool,
		setback: bool, _contact_conf: float) -> float:
	var d: float = 0.0

	match objective_type:
		SQUAD_MOVE_TO_TARGET:
			d += 1.5 if on_target else -0.3
			d += 2.0 if progress else -0.2
			d -= 1.5 if setback else 0.0

		SQUAD_BREACH_BUILDING, SQUAD_CLEAR_BUILDING, SQUAD_ASSAULT_TARGET:
			d += 1.5 if on_target else -0.8
			d += 3.0 if progress else 0.0
			d -= 2.0 if setback else 0.0

		SQUAD_ESCORT_PRISONERS:
			d += 2.0 if on_target else -1.5   # never leave the prisoner
			d += 4.0 if progress else 0.0
			d -= 3.0 if setback else 0.0

		SQUAD_HOLD_POSITION:
			d += 2.0 if on_target else -2.0
			d -= 0.5 if setback else 0.0

		SQUAD_PROVIDE_OVERWATCH:
			d += 1.5 if on_target else -0.5
			d += 2.0 if progress else 0.0

		SQUAD_CREATE_DIVERSION:
			d += 1.0 if on_target else -0.3
			d += 3.0 if setback else 0.0   # setback = guard reacted = diversion working!

		SQUAD_DEFEND_EXTRACTION:
			d += 2.0 if on_target else -2.0
			d -= 2.0 if setback else 0.0

	return d


func _score_individual(on_target: bool, progress: bool, setback: bool) -> float:
	var d: float = 0.0

	match objective_type:
		IND_MOVE:
			d += 1.0 if on_target else -0.5
			d += 1.5 if progress else 0.0

		IND_ATTACK:
			d += 1.5 if progress else -0.5
			d -= 2.0 if setback else 0.0

		IND_EVADE, IND_HIDE:
			# Success = no setback
			d += 1.0 if not setback else -3.0

		IND_RECON:
			d += 1.0 if on_target else -0.3
			d += 2.0 if progress else 0.0

		IND_HEAL:
			d -= 0.3   # time cost; reward is HP gain (not tracked here)
			d += 3.0 if progress else 0.0
			if progress:
				completed = true

		IND_RESCUE:
			d += 2.0 if on_target else -0.8
			d += 5.0 if progress else 0.0
			d -= 3.0 if setback else 0.0

		IND_BREACH:
			d += 2.0 if on_target else -0.5
			d += 4.0 if progress else 0.0

		IND_ESCORT:
			d += 2.0 if on_target else -2.0
			d -= 3.0 if setback else 0.0

	return d


# =============================================================================
# Computed properties
# =============================================================================

func completion_fraction() -> float:
	if ticks_active <= 0:
		return 0.0
	return clampf(float(ticks_on_target) / float(ticks_active), 0.0, 1.0)


func recent_progress() -> float:
	var total: float = 0.0
	for d in _recent_deltas:
		total += d as float
	return total


func is_stale() -> bool:
	match level:
		LEVEL_STRATEGIC:
			return ticks_no_progress > 40
		LEVEL_SQUAD:
			return ticks_no_progress > 25
		LEVEL_INDIVIDUAL:
			return ticks_no_progress > 12
	return false


func is_expired(current_tick: int) -> bool:
	return tick_expires >= 0 and current_tick >= tick_expires


func close(result: String, current_tick: int) -> void:
	outcome     = result
	completed   = result == "success"
	cancelled   = result == "cancelled"
	tick_closed = current_tick


func debug_label() -> String:
	return "[%s] %s  pri:%d  score:%.1f  frac:%.2f  fail:%d  reassign:%d" % [
		level.left(1).to_upper(), objective_type.replace("_", " ").left(16),
		priority, score_so_far, completion_fraction(),
		failed_attempts, reassignments]


# =============================================================================
# Factory helpers
# =============================================================================

static func make_strategic(type: String, squad: int, pos: Vector2i,
		priority_val: int, enemy_str: int, readiness: float,
		cmd_conf: float, tick: int, cid: int,
		expires_in: int = 80) -> ResistanceObjectiveContract:
	var c                      := ResistanceObjectiveContract.new()
	c.contract_id              = cid
	c.level                    = LEVEL_STRATEGIC
	c.objective_type           = type
	c.squad_id                 = squad
	c.tick_issued              = tick
	c.tick_expires             = tick + expires_in if expires_in > 0 else -1
	c.target_position          = pos
	c.target_radius            = 6.0
	c.priority                 = priority_val
	c.believed_enemy_strength  = enemy_str
	c.believed_readiness       = readiness
	c.commander_confidence     = cmd_conf
	return c


static func make_squad(type: String, squad: int, op: int,
		pos: Vector2i, radius: float, priority_val: int,
		tick: int, cid: int, expires_in: int = 40) -> ResistanceObjectiveContract:
	var c              := ResistanceObjectiveContract.new()
	c.contract_id      = cid
	c.level            = LEVEL_SQUAD
	c.objective_type   = type
	c.squad_id         = squad
	c.assigned_op      = op
	c.tick_issued      = tick
	c.tick_expires     = tick + expires_in if expires_in > 0 else -1
	c.target_position  = pos
	c.target_radius    = radius
	c.priority         = priority_val
	return c


static func make_individual(type: String, squad: int, op: int,
		pos: Vector2i, tick: int, cid: int,
		expires_in: int = 20) -> ResistanceObjectiveContract:
	var c              := ResistanceObjectiveContract.new()
	c.contract_id      = cid
	c.level            = LEVEL_INDIVIDUAL
	c.objective_type   = type
	c.squad_id         = squad
	c.assigned_op      = op
	c.tick_issued      = tick
	c.tick_expires     = tick + expires_in if expires_in > 0 else -1
	c.target_position  = pos
	c.target_radius    = 2.0
	c.priority         = 2
	return c
