class_name MissionManager
extends RefCounted

# ============================================================================
# MissionManager — ground-truth orchestrator for a structured mission.
#
# Holds all MissionObjective instances and tracks mission phase.
# MissionDataLogger is allowed to read true state via get_log_state().
# ResistanceCommanderAI must NEVER read MissionManager directly — it reads
# only ResistanceWorldModel.discovered_objectives.
#
# Phase flow:
#   recon → preparation → assault → extraction → complete | failed
# ============================================================================

# ---- Phase constants --------------------------------------------------------
const PHASE_RECON:       String = "recon"
const PHASE_PREPARATION: String = "preparation"
const PHASE_ASSAULT:     String = "assault"
const PHASE_EXTRACTION:  String = "extraction"
const PHASE_COMPLETE:    String = "complete"
const PHASE_FAILED:      String = "failed"

# ---- Phase tracking ---------------------------------------------------------
var phase:              String = PHASE_RECON
var phase_started_tick: int    = 0

# ---- Objectives (Array[MissionObjective]) -----------------------------------
var objectives: Array = []

# ---- Outcome flags (true state — MissionDataLogger only) -------------------
var command_center_captured:    bool  = false
var barracks_destroyed:         bool  = false
var reinforcement_disabled:     bool  = false   # mirrors barracks_destroyed
var prison_rescued:             bool  = false
var operatives_freed:           int   = 0
var armory_destroyed:           bool  = false   # sabotage_armory completed
var armory_captured:            bool  = false   # capture_armory captured
var enemy_weapon_modifier:      float = 1.0     # <1.0 if armory/cache sabotaged
var resistance_weapon_modifier: float = 1.0     # >1.0 if armory captured
# Extended site effects
var radio_disabled:             bool  = false   # radio tower destroyed
var fuel_sabotaged:             bool  = false   # fuel depot sabotaged
var power_sabotaged:            bool  = false   # power station sabotaged
var motor_pool_destroyed:       bool  = false   # motor pool destroyed
var detention_liberated:        bool  = false   # detention facility liberated
var supply_raided:              bool  = false   # supply cache raided
var watchtowers_destroyed:      int   = 0       # count of watchtower posts taken
var checkpoints_cleared:        int   = 0       # count of checkpoints cleared
var safe_house_secured:         bool  = false   # safe house secured
var grain_silo_captured:        bool  = false   # grain silo captured

# ---- Pending physical effects — drained by GameWorld.advance_tick() --------
# Each entry: { "type": String, "data": Variant }
var pending_effects: Array = []

# ---- Reinforcement tracking -------------------------------------------------
var reinforcements_spawned:     int   = 0

# ---- Derived counts (updated by _recount) -----------------------------------
var completed_objectives_n: int = 0
var discovered_objectives_n: int = 0


# =============================================================================
# Objective management
# =============================================================================

func add_objective(obj: MissionObjective) -> void:
	objectives.append(obj)
	_recount()


func get_objective(obj_type: String) -> MissionObjective:
	for o_obj in objectives:
		var o := o_obj as MissionObjective
		if o != null and o.objective_type == obj_type:
			return o
	return null


## All objectives the ground truth has marked discovered or beyond.
func get_discovered_objectives() -> Array:
	var out: Array = []
	for o_obj in objectives:
		var o := o_obj as MissionObjective
		if o != null and o.state != MissionObjective.STATE_UNDISCOVERED:
			out.append(o)
	return out


## Mark an objective discovered (ground truth).
## Returns true if the state actually changed.
func discover_objective(obj_type: String, tick: int) -> bool:
	var o := get_objective(obj_type)
	if o == null or o.discovered:
		return false
	o.discover(tick)
	_recount()
	return true


## Attempt to complete an objective.  Validates that the actor is within the
## objective's interaction_radius before applying effects.
## Returns true if the objective was successfully completed.
func complete_building_objective(obj_type: String,
		actor_tile: Vector2i, tick: int) -> bool:
	var o := get_objective(obj_type)
	if o == null or o.completed or o.failed:
		return false
	if not o.in_range(actor_tile):
		return false
	o.complete(tick)
	_apply_effect(obj_type, tick)
	_recount()
	return true


