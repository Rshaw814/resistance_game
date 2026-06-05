class_name ResistanceMissionAIController
extends Node

const _DebugSessionLogger = preload("res://systems/DebugSessionLogger.gd")

# ============================================================================
# Manages the AI simulation mode for the resistance operative.
#
# Modes:
#   "human"   — normal player control; controller is dormant
#   "ai_view" — operative plays in real-time; camera follows; debug overlay shown
#   "ai_bulk" — operative runs N attempts as fast as possible; results logged
#
# Toggle with I (view) / B (bulk) key bindings added in Main.gd.
#
# The operative directly sets GameWorld.player.x/y each tick so that all
# existing guard perception, noise, and mission logic works unmodified.
# ============================================================================

signal mode_changed(new_mode: String)
signal bulk_complete(results: Array)

# ---- Mode -------------------------------------------------------------------
var sim_mode: String = "human"

# ---- Proxy operative (single-op / bulk / ai_view modes) --------------------
# This operative writes directly to GameWorld.player (proxies_player = true)
# so the existing guard perception, noise, and mission logic work unmodified.
var operative: ResistanceOperativeAgent = null

# ---- Squad configuration ----------------------------------------------------
# num_squads controls how many squads of SQUAD_SIZE operatives run.
# Operative 0 (squad 0) is always the proxy (writes to GameWorld.player).
# Each squad has one squad leader and SQUAD_SIZE − 1 other operatives.
# Works in all three modes: human (J key), ai_view, and ai_bulk.
const SQUAD_SIZE: int = 4   # operatives per squad (fixed)
var num_squads: int = 1     # number of squads; N key cycles 1 → 2 → 3 → 1

# ---- Extra operatives (non-proxy squad members) -----------------------------
# Each has proxies_player = false and its own agent_state.
# In ai_view / human mode they also have an OperativeBody3D (_extra_bodies[i]).
# In ai_bulk mode the body slot is null — movement is tick-based teleportation.
# Guards do not yet perceive extra operatives (future work).
var _extra_operatives: Array = []   # Array[ResistanceOperativeAgent]
var _extra_bodies:     Array = []   # Array[OperativeBody3D|null]

# ---- Resistance command system ----------------------------------------------
# Manages roles, proximity intel sharing, and commander order issuance.
# Created fresh each time a new squad starts (_start_operative).
var res_cmd: ResistanceCommandSystem = null

# ---- Effects root (3D visuals from operative actions) -----------------------
var _effects_3d: Node3D = null

# ---- Bulk run state ---------------------------------------------------------
const BULK_TIMEOUT_TICKS_SMALL:  int = 280   # 48² single-biome maps
const BULK_TIMEOUT_TICKS_REGION: int = 560   # 192² region — longer nav + extraction
# Effective timeout selected at runtime based on world size.
var BULK_TIMEOUT_TICKS: int = 280
const TICKS_PER_FRAME_BULK: int = 12   # how fast bulk runs advance

var _bulk_target:       int        = 10
var _bulk_current:      int        = 0
var _bulk_results:      Array      = []
var _run_start_tick:    int        = 0
var _bulk_driving:      bool       = false   # true while _process is driving bulk ticks
var _bulk_mission_types: Dictionary = {}     # mission_type → count across all runs this batch

# ---- Dataset loggers --------------------------------------------------------
# All five are active only during ai_bulk runs; null in all other modes.
# _data_logger         — resistance operative features → bulk_*.csv
# _guard_logger        — occupier guard features       → guard_*.csv
# _cmd_logger          — resistance C2 decisions       → rcmd_*.csv + rsquad_*.csv
# _occupier_cmd_logger — occupier C2 decisions         → ecmd_*.csv + egroup_*.csv
# _mission_logger      — per-tick mission state        → mission_*.csv  (overtake only)
var _data_logger:          SimDataLogger             = null
var _guard_logger:         OccupierSimDataLogger      = null
var _cmd_logger:           ResistanceCommandLogger    = null
var _occupier_cmd_logger:  OccupierCommandLogger      = null
var _mission_logger:       MissionDataLogger          = null
var _debug_logger                                      = null   # DebugSessionLogger

# ---- Debug display ----------------------------------------------------------
var _debug_layer:  CanvasLayer
var _debug_labels: Array = []
const DEBUG_LINE_COUNT: int = 24   # 16 base + up to 8 squad/extra lines

# ---- Visual marker (ai_view only) -------------------------------------------
var _ai_marker: MeshInstance3D = null

# ---- Player3D reference (for realtime wish-dir injection) -------------------
var _player_3d: CharacterBody3D = null

func set_player_3d(p3d: CharacterBody3D) -> void:
	_player_3d = p3d

# =============================================================================
# Lifecycle
# =============================================================================

func _ready() -> void:
	_build_debug_ui()
	_update_debug_display()   # ensure layer is hidden on first frame (sim_mode == "human")
	_build_ai_marker()
	_build_effects_3d()
	SimulationRunner.post_tick.connect(_on_post_tick)
	GameWorld.world_generated.connect(_on_world_generated)
	GameWorld.prisoners_freed.connect(_on_prisoners_freed)

