class_name GymBase
extends RefCounted

const GymWorld = preload("res://gyms/GymWorld.gd")
const GymActor = preload("res://gyms/GymActor.gd")

## Abstract base class for all training gym scenarios.
##
## Subclasses implement the four abstract methods:
##   _do_reset(rng_seed)  — set up world, actors, objectives
##   _do_step()           — advance one tick, update actor states, return reward
##   _is_done()           — return true when the episode should end
##   _collect_ground_truth() — return a dict of true world state for logging
##
## The main API (reset / step / is_finished) wraps those with bookkeeping
## (tick counter, episode history, termination, logging hooks).
##
## Supports two operating modes:
##   AUTO   — _do_step() uses internal heuristics for all actors (dataset collection)
##   INJECT — caller provides action dicts per actor, _do_step() applies them (RL)
##
## BeliefLogger and TrainingDatasetExporter are optional: attach them via
## attach_logger() / attach_exporter() and they'll be called at the right points.

# ---------------------------------------------------------------------------
# Mode
# ---------------------------------------------------------------------------

enum Mode { AUTO = 0, INJECT = 1 }

var mode: int = Mode.AUTO

# ---------------------------------------------------------------------------
# Episode parameters (set before reset)
# ---------------------------------------------------------------------------

var max_ticks:      int  = 200
var map_seed:       int  = 0
var episode_index:  int  = 0   # incremented by reset()
var gym_name:       String = "GymBase"

# ---------------------------------------------------------------------------
# Runtime state
# ---------------------------------------------------------------------------

var world:  GymWorld  = null
var actors: Array     = []   # Array[GymActor]
var tick:   int       = 0
var done:   bool      = false
var result: String    = "running"   # "success", "failed", "timeout"

## Cumulative reward for the current episode.
var total_reward: float = 0.0
## Per-tick reward history (cleared on reset).
var reward_history: Array = []

# ---------------------------------------------------------------------------
# Injected actions (INJECT mode only)
# ---------------------------------------------------------------------------

## actor_id → action dict  (consumed each step)
var _pending_actions: Dictionary = {}

# ---------------------------------------------------------------------------
# Attached components (optional)
# ---------------------------------------------------------------------------

var _logger:   RefCounted = null   # BeliefLogger
var _exporter: RefCounted = null   # TrainingDatasetExporter

# ---------------------------------------------------------------------------
# RNG
# ---------------------------------------------------------------------------

var _rng: RandomNumberGenerator = null


# =============================================================================
# Setup
# =============================================================================

func _init() -> void:
	_rng = RandomNumberGenerator.new()
	world = GymWorld.new()


# =============================================================================
# Optional component attachment
# =============================================================================

func attach_logger(logger: RefCounted) -> void:
	_logger = logger


func attach_exporter(exporter: RefCounted) -> void:
	_exporter = exporter


# =============================================================================
# Public API
# =============================================================================

## Reset the environment for a new episode.
## Returns the initial observation dict.
func reset(rng_seed: int = -1) -> Dictionary:
	if rng_seed < 0:
		rng_seed = map_seed + episode_index * 1337
	_rng.seed = rng_seed
	map_seed  = rng_seed

	tick          = 0
	done          = false
	result        = "running"
	total_reward  = 0.0
	reward_history.clear()
	actors.clear()
	_pending_actions.clear()

	_do_reset(rng_seed)

	episode_index += 1

	if _logger != null and _logger.has_method("begin_episode"):
		_logger.call("begin_episode", episode_index, gym_name, rng_seed)

	return _observe()


## Step the simulation one tick.
## injected_actions: {actor_id: {action, ...}}  — used in INJECT mode.
## Returns {obs, reward, done, info}.
func step(injected_actions: Dictionary = {}) -> Dictionary:
	if done:
		return {"obs": _observe(), "reward": 0.0, "done": true, "info": {"result": result}}

	_pending_actions = injected_actions

	var reward := _do_step()
	tick += 1
	total_reward += reward
	reward_history.append(snappedf(reward, 0.001))

	# Increment ticks_alive for all living actors
	for a in actors:
		var ac := a as GymActor
		if ac.alive:
			ac.ticks_alive += 1

	# Termination check
	if _is_done() or tick >= max_ticks:
		done = true
		if result == "running":
			result = "timeout"
		_on_episode_end()

	var obs := _observe()

	if _logger != null and _logger.has_method("log_tick"):
		_logger.call("log_tick", tick, actors, _collect_ground_truth())

	return {"obs": obs, "reward": reward, "done": done, "info": {"result": result, "tick": tick}}


