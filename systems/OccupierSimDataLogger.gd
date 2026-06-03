class_name OccupierSimDataLogger
extends RefCounted

## Decision-point dataset logger for the occupier (guard) side of bulk simulation.
##
## Mirrors the structure of SimDataLogger but captures PatrolAgent feature vectors
## rather than ResistanceOperativeAgent ones.  Both loggers run in parallel during
## an ai_bulk session so the resulting CSVs can be used for adversarial training:
## the resistance model learns how to evade, the occupier model learns how to catch.
##
## Each record captures ONE guard for ONE tick:
##   • The full situational context (alert state, belief, cover, geometry, personality)
##   • The action the guard was executing BEFORE the tick ran (action_before)
##   • The action it selected AFTER (action_after) — the supervised training label
##   • Retroactive outcome filled at run end (guard_win / guard_loss / timeout)
##
## Workflow called by ResistanceMissionAIController (bulk mode only):
##   1. begin_run(run_id, mission_type)
##   2. capture_tick(patrol, sim_tick, action_before) — after each advance_tick()
##   3. end_run(result, turns_total, fail_reason)
##   4. flush_dataset(label) → path string

# ---------------------------------------------------------------------------
# Column definition — order matches the CSV column order.
# ---------------------------------------------------------------------------
const COLUMNS: Array = [
	# Identity & context
	"run", "tick", "tick_in_run", "guard_id", "mission_type", "guard_type", "rank", "group_id",
	"weapon_type",
	# Alert state machine
	"alert_tier", "alert_state", "suspicion",
	# Belief system (fused summary)
	"belief_conf", "belief_eff_conf", "belief_radius", "cleared_zones_n", "belief_active",
	# Observation recency — wall-clock ms since last confirmed visual (999999 if never)
	"last_saw_msec_ago",
	# Cover behaviour
	"in_cover", "is_peeking",
	# Tactical geometry relative to belief centre (Manhattan tiles, -1 if no active belief)
	"dist_to_belief",
	# Per-guard personality axes
	"pers_aggression", "pers_caution", "pers_alertness",
	# Force state
	"alive_guards_n",
	# Opposing-force state
	"operative_hp_frac",
	# Action transition — the core supervised signal
	"action_before", "action_after",
	# Active guard action parameters — supervised targets for guard parameter training
	"param_pursue_threshold",
	"param_sweep_conf_threshold",
	"param_sweep_score_weight",
	"param_pursue_score_weight",
	"param_investigate_score_weight",
	"param_return_score_weight",
	"param_commit_bonus",
	"param_sample_temperature",
	"param_objective_bias_scale",
	"param_off_post_return_scale",
	"param_cover_search_radius",
	"param_cover_distance_penalty",
	"param_cover_flank_bonus",
	"param_cover_range_bonus",
	"param_source",
	# Objective contract (from hierarchical command system; -1/empty if no contract)
	"objective_id", "objective_type", "objective_priority",
	"objective_age", "objective_score_so_far",
	"objective_completion_fraction", "objective_distance",
	"objective_recent_progress", "objective_failed_attempts",
	"objective_reassignments",
	# Retroactive outcome (filled by end_run)
	"outcome", "ticks_remaining", "op_result",
]

## Safety cap matching SimDataLogger's limit.
const MAX_RECORDS: int = 500_000

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

var _run_buffer:   Array = []
var _batch_buffer: Array = []

var _current_run:       int    = 0
var _run_start_sim_tick: int    = 0   # sim_tick at begin_run; used to compute tick_in_run
var _mission_type:      String = ""
var _dropped:           int    = 0

# =============================================================================
# Run lifecycle
# =============================================================================

## Call at the start of each bulk run, before the first tick.
## Pass the current GameWorld.sim_tick so tick_in_run values stay run-relative.
func begin_run(run_id: int, mission_type: String, start_sim_tick: int = 0) -> void:
	_current_run        = run_id
	_mission_type       = mission_type
	_run_start_sim_tick = start_sim_tick
	_run_buffer.clear()

