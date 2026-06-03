class_name ResistanceCommandSystem
extends RefCounted

# ============================================================================
# ResistanceCommandSystem — hierarchical C2 for the resistance.
#
# Three-tier command structure:
#   Commander (Squad 0, Op 0) → ResistanceSquad × N → Individual Operatives
#
# Each squad contains SQUAD_SIZE (4) operatives.  All squads share a single
# ResistanceWorldModel (squad 0's) so the commander has unified intelligence
# regardless of how many squads are active.
#
# External API (num_squads parameter added; old single-squad call still works):
#   initialize(operatives: Array, num_squads: int = 1) → void
#   tick(operatives: Array, world: Array, sim_tick: int) → Array[String]
#
# Optional logger (set by controller for multi-run bulk accumulation):
#   cmd_logger: ResistanceCommandLogger
# ============================================================================

# ---- Backward-compatible constants -----------------------------------------
const CONTACT_RADIUS:     int = 3
const ORDER_EXPIRY_TICKS: int = 35
const ROLE_BY_ID: Array = ["commander", "scout", "saboteur", "guardian"]

# ---- Upward report channel parameters (simulated inline) -------------------
const REPORT_DELAY_MIN:  int   = 2
const REPORT_DELAY_MAX:  int   = 6
const REPORT_LOSS_PROB:  float = 0.03
const REPORT_CONF_DECAY: float = 0.018   # confidence lost per transit tick

# ---- Downward order channel parameters (simulated inline) ------------------
const ORDER_DELAY_MIN:  int   = 1
const ORDER_DELAY_MAX:  int   = 4
const ORDER_LOSS_PROB:  float = 0.03

# ---- Hierarchical C2 components --------------------------------------------
# Multi-squad: one ResistanceSquad and one ResistanceSquadLeaderAI per squad.
# All squads share _squads[0].world_model for unified commander intelligence.
var _squads:           Array = []   # Array[ResistanceSquad]
var _commander_ai:     ResistanceCommanderAI  = null
var _squad_leader_ais: Array = []   # Array[ResistanceSquadLeaderAI]
var _op_squad_map:     Dictionary = {}   # op_id → squad index (int)

# ---- Current strategic state -----------------------------------------------
var _current_strategy: String     = ""
var _strategy_scores:  Dictionary = {}
var _strategy_conf:    float      = 0.0

# ---- Upward report queue ---------------------------------------------------
# Array of {"report": ResistanceReport, "deliver_at": int, "sent_at": int}
var _reports_in_transit: Array = []
# Reports that arrived this tick (consumed by world-model update)
var _reports_delivered:  Array = []

# ---- Downward order queue --------------------------------------------------
# Array of {"op_id": int, "order": Dictionary, "deliver_tick": int}
var _pending_orders: Array = []

# ---- Per-operative observation tracking (for delta reports) ----------------
# op_id → {guard_id → {"alert": String, "x": int, "y": int}}
var _prev_op_guards:  Dictionary = {}
# op_id → bool (was alive last tick)
var _prev_op_alive:   Dictionary = {}
# op_id → float (hp_frac last tick, for wound detection)
var _prev_op_hp_frac: Dictionary = {}

# ---- Objective / extraction report dedup -----------------------------------
var _reported_obj_found:    bool = false
var _reported_obj_complete: bool = false
# op_id → bool (did this operative already file an extraction-found report)
var _reported_extraction: Dictionary = {}
# objective_type → bool (already filed a TYPE_BUILDING_FOUND report for this run)
var _reported_buildings: Dictionary = {}

# ---- Legacy proximity contact throttle -------------------------------------
# key "minId_maxId" → last sim_tick they were in contact
var _last_contact: Dictionary = {}

# ---- Optional dataset logger (assigned by controller for bulk mode) --------
var cmd_logger: ResistanceCommandLogger = null

# ---- Commander unified belief map ------------------------------------------
# Aggregates all BeliefReports delivered to the commander into one map.
# Lives alongside the existing ResistanceWorldModel (not replacing it in Phase 1).
var commander_belief_map: ActorBeliefMap = null

# ---- Downward intel broadcast -----------------------------------------------
# entity_id → tick when that record was last broadcast to operatives.
# Prevents the same intel from flooding operative belief maps every tick.
var _last_intel_broadcast: Dictionary = {}
# Broadcast cadence: push new commander intel down every N ticks.
const INTEL_BROADCAST_INTERVAL: int = 12
# Only broadcast records with confidence above this floor.
const INTEL_BROADCAST_MIN_CONF: float = 0.20
# Records older than this many ticks are stale — don't broadcast them.
const INTEL_BROADCAST_MAX_AGE: int = 80

# ---- Training curriculum override ------------------------------------------
# Maps squad_idx (int) → strategy string.  Set by the controller before each
# bulk run to force training diversity (secondary objectives, mixed splits).
# Cleared automatically when the primary objective is complete so the AI takes
# over naturally during the extraction phase.
var curriculum_squads: Dictionary = {}


