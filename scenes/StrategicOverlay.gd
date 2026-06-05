extends CanvasLayer

# ============================================================================
# StrategicOverlay — on-screen view of the campaign layer (slice #7).
#
# Toggled with M. Shows:
#   • a district map of the city, colour-coded by a selectable metric
#     (control / heat / support / occupier-intel), with safehouses marked;
#   • both factions' resource pools;
#   • a per-district table (control/heat/support/intel/guards);
#   • a live strategic event log ([STRAT]/[ECON]/[RESIST]/[RES-AI]/[OCC]).
#
# Because a strategic turn is only every DAY_TICKS (~5 min at 1 Hz), the overlay
# also offers a debug "step turn now" (Enter) so the state can be watched evolve.
# ============================================================================

const METRICS := ["control", "heat", "support", "known_resistance"]
const MAP_PX:   int = 460          # on-screen size of the district map
const LOG_MAX:  int = 16

var _metric_idx: int = 0
var _map_tex:    TextureRect = null
var _res_label:  RichTextLabel = null
var _dist_label: RichTextLabel = null
var _log_label:  RichTextLabel = null
var _title:      Label = null
var _log:        Array = []        # ring buffer of strategic log lines

func _ready() -> void:
	layer = 150
	visible = false
	_build_ui()
	GameWorld.tick_completed.connect(_on_tick)
	GameWorld.strategic_turn.connect(func(_t): _refresh())
	GameWorld.world_generated.connect(func(): _log.clear(); _refresh())

func toggle() -> void:
	visible = not visible
	if visible:
		_refresh()

func _on_tick(_tick: int, msgs: Array) -> void:
	for m in msgs:
		var s := String(m)
		if s.begins_with("[STRAT]") or s.begins_with("[ECON]") \
				or s.begins_with("[RESIST]") or s.begins_with("[RES-AI]") \
				or s.begins_with("[OCC]") or s.begins_with("[ARMS]"):
			_log.append(s)
	while _log.size() > LOG_MAX:
		_log.pop_front()
	if visible:
		_refresh_log()

func _input(event: InputEvent) -> void:
	if not visible:
		return
	if event is InputEventKey and event.pressed and not event.echo:
		match event.keycode:
			KEY_M, KEY_ESCAPE:
				visible = false
				get_viewport().set_input_as_handled()
			KEY_TAB:
				_metric_idx = (_metric_idx + 1) % METRICS.size()
				_refresh()
				get_viewport().set_input_as_handled()
			KEY_ENTER, KEY_KP_ENTER:
				# Debug: force a strategic turn now so the campaign can be watched.
				var m := GameWorld.run_strategic_turn()
				_on_tick(0, m)
				_refresh()
				get_viewport().set_input_as_handled()

# ---------------------------------------------------------------------------
# UI construction

func _build_ui() -> void:
	var bg := ColorRect.new()
	bg.color = Color(0.03, 0.04, 0.06, 0.92)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(bg)

	_title = Label.new()
	_title.position = Vector2(24, 16)
	_title.add_theme_font_size_override("font_size", 22)
	_title.add_theme_color_override("font_color", Color(0.9, 0.93, 1.0))
	add_child(_title)

	# District map (left).
	_map_tex = TextureRect.new()
	_map_tex.position = Vector2(24, 56)
	_map_tex.custom_minimum_size = Vector2(MAP_PX, MAP_PX)
	_map_tex.size = Vector2(MAP_PX, MAP_PX)
	_map_tex.stretch_mode = TextureRect.STRETCH_SCALE
	_map_tex.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	add_child(_map_tex)

	var hint := Label.new()
	hint.position = Vector2(24, 56 + MAP_PX + 6)
	hint.add_theme_color_override("font_color", Color(0.6, 0.65, 0.72))
	hint.text = "[Tab] cycle metric   [Enter] step strategic turn   [M/Esc] close   ◆ = safehouse"
	add_child(hint)

	# Right column: resources, districts, log.
	var rx: float = 24 + MAP_PX + 28
	_res_label = _make_rich(Vector2(rx, 56), Vector2(520, 120))
	_dist_label = _make_rich(Vector2(rx, 186), Vector2(520, 230))
	_log_label = _make_rich(Vector2(rx, 426), Vector2(520, 240))

func _make_rich(pos: Vector2, sz: Vector2) -> RichTextLabel:
	var r := RichTextLabel.new()
	r.bbcode_enabled = true
	r.fit_content = false
	r.scroll_active = false
	r.position = pos
	r.custom_minimum_size = sz
	r.size = sz
	r.add_theme_font_size_override("normal_font_size", 14)
	add_child(r)
	return r

# ---------------------------------------------------------------------------
# Refresh

func _refresh() -> void:
	if GameWorld.strategic == null:
		return
	var metric: String = METRICS[_metric_idx]
	var camp := ""
	if GameWorld.campaign != null:
		camp = "   ◖ %s  lib %.0f%%  tier %d" % [
			String(GameWorld.campaign.status).to_upper(),
			GameWorld.campaign.liberation * 100.0, GameWorld.campaign.tier]
	_title.text = "STRATEGIC MAP — %s   (turn %d)%s" % [
		metric.to_upper().replace("_", " "), GameWorld.strategic.turn, camp]
	_rebuild_map(metric)
	_refresh_resources()
	_refresh_districts()
	_refresh_log()