func _process(delta: float) -> void:
	# Realtime mode: push wish direction + crouching into the proxy body every frame.
	if sim_mode == "ai_view" and operative != null and _player_3d != null \
			and operative.realtime_mode:
		var op_state := operative.state

		# Crouch only while hiding — not during evasion (we need to sprint away).
		_player_3d.ai_crouching = (op_state == ResistanceOperativeAgent.STATE_HIDE)

		# Stop the body when: hiding, scanning, or observing before crossing open ground.
		var stop := op_state == ResistanceOperativeAgent.STATE_HIDE \
				 or op_state == ResistanceOperativeAgent.STATE_RECON \
				 or operative.is_move_paused()
		_player_3d.ai_wish_dir = Vector3.ZERO if stop \
			else operative.get_wish_dir_3d(_player_3d.global_position)

	# Extra operatives (non-proxy): drive their bodies and update cooldowns.
	for i in range(_extra_operatives.size()):
		var op   := _extra_operatives[i] as ResistanceOperativeAgent
		var body := _extra_bodies[i]     as OperativeBody3D
		if op == null or body == null:
			continue
		# Advance cooldowns in realtime mode (tick-based mode does it in tick()).
		op.update_cooldowns_realtime(delta)
		var op_state := op.state
		body.ai_crouching = (op_state == ResistanceOperativeAgent.STATE_HIDE)
		var stop := op_state == ResistanceOperativeAgent.STATE_HIDE \
				 or op_state == ResistanceOperativeAgent.STATE_RECON \
				 or op.is_move_paused()
		body.ai_wish_dir = Vector3.ZERO if stop \
			else op.get_wish_dir_3d(body.global_position)

	# Bulk mode: drive ticks directly from _process so runs complete quickly.
	if not _bulk_driving or sim_mode != "ai_bulk":
		return

	for _i in range(TICKS_PER_FRAME_BULK):
		if operative == null or _bulk_current >= _bulk_target:
			_bulk_driving = false
			return

		# A run ended last step — start the next one before ticking.
		if _run_needs_reset():
			_begin_next_run()
			return

		# Snapshot states BEFORE ticking so we can record the decision made.
		var _sb_proxy: String = operative.state
		var _sb_extras: Dictionary = {}
		for _eo in _extra_operatives:
			var _eop := _eo as ResistanceOperativeAgent
			_sb_extras[_eop.operative_id] = _eop.state

		# Snapshot guard actions before advance_tick() so the transition is captured.
		var _guard_actions_before: Dictionary = {}
		if _guard_logger != null:
			for _gp in GameWorld.patrols:
				var _pa := _gp as PatrolAgent
				_guard_actions_before[_pa.id] = _pa.current_action

		# Drive one full simulation step — tick all squad members together.
		GameWorld.advance_tick()
		var _bulk_world := GameWorld.world
		operative.tick(_bulk_world)
		for op_obj in _extra_operatives:
			(op_obj as ResistanceOperativeAgent).tick(_bulk_world)
		# Command system — proximity contacts and order issuance in bulk mode too.
		_tick_resistance_command()

		# Debug logger: lightweight per-tick behavioral sample.
		if _debug_logger != null:
			_debug_logger.record_tick(GameWorld, operative)

		# Record this tick's decision point for every operative.
		if _data_logger != null:
			_data_logger.capture_tick(operative, _bulk_world, _sb_proxy)
			for _eo in _extra_operatives:
				var _eop := _eo as ResistanceOperativeAgent
				var _sb: String = _sb_extras.get(_eop.operative_id, _eop.state)
				_data_logger.capture_tick(_eop, _bulk_world, _sb)

		# Record this tick's decision point for every alive guard.
		if _guard_logger != null:
			var _cur_tick: int = GameWorld.sim_tick
			for _gp in GameWorld.patrols:
				var _pa := _gp as PatrolAgent
				if _pa.hp > 0:
					var _ab: String = _guard_actions_before.get(_pa.id, _pa.current_action)
					_guard_logger.capture_tick(_pa, _cur_tick, _ab)

		# Record per-tick mission state.
		if _mission_logger != null:
			var _alive_g: int = 0
			for _gp2 in GameWorld.patrols:
				if (_gp2 as PatrolAgent).hp > 0:
					_alive_g += 1
			var _alive_r: int = 0
			if operative != null and operative.is_alive_state():
				_alive_r += 1
			for _eop2 in _extra_operatives:
				if (_eop2 as ResistanceOperativeAgent).is_alive_state():
					_alive_r += 1
			_mission_logger.capture_tick(
				GameWorld.sim_tick,
				GameWorld.mission_manager,
				GameWorld.readiness,
				_alive_g,
				_alive_r)

		# Check for run completion.
		if _run_finished():
			var result: String = operative.state
			if GameWorld.sim_tick - _run_start_tick > BULK_TIMEOUT_TICKS:
				if operative.fail_reason == "":
					operative.fail_reason = "timeout"
				result = ResistanceOperativeAgent.STATE_FAILED
			_end_run(result)

	_update_debug_display()

func _on_strategic_turn_debug(_turn: int) -> void:
	if sim_mode == "ai_bulk" and _debug_logger != null:
		_debug_logger.record_strategic_turn(GameWorld)

func _on_world_generated() -> void:
	# Extra operatives are cleared on world reset; their bodies are removed too.
	_clear_extra_operatives()
	if sim_mode == "human":
		return
	# Scale timeout to world size — the 192² region needs a larger nav budget.
	BULK_TIMEOUT_TICKS = BULK_TIMEOUT_TICKS_REGION \
		if GameWorld.world_archetype == "region" else BULK_TIMEOUT_TICKS_SMALL
	# Begin batch metadata on the very first world (after generate(), not reset_tactical).
	if sim_mode == "ai_bulk" and _debug_logger != null and _bulk_current == 0:
		_debug_logger.begin_batch(GameWorld)
	if sim_mode == "ai_bulk" and _debug_logger != null:
		_debug_logger.begin_episode(_bulk_current + 1)
	_start_operative()

func _on_post_tick(_tick: int) -> void:
	# Tick extra operatives in all non-bulk modes (they run alongside the player).
	if sim_mode != "ai_bulk":
		_tick_extra_operatives()

	# The proxy operative is only active in ai_view mode.
	if sim_mode != "ai_view" or operative == null:
		# Still run the command system for human mode (extra operatives may
		# be active alongside the human player).
		_tick_resistance_command()
		# In bulk mode _update_debug_display() is already called once per frame
		# from _process() — calling it here too means 12+ Label invalidations
		# and danger map scans per frame (once per tick).  Skip it in bulk mode.
		if sim_mode != "ai_bulk":
			_update_debug_display()
		return

	operative.tick(GameWorld.world)
	_process_operative_effects(operative)
	_update_marker()

	# Command system runs after all operatives have moved this tick.
	_tick_resistance_command()
	_update_debug_display()

	if _run_finished():
		var result: String = operative.state
		_print_run_result(_make_run_record(result))
		SimulationRunner.pause()
		# Halt the body but keep ai_controlled so the keyboard stays suppressed
		# until the user explicitly switches back (press I).
		if _player_3d != null and operative.realtime_mode:
			_player_3d.ai_wish_dir  = Vector3.ZERO
			_player_3d.ai_crouching = false
		GameWorld.log_event("[AI] Run complete: %s  (I to return to human)" % result.to_upper())

# =============================================================================
# Run management
# =============================================================================

func _start_operative() -> void:
	var world := GameWorld.world
	var realtime := (sim_mode == "ai_view")

	# Proxy operative — writes to GameWorld.player so guard perception works.
	operative               = ResistanceOperativeAgent.new()
	operative.operative_id  = 0
	operative.proxies_player = true
	operative.realtime_mode = realtime
	operative.initialize(world)
	_run_start_tick         = GameWorld.sim_tick
	_update_marker()

	# Spawn additional squad members (ops 1 … num_squads * SQUAD_SIZE − 1).
	var total_ops: int = num_squads * SQUAD_SIZE
	for i in range(1, total_ops):
		var start := _find_squad_start(i, world)
		_spawn_squad_member(i, start, realtime)

	# Initialise command structure — assigns roles, forms squads, sets up world model.
	# Squad 0 operative 0 (proxies_player = true) is the overall commander.
	res_cmd = ResistanceCommandSystem.new()
	var all_ops: Array = [operative]
	all_ops.append_array(_extra_operatives)
	res_cmd.initialize(all_ops, num_squads)

	# Apply training curriculum (overtake bulk only) — forces secondary-objective
	# scenarios so the dataset has enough diversity to train secondary strategies.
	if sim_mode == "ai_bulk" and GameWorld.mission_type == "overtake":
		_setup_curriculum()

	# Wire the persistent command logger so it accumulates across bulk runs.
	if sim_mode == "ai_bulk" and _cmd_logger != null:
		res_cmd.cmd_logger = _cmd_logger
		_cmd_logger.begin_run(_bulk_current + 1, GameWorld.mission_type)

	# Dataset loggers: start a fresh run buffer for each (bulk mode only).
	if sim_mode == "ai_bulk" and _data_logger != null:
		_data_logger.begin_run(_bulk_current + 1, GameWorld.mission_type)
	if sim_mode == "ai_bulk" and _guard_logger != null:
		_guard_logger.begin_run(_bulk_current + 1, GameWorld.mission_type,
			GameWorld.sim_tick)
	if sim_mode == "ai_bulk" and _occupier_cmd_logger != null:
		if GameWorld.enemy_cmd != null:
			GameWorld.enemy_cmd.occupier_cmd_logger = _occupier_cmd_logger
		_occupier_cmd_logger.begin_run(_bulk_current + 1, GameWorld.mission_type)
	if sim_mode == "ai_bulk" and _mission_logger != null:
		_mission_logger.begin_run(_bulk_current + 1, GameWorld.mission_type)

	# Exploration noise: randomise action_params for each operative so the
	# dataset captures varied param values across runs.  The run index is the
	# seed, giving reproducible but different param sets per run.
	# Only active in bulk mode — normal play uses defaults or learned model.
	if sim_mode == "ai_bulk":
		var run_seed := _bulk_current * 1000
		for op in all_ops:
			var rop := op as ResistanceOperativeAgent
			if rop != null and rop.action_params != null:
				rop.action_params.randomize_for_exploration(run_seed + rop.operative_id)
				rop._apply_action_params()

		# Guard-side exploration noise: randomise action_params on every guard so
		# the param_* columns in the guard CSV have variance across runs.
		# Without this all guard rows log identical defaults and train_guard_action_params.py
		# produces zero-variance trees.
		# Seed the global RNG at a run-specific offset so results are reproducible
		# and each run gets a distinct param distribution.  The 50000 offset keeps
		# guard seeds independent from operative seeds in the same run.
		seed(_bulk_current * 1000 + 50000)
		for gp in GameWorld.patrols:
			var pa := gp as PatrolAgent
			if pa != null:
				pa.randomize_action_params_for_exploration()