# =============================================================================
# Lifecycle
# =============================================================================

## Assign roles, create squads, and initialise C2 components.
## num_squads: how many squads of 4 operatives to form (operatives are split
## evenly; squad 0 gets op 0 who is the overall commander / proxy).
## Call once after all squad members have been spawned.
func initialize(operatives: Array, num_squads: int = 1) -> void:
	_commander_ai = ResistanceCommanderAI.new()
	_squads.clear()
	_squad_leader_ais.clear()
	_op_squad_map.clear()
	curriculum_squads.clear()

	var sq_count: int   = maxi(1, num_squads)
	var ops_per_sq: int = maxi(1, operatives.size() / sq_count)

	for s in range(sq_count):
		var squad := ResistanceSquad.new()
		squad.squad_id  = s
		squad.leader_id = s * ops_per_sq   # op 0, 4, 8 …

		# Assign operatives that belong to this squad.
		var sq_pos: int = 0
		for i in range(s * ops_per_sq, mini((s + 1) * ops_per_sq, operatives.size())):
			var op := operatives[i] as ResistanceOperativeAgent
			if op == null:
				continue
			# Role within the squad:
			#   squad 0 pos 0 = overall "commander"
			#   other squads pos 0 = "squad_leader"
			#   remaining positions = scout / saboteur / guardian (by index)
			var role: String
			if s == 0 and sq_pos == 0:
				role = "commander"
			elif sq_pos == 0:
				role = "squad_leader"
			else:
				role = ROLE_BY_ID[mini(sq_pos, ROLE_BY_ID.size() - 1)]

			op.res_role = role
			op.squad_id = s
			squad.member_ids.append(op.operative_id)
			_op_squad_map[op.operative_id] = s

			if op.res_knowledge == null:
				op.res_knowledge = ResistanceKnowledgeMap.new()

			# Initialise observation-delta tracking so the first tick doesn't
			# generate a flood of spurious "new contact" reports.
			_prev_op_guards[op.operative_id]  = {}
			_prev_op_alive[op.operative_id]   = true
			_prev_op_hp_frac[op.operative_id] = 1.0
			_reported_extraction[op.operative_id] = false
			sq_pos += 1

		# Creates world_model, upward_channel, and downward_channels.
		# The CommandChannel objects are left unused — delay logic is inline.
		squad.init_channels()

		# Squads 1+ share the commander's world model for unified intelligence.
		# Only squad 0's world_model is populated / decayed.
		if s > 0 and not _squads.is_empty():
			squad.world_model = (_squads[0] as ResistanceSquad).world_model

		_squads.append(squad)
		_squad_leader_ais.append(ResistanceSquadLeaderAI.new())

	# Seed the shared world model with all friendlies from tick 0.
	# Without this the commander sees friendly_alive = 0 until the first
	# KIA/wounded report arrives, which skews the opening turns of every log.
	var shared_world: ResistanceWorldModel = null
	if not _squads.is_empty():
		shared_world = (_squads[0] as ResistanceSquad).world_model

	if shared_world != null:
		for op_obj in operatives:
			var op := op_obj as ResistanceOperativeAgent
			if op == null:
				continue
			shared_world.friendly_status[op.operative_id] = {
				"believed_alive": true,
				"pos":            op.pos,
				"tick_updated":   0,
				"wounded":        false,
			}

		# For overtake missions, pre-seed the command center as known (the
		# resistance always knows their primary target's location).
		if GameWorld.mission_type == "overtake" and GameWorld.mission_manager != null:
			var cmd_obj := GameWorld.mission_manager.get_objective(
				MissionObjective.TYPE_CAPTURE_COMMAND)
			if cmd_obj != null:
				shared_world.discovered_objectives[MissionObjective.TYPE_CAPTURE_COMMAND] = {
					"access_tile":  cmd_obj.access_tile,
					"position":     cmd_obj.position,
					"reward_value": cmd_obj.reward_value,
					"tick_found":   0,
				}
			# Pre-seed secondary objectives as known-but-unlocated.
			# The commander knows these buildings exist (pre-mission intel) but
			# doesn't know where they are — creates a genuine recon incentive.
			for obj_obj in GameWorld.mission_manager.objectives:
				var mobj := obj_obj as MissionObjective
				if mobj == null or mobj.objective_type == MissionObjective.TYPE_CAPTURE_COMMAND:
					continue
				shared_world.known_objectives[mobj.objective_type] = {
					"reward_value": mobj.reward_value,
				}

	# Clear building-found dedup table for this run.
	_reported_buildings = {}

	# Default strategy so the first squad-leader tick has something to work from.
	_current_strategy = ResistanceObjectiveContract.STRAT_RECON_SECTOR

	# Commander belief map — sized to the current world grid.
	commander_belief_map = ActorBeliefMap.new()
	commander_belief_map.initialize(Constants.GRID_W, Constants.GRID_H, 0, "resistance")
	_last_intel_broadcast = {}