## Per-tick phase update — called from GameWorld.advance_tick().
func tick_phase_update(tick: int) -> void:
	match phase:
		PHASE_RECON:
			# Move to preparation when any secondary objective is discovered.
			for o_obj in objectives:
				var o := o_obj as MissionObjective
				if o == null or o.required:
					continue
				if o.state != MissionObjective.STATE_UNDISCOVERED:
					_set_phase(PHASE_PREPARATION, tick)
					return

		PHASE_PREPARATION:
			# Move to assault when the command center is discovered.
			var cmd := get_objective(MissionObjective.TYPE_CAPTURE_COMMAND)
			if cmd != null and cmd.discovered:
				_set_phase(PHASE_ASSAULT, tick)

		PHASE_ASSAULT:
			# Move to extraction when command center captured.
			if command_center_captured:
				_set_phase(PHASE_EXTRACTION, tick)

		PHASE_EXTRACTION:
			pass   # GameWorld or ResistanceMissionAIController sets COMPLETE/FAILED

		PHASE_COMPLETE, PHASE_FAILED:
			pass


## True if all required objectives are completed.
func required_objectives_complete() -> bool:
	for o_obj in objectives:
		var o := o_obj as MissionObjective
		if o != null and o.required and not o.completed:
			return false
	return true


## Full true-state snapshot for MissionDataLogger.
func get_log_state() -> Dictionary:
	var active_n: int = 0
	for o_obj in objectives:
		var o := o_obj as MissionObjective
		if o != null and o.state == MissionObjective.STATE_ACTIVE:
			active_n += 1
	return {
		"phase":                    phase,
		"command_center_captured":  1 if command_center_captured else 0,
		"barracks_destroyed":       1 if barracks_destroyed else 0,
		"reinforcement_disabled":   1 if reinforcement_disabled else 0,
		"prison_rescued":           1 if prison_rescued else 0,
		"operatives_freed":         operatives_freed,
		"armory_destroyed":         1 if armory_destroyed else 0,
		"armory_captured":          1 if armory_captured else 0,
		"enemy_weapon_modifier":      snappedf(enemy_weapon_modifier, 0.01),
		"resistance_weapon_modifier": snappedf(resistance_weapon_modifier, 0.01),
		"reinforcements_spawned":     reinforcements_spawned,
		"radio_disabled":             1 if radio_disabled else 0,
		"fuel_sabotaged":             1 if fuel_sabotaged else 0,
		"power_sabotaged":            1 if power_sabotaged else 0,
		"motor_pool_destroyed":       1 if motor_pool_destroyed else 0,
		"detention_liberated":        1 if detention_liberated else 0,
		"supply_raided":              1 if supply_raided else 0,
		"watchtowers_destroyed":      watchtowers_destroyed,
		"checkpoints_cleared":        checkpoints_cleared,
		"safe_house_secured":         1 if safe_house_secured else 0,
		"grain_silo_captured":        1 if grain_silo_captured else 0,
		"completed_objectives_n":     completed_objectives_n,
		"discovered_objectives_n":    discovered_objectives_n,
		"active_objectives_n":        active_n,
	}


# =============================================================================
# Private
# =============================================================================

func _set_phase(new_phase: String, tick: int) -> void:
	phase              = new_phase
	phase_started_tick = tick