func _rebuild_map(metric: String) -> void:
	var w: int = GameWorld.width
	var h: int = GameWorld.height
	if GameWorld.district_grid.is_empty():
		return
	var img := Image.create(w, h, false, Image.FORMAT_RGB8)
	for y in range(h):
		var row: Array = GameWorld.district_grid[y]
		for x in range(w):
			var id: int = row[x]
			if id < 0:
				img.set_pixel(x, y, Color(0.08, 0.09, 0.10))
				continue
			var st: Dictionary = GameWorld.strategic.state_of(id)
			img.set_pixel(x, y, _metric_color(metric, float(st.get(metric, 0.0))))
	# Mark safehouses.
	if GameWorld.resistance_net != null:
		for sh in GameWorld.resistance_net.safehouses:
			var t: Vector2i = sh["tile"]
			if t.x >= 0 and t.x < w and t.y >= 0 and t.y < h:
				_blob(img, t.x, t.y, Color(1.0, 0.0, 0.9))
	_map_tex.texture = ImageTexture.create_from_image(img)

func _blob(img: Image, cx: int, cy: int, col: Color) -> void:
	for dy in range(-1, 2):
		for dx in range(-1, 2):
			var x: int = cx + dx
			var y: int = cy + dy
			if x >= 0 and x < img.get_width() and y >= 0 and y < img.get_height():
				img.set_pixel(x, y, col)

func _metric_color(metric: String, v: float) -> Color:
	match metric:
		"control":          # red (lost) → green (held)
			return Color(1.0 - v, 0.2 + 0.7 * v, 0.15)
		"heat":             # dark → hot red
			return Color(0.12 + 0.88 * v, 0.12 * (1.0 - v), 0.10)
		"support":          # blue (occupier) → red (resistance)
			return Color(0.15 + 0.8 * v, 0.12, 0.8 * (1.0 - v) + 0.1)
		"known_resistance": # dark → yellow (occupier knows)
			return Color(0.15 + 0.8 * v, 0.15 + 0.7 * v, 0.12)
	return Color(0.3, 0.3, 0.3)

func _refresh_resources() -> void:
	if GameWorld.economy == null:
		return
	var e = GameWorld.economy
	var s := "[b]RESOURCES[/b]\n"
	s += "[color=#9fb4ff]Occupier[/color]   funds %.0f   supplies %.0f   intel %.0f   reinf %.1f\n" % [
		e.amount("occupier", "funds"), e.amount("occupier", "supplies"),
		e.amount("occupier", "intel"), e.amount("occupier", "reinforcement_budget")]
	s += "[color=#ff9f9f]Resistance[/color]  funds %.0f   weapons %.0f   ammo %.0f   recruits %.1f   supplies %.0f\n" % [
		e.amount("resistance", "funds"), e.amount("resistance", "weapons"),
		e.amount("resistance", "ammo"), e.amount("resistance", "recruits"),
		e.amount("resistance", "supplies")]
	if GameWorld.resistance_net != null:
		s += "Cells %d   Members %d   Safehouses %d   Support %.0f%%" % [
			GameWorld.resistance_net.cells.size(),
			GameWorld.resistance_net.total_members(),
			GameWorld.resistance_net.safehouses.size(),
			GameWorld.strategic.global_support() * 100.0]
	_res_label.text = s

func _refresh_districts() -> void:
	var s := "[b]DISTRICTS[/b]  (ctrl / heat / support / intel / guards)\n"
	var ds: Array = GameWorld.strategic.districts.duplicate()
	ds.sort_custom(func(a, b): return float(a["heat"]) > float(b["heat"]))
	for d in ds:
		s += "%-12s  %3.0f%%  %.2f  %3.0f%%  %.2f  %d\n" % [
			GameWorld.strategic._label(d).left(12),
			float(d["occupier_control"]) * 100.0, float(d["heat"]),
			float(d["support"]) * 100.0, float(d["known_resistance"]),
			int(d["occupier_presence"])]
	_dist_label.text = s

func _refresh_log() -> void:
	var s := "[b]STRATEGIC LOG[/b]\n"
	for line in _log:
		s += _colorize(String(line)) + "\n"
	_log_label.text = s

func _colorize(line: String) -> String:
	if line.begins_with("[OCC]"):     return "[color=#9fb4ff]" + line + "[/color]"
	if line.begins_with("[RES-AI]"):  return "[color=#ffcf8f]" + line + "[/color]"
	if line.begins_with("[RESIST]"):  return "[color=#ff9f9f]" + line + "[/color]"
	if line.begins_with("[ARMS]"):    return "[color=#ffd0f0]" + line + "[/color]"
	if line.begins_with("[ECON]"):    return "[color=#9fe0b0]" + line + "[/color]"
	return "[color=#cccccc]" + line + "[/color]"