## Spawn one non-proxy squad member.
## realtime=true  → OperativeBody3D physics body (ai_view / human mode).
## realtime=false → tick-based teleport only, no body (ai_bulk mode).
func _spawn_squad_member(op_id: int, start_pos: Vector2i, realtime: bool) -> ResistanceOperativeAgent:
	var world := GameWorld.world
	var op := ResistanceOperativeAgent.new()
	op.operative_id   = op_id
	op.proxies_player = false
	op.realtime_mode  = realtime
	op.initialize(world, start_pos)
	GameWorld.register_operative(op)
	_extra_operatives.append(op)

	if realtime:
		var body := OperativeBody3D.new()
		body.operative_id = op_id
		var ts := Constants.TILE_SIZE
		get_tree().root.add_child(body)
		body.global_position = Vector3(
			float(start_pos.x) * ts + ts * 0.5,
			0.0,
			float(start_pos.y) * ts + ts * 0.5)
		_extra_bodies.append(body)
		body.grid_moved.connect(func(gx: int, gy: int) -> void:
			op.agent_state.x = gx
			op.agent_state.y = gy
			NoiseSystem.emit(gx, gy, "move", GameWorld.world, GameWorld.patrols))
	else:
		_extra_bodies.append(null)   # no body in bulk/tick mode

	return op

## Find the idx-th (1-based) distinct passable tile near the player start.
## Used to spread squad members so they don't all start on the same tile.
func _find_squad_start(idx: int, world: Array) -> Vector2i:
	if world.is_empty():
		return Vector2i(2, 2)
	var base := Vector2i(GameWorld.player.x, GameWorld.player.y)
	var found: int = 0
	for radius in range(1, 10):
		for dx in range(-radius, radius + 1):
			for dy in range(-radius, radius + 1):
				if abs(dx) != radius and abs(dy) != radius:
					continue   # only the outermost ring
				var tx := clampi(base.x + dx, 0, GameWorld.width - 1)
				var ty := clampi(base.y + dy, 0, GameWorld.height - 1)
				if (world[ty] as Array).size() > tx:
					if ((world[ty] as Array)[tx] as Tile).is_passable():
						found += 1
						if found == idx:
							return Vector2i(tx, ty)
	return base   # fallback: same tile as player

var _run_ended: bool = false   # flag set when a run has concluded

func _run_finished() -> bool:
	if operative == null:
		return false
	return operative.state in [
		ResistanceOperativeAgent.STATE_SUCCESS,
		ResistanceOperativeAgent.STATE_FAILED,
	]

func _run_needs_reset() -> bool:
	return _run_ended

func _end_run(result: String) -> void:
	var record := _make_run_record(result)
	_bulk_results.append(record)
	_print_run_result(record)
	if _debug_logger != null:
		_debug_logger.end_episode(GameWorld, result, operative)

	# Log run outcome into dataset (fills retroactive fields for all buffered ticks).
	if _data_logger != null and operative != null:
		_data_logger.end_run(result, operative.turns_elapsed, operative.fail_reason)
	if _guard_logger != null and operative != null:
		_guard_logger.end_run(result, operative.turns_elapsed, operative.fail_reason)
	if _cmd_logger != null:
		var cmd_outcome := "success" \
			if result == ResistanceOperativeAgent.STATE_SUCCESS else "failed"
		var final_tick: int = operative.turns_elapsed if operative != null else -1
		# Build list of completed strategy strings so the logger can mark
		# each squad row's objective_completed correctly (not just on full success).
		var _obj_to_strat: Dictionary = {
			MissionObjective.TYPE_CAPTURE_COMMAND:  ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND,
			MissionObjective.TYPE_RESCUE_PRISONERS: ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS,
			MissionObjective.TYPE_DESTROY_BARRACKS: ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS,
			MissionObjective.TYPE_SABOTAGE_ARMORY:  ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY,
			MissionObjective.TYPE_CAPTURE_ARMORY:   ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY,
		}
		var completed_strats: Array = []
		if GameWorld.mission_manager != null:
			for obj_obj in GameWorld.mission_manager.objectives:
				var mobj := obj_obj as MissionObjective
				if mobj != null and mobj.completed:
					var strat: String = String(_obj_to_strat.get(mobj.objective_type, ""))
					if strat != "":
						completed_strats.append(strat)
		_cmd_logger.end_run(cmd_outcome, final_tick, completed_strats)

	if _occupier_cmd_logger != null:
		# Occupier outcome is the inverse of resistance result.
		var occ_outcome: String
		match result:
			ResistanceOperativeAgent.STATE_SUCCESS: occ_outcome = "guard_loss"
			ResistanceOperativeAgent.STATE_FAILED:  occ_outcome = "guard_win"
			_:                                      occ_outcome = "timeout"
		_occupier_cmd_logger.end_run(occ_outcome)

	if _mission_logger != null:
		var mission_result := "success" \
			if result == ResistanceOperativeAgent.STATE_SUCCESS else "failed"
		_mission_logger.end_run(mission_result)

	# Track mission-type diversity across this batch (for filename tag).
	var mt: String = GameWorld.mission_type
	_bulk_mission_types[mt] = int(_bulk_mission_types.get(mt, 0)) + 1

	_bulk_current += 1
	_run_ended = true

	if _bulk_current >= _bulk_target:
		_finish_bulk()
		_bulk_driving = false

func _begin_next_run() -> void:
	_run_ended = false
	# Reuse the existing world map — only reset tactical state (patrols, civilians,
	# player, mission, campaign systems). Drops per-episode overhead from ~52 s to
	# < 1 s on the 192² region. A full generate() is only called at the START of
	# each bulk batch (in set_mode("ai_bulk")), so every new batch gets a fresh map.
	GameWorld.reset_tactical()
	# reset_tactical() emits world_generated → _start_operative automatically

