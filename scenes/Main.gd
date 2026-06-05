extends Node

@onready var world_3d:      Node3D          = $World3D
@onready var player_3d:     CharacterBody3D = $Player3D
@onready var patrol_mgr:    Node3D          = $PatrolManager3D
@onready var strategic_cam: Camera3D        = $StrategicCamera
@onready var debug_ui:      CanvasLayer     = $DebugUI

const ORDER_KEYS: Dictionary = {
	KEY_1: "attack",    KEY_2: "recon",       KEY_3: "recruit",
	KEY_4: "propaganda",KEY_5: "sabotage_infra",KEY_6: "guard",
	KEY_7: "ambush",    KEY_8: "move",         KEY_9: "extract",
}

var _tactical:    bool            = false
var _map_viewer:  MapViewerMode   = null   # non-null while map viewer is active

# ---- AI simulation controller -----------------------------------------------
var _ai_ctrl: ResistanceMissionAIController = null

# Controller state
var _rt_prev:      bool  = false   # right-trigger edge detection
var _joy_dpad_cd:  float = 0.0     # D-pad repeat cooldown (s)
var _joy_stick_cd: float = 0.0     # left-stick-as-cursor repeat cooldown (s)
var _controller_connected: bool = false

# Current weapon
var _current_weapon: WeaponDef = null   # set in _ready and on switch

# Hit-stop
var _hit_stopping: bool = false    # guard against overlapping hit-stops

# Overlay nodes built in _ready
var _overlay:    CanvasLayer
var _hit_flash:  ColorRect
var _crosshair:      Control
var _crosshair_bars: Array = []   # [horiz_bar, vert_bar] for spread animation
var _hud:        Control      # only shown in tactical mode
var _hp_bar:     ColorRect
var _st_bar:     ColorRect    # stamina
var _ammo_label: Label
var _warn_label: Label        # threat state text (EYES ON / SEARCHING / DETECTED)
var _threat_bar_fg: ColorRect # suspicion fill bar
var _threat_dir_dots: Array = []  # 8 compass dots
var _seen_label:  Label = null   # "SEEN"  pill — lights up while guard has LOS
var _heard_label: Label = null   # "HEARD" pill — lights up briefly after a guard hears noise
var _cover_label: Label = null   # "COVER" pill — player is hugging a wall
var _peek_label:  Label = null   # "PEEK"  pill — player is leaning out from cover
var _lean_l_label: Label = null  # "◄" arrow — left corner available
var _lean_r_label: Label = null  # "►" arrow — right corner available
var _lean_u_label: Label = null  # "▲" arrow — window / sill opening ahead
var _effects_3d: Node3D

# Mission HUD
var _objective_label:  Label
var _mission_overlay:  CanvasLayer
var _mission_label:    Label
var _last_mission_state: String = ""

# ---- Lifecycle --------------------------------------------------------------

func _ready() -> void:
	_effects_3d = Node3D.new()
	add_child(_effects_3d)
	_setup_overlay()
	_setup_mission_overlay()
	_setup_loading_overlay()
	GameWorld.generation_progress.connect(_on_generation_progress)
	_strategic_overlay = preload("res://scenes/StrategicOverlay.gd").new()
	add_child(_strategic_overlay)

	# AI simulation controller — added as a child so it gets _ready/_process.
	_ai_ctrl = ResistanceMissionAIController.new()
	add_child(_ai_ctrl)
	_ai_ctrl.set_player_3d(player_3d)

	# Initialise default weapon.
	_switch_weapon("rifle")

	GameWorld.player_died.connect(_on_player_died)
	GameWorld.world_generated.connect(_on_world_generated)
	GameWorld.player_hit.connect(_on_player_hit)
	GameWorld.mission_complete.connect(_on_mission_complete)
	Input.joy_connection_changed.connect(_on_joy_connection_changed)
	player_3d.grid_moved.connect(_on_player_grid_moved)
	# Detect already-connected controller at startup
	if Input.get_connected_joypads().size() > 0:
		_controller_connected = true

	_position_strategic_cam()
	GameWorld.log_event("[AI] Keys: N=num_squads(1-3)  I=ai_view  B=bulk×10  Y=overtake×10  J=add_op  (human mode active)")

var _strategic_overlay = null
var _loading_layer: CanvasLayer = null
var _loading_bar:   ProgressBar = null
var _loading_label: Label       = null

func _setup_loading_overlay() -> void:
	_loading_layer = CanvasLayer.new()
	_loading_layer.layer = 200   # above everything
	add_child(_loading_layer)

	var bg := ColorRect.new()
	bg.color = Color(0.04, 0.05, 0.07, 1.0)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	_loading_layer.add_child(bg)

	var box := VBoxContainer.new()
	box.set_anchors_preset(Control.PRESET_CENTER)
	box.grow_horizontal = Control.GROW_DIRECTION_BOTH
	box.grow_vertical   = Control.GROW_DIRECTION_BOTH
	box.custom_minimum_size = Vector2(460, 0)
	box.add_theme_constant_override("separation", 14)
	_loading_layer.add_child(box)

	var title := Label.new()
	title.text = "GENERATING WORLD"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 28)
	title.add_theme_color_override("font_color", Color(0.85, 0.88, 0.95))
	box.add_child(title)

	_loading_bar = ProgressBar.new()
	_loading_bar.min_value = 0.0
	_loading_bar.max_value = 1.0
	_loading_bar.value     = 0.0
	_loading_bar.custom_minimum_size = Vector2(0, 22)
	_loading_bar.show_percentage = true
	box.add_child(_loading_bar)

	_loading_label = Label.new()
	_loading_label.text = "Starting…"
	_loading_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_loading_label.add_theme_color_override("font_color", Color(0.70, 0.74, 0.82))
	box.add_child(_loading_label)

	_loading_layer.visible = true   # visible from boot until first world_generated

func _on_generation_progress(frac: float, label: String) -> void:
	if _loading_layer == null:
		return
	_loading_layer.visible = frac < 1.0
	if _loading_bar != null:
		_loading_bar.value = frac
	if _loading_label != null:
		_loading_label.text = label

func _on_world_generated() -> void:
	if _loading_layer != null:
		_loading_layer.visible = false
	_position_strategic_cam()
	if _tactical:
		_set_tactical(false)
	_mission_overlay.visible = false
	_last_mission_state = ""
	_update_objective_text()
	GameWorld.log_event("MISSION TYPE: %s" % GameWorld.mission_type.to_upper())
	GameWorld.log_event("[V=FP  F=shoot  K=takedown  T=rock  G=grenade  H=heal  E=interact]")

func _on_player_died() -> void:
	# In bulk/ai mode the controller handles reset — suppress the human overlay.
	if _ai_ctrl != null and _ai_ctrl.is_suppressing_ui():
		return
	SimulationRunner.pause()
	_set_tactical(false)
	GameWorld.log_event("YOU DIED — press R to restart.")
	if GameWorld.mission_state != "escaped":
		_mission_overlay.visible = true
		_mission_label.text = "MISSION FAILED\nYou were eliminated."
		_mission_label.add_theme_color_override("font_color", Color(1.0, 0.22, 0.22))

func _on_player_hit(damage: int) -> void:
	var intensity = clampf(damage / 28.0, 0.25, 1.0)
	_show_hit_flash(intensity)
	player_3d.add_trauma(intensity * 0.85)   # camera shake scales with hit severity

# Emit footstep noise whenever the player crosses a tile boundary.
# Crouching = whisper (level 1) — below all unalerted-guard thresholds.
# Walking   = quiet   (level 2) — only searching guards within 1–2 tiles notice.
# Sprinting = normal  (level 3) — alert/searching guards within 4 tiles notice.
func _on_player_grid_moved(gx: int, gy: int) -> void:
	var player = GameWorld.player
	if player == null or GameWorld.world.is_empty():
		return
	# When in cover, check if the new tile is still adjacent to the cover wall.
	# If the player has moved away from it, exit cover automatically.
	if player.is_in_cover and player.cover_wall_pos != Vector2i(-1, -1):
		var wall: Vector2i = player.cover_wall_pos
		var still_adjacent: bool = abs(gx - wall.x) + abs(gy - wall.y) <= 1
		if not still_adjacent:
			player.is_in_cover    = false
			player.is_peeking     = false
			player.cover_wall_pos = Vector2i(-1, -1)
	var action: String
	if player.is_crouching:
		action = "crouch_move"
	elif player.is_sprinting:
		action = "sprint"
	else:
		action = "move"
	# Stealth skill reduces movement noise: stealth 7+ is as quiet as crouching when walking.
	if action == "move" and player.stealth >= 7:
		action = "crouch_move"
	for msg in NoiseSystem.emit(gx, gy, action, GameWorld.world, GameWorld.patrols):
		GameWorld.log_event(msg)

# ---- Per-frame --------------------------------------------------------------

func _process(delta: float) -> void:
	var player = GameWorld.player
	if player == null:
		return
	player.update_cooldowns(delta)
	player.regen_stamina(delta)
	# Auto-exit cover when the player stands up (Q released).
	if player.is_in_cover and not player.is_crouching:
		player.is_in_cover    = false
		player.is_peeking     = false
		player.cover_wall_pos = Vector2i(-1, -1)
	if not _tactical:
		_follow_strategic_cam(player)
	_update_hud(player)
	if GameWorld.mission_state != _last_mission_state:
		_last_mission_state = GameWorld.mission_state
		_update_objective_text()
	elif GameWorld.bomb_planted and GameWorld.mission_state == "has_intel":
		_update_objective_text()  # live bomb countdown refresh
	elif GameWorld.mission_type == "assassination":
		_update_objective_text()  # refresh after commander eliminated

	# --- Controller polling ---
	# Right trigger shoot (edge detect so it fires once per pull)
	if not GameWorld.command_mode:
		var rt = Input.get_joy_axis(0, JOY_AXIS_TRIGGER_RIGHT)
		var rt_now = rt > 0.5
		if rt_now and not _rt_prev:
			_try_shoot()
		_rt_prev = rt_now

	# D-pad / left-stick repeat for command mode navigation
	if GameWorld.command_mode:
		_joy_dpad_cd  = maxf(0.0, _joy_dpad_cd  - delta)
		_joy_stick_cd = maxf(0.0, _joy_stick_cd - delta)
		_poll_command_controller(delta)

# ---- Input ------------------------------------------------------------------

func _toggle_map_viewer() -> void:
	if is_instance_valid(_map_viewer):
		_map_viewer.queue_free()
		_map_viewer = null
		# Back to the default (paused) state on exit.
		SimulationRunner.pause()
	else:
		# Keep the simulation LIVE while previewing so guards/civilians move and
		# you can watch the world behave from the fly-camera.
		SimulationRunner.unpause()
		if _tactical:
			_set_tactical(false)
		_map_viewer = MapViewerMode.new()
		# Clean up the reference when the viewer exits itself (F2/Esc inside viewer)
		_map_viewer.tree_exited.connect(func() -> void: _map_viewer = null)
		add_child(_map_viewer)


