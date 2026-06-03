class_name EnemyCommandSystem
extends RefCounted

# ============================================================================
# EnemyCommandSystem — the top-level orchestrator for enemy tactical command.
#
# Held as GameWorld.enemy_cmd and ticked once per sim tick via
# GameWorld.advance_tick().  External callers register events via the
# register_*() helpers; the system processes them through:
#
#   1. _distribute_event()         — route event to relevant groups + add chaos
#   2.   └─ _event_to_report()     — convert to CommandReport, submit to channel
#   3. _tick_group()               — count down delay, detect commander loss
#   4.   └─ channel.tick()         — advance report transit, deliver arrivals
#   5.   └─ picture.ingest_report()— update commander's picture from deliveries
#   6.   └─ picture.tick_decay()   — decay stale contact confidence
#   7. _process_pending_events()   — AI reads PICTURE only; generates strategy
#   8. _sync_assignments()         — push assignments into PatrolAgent fields
#
# Key invariant: EnemyCommanderAI.select_strategy() and assign_roles() receive
# the group's CommandPicture, not patrols_dict.  The AI therefore operates only
# on communicated intelligence, never on true world state.
# ============================================================================

var groups:               Dictionary = {}   # int(group_id) → EnemyCommandGroup
var _events:              Array      = []   # Array[EnemyEvent] — recent history
var _next_event_id:       int        = 0
var _next_assignment_id:  int        = 0
var _ai:                  EnemyCommanderAI = null

## Set externally by ResistanceMissionAIController in bulk mode.
## Null in normal play — all logging calls are guarded.
var occupier_cmd_logger: OccupierCommandLogger = null

const MAX_EVENTS:         int        = 60
const EVENT_TTL_TICKS:    int        = 40

# Minimum ticks between strategy updates for the same group.
const STRATEGY_COOLDOWN:  int        = 6

func _init() -> void:
	_ai = EnemyCommanderAI.new()

# ============================================================================
# Public API
# ============================================================================

# Called once after world generation.
func initialize(patrols: Array, priority_objective: Vector2i) -> void:
	groups.clear()
	_events.clear()
	_next_event_id      = 0
	_next_assignment_id = 0

	_assign_ranks_and_groups(patrols)

	for grp_obj in groups.values():
		var grp := grp_obj as EnemyCommandGroup
		grp.priority_objective = priority_objective
		grp.init_command_channel()   # create CommandChannel + CommandPicture

# Register a guard-shot event.
func register_guard_shot(victim: PatrolAgent, tick: int) -> void:
	if victim == null: return
	var ev := EnemyEvent.make_guard_shot(victim, -1, -1, tick, _next_event_id)
	_next_event_id += 1
	_receive_event(ev)

# Register a guard-killed event.
func register_guard_killed(victim: PatrolAgent, tick: int) -> void:
	if victim == null: return
	var ev := EnemyEvent.make_guard_killed(victim, tick, _next_event_id)
	_next_event_id += 1
	_receive_event(ev)

# Register a gunshot-heard event (approximate player position via noise).
func register_gunshot_heard(approx_x: int, approx_y: int, tick: int) -> void:
	var ev := EnemyEvent.make_gunshot_heard(approx_x, approx_y, tick, _next_event_id)
	_next_event_id += 1
	_receive_event(ev)

# Register a corpse-found event.
func register_corpse_found(finder: PatrolAgent, cx: int, cy: int,
		tick: int) -> void:
	if finder == null: return
	var ev := EnemyEvent.make_corpse_found(finder, cx, cy, tick, _next_event_id)
	_next_event_id += 1
	_receive_event(ev)

# Register a visual-contact event (only when guard actually sees the player).
func register_visual_contact(spotter: PatrolAgent, belief_x: int,
		belief_y: int, confidence: float, tick: int) -> void:
	if spotter == null: return
	var ev := EnemyEvent.make_visual_contact(spotter, belief_x, belief_y,
											  confidence, tick, _next_event_id)
	_next_event_id += 1
	_receive_event(ev)