## Called once per sim tick by the controller AFTER all operatives have moved.
## Returns an Array of human-readable message strings for the event log.
func tick(operatives: Array, world: Array, sim_tick: int) -> Array:
	var messages: Array = []

	# ------------------------------------------------------------------
	# 1. Generate ResistanceReports from each operative's observations.
	# ------------------------------------------------------------------
	_generate_reports(operatives, sim_tick)

	# ------------------------------------------------------------------
	# 2. Advance upward channel: apply decay, deliver due reports.
	# ------------------------------------------------------------------
	_tick_reports(sim_tick)

	# ------------------------------------------------------------------
	# 3. Ingest delivered reports into the shared world model.
	# ------------------------------------------------------------------
	if not _squads.is_empty():
		var wm := (_squads[0] as ResistanceSquad).world_model
		if wm != null:
			for rpt_obj in _reports_delivered:
				var rr := rpt_obj as ResistanceReport
				wm.ingest_report(rr, sim_tick)
				# Also feed the unified commander belief map.
				if commander_belief_map != null and commander_belief_map.is_initialized():
					var br := BeliefReport.from_resistance_report(rr, sim_tick)
					if br != null:
						commander_belief_map.ingest_report(br, sim_tick)
			# Decay stale contacts so the commander naturally forgets old intel.
			wm.tick_decay(sim_tick)
			# Periodic commander belief map decay and danger rebuild.
			if sim_tick % 5 == 0 and commander_belief_map != null and commander_belief_map.is_initialized():
				commander_belief_map.decay(sim_tick)
			if sim_tick % 10 == 0 and commander_belief_map != null and commander_belief_map.is_initialized():
				commander_belief_map.recompute_danger()

	# ------------------------------------------------------------------
	# 3b. Sync objective completions from ground truth into the world model.
	# Operatives who complete a building objective know it immediately —
	# no report delay is needed for their own actions.
	# ------------------------------------------------------------------
	if not _squads.is_empty():
		_sync_objective_completions((_squads[0] as ResistanceSquad).world_model)

	# ------------------------------------------------------------------
	# 4. Commander AI: re-evaluate strategy every 8 ticks.
	# ------------------------------------------------------------------
	if sim_tick % ResistanceCommanderAI.COMMANDER_TICK_INTERVAL == 0:
		_tick_commander(operatives, sim_tick)

	# ------------------------------------------------------------------
	# 5. Squad-leader AI: re-plan individual tasks every 4 ticks.
	#    Each squad is planned independently so squads can pursue
	#    different sub-tasks under the same overall strategy.
	# ------------------------------------------------------------------
	if sim_tick % ResistanceSquadLeaderAI.SQUAD_TICK_INTERVAL == 0:
		for sq_idx in _squads.size():
			_tick_squad_leader(operatives, sq_idx, sim_tick, messages)

	# ------------------------------------------------------------------
	# 6. Deliver pending downward orders whose delay has elapsed.
	# ------------------------------------------------------------------
	_deliver_pending_orders(operatives, sim_tick, messages)

	# ------------------------------------------------------------------
	# 7. Score individual contracts (tracks execution quality for ML).
	# ------------------------------------------------------------------
	_score_individual_contracts(operatives, sim_tick)

	# ------------------------------------------------------------------
	# 8. Downward intel broadcast — push new commander_belief_map records
	#    to every operative's belief_map so all operatives benefit from
	#    reports filed by their squad mates (the epistemic payoff of C2).
	# ------------------------------------------------------------------
	if sim_tick % INTEL_BROADCAST_INTERVAL == 0:
		_broadcast_commander_intel(operatives, sim_tick)

	# ------------------------------------------------------------------
	# 9. Legacy proximity intel sharing — squad-mates on physical contact
	#    still merge knowledge maps bidirectionally (backward compat).
	# ------------------------------------------------------------------
	_legacy_proximity_contact(operatives, world, sim_tick, messages)

	return messages


# =============================================================================
# Report generation
# =============================================================================

