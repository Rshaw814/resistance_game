class_name OccupierCommandLogger
extends RefCounted

## Hierarchical logging for the occupier (enemy) command system.
##
## Produces two CSVs per bulk session:
##
##   ecmd_*.csv   — one row per strategy decision in EnemyCommandSystem.
##                  Logged every time _process_pending_events() selects a
##                  strategy via EnemyCommanderAI.select_strategy().
##                  Features: CommandPicture state + EnemyCommandGroup state.
##                  Target: strategy_chosen.
##                  Primary input for train_commander.py.
##
##   egroup_*.csv — one row per contract issued to a guard.
##                  Logged every time _issue_contracts() creates a new
##                  ObjectiveContract and assigns it to a guard.
##                  Features: guard state at contract time + contract metadata.
##                  Contract lifecycle fields (ticks_active, score_final,
##                  closed_reason) are filled retroactively when the contract
##                  closes or at end_run().
##
## Individual guard tick data is already captured by OccupierSimDataLogger in
## guard_*.csv — this logger covers the two higher levels of the hierarchy.

# ---------------------------------------------------------------------------
# Column schemas
# ---------------------------------------------------------------------------

const ECMD_COLUMNS: Array = [
	"run", "tick", "mission_type", "group_id",
	# Group state
	"commander_alive", "organization_quality", "chaos_level",
	"group_size", "alive_count",
	# CommandPicture state (what the AI actually sees — never true world state)
	"picture_has_contact", "picture_best_conf", "picture_best_urgency",
	"picture_contact_count", "picture_contact_age", "picture_uncertainty",
	# Objective
	"has_priority_obj", "priority_obj_x", "priority_obj_y",
	# Previous strategy (persistence signal — AI tends to maintain strategies)
	"prev_strategy",
	# Decision
	"strategy_chosen", "assignments_n",
	# Retroactive
	"outcome",
]

const EGROUP_COLUMNS: Array = [
	"run", "tick", "mission_type", "group_id", "guard_id",
	# Guard state at contract issue time
	"guard_rank", "guard_type", "guard_action", "guard_alert_tier",
	"guard_suspicion", "guard_x", "guard_y",
	# Contract details
	"contract_type", "target_x", "target_y", "target_radius",
	"strategy_context",
	# Contract lifecycle (retroactive)
	"contract_ticks_active", "contract_score_final", "contract_closed_reason",
	# Retroactive
	"outcome",
]

const MAX_RECORDS: int = 200_000

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

var _ecmd_buffer:   Array = []
var _egroup_buffer: Array = []

## contract_id (int) → index in _egroup_buffer for retroactive lifecycle fill.
var _open_contract_rows: Dictionary = {}

var _current_run:  int    = 0
var _mission_type: String = ""
var _dropped:      int    = 0

var _ecmd_run_start:   int = 0
var _egroup_run_start: int = 0


# =============================================================================
# Run lifecycle
# =============================================================================

func begin_run(run_id: int, mission_type: String) -> void:
	_current_run      = run_id
	_mission_type     = mission_type
	_ecmd_run_start   = _ecmd_buffer.size()
	_egroup_run_start = _egroup_buffer.size()


## Retroactively fill outcome on all records from this run.
## occupier_outcome should be "guard_win", "guard_loss", or "timeout".
##   guard_win  = operative was caught/killed   (resistance failed)
##   guard_loss = operative escaped             (resistance succeeded)
##   timeout    = time expired without capture
func end_run(occupier_outcome: String) -> void:
	for i in range(_ecmd_run_start, _ecmd_buffer.size()):
		(_ecmd_buffer[i] as Dictionary)["outcome"] = occupier_outcome

	for i in range(_egroup_run_start, _egroup_buffer.size()):
		var row := _egroup_buffer[i] as Dictionary
		row["outcome"] = occupier_outcome
		# Any contract still open at run end: mark as "still_active"
		if str(row.get("contract_closed_reason", "")) == "":
			row["contract_closed_reason"] = "still_active"
			# Estimate ticks_active from tick
			var issued_tick: int = int(row.get("tick", 0))
			# We don't know the exact end tick here; leave -1 (training script can drop these)

	_open_contract_rows.clear()


