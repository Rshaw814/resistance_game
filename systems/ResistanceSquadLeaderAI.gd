class_name ResistanceSquadLeaderAI
extends RefCounted

# ============================================================================
# ResistanceSquadLeaderAI — translates a strategic objective into squad-level
# tasks and individual operative assignments.
#
# Reads ONLY from:
#   • The squad's local ResistanceWorldModel (built from member reports)
#   • The squad's active strategic contract (from commander)
#   • The squad's member list
#
# Never reads true world state.  If the squad hasn't received reports about
# an area, the squad leader doesn't know about it.
# ============================================================================

const SQUAD_TICK_INTERVAL: int = 4   # squad leader re-plans this often

# Shared ML model — loaded once from active_models/ if available.
# Overrides rule-based task assignments when confidence > OVERRIDE_THRESHOLD.
# Use apply_models.py to activate or deactivate.
static var _shared_model: LearnedSquadModel = null

static func _ensure_model_loaded() -> void:
	if _shared_model != null:
		return
	var m := LearnedSquadModel.new()
	if m.load_model():
		_shared_model = m

# =============================================================================
# Squad-level planning: strategic → squad objectives
# =============================================================================

## Given a strategic objective, return a list of squad-level contracts.
## One contract per operative in the squad.
## Returns Array[ResistanceObjectiveContract].
func plan_squad_objectives(strategic_type: String, squad: ResistanceSquad,
		tick: int) -> Array:

	var contracts: Array = []
	var world: ResistanceWorldModel = squad.world_model
	var cid_base: int = squad.next_contract_id()

	# Map strategic type → squad task sequence
	var squad_tasks: Array = _strategic_to_squad_tasks(strategic_type, world)

	# Assign tasks to operatives.  Leader always leads (gets task[0]).
	# When guards are known and the squad has 3+ operatives on an offensive
	# objective, hold the rear operative(s) on overwatch so the advance isn't
	# completely blind.  This creates real variability in op1/op2 assignments
	# that the squad ML model can learn from.
	var ops: Array = _ordered_members(squad)

	var guards_known: int = world.active_guard_count()
	var is_offensive: bool = strategic_type in [
		ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND,
		ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS,
		ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY,
		ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY,
		ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS,
	]

	# Number of operatives to hold back as overwatch.
	# The world model rarely has ≥2 known guards at planning time (information
	# boundary means guards must be reported before the commander knows them).
	# enemy_alerted IS reliably propagated via reports and is the correct trigger.
	# 1 overwatch when alerted with 3+ operatives;
	# 2 overwatches when alerted with 4+ operatives (leave ≥2 on the main task).
	var overwatch_count: int = 0
	if is_offensive and ops.size() >= 3 and world.enemy_is_alerted():
		overwatch_count = 1
	if is_offensive and ops.size() >= 4 and guards_known >= 3:
		overwatch_count = mini(2, ops.size() - 2)

	var obj_pos: Vector2i = _objective_pos_for_strategy(strategic_type, world)

	for i in ops.size():
		var op_id: int = ops[i]
		var task: Dictionary

		# Rear operative(s) provide overwatch when guards are known
		if overwatch_count > 0 and i >= ops.size() - overwatch_count:
			task = {
				"type":    ResistanceObjectiveContract.SQUAD_PROVIDE_OVERWATCH,
				"pos":     obj_pos, "radius": 5.0, "expires": 40,
			}
		else:
			# Each advancing operative gets the task at their index, clamped to last task
			var task_idx: int = mini(i, squad_tasks.size() - 1) if not squad_tasks.is_empty() else 0
			task = squad_tasks[task_idx] if not squad_tasks.is_empty() \
				else {"type": ResistanceObjectiveContract.SQUAD_HOLD_POSITION,
					  "pos": _fallback_pos(world), "radius": 3.0}
			# Allow the ML model to override this slot's task type when it
			# has high enough confidence.  Only the task TYPE is changed;
			# position/radius/expiry come from the rule-based task dict.
			_ensure_model_loaded()
			if _shared_model != null:
				var ml_type := _shared_model.maybe_override_task(
					String(task["type"]), strategic_type, i,
					guards_known, GameWorld.mission_type)
				if ml_type != String(task["type"]):
					task = task.duplicate()
					task["type"] = ml_type

		var c := ResistanceObjectiveContract.make_squad(
			task["type"] as String, squad.squad_id, op_id,
			task["pos"] as Vector2i, task.get("radius", 3.0) as float,
			2, tick, cid_base + i, task.get("expires", 40) as int)
		contracts.append(c)

	return contracts


