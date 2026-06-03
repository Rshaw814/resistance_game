class_name SimDataLogger
extends RefCounted

## Decision-point dataset logger for bulk simulation mode.
##
## Captures one record per operative per tick: the full situational feature
## vector (what the operative knew), the action taken (state transition), and
## the run outcome (retroactively filled when the run ends).
##
## At batch end, writes one CSV file to user://datasets/ with all records
## across every run.  No ML model is involved — this is pure data collection.
##
## Workflow called by ResistanceMissionAIController (bulk mode only):
##   1. begin_run(run_id, mission_type)   — fresh buffer for each run
##   2. capture_tick(op, world, state_before) — after each operative tick
##   3. end_run(result, turns, fail_reason)   — fills outcome, moves to batch
##   4. flush_dataset(label)              — writes CSV, returns path string

# ---------------------------------------------------------------------------
# Column definition — order is the CSV column order.
# ---------------------------------------------------------------------------
const COLUMNS: Array = [
	# Identity & context
	"run", "tick", "op_id", "mission_type", "res_role", "weapon_type", "active_order",
	# State machine: what we were doing, what we decided to do
	"state_before", "state_after",
	# Position
	"pos_x", "pos_y",
	# Navigation distances & path
	"obj_dist", "ext_dist", "path_len",
	# Danger assessment (probabilistic when belief cache is valid, else classic)
	"danger_cur", "next_tile_danger",
	# Situational awareness
	"confidence", "known_guards_n", "alerted_n",
	# Belief system uncertainty
	"belief_tracked", "belief_spread",
	# Status
	"obj_complete", "hp_frac", "turns_elapsed", "personality_risk",
	# World context
	"alive_guards",
	# Three-level command hierarchy (for model 3: local state + task → action)
	"commander_objective", "squad_objective", "individual_objective",
	"ind_obj_priority", "ind_obj_age",
	"ind_obj_score", "ind_obj_frac",
	"ind_obj_distance", "ind_obj_recent_progress",
	"ind_obj_failed_attempts", "ind_obj_reassignments",
	# Action parameters active during this tick (learned or default).
	# These are the inputs to train_action_params.py — logged so the trainer
	# knows which param values produced each outcome in each situational context.
	"param_danger_tolerance", "param_danger_path_limit",
	"param_max_hide_ticks", "param_evade_min_clear_ticks",
	"param_belief_map_danger_scale", "param_belief_conf_threshold",
	"param_recon_duration_mult",
	# Retroactive outcome (filled by end_run)
	"result", "turns_remaining", "fail_reason",
]

## Safety cap: drop records rather than exhaust memory on very long batches.
## 500k rows ≈ 50–100 runs × 200 ticks × 4 operatives — well within RAM.
const MAX_RECORDS: int = 500_000

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

## Records buffered for the run currently in progress.
var _run_buffer:   Array = []

## Completed runs' records — written to disk at batch end.
var _batch_buffer: Array = []

var _current_run:  int    = 0
var _mission_type: String = ""
var _dropped:      int    = 0   # records skipped due to MAX_RECORDS cap

# =============================================================================
# Run lifecycle
# =============================================================================

## Call at the start of each bulk run (before the first tick).
func begin_run(run_id: int, mission_type: String) -> void:
	_current_run  = run_id
	_mission_type = mission_type
	_run_buffer.clear()

