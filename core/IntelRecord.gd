class_name IntelRecord
extends RefCounted

var x: int
var y: int
var confidence: float       # 0.0–1.0; decays each tick
var terrain: String = "unknown"
var base_level: int = 0
var has_patrol: bool = false
var patrol_alert_state: String = "patrol"
var has_resistance: bool = false
var tick_observed: int = 0  # sim tick when last updated

const DECAY_RATE: float = 0.04   # per tick when not in LOS
const FRESH_THRESHOLD: float = 0.60
const STALE_THRESHOLD: float = 0.05

func _init(gx: int, gy: int) -> void:
	x = gx
	y = gy

func update(tile: Tile, patrol_ref = null, tick: int = 0) -> void:
	confidence = 1.0
	tick_observed = tick
	terrain = tile.terrain
	base_level = tile.base_level
	has_patrol = patrol_ref != null
	if patrol_ref:
		patrol_alert_state = patrol_ref.alert_state

func decay(ticks: int = 1) -> void:
	confidence = maxf(0.0, confidence - DECAY_RATE * ticks)

func is_fresh() -> bool:
	return confidence >= FRESH_THRESHOLD

func is_stale() -> bool:
	return confidence >= STALE_THRESHOLD and not is_fresh()

func is_unknown() -> bool:
	return confidence < STALE_THRESHOLD