func _unhandled_input(event: InputEvent) -> void:
	# F2 — toggle map viewer regardless of any other mode
	if event is InputEventKey:
		var ke := event as InputEventKey
		if ke.keycode == KEY_QUOTELEFT and ke.pressed:
			_toggle_map_viewer()
			get_viewport().set_input_as_handled()
			return

	# Block all other input while map viewer is active
	if is_instance_valid(_map_viewer):
		return

	# Left mouse fires in FP
	if event is InputEventMouseButton:
		var mbe = event as InputEventMouseButton
		if mbe.button_index == MOUSE_BUTTON_LEFT and mbe.pressed and _tactical:
			_try_shoot()
			return

	# ---- Joypad buttons -------------------------------------------------------
	if event is InputEventJoypadButton:
		var jbe = event as InputEventJoypadButton
		if not jbe.pressed:
			return
		_handle_joy_button(jbe.button_index)
		return

	if not (event is InputEventKey and event.pressed):
		return
	var key: int = (event as InputEventKey).keycode

	if GameWorld.squad_cmd_mode:
		_handle_squad_cmd_input(key)
		return

	if GameWorld.command_mode:
		_handle_command_input(key)
		return

	match key:
		KEY_1:      _switch_weapon("pistol")
		KEY_2:      _switch_weapon("rifle")
		KEY_3:      _switch_weapon("shotgun")
		KEY_TAB:    pass                          # DebugUI owns Tab
		KEY_V:      _set_tactical(not _tactical)
		KEY_O:      _open_command_mode()
		KEY_X:      _open_squad_cmd()
		KEY_ESCAPE:
			if _tactical: _set_tactical(false)
		KEY_R:
			SimulationRunner.pause()
			_set_tactical(false)
			await GameWorld.generate()
			if _ai_ctrl == null or _ai_ctrl.sim_mode == "human":
				SimulationRunner.unpause()
		KEY_M:
			if _strategic_overlay != null:
				_strategic_overlay.toggle()
		KEY_E: _try_interact()
		KEY_K: _try_takedown()
		KEY_T: _try_throw_rock()
		KEY_F: _try_shoot()
		KEY_G: _try_grenade()
		KEY_H: _try_heal()
		KEY_C: _try_take_cover()
		KEY_Z: _try_peek()
		KEY_N:
			# Cycle num_squads: 1 → 2 → 3 → 1 … (each squad = 4 operatives)
			if _ai_ctrl != null:
				var new_squads := (_ai_ctrl.num_squads % 3) + 1
				_ai_ctrl.set_num_squads(new_squads)
				GameWorld.log_event("[AI] Squads → %d  (%d operatives total)  takes effect on next I/B/Y run." % [
					new_squads, new_squads * ResistanceMissionAIController.SQUAD_SIZE])
		KEY_I:
			# Toggle AI view mode (real-time, camera follows proxy operative).
			if _ai_ctrl != null:
				if _ai_ctrl.sim_mode != "human":
					_ai_ctrl.set_mode("human")
					GameWorld.log_event("[AI] Returned to human control.")
				else:
					GameWorld.log_event("[AI] Starting ai_view — %d squad%s (%d ops)." % [
						_ai_ctrl.num_squads,
						"s" if _ai_ctrl.num_squads > 1 else "",
						_ai_ctrl.num_squads * ResistanceMissionAIController.SQUAD_SIZE])
					_ai_ctrl.set_mode("ai_view")
		KEY_B:
			# Start bulk simulation (10 runs, current squad configuration).
			if _ai_ctrl != null and _ai_ctrl.sim_mode == "human":
				GameWorld.log_event("[AI] Starting bulk — 10 runs, %d squad%s (%d ops)." % [
					_ai_ctrl.num_squads,
					"s" if _ai_ctrl.num_squads > 1 else "",
					_ai_ctrl.num_squads * ResistanceMissionAIController.SQUAD_SIZE])
				_ai_ctrl.start_bulk(10)
		KEY_Y:
			# Start overtake bulk simulation (locked to overtake mission type).
			if _ai_ctrl != null and _ai_ctrl.sim_mode == "human":
				GameWorld.log_event("[AI] Starting overtake bulk — 10 runs, %d squad%s (%d ops)." % [
					_ai_ctrl.num_squads,
					"s" if _ai_ctrl.num_squads > 1 else "",
					_ai_ctrl.num_squads * ResistanceMissionAIController.SQUAD_SIZE])
				_ai_ctrl.start_overtake_bulk(10)
		KEY_J:
			# Spawn an extra AI operative alongside the player (human mode only).
			if _ai_ctrl != null and _ai_ctrl.sim_mode == "human":
				var count := GameWorld.operatives.size() + 1
				if count <= 4:
					_ai_ctrl.add_operative()
					GameWorld.log_event("[AI] Extra operative spawned (J to add more, R to reset).")
				else:
					GameWorld.log_event("[AI] Maximum extra operatives (4) already active.")
		KEY_U:
			# Toggle world archetype (suburban <-> industrial) and regenerate.
			# The flag persists across runs, so a subsequent B/Y bulk uses it too.
			if _ai_ctrl == null or _ai_ctrl.sim_mode == "human":
				GameWorld.world_archetype = "industrial" if GameWorld.world_archetype != "industrial" else "suburban"
				GameWorld.log_event("[AI] World archetype -> %s (regenerating)." % GameWorld.world_archetype)
				SimulationRunner.pause()
				_set_tactical(false)
				await GameWorld.generate()
				if _ai_ctrl == null or _ai_ctrl.sim_mode == "human":
					SimulationRunner.unpause()

# ---- Camera -----------------------------------------------------------------

func _set_tactical(enabled: bool) -> void:
	_tactical = enabled
	player_3d.set_tactical(enabled)
	strategic_cam.current = not enabled
	if not enabled:
		Input.set_mouse_mode(Input.MOUSE_MODE_VISIBLE)
	_crosshair.visible = enabled
	_hud.visible       = enabled
	GameWorld.log_event("View: %s" % (
		"first-person  [LMB/F=shoot  K=takedown  T=rock  Q=crouch  C=cover  Z=peek  Esc=exit]" if enabled
		else "strategic  [V=first-person  F=shoot  K=takedown  T=rock  G=grenade  H=heal  C=cover  Z=peek]"))

func _position_strategic_cam() -> void:
	var w = GameWorld.width  * Constants.TILE_SIZE
	var h = GameWorld.height * Constants.TILE_SIZE
	strategic_cam.position = Vector3(w * 0.5, h * 0.85, h * 0.72)
	strategic_cam.look_at(Vector3(w * 0.5, 0.0, h * 0.45), Vector3.UP)

func _follow_strategic_cam(_player: PlayerState) -> void:
	# In AI view mode, centre on the operative's position.
	var focus: Vector3
	if _ai_ctrl != null and _ai_ctrl.sim_mode == "ai_view" \
			and _ai_ctrl.operative != null:
		if _ai_ctrl.operative.realtime_mode:
			# Realtime: follow the actual 3D body for smooth, continuous tracking.
			focus = player_3d.global_position
		else:
			# Tick-based fallback: use the logical grid position.
			var ap := _ai_ctrl.operative.pos
			var ts := Constants.TILE_SIZE
			focus = Vector3(float(ap.x) * ts + ts * 0.5, 0.0,
							float(ap.y) * ts + ts * 0.5)
	else:
		# Human mode: use the 3D body position (continuous).
		focus = player_3d.global_position
	var target := Vector3(focus.x, 22.0, focus.z + 16.0)
	strategic_cam.position = strategic_cam.position.lerp(target, 0.12)
	strategic_cam.look_at(Vector3(focus.x, 0.0, focus.z), Vector3.UP)

# ---- Overlay setup ----------------------------------------------------------