## Call AFTER each operative tick() has returned.
## state_before  — operative.state captured BEFORE tick() was called.
##                 Combined with op.state (after), this gives us the decision.
func capture_tick(op: ResistanceOperativeAgent,
		world: Array, state_before: String) -> void:

	if _batch_buffer.size() + _run_buffer.size() >= MAX_RECORDS:
		_dropped += 1
		return

	# ---- Navigation distances -----------------------------------------------
	var obj_dist: int = -1
	if op.objective_pos != Vector2i(-1, -1):
		obj_dist = abs(op.pos.x - op.objective_pos.x) \
			+ abs(op.pos.y - op.objective_pos.y)

	var ext_dist: int = -1
	if op.extraction_pos != Vector2i(-1, -1):
		ext_dist = abs(op.pos.x - op.extraction_pos.x) \
			+ abs(op.pos.y - op.extraction_pos.y)

	var path_rem: int = maxi(0, op.path.size() - op._path_step)

	# ---- Danger (probabilistic when available, classic otherwise) -----------
	var danger_cur: float = 0.0
	var next_d:     float = 0.0

	if op.belief_system != null and op.belief_system.is_grid_valid():
		danger_cur = op.belief_system.cached_danger_at(op.pos.x, op.pos.y)
		if path_rem > 0 and op._path_step < op.path.size():
			var nt := op.path[op._path_step] as Vector2i
			next_d = op.belief_system.cached_danger_at(nt.x, nt.y)
	elif op.danger != null and not world.is_empty():
		danger_cur = op.danger.danger_at(op.pos.x, op.pos.y, world, op.known_guards)
		if path_rem > 0 and op._path_step < op.path.size():
			var nt := op.path[op._path_step] as Vector2i
			next_d = op.danger.danger_at(nt.x, nt.y, world, op.known_guards)

	# ---- Guard knowledge ----------------------------------------------------
	var alerted_n: int = 0
	for g in op.known_guards:
		if (g as Dictionary).get("alert", "") in ["hunting", "sweeping"]:
			alerted_n += 1

	# ---- HP fraction --------------------------------------------------------
	var hp_frac: float = 1.0
	if op.proxies_player and GameWorld.player != null:
		var ps := GameWorld.player
		if ps.max_hp > 0:
			hp_frac = float(ps.hp) / float(ps.max_hp)
	elif op.agent_state != null and op.agent_state.max_hp > 0:
		hp_frac = float(op.agent_state.hp) / float(op.agent_state.max_hp)

	# ---- Belief system stats ------------------------------------------------
	var belief_tracked: int   = 0
	var belief_spread:  float = 0.0
	if op.belief_system != null:
		belief_tracked = op.belief_system.tracked_count()
		belief_spread  = op.belief_system.mean_spread()

	# ---- Hierarchy objective snapshot ---------------------------------------
	var ind_c: ResistanceObjectiveContract = op.individual_objective
	var ind_type:     String = ""
	var ind_pri:      int    = -1
	var ind_age:      int    = -1
	var ind_score:    float  = 0.0
	var ind_frac:     float  = 0.0
	var ind_dist:     int    = -1
	var ind_recent:   float  = 0.0
	var ind_failed:   int    = 0
	var ind_reassign: int    = 0
	if ind_c != null:
		ind_type    = ind_c.objective_type
		ind_pri     = ind_c.priority
		ind_age     = ind_c.ticks_active
		ind_score   = ind_c.score_so_far
		ind_frac    = ind_c.completion_fraction()
		ind_recent  = ind_c.recent_progress()
		ind_failed  = ind_c.failed_attempts
		ind_reassign = ind_c.reassignments
		if ind_c.target_position != Vector2i(-1, -1):
			ind_dist = abs(op.pos.x - ind_c.target_position.x) \
				+ abs(op.pos.y - ind_c.target_position.y)

	# ---- Assemble record ----------------------------------------------------
	_run_buffer.append({
		"run":              _current_run,
		"tick":             op._sim_tick,
		"op_id":            op.operative_id,
		"mission_type":     _mission_type,
		"res_role":         op.res_role,
		"weapon_type":      op.get_weapon_profile().get("weapon_type", "rifle"),
		"active_order":     op._active_order.get("type", ""),
		"state_before":     state_before,
		"state_after":      op.state,
		"pos_x":            op.pos.x,
		"pos_y":            op.pos.y,
		"obj_dist":         obj_dist,
		"ext_dist":         ext_dist,
		"path_len":         path_rem,
		"danger_cur":       snappedf(danger_cur, 0.001),
		"next_tile_danger": snappedf(next_d,     0.001),
		"confidence":       snappedf(op.confidence,        0.001),
		"known_guards_n":   op.known_guards.size(),
		"alerted_n":        alerted_n,
		"belief_tracked":   belief_tracked,
		"belief_spread":    snappedf(belief_spread, 0.001),
		"obj_complete":     1 if op.objective_complete else 0,
		"hp_frac":          snappedf(hp_frac, 0.001),
		"turns_elapsed":    op.turns_elapsed,
		"personality_risk": snappedf(op.personality_risk, 0.001),
		"alive_guards":     GameWorld.patrols.size(),
		# Hierarchy columns — three-level command context.
		"commander_objective":     op.commander_objective,
		"squad_objective":         op.squad_objective,
		"individual_objective":    ind_type,
		"ind_obj_priority":        ind_pri,
		"ind_obj_age":             ind_age,
		"ind_obj_score":           snappedf(ind_score,   0.01),
		"ind_obj_frac":            snappedf(ind_frac,    0.001),
		"ind_obj_distance":        ind_dist,
		"ind_obj_recent_progress": snappedf(ind_recent,  0.01),
		"ind_obj_failed_attempts": ind_failed,
		"ind_obj_reassignments":   ind_reassign,
		# Action parameters — log the param set active this tick.
		# Merged directly from ActionParamSet.to_dict() for compactness.
	}.merged(
		op.action_params.to_dict() if op.action_params != null
		else ActionParamSet.defaults().to_dict()
	))
	# Outcomes retroactively filled by end_run() — added separately so the
	# .merged() expression above stays readable.
	_run_buffer.back().merge({
		"result":          "",
		"turns_remaining": -1,
		"fail_reason":     "",
	})