# =============================================================================
# Strategy-level logging
# =============================================================================

## Log one strategy decision event.
## Call from EnemyCommandSystem._process_pending_events() after strategy selection.
## `pd` is the current guard_id → PatrolAgent dictionary for alive_count.
func log_strategy_decision(grp: EnemyCommandGroup,
		pd: Dictionary, strategy: String,
		assignments_n: int, tick: int) -> void:
	if _ecmd_buffer.size() >= MAX_RECORDS:
		_dropped += 1
		return

	var pic := grp.picture
	var has_contact:    int   = 0
	var best_conf:      float = 0.0
	var best_urgency:   float = 0.0
	var contact_count:  int   = 0
	var contact_age:    int   = 9999
	var uncertainty:    float = 0.0

	if pic != null:
		has_contact   = 1 if pic.has_active_contact() else 0
		var bc := pic.best_contact()
		if not bc.is_empty():
			best_conf    = snappedf(float(bc.get("confidence",  0.0)), 0.001)
			uncertainty  = snappedf(float(bc.get("uncertainty", 0.0)), 0.001)
			var bc_tick: int = int(bc.get("tick_updated", tick))
			contact_age  = tick - bc_tick
			# Urgency mirrors EnemyCommanderAI._urgency_from_confidence
			var c := best_conf
			if   c >= 0.80: best_urgency = 0.95
			elif c >= 0.60: best_urgency = 0.80
			elif c >= 0.40: best_urgency = 0.65
			elif c >= 0.25: best_urgency = 0.45
			else:           best_urgency = 0.25
		contact_count = pic.active_contacts().size()

	var alive_n: int = 0
	for pid in grp.member_ids:
		var p := pd.get(pid, null) as PatrolAgent
		if p != null and p.is_alive():
			alive_n += 1

	var has_obj: int = 1 if grp.priority_objective != Vector2i(-1, -1) else 0

	_ecmd_buffer.append({
		"run":                _current_run,
		"tick":               tick,
		"mission_type":       _mission_type,
		"group_id":           grp.group_id,
		"commander_alive":    1 if grp.commander_id >= 0 else 0,
		"organization_quality": snappedf(grp.organization_quality, 0.001),
		"chaos_level":        snappedf(grp.chaos_level, 0.001),
		"group_size":         grp.member_ids.size(),
		"alive_count":        alive_n,
		"picture_has_contact": has_contact,
		"picture_best_conf":  best_conf,
		"picture_best_urgency": best_urgency,
		"picture_contact_count": contact_count,
		"picture_contact_age": contact_age,
		"picture_uncertainty": uncertainty,
		"has_priority_obj":   has_obj,
		"priority_obj_x":     grp.priority_objective.x if has_obj else -1,
		"priority_obj_y":     grp.priority_objective.y if has_obj else -1,
		"prev_strategy":      grp.strategy,   # strategy BEFORE this decision
		"strategy_chosen":    strategy,
		"assignments_n":      assignments_n,
		"outcome":            "",   # filled by end_run
	})


# =============================================================================
# Contract-level logging
# =============================================================================