func _apply_effect(obj_type: String, tick: int) -> void:
	if obj_type == MissionObjective.TYPE_CAPTURE_COMMAND:
		command_center_captured = true

	elif obj_type == MissionObjective.TYPE_DESTROY_BARRACKS:
		barracks_destroyed     = true
		reinforcement_disabled = true

	elif obj_type == MissionObjective.TYPE_RESCUE_PRISONERS:
		prison_rescued   = true
		operatives_freed += randi_range(5, 8)

	elif obj_type == MissionObjective.TYPE_SABOTAGE_ARMORY:
		armory_destroyed      = true
		enemy_weapon_modifier = minf(enemy_weapon_modifier, 0.55)
		var cap := get_objective(MissionObjective.TYPE_CAPTURE_ARMORY)
		if cap != null and not cap.completed:
			cap.fail(tick)

	elif obj_type == MissionObjective.TYPE_CAPTURE_ARMORY:
		armory_captured            = true
		resistance_weapon_modifier = 1.50
		var sab := get_objective(MissionObjective.TYPE_SABOTAGE_ARMORY)
		if sab != null and not sab.completed:
			sab.fail(tick)

	# ---- Extended site effects -----------------------------------------------

	elif obj_type == MissionObjective.TYPE_DESTROY_RADIO_TOWER:
		# Guards lose cross-map belief sharing — each patrol now acts on its own
		# intel only. Isolated guards are far slower to converge on a target.
		radio_disabled = true

	elif obj_type == MissionObjective.TYPE_SABOTAGE_FUEL_DEPOT:
		# Roving road patrols are recalled. GameWorld removes up to 2 non-building
		# guards from the patrol list next tick.
		fuel_sabotaged = true
		pending_effects.append({"type": "remove_road_patrols", "data": 2})

	elif obj_type == MissionObjective.TYPE_CAPTURE_GRAIN_SILO:
		# Elevated overwatch denied. Pure flag — future sensor layer can use this.
		grain_silo_captured = true

	elif obj_type == MissionObjective.TYPE_SABOTAGE_POWER:
		# Guards forget faster: GameWorld will call an extra belief.tick_decay()
		# on every patrol each tick until end of mission.
		power_sabotaged = true

	elif obj_type == MissionObjective.TYPE_DESTROY_MOTOR_POOL:
		# Vehicle patrols withdrawn — GameWorld removes up to 3 non-building guards.
		motor_pool_destroyed = true
		pending_effects.append({"type": "remove_road_patrols", "data": 3})

	elif obj_type == MissionObjective.TYPE_LIBERATE_DETENTION:
		# Larger haul of freed fighters than a standard prison break.
		detention_liberated  = true
		operatives_freed    += randi_range(3, 6)

	elif obj_type == MissionObjective.TYPE_RAID_SUPPLY_CACHE:
		# Guards can no longer resupply — stacks a further 10 % penalty on top
		# of any armory effect already in place.
		supply_raided         = true
		enemy_weapon_modifier = enemy_weapon_modifier * 0.90

	elif obj_type == MissionObjective.TYPE_DESTROY_WATCHTOWER:
		# Remove the guard(s) stationed near this watchtower.
		watchtowers_destroyed += 1
		var o := get_objective(obj_type)
		if o != null:
			pending_effects.append({"type": "kill_guards_near", "data": o.position})

	elif obj_type == MissionObjective.TYPE_CLEAR_CHECKPOINT:
		# Remove checkpoint guards and open the corridor.
		checkpoints_cleared += 1
		var o := get_objective(obj_type)
		if o != null:
			pending_effects.append({"type": "kill_guards_near", "data": o.position})

	elif obj_type == MissionObjective.TYPE_SECURE_SAFE_HOUSE:
		# Resistance locates a previously unknown secondary — promote one
		# undiscovered objective to STATE_KNOWN so operatives will seek it out.
		safe_house_secured = true
		for o_obj in objectives:
			var o := o_obj as MissionObjective
			if o != null and o.state == MissionObjective.STATE_UNDISCOVERED \
					and not o.required:
				o.make_known(tick)
				break


func _recount() -> void:
	completed_objectives_n  = 0
	discovered_objectives_n = 0
	for o_obj in objectives:
		var o := o_obj as MissionObjective
		if o == null:
			continue
		if o.completed:
			completed_objectives_n += 1
		if o.state != MissionObjective.STATE_UNDISCOVERED:
			discovered_objectives_n += 1