# =============================================================================
# Individual planning: squad objective → individual task
# =============================================================================

## Given a squad objective type and operative state, return an individual
## objective contract and the corresponding order dict for _apply_active_order.
## Returns {contract: ResistanceObjectiveContract, order: Dictionary}.
func plan_individual_task(squad_type: String, op_id: int,
		squad: ResistanceSquad, op_pos: Vector2i,
		op_hp_frac: float, op_is_wounded: bool,
		tick: int) -> Dictionary:

	var world := squad.world_model
	var cid   := squad.next_contract_id()

	# Override: wounded operative should heal before anything else
	if op_is_wounded and op_hp_frac < 0.40:
		var c := ResistanceObjectiveContract.make_individual(
			ResistanceObjectiveContract.IND_HEAL, squad.squad_id, op_id,
			op_pos, tick, cid, 15)
		return {"contract": c, "order": {"type": "heal"}}

	var task := _squad_to_individual(squad_type, op_id, squad, op_pos, world)

	var c := ResistanceObjectiveContract.make_individual(
		task["ind_type"] as String, squad.squad_id, op_id,
		task.get("pos", op_pos) as Vector2i, tick, cid,
		task.get("expires", 20) as int)

	return {"contract": c, "order": task.get("order", {})}


# =============================================================================
# Private: mapping tables
# =============================================================================

func _strategic_to_squad_tasks(strategic_type: String,
		world: ResistanceWorldModel) -> Array:

	# Resolve the strategy-appropriate target position, preferring the exact
	# discovered building access_tile for overtake-style objectives.
	var obj_pos: Vector2i = _objective_pos_for_strategy(strategic_type, world)
	var ext_pos:  Vector2i = world.best_extraction_pos()
	if ext_pos == Vector2i(-1, -1):
		ext_pos = Vector2i(Constants.GRID_W / 2, Constants.GRID_H / 2)

	if strategic_type in [ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND,
						   ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY]:
		return [
			{"type": ResistanceObjectiveContract.SQUAD_MOVE_TO_TARGET,
			 "pos": obj_pos, "radius": 3.0, "expires": 30},
			{"type": ResistanceObjectiveContract.SQUAD_BREACH_BUILDING,
			 "pos": obj_pos, "radius": 2.0, "expires": 25},
			{"type": ResistanceObjectiveContract.SQUAD_CLEAR_BUILDING,
			 "pos": obj_pos, "radius": 4.0, "expires": 30},
		]
	elif strategic_type in [ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS,
							 ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY,
							 ResistanceObjectiveContract.STRAT_DISABLE_COMMS,
							 ResistanceObjectiveContract.STRAT_DISABLE_POWER]:
		return [
			{"type": ResistanceObjectiveContract.SQUAD_MOVE_TO_TARGET,
			 "pos": obj_pos, "radius": 3.0, "expires": 30},
			{"type": ResistanceObjectiveContract.SQUAD_ASSAULT_TARGET,
			 "pos": obj_pos, "radius": 2.0, "expires": 35},
		]
	elif strategic_type == ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS:
		return [
			{"type": ResistanceObjectiveContract.SQUAD_MOVE_TO_TARGET,
			 "pos": obj_pos, "radius": 3.0, "expires": 30},
			{"type": ResistanceObjectiveContract.SQUAD_BREACH_BUILDING,
			 "pos": obj_pos, "radius": 2.0, "expires": 20},
			{"type": ResistanceObjectiveContract.SQUAD_ESCORT_PRISONERS,
			 "pos": ext_pos, "radius": 3.0, "expires": 50},
		]
	elif strategic_type == ResistanceObjectiveContract.STRAT_SECURE_EXTRACTION:
		return [
			{"type": ResistanceObjectiveContract.SQUAD_MOVE_TO_TARGET,
			 "pos": ext_pos, "radius": 3.0, "expires": 25},
			{"type": ResistanceObjectiveContract.SQUAD_DEFEND_EXTRACTION,
			 "pos": ext_pos, "radius": 4.0, "expires": 50},
		]
	elif strategic_type == ResistanceObjectiveContract.STRAT_EXTRACT:
		return [
			{"type": ResistanceObjectiveContract.SQUAD_MOVE_TO_TARGET,
			 "pos": ext_pos, "radius": 2.0, "expires": 35},
		]
	elif strategic_type == ResistanceObjectiveContract.STRAT_RECON_SECTOR:
		# Spread operatives to different grid sectors
		return [
			{"type": ResistanceObjectiveContract.SQUAD_PROVIDE_OVERWATCH,
			 "pos": obj_pos, "radius": 4.0, "expires": 40},
			{"type": ResistanceObjectiveContract.SQUAD_MOVE_TO_TARGET,
			 "pos": obj_pos, "radius": 3.0, "expires": 35},
		]
	elif strategic_type == ResistanceObjectiveContract.STRAT_AVOID_CONTACT:
		return [
			{"type": ResistanceObjectiveContract.SQUAD_HOLD_POSITION,
			 "pos": obj_pos, "radius": 3.0, "expires": 30},
		]
	elif strategic_type == ResistanceObjectiveContract.STRAT_REGROUP:
		return [
			{"type": ResistanceObjectiveContract.SQUAD_HOLD_POSITION,
			 "pos": ext_pos, "radius": 4.0, "expires": 25},
		]

	# Fallback
	return [{"type": ResistanceObjectiveContract.SQUAD_HOLD_POSITION,
			 "pos": _fallback_pos(world), "radius": 3.0, "expires": 30}]


