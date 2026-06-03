class_name ResistanceCommandLogger
extends RefCounted

# ============================================================================
# ResistanceCommandLogger — C2 decision logging for the resistance.
#
# Produces two CSVs designed for future ML training:
#
#   rcmd_*.csv    — one row per commander evaluation tick
#                   world state → strategic objective  (model 1 target)
#
#   rsquad_*.csv  — one row per squad planning event
#                   strategic objective + squad state → squad task (model 2)
#
# Per-operative hierarchy data (model 3) is already captured in bulk_*.csv
# by SimDataLogger — no separate rophier file is written.
#
# Each CSV is flushed at end of batch with a labelled timestamp filename.
# ============================================================================

# ---------------------------------------------------------------------------
# Commander log columns
# ---------------------------------------------------------------------------
const CMD_COLUMNS: Array = [
	"run", "tick", "mission_type",
	# World model snapshot
	"known_guards", "suspected_guards", "objectives_complete", "objectives_found",
	"discovered_objectives",
	"extraction_known", "extraction_blocked",
	"estimated_enemy_strength", "enemy_readiness",
	"friendly_alive", "casualties", "wounded",
	"enemy_alerted",
	# Completed secondary objectives — binary flags for ML feature use.
	# These encode WHICH secondaries are done, not just how many.
	# Critical for training: allows model to learn "barracks done → assault better".
	"secondary_barracks_done", "secondary_armory_sabotaged",
	"secondary_armory_captured", "secondary_prisoners_rescued",
	# Recon quality: count of secondaries that exist but haven't been located yet.
	# High → commander should be choosing recon_sector.  Zero → all found or none exist.
	"known_unlocated_objectives",
	# Objective scores (sorted for determinism)
	"score_assault_command", "score_destroy_barracks",
	"score_sabotage_armory", "score_capture_armory",
	"score_rescue_prisoners", "score_disable_comms",
	"score_disable_power", "score_secure_extraction",
	"score_recon_sector", "score_avoid_contact",
	"score_regroup", "score_extract",
	# Decision
	"strategy_chosen", "strategy_confidence",
	# Retroactive
	"outcome",
]

# ---------------------------------------------------------------------------
# Squad log columns
# ---------------------------------------------------------------------------
const SQUAD_COLUMNS: Array = [
	"run", "tick", "squad_id", "mission_type",
	"strategic_objective", "strategic_priority",
	# Squad state at planning time
	"squad_size", "casualties", "wounded",
	"known_guards_nearby", "extraction_reachable",
	# Squad objective assigned (per operative slot)
	"op0_squad_objective", "op0_target_x", "op0_target_y",
	"op1_squad_objective", "op1_target_x", "op1_target_y",
	"op2_squad_objective", "op2_target_x", "op2_target_y",
	# Outcome
	"objective_completed", "ticks_to_complete",
	"outcome",
]

# NOTE: rophier_*.csv has been removed — all per-operative hierarchy data is
# already present in bulk_*.csv (written by SimDataLogger).  The OP_HIERARCHY
# buffer and capture_op_hierarchy() method are removed.  ResistanceCommandLogger
# now writes only two files: rcmd_*.csv and rsquad_*.csv.

const MAX_RECORDS: int = 200_000

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

var _cmd_buffer:   Array = []
var _squad_buffer: Array = []

var _current_run:  int    = 0
var _mission_type: String = ""
var _dropped:      int    = 0

# Keep track of where this run's records start (for retroactive filling)
var _cmd_run_start:   int = 0
var _squad_run_start: int = 0


# =============================================================================
# Run lifecycle
# =============================================================================

func begin_run(run_id: int, mission_type: String) -> void:
	_current_run     = run_id
	_mission_type    = mission_type
	_cmd_run_start   = _cmd_buffer.size()
	_squad_run_start = _squad_buffer.size()