func _setup_overlay() -> void:
	_overlay       = CanvasLayer.new()
	_overlay.layer = 20
	add_child(_overlay)

	# Hit flash
	_hit_flash               = ColorRect.new()
	_hit_flash.anchor_right  = 1.0
	_hit_flash.anchor_bottom = 1.0
	_hit_flash.color         = Color(0.9, 0.08, 0.08, 0.0)
	_hit_flash.mouse_filter  = Control.MOUSE_FILTER_IGNORE
	_overlay.add_child(_hit_flash)

	# Crosshair
	_crosshair = Control.new()
	_crosshair.set_anchors_preset(Control.PRESET_FULL_RECT)
	_crosshair.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_crosshair.visible = false
	_overlay.add_child(_crosshair)
	for horiz in [true, false]:
		var bar             = ColorRect.new()
		bar.color           = Color(1.0, 1.0, 1.0, 0.82)
		bar.mouse_filter    = Control.MOUSE_FILTER_IGNORE
		bar.anchor_left     = 0.5; bar.anchor_top    = 0.5
		bar.anchor_right    = 0.5; bar.anchor_bottom = 0.5
		if horiz:
			bar.offset_left = -10; bar.offset_right  =  10
			bar.offset_top  =  -1; bar.offset_bottom =   1
		else:
			bar.offset_left = -1;  bar.offset_right  =   1
			bar.offset_top  = -10; bar.offset_bottom =  10
		_crosshair.add_child(bar)
		_crosshair_bars.append(bar)

	# FP HUD (only visible in tactical mode)
	_hud             = Control.new()
	_hud.set_anchors_preset(Control.PRESET_FULL_RECT)
	_hud.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_hud.visible      = false
	_overlay.add_child(_hud)

	# HP bar background + foreground
	var hp_bg        = ColorRect.new()
	hp_bg.color      = Color(0.12, 0.0, 0.0, 0.75)
	hp_bg.size       = Vector2(180, 14)
	hp_bg.position   = Vector2(20, 20)
	hp_bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(hp_bg)

	_hp_bar          = ColorRect.new()
	_hp_bar.color    = Color(0.2, 0.9, 0.2, 0.9)
	_hp_bar.size     = Vector2(180, 14)
	_hp_bar.position = Vector2(20, 20)
	_hp_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_hp_bar)

	# Stamina bar
	var st_bg        = ColorRect.new()
	st_bg.color      = Color(0.0, 0.06, 0.18, 0.75)
	st_bg.size       = Vector2(140, 10)
	st_bg.position   = Vector2(20, 38)
	st_bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(st_bg)

	_st_bar          = ColorRect.new()
	_st_bar.color    = Color(0.2, 0.5, 1.0, 0.85)
	_st_bar.size     = Vector2(140, 10)
	_st_bar.position = Vector2(20, 38)
	_st_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_st_bar)

	# Ammo label (bottom-right)
	_ammo_label              = Label.new()
	_ammo_label.anchor_left  = 1.0; _ammo_label.anchor_right  = 1.0
	_ammo_label.anchor_top   = 1.0; _ammo_label.anchor_bottom = 1.0
	_ammo_label.offset_left  = -140; _ammo_label.offset_right  = -20
	_ammo_label.offset_top   = -50;  _ammo_label.offset_bottom = -20
	_ammo_label.add_theme_color_override("font_color", Color(1.0, 0.95, 0.7))
	_ammo_label.add_theme_font_size_override("font_size", 22)
	_ammo_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_ammo_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_ammo_label)

	# ---- Threat indicator (top-centre) ----------------------------------------
	# Row 1: state text
	_warn_label                       = Label.new()
	_warn_label.anchor_left           = 0.5
	_warn_label.anchor_right          = 0.5
	_warn_label.anchor_top            = 0.0
	_warn_label.anchor_bottom         = 0.0
	_warn_label.offset_left           = -70
	_warn_label.offset_right          =  70
	_warn_label.offset_top            =  14
	_warn_label.offset_bottom         =  36
	_warn_label.horizontal_alignment  = HORIZONTAL_ALIGNMENT_CENTER
	_warn_label.add_theme_font_size_override("font_size", 16)
	_warn_label.mouse_filter          = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_warn_label)

	# Row 2: max-suspicion bar (110 px wide, 6 px tall)
	var tbar_bg                  = ColorRect.new()
	tbar_bg.anchor_left          = 0.5
	tbar_bg.anchor_right         = 0.5
	tbar_bg.anchor_top           = 0.0
	tbar_bg.anchor_bottom        = 0.0
	tbar_bg.offset_left          = -55
	tbar_bg.offset_right         =  55
	tbar_bg.offset_top           =  40
	tbar_bg.offset_bottom        =  46
	tbar_bg.color                = Color(0.08, 0.08, 0.08, 0.70)
	tbar_bg.mouse_filter         = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(tbar_bg)

	_threat_bar_fg               = ColorRect.new()
	_threat_bar_fg.anchor_left   = 0.5
	_threat_bar_fg.anchor_right  = 0.5
	_threat_bar_fg.anchor_top    = 0.0
	_threat_bar_fg.anchor_bottom = 0.0
	_threat_bar_fg.offset_left   = -55   # right edge moves with suspicion
	_threat_bar_fg.offset_right  = -55   # starts empty
	_threat_bar_fg.offset_top    =  40
	_threat_bar_fg.offset_bottom =  46
	_threat_bar_fg.color         = Color(0.4, 0.4, 0.1, 0.8)
	_threat_bar_fg.mouse_filter  = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_threat_bar_fg)

	# Row 3: 8 compass dots in a ring (radius 26 px, centred at x=0, y=72)
	# Octant 0 = north (up on screen), going clockwise.
	const DOT_R:      float = 26.0
	const DOT_CY:     float = 72.0
	const DOT_HALF:   float = 4.0   # half-size of each square dot
	for i in range(8):
		var a   = float(i) * TAU / 8.0 - PI * 0.5   # start at north
		var dot                  = ColorRect.new()
		dot.anchor_left          = 0.5
		dot.anchor_right         = 0.5
		dot.anchor_top           = 0.0
		dot.anchor_bottom        = 0.0
		dot.offset_left          = cos(a) * DOT_R - DOT_HALF
		dot.offset_right         = cos(a) * DOT_R + DOT_HALF
		dot.offset_top           = DOT_CY + sin(a) * DOT_R - DOT_HALF
		dot.offset_bottom        = DOT_CY + sin(a) * DOT_R + DOT_HALF
		dot.color                = Color(0.3, 0.3, 0.3, 0.25)   # dim when idle
		dot.mouse_filter         = Control.MOUSE_FILTER_IGNORE
		_hud.add_child(dot)
		_threat_dir_dots.append(dot)

	# SEEN / HEARD pills — sit below the compass ring (ring bottom ≈ y 102)
	_seen_label                      = Label.new()
	_seen_label.anchor_left          = 0.5
	_seen_label.anchor_right         = 0.5
	_seen_label.anchor_top           = 0.0
	_seen_label.anchor_bottom        = 0.0
	_seen_label.offset_left          = -58
	_seen_label.offset_right         = -4
	_seen_label.offset_top           = 106
	_seen_label.offset_bottom        = 122
	_seen_label.text                 = "■ SEEN"
	_seen_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_seen_label.add_theme_font_size_override("font_size", 13)
	_seen_label.add_theme_color_override("font_color", Color(0.3, 0.3, 0.3, 0.35))
	_seen_label.mouse_filter         = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_seen_label)

	_heard_label                      = Label.new()
	_heard_label.anchor_left          = 0.5
	_heard_label.anchor_right         = 0.5
	_heard_label.anchor_top           = 0.0
	_heard_label.anchor_bottom        = 0.0
	_heard_label.offset_left          = 4
	_heard_label.offset_right         = 62
	_heard_label.offset_top           = 106
	_heard_label.offset_bottom        = 122
	_heard_label.text                 = "■ HEARD"
	_heard_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_heard_label.add_theme_font_size_override("font_size", 13)
	_heard_label.add_theme_color_override("font_color", Color(0.3, 0.3, 0.3, 0.35))
	_heard_label.mouse_filter         = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_heard_label)

	# COVER / PEEK pills — second row, same horizontal layout as SEEN / HEARD
	_cover_label                      = Label.new()
	_cover_label.anchor_left          = 0.5
	_cover_label.anchor_right         = 0.5
	_cover_label.anchor_top           = 0.0
	_cover_label.anchor_bottom        = 0.0
	_cover_label.offset_left          = -58
	_cover_label.offset_right         = -4
	_cover_label.offset_top           = 128
	_cover_label.offset_bottom        = 144
	_cover_label.text                 = "■ COVER"
	_cover_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_cover_label.add_theme_font_size_override("font_size", 13)
	_cover_label.add_theme_color_override("font_color", Color(0.3, 0.3, 0.3, 0.35))
	_cover_label.mouse_filter         = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_cover_label)

	_peek_label                      = Label.new()
	_peek_label.anchor_left          = 0.5
	_peek_label.anchor_right         = 0.5
	_peek_label.anchor_top           = 0.0
	_peek_label.anchor_bottom        = 0.0
	_peek_label.offset_left          = 4
	_peek_label.offset_right         = 62
	_peek_label.offset_top           = 128
	_peek_label.offset_bottom        = 144
	_peek_label.text                 = "■ PEEK"
	_peek_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_peek_label.add_theme_font_size_override("font_size", 13)
	_peek_label.add_theme_color_override("font_color", Color(0.3, 0.3, 0.3, 0.35))
	_peek_label.mouse_filter         = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_peek_label)

	# ── Lean / window indicators ─────────────────────────────────────────────
	# Left arrow: flanks the COVER pill to the left, same row
	_lean_l_label                      = Label.new()
	_lean_l_label.anchor_left          = 0.5
	_lean_l_label.anchor_right         = 0.5
	_lean_l_label.anchor_top           = 0.0
	_lean_l_label.anchor_bottom        = 0.0
	_lean_l_label.offset_left          = -96
	_lean_l_label.offset_right         = -68
	_lean_l_label.offset_top           = 128
	_lean_l_label.offset_bottom        = 144
	_lean_l_label.text                 = "◄"
	_lean_l_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_lean_l_label.add_theme_font_size_override("font_size", 15)
	_lean_l_label.add_theme_color_override("font_color", Color(0.3, 0.3, 0.3, 0.22))
	_lean_l_label.mouse_filter         = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_lean_l_label)

	# Right arrow: flanks the PEEK pill to the right, same row
	_lean_r_label                      = Label.new()
	_lean_r_label.anchor_left          = 0.5
	_lean_r_label.anchor_right         = 0.5
	_lean_r_label.anchor_top           = 0.0
	_lean_r_label.anchor_bottom        = 0.0
	_lean_r_label.offset_left          = 68
	_lean_r_label.offset_right         = 96
	_lean_r_label.offset_top           = 128
	_lean_r_label.offset_bottom        = 144
	_lean_r_label.text                 = "►"
	_lean_r_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_lean_r_label.add_theme_font_size_override("font_size", 15)
	_lean_r_label.add_theme_color_override("font_color", Color(0.3, 0.3, 0.3, 0.22))
	_lean_r_label.mouse_filter         = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_lean_r_label)

	# Up arrow: centred below the cover/peek row, indicates window opening ahead
	_lean_u_label                      = Label.new()
	_lean_u_label.anchor_left          = 0.5
	_lean_u_label.anchor_right         = 0.5
	_lean_u_label.anchor_top           = 0.0
	_lean_u_label.anchor_bottom        = 0.0
	_lean_u_label.offset_left          = -30
	_lean_u_label.offset_right         = 30
	_lean_u_label.offset_top           = 150
	_lean_u_label.offset_bottom        = 166
	_lean_u_label.text                 = "▲ WIN"
	_lean_u_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_lean_u_label.add_theme_font_size_override("font_size", 13)
	_lean_u_label.add_theme_color_override("font_color", Color(0.3, 0.3, 0.3, 0.22))
	_lean_u_label.mouse_filter         = Control.MOUSE_FILTER_IGNORE
	_hud.add_child(_lean_u_label)

func _setup_mission_overlay() -> void:
	# Objective label — bottom-left, always visible
	_objective_label              = Label.new()
	_objective_label.anchor_left  = 0.0;  _objective_label.anchor_right  = 0.0
	_objective_label.anchor_top   = 1.0;  _objective_label.anchor_bottom = 1.0
	_objective_label.offset_top   = -44;  _objective_label.offset_bottom = -12
	_objective_label.offset_left  = 14;   _objective_label.offset_right  = 720
	_objective_label.add_theme_color_override("font_color", Color(0.92, 0.92, 0.72))
	_objective_label.add_theme_font_size_override("font_size", 15)
	_objective_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_overlay.add_child(_objective_label)

	# Full-screen win/loss overlay
	_mission_overlay        = CanvasLayer.new()
	_mission_overlay.layer  = 30
	_mission_overlay.visible = false
	add_child(_mission_overlay)

	var bg              = ColorRect.new()
	bg.anchor_right     = 1.0; bg.anchor_bottom = 1.0
	bg.color            = Color(0.0, 0.0, 0.0, 0.65)
	bg.mouse_filter     = Control.MOUSE_FILTER_IGNORE
	_mission_overlay.add_child(bg)

	_mission_label               = Label.new()
	_mission_label.anchor_left   = 0.5;  _mission_label.anchor_right  = 0.5
	_mission_label.anchor_top    = 0.5;  _mission_label.anchor_bottom = 0.5
	_mission_label.offset_left   = -240; _mission_label.offset_right  = 240
	_mission_label.offset_top    = -70;  _mission_label.offset_bottom = 70
	_mission_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_mission_label.vertical_alignment   = VERTICAL_ALIGNMENT_CENTER
	_mission_label.add_theme_font_size_override("font_size", 38)
	_mission_label.mouse_filter  = Control.MOUSE_FILTER_IGNORE
	_mission_overlay.add_child(_mission_label)

	var hint              = Label.new()
	hint.anchor_left      = 0.5;  hint.anchor_right  = 0.5
	hint.anchor_top       = 0.5;  hint.anchor_bottom = 0.5
	hint.offset_left      = -130; hint.offset_right  = 130
	hint.offset_top       = 50;   hint.offset_bottom = 90
	hint.text             = "Press R to restart"
	hint.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	hint.add_theme_color_override("font_color", Color(0.70, 0.70, 0.70))
	hint.add_theme_font_size_override("font_size", 18)
	hint.mouse_filter     = Control.MOUSE_FILTER_IGNORE
	_mission_overlay.add_child(hint)