func _generate_reports(operatives: Array, sim_tick: int) -> void:
	for op_obj in operatives:
		var op := op_obj as ResistanceOperativeAgent
		if op == null:
			continue
		var oid: int = op.operative_id

		# ---- Snapshot current guard knowledge --------------------------------
		var cur_guards: Dictionary = {}
		for g in op.known_guards:
			var gid: int = int((g as Dictionary).get("id", -1))
			if gid < 0:
				continue
			cur_guards[gid] = {
				"alert": String((g as Dictionary).get("alert", "patrol")),
				"x":     int((g as Dictionary).get("x", 0)),
				"y":     int((g as Dictionary).get("y", 0)),
			}

		var prev_guards := _prev_op_guards.get(oid, {}) as Dictionary
		# Unique prefix for report IDs to avoid collisions between ops/ticks.
		var rid_base: int = (sim_tick * 64 + oid) * 16

		# Newly spotted guards (not in previous snapshot).
		# Also refresh all known guards every 8 ticks so world-model confidence
		# doesn't decay to zero during long-duration observations.
		var refresh_tick: bool = (sim_tick % 8 == 0)
		for gid in cur_guards:
			var g := cur_guards[gid] as Dictionary
			if not prev_guards.has(gid):
				_submit_report(ResistanceReport.make_guard_spotted(
					oid, 0, Vector2i(int(g["x"]), int(g["y"])),
					gid, String(g["alert"]), 0.85,
					sim_tick, rid_base + (gid % 8)), sim_tick)
			else:
				# Existing contact — file an alerted report on state change only.
				var prev := prev_guards[gid] as Dictionary
				if String(g["alert"]) != String(prev["alert"]):
					_submit_report(ResistanceReport.make_guard_alerted(
						oid, 0, Vector2i(int(g["x"]), int(g["y"])),
						gid, String(g["alert"]),
						sim_tick, rid_base + (gid % 8) + 1), sim_tick)
				elif refresh_tick:
					# Periodic refresh: re-file current position with reduced confidence
					# so that the world model's decay doesn't make it forget a live contact.
					_submit_report(ResistanceReport.make_guard_spotted(
						oid, 0, Vector2i(int(g["x"]), int(g["y"])),
						gid, String(g["alert"]), 0.70,
						sim_tick, rid_base + (gid % 8) + 2), sim_tick)

		# Guards that vanished since last tick.
		for gid in prev_guards:
			if not cur_guards.has(gid):
				var prev := prev_guards[gid] as Dictionary
				var last_pos := Vector2i(int(prev["x"]), int(prev["y"]))
				# Distinguish KIA from lost-contact using patrol list.
				var still_alive: bool = false
				for p_obj in GameWorld.patrols:
					var p := p_obj as PatrolAgent
					if p.id == gid:
						still_alive = p.is_alive()
						break
				if not still_alive:
					_submit_report(ResistanceReport.make_guard_kia(
						oid, 0, last_pos, gid,
						sim_tick, rid_base + 9), sim_tick)
				else:
					_submit_report(ResistanceReport.make_guard_lost(
						oid, 0, last_pos, gid,
						sim_tick, rid_base + 10), sim_tick)

		_prev_op_guards[oid] = cur_guards

		# ---- Objective found / complete ---------------------------------------
		if op.objective_pos != Vector2i(-1, -1) and not _reported_obj_found:
			_reported_obj_found = true
			_submit_report(ResistanceReport.make_objective_found(
				oid, 0, op.objective_pos, "primary",
				sim_tick, rid_base + 11), sim_tick)

		if op.objective_complete and not _reported_obj_complete:
			_reported_obj_complete = true
			_submit_report(ResistanceReport.make_objective_complete(
				oid, 0, op.pos, "primary",
				sim_tick, rid_base + 12), sim_tick)

		# ---- Extraction zone found -------------------------------------------
		if op.extraction_pos != Vector2i(-1, -1) \
				and not bool(_reported_extraction.get(oid, false)):
			_reported_extraction[oid] = true
			_submit_report(ResistanceReport.make_extraction_found(
				oid, 0, op.extraction_pos,
				sim_tick, rid_base + 13), sim_tick)

		# ---- Operative status (KIA / wounded) --------------------------------
		var is_alive: bool = op.is_alive_state()
		var was_alive: bool = bool(_prev_op_alive.get(oid, true))
		if was_alive and not is_alive:
			# Increment casualties on the operative's own squad.
			var sq_idx: int = int(_op_squad_map.get(oid, 0))
			if sq_idx < _squads.size():
				(_squads[sq_idx] as ResistanceSquad).casualties += 1
			_submit_report(ResistanceReport.make_operative_kia(
				oid, 0, op.pos, oid,
				sim_tick, rid_base + 14), sim_tick)
		_prev_op_alive[oid] = is_alive

		if is_alive:
			var hp_frac: float = _hp_frac(op)
			var prev_hp: float = float(_prev_op_hp_frac.get(oid, 1.0))
			if prev_hp >= 0.5 and hp_frac < 0.5:
				_submit_report(ResistanceReport.make_operative_wounded(
					oid, 0, op.pos, oid,
					sim_tick, rid_base + 15), sim_tick)
			_prev_op_hp_frac[oid] = hp_frac

	# ---- Building discovery (overtake missions) --------------------------
	# Runs once per tick after all operatives have been processed.
	# If any alive operative is within vision range + 2 of an undiscovered
	# building objective:
	#   • mark ground-truth discovered (for MissionDataLogger accuracy)
	#   • file one TYPE_BUILDING_FOUND report upward to the commander
	if GameWorld.mission_type == "overtake" and GameWorld.mission_manager != null:
		for obj_obj in GameWorld.mission_manager.objectives:
			var mobj := obj_obj as MissionObjective
			if mobj == null or mobj.discovered:
				continue
			if bool(_reported_buildings.get(mobj.objective_type, false)):
				continue
			var detect_r: int = Constants.PLAYER_VISION_RADIUS + 2
			for all_op_obj in operatives:
				var all_op := all_op_obj as ResistanceOperativeAgent
				if all_op == null or not all_op.is_alive_state():
					continue
				var dist_b: int = abs(all_op.pos.x - mobj.position.x) \
					+ abs(all_op.pos.y - mobj.position.y)
				if dist_b <= detect_r:
					GameWorld.mission_manager.discover_objective(
						mobj.objective_type, sim_tick)
					_reported_buildings[mobj.objective_type] = true
					var rd_base: int = sim_tick * 64 * 16
					_submit_report(ResistanceReport.make_building_found(
						0, 0, mobj.position,
						mobj.objective_type, mobj.access_tile, mobj.reward_value,
						sim_tick, rd_base + (mobj.objective_id % 4) + 60), sim_tick)
					break