# Return the active TacticalAssignment for a guard, or null.
func get_assignment(patrol_id: int) -> TacticalAssignment:
	for grp_obj in groups.values():
		var grp := grp_obj as EnemyCommandGroup
		if patrol_id in grp.member_ids:
			return grp.get_assignment(patrol_id)
	return null

# Main tick — called from GameWorld.advance_tick() after patrol updates.
func update_tick(patrols: Array, world: Array, sim_tick: int) -> Array:
	var messages: Array = []

	# Build ID → PatrolAgent lookup for this tick.
	var pd: Dictionary = {}
	for p_obj in patrols:
		var p := p_obj as PatrolAgent
		pd[p.id] = p

	# Expire old events.
	var alive_events: Array = []
	for ev_obj in _events:
		var ev := ev_obj as EnemyEvent
		if ev.created_tick + EVENT_TTL_TICKS > sim_tick:
			alive_events.append(ev)
	_events = alive_events

	for grp_obj in groups.values():
		var grp := grp_obj as EnemyCommandGroup
		messages.append_array(_tick_group(grp, pd, world, sim_tick))

	return messages

# ============================================================================
# Group tick
# ============================================================================

func _tick_group(grp: EnemyCommandGroup, pd: Dictionary,
		world: Array, tick: int) -> Array:
	var messages: Array = []

	# ---- Channel: advance in-transit reports and ingest deliveries ----------
	if grp.channel != null:
		grp.channel.tick(tick)
		for report in grp.channel.delivered_this_tick:
			grp.picture.ingest_report(report as CommandReport, tick)

	# Decay picture contacts every tick so stale intel fades naturally.
	if grp.picture != null:
		grp.picture.tick_decay(tick)

	# ---- Score active contracts ---------------------------------------------
	_score_contracts(grp, pd, tick)

	# ---- Detect commander loss / promotion ----------------------------------
	var new_cmd := grp.find_living_commander(pd)
	if new_cmd == null:
		if grp.commander_id >= 0:
			grp.commander_id = -1
			messages.append("[CMD] Group %d: all guards eliminated — no commander." \
				% grp.group_id)
	elif new_cmd.id != grp.commander_id:
		if grp.commander_id >= 0:
			grp.organization_quality = maxf(0.20, grp.organization_quality * 0.65)
			messages.append("[CMD] Group %d: commander #%d down → #%d promoted (quality %.0f%%)" % [
				grp.group_id, grp.commander_id, new_cmd.id,
				grp.organization_quality * 100])
		grp.commander_id = new_cmd.id

	# ---- Clear expired assignments ------------------------------------------
	grp.clear_expired_assignments(tick)

	# ---- Decay chaos each tick ----------------------------------------------
	grp.chaos_level = maxf(0.0, grp.chaos_level - 0.08)

	# ---- Count down command delay -------------------------------------------
	if grp.command_delay > 0:
		grp.command_delay -= 1
	elif not grp.pending_events.is_empty():
		_process_pending_events(grp, pd, world, tick, messages)

	# ---- Apply chaos timers -------------------------------------------------
	_apply_chaos(grp, pd)

	# ---- Push assignments to guards -----------------------------------------
	_sync_assignments(grp, pd, tick)

	return messages

# ============================================================================
# Event processing
# ============================================================================

func _receive_event(ev: EnemyEvent) -> void:
	_events.append(ev)
	if _events.size() > MAX_EVENTS:
		_events = _events.slice(_events.size() - MAX_EVENTS)
	_distribute_event(ev)


func _distribute_event(ev: EnemyEvent) -> void:
	for grp_obj in groups.values():
		var grp := grp_obj as EnemyCommandGroup

		var relevant := (ev.source_guard_id in grp.member_ids) \
			or (ev.target_guard_id in grp.member_ids) \
			or ev.event_type in ["gunshot_heard", "noise_heard"]

		if not relevant:
			continue

		grp.pending_events.append(ev)

		# ---- Convert event to CommandReport and submit to channel -----------
		if grp.channel != null:
			var report := _event_to_report(ev, grp)
			if report != null:
				grp.channel.submit_report(report, ev.created_tick)

		# ---- Chaos / delay (unchanged logic) --------------------------------
		var chaos_add := ev.chaos_amount
		if ev.event_type in ["gunshot_heard", "noise_heard"] and grp.strategy != "":
			chaos_add *= 0.35
		elif ev.urgency < 0.50:
			chaos_add *= 0.60
		grp.chaos_level = minf(1.0, grp.chaos_level + chaos_add)

		var no_cmd_pen := 8 if grp.commander_id < 0 else 0
		var delay := roundi(4.0
			+ ev.chaos_amount * 8.0
			- grp.organization_quality * 3.0
			+ float(no_cmd_pen))
		delay = clampi(delay, 2, 22)
		grp.command_delay = maxi(grp.command_delay, delay)


