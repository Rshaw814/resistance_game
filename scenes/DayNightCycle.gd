extends Node

# Drives the directional sun + ambient lighting from GameWorld.time_of_day().
# The civilian schedules already run on the same clock, so visuals and behaviour
# stay in sync automatically.

@onready var _sun: DirectionalLight3D = get_node_or_null("../DirectionalLight3D")
@onready var _env: WorldEnvironment   = get_node_or_null("../WorldEnvironment")

# Day vs night colour grading.
const DAY_LIGHT:   Color = Color(1.00, 0.96, 0.88)
const DUSK_LIGHT:  Color = Color(1.00, 0.70, 0.45)
const NIGHT_AMBIENT: Color = Color(0.10, 0.12, 0.20)
const DAY_AMBIENT:   Color = Color(0.30, 0.32, 0.38)


func _process(_delta: float) -> void:
	if _sun == null:
		return
	var t: float = GameWorld.time_of_day()
	# Phase: dawn(0.25)=0, noon(0.5)=PI/2, dusk(0.75)=PI, night negative.
	var phase: float = (t - 0.25) * TAU
	var elev: float  = sin(phase)            # >0 during day, <0 at night
	var day: float   = clampf(elev, 0.0, 1.0)

	# Sun arc: tilt down toward noon, sweep azimuth through the day.
	_sun.rotation.x = -lerpf(0.05, PI * 0.5, day)
	_sun.rotation.y = t * TAU
	_sun.light_energy = 0.15 + day * 1.05
	# Warm the light near dawn/dusk (low sun), neutral at noon.
	_sun.light_color = DUSK_LIGHT.lerp(DAY_LIGHT, day)
	_sun.shadow_enabled = day > 0.05

	if _env != null and _env.environment != null:
		var e := _env.environment
		e.ambient_light_color  = NIGHT_AMBIENT.lerp(DAY_AMBIENT, day)
		e.ambient_light_energy = 0.35 + day * 0.6

	# Street lights on after dusk / before dawn (sun low or below horizon).
	if GameWorld.world_3d != null:
		GameWorld.world_3d.set_lights_on(elev < 0.12)