func _finish_bulk() -> void:
	_print_bulk_summary()

	# Write dataset CSVs and report paths.
	# Use "mixed" when the batch contained more than one mission type.
	var mission_tag: String
	if _bulk_mission_types.size() == 1:
		mission_tag = String(_bulk_mission_types.keys()[0])
	else:
		mission_tag = "mixed"
	var label := "%s_n%d_sq%d" % [mission_tag, _bulk_target, num_squads * SQUAD_SIZE]

	if _data_logger != null:
		var n_records := _data_logger.record_count()
		var out_path  := _data_logger.flush_dataset(label)
		if out_path != "":
			print("Dataset saved → %s" % out_path)
			GameWorld.log_event("[DATA] Dataset → %s  (%d records)" % [
				out_path.get_file(), n_records])
		_data_logger = null

	if _guard_logger != null:
		var n_guard   := _guard_logger.record_count()
		var out_guard := _guard_logger.flush_dataset(label)
		if out_guard != "":
			print("Guard dataset saved → %s" % out_guard)
			GameWorld.log_event("[DATA] Guard dataset → %s  (%d records)" % [
				out_guard.get_file(), n_guard])
		_guard_logger = null

	if _cmd_logger != null:
		var cmd_paths := _cmd_logger.flush_all(label)
		for p in cmd_paths:
			if p != "":
				print("Cmd dataset → %s" % p)
				GameWorld.log_event("[DATA] Cmd dataset → %s" % p.get_file())
		_cmd_logger = null

	if _occupier_cmd_logger != null:
		var occ_paths := _occupier_cmd_logger.flush_all(label)
		for p in occ_paths:
			if p != "":
				print("Occupier cmd dataset → %s" % p)
				GameWorld.log_event("[DATA] Occupier cmd → %s  (%d/%d records)" % [
					p.get_file(),
					_occupier_cmd_logger.ecmd_record_count(),
					_occupier_cmd_logger.egroup_record_count()])
		_occupier_cmd_logger = null

	if _mission_logger != null:
		var n_mission   := _mission_logger.record_count()
		var out_mission := _mission_logger.flush_dataset(label)
		if out_mission != "":
			print("Mission dataset saved → %s" % out_mission)
			GameWorld.log_event("[DATA] Mission dataset → %s  (%d records)" % [
				out_mission.get_file(), n_mission])
		_mission_logger = null

	# Debug session log — compact JSON (behaviors, world usage, anomalies).
	if _debug_logger != null:
		var debug_path: String = _debug_logger.flush(label)
		if debug_path != "":
			print("Debug log → %s" % debug_path)
			GameWorld.log_event("[DEBUG] Session log → %s" % debug_path.get_file())
		_debug_logger = null
		if GameWorld.strategic_turn.is_connected(_on_strategic_turn_debug):
			GameWorld.strategic_turn.disconnect(_on_strategic_turn_debug)

	bulk_complete.emit(_bulk_results)
	_bulk_driving = false
	sim_mode      = "human"
	mode_changed.emit("human")
	_update_debug_display()

func _make_run_record(result: String) -> Dictionary:
	var stats := operative.get_stats() if operative != null else {}
	return {
		"run":                  _bulk_current + 1,
		"mission_type":         GameWorld.mission_type,
		"result":               result,
		"fail_reason":          stats.get("fail_reason", ""),
		"turns_elapsed":        stats.get("turns_elapsed", 0),
		"objective_complete":   stats.get("objective_complete", false),
		"times_seen":           stats.get("times_seen", 0),
		"times_hid":            stats.get("times_hid", 0),
		"route_length":         stats.get("route_length", 0),
		"final_state":          stats.get("state", "unknown"),
		"takedowns_attempted":  stats.get("takedowns_attempted", 0),
		"takedowns_succeeded":  stats.get("takedowns_succeeded", 0),
		"path_replans":         stats.get("path_replans", 0),
		"guard_contacts_close": stats.get("guard_contacts_close", 0),
		"peak_danger":          stats.get("peak_danger", 0.0),
		"states_visited":       stats.get("states_visited", {}),
		"decisions":            stats.get("decisions", []),
		"personality_risk":     stats.get("personality_risk", 1.0),
	}

# =============================================================================
# Public API
# =============================================================================

func set_mode(new_mode: String) -> void:
	sim_mode = new_mode
	_update_marker()
	mode_changed.emit(new_mode)

	if new_mode == "human":
		_bulk_driving = false
		# Flush any partial datasets if we interrupted a bulk run manually.
		if _data_logger != null:
			if _data_logger.record_count() > 0:
				var out_path := _data_logger.flush_dataset("interrupted")
				if out_path != "":
					print("Dataset (interrupted) saved → %s" % out_path)
			_data_logger = null
		if _guard_logger != null:
			if _guard_logger.record_count() > 0:
				var out_guard := _guard_logger.flush_dataset("interrupted")
				if out_guard != "":
					print("Guard dataset (interrupted) saved → %s" % out_guard)
			_guard_logger = null
		if _cmd_logger != null:
			var cmd_paths := _cmd_logger.flush_all("interrupted")
			for p in cmd_paths:
				if p != "":
					print("Cmd dataset (interrupted) → %s" % p)
			_cmd_logger = null
		if _occupier_cmd_logger != null:
			var occ_paths := _occupier_cmd_logger.flush_all("interrupted")
			for p in occ_paths:
				if p != "":
					print("Occupier cmd dataset (interrupted) → %s" % p)
			_occupier_cmd_logger = null
		if _mission_logger != null:
			if _mission_logger.record_count() > 0:
				var out_miss := _mission_logger.flush_dataset("interrupted")
				if out_miss != "":
					print("Mission dataset (interrupted) saved → %s" % out_miss)
			_mission_logger = null
		# Release physics body back to keyboard control.
		if _player_3d != null:
			_player_3d.ai_controlled = false
			_player_3d.ai_wish_dir   = Vector3.ZERO
			_player_3d.ai_crouching  = false
		# Extra operatives are not cleared here — they persist until world reset
		# or an explicit remove_all_extra_operatives() call.
		SimulationRunner.unpause()
		_update_debug_display()
		return

	# Start a single operative for view mode (realtime physics).
	if new_mode == "ai_view":
		if _player_3d != null:
			_player_3d.ai_controlled = true
		GameWorld.generate()
		SimulationRunner.unpause()
		return

	# Bulk mode: pause the sim-runner timer; _process drives ticks instead.
	# Player3D physics is not involved — keep ai_controlled false so the body
	# doesn't fight the tick-based teleport that _sync_player_pos() does.
	if new_mode == "ai_bulk":
		if _player_3d != null:
			_player_3d.ai_controlled = false
			_player_3d.ai_wish_dir   = Vector3.ZERO
		SimulationRunner.pause()
		_bulk_current       = 0
		_bulk_results.clear()
		_bulk_mission_types.clear()
		_run_ended    = false
		# Fresh dataset loggers for this batch (resistance + occupier + C2 + mission).
		_data_logger          = SimDataLogger.new()
		_guard_logger         = OccupierSimDataLogger.new()
		_cmd_logger           = ResistanceCommandLogger.new()
		_occupier_cmd_logger  = OccupierCommandLogger.new()
		_mission_logger       = MissionDataLogger.new()
		# Debug logger: compact JSON summary (world usage, behaviors, anomalies).
		_debug_logger = _DebugSessionLogger.new()
		if not GameWorld.strategic_turn.is_connected(_on_strategic_turn_debug):
			GameWorld.strategic_turn.connect(_on_strategic_turn_debug)
		GameWorld.generate()   # first run — also calls _debug_logger.begin_batch below
		_bulk_driving = true