func _squad_to_individual(squad_type: String, op_id: int,
		squad: ResistanceSquad, op_pos: Vector2i,
		world: ResistanceWorldModel) -> Dictionary:

	var squad_c := squad.squad_contracts.get(op_id, null) as ResistanceObjectiveContract
	var target: Vector2i = squad_c.target_position if squad_c != null else op_pos

	if squad_type == ResistanceObjectiveContract.SQUAD_MOVE_TO_TARGET:
		return {
			"ind_type": ResistanceObjectiveContract.IND_MOVE,
			"pos":      target, "expires": 20,
			"order":    {"type": "go_objective", "target": target},
		}
	elif squad_type == ResistanceObjectiveContract.SQUAD_BREACH_BUILDING:
		return {
			"ind_type": ResistanceObjectiveContract.IND_BREACH,
			"pos":      target, "expires": 15,
			"order":    {"type": "go_objective", "target": target},
		}
	elif squad_type in [ResistanceObjectiveContract.SQUAD_CLEAR_BUILDING,
						ResistanceObjectiveContract.SQUAD_ASSAULT_TARGET]:
		# If the target is a known building objective, issue an interact_building
		# order so the operative triggers MissionManager.complete_building_objective()
		# on arrival rather than just pathing there.
		var bobj_type: String = _get_building_obj_at(target, world)
		if bobj_type != "":
			var bobj_access: Vector2i = target
			var disc_entry := world.discovered_objectives.get(bobj_type, {}) as Dictionary
			if not disc_entry.is_empty():
				bobj_access = disc_entry.get("access_tile", target)
			return {
				"ind_type": ResistanceObjectiveContract.IND_ATTACK,
				"pos":      bobj_access, "expires": 20,
				"order":    {"type": "interact_building",
							 "target": bobj_access,
							 "building_obj": bobj_type},
			}
		return {
			"ind_type": ResistanceObjectiveContract.IND_ATTACK,
			"pos":      target, "expires": 20,
			"order":    {"type": "go_objective", "target": target},
		}
	elif squad_type == ResistanceObjectiveContract.SQUAD_ESCORT_PRISONERS:
		return {
			"ind_type": ResistanceObjectiveContract.IND_ESCORT,
			"pos":      target, "expires": 30,
			"order":    {"type": "regroup", "target": target},
		}
	elif squad_type == ResistanceObjectiveContract.SQUAD_HOLD_POSITION:
		return {
			"ind_type": ResistanceObjectiveContract.IND_HIDE,
			"pos":      op_pos, "expires": 20,
			"order":    {"type": "hold"},
		}
	elif squad_type == ResistanceObjectiveContract.SQUAD_PROVIDE_OVERWATCH:
		return {
			"ind_type": ResistanceObjectiveContract.IND_RECON,
			"pos":      target, "expires": 25,
			"order":    {"type": "scout_area", "target": target},
		}
	elif squad_type == ResistanceObjectiveContract.SQUAD_CREATE_DIVERSION:
		# Diversion: move toward a known guard position noisily
		var guard_pos := world.nearest_known_guard_pos(op_pos)
		var div_target: Vector2i = guard_pos if guard_pos != Vector2i(-1,-1) else target
		return {
			"ind_type": ResistanceObjectiveContract.IND_ATTACK,
			"pos":      div_target, "expires": 15,
			"order":    {"type": "go_objective", "target": div_target},
		}
	elif squad_type == ResistanceObjectiveContract.SQUAD_DEFEND_EXTRACTION:
		return {
			"ind_type": ResistanceObjectiveContract.IND_HIDE,
			"pos":      target, "expires": 30,
			"order":    {"type": "cover_point", "target": target},
		}

	return {
		"ind_type": ResistanceObjectiveContract.IND_EVADE,
		"pos":      op_pos, "expires": 15,
		"order":    {},
	}