## Call AFTER advance_tick() has returned for this simulation step.
##
## patrol       — the PatrolAgent to record
## sim_tick     — current GameWorld.sim_tick (post-advance)
## action_before — patrol.current_action captured BEFORE advance_tick() ran
func capture_tick(patrol: PatrolAgent, sim_tick: int, action_before: String) -> void:
	if _batch_buffer.size() + _run_buffer.size() >= MAX_RECORDS:
		_dropped += 1
		return

	var b := patrol.belief

	# ---- Belief summary --------------------------------------------------------
	var belief_conf:     float = snappedf(b.confidence,          0.001)
	var belief_eff_conf: float = snappedf(b.effective_confidence(), 0.001)
	var belief_radius:   float = snappedf(b.radius,              0.001)
	var cleared_n:       int   = b.cleared_zones.size()
	var belief_active:   int   = 1 if b.is_active() else 0

	# ---- Observation recency (ms since last visual contact) --------------------
	var now_ms:     int = Time.get_ticks_msec()
	var last_saw_ms: int = patrol.last_saw_player_msec
	var saw_ago:    int = (now_ms - last_saw_ms) if last_saw_ms > 0 else 999999

	# ---- Cover state -----------------------------------------------------------
	var in_cover: int = 0
	var is_peek:  int = 0
	if patrol._cover_target != Vector2i(-1, -1):
		# Guard has a cover position assigned; check if it is currently at it.
		if patrol.x == patrol._cover_target.x and patrol.y == patrol._cover_target.y:
			in_cover = 1
	if patrol._is_peeking:
		is_peek = 1

	# ---- Distance to believed operative position -------------------------------
	var dist_to_belief: int = -1
	if b.is_active():
		dist_to_belief = abs(patrol.x - roundi(b.pos.x)) \
					   + abs(patrol.y - roundi(b.pos.y))

	# ---- Personality -----------------------------------------------------------
	var p_agg:  float = snappedf(patrol.personality.get("aggression", 1.0), 0.001)
	var p_cau:  float = snappedf(patrol.personality.get("caution",    1.0), 0.001)
	var p_ale:  float = snappedf(patrol.personality.get("alertness",  1.0), 0.001)

	# ---- Active guard action parameters ----------------------------------------
	# These are logged as training targets for guard-side behavioral parameter models.
	# Use get_action_param() so missing/new keys fall back cleanly to defaults.
	var param_pursue_threshold: float = snappedf(patrol.get_action_param("pursue_threshold", 0.25), 0.001)
	var param_sweep_conf_threshold: float = snappedf(patrol.get_action_param("sweep_conf_threshold", 0.08), 0.001)
	var param_sweep_score_weight: float = snappedf(patrol.get_action_param("sweep_score_weight", 2.2), 0.001)
	var param_pursue_score_weight: float = snappedf(patrol.get_action_param("pursue_score_weight", 3.8), 0.001)
	var param_investigate_score_weight: float = snappedf(patrol.get_action_param("investigate_score_weight", 2.8), 0.001)
	var param_return_score_weight: float = snappedf(patrol.get_action_param("return_score_weight", 1.8), 0.001)
	var param_commit_bonus: float = snappedf(patrol.get_action_param("commit_bonus", 0.7), 0.001)
	var param_sample_temperature: float = snappedf(patrol.get_action_param("sample_temperature", 0.85), 0.001)
	var param_objective_bias_scale: float = snappedf(patrol.get_action_param("objective_bias_scale", 1.0), 0.001)
	var param_off_post_return_scale: float = snappedf(patrol.get_action_param("off_post_return_scale", 1.0), 0.001)
	var param_cover_search_radius: float = snappedf(patrol.get_action_param("cover_search_radius", 4.0), 0.001)
	var param_cover_distance_penalty: float = snappedf(patrol.get_action_param("cover_distance_penalty", 0.12), 0.001)
	var param_cover_flank_bonus: float = snappedf(patrol.get_action_param("cover_flank_bonus", 0.25), 0.001)
	var param_cover_range_bonus: float = snappedf(patrol.get_action_param("cover_range_bonus", 0.15), 0.001)
	var param_source: String = patrol.get_action_param_source()

	# ---- Opposing-force HP fraction --------------------------------------------
	var op_hp_frac: float = 1.0
	if GameWorld.player != null and GameWorld.player.max_hp > 0:
		op_hp_frac = snappedf(
			float(GameWorld.player.hp) / float(GameWorld.player.max_hp), 0.001)

	# ---- Assemble record -------------------------------------------------------
	var tick_in_run: int = sim_tick - _run_start_sim_tick

	# ---- Objective contract (from hierarchical command system) -----------------
	var obj_id:        int   = -1
	var obj_type:      String = ""
	var obj_pri:       int   = -1
	var obj_age:       int   = -1
	var obj_score:     float = 0.0
	var obj_frac:      float = 0.0
	var obj_dist:      int   = -1
	var obj_recent:    float = 0.0
	var obj_failed:    int   = 0
	var obj_reassign:  int   = 0
	var c := patrol.active_contract
	if c != null:
		obj_id      = c.contract_id
		obj_type    = c.objective_type
		obj_pri     = c.priority
		obj_age     = c.ticks_active
		obj_score   = snappedf(c.score_so_far, 0.01)
		obj_frac    = snappedf(c.completion_fraction(), 0.001)
		obj_recent  = snappedf(c.recent_progress(), 0.01)
		obj_failed  = c.failed_attempts
		obj_reassign = c.reassignments
		if c.target_position != Vector2i(-1, -1):
			obj_dist = abs(patrol.x - c.target_position.x) \
					 + abs(patrol.y - c.target_position.y)

	_run_buffer.append({
		"run":              _current_run,
		"tick":             sim_tick,
		"tick_in_run":      tick_in_run,
		"guard_id":         patrol.id,
		"mission_type":     _mission_type,
		"guard_type":       patrol.guard_type,
		"rank":             patrol.rank,
		"weapon_type":      patrol.get_weapon_profile().get("weapon_type", "rifle"),
		"group_id":         patrol.command_group_id,
		"alert_tier":       patrol.alert_tier,
		"alert_state":      patrol.alert_state,
		"suspicion":        snappedf(patrol.suspicion, 0.001),
		"belief_conf":      belief_conf,
		"belief_eff_conf":  belief_eff_conf,
		"belief_radius":    belief_radius,
		"cleared_zones_n":  cleared_n,
		"belief_active":    belief_active,
		"last_saw_msec_ago": saw_ago,
		"in_cover":         in_cover,
		"is_peeking":       is_peek,
		"dist_to_belief":   dist_to_belief,
		"pers_aggression":  p_agg,
		"pers_caution":     p_cau,
		"pers_alertness":   p_ale,
		"alive_guards_n":   GameWorld.alive_patrol_count(),
		"operative_hp_frac": op_hp_frac,
		"action_before":    action_before,
		"action_after":     patrol.current_action,
		"param_pursue_threshold":          param_pursue_threshold,
		"param_sweep_conf_threshold":      param_sweep_conf_threshold,
		"param_sweep_score_weight":        param_sweep_score_weight,
		"param_pursue_score_weight":       param_pursue_score_weight,
		"param_investigate_score_weight":  param_investigate_score_weight,
		"param_return_score_weight":       param_return_score_weight,
		"param_commit_bonus":              param_commit_bonus,
		"param_sample_temperature":        param_sample_temperature,
		"param_objective_bias_scale":      param_objective_bias_scale,
		"param_off_post_return_scale":     param_off_post_return_scale,
		"param_cover_search_radius":       param_cover_search_radius,
		"param_cover_distance_penalty":    param_cover_distance_penalty,
		"param_cover_flank_bonus":         param_cover_flank_bonus,
		"param_cover_range_bonus":         param_cover_range_bonus,
		"param_source":                    param_source,
		"objective_id":                  obj_id,
		"objective_type":               obj_type,
		"objective_priority":            obj_pri,
		"objective_age":                obj_age,
		"objective_score_so_far":       obj_score,
		"objective_completion_fraction": obj_frac,
		"objective_distance":           obj_dist,
		"objective_recent_progress":    obj_recent,
		"objective_failed_attempts":    obj_failed,
		"objective_reassignments":      obj_reassign,
		# Retroactive — filled by end_run():
		"outcome":          "",
		"ticks_remaining":  -1,
		"op_result":        "",
	})