# =============================================================================
# Upward channel simulation
# =============================================================================

func _submit_report(report: ResistanceReport, current_tick: int) -> void:
	if randf() < REPORT_LOSS_PROB:
		return
	var delay: int = randi_range(REPORT_DELAY_MIN, REPORT_DELAY_MAX)
	_reports_in_transit.append({
		"report":     report,
		"sent_at":    current_tick,
		"deliver_at": current_tick + delay,
	})


func _tick_reports(current_tick: int) -> void:
	_reports_delivered.clear()
	var still: Array = []
	for entry in _reports_in_transit:
		var rpt := entry["report"] as ResistanceReport
		var ticks_transit: int = current_tick - int(entry["sent_at"])
		rpt.confidence = maxf(rpt.confidence - REPORT_CONF_DECAY * float(ticks_transit), 0.01)
		if current_tick >= int(entry["deliver_at"]):
			rpt.tick_received = current_tick
			_reports_delivered.append(rpt)
		else:
			still.append(entry)
	_reports_in_transit = still


# =============================================================================
# Commander AI tick
# =============================================================================

func _tick_commander(operatives: Array, sim_tick: int) -> void:
	if _squads.is_empty():
		return
	var world: ResistanceWorldModel = (_squads[0] as ResistanceSquad).world_model
	if world == null:
		return

	var ops_alive: int = 0
	for op_obj in operatives:
		var op := op_obj as ResistanceOperativeAgent
		if op != null and op.is_alive_state():
			ops_alive += 1

	# Score all strategic objectives using both the world model and
	# the commander's unified belief map (adds spatial and confidence-weighted intel).
	_strategy_scores = _commander_ai.score_objectives(
		world, GameWorld.mission_type, GameWorld.mission_state, ops_alive,
		commander_belief_map)

	# Select the best strategy.
	var new_strategy: String = _commander_ai.pick_strategy(_strategy_scores, world)
	_current_strategy = new_strategy

	# Compute strategy confidence (winning score's share of the total).
	var score_total: float = 0.0
	for k in _strategy_scores:
		score_total += float(_strategy_scores.get(k, 0.0))
	_strategy_conf = 0.5
	if score_total > 0.0 and _strategy_scores.has(new_strategy):
		_strategy_conf = clampf(
			float(_strategy_scores[new_strategy]) / score_total, 0.0, 1.0)

	# Issue strategic contracts — one per squad.
	var cid: int = (_squads[0] as ResistanceSquad).next_contract_id()
	var strat_contracts: Array = _commander_ai.assign_to_squads(
		new_strategy, _squads, world, sim_tick, cid, commander_belief_map)
	for sc_i in strat_contracts.size():
		if sc_i < _squads.size():
			(_squads[sc_i] as ResistanceSquad).strategic_contract = \
				strat_contracts[sc_i] as ResistanceObjectiveContract

	# Apply training curriculum overrides — force specific squads toward
	# secondary objectives or reserve roles to generate balanced ML data.
	# Cleared once the primary objective falls so the AI takes over naturally.
	if not curriculum_squads.is_empty():
		if world.primary_objective_complete():
			curriculum_squads.clear()
		else:
			for sq_key in curriculum_squads:
				var sq_i: int = int(sq_key)
				if sq_i >= _squads.size():
					continue
				var override_strat: String = String(curriculum_squads[sq_key])
				var oc: Array = _commander_ai.assign_to_squads(
					override_strat, [_squads[sq_i]], world, sim_tick, cid + sq_i + 200,
					commander_belief_map)
				if not oc.is_empty():
					(_squads[sq_i] as ResistanceSquad).strategic_contract = \
						oc[0] as ResistanceObjectiveContract

	# Stamp each operative with their squad's actual strategy (may differ from
	# new_strategy when curriculum overrides are active).
	for op_obj in operatives:
		var op := op_obj as ResistanceOperativeAgent
		if op == null:
			continue
		var sq_i: int = int(_op_squad_map.get(op.operative_id, 0))
		var sq_strat: String = new_strategy
		if sq_i < _squads.size():
			var sc := (_squads[sq_i] as ResistanceSquad).strategic_contract
			if sc != null:
				sq_strat = sc.objective_type
		op.commander_objective = sq_strat

	# Log commander decision for ML dataset.
	if cmd_logger != null:
		cmd_logger.log_commander_tick(
			world, _strategy_scores, new_strategy, _strategy_conf, sim_tick)