## Retroactively fill outcome fields for every record in this run.
## final_tick       — tick count at run end (used for ticks_to_complete).
## completed_strats — Array of STRAT_* strings for objectives completed this run.
##                    Used to mark objective_completed on a per-squad basis so
##                    secondary completions on failed runs get proper weight.
func end_run(outcome: String, final_tick: int = -1,
		completed_strats: Array = []) -> void:
	# Commander rows: fill outcome only.
	for i in range(_cmd_run_start, _cmd_buffer.size()):
		(_cmd_buffer[i] as Dictionary)["outcome"] = outcome

	# Squad rows: fill outcome and mark objective_completed per squad.
	# A squad row is marked completed if:
	#   a) The whole mission succeeded (any final state = success).
	#   b) The squad's strategic_objective is in completed_strats (secondary
	#      done even on a failed run — still valuable training signal).
	for i in range(_squad_run_start, _squad_buffer.size()):
		var row := _squad_buffer[i] as Dictionary
		row["outcome"] = outcome
		var squad_strat: String = String(row.get("strategic_objective", ""))
		var obj_done: bool = (outcome == "success") \
			or (squad_strat != "" and completed_strats.has(squad_strat))
		if obj_done:
			row["objective_completed"] = 1
			if final_tick >= 0:
				var row_tick: int = int(row.get("tick", 0))
				row["ticks_to_complete"] = maxi(0, final_tick - row_tick)


# =============================================================================
# Commander tick logging
# =============================================================================

func log_commander_tick(world: ResistanceWorldModel, scores: Dictionary,
		strategy_chosen: String, strategy_conf: float, tick: int) -> void:
	if _cmd_buffer.size() >= MAX_RECORDS:
		_dropped += 1
		return

	_cmd_buffer.append({
		"run":                    _current_run,
		"tick":                   tick,
		"mission_type":           _mission_type,
		"known_guards":           world.active_guard_count(),
		"suspected_guards":       world.suspected_guards.size(),
		"objectives_complete":    world.objectives_complete,
		"objectives_found":       world.objectives_found,
		"discovered_objectives":  world.discovered_objectives.size(),
		"extraction_known":       1 if world.best_extraction_pos() != Vector2i(-1,-1) else 0,
		"extraction_blocked":     _extraction_blocked(world),
		"estimated_enemy_strength": world.enemy_strength_estimate,
		"enemy_readiness":        snappedf(world.enemy_readiness_estimate, 0.001),
		"friendly_alive":         world.believed_alive_count(),
		"casualties":             world.casualties,
		"wounded":                world.wounded_count,
		"enemy_alerted":          1 if world.enemy_is_alerted() else 0,
		# Completed secondary objective flags
		"secondary_barracks_done":    1 if world.is_secondary_complete(MissionObjective.TYPE_DESTROY_BARRACKS)  else 0,
		"secondary_armory_sabotaged": 1 if world.is_secondary_complete(MissionObjective.TYPE_SABOTAGE_ARMORY)   else 0,
		"secondary_armory_captured":  1 if world.is_secondary_complete(MissionObjective.TYPE_CAPTURE_ARMORY)    else 0,
		"secondary_prisoners_rescued":1 if world.is_secondary_complete(MissionObjective.TYPE_RESCUE_PRISONERS)  else 0,
		"known_unlocated_objectives": world.unlocated_known_count(),
		# Objective scores
		"score_assault_command":  snappedf(scores.get(ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND, 0.0), 0.01),
		"score_destroy_barracks": snappedf(scores.get(ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS, 0.0), 0.01),
		"score_sabotage_armory":  snappedf(scores.get(ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY, 0.0), 0.01),
		"score_capture_armory":   snappedf(scores.get(ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY, 0.0), 0.01),
		"score_rescue_prisoners": snappedf(scores.get(ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS, 0.0), 0.01),
		"score_disable_comms":    snappedf(scores.get(ResistanceObjectiveContract.STRAT_DISABLE_COMMS, 0.0), 0.01),
		"score_disable_power":    snappedf(scores.get(ResistanceObjectiveContract.STRAT_DISABLE_POWER, 0.0), 0.01),
		"score_secure_extraction":snappedf(scores.get(ResistanceObjectiveContract.STRAT_SECURE_EXTRACTION, 0.0), 0.01),
		"score_recon_sector":     snappedf(scores.get(ResistanceObjectiveContract.STRAT_RECON_SECTOR, 0.0), 0.01),
		"score_avoid_contact":    snappedf(scores.get(ResistanceObjectiveContract.STRAT_AVOID_CONTACT, 0.0), 0.01),
		"score_regroup":          snappedf(scores.get(ResistanceObjectiveContract.STRAT_REGROUP, 0.0), 0.01),
		"score_extract":          snappedf(scores.get(ResistanceObjectiveContract.STRAT_EXTRACT, 0.0), 0.01),
		"strategy_chosen":        strategy_chosen,
		"strategy_confidence":    snappedf(strategy_conf, 0.001),
		"outcome":                "",   # filled by end_run
	})