## Set how many squads of SQUAD_SIZE operatives run in the next session.
## 1 = one squad of 4 (default).  2 = two squads of 4, etc.  Maximum 3.
func set_num_squads(n: int) -> void:
	num_squads = clampi(n, 1, 3)

## Start a bulk simulation.  num_squads_override overrides num_squads for this run.
func start_bulk(n: int = 10, num_squads_override: int = -1) -> void:
	if num_squads_override > 0:
		num_squads = clampi(num_squads_override, 1, 3)
	_bulk_target = n
	set_mode("ai_bulk")


## Start a bulk simulation locked to the overtake mission type.
## Every run will generate an OvertakeCommandCenter mission and emit mission_*.csv.
func start_overtake_bulk(n: int = 10, num_squads_override: int = -1) -> void:
	GameWorld.mission_type_override = "overtake"
	start_bulk(n, num_squads_override)

func get_operative_pos() -> Vector2i:
	if operative == null:
		return Vector2i(-1, -1)
	return operative.pos

# Returns true if Main.gd should suppress mission-complete/player-died overlays.
func is_suppressing_ui() -> bool:
	return sim_mode == "ai_bulk"

# =============================================================================
# Multi-operative API
# =============================================================================

## Spawn an additional AI operative alongside the player (or existing operative).
## The extra operative is non-proxy (has its own state) and gets a 3D body.
## Returns the operative so the caller can configure it further.
##
##   start_pos  — grid tile to spawn at.  Defaults to near the player.
##   op_id      — unique ID for this operative (drives body colour).
func add_operative(start_pos: Vector2i = Vector2i(-1, -1), op_id: int = -1) -> ResistanceOperativeAgent:
	var world := GameWorld.world
	if world.is_empty():
		return null

	# Assign a unique ID if not provided.
	if op_id < 0:
		op_id = _extra_operatives.size() + 1

	# Default start position: adjacent to the player.
	if start_pos == Vector2i(-1, -1):
		var px := GameWorld.player.x
		var py := GameWorld.player.y
		# Try tiles to the right, below, left, above in order.
		for cand in [Vector2i(px + 1, py), Vector2i(px, py + 1),
					 Vector2i(px - 1, py), Vector2i(px, py - 1)]:
			if cand.x >= 0 and cand.x < GameWorld.width \
					and cand.y >= 0 and cand.y < GameWorld.height \
					and (world[cand.y] as Array)[cand.x] is Tile \
					and ((world[cand.y] as Array)[cand.x] as Tile).is_passable():
				start_pos = cand
				break
		if start_pos == Vector2i(-1, -1):
			start_pos = Vector2i(GameWorld.player.x, GameWorld.player.y)

	# Create agent.
	var op             := ResistanceOperativeAgent.new()
	op.operative_id    = op_id
	op.proxies_player  = false
	op.realtime_mode   = true   # extra operatives always use real-time physics
	op.initialize(world, start_pos)
	GameWorld.register_operative(op)
	_extra_operatives.append(op)

	# Create 3D body.
	var body               := OperativeBody3D.new()
	body.operative_id       = op_id
	var ts                  := Constants.TILE_SIZE
	get_tree().root.add_child(body)
	body.global_position    = Vector3(
		float(start_pos.x) * ts + ts * 0.5,
		0.0,
		float(start_pos.y) * ts + ts * 0.5)
	_extra_bodies.append(body)

	# Wire grid_moved so the agent knows its grid position.
	body.grid_moved.connect(func(gx: int, gy: int) -> void:
		op.agent_state.x = gx
		op.agent_state.y = gy
		NoiseSystem.emit(gx, gy, "move", GameWorld.world, GameWorld.patrols)
	)

	GameWorld.log_event("[AI] Extra operative %d spawned at (%d,%d)." % [
		op_id, start_pos.x, start_pos.y])
	return op

## Called when prisoners are freed — spawn them as active resistance fighters.
func _on_prisoners_freed(count: int, spawn_pos: Vector2i) -> void:
	if operative == null:
		return   # no active run
	var world := GameWorld.world
	if world.is_empty():
		return
	var realtime: bool = (sim_mode == "ai_view" or sim_mode == "human")
	for i in range(count):
		var op_id: int = _extra_operatives.size() + 1
		var actual_pos: Vector2i = _find_passable_near_pos(spawn_pos, i, world)
		var op := _spawn_squad_member(op_id, actual_pos, realtime)
		if op != null:
			op.res_role = "fighter"   # distinguishes freed prisoners in the debug overlay
	GameWorld.log_event("[AI] %d prisoner fighters spawned near (%d,%d)." % [
		count, spawn_pos.x, spawn_pos.y])

## Find the idx-th (0-based) passable tile near a given position.
## Used to spread spawned prisoner fighters so they don't overlap.
func _find_passable_near_pos(base: Vector2i, idx: int, world: Array) -> Vector2i:
	if world.is_empty():
		return base
	var found: int = 0
	for radius in range(0, 12):
		for dx in range(-radius, radius + 1):
			for dy in range(-radius, radius + 1):
				if abs(dx) != radius and abs(dy) != radius:
					continue   # only the outermost ring
				var tx := clampi(base.x + dx, 0, GameWorld.width - 1)
				var ty := clampi(base.y + dy, 0, GameWorld.height - 1)
				if (world[ty] as Array).size() > tx:
					if ((world[ty] as Array)[tx] as Tile).is_passable():
						if found == idx:
							return Vector2i(tx, ty)
						found += 1
	return base   # fallback: same tile

## Remove all extra operatives and their bodies.
func remove_all_extra_operatives() -> void:
	_clear_extra_operatives()

func _clear_extra_operatives() -> void:
	for body in _extra_bodies:
		if body != null and is_instance_valid(body):
			body.queue_free()
	_extra_bodies.clear()
	for op in _extra_operatives:
		if op != null:
			GameWorld.unregister_operative(op)
	_extra_operatives.clear()
	res_cmd = null

