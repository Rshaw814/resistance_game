class_name MapViewerMode
extends Node

# MapViewerMode — free-fly camera for previewing procedural generation.
#
# Lifecycle:
#   Added as a child of Main when the player presses F2.
#   Removed (queue_free) when F2 or Escape is pressed again.
#
# Controls (shown on-screen):
#   WASD / arrows  — fly horizontally
#   Space          — fly up
#   Shift          — fly down
#   Ctrl           — 3× speed boost
#   Mouse move     — look around (mouse captured by default)
#   Right-click    — toggle mouse capture
#   Scroll wheel   — adjust base fly speed
#   Tab            — next biome
#   Shift+Tab      — previous biome
#   R              — regenerate world with current biome
#   ` / Escape     — exit map viewer


# =============================================================================
# Biome list
# =============================================================================

const BIOMES: Array = [
	{"archetype": "suburban",      "preset": "",              "label": "Suburban"},
	{"archetype": "urban",         "preset": "",              "label": "Urban"},
	{"archetype": "region",        "preset": "",              "label": "Region (96×96)"},
	{"archetype": "rural",         "preset": "",              "label": "Rural Farmland"},
	{"archetype": "military_camp", "preset": "",              "label": "Military Camp"},
	{"archetype": "industrial",    "preset": "industrial",    "label": "Industrial"},
	{"archetype": "industrial",    "preset": "dense_port",    "label": "Dense Port"},
	{"archetype": "industrial",    "preset": "storage_depot", "label": "Storage Depot"},
]

var _biome_idx: int = 0


# =============================================================================
# Camera
# =============================================================================

var _cam:      Camera3D = null
var _prev_cam: Camera3D = null
var _pitch:    float    = -32.0   # start looking slightly downward
var _yaw:      float    = 0.0
var _vel:      Vector3  = Vector3.ZERO
var _fly_speed: float   = 24.0

const SPEED_MIN: float = 4.0
const SPEED_MAX: float = 120.0
const ACCEL:     float = 10.0   # lerp rate toward wish velocity


# =============================================================================
# UI
# =============================================================================

var _overlay:      CanvasLayer = null
var _biome_label:  Label       = null
var _speed_label:  Label       = null
var _status_label: Label       = null
var _mouse_label:  Label       = null

var _mouse_captured: bool = true
var _generating:     bool = false


# =============================================================================
# Lifecycle
# =============================================================================

func _ready() -> void:
	# Sync biome index to whatever is currently active
	_biome_idx = _find_current_biome_idx()

	_build_camera()
	_build_overlay()
	_refresh_ui()

	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func _exit_tree() -> void:
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	if is_instance_valid(_prev_cam):
		_prev_cam.make_current()


# =============================================================================
# Input
# =============================================================================

func _unhandled_input(event: InputEvent) -> void:
	# Mouse look (captured mode)
	if event is InputEventMouseMotion and _mouse_captured:
		var mm := event as InputEventMouseMotion
		_yaw   -= mm.relative.x * 0.18
		_pitch -= mm.relative.y * 0.18
		_pitch  = clampf(_pitch, -89.0, 89.0)
		_apply_rotation()
		get_viewport().set_input_as_handled()
		return

	# Right-click toggles mouse capture
	if event is InputEventMouseButton:
		var mbe := event as InputEventMouseButton
		if mbe.button_index == MOUSE_BUTTON_RIGHT and mbe.pressed:
			_mouse_captured = not _mouse_captured
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED \
				if _mouse_captured else Input.MOUSE_MODE_VISIBLE
			_refresh_ui()
			get_viewport().set_input_as_handled()
			return

		# Scroll wheel adjusts fly speed
		if mbe.pressed:
			if mbe.button_index == MOUSE_BUTTON_WHEEL_UP:
				_fly_speed = clampf(_fly_speed * 1.30, SPEED_MIN, SPEED_MAX)
				_refresh_ui()
				get_viewport().set_input_as_handled()
			elif mbe.button_index == MOUSE_BUTTON_WHEEL_DOWN:
				_fly_speed = clampf(_fly_speed * 0.77, SPEED_MIN, SPEED_MAX)
				_refresh_ui()
				get_viewport().set_input_as_handled()
		return

	if not (event is InputEventKey and (event as InputEventKey).pressed):
		return

	var key := event as InputEventKey
	match key.keycode:
		KEY_QUOTELEFT, KEY_ESCAPE:
			get_viewport().set_input_as_handled()
			queue_free()

		KEY_TAB:
			get_viewport().set_input_as_handled()
			if key.shift_pressed:
				_biome_idx = (_biome_idx - 1 + BIOMES.size()) % BIOMES.size()
			else:
				_biome_idx = (_biome_idx + 1) % BIOMES.size()
			_apply_biome()
			_regenerate()

		KEY_R:
			get_viewport().set_input_as_handled()
			_regenerate()


# =============================================================================
# Per-frame fly movement
# =============================================================================