## Call when a run concludes.
## Retroactively fills outcome fields and moves buffered records to the batch.
##
## result     — raw result string from the resistance operative
##              (ResistanceOperativeAgent.STATE_SUCCESS / STATE_FAILED)
## turns_total — operative.turns_elapsed at run end (used to compute ticks_remaining)
## fail_reason — empty string on success
func end_run(result: String, turns_total: int, fail_reason: String) -> void:
	# From the guard's perspective the outcome is inverted.
	var guard_outcome: String
	if fail_reason == "timeout":
		guard_outcome = "timeout"
	elif result == ResistanceOperativeAgent.STATE_SUCCESS:
		guard_outcome = "guard_loss"   # resistance escaped — guard failed to stop them
	else:
		guard_outcome = "guard_win"    # resistance was caught / killed

	for rec in _run_buffer:
		rec["outcome"]         = guard_outcome
		# ticks_remaining = how many ticks were left when this record was captured.
		# tick_in_run is relative to the run start, matching turns_total scale.
		rec["ticks_remaining"] = maxi(0, turns_total - int(rec["tick_in_run"]))
		rec["op_result"]       = fail_reason if fail_reason != "" else result

	_batch_buffer.append_array(_run_buffer)
	_run_buffer.clear()

# =============================================================================
# Dataset output
# =============================================================================