## Roll a training curriculum die and set squad strategy overrides on res_cmd.
## Called once per overtake bulk run immediately after res_cmd.initialize().
##
## Distribution:
##   60% — normal  (AI chooses freely; generates majority assault data)
##   20% — forced_secondary  (all squads chase a random secondary objective)
##   20% — mixed_split  (sq0=assault, sq1=secondary, sq2=recon if ≥3 squads)
##
## Overrides are stored in res_cmd.curriculum_squads and automatically cleared
## when the primary objective completes, so extraction plays out naturally.
func _setup_curriculum() -> void:
	if res_cmd == null:
		return
	var mm := GameWorld.mission_manager
	if mm == null:
		return

	# Build list of secondary strategy strings that actually exist in this mission.
	var sec_map: Dictionary = {
		MissionObjective.TYPE_RESCUE_PRISONERS: ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS,
		MissionObjective.TYPE_DESTROY_BARRACKS: ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS,
		MissionObjective.TYPE_SABOTAGE_ARMORY:  ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY,
		MissionObjective.TYPE_CAPTURE_ARMORY:   ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY,
	}
	var available: Array = []
	for obj_type in sec_map:
		if mm.get_objective(obj_type) != null:
			available.append(sec_map[obj_type])

	if available.is_empty():
		return   # no secondaries in this map — always normal

	var roll := randf()

	if roll < 0.60:
		# 60% normal — no overrides, AI chooses freely.
		return

	var chosen: String = available[randi() % available.size()]

	if roll < 0.80 or num_squads < 2:
		# 20% forced secondary — every squad targets the same secondary.
		# Also used as a fallback when only 1 squad is active.
		for sq_idx in num_squads:
			res_cmd.curriculum_squads[sq_idx] = chosen
		GameWorld.log_event("[TRAIN] Curriculum: forced_secondary → %s" % chosen)

	else:
		# 20% mixed split:
		# All objectives have equal priority, so distribute any combination
		# of objectives across squads without hard-coding command center first.
		var all_objectives: Array = available.duplicate()
		all_objectives.append(ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND)
		all_objectives.shuffle()
		var split_parts: Array = []
		for sq_idx in num_squads:
			var strat: String
			if sq_idx < all_objectives.size():
				strat = String(all_objectives[sq_idx])
			else:
				strat = ResistanceObjectiveContract.STRAT_RECON_SECTOR
			res_cmd.curriculum_squads[sq_idx] = strat
			split_parts.append("sq%d=%s" % [sq_idx, strat])
		GameWorld.log_event("[TRAIN] Curriculum: mixed_split → %s" % "  ".join(split_parts))


## Run one tick of the resistance command system (intel sharing + order issuance).
## Called after all operatives have moved so positions are up-to-date.
func _tick_resistance_command() -> void:
	if res_cmd == null:
		return
	var all_ops: Array = []
	if operative != null:
		all_ops.append(operative)
	all_ops.append_array(_extra_operatives)
	if all_ops.size() < 2:
		return   # nothing to coordinate with a solo operative
	var world := GameWorld.world
	if world.is_empty():
		return
	var cmd_msgs := res_cmd.tick(all_ops, world, GameWorld.sim_tick)
	for msg in cmd_msgs:
		GameWorld.log_event("[CMD] " + msg)

## Tick all extra operatives and render their pending effects.
func _tick_extra_operatives() -> void:
	var world := GameWorld.world
	if world.is_empty():
		return
	for i in range(_extra_operatives.size()):
		var op := _extra_operatives[i] as ResistanceOperativeAgent
		if op == null:
			continue
		op.tick(world)
		_process_operative_effects(op)

## Drain pending_effects from an operative and spawn the corresponding 3D visuals.
func _process_operative_effects(op: ResistanceOperativeAgent) -> void:
	for effect in op.pending_effects:
		var etype: String = effect.get("type", "")
		match etype:
			"tracer":
				_spawn_op_tracer(effect["from"], effect["to"])
			"rock_arc":
				_spawn_op_rock_arc(effect["from"], effect["to"],
					int(effect["land_x"]), int(effect["land_y"]))
			"noise_ring":
				_spawn_op_noise_ring(int(effect["x"]), int(effect["y"]),
					String(effect.get("noise_key", "loud")))
	# pending_effects is cleared at the start of the next tick(); nothing to do here.

# =============================================================================
# Debug display (CanvasLayer drawn over everything else)
# =============================================================================

func _build_debug_ui() -> void:
	_debug_layer         = CanvasLayer.new()
	_debug_layer.layer   = 25
	_debug_layer.visible = false   # hidden until a non-human sim_mode is active
	add_child(_debug_layer)

	for i in range(DEBUG_LINE_COUNT):
		var lbl := Label.new()
		lbl.position    = Vector2(8.0, float(i) * 16.0 + 6.0)
		lbl.size        = Vector2(420.0, 16.0)
		lbl.add_theme_font_size_override("font_size", 11)
		lbl.add_theme_color_override("font_color", Color(0.30, 1.0, 0.55, 0.92))
		lbl.mouse_filter = Control.MOUSE_FILTER_IGNORE
		_debug_layer.add_child(lbl)
		_debug_labels.append(lbl)

func _update_debug_display() -> void:
	var show := (sim_mode != "human")
	_debug_layer.visible = show
	# Don't rebuild lines in bulk mode — the overlay is visible but the overhead
	# of _build_debug_lines() (danger scan, string formatting) per frame is fine;
	# it's the per-TICK calls we eliminated above.  If the overlay is hidden entirely,
	# skip the build entirely.
	if not show:
		return
	var lines := _build_debug_lines()
	for i in range(DEBUG_LINE_COUNT):
		var lbl := _debug_labels[i] as Label
		lbl.text    = lines[i] if i < lines.size() else ""