## Convert an EnemyEvent to a CommandReport for the channel pipeline.
## Returns null for event types that don't produce a useful report.
func _event_to_report(ev: EnemyEvent, grp: EnemyCommandGroup) -> CommandReport:
	var rid: int = grp.next_report_id()

	match ev.event_type:
		"visual_contact":
			return CommandReport.make_contact_sighted(
				ev.source_guard_id, grp.group_id,
				ev.position, ev.confidence, "hunting", ev.created_tick, rid)

		"gunshot_heard", "noise_heard":
			return CommandReport.make_contact_heard(
				ev.source_guard_id, grp.group_id,
				ev.position, ev.confidence * 0.7, ev.created_tick, rid)

		"guard_shot":
			return CommandReport.make_guard_shot(
				ev.target_guard_id, grp.group_id,
				ev.position, ev.created_tick, rid)

		"guard_killed":
			return CommandReport.make_guard_kia(
				-1, grp.group_id, ev.target_guard_id,
				ev.position, ev.created_tick, rid)

		"corpse_found":
			return CommandReport.make_area_searched(
				ev.source_guard_id, grp.group_id,
				ev.position, ev.radius, true, ev.created_tick, rid)

	return null


func _process_pending_events(grp: EnemyCommandGroup, pd: Dictionary,
		world: Array, tick: int, messages: Array) -> void:
	if grp.pending_events.is_empty():
		return

	# Only respond if not on cooldown.
	if tick - grp.last_strategy_tick < STRATEGY_COOLDOWN:
		return

	# Generate hypotheses from pending events (kept for legacy hypothesis display).
	for ev_obj in grp.pending_events:
		var new_hyps := _ai.generate_hypotheses(ev_obj as EnemyEvent, grp, world, tick)
		grp.active_hypotheses.append_array(new_hyps)
	grp.pending_events.clear()

	# Prune to top-4 hypotheses by priority.
	grp.active_hypotheses.sort_custom(func(a, b):
		return (a as TacticalHypothesis).priority > (b as TacticalHypothesis).priority)
	if grp.active_hypotheses.size() > 4:
		grp.active_hypotheses = grp.active_hypotheses.slice(0, 4)

	# ---- Strategy: reads picture, NOT patrols_dict --------------------------
	var strategy: String
	if grp.picture != null:
		strategy = _ai.select_strategy(grp, grp.picture, tick)
	else:
		# Fallback (channel not yet initialised — shouldn't happen post-initialize)
		strategy = "investigate_cautiously"

	grp.strategy           = strategy
	grp.last_strategy_tick = tick

	# ---- Roles: reads picture, NOT patrols_dict -----------------------------
	var new_assignments: Dictionary
	if grp.picture != null:
		new_assignments = _ai.assign_roles(grp, strategy, grp.picture, world,
										   tick, _next_assignment_id)
	else:
		new_assignments = {}

	_next_assignment_id += new_assignments.size() + 1

	for pid in new_assignments.keys():
		var p := pd.get(pid, null) as PatrolAgent
		if p == null or p.current_action == "engage":
			continue
		var new_a := new_assignments[pid] as TacticalAssignment
		# Don't pull a disciplined guard off a critical post for uncertain intel.
		var is_on_critical_post := p.tactical_role in ["objective_guard", "route_blocker"] \
			and p.current_assignment != null \
			and p.current_assignment.at_target(p.x, p.y)
		if is_on_critical_post and new_a.confidence < 0.55:
			continue
		grp.assignments[pid] = new_a

	# ---- Issue contracts to match new assignments ---------------------------
	_issue_contracts(grp, new_assignments, strategy, tick, pd)

	# ---- Log strategy decision (bulk mode only) -----------------------------
	if occupier_cmd_logger != null:
		occupier_cmd_logger.log_strategy_decision(
			grp, pd, strategy, new_assignments.size(), tick)

	# Build readable log line.
	var cmd_str := "#%d" % grp.commander_id if grp.commander_id >= 0 else "NONE"
	var bc_str  := ""
	if grp.picture != null:
		var bc := grp.picture.best_contact()
		if not bc.is_empty():
			bc_str = "  bc:(<%d,%d> c:%.0f%%)" % [
				bc["pos"].x, bc["pos"].y, bc["confidence"] * 100.0]
	messages.append("[CMD] Grp%d cmd:%s  %-24s q=%.0f%%%s" % [
		grp.group_id, cmd_str, strategy,
		grp.organization_quality * 100, bc_str])