# =============================================================================
# Squad-leader AI tick
# =============================================================================

## Plan tasks for one squad.  Called once per squad every SQUAD_TICK_INTERVAL.
func _tick_squad_leader(operatives: Array, squad_idx: int,
		sim_tick: int, messages: Array) -> void:
	if squad_idx >= _squads.size():
		return

	var squad     := _squads[squad_idx] as ResistanceSquad
	var sq_leader := _squad_leader_ais[squad_idx] as ResistanceSquadLeaderAI

	# Use current strategy; fall back to RECON if nothing is set yet.
	var strategic_type: String = _current_strategy
	if strategic_type.is_empty():
		strategic_type = ResistanceObjectiveContract.STRAT_RECON_SECTOR

	var strategic_pri: int = 1
	if squad.strategic_contract != null:
		strategic_pri = squad.strategic_contract.priority

	# Plan squad-level objectives (one per squad member, round-robin task assignment).
	var new_contracts: Array = sq_leader.plan_squad_objectives(
		strategic_type, squad, sim_tick)
	for c_obj in new_contracts:
		var c := c_obj as ResistanceObjectiveContract
		if c != null:
			squad.set_squad_contract(c.assigned_op, c)

	# Log the squad plan for ML dataset.
	# All squads are logged so curriculum-forced secondary objectives
	# (assigned to squads 1+) appear in the training data.
	if cmd_logger != null:
		cmd_logger.log_squad_plan(squad, strategic_type, strategic_pri, sim_tick)

	# Plan individual tasks and queue downward orders for each live operative
	# belonging to this squad only.
	for op_obj in operatives:
		var op := op_obj as ResistanceOperativeAgent
		if op == null or not op.is_alive_state():
			continue
		# Skip operatives that belong to a different squad.
		if int(_op_squad_map.get(op.operative_id, -1)) != squad_idx:
			continue

		var squad_c := squad.squad_contracts.get(op.operative_id, null) \
			as ResistanceObjectiveContract
		if squad_c == null:
			continue

		var squad_type: String = squad_c.objective_type

		var hp: float   = _hp_frac(op)
		var wounded: bool = hp < 0.40

		var result: Dictionary = sq_leader.plan_individual_task(
			squad_type, op.operative_id, squad, op.pos, hp, wounded, sim_tick)

		var ind_c   := result.get("contract", null) as ResistanceObjectiveContract
		var order   := result.get("order",    {}) as Dictionary

		if ind_c != null:
			squad.set_individual_contract(op.operative_id, ind_c)
			op.individual_objective = ind_c
			op.squad_objective      = squad_type

		if not order.is_empty():
			_queue_order(op.operative_id, order, sim_tick)
			if order.has("type"):
				# Prefix with squad index when multiple squads are active.
				var sq_prefix: String = ("SL%d" % squad_idx) \
					if _squads.size() > 1 else "SL"
				messages.append(
					"%s → Op%d [%s]: %s" % [sq_prefix, op.operative_id,
					squad_type, order.get("type", "?")])

	squad.last_plan_tick = sim_tick


# =============================================================================
# Downward order channel simulation
# =============================================================================

func _queue_order(op_id: int, order: Dictionary, current_tick: int) -> void:
	if randf() < ORDER_LOSS_PROB:
		return
	var delay: int = randi_range(ORDER_DELAY_MIN, ORDER_DELAY_MAX)
	_pending_orders.append({
		"op_id":       op_id,
		"order":       order,
		"deliver_tick": current_tick + delay,
	})


func _deliver_pending_orders(operatives: Array, sim_tick: int, _messages: Array) -> void:
	var still: Array = []
	for entry in _pending_orders:
		if sim_tick >= int(entry["deliver_tick"]):
			var op_id: int      = int(entry["op_id"])
			var order: Dictionary = entry["order"] as Dictionary
			for op_obj in operatives:
				var op := op_obj as ResistanceOperativeAgent
				if op != null and op.operative_id == op_id and op.is_alive_state():
					op.receive_order(order, sim_tick)
					break
		else:
			still.append(entry)
	_pending_orders = still