## Write all accumulated records to a timestamped CSV in the datasets directory.
## Returns the full path on success, "" on failure.
func flush_dataset(label: String = "") -> String:
	if _batch_buffer.is_empty():
		return ""

	var dir_path := ProjectSettings.globalize_path("res://datasets")
	DirAccess.make_dir_recursive_absolute(dir_path)

	var dt     := Time.get_datetime_dict_from_system()
	var ts_str := "%04d%02d%02d_%02d%02d%02d" % [
		dt["year"], dt["month"], dt["day"],
		dt["hour"], dt["minute"], dt["second"]]
	var tag      := ("_" + label.replace(" ", "_")) if label != "" else ""
	var filename := "guard%s_%s.csv" % [tag, ts_str]
	var path     := "%s/%s" % [dir_path, filename]

	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		push_error("OccupierSimDataLogger: cannot open output file: %s" % path)
		return ""

	file.store_line(",".join(COLUMNS))

	for rec in _batch_buffer:
		var row: PackedStringArray = PackedStringArray()
		for col in COLUMNS:
			var val: Variant = rec.get(col, "")
			var sv: String   = str(val)
			if "," in sv or "\n" in sv or '"' in sv:
				sv = '"' + sv.replace('"', '""') + '"'
			row.append(sv)
		file.store_line(",".join(row))

	file.close()

	var n := _batch_buffer.size()
	_batch_buffer.clear()
	if _dropped > 0:
		push_warning("OccupierSimDataLogger: %d records dropped (MAX_RECORDS limit)" % _dropped)
	_dropped = 0
	print("OccupierSimDataLogger: wrote %d records → %s" % [n, path])
	return path

# =============================================================================
# Queries
# =============================================================================

func record_count() -> int:
	return _batch_buffer.size() + _run_buffer.size()

func dropped_count() -> int:
	return _dropped