func _on_mission_complete(success: bool) -> void:
	# Bulk AI mode handles its own run-end flow — don't pause or show the overlay.
	if _ai_ctrl != null and _ai_ctrl.is_suppressing_ui():
		return
	SimulationRunner.pause()
	_mission_overlay.visible = true
	if success:
		var flavour: String
		match GameWorld.mission_type:
			"intel":          flavour = "Intel Extracted"
			"rescue":         flavour = "Agent Rescued"
			"sabotage":       flavour = "Target Destroyed"
			"assassination":  flavour = "Commander Eliminated"
			_:                flavour = "Objective Complete"
		_mission_label.text = "MISSION COMPLETE\n" + flavour
		_mission_label.add_theme_color_override("font_color", Color(0.25, 1.0, 0.40))
	else:
		_mission_label.text = "MISSION FAILED"
		_mission_label.add_theme_color_override("font_color", Color(1.0, 0.22, 0.22))

func _update_objective_text() -> void:
	if _objective_label == null:
		return
	match GameWorld.mission_state:
		"searching":
			match GameWorld.mission_type:
				"intel":
					_objective_label.text = "OBJECTIVE  Steal the intel from the command building  [E to pick up]"
				"rescue":
					_objective_label.text = "OBJECTIVE  Rescue the agent from the command building  [E to extract]"
				"sabotage":
					_objective_label.text = "OBJECTIVE  Plant a bomb inside the command building  [E to plant]"
				"assassination":
					if GameWorld.commander_eliminated:
						_objective_label.text = "OBJECTIVE  Commander down! Return to the green extraction zone"
					else:
						_objective_label.text = "OBJECTIVE  Eliminate the commander  [purple guard]  then escape"
				_:
					_objective_label.text = "OBJECTIVE  Complete the mission"
		"has_intel":
			if GameWorld.bomb_planted:
				_objective_label.text = "BOMB PLANTED  Escape now! T-%d ticks" % GameWorld.bomb_timer
			else:
				_objective_label.text = "OBJECTIVE  Return to the green extraction zone"
		"escaped":
			_objective_label.text = "MISSION COMPLETE"
		_:
			_objective_label.text = ""

# ---- Cover actions ----------------------------------------------------------

func _try_take_cover() -> void:
	var player = GameWorld.player
	if player == null or GameWorld.world.is_empty():
		return
	if player.is_in_cover:
		player.is_in_cover    = false
		player.is_peeking     = false
		player.cover_wall_pos = Vector2i(-1, -1)
		GameWorld.log_event("Stepped out from cover.")
		return
	if not player.is_crouching:
		GameWorld.log_event("Hold Q to crouch first, then C to take cover.")
		return
	var wall := _find_adjacent_wall(player)
	if wall == Vector2i(-1, -1):
		GameWorld.log_event("No solid cover adjacent.")
		return
	player.is_in_cover    = true
	player.cover_wall_pos = wall
	GameWorld.log_event("In cover. [Z=peek  C=exit  F/LMB=peek-fire]")

func _try_peek() -> void:
	var player = GameWorld.player
	if player == null:
		return
	if not player.is_in_cover:
		GameWorld.log_event("Must be in cover to peek. [C=cover]")
		return
	player.is_peeking = not player.is_peeking
	if player.is_peeking:
		GameWorld.log_event("Peeking out — guards can see you. [Z=duck back]")
	else:
		GameWorld.log_event("Ducked behind cover.")

func _find_adjacent_wall(player: PlayerState) -> Vector2i:
	var dirs := [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1)]
	for d in dirs:
		var wx: int = player.x + d.x
		var wy: int = player.y + d.y
		if wx < 0 or wx >= Constants.GRID_W or wy < 0 or wy >= Constants.GRID_H:
			continue
		var tile := GameWorld.world[wy][wx] as Tile
		if tile != null and tile.los_opacity() >= 1.0:
			return Vector2i(wx, wy)
	return Vector2i(-1, -1)

# ---- Interaction + combat ---------------------------------------------------

func _try_interact() -> void:
	var player = GameWorld.player
	if player == null:
		return
	match GameWorld.mission_type:
		"intel", "rescue":
			if player.has_intel:
				GameWorld.log_event("Item secured — return to the extraction zone.")
				return
			if GameWorld.intel_position == Vector3.ZERO:
				GameWorld.log_event("No objective item found yet.")
				return
			var dist = player_3d.global_position.distance_to(GameWorld.intel_position)
			if dist > Constants.TILE_SIZE * 3.0:
				GameWorld.log_event("Out of reach — get closer. (%.0fm away)" % dist)
				return
			player.has_intel = true
			GameWorld.mission_state = "has_intel"
			match GameWorld.mission_type:
				"intel":  GameWorld.log_event("Intel acquired! Return to the green extraction point.")
				"rescue": GameWorld.log_event("Agent rescued! Return to the green extraction point.")
		"sabotage":
			if GameWorld.bomb_planted:
				GameWorld.log_event("Bomb already planted — get out! T-%d ticks." % GameWorld.bomb_timer)
				return
			if GameWorld.intel_position == Vector3.ZERO:
				GameWorld.log_event("Find the target inside the command building.")
				return
			var dist2 = player_3d.global_position.distance_to(GameWorld.intel_position)
			if dist2 > Constants.TILE_SIZE * 3.0:
				GameWorld.log_event("Sabotage target out of reach. (%.0fm away)" % dist2)
				return
			GameWorld.bomb_planted = true
			GameWorld.bomb_timer = 8
			GameWorld.mission_state = "has_intel"  # reuse "has_intel" as "bomb planted, now escape"
			GameWorld.log_event("Bomb planted! Escape in %d ticks!" % GameWorld.bomb_timer)
		"assassination":
			GameWorld.log_event("Eliminate the commander (marked in purple), then escape.")

func _try_throw_rock() -> void:
	var player = GameWorld.player
	if not player.is_action_ready("throw_rock"):
		GameWorld.log_event("Rock throw on cooldown.")
		return
	if player.rocks <= 0:
		GameWorld.log_event("No rocks left.")
		return

	# Calculate landing tile
	var land_x: int
	var land_y: int
	if _tactical:
		# FP mode: raycast onto the ground plane from crosshair
		var cam = player_3d.get_fp_camera()
		if cam == null:
			return
		var fwd = -cam.global_transform.basis.z
		# Intersect with y=0 plane
		var from_pos = cam.global_position
		if abs(fwd.y) < 0.001:
			fwd.y = -0.001
		var t_val = -from_pos.y / fwd.y
		var hit = from_pos + fwd * clampf(t_val, 2.0, 40.0)
		land_x = int(hit.x / Constants.TILE_SIZE)
		land_y = int(hit.z / Constants.TILE_SIZE)
	else:
		# Strategic: 6 tiles ahead of player in facing direction (use camera look)
		land_x = clampi(player.x + 6, 0, Constants.GRID_W - 1)
		land_y = clampi(player.y + 6, 0, Constants.GRID_H - 1)

	land_x = clampi(land_x, 0, Constants.GRID_W - 1)
	land_y = clampi(land_y, 0, Constants.GRID_H - 1)

	player.rocks -= 1
	player.trigger_cooldown("throw_rock")

	var ts = Constants.TILE_SIZE
	var from_3d = player_3d.global_position + Vector3(0, 0.8, 0)
	var to_3d   = Vector3(land_x * ts + ts * 0.5, 0.15, land_y * ts + ts * 0.5)
	_spawn_rock_arc(from_3d, to_3d, land_x, land_y)
	GameWorld.log_event("Rock thrown toward (%d,%d) — guards will investigate the noise." % [land_x, land_y])

func _spawn_rock_arc(from_pos: Vector3, to_pos: Vector3, land_x: int, land_y: int) -> void:
	var mat = StandardMaterial3D.new()
	mat.albedo_color = Color(0.45, 0.40, 0.35)
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	var sphere = SphereMesh.new()
	sphere.radius   = 0.09
	sphere.height   = 0.18
	sphere.material = mat
	var rock = MeshInstance3D.new()
	rock.mesh = sphere
	_effects_3d.add_child(rock)
	rock.global_position = from_pos

	var apex = (from_pos + to_pos) * 0.5 + Vector3(0, from_pos.distance_to(to_pos) * 0.45, 0)
	var travel = from_pos.distance_to(to_pos)
	var duration = clampf(travel / 22.0, 0.35, 1.1)

	var tw = create_tween()
	tw.tween_property(rock, "global_position", apex, duration * 0.5).set_ease(Tween.EASE_OUT)
	tw.tween_property(rock, "global_position", to_pos, duration * 0.5).set_ease(Tween.EASE_IN)
	tw.parallel().tween_property(rock, "rotation", Vector3(TAU * 2.0, TAU * 1.3, 0.0), duration)
	tw.tween_callback(func() -> void:
		rock.queue_free()
		# Noise burst at landing tile
		var msgs = NoiseSystem.emit(land_x, land_y, "throw_rock", GameWorld.world, GameWorld.patrols)
		for m in msgs:
			GameWorld.log_event(m)
		_spawn_noise_ring(land_x, land_y, "loud")
	)