func _build_debug_lines() -> Array:
	var lines: Array = []
	if sim_mode == "human" or operative == null:
		lines.append("[AI] Mode: human  (N=squads:%d×4=%dops  I=view  B=bulk  Y=overtake  J=add_op)" % [
			num_squads, num_squads * SQUAD_SIZE])
		return lines

	var squad_str := "  sq:%d×4=%d" % [num_squads, num_squads * SQUAD_SIZE] if num_squads > 1 \
		else "  squad:4"
	lines.append("[AI] Mode: %s%s%s" % [
		sim_mode,
		"  run %d/%d" % [_bulk_current + 1, _bulk_target] if sim_mode == "ai_bulk" else "",
		squad_str])
	var risk_label: String = "bold" if operative.personality_risk > 1.1 \
		else ("cautious" if operative.personality_risk < 0.9 else "balanced")
	var conf_label: String = "low" if operative.confidence < 0.35 \
		else ("mid" if operative.confidence < 0.65 else "high")
	var role_str: String = operative.res_role if res_cmd != null else "solo"
	lines.append("[AI] State: %-18s  Turn:%d  risk:%.2f(%s)  role:%s" % [
		operative.state, operative.turns_elapsed,
		operative.personality_risk, risk_label, role_str])
	var sh_intel: int = operative.res_knowledge.tracked_guard_count() \
		if operative.res_knowledge != null else 0
	lines.append("[AI] Confidence: %.2f(%s)  Scans:%d  Pause:%d  IntelMap:%d" % [
		operative.confidence, conf_label,
		operative._recon_scans_done, operative._move_pause, sh_intel])

	var obj_str  := "access(%d,%d) world(%d,%d)" % [
		operative.objective_pos.x,        operative.objective_pos.y,
		operative.objective_world_tile.x,  operative.objective_world_tile.y] \
		if operative.objective_pos != Vector2i(-1, -1) else "none"
	var ext_str  := "(%d,%d)" % [operative.extraction_pos.x, operative.extraction_pos.y] \
		if operative.extraction_pos != Vector2i(-1, -1) else "none"
	lines.append("[AI] Pos:(%d,%d)  Obj:%s" % [
		operative.pos.x, operative.pos.y, obj_str])
	lines.append("[AI] Ext:%s  r=%d" % [ext_str, GameWorld.objective_interaction_radius])
	lines.append("[AI] ObjDone:%-5s  MissionState:%s" % [
		str(operative.objective_complete), GameWorld.mission_state])

	var cur_d: float = 0.0
	if operative.danger != null:
		cur_d = operative.danger.danger_at(
			operative.pos.x, operative.pos.y,
			GameWorld.world, operative.known_guards)
	lines.append("[AI] Danger:%.2f  KnownGuards:%d  PathSteps:%d" % [
		cur_d, operative.known_guards.size(),
		maxi(0, operative.path.size() - operative._path_step)])
	# Known guard sources for quick debugging.
	var guard_summary := ""
	for entry in operative.known_guards:
		var src_char := "S" if entry.get("source","") == "sight" \
			else ("A" if entry.get("source","") == "alert_shout" else "F")
		guard_summary += "G%d(%s)[%s] " % [entry["id"], entry["alert"].left(3), src_char]

	lines.append("[AI] Seen:%d  Hid:%d  Route:%d  Close:%d  Danger:%.1f" % [
		operative.times_seen, operative.times_hid,
		operative.route_length, operative.guard_contacts_close, operative.peak_danger])
	lines.append("[AI] Guards: %s" % (guard_summary if guard_summary != "" else "none"))
	lines.append("[AI] Takedowns: %d/%d  PathReplans:%d  PathFails:%d" % [
		operative.takedowns_succeeded, operative.takedowns_attempted,
		operative.path_replans, operative._path_fail_count])

	# Reduce decision lines when squad members are present to keep total within budget.
	var max_decisions: int = maxi(1, 4 - _extra_operatives.size())
	lines.append("--- decisions (Op0) ---")
	for dec in operative.get_recent_decisions(max_decisions):
		lines.append("  " + dec)

	if sim_mode == "ai_bulk" and not _bulk_results.is_empty():
		var last := _bulk_results.back() as Dictionary
		lines.append("Last: %s  turns:%d  seen:%d" % [
			last["result"], last["turns_elapsed"], last["times_seen"]])
	if sim_mode == "ai_bulk" and _data_logger != null:
		var dropped_str := ("  drop:%d" % _data_logger.dropped_count()) \
			if _data_logger.dropped_count() > 0 else ""
		var guard_str := ""
		if _guard_logger != null:
			guard_str = "  guard:%d" % _guard_logger.record_count()
		var mission_str := ""
		if _mission_logger != null:
			mission_str = "  mission:%d" % _mission_logger.record_count()
		var types_str := ""
		if _bulk_mission_types.size() > 0:
			types_str = "  [%s]" % ",".join(Array(_bulk_mission_types.keys()))
		lines.append("[DATA] op:%d%s%s%s%s" % [
			_data_logger.record_count(), guard_str, mission_str, dropped_str, types_str])

	# Squad member summary — one compact line per extra operative.
	if not _extra_operatives.is_empty():
		lines.append("--- squad (cmd system: %s) ---" % ("ON" if res_cmd != null else "OFF"))
		for op_obj in _extra_operatives:
			var op := op_obj as ResistanceOperativeAgent
			if op == null:
				continue
			var extra_d: float = 0.0
			if op.danger != null and not GameWorld.world.is_empty():
				extra_d = op.danger.danger_at(op.pos.x, op.pos.y, GameWorld.world, op.known_guards)
			var op_st  := op.agent_state
			var hp_str := ("%d/%d" % [op_st.hp, op_st.max_hp]) if op_st != null else "?"
			var ord_str: String = String(op._active_order.get("type", "—")).left(8)
			var intel_n := op.res_knowledge.tracked_guard_count() \
				if op.res_knowledge != null else 0
			lines.append("[Op%d|%s] %s  (%d,%d)  HP:%s  d:%.1f  G:%d  I:%d  ord:%s" % [
				op.operative_id,
				op.res_role.left(4),
				_abbrev_state(op.state).left(8),
				op.pos.x, op.pos.y,
				hp_str,
				extra_d,
				op.known_guards.size(),
				intel_n,
				ord_str])

	return lines

# =============================================================================
# Effects root node
# =============================================================================

func _build_effects_3d() -> void:
	_effects_3d      = Node3D.new()
	_effects_3d.name = "OperativeEffects3D"
	call_deferred("_attach_effects_3d")

func _attach_effects_3d() -> void:
	if _effects_3d == null or not is_inside_tree():
		return
	get_tree().root.add_child(_effects_3d)

# =============================================================================
# Operative effect spawners
# (green-tinted to distinguish from the human player's shots)
# =============================================================================

func _spawn_op_tracer(from_pos: Vector3, to_pos: Vector3) -> void:
	if _effects_3d == null:
		return
	var dist := from_pos.distance_to(to_pos)
	if dist < 0.1:
		return
	var mat := StandardMaterial3D.new()
	mat.albedo_color              = Color(0.35, 1.0, 0.50)
	mat.emission_enabled          = true
	mat.emission                  = Color(0.25, 0.9, 0.40)
	mat.emission_energy_multiplier = 8.0
	var box      := BoxMesh.new()
	box.size     = Vector3(0.022, 0.022, dist)
	box.material = mat
	var inst     := MeshInstance3D.new()
	inst.mesh    = box
	_effects_3d.add_child(inst)
	inst.global_position = (from_pos + to_pos) * 0.5
	var dir := (to_pos - from_pos).normalized()
	var up  := Vector3.UP if abs(dir.dot(Vector3.UP)) < 0.98 else Vector3.RIGHT
	inst.global_transform.basis = Basis.looking_at(-dir, up)
	get_tree().create_timer(0.07).timeout.connect(inst.queue_free)

func _spawn_op_rock_arc(from_pos: Vector3, to_pos: Vector3, land_x: int, land_y: int) -> void:
	if _effects_3d == null:
		return
	var mat    := StandardMaterial3D.new()
	mat.albedo_color = Color(0.45, 0.40, 0.35)
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	var sphere := SphereMesh.new()
	sphere.radius   = 0.09
	sphere.height   = 0.18
	sphere.material = mat
	var rock        := MeshInstance3D.new()
	rock.mesh       = sphere
	_effects_3d.add_child(rock)
	rock.global_position = from_pos

	var apex     := (from_pos + to_pos) * 0.5 + \
		Vector3(0, from_pos.distance_to(to_pos) * 0.45, 0)
	var travel   := from_pos.distance_to(to_pos)
	var duration := clampf(travel / 22.0, 0.35, 1.1)

	var tw := create_tween()
	tw.tween_property(rock, "global_position", apex, duration * 0.5).set_ease(Tween.EASE_OUT)
	tw.tween_property(rock, "global_position", to_pos, duration * 0.5).set_ease(Tween.EASE_IN)
	tw.parallel().tween_property(rock, "rotation",
		Vector3(TAU * 2.0, TAU * 1.3, 0.0), duration)
	tw.tween_callback(func() -> void:
		rock.queue_free()
		_spawn_op_noise_ring(land_x, land_y, "loud"))