# =============================================================================
# Contract scoring (execution quality tracking for ML)
# =============================================================================

func _score_individual_contracts(operatives: Array, sim_tick: int) -> void:
	if _squads.is_empty():
		return

	for op_obj in operatives:
		var op := op_obj as ResistanceOperativeAgent
		if op == null or not op.is_alive_state():
			continue

		# Locate the operative's squad.
		var sq_idx: int = int(_op_squad_map.get(op.operative_id, 0))
		if sq_idx >= _squads.size():
			continue
		var squad := _squads[sq_idx] as ResistanceSquad

		var ind_c := squad.individual_contracts.get(op.operative_id, null) \
			as ResistanceObjectiveContract
		if ind_c == null:
			continue

		# On-target: operative is within the contract's target radius.
		var on_target: bool = false
		if ind_c.target_position != Vector2i(-1, -1):
			var tdist: int = abs(op.pos.x - ind_c.target_position.x) \
				+ abs(op.pos.y - ind_c.target_position.y)
			on_target = tdist <= int(ind_c.target_radius)

		# Progress: doing the objective or achieving success.
		var progress: bool = op.state in [
			ResistanceOperativeAgent.STATE_DO_OBJ,
			ResistanceOperativeAgent.STATE_SUCCESS,
		]
		# Setback: currently evading.
		var setback: bool = (op.state == ResistanceOperativeAgent.STATE_EVADE)

		# Enemy contact confidence: highest alert level in known guards.
		var contact_conf: float = 0.0
		for g_obj in op.known_guards:
			var g := g_obj as Dictionary
			if String(g.get("alert", "")) in ["hunting", "sweeping"]:
				contact_conf = maxf(contact_conf, float(g.get("conf", 0.5)))

		ind_c.tick_score(on_target, progress, setback, contact_conf)

		# Retire expired or stale contracts.
		if ind_c.is_expired(sim_tick) or ind_c.is_stale():
			squad.close_contract(ind_c, "expired", sim_tick)
			squad.individual_contracts.erase(op.operative_id)
			if op.individual_objective == ind_c:
				op.individual_objective = null


# =============================================================================
# Objective completion sync
# =============================================================================

## Push ground-truth objective completions into the shared world model so the
## commander's score calculations are always current.  Operatives who complete
## a building objective know it immediately — no radio delay applies.
func _sync_objective_completions(wm: ResistanceWorldModel) -> void:
	if wm == null or GameWorld.mission_manager == null:
		return
	var n_complete: int = 0
	for obj_obj in GameWorld.mission_manager.objectives:
		var mobj := obj_obj as MissionObjective
		if mobj == null:
			continue
		if mobj.completed:
			n_complete += 1
			if wm.discovered_objectives.has(mobj.objective_type):
				var entry := wm.discovered_objectives[mobj.objective_type] as Dictionary
				entry["completed"] = true
	# Keep the aggregate count accurate for combo-multiplier calculations.
	wm.objectives_complete = n_complete


# =============================================================================
# Legacy proximity intel sharing
# =============================================================================

func _legacy_proximity_contact(operatives: Array, world: Array,
		sim_tick: int, messages: Array) -> void:
	if operatives.size() < 2:
		return
	for i in range(operatives.size()):
		var a := operatives[i] as ResistanceOperativeAgent
		if a == null or not a.is_alive_state():
			continue
		for j in range(i + 1, operatives.size()):
			var b := operatives[j] as ResistanceOperativeAgent
			if b == null or not b.is_alive_state():
				continue
			var dist: int = abs(a.pos.x - b.pos.x) + abs(a.pos.y - b.pos.y)
			if dist <= CONTACT_RADIUS:
				_handle_proximity_contact(a, b, sim_tick, world, messages)


func _handle_proximity_contact(a: ResistanceOperativeAgent, b: ResistanceOperativeAgent,
		sim_tick: int, _world: Array, messages: Array) -> void:
	var key: String = "%d_%d" % [mini(a.operative_id, b.operative_id),
	                              maxi(a.operative_id, b.operative_id)]
	var last: int  = int(_last_contact.get(key, -999))
	var fresh: bool = (sim_tick - last) > 4

	# Bidirectional knowledge-map merge (same semantics as the old system).
	if a.res_knowledge != null and b.res_knowledge != null:
		var snap_a := a.res_knowledge
		var snap_b := b.res_knowledge
		a.res_knowledge.merge_from(snap_b, sim_tick)
		b.res_knowledge.merge_from(snap_a, sim_tick)

	_last_contact[key] = sim_tick

	if fresh:
		NoiseSystem.emit(a.pos.x, a.pos.y, "crouch_move",
			GameWorld.world, GameWorld.patrols)
		messages.append("Contact: Op%d[%s] ↔ Op%d[%s] @ (%d,%d)  intel merged" % [
			a.operative_id, a.res_role,
			b.operative_id, b.res_role,
			a.pos.x, a.pos.y])