func _update_hud(player: PlayerState) -> void:
	if not _hud.visible:
		return
	# HP bar (width scales with HP percentage)
	var hp_pct     = float(player.hp) / float(player.max_hp)
	_hp_bar.size.x = 180.0 * hp_pct
	if hp_pct > 0.6:
		_hp_bar.color = Color(0.2, 0.9, 0.2, 0.9)
	elif hp_pct > 0.3:
		_hp_bar.color = Color(0.9, 0.75, 0.1, 0.9)
	else:
		_hp_bar.color = Color(0.9, 0.15, 0.15, 0.9)

	# Stamina bar
	_st_bar.size.x = 140.0 * (player.stamina / player.max_stamina)

	# Ammo
	var _wname: String = _current_weapon.display_name if _current_weapon != null else "Rifle"
	_ammo_label.text = "[%s]  %d  /  %d gren  /  %d rocks" % [
		_wname, player.ammo, player.grenades, player.rocks]

	_update_threat_hud(player)

	# Crosshair spread + tint: white (accurate) → red (wildly inaccurate)
	if _tactical and _crosshair_bars.size() >= 2:
		var acc          = _get_move_accuracy(player)
		# Normalise: 1.25 (ADS still) → 0.0 inaccuracy;  0.15 (full sprint) → 1.0 inaccuracy
		var inaccuracy_t = clampf((1.25 - acc) / 1.10, 0.0, 1.0)
		var spread       = lerpf(1.0, 4.5, inaccuracy_t)
		var bar_col      = Color(1.0,
			lerpf(1.0, 0.1, inaccuracy_t),
			lerpf(1.0, 0.1, inaccuracy_t), 0.82)
		var hbar         = _crosshair_bars[0] as ColorRect
		hbar.offset_left   = -10.0 * spread
		hbar.offset_right  =  10.0 * spread
		hbar.color         = bar_col
		var vbar         = _crosshair_bars[1] as ColorRect
		vbar.offset_top    = -10.0 * spread
		vbar.offset_bottom =  10.0 * spread
		vbar.color         = bar_col

func _update_threat_hud(player: PlayerState) -> void:
	# Determine overall threat level and max suspicion across all living guards.
	# threat_level: 0=clear  1=eyes-on (curious)  2=searching (sweep/return)  3=detected (hunt)
	var threat_level: int  = 0
	var max_sus:      float = 0.0
	var octant_threat: Array = [0, 0, 0, 0, 0, 0, 0, 0]

	for p_obj in GameWorld.patrols:
		var p = p_obj as PatrolAgent
		if not p.is_alive():
			continue

		var p_threat: int = 0
		match p.alert_state:
			"curious":                      p_threat = 1
			"sweeping", "cautious_return":  p_threat = 2
			"hunting":                      p_threat = 3

		threat_level = maxi(threat_level, p_threat)
		max_sus      = maxf(max_sus, p.suspicion)

		# Map this guard's direction from the player onto one of 8 compass octants.
		# Octant 0 = north (tile -Y), going clockwise.
		if p_threat > 0 or p.suspicion > 0.12:
			var dx = float(p.x - player.x)
			var dy = float(p.y - player.y)
			if dx != 0.0 or dy != 0.0:
				var raw     = atan2(dy, dx)                    # east = 0, south = PI/2
				var shifted = fmod(raw + PI * 0.5 + TAU, TAU) # north = 0
				var oct     = int(round(shifted / (TAU / 8.0))) % 8
				octant_threat[oct] = maxi(octant_threat[oct], p_threat if p_threat > 0 else 1)

	# -- Threat text -----------------------------------------------------------
	match threat_level:
		0:
			_warn_label.visible = false
		1:
			_warn_label.visible = true
			_warn_label.text    = "EYES  ON"
			_warn_label.add_theme_color_override("font_color", Color(0.95, 0.88, 0.10))
		2:
			_warn_label.visible = true
			_warn_label.text    = "SEARCHING"
			_warn_label.add_theme_color_override("font_color", Color(1.00, 0.50, 0.08))
		3:
			_warn_label.visible = true
			_warn_label.text    = "DETECTED"
			_warn_label.add_theme_color_override("font_color", Color(1.00, 0.12, 0.12))

	# -- Suspicion bar ---------------------------------------------------------
	if _threat_bar_fg != null:
		_threat_bar_fg.visible   = max_sus > 0.01
		_threat_bar_fg.offset_right = -55.0 + 110.0 * max_sus
		var bar_col: Color
		match threat_level:
			1:    bar_col = Color(0.90, 0.80, 0.08, 0.85)
			2:    bar_col = Color(0.95, 0.48, 0.06, 0.88)
			3:    bar_col = Color(1.00, 0.10, 0.10, 0.92)
			_:    bar_col = Color(0.28, 0.78, 0.28, 0.75)
		_threat_bar_fg.color = bar_col

	# -- Directional dots ------------------------------------------------------
	for i in range(_threat_dir_dots.size()):
		var dot = _threat_dir_dots[i] as ColorRect
		match octant_threat[i]:
			0: dot.color = Color(0.28, 0.28, 0.28, 0.22)
			1: dot.color = Color(0.95, 0.88, 0.10, 0.90)   # yellow: curious
			2: dot.color = Color(1.00, 0.50, 0.08, 0.92)   # orange: searching
			3: dot.color = Color(1.00, 0.10, 0.10, 1.00)   # red: hunting

	# -- SEEN / HEARD pills ----------------------------------------------------
	var now_msec    = Time.get_ticks_msec()
	var any_visual  = false
	var any_heard   = false
	for p_obj in GameWorld.patrols:
		var p = p_obj as PatrolAgent
		if not p.is_alive():
			continue
		# Visual: guard currently has unobstructed LOS to the player this frame.
		if LosSystem.patrol_can_see(p, player, GameWorld.world):
			any_visual = true
		# Audio: guard's hear_noise fired within the last 1.5 s.
		if now_msec - p.last_heard_player_msec < 1500:
			any_heard = true

	if _seen_label != null:
		_seen_label.add_theme_color_override("font_color",
			Color(1.00, 0.10, 0.10, 1.0) if any_visual
			else Color(0.30, 0.30, 0.30, 0.35))

	if _heard_label != null:
		_heard_label.add_theme_color_override("font_color",
			Color(0.95, 0.85, 0.08, 1.0) if any_heard
			else Color(0.30, 0.30, 0.30, 0.35))

	# -- COVER pill ---------------------------------------------------------------
	# Color encodes passive cover quality (from the 3D raycast scan) so the player
	# always knows how well the nearby walls protect them from active threats.
	# Being actively in cover (is_in_cover) brightens the label further.
	if _cover_label != null:
		var cs: float  = GameWorld.player_cover_score
		var col: Color
		if cs > 0.65:
			# Excellent cover — wall squarely between player and threats
			col = Color(0.18, 0.92, 0.32, 1.0) if player.is_in_cover \
				else Color(0.18, 0.82, 0.28, 0.82)
		elif cs > 0.35:
			# Good partial cover
			col = Color(0.62, 0.90, 0.18, 1.0) if player.is_in_cover \
				else Color(0.60, 0.80, 0.15, 0.75)
		elif cs > 0.10:
			# Marginal — a wall nearby but not well-angled to threats
			col = Color(0.90, 0.70, 0.10, 0.90) if player.is_in_cover \
				else Color(0.75, 0.55, 0.10, 0.55)
		else:
			# Exposed — no wall within reach
			col = Color(0.30, 0.30, 0.30, 0.35)
		_cover_label.add_theme_color_override("font_color", col)

	if _peek_label != null:
		_peek_label.add_theme_color_override("font_color",
			Color(1.00, 0.60, 0.08, 1.0) if player.is_peeking
			else Color(0.30, 0.30, 0.30, 0.35))

	# -- Lean / window indicators -----------------------------------------------
	# ◄ arrow: bright yellow when actively leaning left, soft green when available, dim otherwise
	if _lean_l_label != null:
		var lc: Color
		if GameWorld.player_lean_dir == -1:
			lc = Color(1.00, 0.92, 0.15, 1.0)
		elif GameWorld.player_lean_corner_l:
			lc = Color(0.38, 0.90, 0.55, 0.85)
		else:
			lc = Color(0.30, 0.30, 0.30, 0.22)
		_lean_l_label.add_theme_color_override("font_color", lc)

	# ► arrow
	if _lean_r_label != null:
		var rc: Color
		if GameWorld.player_lean_dir == 1:
			rc = Color(1.00, 0.92, 0.15, 1.0)
		elif GameWorld.player_lean_corner_r:
			rc = Color(0.38, 0.90, 0.55, 0.85)
		else:
			rc = Color(0.30, 0.30, 0.30, 0.22)
		_lean_r_label.add_theme_color_override("font_color", rc)

	# ▲ WIN arrow: cyan when window opening detected ahead
	if _lean_u_label != null:
		_lean_u_label.add_theme_color_override("font_color",
			Color(0.30, 0.85, 1.00, 0.90) if GameWorld.player_window_ahead
			else Color(0.30, 0.30, 0.30, 0.22))

func _show_hit_flash(intensity: float) -> void:
	_hit_flash.color = Color(0.9, 0.08, 0.08, 0.55 * intensity)
	var tw = create_tween()
	tw.tween_property(_hit_flash, "color:a", 0.0, 0.45)

# ---- Noise ring (visual feedback when actions make noise) -------------------

func _spawn_noise_ring(gx: int, gy: int, noise_key: String) -> void:
	var level = Constants.NOISE_LEVELS.get(noise_key, 0)
	if level < 2:
		return
	var ts     = Constants.TILE_SIZE
	var target_r = level * ts * 0.88

	var steps = 28
	var verts = PackedVector3Array()
	for i in range(steps + 1):
		var a = 2.0 * PI * i / steps
		verts.append(Vector3(cos(a), 0.0, sin(a)))
	var arrays = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	var mesh = ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINE_STRIP, arrays)

	var mat = StandardMaterial3D.new()
	mat.albedo_color    = Color(1.0, 0.62, 0.08, 0.75)
	mat.transparency    = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.shading_mode    = BaseMaterial3D.SHADING_MODE_UNSHADED
	mesh.surface_set_material(0, mat)

	var inst = MeshInstance3D.new()
	inst.mesh            = mesh
	inst.scale           = Vector3(0.3, 1.0, 0.3)
	_effects_3d.add_child(inst)
	inst.global_position = Vector3(gx * ts + ts * 0.5, 0.2, gy * ts + ts * 0.5)

	var tw = create_tween()
	tw.tween_property(inst, "scale",  Vector3(target_r, 1.0, target_r), 0.65)
	tw.parallel().tween_property(mat, "albedo_color:a", 0.0, 0.65)
	tw.tween_callback(inst.queue_free)

# ---- Tracer bullet ----------------------------------------------------------

func _spawn_tracer(from_pos: Vector3, to_pos: Vector3) -> void:
	var dist = from_pos.distance_to(to_pos)
	if dist < 0.1:
		return
	var mat = StandardMaterial3D.new()
	mat.albedo_color              = Color(1.0, 0.95, 0.65)
	mat.emission_enabled          = true
	mat.emission                  = Color(1.0, 0.88, 0.4)
	mat.emission_energy_multiplier = 8.0
	var box      = BoxMesh.new()
	box.size     = Vector3(0.022, 0.022, dist)
	box.material = mat
	var inst     = MeshInstance3D.new()
	inst.mesh    = box
	_effects_3d.add_child(inst)
	inst.global_position = (from_pos + to_pos) * 0.5
	var dir = (to_pos - from_pos).normalized()
	var up  = Vector3.UP if abs(dir.dot(Vector3.UP)) < 0.98 else Vector3.RIGHT
	inst.global_transform.basis = Basis.looking_at(-dir, up)
	get_tree().create_timer(0.07).timeout.connect(inst.queue_free)

