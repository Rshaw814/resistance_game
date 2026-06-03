class_name EnemyCommanderAI
extends RefCounted

# Shared ML model — loaded once from active_models/ if available.
# Null = model file not present; all native strategy logic applies unchanged.
static var _shared_model:          LearnedOccupierCommanderModel = null
static var _model_load_attempted:  bool                          = false

# ============================================================================
# EnemyCommanderAI — stateless strategy brain.
#
# The commander NEVER reads true world state.  All intelligence comes from
# CommandPicture, which is populated exclusively by delivered CommandReports.
# If the picture is empty or stale, the commander makes cautious decisions.
# If reports were lost or delayed, the commander may act on wrong information.
# That is intentional.
#
# Architecture:
#   generate_hypotheses()  → Array[TacticalHypothesis]  (legacy event-path)
#   select_strategy()      → String                     (what the AI decides)
#   assign_roles()         → Dictionary[int, TacticalAssignment]
#
# Key change from prior version:
#   select_strategy() and assign_roles() now accept CommandPicture instead of
#   patrols_dict.  The AI cannot read true guard states; it infers from picture.
# ============================================================================

# ---- Hypothesis generation (legacy event path) ------------------------------
# Still used for backward-compatible event → hypothesis pipeline.
# In the new command system, CommandPicture replaces active_hypotheses,
# but generate_hypotheses is retained so pre-existing callers don't break.

func generate_hypotheses(ev: EnemyEvent, group: EnemyCommandGroup,
		world: Array, _tick: int) -> Array:
	var hyps: Array = []
	var obj := group.priority_objective

	match ev.event_type:
		"guard_shot", "gunshot_heard":
			hyps.append(_hyp(
				TacticalHypothesis.TYPE_NEAR_EVENT,
				ev.position,
				maxf(ev.radius, 4.0),
				ev.confidence * 0.80,
				ev.urgency,
				ev.event_id,
				["primary_investigator", "route_blocker"]))

			if obj != Vector2i(-1, -1):
				hyps.append(_hyp(
					TacticalHypothesis.TYPE_MOVING_TO_OBJ,
					_lerp_pos(ev.position, obj, 0.35),
					5.0,
					ev.confidence * 0.45,
					ev.urgency * 0.70,
					ev.event_id,
					["route_blocker", "objective_guard"]))

		"guard_killed":
			hyps.append(_hyp(
				TacticalHypothesis.TYPE_NEAR_EVENT,
				ev.position,
				3.0,
				ev.confidence * 0.90,
				1.0,
				ev.event_id,
				["primary_investigator", "searcher"]))

			var hide_pos := _find_nearby_building(ev.position, world)
			hyps.append(_hyp(
				TacticalHypothesis.TYPE_HIDING_NEARBY,
				hide_pos,
				4.5,
				ev.confidence * 0.55,
				0.70,
				ev.event_id,
				["searcher", "flanker"]))

		"visual_contact":
			hyps.append(_hyp(
				TacticalHypothesis.TYPE_NEAR_EVENT,
				ev.position,
				maxf(ev.radius, 2.0),
				ev.confidence,
				ev.urgency,
				ev.event_id,
				["primary_investigator", "flanker"]))

		"corpse_found":
			hyps.append(_hyp(
				TacticalHypothesis.TYPE_HIDING_NEARBY,
				ev.position,
				6.0,
				ev.confidence * 0.50,
				0.60,
				ev.event_id,
				["searcher"]))

			if obj != Vector2i(-1, -1):
				hyps.append(_hyp(
					TacticalHypothesis.TYPE_MOVING_TO_OBJ,
					_lerp_pos(ev.position, obj, 0.40),
					5.0,
					ev.confidence * 0.35,
					0.55,
					ev.event_id,
					["route_blocker", "objective_guard"]))

	return hyps

# ---- Strategy selection (picture-based) -------------------------------------
# Reads ONLY from CommandPicture and EnemyCommandGroup metadata.
# Never accesses patrols_dict or any true-world state.