# =============================================================================
# Squad planning logging
# =============================================================================

func log_squad_plan(squad: ResistanceSquad, strategic_obj: String,
		strategic_pri: int, tick: int) -> void:
	if _squad_buffer.size() >= MAX_RECORDS:
		_dropped += 1
		return

	var world := squad.world_model
	var ops    := squad.member_ids
	var nearby_guards: int = 0
	if world != null:
		nearby_guards = world.active_guard_count()

	# Flatten up to 3 squad contracts for logging
	var op_slots: Array = [
		{"obj": "", "x": -1, "y": -1},
		{"obj": "", "x": -1, "y": -1},
		{"obj": "", "x": -1, "y": -1},
	]
	var i: int = 0
	for oid in ops:
		if i >= 3:
			break
		var c := squad.squad_contracts.get(oid, null) as ResistanceObjectiveContract
		if c != null:
			op_slots[i] = {
				"obj": c.objective_type,
				"x":   c.target_position.x,
				"y":   c.target_position.y,
			}
		i += 1

	_squad_buffer.append({
		"run":                _current_run,
		"tick":               tick,
		"squad_id":           squad.squad_id,
		"mission_type":       _mission_type,
		"strategic_objective": strategic_obj,
		"strategic_priority": strategic_pri,
		"squad_size":         ops.size(),
		"casualties":         squad.casualties,
		"wounded":            0,   # updated if wounded tracking added
		"known_guards_nearby": nearby_guards,
		"extraction_reachable": 1 if (world != null and world.best_extraction_pos() != Vector2i(-1,-1)) else 0,
		"op0_squad_objective": op_slots[0]["obj"],
		"op0_target_x":        op_slots[0]["x"],
		"op0_target_y":        op_slots[0]["y"],
		"op1_squad_objective": op_slots[1]["obj"],
		"op1_target_x":        op_slots[1]["x"],
		"op1_target_y":        op_slots[1]["y"],
		"op2_squad_objective": op_slots[2]["obj"],
		"op2_target_x":        op_slots[2]["x"],
		"op2_target_y":        op_slots[2]["y"],
		"objective_completed": 0,   # retroactively filled
		"ticks_to_complete":   -1,
		"outcome":             "",
	})


# =============================================================================
# Dataset output
# =============================================================================

## Flush commander and squad log buffers to timestamped CSVs.
## Writes rcmd_*.csv and rsquad_*.csv.
## Per-operative hierarchy data is captured in bulk_*.csv (SimDataLogger).
## Returns Array[String] of file paths written.
func flush_all(label: String = "") -> Array:
	var paths: Array = []
	var dir_path := ProjectSettings.globalize_path("res://datasets")
	DirAccess.make_dir_recursive_absolute(dir_path)

	var dt     := Time.get_datetime_dict_from_system()
	var ts_str := "%04d%02d%02d_%02d%02d%02d" % [
		dt["year"], dt["month"], dt["day"],
		dt["hour"], dt["minute"], dt["second"]]
	var tag    := ("_" + label.replace(" ", "_")) if label != "" else ""

	paths.append(_write_csv(_cmd_buffer, CMD_COLUMNS,
		"%s/rcmd%s_%s.csv" % [dir_path, tag, ts_str]))
	paths.append(_write_csv(_squad_buffer, SQUAD_COLUMNS,
		"%s/rsquad%s_%s.csv" % [dir_path, tag, ts_str]))

	if _dropped > 0:
		push_warning("ResistanceCommandLogger: %d records dropped" % _dropped)

	_cmd_buffer.clear()
	_squad_buffer.clear()
	_dropped = 0

	return paths


func _write_csv(buffer: Array, columns: Array, path: String) -> String:
	if buffer.is_empty():
		return ""
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		push_error("ResistanceCommandLogger: cannot write %s" % path)
		return ""
	file.store_line(",".join(columns))
	for row in buffer:
		var vals: Array = []
		for col in columns:
			vals.append(str(row.get(col, "")))
		file.store_line(",".join(vals))
	file.close()
	print("ResistanceCommandLogger: %d rows → %s" % [buffer.size(), path])
	return path


# =============================================================================
# Helpers
# =============================================================================

func _extraction_blocked(world: ResistanceWorldModel) -> int:
	for e in world.known_extraction:
		if (e as Dictionary).get("blocked", false):
			return 1
	return 0
