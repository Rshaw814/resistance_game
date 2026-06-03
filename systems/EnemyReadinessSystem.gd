class_name EnemyReadinessSystem
extends RefCounted

# ============================================================================
# EnemyReadinessSystem — global enemy alert level separate from per-guard state.
#
# Readiness is a 0–100 float.  It rises when significant events occur (shots
# fired, objectives attacked, guards killed) and decays slowly each tick.
# Higher readiness widens guard senses and extends hunt durations globally.
#
# MissionDataLogger reads this for true-state logging.
# PatrolAgent (future) can read hunt_duration_bonus() / vision_radius_bonus().
# ============================================================================

# ---- Gain constants --------------------------------------------------------
const GAIN_GUARD_KILLED:            float = 12.0
const GAIN_GUARD_ALERTED:           float = 4.0
const GAIN_OPERATIVE_DETECTED:      float = 6.0
const GAIN_OBJECTIVE_DESTROYED:     float = 15.0
const GAIN_COMMAND_CENTER_ATTACKED: float = 20.0
const GAIN_EXPLOSION:               float = 18.0

# ---- Decay -----------------------------------------------------------------
const DECAY_PER_TICK: float = 0.06   # readiness points lost per tick (~1700 ticks to drain from 100)

# ---- State -----------------------------------------------------------------
var readiness:          float  = 0.0
var last_change_reason: String = ""
var last_change_tick:   int    = 0


# =============================================================================
# Public API
# =============================================================================

## Add readiness for an event.  Clamped to [0, 100].
func add(amount: float, reason: String, tick: int) -> void:
	readiness          = clampf(readiness + amount, 0.0, 100.0)
	last_change_reason = reason
	last_change_tick   = tick


## Called once per sim tick to slowly decay readiness.
func tick_decay() -> void:
	readiness = maxf(0.0, readiness - DECAY_PER_TICK)


## Four-tier string for logging and AI queries.
##   relaxed  0–20
##   alert   20–50
##   active  50–80
##   emergency 80–100
func get_tier() -> String:
	if readiness >= 80.0:
		return "emergency"
	if readiness >= 50.0:
		return "active"
	if readiness >= 20.0:
		return "alert"
	return "relaxed"


## Extra hunt ticks granted to guards based on readiness tier.
func hunt_duration_bonus() -> int:
	if readiness >= 80.0:
		return 12
	if readiness >= 50.0:
		return 6
	if readiness >= 20.0:
		return 2
	return 0


## Extra vision tile radius based on readiness tier.
func vision_radius_bonus() -> int:
	return 1 if readiness >= 50.0 else 0


## Snapshot for MissionDataLogger (true state).
func get_log_state() -> Dictionary:
	return {
		"readiness":           snappedf(readiness, 0.1),
		"tier":                get_tier(),
		"last_reason":         last_change_reason,
		"last_change_tick":    last_change_tick,
	}