func _spawn_op_noise_ring(gx: int, gy: int, noise_key: String) -> void:
	if _effects_3d == null:
		return
	var level: int = Constants.NOISE_LEVELS.get(noise_key, 0)
	if level < 2:
		return
	var ts       := Constants.TILE_SIZE
	var target_r := level * ts * 0.88
	var steps    := 28
	var verts    := PackedVector3Array()
	for i in range(steps + 1):
		var a := 2.0 * PI * i / steps
		verts.append(Vector3(cos(a), 0.0, sin(a)))
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINE_STRIP, arrays)
	var mat  := StandardMaterial3D.new()
	mat.albedo_color = Color(0.30, 1.0, 0.55, 0.75)
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mesh.surface_set_material(0, mat)
	var inst          := MeshInstance3D.new()
	inst.mesh         = mesh
	inst.scale        = Vector3(0.3, 1.0, 0.3)
	_effects_3d.add_child(inst)
	inst.global_position = Vector3(gx * ts + ts * 0.5, 0.2, gy * ts + ts * 0.5)
	var ring_tw := create_tween()
	ring_tw.tween_property(inst, "scale",  Vector3(target_r, 1.0, target_r), 0.65)
	ring_tw.parallel().tween_property(mat, "albedo_color:a", 0.0, 0.65)
	ring_tw.tween_callback(inst.queue_free)

# =============================================================================
# 3D marker (visible green sphere in ai_view mode)
# =============================================================================

func _build_ai_marker() -> void:
	var mat := StandardMaterial3D.new()
	mat.albedo_color    = Color(0.15, 1.0, 0.35, 1.0)
	mat.shading_mode    = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.emission_enabled = true
	mat.emission        = Color(0.1, 0.8, 0.2)
	mat.emission_energy_multiplier = 1.5
	var sphere := SphereMesh.new()
	sphere.radius   = 0.35
	sphere.height   = 0.70
	sphere.material = mat

	_ai_marker          = MeshInstance3D.new()
	_ai_marker.mesh     = sphere
	_ai_marker.visible  = false
	# Deferred so the scene tree is ready before we access the root.
	call_deferred("_attach_marker")

func _attach_marker() -> void:
	if _ai_marker == null:
		return
	get_tree().root.add_child(_ai_marker)

func _update_marker() -> void:
	if _ai_marker == null:
		return
	# In realtime mode the Player3D body is the visual — hide the duplicate marker.
	var show := sim_mode == "ai_view" and operative != null \
		and not operative.realtime_mode
	_ai_marker.visible = show
	if not show or operative == null:
		return
	var ts: float = Constants.TILE_SIZE
	_ai_marker.global_position = Vector3(
		float(operative.pos.x) * ts + ts * 0.5,
		0.65,
		float(operative.pos.y) * ts + ts * 0.5)

# =============================================================================
# Results logging
# =============================================================================

func _print_run_result(r: Dictionary) -> void:
	var tkdn  := "%d/%d" % [r["takedowns_succeeded"], r["takedowns_attempted"]]
	var risk  := "%.2f" % r.get("personality_risk", 1.0)
	var fail: String = ("  FAIL:" + r["fail_reason"]) if r["fail_reason"] != "" else ""
	var line  := "RUN %2d | %-14s | %-7s | T:%-4d OBJ:%-3s seen:%-3d hid:%-3d route:%-4d tkdn:%-4s plans:%-3d close:%-3d danger:%.1f risk:%s%s" % [
		r["run"],
		r["mission_type"],
		r["result"].to_upper(),
		r["turns_elapsed"],
		"YES" if r["objective_complete"] else "NO",
		r["times_seen"],
		r["times_hid"],
		r["route_length"],
		tkdn,
		r["path_replans"],
		r["guard_contacts_close"],
		r["peak_danger"],
		risk,
		fail]
	print(line)
	GameWorld.log_event("[AI] " + line)

	# State breakdown — shows where the run's turns were spent.
	var sv := r["states_visited"] as Dictionary
	if not sv.is_empty():
		var parts: Array = []
		for sname in sv.keys():
			parts.append("%s:%d" % [_abbrev_state(sname), int(sv[sname])])
		print("       states: %s" % "  ".join(parts))

	# Decision log for failed runs (last 10 decisions).
	if r["result"] != ResistanceOperativeAgent.STATE_SUCCESS:
		var decisions := r["decisions"] as Array
		if not decisions.is_empty():
			print("       decisions:")
			for d in decisions:
				print("         %s" % d)

func _abbrev_state(s: String) -> String:
	match s:
		"plan_to_objective":  return "plan_obj"
		"move_to_objective":  return "move_obj"
		"hide_or_wait":       return "hide"
		"reroute":            return "reroute"
		"complete_objective": return "do_obj"
		"plan_to_extract":    return "plan_ext"
		"move_to_extract":    return "move_ext"
		"evade_contact":      return "evade"
		"recon_scan":         return "recon"
		"follow_order":       return "follow"
		_:                    return s.left(8)

func _print_bulk_summary() -> void:
	var successes:   int   = 0
	var total_turns: int   = 0
	var total_tkdn_a: int  = 0
	var total_tkdn_s: int  = 0
	var total_seen:  int   = 0
	var total_close: int   = 0
	var peak_d:      float = 0.0
	var state_totals: Dictionary = {}

	for r in _bulk_results:
		if r["result"] == ResistanceOperativeAgent.STATE_SUCCESS:
			successes += 1
		total_turns  += int(r["turns_elapsed"])
		total_tkdn_a += int(r["takedowns_attempted"])
		total_tkdn_s += int(r["takedowns_succeeded"])
		total_seen   += int(r["times_seen"])
		total_close  += int(r["guard_contacts_close"])
		peak_d        = maxf(peak_d, float(r["peak_danger"]))
		for sname in (r["states_visited"] as Dictionary).keys():
			state_totals[sname] = state_totals.get(sname, 0) + int((r["states_visited"] as Dictionary)[sname])

	var n: int     = _bulk_results.size()
	var avg_turns  := float(total_turns)  / maxf(float(n), 1.0)
	var avg_seen   := float(total_seen)   / maxf(float(n), 1.0)
	var avg_close  := float(total_close)  / maxf(float(n), 1.0)

	print("")
	print("════════════════════════════════════════════════════════════")
	print("  BULK COMPLETE — %d/%d success  squads:%d×4=%d ops  avg_turns:%.0f  avg_seen:%.1f  avg_close:%.1f" % [
		successes, n, num_squads, num_squads * SQUAD_SIZE, avg_turns, avg_seen, avg_close])
	print("  Takedowns: %d attempted  %d succeeded  (%.0f%% success rate)" % [
		total_tkdn_a, total_tkdn_s,
		100.0 * float(total_tkdn_s) / maxf(float(total_tkdn_a), 1.0)])
	print("  Peak danger seen: %.2f" % peak_d)

	# State time breakdown across all runs.
	if not state_totals.is_empty():
		var parts: Array = []
		for sname in state_totals.keys():
			parts.append("%s:%d" % [_abbrev_state(sname), int(state_totals[sname])])
		print("  State ticks: %s" % "  ".join(parts))

	print("════════════════════════════════════════════════════════════")
	print("")

	# CSV output — extended columns for external analysis.
	print("run,mission,result,turns,obj,seen,hid,route,tkdn_a,tkdn_s,plans,close,danger,fail")
	for r in _bulk_results:
		print("%d,%s,%s,%d,%d,%d,%d,%d,%d,%d,%d,%d,%.2f,%s" % [
			r["run"],
			r["mission_type"],
			r["result"],
			r["turns_elapsed"],
			1 if r["objective_complete"] else 0,
			r["times_seen"],
			r["times_hid"],
			r["route_length"],
			r["takedowns_attempted"],
			r["takedowns_succeeded"],
			r["path_replans"],
			r["guard_contacts_close"],
			r["peak_danger"],
			r["fail_reason"]])
	print("")