## Log a newly issued contract for one guard.
## Call from EnemyCommandSystem._issue_contracts() for each contract.
## `guard` may be null (guard not found in pd); row is still written with
## default guard state so contract lifecycle data is still captured.
func log_contract_issued(grp: EnemyCommandGroup,
		guard: PatrolAgent, contract: ObjectiveContract,
		strategy_context: String, tick: int) -> void:
	if _egroup_buffer.size() >= MAX_RECORDS:
		_dropped += 1
		return

	var guard_rank:       String = ""
	var guard_type:       String = ""
	var guard_action:     String = ""
	var guard_alert_tier: int    = 0
	var guard_suspicion:  float  = 0.0
	var guard_x:          int    = -1
	var guard_y:          int    = -1

	if guard != null:
		guard_rank       = guard.rank
		guard_type       = guard.guard_type
		guard_action     = guard.current_action
		guard_alert_tier = guard.alert_tier
		guard_suspicion  = snappedf(guard.suspicion, 0.001)
		guard_x          = guard.x
		guard_y          = guard.y

	var row := {
		"run":              _current_run,
		"tick":             tick,
		"mission_type":     _mission_type,
		"group_id":         grp.group_id,
		"guard_id":         contract.assigned_actor,
		"guard_rank":       guard_rank,
		"guard_type":       guard_type,
		"guard_action":     guard_action,
		"guard_alert_tier": guard_alert_tier,
		"guard_suspicion":  guard_suspicion,
		"guard_x":          guard_x,
		"guard_y":          guard_y,
		"contract_type":    contract.objective_type,
		"target_x":         contract.target_position.x,
		"target_y":         contract.target_position.y,
		"target_radius":    contract.target_radius,
		"strategy_context": strategy_context,
		# Lifecycle filled retroactively
		"contract_ticks_active":   -1,
		"contract_score_final":    "",
		"contract_closed_reason":  "",
		"outcome":                 "",
	}
	var row_idx: int = _egroup_buffer.size()
	_egroup_buffer.append(row)
	_open_contract_rows[contract.contract_id] = row_idx


## Update lifecycle fields for a contract that just closed.
## Call from EnemyCommandSystem._score_contracts() when closing a contract.
func log_contract_closed(contract_id: int, contract: ObjectiveContract,
		close_reason: String, tick: int) -> void:
	if not _open_contract_rows.has(contract_id):
		return
	var idx: int = int(_open_contract_rows[contract_id])
	var row := _egroup_buffer[idx] as Dictionary
	var issued_tick: int = int(row.get("tick", tick))
	row["contract_ticks_active"]  = tick - issued_tick
	row["contract_score_final"]   = snappedf(contract.score_so_far, 0.01)
	row["contract_closed_reason"] = close_reason
	_open_contract_rows.erase(contract_id)


# =============================================================================
# Dataset output
# =============================================================================

## Flush both buffers to timestamped CSVs.
## Returns Array[String] of file paths written (empty strings for empty buffers).
func flush_all(label: String = "") -> Array:
	var paths: Array = []
	var dir_path := ProjectSettings.globalize_path("res://datasets")
	DirAccess.make_dir_recursive_absolute(dir_path)

	var dt     := Time.get_datetime_dict_from_system()
	var ts_str := "%04d%02d%02d_%02d%02d%02d" % [
		dt["year"], dt["month"], dt["day"],
		dt["hour"], dt["minute"], dt["second"]]
	var tag    := ("_" + label.replace(" ", "_")) if label != "" else ""

	paths.append(_write_csv(_ecmd_buffer,   ECMD_COLUMNS,
		"%s/ecmd%s_%s.csv"   % [dir_path, tag, ts_str]))
	paths.append(_write_csv(_egroup_buffer, EGROUP_COLUMNS,
		"%s/egroup%s_%s.csv" % [dir_path, tag, ts_str]))

	if _dropped > 0:
		push_warning("OccupierCommandLogger: %d records dropped (MAX_RECORDS exceeded)" \
			% _dropped)

	_ecmd_buffer.clear()
	_egroup_buffer.clear()
	_open_contract_rows.clear()
	_dropped = 0

	return paths


func ecmd_record_count()   -> int: return _ecmd_buffer.size()
func egroup_record_count() -> int: return _egroup_buffer.size()


func _write_csv(buffer: Array, columns: Array, path: String) -> String:
	if buffer.is_empty():
		return ""
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		push_error("OccupierCommandLogger: cannot write %s" % path)
		return ""
	file.store_line(",".join(columns))
	for row_v in buffer:
		var row  := row_v as Dictionary
		var vals: Array = []
		for col in columns:
			vals.append(str(row.get(col, "")))
		file.store_line(",".join(vals))
	file.close()
	print("OccupierCommandLogger: %d rows → %s" % [buffer.size(), path])
	return path