# ============================================================================
# Contract management
# ============================================================================

func _issue_contracts(grp: EnemyCommandGroup, assignments: Dictionary,
		strategy: String, tick: int, pd: Dictionary = {}) -> void:
	# Snapshot existing reassignment counts before closing, so they carry
	# forward to the replacement contracts for the same guard.
	# Key: guard_id (int) → reassignments count so far.
	var prior_reassignments: Dictionary = {}
	for cid in grp.active_contracts.keys():
		var c := grp.active_contracts[cid] as ObjectiveContract
		prior_reassignments[c.assigned_actor] = \
			prior_reassignments.get(c.assigned_actor, 0) + c.reassignments + 1

	# Close existing non-standing contracts when strategy changes.
	var to_close: Array = []
	for cid in grp.active_contracts.keys():
		var c := grp.active_contracts[cid] as ObjectiveContract
		if c.objective_type != ObjectiveContract.TYPE_PROTECT_SITE:
			to_close.append(cid)
	for cid in to_close:
		grp.close_contract(cid, "cancelled", tick)

	# Issue a contract for each new assignment.
	for pid in assignments.keys():
		var a := assignments[pid] as TacticalAssignment
		var bc := grp.picture.best_contact() if grp.picture != null else {}
		var bc_pos: Vector2i  = bc.get("pos", a.target_position) if not bc.is_empty() else a.target_position
		var bc_conf: float    = bc.get("confidence", a.confidence) if not bc.is_empty() else a.confidence
		var bc_tick: int      = bc.get("tick_updated", tick) if not bc.is_empty() else tick

		var contract: ObjectiveContract = null
		var cid := grp.next_contract_id()

		match a.role:
			"objective_guard":
				contract = ObjectiveContract.make_protect_site(
					grp.group_id, pid, a.target_position, a.target_radius, tick, cid)
			"primary_investigator", "searcher", "flanker":
				contract = ObjectiveContract.make_search_area(
					grp.group_id, pid, bc_pos, a.target_radius,
					bc_conf, bc_tick, tick, cid, 40)
			"route_blocker":
				contract = ObjectiveContract.make_block_route(
					grp.group_id, pid, a.target_position, a.target_radius, tick, cid)
			"fallback_guard":
				contract = ObjectiveContract.make_regroup(
					grp.group_id, pid, a.target_position, tick, cid)

		if contract != null:
			# Carry forward accumulated reassignment count for this guard.
			contract.reassignments = prior_reassignments.get(pid, 0)
			grp.add_contract(contract)
			# Log to OccupierCommandLogger (bulk mode only).
			if occupier_cmd_logger != null:
				var guard := pd.get(pid, null) as PatrolAgent
				occupier_cmd_logger.log_contract_issued(
					grp, guard, contract, strategy, tick)