func select_strategy(group: EnemyCommandGroup,
		picture: CommandPicture, tick: int) -> String:
	# Load model on first call (EnemyCommanderAI instances are created fresh each
	# mission, so we guard with the static flag rather than _init).
	if not _model_load_attempted:
		_model_load_attempted = true
		var m := LearnedOccupierCommanderModel.new()
		if m.load_model():
			_shared_model = m
			print("[AI] Occupier: Loaded occupier_strategy_tree.json — ML strategy active")

	var living   := _count_believed_alive(group, picture)
	var has_obj  := group.priority_objective != Vector2i(-1, -1)

	# No intelligence in the picture → cautious default
	if not picture.has_active_contact():
		if has_obj:
			return "protect_priority_objective"
		return "investigate_cautiously"

	var bc         := picture.best_contact()
	var confidence := bc.get("confidence", 0.0) as float
	var urgency    := _urgency_from_confidence(confidence)

	# Commander believed dead → reduced ambition
	var cmd_alive    := picture.is_guard_believed_alive(group.commander_id)
	var quality_mult := group.organization_quality * (1.0 if cmd_alive else 0.55)

	if living == 0:
		return "fallback_and_protect"

	# Objective exists and under credible threat
	if has_obj and urgency > 0.65 * quality_mult:
		match living:
			1:
				return "fallback_and_protect"
			2:
				return "contain_and_block"
			_:
				if urgency > 0.85 and confidence > 0.65 and quality_mult > 0.6:
					return "aggressive_pursuit"
				return "protect_priority_objective"

	# High confidence + high urgency → chase
	if urgency > 0.80 and confidence > 0.60 and living >= 3 and quality_mult > 0.5:
		return "aggressive_pursuit"

	var native: String = "protect_priority_objective" if has_obj else "sweep_area"

	# ML soft override: when picture evidence is weak the model may suggest a
	# better strategy based on group state patterns learned from bulk sim data.
	if _shared_model != null:
		return _shared_model.maybe_override(native, group, picture, tick)

	return native

# ---- Role assignment (picture-based) ----------------------------------------
# Returns Dictionary: int(guard_id) → TacticalAssignment.
# Uses group.member_ids + picture.guard_status — never reads PatrolAgent state.
# The assignment positions are derived from picture intelligence only.

func assign_roles(group: EnemyCommandGroup, strategy: String,
		picture: CommandPicture, _world: Array,
		tick: int, next_assign_id: int) -> Dictionary:

	var result:    Dictionary = {}
	var available: Array      = _members_believed_alive_ids(group, picture)

	if available.is_empty():
		return result

	var bc       := picture.best_contact()
	var obj       := group.priority_objective
	var ev_pos:  Vector2i = bc.get("pos",        Vector2i(-1, -1)) if not bc.is_empty() else Vector2i(-1, -1)
	var ev_conf: float    = bc.get("confidence", 0.4)              if not bc.is_empty() else 0.4
	var ev_rad:  float    = bc.get("uncertainty", 4.0)             if not bc.is_empty() else 4.0
	var ev_id:   int      = -1   # no source_event_id in picture (by design — it's synthesized)
	var by_id    := group.commander_id
	var expires  := tick + 40
	var aid      := next_assign_id

	match strategy:
		"protect_priority_objective":
			aid = _assign_protect_obj(result, available, obj, ev_pos, ev_rad,
									   ev_conf, ev_id, by_id, strategy, expires, aid)

		"investigate_cautiously":
			for pid in available:
				var offset := Vector2i(randi_range(-2, 2), randi_range(-2, 2))
				var raw_tgt: Vector2i = ev_pos + offset if ev_pos != Vector2i(-1, -1) \
									   else obj
				var tgt: Vector2i = _safe_pos(raw_tgt if raw_tgt != Vector2i(-1, -1) \
										else Vector2i(Constants.GRID_W / 2, Constants.GRID_H / 2))
				result[pid] = _make(
					"primary_investigator", tgt, 3.0, 0.70, ev_id,
					by_id, strategy, tick + 30, ev_conf * 0.75, aid)
				aid += 1

		"sweep_area":
			var base_pos := ev_pos if ev_pos != Vector2i(-1, -1) else obj
			if base_pos == Vector2i(-1, -1):
				base_pos = Vector2i(Constants.GRID_W / 2, Constants.GRID_H / 2)
			for i in available.size():
				var angle := float(i) / float(maxi(1, available.size())) * TAU
				var sx    := base_pos.x + roundi(cos(angle) * ev_rad * 0.7)
				var sy    := base_pos.y + roundi(sin(angle) * ev_rad * 0.7)
				result[available[i]] = _make(
					"searcher", _safe_pos(Vector2i(sx, sy)), 3.0, 0.50, ev_id,
					by_id, strategy, tick + 35, ev_conf * 0.65, aid)
				aid += 1

		"aggressive_pursuit":
			if available.size() >= 1:
				result[available[0]] = _make(
					"primary_investigator", _valid_pos(ev_pos, obj), 1.5, 1.0, ev_id,
					by_id, strategy, tick + 25, ev_conf, aid)
				aid += 1
			if available.size() >= 2:
				var fpos: Vector2i
				if ev_pos != Vector2i(-1, -1):
					fpos = _safe_pos(Vector2i(
						ev_pos.x + randi_range(-4, 4),
						ev_pos.y + randi_range(-4, 4)))
				else:
					fpos = obj
				result[available[1]] = _make(
					"flanker", _valid_pos(fpos, obj), 2.0, 0.80, ev_id,
					by_id, strategy, tick + 25, ev_conf, aid)
				aid += 1
			if available.size() >= 3 and obj != Vector2i(-1, -1):
				result[available[2]] = _make(
					"objective_guard", obj, 2.0, 0.90, ev_id,
					by_id, strategy, tick + 30, ev_conf, aid)

		"contain_and_block":
			if available.size() >= 1 and obj != Vector2i(-1, -1):
				result[available[0]] = _make(
					"objective_guard", obj, 2.0, 0.90, ev_id,
					by_id, strategy, tick + 35, ev_conf, aid)
				aid += 1
			if available.size() >= 2 and ev_pos != Vector2i(-1, -1):
				var block := _route_block_pos(ev_pos, obj)
				result[available[1]] = _make(
					"route_blocker", block, 2.0, 0.80, ev_id,
					by_id, strategy, tick + 35, ev_conf, aid)

		"fallback_and_protect":
			var safe: Vector2i = obj if obj != Vector2i(-1, -1) else ev_pos
			for pid in available:
				var tgt: Vector2i = safe if safe != Vector2i(-1, -1) \
					else Vector2i(Constants.GRID_W / 2, Constants.GRID_H / 2)
				result[pid] = _make(
					"fallback_guard", tgt, 3.0, 0.60, ev_id,
					by_id, strategy, tick + 40, 0.30, aid)
				aid += 1

	return result