## Call when a run concludes (success or failure).
## Retroactively fills in the outcome fields for every record in this run,
## then moves the run's records to the batch buffer ready for flushing.
func end_run(result: String, turns_total: int, fail_reason: String) -> void:
	var clean_result := "success" \
		if result == ResistanceOperativeAgent.STATE_SUCCESS else "failed"
	for rec in _run_buffer:
		rec["result"]          = clean_result
		rec["turns_remaining"] = turns_total - int(rec["turns_elapsed"])
		rec["fail_reason"]     = fail_reason
	_batch_buffer.append_array(_run_buffer)
	_run_buffer.clear()

# =============================================================================
# Dataset output
# =============================================================================

## Write all accumulated records to a timestamped CSV in user://datasets/.
## Returns the full path on success, "" on failure.
## Clears the batch buffer after writing.
func flush_dataset(label: String = "") -> String:
	if _batch_buffer.is_empty():
		return ""

	# Ensure output directory exists.
	var dir_path := ProjectSettings.globalize_path("res://datasets")
	DirAccess.make_dir_recursive_absolute(dir_path)

	# Build a timestamped filename.
	var dt     := Time.get_datetime_dict_from_system()
	var ts_str := "%04d%02d%02d_%02d%02d%02d" % [
		dt["year"], dt["month"], dt["day"],
		dt["hour"], dt["minute"], dt["second"]]
	var tag      := ("_" + label.replace(" ", "_")) if label != "" else ""
	var filename := "bulk%s_%s.csv" % [tag, ts_str]
	var path     := "%s/%s" % [dir_path, filename]

	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		push_error("SimDataLogger: cannot open output file: %s" % path)
		return ""

	# Header row.
	file.store_line(",".join(COLUMNS))

	# Data rows.
	for rec in _batch_buffer:
		var row: PackedStringArray = PackedStringArray()
		for col in COLUMNS:
			var val: Variant = rec.get(col, "")
			var sv: String   = str(val)
			# Minimal CSV quoting: wrap in quotes if the value contains comma or newline.
			if "," in sv or "\n" in sv or '"' in sv:
				sv = '"' + sv.replace('"', '""') + '"'
			row.append(sv)
		file.store_line(",".join(row))

	file.close()

	var n := _batch_buffer.size()
	_batch_buffer.clear()
	if _dropped > 0:
		push_warning("SimDataLogger: %d records dropped (MAX_RECORDS limit)" % _dropped)
	_dropped = 0
	print("SimDataLogger: wrote %d records → %s" % [n, path])
	return path

# =============================================================================
# Queries
# =============================================================================

## Total records buffered across the current run + all completed runs.
func record_count() -> int:
	return _batch_buffer.size() + _run_buffer.size()

## Number of records dropped due to the MAX_RECORDS cap.
func dropped_count() -> int:
	return _dropped