func _process(delta: float) -> void:
	if _cam == null:
		return

	var wish := Vector3.ZERO

	if Input.is_key_pressed(KEY_W) or Input.is_key_pressed(KEY_UP):
		wish -= _cam.transform.basis.z
	if Input.is_key_pressed(KEY_S) or Input.is_key_pressed(KEY_DOWN):
		wish += _cam.transform.basis.z
	if Input.is_key_pressed(KEY_A) or Input.is_key_pressed(KEY_LEFT):
		wish -= _cam.transform.basis.x
	if Input.is_key_pressed(KEY_D) or Input.is_key_pressed(KEY_RIGHT):
		wish += _cam.transform.basis.x

	# Vertical — world-space up/down so you don't roll with pitch
	if Input.is_key_pressed(KEY_SPACE):
		wish += Vector3.UP
	if Input.is_key_pressed(KEY_SHIFT):
		wish -= Vector3.UP

	if wish.length_squared() > 0.001:
		wish = wish.normalized()

	var boost: float = 3.0 if Input.is_key_pressed(KEY_CTRL) else 1.0
	var target_vel: Vector3 = wish * _fly_speed * boost

	_vel = _vel.lerp(target_vel, ACCEL * delta)
	_cam.position += _vel * delta


# =============================================================================
# Camera setup
# =============================================================================

func _build_camera() -> void:
	_prev_cam = get_viewport().get_camera_3d()

	_cam       = Camera3D.new()
	_cam.fov   = 72.0
	_cam.near  = 0.3
	_cam.far   = 1500.0
	add_child(_cam)
	_cam.make_current()

	# Start above map centre, looking diagonally down
	var ts: float  = Constants.TILE_SIZE
	var half_w: float = GameWorld.width  * ts * 0.5
	var half_h: float = GameWorld.height * ts * 0.5
	_cam.position = Vector3(half_w, 55.0, half_h + 30.0)
	_apply_rotation()


func _apply_rotation() -> void:
	if _cam == null:
		return
	var basis := Basis.IDENTITY
	basis = basis.rotated(Vector3.UP,    deg_to_rad(_yaw))
	basis = basis.rotated(basis.x,       deg_to_rad(_pitch))
	_cam.transform.basis = basis


# =============================================================================
# Overlay UI
# =============================================================================

func _build_overlay() -> void:
	_overlay       = CanvasLayer.new()
	_overlay.layer = 20
	add_child(_overlay)

	# Background panel
	var panel       := ColorRect.new()
	panel.color      = Color(0.0, 0.0, 0.0, 0.68)
	panel.size       = Vector2(310.0, 234.0)
	panel.position   = Vector2(14.0, 14.0)
	_overlay.add_child(panel)

	# Title
	_add_label("◈ MAP VIEWER", Vector2(24.0, 20.0),
		Color(0.95, 0.80, 0.20), 15)

	# Biome label
	_biome_label = _add_label("", Vector2(24.0, 48.0),
		Color(0.35, 1.00, 0.50), 14)

	# Speed label
	_speed_label = _add_label("", Vector2(24.0, 70.0),
		Color(0.60, 0.80, 1.00), 13)

	# Mouse capture state
	_mouse_label = _add_label("", Vector2(24.0, 90.0),
		Color(0.75, 0.75, 0.75), 13)

	# Status (generating…)
	_status_label = _add_label("", Vector2(24.0, 110.0),
		Color(1.00, 0.60, 0.20), 13)

	# Separator
	var sep       := ColorRect.new()
	sep.color      = Color(1.0, 1.0, 1.0, 0.12)
	sep.size       = Vector2(278.0, 1.0)
	sep.position   = Vector2(24.0, 133.0)
	_overlay.add_child(sep)

	# Controls help
	const HELP: Array = [
		"WASD / ↑↓←→  fly",
		"Space / Shift  up / down",
		"Ctrl           3× speed boost",
		"Scroll         adjust speed",
		"Right-click    toggle mouse capture",
		"Tab / Shift+Tab  cycle biome + regen",
		"R              regenerate same biome",
		"` / Esc        exit map viewer",
	]
	var hy: float = 142.0
	for line in HELP:
		_add_label(line, Vector2(24.0, hy), Color(0.55, 0.55, 0.55), 12)
		hy += 16.0


func _add_label(text: String, pos: Vector2,
		col: Color, size: int = 14) -> Label:
	var lbl := Label.new()
	lbl.text     = text
	lbl.position = pos
	lbl.add_theme_color_override("font_color", col)
	lbl.add_theme_font_size_override("font_size", size)
	_overlay.add_child(lbl)
	return lbl


func _refresh_ui() -> void:
	var b: Dictionary = BIOMES[_biome_idx] as Dictionary
	_biome_label.text  = "Biome: %s" % String(b["label"])
	_speed_label.text  = "Speed: %.0f m/s  (Ctrl=3×)" % _fly_speed
	_mouse_label.text  = "Mouse: %s  (right-click to toggle)" % \
		("captured" if _mouse_captured else "free")


# =============================================================================
# World generation
# =============================================================================

func _apply_biome() -> void:
	var b: Dictionary = BIOMES[_biome_idx] as Dictionary
	GameWorld.world_archetype  = String(b["archetype"])
	GameWorld.industrial_preset = String(b["preset"])
	_refresh_ui()


func _regenerate() -> void:
	if _generating:
		return
	_generating        = true
	_status_label.text = "Generating…"
	# Yield one frame so the status label renders before the sync gen pass.
	await get_tree().process_frame
	GameWorld.generate()
	_generating        = false
	_status_label.text = ""


func _find_current_biome_idx() -> int:
	for i in range(BIOMES.size()):
		var b := BIOMES[i] as Dictionary
		if b["archetype"] == GameWorld.world_archetype \
				and b["preset"] == GameWorld.industrial_preset:
			return i
	return 0