# ---- Private ----------------------------------------------------------------

func _assign_protect_obj(result: Dictionary, available: Array,
		obj: Vector2i, ev_pos: Vector2i, ev_rad: float, ev_conf: float,
		ev_id: int, by_id: int, strategy: String,
		expires: int, aid: int) -> int:
	var roles_q    := ["objective_guard",     "primary_investigator",
					   "route_blocker",        "searcher",
					   "reserve",              "flanker"]
	var fallback   := obj if obj != Vector2i(-1, -1) else ev_pos
	if fallback == Vector2i(-1, -1):
		fallback = Vector2i(Constants.GRID_W / 2, Constants.GRID_H / 2)

	var positions_q: Array = [
		_valid_pos(obj, fallback),
		_valid_pos(ev_pos, fallback),
		_route_block_pos(ev_pos, obj),
		_valid_pos(ev_pos, fallback),
		_midpoint(ev_pos, obj),
		_safe_pos(Vector2i(
			(ev_pos if ev_pos != Vector2i(-1,-1) else fallback).x + randi_range(-3,3),
			(ev_pos if ev_pos != Vector2i(-1,-1) else fallback).y + randi_range(-3,3))),
	]
	var radii_q    := [2.0, 3.0, 2.0, ev_rad, 3.0, 2.0]
	var priority_q := [0.90, 0.80, 0.70, 0.60, 0.50, 0.45]

	for i in mini(available.size(), roles_q.size()):
		var pid: int       = available[i]
		var pos: Vector2i  = positions_q[i] as Vector2i
		if pos == Vector2i(-1, -1):
			pos = fallback
		result[pid] = _make(
			roles_q[i], pos, radii_q[i], priority_q[i],
			ev_id, by_id, strategy, expires, ev_conf, aid + i)

	return aid + mini(available.size(), roles_q.size())


func _make(role: String, pos: Vector2i, rad: float, prio: float,
		ev_id: int, by_id: int, strategy: String, expires: int,
		conf: float, aid: int) -> TacticalAssignment:
	var a              := TacticalAssignment.new()
	a.assignment_id    = aid
	a.role             = role
	a.target_position  = pos
	a.target_radius    = rad
	a.priority         = prio
	a.source_event_id  = ev_id
	a.assigned_by      = by_id
	a.expires_at       = expires
	a.strategy_name    = strategy
	a.confidence       = conf
	a.allow_deviation  = true
	return a