# ---- Raycast ----------------------------------------------------------------

## direction: override the forward vector (used for shotgun pellet spread).
## Pass Vector3.ZERO (default) to use the camera's exact forward.
func _raycast_from_camera(direction: Vector3 = Vector3.ZERO) -> Dictionary:
	var cam = player_3d.get_fp_camera()
	if cam == null:
		return {}
	var from_pos = cam.global_position
	var fwd      = direction if direction.length_squared() > 0.001 \
					else -cam.global_transform.basis.z
	var to_pos   = from_pos + fwd * 120.0
	var space    = get_viewport().find_world_3d().direct_space_state
	var query    = PhysicsRayQueryParameters3D.create(from_pos, to_pos)
	query.exclude            = [player_3d]
	query.collide_with_areas = true   # Area3D nodes (patrol hitboxes) are not hit by default
	var result   = space.intersect_ray(query)
	var hit_pos  = to_pos if result.is_empty() else result["position"]
	if not result.is_empty():
		var col = result.get("collider")
		if col is Area3D:
			var vis = col.get_parent()
			if vis and vis.has_method("flash_hit"):
				var pid: int = vis.patrol_id
				for p_obj in GameWorld.patrols:
					var p = p_obj as PatrolAgent
					if p.id == pid and p.is_alive():
						return {"hit_pos": hit_pos, "patrol": p, "visual": vis}
	return {"hit_pos": hit_pos}

# ---- Weapon switching -------------------------------------------------------

func _switch_weapon(weapon_id: String) -> void:
	var w := WeaponDef.WEAPONS.get(weapon_id) as WeaponDef
	if w == null:
		return
	_current_weapon = w
	if GameWorld.player != null:
		GameWorld.player.equipped_weapon   = weapon_id
		GameWorld.player.weapon_speed_mult = w.move_speed_mult
	player_3d.set_weapon(weapon_id, w.ads_speed_mult)
	GameWorld.log_event("[%s] equipped  (1=Pistol  2=Rifle  3=Shotgun)" % w.display_name)


# ---- Weapon range falloff ---------------------------------------------------
# Returns a [0..1] damage multiplier: 1.0 within effective range,
# falling off as an inverse-square beyond it (floors at 0.05).

func _range_mult(dist_tiles: int, weapon: WeaponDef) -> float:
	if dist_tiles <= weapon.range_tiles:
		return 1.0
	var ratio: float = weapon.range_tiles / float(maxi(dist_tiles, 1))
	return clampf(ratio * ratio, 0.05, 1.0)


# ---- Combat actions ---------------------------------------------------------

func _try_shoot() -> void:
	var player = GameWorld.player
	if not player.is_action_ready("shoot"):
		return
	if player.ammo <= 0:
		GameWorld.log_event("Out of ammo.")
		return
	# Cover / blind-fire logic:
	#   Leaning (lean_dir != 0): camera is already at the corner — fire normally.
	#   In cover, not leaning: blind fire — body stays hidden, large spread penalty.
	#   Not in cover: normal fire.
	var blind_fire: bool = player.is_in_cover \
		and not player.is_peeking \
		and GameWorld.player_lean_dir == 0
	if player.is_in_cover and not player.is_peeking and not blind_fire:
		player.is_peeking = true
		GameWorld.log_event("Peeked out to fire.")

	var weapon := _current_weapon if _current_weapon != null else WeaponDef.WEAPONS["rifle"] as WeaponDef

	player.ammo -= 1
	# Use weapon-specific cooldown instead of the generic constant.
	player.cooldowns["shoot"] = weapon.shoot_cooldown
	player.award_xp("combat", 5)
	_spawn_noise_ring(player.x, player.y, "gunshot")
	for msg in NoiseSystem.emit(player.x, player.y, "shoot", GameWorld.world, GameWorld.patrols):
		GameWorld.log_event(msg)
	if GameWorld.enemy_cmd != null:
		var jitter_x := clampi(player.x + randi_range(-1, 1), 0, GameWorld.width - 1)
		var jitter_y := clampi(player.y + randi_range(-1, 1), 0, GameWorld.height - 1)
		GameWorld.enemy_cmd.register_gunshot_heard(jitter_x, jitter_y, GameWorld.sim_tick)

	if _tactical:
		var acc:    float   = _get_move_accuracy(player)
		var muzzle: Vector3 = player_3d.get_muzzle_pos()
		player_3d.add_recoil()

		# Fire one raycast per pellet; each can have individual spread offset.
		var cam:   Camera3D = player_3d.get_fp_camera()
		var fwd:   Vector3  = -cam.global_transform.basis.z
		var right: Vector3  = cam.global_transform.basis.x
		var up:    Vector3  = cam.global_transform.basis.y

		var hit_guard:  PatrolAgent = null
		var hit_visual: Node3D      = null

		for _p in range(weapon.pellets):
			var shoot_dir: Vector3 = fwd
			var inaccuracy := clampf(1.0 - acc, 0.0, 1.0)
			var max_spread := weapon.spread_rad + inaccuracy * 0.18
			# Blind fire: firing from cover without leaning — large spread, no aim assist
			if blind_fire:
				max_spread += 0.40   # ≈ ±23° extra; suppression only
			if max_spread > 0.0 or weapon.pellets > 1:
				var angle := randf_range(-max_spread, max_spread)
				var perp  := randf() * TAU
				shoot_dir = (fwd
					+ right * cos(perp) * sin(angle)
					+ up    * sin(perp) * sin(angle)).normalized()
			var ray := _raycast_from_camera(shoot_dir)
			_spawn_tracer(muzzle, ray["hit_pos"])

			var t := ray.get("patrol") as PatrolAgent
			if t == null:
				continue
			# Accuracy gate (single pellets) — multi-pellet spread is its own gate above.
			if weapon.pellets == 1 and randf() > acc:
				if acc < 0.35:
					GameWorld.log_event("Miss — too inaccurate! (acc %.0f%%)" % (acc * 100))
				else:
					GameWorld.log_event("Miss. (acc %.0f%%)" % (acc * 100))
				continue
			# Range falloff.
			var dist_tiles: int = abs(player.x - t.x) + abs(player.y - t.y)
			var rmult      := _range_mult(dist_tiles, weapon)
			var dmg        := randi_range(weapon.damage_min, weapon.damage_max)
			dmg             = maxi(1, roundi(float(dmg) * rmult))
			if GameWorld.mission_manager != null:
				dmg = maxi(1, roundi(float(dmg) * GameWorld.mission_manager.resistance_weapon_modifier))
			t.take_damage(dmg)
			var pos_err  := clampi(dist_tiles >> 1, 0, 3)
			var approx_x := clampi(player.x + randi_range(-pos_err, pos_err), 0, GameWorld.width - 1)
			var approx_y := clampi(player.y + randi_range(-pos_err, pos_err), 0, GameWorld.height - 1)
			t.on_hit_by_player(approx_x, approx_y)
			(ray["visual"] as Node3D).call("flash_hit")
			for msg in NoiseSystem.emit(t.x, t.y, "guard_hit", GameWorld.world, GameWorld.patrols):
				GameWorld.log_event(msg)
			GameWorld.alert_guards_near(t.x, t.y, approx_x, approx_y, t.id)
			# Track first (or highest-HP) hit for end-of-shot reporting.
			if hit_guard == null:
				hit_guard  = t
				hit_visual = ray["visual"] as Node3D
			if not t.is_alive():
				GameWorld.log_event("Patrol %d eliminated." % t.id)
				GameWorld.record_kill(t)
				GameWorld.patrols.erase(t)
			elif t == hit_guard:
				var flank := LosSystem.flanking_multiplier(
					player.x - t.x, player.y - t.y, t.facing_dx, t.facing_dy)
				var range_pct := int(rmult * 100)
				GameWorld.log_event("Hit! Patrol %d: %d HP  [%s  flank×%.1f  range%d%%]" % [
					t.id, t.hp, weapon.display_name, flank, range_pct])
				if GameWorld.enemy_cmd != null:
					GameWorld.enemy_cmd.register_guard_shot(t, GameWorld.sim_tick)
		if hit_guard != null:
			_hit_stop()

	else:
		# ── Strategic (overhead) mode ───────────────────────────────────────
		var target := _nearest_patrol_in_los(player)
		if target == null:
			GameWorld.log_event("No target in sight.")
			return
		var dist_tiles: int = abs(player.x - target.x) + abs(player.y - target.y)
		# Range check: out-of-range weapons log a warning and apply heavy falloff.
		if dist_tiles > weapon.range_tiles * 2:
			GameWorld.log_event("Target out of range for %s." % weapon.display_name)
			return
		var rmult  := _range_mult(dist_tiles, weapon)
		var cover  := LosSystem.line_cover_bonus(player.x, player.y, target.x, target.y, GameWorld.world)
		var flank  := LosSystem.flanking_multiplier(
			player.x - target.x, player.y - target.y, target.facing_dx, target.facing_dy)
		var acc    := _get_move_accuracy(player)
		var chance := clampf(
			(Constants.COMBAT_BASE_HIT_CHANCE + player.combat * 0.02)
			* flank * (1.0 - cover) * acc * rmult,
			0.05, 0.95)
		# Shotgun fires pellet_count times, each with independent chance.
		var total_dmg := 0
		for _p in range(weapon.pellets):
			if randf() < chance:
				var dmg := randi_range(weapon.damage_min, weapon.damage_max)
				if GameWorld.mission_manager != null:
					dmg = maxi(1, roundi(float(dmg) * GameWorld.mission_manager.resistance_weapon_modifier))
				total_dmg += dmg
		if total_dmg > 0:
			target.take_damage(total_dmg)
			var pos_err  := clampi(dist_tiles >> 1, 0, 3)
			var approx_x := clampi(player.x + randi_range(-pos_err, pos_err), 0, GameWorld.width - 1)
			var approx_y := clampi(player.y + randi_range(-pos_err, pos_err), 0, GameWorld.height - 1)
			target.on_hit_by_player(approx_x, approx_y)
			var vis: Node3D = patrol_mgr.get_visual(target.id) as Node3D
			if vis: vis.call("flash_hit")
			_hit_stop()
			for msg in NoiseSystem.emit(target.x, target.y, "guard_hit", GameWorld.world, GameWorld.patrols):
				GameWorld.log_event(msg)
			GameWorld.alert_guards_near(target.x, target.y, approx_x, approx_y, target.id)
			if not target.is_alive():
				GameWorld.log_event("Patrol %d eliminated." % target.id)
				GameWorld.record_kill(target)
				GameWorld.patrols.erase(target)
			else:
				GameWorld.log_event("Hit! Patrol %d: %d HP  [%s  cover %.0f%%  flank×%.1f]" % [
					target.id, target.hp, weapon.display_name, cover * 100, flank])
		else:
			var miss_detail := "cover %.0f%%  flank×%.1f  acc %.0f%%" % [
				cover * 100, flank, acc * 100]
			GameWorld.log_event("Miss. (%s)" % miss_detail)