func _score_contracts(grp: EnemyCommandGroup, pd: Dictionary,
		tick: int) -> void:
	if grp.picture == null:
		return

	var bc := grp.picture.best_contact()

	for cid in grp.active_contracts.keys():
		var c := grp.active_contracts[cid] as ObjectiveContract
		var p := pd.get(c.assigned_actor, null) as PatrolAgent

		var on_target   := false
		var fresh_contact := false
		var contact_conf  := 0.0

		if p != null and p.is_alive():
			on_target = c.target_position != Vector2i(-1, -1) \
				and abs(p.x - c.target_position.x) + abs(p.y - c.target_position.y) <= int(c.target_radius)

		# Fresh contact = a report was delivered this tick anywhere near this contract area
		if grp.channel != null:
			for report_obj in grp.channel.delivered_this_tick:
				var r := report_obj as CommandReport
				if r.report_type in [CommandReport.TYPE_CONTACT_SIGHTED,
									  CommandReport.TYPE_CONTACT_HEARD,
									  CommandReport.TYPE_AREA_UNSAFE]:
					var dist: int = abs(r.location.x - c.target_position.x) \
						+ abs(r.location.y - c.target_position.y)
					if dist <= int(c.target_radius) + 3:
						fresh_contact = true
						contact_conf  = maxf(contact_conf, r.confidence)

		if not bc.is_empty():
			contact_conf = maxf(contact_conf, bc.get("confidence", 0.0) as float)

		c.tick_score(tick, on_target, fresh_contact, contact_conf)

		# Auto-close expired or hopelessly stale contracts.
		if c.is_expired(tick):
			if occupier_cmd_logger != null:
				occupier_cmd_logger.log_contract_closed(cid, c, "expired", tick)
			grp.close_contract(cid, "expired", tick)
		elif c.is_stale(tick) and c.score_so_far < -10.0:
			if occupier_cmd_logger != null:
				occupier_cmd_logger.log_contract_closed(cid, c, "cancelled", tick)
			grp.close_contract(cid, "cancelled", tick)

# ============================================================================
# Chaos and assignment sync
# ============================================================================

func _apply_chaos(grp: EnemyCommandGroup, pd: Dictionary) -> void:
	if grp.chaos_level < 0.05:
		return
	var chaos_ticks := roundi(grp.chaos_level * 7.0)
	for pid in grp.member_ids:
		var p := pd.get(pid, null) as PatrolAgent
		if p == null or not p.is_alive():
			continue
		if p.current_action == "engage" or p.belief.is_active():
			continue
		if p.discipline > 0.75 and grp.chaos_level < 0.65 \
				and p.tactical_role in ["objective_guard", "route_blocker"] \
				and p.current_assignment != null \
				and p.current_assignment.at_target(p.x, p.y):
			continue
		p.chaos_timer = maxi(p.chaos_timer, chaos_ticks)


func _sync_assignments(grp: EnemyCommandGroup, pd: Dictionary,
		tick: int) -> void:
	for pid in grp.assignments.keys():
		var p := pd.get(pid, null) as PatrolAgent
		if p == null or not p.is_alive():
			continue
		var a := grp.assignments[pid] as TacticalAssignment
		if not a.is_valid(tick):
			continue
		if p.current_action == "engage":
			continue
		if p.suspicion > 0.70 and p.belief.confidence > 0.40:
			continue
		p.current_assignment = a
		p.tactical_role      = a.role

		# Also sync the ObjectiveContract so guards carry their current objective.
		var guard_contracts := grp.contracts_for_guard(pid)
		if not guard_contracts.is_empty():
			# Prefer the most recently issued contract.
			var newest: ObjectiveContract = guard_contracts[0]
			for c in guard_contracts:
				if (c as ObjectiveContract).tick_issued > newest.tick_issued:
					newest = c as ObjectiveContract
			p.active_contract = newest
		else:
			p.active_contract = null

# ============================================================================
# Rank and group assignment (called once at initialize)
# ============================================================================

func _assign_ranks_and_groups(patrols: Array) -> void:
	var road_guards:     Array = []
	var building_guards: Array = []

	for p_obj in patrols:
		var p := p_obj as PatrolAgent
		if p.guard_group == "building":
			building_guards.append(p)
		else:
			road_guards.append(p)

	_setup_group(0, road_guards,     false)
	_setup_group(1, building_guards, true)


