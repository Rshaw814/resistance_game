extends Node

# Fires a strategic tick every SIM_TICK_INTERVAL seconds.
# Real-time player movement and combat are handled in Main.gd _physics_process / _process.

var _timer: Timer
var paused: bool = false

signal pre_tick(tick: int)
signal post_tick(tick: int)

func _ready() -> void:
	_timer = Timer.new()
	_timer.wait_time = Constants.SIM_TICK_INTERVAL
	_timer.autostart = true
	_timer.timeout.connect(_on_tick)
	add_child(_timer)

func _on_tick() -> void:
	if paused:
		return
	pre_tick.emit(GameWorld.sim_tick + 1)
	GameWorld.advance_tick()
	post_tick.emit(GameWorld.sim_tick)

func set_tick_interval(seconds: float) -> void:
	_timer.wait_time = seconds

func pause() -> void:
	paused = true

func unpause() -> void:
	paused = false

func force_tick() -> void:
	_on_tick()