func _try_grenade() -> void:
	var player = GameWorld.player
	if not player.is_action_ready("grenade"):
		GameWorld.log_event("Grenade on cooldown.")
		return
	if player.grenades <= 0:
		GameWorld.log_event("No grenades.")
		return

	# Compute landing tile — FP: camera raycast onto the ground plane;
	# strategic: throw toward the nearest visible guard.
	var land_x: int
	var land_y: int
	if _tactical:
		var cam = player_3d.get_fp_camera()
		if cam == null:
			return
		var fwd = -cam.global_transform.basis.z
		var from_pos = cam.global_position
		if abs(fwd.y) < 0.001:
			fwd.y = -0.001
		var t_val = -from_pos.y / fwd.y
		var hit   = from_pos + fwd * clampf(t_val, 2.0, 40.0)
		land_x = clampi(int(hit.x / Constants.TILE_SIZE), 0, Constants.GRID_W - 1)
		land_y = clampi(int(hit.z / Constants.TILE_SIZE), 0, Constants.GRID_H - 1)
	else:
		var nearest = _nearest_patrol_in_los(player)
		if nearest == null:
			GameWorld.log_event("No target for grenade.")
			return
		land_x = nearest.x
		land_y = nearest.y

	player.grenades -= 1
	player.trigger_cooldown("grenade")
	_spawn_noise_ring(player.x, player.y, "explosion")
	for msg in NoiseSystem.emit(player.x, player.y, "grenade", GameWorld.world, GameWorld.patrols):
		GameWorld.log_event(msg)

	# AoE: damage all guards within blast radius, with distance falloff.
	const BLAST_RADIUS: int = 3
	var killed: Array = []
	var hit_any := false
	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var dist: int = abs(p.x - land_x) + abs(p.y - land_y)
		if dist > BLAST_RADIUS:
			continue
		var dmg := maxi(8, randi_range(25, 55) - dist * 6)
		p.take_damage(dmg)
		var vis = patrol_mgr.get_visual(p.id)
		if vis:
			vis.call("flash_hit")
		hit_any = true
		if not p.is_alive():
			killed.append(p)
		else:
			GameWorld.log_event("Grenade: Patrol %d at %d HP." % [p.id, p.hp])
	for p in killed:
		GameWorld.log_event("Grenade: Patrol %d eliminated." % p.id)
		GameWorld.record_kill(p)
		GameWorld.patrols.erase(p)
	if not hit_any:
		GameWorld.log_event("Grenade at (%d,%d) — no guards in blast radius." % [land_x, land_y])

func _try_takedown() -> void:
	var player = GameWorld.player
	if not player.is_action_ready("takedown"):
		GameWorld.log_event("Takedown on cooldown.")
		return

	# Use visual (3D) positions for range — logical tile coords lag behind the
	# smooth interpolation, so the guard looks adjacent before the tile updates.
	var knife_range = 2.5 if _tactical else Constants.TILE_SIZE * 1.5  # 2.5 m FP / 6 m strategic
	var best_dist   = knife_range
	var target: PatrolAgent = null
	var vis: Node3D = null

	for p_obj in GameWorld.patrols:
		var p = p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var pvis = patrol_mgr.get_visual(p.id)
		if pvis == null:
			continue
		var d = player_3d.global_position.distance_to((pvis as Node3D).global_position)
		if d < best_dist:
			best_dist = d
			target = p
			vis = pvis

	if target == null:
		GameWorld.log_event("No guard in range for takedown [K]. Get closer first.")
		return
	if not target.can_takedown(GameWorld.player, GameWorld.world):
		GameWorld.log_event("Guard can see you — get behind them or break their sightline.")
		return

	# Silent kill — no noise emitted
	player.trigger_cooldown("takedown")
	target.hp = 0
	GameWorld.record_kill(target)
	GameWorld.patrols.erase(target)
	if vis:
		vis.call("flash_hit")
		vis.visible = false
	player.award_xp("stealth", 25)
	GameWorld.log_event("Silent takedown — Patrol %d eliminated." % target.id)

func _try_heal() -> void:
	var player = GameWorld.player
	if not player.is_action_ready("heal"):
		GameWorld.log_event("Heal on cooldown.")
		return
	if player.medicine_supply <= 0:
		GameWorld.log_event("No medicine.")
		return
	player.medicine_supply -= 1
	player.trigger_cooldown("heal")
	var amount = 20 + player.medicine * 3
	player.heal(amount)
	player.award_xp("medicine", 15)
	GameWorld.log_event("Healed %d HP → %d/%d" % [amount, player.hp, player.max_hp])

# ---- Command mode -----------------------------------------------------------

func _open_command_mode() -> void:
	if GameWorld.resistance_cells.is_empty():
		GameWorld.log_event("No resistance cells to command.")
		return
	if _tactical:
		_set_tactical(false)
	GameWorld.command_mode             = true
	GameWorld.command_phase            = "cell"
	GameWorld.command_cell             = null
	GameWorld.command_order            = ""
	GameWorld.command_cursor           = Vector2i(GameWorld.player.x, GameWorld.player.y)
	GameWorld.command_controller_idx   = 0
	SimulationRunner.pause()

func _close_command_mode() -> void:
	GameWorld.command_mode  = false
	GameWorld.command_phase = "cell"
	GameWorld.command_cell  = null
	GameWorld.command_order = ""
	SimulationRunner.unpause()

func _handle_command_input(key: int) -> void:
	match GameWorld.command_phase:
		"cell":   _cmd_cell(key)
		"order":  _cmd_order(key)
		"target": _cmd_target(key)

func _cmd_cell(key: int) -> void:
	if key == KEY_ESCAPE or key == KEY_O:
		_close_command_mode(); return
	for i in range(mini(GameWorld.resistance_cells.size(), 9)):
		if key == KEY_1 + i:
			GameWorld.command_cell             = GameWorld.resistance_cells[i]
			GameWorld.command_phase            = "order"
			GameWorld.command_controller_idx   = 0
			return

func _cmd_order(key: int) -> void:
	if key == KEY_ESCAPE:
		GameWorld.command_phase            = "cell"
		GameWorld.command_cell             = null
		GameWorld.command_controller_idx   = 0
		return
	if ORDER_KEYS.has(key):
		GameWorld.command_order = ORDER_KEYS[key]
		var needs_target = GameWorld.command_order in \
			["attack","recon","sabotage_infra","move","ambush"]
		if needs_target:
			GameWorld.command_phase  = "target"
			GameWorld.command_cursor = Vector2i(
				GameWorld.command_cell.x, GameWorld.command_cell.y)
		else:
			_confirm_order(GameWorld.command_cell.x, GameWorld.command_cell.y)

func _cmd_target(key: int) -> void:
	if key == KEY_ESCAPE:
		GameWorld.command_phase = "order"
		GameWorld.command_order = ""; return
	var c = GameWorld.command_cursor
	match key:
		KEY_RIGHT, KEY_D: c.x = mini(c.x + 1, Constants.GRID_W - 1)
		KEY_LEFT,  KEY_A: c.x = maxi(c.x - 1, 0)
		KEY_DOWN,  KEY_S: c.y = mini(c.y + 1, Constants.GRID_H - 1)
		KEY_UP,    KEY_W: c.y = maxi(c.y - 1, 0)
		KEY_ENTER, KEY_SPACE: _confirm_order(c.x, c.y); return
	GameWorld.command_cursor = c

func _confirm_order(tx: int, ty: int) -> void:
	var msg = CommandSystem.issue_order(
		GameWorld.command_cell, GameWorld.command_order, tx, ty, GameWorld.player)
	GameWorld.log_event(msg)
	_close_command_mode()

# ---- Squad command mode -----------------------------------------------------

func _open_squad_cmd() -> void:
	if GameWorld.operatives.is_empty():
		GameWorld.log_event("No operatives in the field to command.")
		return
	if _tactical:
		_set_tactical(false)
	# Force-open the debug overlay so the minimap panel is visible.
	if not debug_ui.get("visible_overlay"):
		debug_ui.call("toggle_overlay")
	GameWorld.squad_cmd_mode   = true
	GameWorld.squad_cmd_phase  = "select_op"
	GameWorld.squad_cmd_op     = null
	GameWorld.squad_cmd_order  = ""
	GameWorld.squad_cmd_op_idx = 0
	GameWorld.squad_cmd_cursor = Vector2i(GameWorld.player.x, GameWorld.player.y)
	SimulationRunner.pause()
	GameWorld.log_event("[SQUAD CMD]  Select operative (1-9)  |  X/Esc to cancel")

func _close_squad_cmd() -> void:
	GameWorld.squad_cmd_mode  = false
	GameWorld.squad_cmd_phase = "select_op"
	GameWorld.squad_cmd_op    = null
	GameWorld.squad_cmd_order = ""
	SimulationRunner.unpause()

func _handle_squad_cmd_input(key: int) -> void:
	match GameWorld.squad_cmd_phase:
		"select_op":     _squad_select_op(key)
		"select_order":  _squad_select_order(key)
		"select_target": _squad_select_target(key)

func _squad_select_op(key: int) -> void:
	if key == KEY_ESCAPE or key == KEY_X:
		_close_squad_cmd()
		return
	var ops: Array = GameWorld.operatives
	for i in range(mini(ops.size(), 9)):
		if key == KEY_1 + i:
			var chosen_op := ops[i] as ResistanceOperativeAgent
			GameWorld.squad_cmd_op     = chosen_op
			GameWorld.squad_cmd_phase  = "select_order"
			GameWorld.squad_cmd_op_idx = i
			GameWorld.log_event("[SQUAD CMD]  Op#%d (%s) selected — 1=Move To  2=Hold  3=Go Objective  4=Evade" % [
				i + 1, chosen_op.res_role])
			return