func _hyp(h_type: String, pos: Vector2i, rad: float, conf: float,
		prio: float, src_ev: int, roles: Array) -> TacticalHypothesis:
	var h              := TacticalHypothesis.new()
	h.hypothesis_type  = h_type
	h.position         = pos
	h.radius           = rad
	h.confidence       = clampf(conf, 0.0, 1.0)
	h.priority         = clampf(prio, 0.0, 1.0)
	h.source_event_id  = src_ev
	h.suggested_roles  = roles.duplicate()
	return h


## Returns guard IDs believed alive by the commander (from picture.guard_status).
## Guards with no status report are assumed alive (no news is good news).
func _members_believed_alive_ids(group: EnemyCommandGroup,
		picture: CommandPicture) -> Array:
	var out: Array = []
	for pid in group.member_ids:
		if picture.is_guard_believed_alive(pid):
			out.append(pid)
	return out


func _count_believed_alive(group: EnemyCommandGroup,
		picture: CommandPicture) -> int:
	return _members_believed_alive_ids(group, picture).size()


## Maps confidence → urgency score.
func _urgency_from_confidence(conf: float) -> float:
	# High-confidence contacts are treated as urgent threats.
	# Low-confidence contacts are noise — don't overreact.
	if conf >= 0.80:   return 0.95
	if conf >= 0.60:   return 0.80
	if conf >= 0.40:   return 0.65
	if conf >= 0.25:   return 0.45
	return 0.25


func _best_hypothesis(hyps: Array) -> TacticalHypothesis:
	if hyps.is_empty():
		return null
	var best: TacticalHypothesis = hyps[0] as TacticalHypothesis
	for h_obj in hyps:
		var h := h_obj as TacticalHypothesis
		if h.priority > best.priority:
			best = h
	return best


func _valid_pos(pos: Vector2i, fallback: Vector2i) -> Vector2i:
	if pos != Vector2i(-1, -1):
		return pos
	return fallback


func _route_block_pos(from_pos: Vector2i, to_pos: Vector2i) -> Vector2i:
	if from_pos == Vector2i(-1, -1):
		return to_pos if to_pos != Vector2i(-1, -1) \
			else Vector2i(Constants.GRID_W / 2, Constants.GRID_H / 2)
	if to_pos == Vector2i(-1, -1):
		return from_pos
	return Vector2i(
		from_pos.x + roundi(float(to_pos.x - from_pos.x) / 3.0),
		from_pos.y + roundi(float(to_pos.y - from_pos.y) / 3.0))


func _midpoint(a: Vector2i, b: Vector2i) -> Vector2i:
	if a == Vector2i(-1, -1): return b
	if b == Vector2i(-1, -1): return a
	return Vector2i((a.x + b.x) >> 1, (a.y + b.y) >> 1)


func _lerp_pos(a: Vector2i, b: Vector2i, t: float) -> Vector2i:
	return Vector2i(
		roundi(float(a.x) + float(b.x - a.x) * t),
		roundi(float(a.y) + float(b.y - a.y) * t))


func _safe_pos(pos: Vector2i) -> Vector2i:
	return Vector2i(
		clampi(pos.x, 0, Constants.GRID_W - 1),
		clampi(pos.y, 0, Constants.GRID_H - 1))


func _find_nearby_building(pos: Vector2i, world: Array) -> Vector2i:
	for radius in range(1, 7):
		for dy in range(-radius, radius + 1):
			for dx in range(-radius, radius + 1):
				var tx := pos.x + dx
				var ty := pos.y + dy
				if ty < 0 or ty >= world.size(): continue
				var row = world[ty]
				if tx < 0 or tx >= row.size(): continue
				if (row[tx] as Tile).terrain == "building":
					var adj_dirs: Array[Vector2i] = [
						Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]
					for adj in adj_dirs:
						var ax: int = tx + adj.x
						var ay: int = ty + adj.y
						if ay >= 0 and ay < world.size():
							var arow = world[ay]
							if ax >= 0 and ax < arow.size():
								if (arow[ax] as Tile).is_passable():
									return Vector2i(ax, ay)
	return pos
