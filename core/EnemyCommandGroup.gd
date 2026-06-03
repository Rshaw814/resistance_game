class_name EnemyCommandGroup
extends RefCounted

# ============================================================================
# EnemyCommandGroup — the persistent state of one enemy tactical unit.
#
# A command group is a set of guards that share a commander, a priority
# objective, and a current strategy.  Groups are set up once at mission start
# by EnemyCommandSystem.initialize() and persist for the whole mission.
#
# Killing the commander degrades organization_quality, slows command_delay,
# and promotes the next-highest-rank guard to acting commander (with
# further quality loss for each additional casualty).
# ============================================================================

var group_id:             int      = 0
var member_ids:           Array    = []   # Array[int] — patrol IDs

# ID of the currently-active commander in this group.
# Stale (dead) commander is detected and replaced in EnemyCommandSystem._tick_group().
var commander_id:         int      = -1

# Current high-level strategy string.  Set by EnemyCommanderAI.select_strategy().
var strategy:             String   = ""

# Active tactical hypotheses for this group.  Array[TacticalHypothesis].
var active_hypotheses:    Array    = []

# Events waiting to be processed by the commander.  Array[EnemyEvent].
# Populated by EnemyCommandSystem._distribute_event(), consumed by
# _process_pending_events() once command_delay reaches 0.
var pending_events:       Array    = []

# Ticks remaining until the commander can respond to pending events.
# Counts down each tick.  While > 0 guards are still in chaos phase.
var command_delay:        int      = 0

# Accumulated chaos level [0..1].  Decays by 0.08/tick.
# Guards in this group receive chaos_timer proportional to this value.
var chaos_level:          float    = 0.0

# Grid tile of the priority objective (command building, key asset, etc.).
var priority_objective:   Vector2i = Vector2i(-1, -1)

# Per-guard tactical assignments.  Dictionary: int(patrol_id) → TacticalAssignment.
var assignments:          Dictionary = {}

# Quality multiplier [0..1].  Starts at 1.0; degraded by 35% each time the
# commander is killed and replaced.  Affects assignment quality and delay.
var organization_quality: float    = 1.0

# Tick the last strategy update was issued (for throttling / debug).
var last_strategy_tick:   int      = -999

# ---- Hierarchical command system --------------------------------------------
# Communication channel: guards → commander.  All reports flow through here.
var channel: CommandChannel = null

# Commander's imperfect battlefield picture built only from delivered reports.
var picture: CommandPicture = null

# Active objective contracts issued by the commander (contract_id → ObjectiveContract).
var active_contracts: Dictionary = {}

# Historical contracts (completed / cancelled) kept for scoring and debug.
var completed_contracts: Array = []

# Monotonic counter for generating contract IDs.
var _next_contract_id: int = 0

# Monotonic counter for generating report IDs.
var _next_report_id: int = 0

# ---- Commander lookup -------------------------------------------------------

# Return the currently living commander, or the best available substitute.
# Must be called with the patrols lookup dict from EnemyCommandSystem.
func find_living_commander(patrols_dict: Dictionary) -> PatrolAgent:
	# Current commander still alive?
	if commander_id >= 0 and patrols_dict.has(commander_id):
		var curr := patrols_dict[commander_id] as PatrolAgent
		if curr.is_alive():
			return curr

	# Promote the best available guard (highest rank, prefer can_command flag).
	var best: PatrolAgent        = null
	var best_score: int          = -1
	for pid in member_ids:
		if not patrols_dict.has(pid):
			continue
		var p := patrols_dict[pid] as PatrolAgent
		if not p.is_alive():
			continue
		var sc := _rank_priority(p)
		if sc > best_score:
			best_score = sc
			best       = p
	return best

# ---- Channel / picture initialisation --------------------------------------

func init_command_channel() -> void:
	channel = CommandChannel.new()
	picture = CommandPicture.new()

# ---- Contract management ----------------------------------------------------

func next_contract_id() -> int:
	_next_contract_id += 1
	return _next_contract_id

func next_report_id() -> int:
	_next_report_id += 1
	return _next_report_id

func add_contract(contract: ObjectiveContract) -> void:
	active_contracts[contract.contract_id] = contract

func close_contract(contract_id: int, result: String, tick: int) -> void:
	if active_contracts.has(contract_id):
		var c: ObjectiveContract = active_contracts[contract_id]
		c.close(result, tick)
		completed_contracts.append(c)
		active_contracts.erase(contract_id)

func contracts_for_guard(guard_id: int) -> Array:
	var out: Array = []
	for c in active_contracts.values():
		if c.assigned_actor == guard_id:
			out.append(c)
	return out

func has_active_contract_of_type(type: String) -> bool:
	for c in active_contracts.values():
		if c.objective_type == type:
			return true
	return false

# ---- Assignment management --------------------------------------------------

func get_assignment(pid: int) -> TacticalAssignment:
	return assignments.get(pid, null) as TacticalAssignment

func clear_expired_assignments(tick: int) -> void:
	var expired: Array = []
	for pid in assignments.keys():
		var a := assignments[pid] as TacticalAssignment
		if not a.is_valid(tick):
			expired.append(pid)
	for pid in expired:
		assignments.erase(pid)

# ---- Helpers ----------------------------------------------------------------

func _rank_priority(p: PatrolAgent) -> int:
	var base := 0
	match p.rank:
		"commander":    base = 5
		"squad_leader": base = 4
		"veteran":      base = 3
		"guard":        base = 2
		"recruit":      base = 1
	return base + (3 if p.can_command else 0)