func _squad_select_order(key: int) -> void:
	if key == KEY_ESCAPE:
		GameWorld.squad_cmd_phase  = "select_op"
		GameWorld.squad_cmd_op     = null
		return
	match key:
		KEY_1:  # Move To — needs target tile
			GameWorld.squad_cmd_order  = "cover_point"
			GameWorld.squad_cmd_phase  = "select_target"
			var op := GameWorld.squad_cmd_op as ResistanceOperativeAgent
			GameWorld.squad_cmd_cursor = op.pos if op != null else Vector2i(GameWorld.player.x, GameWorld.player.y)
			GameWorld.log_event("[SQUAD CMD]  Move to — WASD to place target, Enter to confirm")
		KEY_2:  # Hold
			GameWorld.squad_cmd_order = "hold"
			_squad_confirm_order(-1, -1)
		KEY_3:  # Go Objective
			GameWorld.squad_cmd_order = "go_objective"
			_squad_confirm_order(-1, -1)
		KEY_4:  # Evade
			GameWorld.squad_cmd_order = "evade"
			_squad_confirm_order(-1, -1)

func _squad_select_target(key: int) -> void:
	if key == KEY_ESCAPE:
		GameWorld.squad_cmd_phase = "select_order"
		GameWorld.squad_cmd_order = ""
		return
	var c := GameWorld.squad_cmd_cursor
	match key:
		KEY_RIGHT, KEY_D: c.x = mini(c.x + 1, Constants.GRID_W - 1)
		KEY_LEFT,  KEY_A: c.x = maxi(c.x - 1, 0)
		KEY_DOWN,  KEY_S: c.y = mini(c.y + 1, Constants.GRID_H - 1)
		KEY_UP,    KEY_W: c.y = maxi(c.y - 1, 0)
		KEY_ENTER, KEY_SPACE:
			_squad_confirm_order(c.x, c.y)
			return
	GameWorld.squad_cmd_cursor = c

func _squad_confirm_order(tx: int, ty: int) -> void:
	var op := GameWorld.squad_cmd_op as ResistanceOperativeAgent
	if op == null:
		_close_squad_cmd()
		return
	var order: Dictionary = {"type": GameWorld.squad_cmd_order}
	if tx >= 0 and ty >= 0:
		order["target"] = Vector2i(tx, ty)
	op.receive_order(order, GameWorld.sim_tick)
	if tx >= 0:
		GameWorld.log_event("[SQUAD CMD]  Op#%d: %s → (%d,%d)" % [
			GameWorld.operatives.find(op) + 1, GameWorld.squad_cmd_order, tx, ty])
	else:
		GameWorld.log_event("[SQUAD CMD]  Op#%d: %s" % [
			GameWorld.operatives.find(op) + 1, GameWorld.squad_cmd_order])
	_close_squad_cmd()

# ---- Controller helpers -----------------------------------------------------

func _on_joy_connection_changed(device: int, connected: bool) -> void:
	if device != 0:
		return
	_controller_connected = connected
	GameWorld.log_event("Controller %s." % ("connected" if connected else "disconnected"))

func _handle_joy_button(btn: int) -> void:
	# Command mode gets priority
	if GameWorld.command_mode:
		match btn:
			JOY_BUTTON_A:
				_joy_command_confirm()
			JOY_BUTTON_B:
				_handle_command_input(KEY_ESCAPE)
			JOY_BUTTON_BACK:
				_handle_command_input(KEY_ESCAPE)
			JOY_BUTTON_LEFT_SHOULDER:   # LB — previous item
				_joy_menu_step(-1)
			JOY_BUTTON_RIGHT_SHOULDER:  # RB — next item
				_joy_menu_step(1)
			JOY_BUTTON_DPAD_UP:
				_joy_dpad_command(JOY_BUTTON_DPAD_UP)
			JOY_BUTTON_DPAD_DOWN:
				_joy_dpad_command(JOY_BUTTON_DPAD_DOWN)
			JOY_BUTTON_DPAD_LEFT:
				_joy_dpad_command(JOY_BUTTON_DPAD_LEFT)
			JOY_BUTTON_DPAD_RIGHT:
				_joy_dpad_command(JOY_BUTTON_DPAD_RIGHT)
		return

	# Normal gameplay buttons
	match btn:
		JOY_BUTTON_A:                _try_interact()
		JOY_BUTTON_X:                _try_takedown()
		JOY_BUTTON_Y:                _try_grenade()
		JOY_BUTTON_B:                _try_heal()
		JOY_BUTTON_RIGHT_SHOULDER:   _try_throw_rock()
		JOY_BUTTON_START:
			_set_tactical(not _tactical)
		JOY_BUTTON_BACK:
			# Toggle the debug/minimap overlay (Tab equivalent) — command mode lives there
			debug_ui.call("toggle_overlay")
			if not debug_ui.get("visible_overlay") and GameWorld.command_mode:
				_close_command_mode()
		# D-pad player movement is handled by Player3D polling directly
		# L3 (left stick click) — sprint toggle, handled in Player3D

# D-pad single press inside command mode
func _joy_dpad_command(btn: int) -> void:
	match GameWorld.command_phase:
		"cell":
			match btn:
				JOY_BUTTON_DPAD_UP:   _joy_menu_step(-1)
				JOY_BUTTON_DPAD_DOWN: _joy_menu_step(1)
		"order":
			match btn:
				JOY_BUTTON_DPAD_UP:   _joy_menu_step(-1)
				JOY_BUTTON_DPAD_DOWN: _joy_menu_step(1)
		"target":
			match btn:
				JOY_BUTTON_DPAD_UP:    _handle_command_input(KEY_UP)
				JOY_BUTTON_DPAD_DOWN:  _handle_command_input(KEY_DOWN)
				JOY_BUTTON_DPAD_LEFT:  _handle_command_input(KEY_LEFT)
				JOY_BUTTON_DPAD_RIGHT: _handle_command_input(KEY_RIGHT)

# Cycle the menu selection index for cell/order phases
func _joy_menu_step(dir: int) -> void:
	match GameWorld.command_phase:
		"cell":
			var n = GameWorld.resistance_cells.size()
			if n > 0:
				GameWorld.command_controller_idx = wrapi(
					GameWorld.command_controller_idx + dir, 0, n)
		"order":
			GameWorld.command_controller_idx = wrapi(
				GameWorld.command_controller_idx + dir, 0, Constants.ORDER_TYPES.size())

# Confirm the currently highlighted item
func _joy_command_confirm() -> void:
	match GameWorld.command_phase:
		"cell":
			var idx = GameWorld.command_controller_idx
			if idx < GameWorld.resistance_cells.size():
				_cmd_cell(KEY_1 + idx)
				GameWorld.command_controller_idx = 0
		"order":
			var idx = GameWorld.command_controller_idx
			if idx < Constants.ORDER_TYPES.size():
				_cmd_order(KEY_1 + idx)
				GameWorld.command_controller_idx = 0
		"target":
			_handle_command_input(KEY_ENTER)

# Continuous polling for D-pad repeat and left-stick cursor in target phase
func _poll_command_controller(_delta: float) -> void:
	if GameWorld.command_phase == "target":
		# Left stick moves cursor with repeat
		if _joy_stick_cd <= 0.0:
			var lx = Input.get_joy_axis(0, JOY_AXIS_LEFT_X)
			var ly = Input.get_joy_axis(0, JOY_AXIS_LEFT_Y)
			var moved = false
			if absf(lx) > 0.5:
				_handle_command_input(KEY_RIGHT if lx > 0.0 else KEY_LEFT)
				moved = true
			if absf(ly) > 0.5:
				_handle_command_input(KEY_DOWN if ly > 0.0 else KEY_UP)
				moved = true
			if moved:
				_joy_stick_cd = 0.16

	# D-pad repeat (all phases)
	if _joy_dpad_cd <= 0.0:
		var moved = false
		if   Input.is_joy_button_pressed(0, JOY_BUTTON_DPAD_UP):
			_joy_dpad_command(JOY_BUTTON_DPAD_UP);    moved = true
		elif Input.is_joy_button_pressed(0, JOY_BUTTON_DPAD_DOWN):
			_joy_dpad_command(JOY_BUTTON_DPAD_DOWN);  moved = true
		elif Input.is_joy_button_pressed(0, JOY_BUTTON_DPAD_LEFT):
			_joy_dpad_command(JOY_BUTTON_DPAD_LEFT);  moved = true
		elif Input.is_joy_button_pressed(0, JOY_BUTTON_DPAD_RIGHT):
			_joy_dpad_command(JOY_BUTTON_DPAD_RIGHT); moved = true
		if moved:
			_joy_dpad_cd = 0.18

# ---- Helpers ----------------------------------------------------------------

func _nearest_patrol_in_los(player: PlayerState) -> PatrolAgent:
	var best: PatrolAgent = null
	var best_dist = INF
	for p_obj in GameWorld.patrols:
		var p = p_obj as PatrolAgent
		if not p.is_alive(): continue
		var dist = abs(p.x - player.x) + abs(p.y - player.y)
		if dist > Constants.PATROL_ALERT_VISION_RADIUS + 4: continue
		if LosSystem.has_los(player.x, player.y, p.x, p.y, GameWorld.world):
			if dist < best_dist:
				best_dist = dist
				best = p
	return best

# Briefly near-freezes the world when a bullet connects — makes hits feel meaty.
# Uses a real-time timer so the freeze itself is not affected by time_scale.
func _hit_stop(duration: float = 0.038) -> void:
	if _hit_stopping:
		return
	_hit_stopping     = true
	Engine.time_scale = 0.08   # brief punch, not bullet-time
	await get_tree().create_timer(duration, true, false, false).timeout
	Engine.time_scale = 1.0
	_hit_stopping     = false

# Returns an accuracy multiplier (0.15–1.25) based on movement, ADS, and weapon.
# Standing still = 1.0,  sprinting full speed = 0.15,  ADS = up to weapon bonus.
func _get_move_accuracy(player: PlayerState) -> float:
	var vel_2d      = Vector2(player_3d.velocity.x, player_3d.velocity.z)
	var horiz_speed = vel_2d.length()
	var max_spd     = Constants.PLAYER_MOVE_SPEED * (1.6 if player.is_sprinting else 1.0)
	var spd_frac    = clampf(horiz_speed / maxf(max_spd, 0.1), 0.0, 1.0)

	var acc: float
	if player.is_sprinting:
		acc = lerpf(0.55, 0.15, spd_frac)
	else:
		acc = lerpf(1.0, 0.55, spd_frac)

	# Apply weapon-specific movement accuracy modifier.
	if _current_weapon != null:
		acc *= _current_weapon.move_acc_mult

	# ADS accuracy bonus — magnitude varies by weapon.
	var ads_mult: float = _current_weapon.ads_acc_mult if _current_weapon != null else 1.40
	if player.is_aiming:
		acc = minf(acc * ads_mult, 1.25)

	return acc

func _tile_passable(x: int, y: int) -> bool:
	var world = GameWorld.world
	if y < 0 or y >= world.size(): return false
	var row = world[y] as Array
	if x < 0 or x >= row.size(): return false
	return (row[x] as Tile).is_passable()