# =============================================================================
# Utilities
# =============================================================================

## Returns member IDs ordered: leader first, then others.
func _ordered_members(squad: ResistanceSquad) -> Array:
	var out: Array = []
	if squad.leader_id >= 0 and squad.leader_id in squad.member_ids:
		out.append(squad.leader_id)
	for oid in squad.member_ids:
		if oid != squad.leader_id:
			out.append(oid)
	return out


## Strategy-aware objective position.  Returns the access_tile from
## discovered_objectives for the building type matching this strategy, or
## falls back to the first discovered building, then legacy objective_status.
func _objective_pos_for_strategy(strategic_type: String,
		world: ResistanceWorldModel) -> Vector2i:
	# Map strategy → objective_type constant
	var want_type: String = ""
	if strategic_type == ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND:
		want_type = MissionObjective.TYPE_CAPTURE_COMMAND
	elif strategic_type == ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS:
		want_type = MissionObjective.TYPE_DESTROY_BARRACKS
	elif strategic_type == ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS:
		want_type = MissionObjective.TYPE_RESCUE_PRISONERS
	elif strategic_type == ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY:
		want_type = MissionObjective.TYPE_SABOTAGE_ARMORY
	elif strategic_type == ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY:
		want_type = MissionObjective.TYPE_CAPTURE_ARMORY

	if want_type != "":
		var entry := world.discovered_objectives.get(want_type, {}) as Dictionary
		if not entry.is_empty():
			var at: Vector2i = entry.get("access_tile", Vector2i(-1, -1))
			if at != Vector2i(-1, -1):
				return at

	# Fallback: first discovered objective
	return _objective_pos(world)


func _objective_pos(world: ResistanceWorldModel) -> Vector2i:
	# Prefer discovered mission objectives (overtake / structured missions).
	# Use access_tile so A* targets a passable entrance tile.
	for obj_type in world.discovered_objectives:
		var entry := world.discovered_objectives[obj_type] as Dictionary
		if entry.is_empty():
			continue
		var at: Vector2i = entry.get("access_tile", Vector2i(-1, -1))
		if at != Vector2i(-1, -1):
			return at

	# Fallback: legacy objective_status (non-overtake missions).
	for oname in world.objective_status:
		var o := world.objective_status[oname] as Dictionary
		if o.get("status", "") in ["found", "blocked"]:
			var p: Vector2i = o.get("pos", Vector2i(-1,-1))
			if p != Vector2i(-1,-1):
				return p
	return _fallback_pos(world)


func _fallback_pos(world: ResistanceWorldModel) -> Vector2i:
	var ext := world.best_extraction_pos()
	if ext != Vector2i(-1,-1):
		return ext
	return Vector2i(Constants.GRID_W / 2, Constants.GRID_H / 2)


## Return the objective_type String of a known building objective whose access_tile
## is within 3 tiles of target, or "" if none matches.
## Used by squad leader to decide whether to issue an interact_building order.
func _get_building_obj_at(target: Vector2i, world: ResistanceWorldModel) -> String:
	for obj_type in world.discovered_objectives:
		var entry := world.discovered_objectives[obj_type] as Dictionary
		if entry.is_empty():
			continue
		var at: Vector2i = entry.get("access_tile", Vector2i(-1, -1))
		if at == Vector2i(-1, -1):
			continue
		if abs(target.x - at.x) + abs(target.y - at.y) <= 3:
			return String(obj_type)
	return ""