func _setup_group(gid: int, guards: Array, is_formal_unit: bool) -> void:
	if guards.is_empty():
		return

	var grp            := EnemyCommandGroup.new()
	grp.group_id       = gid
	grp.organization_quality = 1.0 if is_formal_unit else 0.75

	for p_obj in guards:
		var p := p_obj as PatrolAgent
		p.command_group_id = gid
		grp.member_ids.append(p.id)

		match p.guard_type:
			"commander":
				p.rank             = "commander"
				p.structural_role  = "commander"
				p.can_command      = true
				p.discipline       = 0.95
				grp.commander_id   = p.id
			"interior":
				p.rank             = "veteran"
				p.structural_role  = "objective_guard"
				p.discipline       = 0.82
			"perimeter":
				p.rank             = "guard"
				p.structural_role  = "sentry"
				p.discipline       = 0.75
			_:
				p.rank             = _random_rank()
				p.structural_role  = "patrolman"
				p.discipline       = randf_range(0.55, 0.80)

		p.communication_quality = randf_range(0.70, 1.0)

	if is_formal_unit and grp.commander_id < 0 and not guards.is_empty():
		var best_guard    := guards[0] as PatrolAgent
		var best_rank_val := _rank_value(best_guard.rank)
		for p_obj in guards:
			var p := p_obj as PatrolAgent
			if _rank_value(p.rank) > best_rank_val:
				best_rank_val = _rank_value(p.rank)
				best_guard    = p
		best_guard.rank        = "squad_leader"
		best_guard.can_command = true
		grp.commander_id       = best_guard.id

	groups[gid] = grp


func _random_rank() -> String:
	var r := randf()
	if r < 0.07: return "veteran"
	if r < 0.38: return "guard"
	return "recruit"


func _rank_value(rank: String) -> int:
	match rank:
		"commander":    return 5
		"squad_leader": return 4
		"veteran":      return 3
		"guard":        return 2
		"recruit":      return 1
	return 0

# ============================================================================
# Debug summary (called by DebugUI)
# ============================================================================

func debug_summary() -> Array:
	var lines: Array = []
	for grp_obj in groups.values():
		var grp := grp_obj as EnemyCommandGroup
		var cmd_str := "cmd:#%d" % grp.commander_id if grp.commander_id >= 0 else "cmd:NONE"
		lines.append("Grp%d %s  strat:%-22s  q=%.0f%%  chaos=%.2f  delay=%d" % [
			grp.group_id, cmd_str, grp.strategy if grp.strategy != "" else "none",
			grp.organization_quality * 100, grp.chaos_level, grp.command_delay])
		if not grp.active_hypotheses.is_empty():
			var h := grp.active_hypotheses[0] as TacticalHypothesis
			lines.append("  hyp: %s  pos(%d,%d)  r=%.0f  c=%.0f%%" % [
				h.hypothesis_type, h.position.x, h.position.y,
				h.radius, h.confidence * 100])
		if grp.picture != null:
			lines.append("  " + grp.picture.debug_summary(0))
		if grp.channel != null:
			lines.append("  " + grp.channel.debug_label())
		if not grp.active_contracts.is_empty():
			lines.append("  contracts: %d active  %d completed" % [
				grp.active_contracts.size(), grp.completed_contracts.size()])
	return lines


## Returns combined data for the debug command overlay.
## Returns: {
##   "groups": [ {group_id, picture, channel, contracts, strategy, ...} ]
## }
func get_command_debug_data() -> Dictionary:
	var out: Dictionary = {"groups": []}
	for grp_obj in groups.values():
		var grp := grp_obj as EnemyCommandGroup
		out["groups"].append({
			"group_id":            grp.group_id,
			"commander_id":        grp.commander_id,
			"strategy":            grp.strategy,
			"organization_quality":grp.organization_quality,
			"chaos_level":         grp.chaos_level,
			"command_delay":       grp.command_delay,
			"picture":             grp.picture,
			"channel":             grp.channel,
			"active_contracts":    grp.active_contracts,
			"completed_contracts": grp.completed_contracts,
			"member_ids":          grp.member_ids,
		})
	return out