func is_finished() -> bool:
	return done


## Inject an action for a specific actor (INJECT mode helper).
func inject_action(actor_id: int, action: Dictionary) -> void:
	_pending_actions[actor_id] = action


## Return the current reward without stepping.
func peek_reward() -> float:
	return _do_reward()


# =============================================================================
# Abstract interface — override in subclasses
# =============================================================================

## Set up world, actors, and objectives for a new episode.
## Subclasses MUST call  world.generate_*()  and populate  actors.
func _do_reset(rng_seed: int) -> void:
	push_error("GymBase._do_reset() not implemented in %s" % gym_name)


## Advance one simulation tick. Returns the per-tick reward.
## In AUTO mode: runs all actor heuristics.
## In INJECT mode: applies _pending_actions then updates world.
func _do_step() -> float:
	push_error("GymBase._do_step() not implemented in %s" % gym_name)
	return 0.0


## Return true when the episode should terminate early (before max_ticks).
func _is_done() -> bool:
	return false


## Return a ground-truth state dict for logging / reward shaping.
func _collect_ground_truth() -> Dictionary:
	return {}


## Compute per-tick reward signal.  Called by peek_reward() and subclasses.
func _do_reward() -> float:
	return 0.0


# =============================================================================
# Observation builder (base version — subclasses may extend)
# =============================================================================

## Build an observation dict from all actors' current states.
func _observe() -> Dictionary:
	var actor_obs: Array = []
	for a in actors:
		var ac := a as GymActor
		actor_obs.append(ac.to_dict())
	return {
		"tick":       tick,
		"max_ticks":  max_ticks,
		"done":       done,
		"result":     result,
		"actors":     actor_obs,
	}


# =============================================================================
# Episode lifecycle hooks
# =============================================================================

func _on_episode_end() -> void:
	if _logger != null and _logger.has_method("end_episode"):
		_logger.call("end_episode", episode_index, result, tick, total_reward)
	if _exporter != null and _exporter.has_method("record_episode"):
		_exporter.call("record_episode", episode_index, result, tick, total_reward,
				actors, _collect_ground_truth(), reward_history)


# =============================================================================
# Actor helpers for subclasses
# =============================================================================

## Return the first actor with the given faction and role, or null.
func get_actor(faction: String, role: String = "") -> GymActor:
	for a in actors:
		var ac := a as GymActor
		if ac.faction == faction and (role == "" or ac.role == role):
			return ac
	return null


## Return all actors in a faction.
func get_actors_by_faction(faction: String) -> Array:
	var out: Array = []
	for a in actors:
		var ac := a as GymActor
		if ac.faction == faction:
			out.append(ac)
	return out


## Return all living actors.
func get_alive_actors() -> Array:
	var out: Array = []
	for a in actors:
		var ac := a as GymActor
		if ac.alive:
			out.append(ac)
	return out


## Return the pending action for actor_id (or empty dict if none injected).
func _get_action(actor_id: int) -> Dictionary:
	return _pending_actions.get(actor_id, {}) as Dictionary


## Detect collision between two actors at the same cell.
## Returns true if any two actors from different factions overlap.
func _check_captures() -> Array:
	var captures: Array = []
	for i in range(actors.size()):
		var a := actors[i] as GymActor
		if not a.alive: continue
		for j in range(i + 1, actors.size()):
			var b := actors[j] as GymActor
			if not b.alive: continue
			if a.faction == b.faction: continue
			if a.pos == b.pos:
				captures.append({"a": a, "b": b})
	return captures


# =============================================================================
# Summary
# =============================================================================

func summary() -> String:
	return "[%s ep=%d tick=%d/%d result=%s reward=%.2f actors=%d]" % [
		gym_name, episode_index, tick, max_ticks,
		result, total_reward, actors.size()]