# =============================================================================
# Utilities
# =============================================================================

## Push new commander_belief_map entity records to every operative's belief_map.
##
## Only records that are:
##   • enemy or friendly (not buildings/objectives — operatives already know those)
##   • confident enough   (>= INTEL_BROADCAST_MIN_CONF)
##   • recent enough      (<= INTEL_BROADCAST_MAX_AGE ticks old)
##   • not yet broadcast since this record was last updated
##
## The operative's ingest_report() de-duplicates by report_id, so re-broadcasting
## stale records is harmless but wasteful — hence the last-broadcast tracking.
##
## Delay semantics: the upward report already absorbed transit delay on the way to
## the commander.  The downward broadcast here represents the commander issuing a
## tactical intelligence summary — roughly equivalent to a radio briefing.  We
## add a small jitter (0–4 ticks) to avoid all operatives receiving the update
## simultaneously, which would look artificial.
func _broadcast_commander_intel(operatives: Array, sim_tick: int) -> void:
	if commander_belief_map == null or not commander_belief_map.is_initialized():
		return

	# Collect records worth broadcasting this cycle.
	var to_broadcast: Array = []
	for eid in commander_belief_map.entity_records.keys():
		var rec := commander_belief_map.entity_records[eid] as Dictionary
		var kind: String = rec.get("target_kind", "")
		if kind not in ["enemy", "friendly"]:
			continue
		var conf: float = float(rec.get("confidence", 0.0))
		if conf < INTEL_BROADCAST_MIN_CONF:
			continue
		var obs_tick: int = int(rec.get("tick_observed", 0))
		var age: int = sim_tick - obs_tick
		if age > INTEL_BROADCAST_MAX_AGE:
			continue
		# Skip if we already broadcast this record since it was last observed.
		var last_bcast: int = int(_last_intel_broadcast.get(eid, -1))
		if last_bcast >= obs_tick:
			continue
		to_broadcast.append(rec)
		_last_intel_broadcast[eid] = sim_tick

	if to_broadcast.is_empty():
		return

	# Deliver to every living operative's belief_map.
	for op_obj in operatives:
		var op := op_obj as ResistanceOperativeAgent
		if op == null or not op.is_alive_state():
			continue
		if op.belief_map == null or not op.belief_map.is_initialized():
			continue
		# Don't re-deliver intel that originated from this operative —
		# they already know what they reported.
		var op_src_id: int = op.operative_id
		for rec_obj in to_broadcast:
			var rec := rec_obj as Dictionary
			# Build a BeliefReport from the commander's entity record.
			var br := BeliefReport.new()
			var eid: String = rec.get("entity_id", "")
			# Small per-operative jitter so updates stagger across ticks.
			var jitter: int = (op.operative_id + to_broadcast.size()) % 5
			br.report_id       = "cmd_bcast_%s_%d" % [eid, sim_tick]
			br.source_actor_id = 0   # commander
			br.source_faction  = "resistance"
			br.target_kind     = rec.get("target_kind", "enemy")
			br.target_id       = eid
			br.x               = int(rec.get("x", 0))
			br.y               = int(rec.get("y", 0))
			br.floor           = int(rec.get("floor", 0))
			br.confidence      = float(rec.get("confidence", 0.0))
			br.uncertainty_radius = 2.0   # command intel is inherently less precise
			br.tick_observed   = int(rec.get("tick_observed", sim_tick))
			br.tick_sent       = sim_tick
			br.tick_received   = sim_tick + jitter
			br.source_type     = "report"
			br.status          = rec.get("status", "alive")
			br.type_hint       = rec.get("type_hint", "")
			op.belief_map.ingest_report(br, sim_tick)


## HP fraction [0..1] for an operative, regardless of proxy mode.
func _hp_frac(op: ResistanceOperativeAgent) -> float:
	if op.proxies_player and GameWorld.player != null:
		var ps := GameWorld.player
		if ps.max_hp > 0:
			return float(ps.hp) / float(ps.max_hp)
	elif op.agent_state != null and op.agent_state.max_hp > 0:
		return float(op.agent_state.hp) / float(op.agent_state.max_hp)
	return 1.0


# =============================================================================
# Belief map debug
# =============================================================================

## Returns a human-readable summary of the commander's belief map state.
## Useful for logging or the debug overlay.
func get_belief_debug_summary(sim_tick: int) -> String:
	if commander_belief_map == null or not commander_belief_map.is_initialized():
		return "commander_belief_map: not initialized"
	return commander_belief_map.to_debug_summary(sim_tick)
