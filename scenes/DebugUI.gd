extends CanvasLayer

# Bird's-eye 2D debug overlay — renders the grid as coloured squares
# so the simulation can be tested before 3D art exists.
# Toggle with Tab.

var visible_overlay:      bool = false  # toggle with Tab
var belief_map_overlay:   bool = true   # always on; B key can toggle it off
var command_pic_overlay:  bool = false  # toggle with C — hierarchical command picture

var _draw_node: Node2D
var _font: Font

const CELL_SIZE: int = 10  # pixels per tile; 10 fits a 48×48 grid on screen

func _ready() -> void:
	_draw_node         = Node2D.new()
	_draw_node.visible = false   # hidden until Tab is pressed
	_draw_node.draw.connect(_on_draw)
	add_child(_draw_node)

	SimulationRunner.post_tick.connect(func(_t): _draw_node.queue_redraw())
	GameWorld.world_generated.connect(func(): _draw_node.queue_redraw())

func toggle_overlay() -> void:
	visible_overlay    = not visible_overlay
	_draw_node.visible = visible_overlay

func _input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed:
		if event.keycode == KEY_TAB:
			if not GameWorld.squad_cmd_mode:
				toggle_overlay()
		elif event.keycode == KEY_B:
			belief_map_overlay = not belief_map_overlay
			_draw_node.queue_redraw()
		elif event.keycode == KEY_C:
			command_pic_overlay = not command_pic_overlay
			_draw_node.queue_redraw()

func _on_draw() -> void:
	if not visible_overlay:
		return
	var world = GameWorld.world
	var player = GameWorld.player
	if world.is_empty() or player == null:
		return

	_draw_tiles(world, player)
	_draw_belief_heat_map()   # always on; toggle with B
	_draw_patrols(player)
	_draw_cells()
	_draw_player(player)
	if command_pic_overlay:
		_draw_command_picture()
	_draw_hud(player)
	_draw_event_log()
	_draw_debug_legend()
	if GameWorld.command_mode:
		_draw_command_overlay()
		_draw_node.queue_redraw()  # keep redrawing while command mode is open
	if GameWorld.squad_cmd_mode:
		_draw_squad_cmd_overlay()
		_draw_node.queue_redraw()  # keep redrawing while squad command mode is open

func _draw_tiles(world: Array, player: PlayerState) -> void:
	for row in world:
		for tile_obj in row:
			var tile = tile_obj as Tile
			var rect = Rect2(tile.x * CELL_SIZE, tile.y * CELL_SIZE, CELL_SIZE - 1, CELL_SIZE - 1)
			var vis = _visible_state(tile, player)
			if vis == "unknown":
				continue   # transparent — 3D scene / sky shows through in FP mode
			var col: Color
			match vis:
				"fresh":
					col = Constants.COLORS.get(tile.terrain, Color(0.15, 0.15, 0.15))
				"stale":
					col = Constants.COLORS.get(tile.terrain, Color.BLACK) * 0.35
					col.a = 1.0
			_draw_node.draw_rect(rect, col)

			if vis in ["fresh", "stale"]:
				if tile.base_level == 1:
					_draw_node.draw_circle(rect.get_center(), CELL_SIZE * 0.2,
						Constants.COLORS["hideout"])
				elif tile.base_level >= 2:
					_draw_node.draw_circle(rect.get_center(), CELL_SIZE * 0.25,
						Constants.COLORS["base"])
				if tile.resistance_contact and not tile.contact_looted and vis == "fresh":
					_draw_node.draw_circle(Vector2(rect.position.x + 4, rect.position.y + 4),
						3.0, Constants.COLORS["contact"])

func _draw_patrols(player: PlayerState) -> void:
	for p_obj in GameWorld.patrols:
		var p = p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var tile = (GameWorld.world[p.y] as Array)[p.x] as Tile
		var vis = _visible_state(tile, player)
		var rec = player.knowledge.get_record(p.x, p.y)
		var known = rec != null and rec.has_patrol and not rec.is_unknown()
		if vis != "fresh" and not known:
			continue
		var center = Vector2(p.x * CELL_SIZE + CELL_SIZE / 2, p.y * CELL_SIZE + CELL_SIZE / 2)
		var col = Constants.COLORS.get("patrol_" + p.alert_state, Constants.COLORS["patrol"])
		var radius = CELL_SIZE * 0.35 if p.guard_type == "commander" else CELL_SIZE * 0.28
		_draw_node.draw_circle(center, radius, col)
		# Suspicion arc overlay (yellow fill proportional to suspicion)
		if p.suspicion > 0.02 and vis == "fresh":
			var sc = Color(1.0, lerpf(0.1, 0.85, 1.0 - p.suspicion), 0.0, 0.55)
			_draw_node.draw_circle(center, radius * p.suspicion, sc)
		# Facing arrow
		if vis == "fresh" and (p.facing_dx != 0 or p.facing_dy != 0):
			var tip = center + Vector2(p.facing_dx, p.facing_dy) * (CELL_SIZE * 0.4)
			_draw_node.draw_line(center, tip, Color.WHITE, 1.5)

		# Belief state visualisation:
		#   dashed arc  = uncertainty radius (grows as player hides)
		#   filled disc = filled probability region scaled to confidence
		#   cross       = exact belief centre (last known / estimated position)
		#   line        = investigation vector from guard to belief centre
		#   label       = confidence %, state, and action flags
		if p.belief.is_active():
			var conf = p.belief.confidence
			var br   = p.belief.radius * CELL_SIZE
			var bct  = Vector2(
				p.belief.pos.x * CELL_SIZE + CELL_SIZE * 0.5,
				p.belief.pos.y * CELL_SIZE + CELL_SIZE * 0.5)
			var guard_pt = Vector2(p.x * CELL_SIZE + CELL_SIZE * 0.5,
				p.y * CELL_SIZE + CELL_SIZE * 0.5)

			# Investigation vector line (guard → belief centre)
			_draw_node.draw_line(guard_pt, bct,
				Color(1.0, 0.55, 0.0, conf * 0.5), 1.0)

			# Filled probability disc — area shrinks as confidence grows
			# (high conf = tight spot, low conf = diffuse blob)
			var fill_r = maxf(3.0, br * (1.0 - conf * 0.55))
			_draw_node.draw_circle(bct, fill_r,
				Color(1.0, 0.45, 0.0, conf * 0.22))

			# Uncertainty radius arc
			_draw_node.draw_arc(bct, br, 0.0, TAU, 24,
				Color(1.0, 0.45, 0.0, conf * 0.60), 1.5)

			# Cross marker at exact belief centre — brighter when freshly spotted
			var ch = 4.5
			var cc = Color(1.0, 0.75, 0.1, conf)
			_draw_node.draw_line(bct + Vector2(-ch, 0), bct + Vector2(ch, 0), cc, 2.0)
			_draw_node.draw_line(bct + Vector2(0, -ch), bct + Vector2(0, ch), cc, 2.0)

			# Confidence % label near the guard (not at belief centre, avoids clutter)
			var flags: String = ""
			if p.is_aiming:    flags += " ADS"
			if p.is_crouching: flags += " CRO"
			if p.chaos_timer > 0: flags += " CHX"
			var n_events: int = p.belief.events.size()
			# Show tactical role if assigned, otherwise show action
			var action_str: String = p.tactical_role.left(5).to_upper() \
				if p.tactical_role != "" else p.current_action.left(4).to_upper()
			_label(p.x * CELL_SIZE + CELL_SIZE + 1, p.y * CELL_SIZE - 9,
				"%d%%  %s  e%d%s" % [roundi(conf * 100), action_str, n_events, flags],
				Color(1.0, 0.70, 0.15, conf * 0.9))

func _draw_cells() -> void:
	for c_obj in GameWorld.resistance_cells:
		var cell = c_obj as ResistanceCellAgent
		var center = Vector2(cell.x * CELL_SIZE + CELL_SIZE / 2, cell.y * CELL_SIZE + CELL_SIZE / 2)
		var col = Constants.COLORS.get("cell_" + cell.role, Constants.COLORS["resistance_cell"])
		_draw_node.draw_circle(center, CELL_SIZE * 0.22, col)

func _draw_player(player: PlayerState) -> void:
	var wound_colors = [
		Constants.COLORS["player"],
		Color(0.9, 0.7, 0.3),
		Color(0.9, 0.4, 0.1),
		Color(0.8, 0.1, 0.1),
	]
	var col = wound_colors[clampi(player.wound_level, 0, 3)]
	var center = Vector2(player.x * CELL_SIZE + CELL_SIZE / 2, player.y * CELL_SIZE + CELL_SIZE / 2)
	_draw_node.draw_circle(center, CELL_SIZE * 0.35, col)

func _draw_hud(player: PlayerState) -> void:
	var panel_x = Constants.GRID_W * CELL_SIZE + 10
	var y = 10
	var line_h = 18

	_label(panel_x, y, "HP %d/%d  W:%d" % [player.hp, player.max_hp, player.wound_level],
		_hp_color(player))
	y += line_h
	_label(panel_x, y, "Stamina %.0f" % player.stamina, Color(0.3, 0.7, 1.0))
	y += line_h
	_label(panel_x, y, "Ammo:%d  Gren:%d  Med:%d  Rocks:%d" % [player.ammo, player.grenades, player.medicine_supply, player.rocks],
		Color(0.8, 0.8, 0.6))
	y += line_h
	_label(panel_x, y, "Tick:%d  Mission:%s [%s]" % [GameWorld.sim_tick, GameWorld.mission_type, GameWorld.mission_state],
		Color(0.5, 0.5, 0.5))
	y += line_h * 2

	_label(panel_x, y, "Skills:", Color(0.7, 0.7, 0.7))
	y += line_h
	for sk in ["stealth","combat","medicine","command_skill"]:
		_label(panel_x, y, "  %s %d" % [sk, player.get(sk)], Color(0.6, 0.6, 0.6))
		y += line_h

	y += line_h
	_label(panel_x, y, "Cells:", Color(0.7, 0.7, 0.7))
	y += line_h
	for c_obj in GameWorld.resistance_cells:
		var cell = c_obj as ResistanceCellAgent
		var ord_str = "idle"
		var cur_ord = cell.current_order()
		if cur_ord:
			ord_str = cur_ord.order_type + "(%d)" % cur_ord.ticks_remaining
		_label(panel_x, y, "  [%s] %s mor:%.0f%%" % [cell.role, ord_str, cell.morale * 100],
			Color(0.5, 0.8, 0.9))
		y += line_h

	# ---- Enemy Command System status ----------------------------------------
	if GameWorld.enemy_cmd != null:
		y += line_h * 0.5
		_label(panel_x, y, "EnemyCMD:", Color(0.9, 0.55, 0.20))
		y += line_h
		for line in GameWorld.enemy_cmd.debug_summary():
			_label(panel_x, y, "  " + line, Color(0.75, 0.50, 0.25))
			y += line_h

func _draw_event_log() -> void:
	var events = GameWorld.recent_events(10)
	var panel_x = Constants.GRID_W * CELL_SIZE + 10
	var y = 500
	_label(panel_x, y, "Events:", Color(0.7, 0.7, 0.7))
	y += 18
	for ev in events:
		_label(panel_x, y, "T%d: %s" % [ev["tick"], ev["message"]], Color(0.6, 0.6, 0.6))
		y += 16

# ---------------------------------------------------------------------------
# Belief heat map (toggle with B)
# ---------------------------------------------------------------------------
# Each guard's active belief is treated as a Gaussian probability distribution
# centered at belief.pos with sigma ≈ radius / 2.5.
# All guard contributions are summed per tile, normalised, then rendered as a
# colour gradient:   faint blue (low) → yellow (medium) → bright red (high).
# ---------------------------------------------------------------------------
func _draw_belief_heat_map() -> void:
	var gw = GameWorld.width
	var gh = GameWorld.height
	if gw == 0 or gh == 0:
		return

	# --- enemy heat: where guards believe the player is (orange → red) ----
	var enemy_heat: PackedFloat32Array = PackedFloat32Array()
	enemy_heat.resize(gw * gh)
	enemy_heat.fill(0.0)
	for p_obj in GameWorld.patrols:
		var p = p_obj as PatrolAgent
		if not p.is_alive() or not p.belief.is_active():
			continue
		_accumulate_gaussian(enemy_heat, gw, gh,
			p.belief.pos.x, p.belief.pos.y,
			p.belief.confidence, maxf(1.0, p.belief.radius / 2.5))
	var enemy_max: float = 0.0
	for v in enemy_heat:
		if v > enemy_max: enemy_max = v

	# --- friendly heat: operative positions (cyan) -------------------------
	var friend_heat: PackedFloat32Array = PackedFloat32Array()
	friend_heat.resize(gw * gh)
	friend_heat.fill(0.0)
	for op_obj in GameWorld.operatives:
		var op = op_obj as ResistanceOperativeAgent
		var st = op.agent_state if op.agent_state != null else GameWorld.player
		if st == null or not st.is_alive():
			continue
		_accumulate_gaussian(friend_heat, gw, gh, float(op.pos.x), float(op.pos.y), 1.0, 1.2)
	var friend_max: float = 0.0
	for v in friend_heat:
		if v > friend_max: friend_max = v

	if enemy_max < 0.01 and friend_max < 0.01:
		return

	# --- draw: enemy over friendly when both present -----------------------
	for ty in range(gh):
		for tx in range(gw):
			var rect = Rect2(tx * CELL_SIZE, ty * CELL_SIZE, CELL_SIZE - 1, CELL_SIZE - 1)
			var eh := enemy_heat[ty * gw + tx] / maxf(enemy_max, 0.01)
			var fh := friend_heat[ty * gw + tx] / maxf(friend_max, 0.01)
			if eh >= 0.04:
				_draw_node.draw_rect(rect, _heat_color(eh))
			elif fh >= 0.04:
				var alpha := lerpf(0.18, 0.72, fh)
				_draw_node.draw_rect(rect,
					Color(lerpf(0.0, 0.2, fh), lerpf(0.6, 0.95, fh), lerpf(1.0, 0.8, fh), alpha))

	# Label below the grid
	_label(4, gh * CELL_SIZE + 4,
		"BELIEF MAP (B) — enemy: red=certain blue=uncertain  |  cyan = friendlies",
		Color(1.0, 0.75, 0.2, 0.85))

func _heat_color(h: float) -> Color:
	# blue (cold / uncertain) → yellow → red (hot / certain)
	h = clampf(h, 0.0, 1.0)
	var alpha = lerpf(0.18, 0.72, h)
	if h < 0.5:
		# blue → yellow
		var t = h * 2.0
		return Color(lerpf(0.0, 1.0, t), lerpf(0.1, 0.9, t), lerpf(0.7, 0.0, t), alpha)
	else:
		# yellow → red
		var t = (h - 0.5) * 2.0
		return Color(1.0, lerpf(0.9, 0.05, t), 0.0, alpha)

# ---------------------------------------------------------------------------
# Shared Gaussian accumulator (used by belief heat map AND the mini-map).
# Adds a Gaussian blob centred at (bx, by) with given confidence and sigma
# into the flat heat array.  Same function for every AI actor type.
# ---------------------------------------------------------------------------
func _accumulate_gaussian(heat: PackedFloat32Array, gw: int, gh: int,
		bx: float, by: float, conf: float, sigma: float) -> void:
	var reach := ceili(sigma * 3.0)
	for dy in range(-reach, reach + 1):
		for dx in range(-reach, reach + 1):
			var tx := roundi(bx) + dx
			var ty := roundi(by) + dy
			if tx < 0 or tx >= gw or ty < 0 or ty >= gh:
				continue
			var dist_sq := (float(tx) - bx) * (float(tx) - bx) + \
						   (float(ty) - by) * (float(ty) - by)
			heat[ty * gw + tx] += conf * exp(-0.5 * dist_sq / (sigma * sigma))

# ---------------------------------------------------------------------------
# Debug key legend (bottom-right of HUD panel)
# ---------------------------------------------------------------------------
func _draw_debug_legend() -> void:
	var px = Constants.GRID_W * CELL_SIZE + 10
	var py = 460
	_label(px, py, "── Debug keys ──", Color(0.5, 0.5, 0.5, 0.8))
	py += 16
	_label(px, py, "Tab  bird's-eye overlay", Color(0.45, 0.45, 0.45, 0.75))
	py += 14
	var bmap_col = Color(1.0, 0.75, 0.2, 0.9) if belief_map_overlay else Color(0.45, 0.45, 0.45, 0.75)
	_label(px, py, "B    belief heat map  %s" % ("ON" if belief_map_overlay else "off"), bmap_col)
	py += 14
	var cpic_col = Color(0.6, 0.9, 1.0, 0.9) if command_pic_overlay else Color(0.45, 0.45, 0.45, 0.75)
	_label(px, py, "C    command picture  %s" % ("ON" if command_pic_overlay else "off"), cpic_col)

func _label(x: int, y: int, text: String, col: Color) -> void:
	if _font == null:
		_font = ThemeDB.fallback_font
	_draw_node.draw_string(_font, Vector2(x, y + 14), text, HORIZONTAL_ALIGNMENT_LEFT, -1, 14, col)

func _visible_state(tile: Tile, player: PlayerState) -> String:
	if tile.x == player.x and tile.y == player.y:
		return "fresh"
	var rec = player.knowledge.get_record(tile.x, tile.y)
	if rec == null:
		return "unknown"
	if rec.is_fresh():
		return "fresh"
	if rec.is_stale():
		return "stale"
	return "unknown"

func _hp_color(player: PlayerState) -> Color:
	var pct = float(player.hp) / float(player.max_hp)
	if pct > 0.6:
		return Color(0.2, 0.9, 0.2)
	elif pct > 0.3:
		return Color(0.9, 0.7, 0.1)
	return Color(0.9, 0.2, 0.1)

# ---------------------------------------------------------------------------
# Command picture overlay (toggle with C)
#
# Shows:
#   ★  Magenta rings  — commander's BELIEVED operative positions (from picture)
#      Ring radius ∝ uncertainty; brightness ∝ confidence
#   ○  Cyan diamond   — true operative position (ground truth for comparison)
#   □  Colour-coded squares — active objective contracts (type → colour)
#   ●  Dim dots       — area assessments in picture (green=clear, red=unsafe)
#
# The HUD panel (right side) shows per-group channel and picture stats:
#   channel  q:N  sub:N  del:N  lost:N  (X% delivery)
#   contacts:N(active:N)  areas:N  best:(pos  conf  age)
#   report traffic for last tick (delivered reports as a list)
# ---------------------------------------------------------------------------

# Objective contract type → draw colour
const CONTRACT_COLORS: Dictionary = {
	"search_area":      Color(0.9, 0.9, 0.2, 0.85),  # yellow
	"protect_site":     Color(0.2, 0.5, 1.0, 0.85),  # blue
	"pursue_contact":   Color(1.0, 0.2, 0.2, 0.85),  # red
	"block_route":      Color(0.8, 0.4, 0.9, 0.85),  # purple
	"regroup":          Color(0.2, 0.9, 0.5, 0.85),  # green
	"extract":          Color(0.2, 0.9, 0.9, 0.85),  # cyan
	"complete_primary": Color(1.0, 0.6, 0.1, 0.85),  # orange
}

func _draw_command_picture() -> void:
	if GameWorld.enemy_cmd == null:
		return

	var tick: int = GameWorld.sim_tick
	var debug_data: Dictionary = GameWorld.enemy_cmd.get_command_debug_data()

	for grp_data in debug_data.get("groups", []):
		var picture: CommandPicture = grp_data.get("picture", null)
		if picture == null:
			continue

		# ---- Believed contacts (magenta rings) --------------------------------
		for c in picture.believed_contacts:
			var pos: Vector2i   = c["pos"]
			var conf: float     = c["confidence"]
			var unc: float      = c["uncertainty"]
			var age: int        = tick - c.get("tick_updated", tick)

			var cx: float = pos.x * CELL_SIZE + CELL_SIZE * 0.5
			var cy: float = pos.y * CELL_SIZE + CELL_SIZE * 0.5
			var ring_r: float  = maxf(4.0, unc * CELL_SIZE)
			var alpha: float   = clampf(conf * 1.2, 0.15, 0.95)

			# Outer uncertainty ring — fades as confidence drops
			_draw_node.draw_arc(Vector2(cx, cy), ring_r, 0.0, TAU, 20,
				Color(1.0, 0.2, 0.9, alpha * 0.55), 1.5)

			# Inner dot — shows where commander thinks operative IS
			_draw_node.draw_circle(Vector2(cx, cy), 4.0,
				Color(1.0, 0.2, 0.9, alpha))

			# Information age label
			var age_col: Color = Color(1.0, 0.2, 0.9, alpha * 0.85)
			_label(pos.x * CELL_SIZE + CELL_SIZE + 1, pos.y * CELL_SIZE - 10,
				"C%.0f%% A%dt" % [conf * 100.0, age], age_col)

		# ---- Area assessments (small dots) ------------------------------------
		for area_pos in picture.area_assessments.keys():
			var assess: Dictionary = picture.area_assessments[area_pos]
			var aconf: float       = assess.get("confidence", 0.5) as float
			var status: String     = assess.get("status", "") as String
			var ax: float = (area_pos as Vector2i).x * CELL_SIZE + CELL_SIZE * 0.5
			var ay: float = (area_pos as Vector2i).y * CELL_SIZE + CELL_SIZE * 0.5
			var acol: Color
			match status:
				"clear":    acol = Color(0.2, 1.0, 0.3, aconf * 0.45)
				"unsafe":   acol = Color(1.0, 0.2, 0.1, aconf * 0.55)
				_:          acol = Color(0.8, 0.8, 0.8, aconf * 0.35)
			_draw_node.draw_circle(Vector2(ax, ay), 2.5, acol)

		# ---- Active contracts (coloured squares) ------------------------------
		var contracts: Dictionary = grp_data.get("active_contracts", {})
		for cid in contracts.keys():
			var c: ObjectiveContract = contracts[cid]
			if c.target_position == Vector2i(-1, -1):
				continue
			var col: Color = CONTRACT_COLORS.get(c.objective_type, Color(0.8, 0.8, 0.8, 0.7))
			var rx: float = c.target_position.x * CELL_SIZE - c.target_radius * CELL_SIZE * 0.5
			var ry: float = c.target_position.y * CELL_SIZE - c.target_radius * CELL_SIZE * 0.5
			var rw: float = c.target_radius * CELL_SIZE
			_draw_node.draw_rect(Rect2(rx, ry, rw, rw), col, false, 1.5)
			# Contract label: type short + guard ID
			_label(int(rx), int(ry) - 12,
				"%s G%d s:%.0f" % [c.objective_type.left(6), c.assigned_actor, c.score_so_far],
				Color(col.r, col.g, col.b, 0.9))

	# ---- True operative position (cyan diamond — ground truth) ---------------
	var player = GameWorld.player
	if player != null:
		var tx: float = player.x * CELL_SIZE + CELL_SIZE * 0.5
		var ty: float = player.y * CELL_SIZE + CELL_SIZE * 0.5
		var d: float = CELL_SIZE * 0.45
		var pts: PackedVector2Array = PackedVector2Array([
			Vector2(tx,     ty - d),
			Vector2(tx + d, ty),
			Vector2(tx,     ty + d),
			Vector2(tx - d, ty),
		])
		_draw_node.draw_colored_polygon(pts, Color(0.1, 1.0, 1.0, 0.4))
		_draw_node.draw_polyline(PackedVector2Array([pts[0], pts[1], pts[2], pts[3], pts[0]]),
			Color(0.1, 1.0, 1.0, 0.85), 2.0)

	# ---- True guard positions (white outlines) --------------------------------
	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var gx: float = p.x * CELL_SIZE + CELL_SIZE * 0.5
		var gy: float = p.y * CELL_SIZE + CELL_SIZE * 0.5
		_draw_node.draw_arc(Vector2(gx, gy), CELL_SIZE * 0.42, 0.0, TAU, 12,
			Color(0.9, 0.9, 0.9, 0.55), 1.0)

	# ---- Right-panel: channel + picture stats --------------------------------
	var panel_x := Constants.GRID_W * CELL_SIZE + 10
	var py := 10
	var lh := 16
	_label(panel_x, py, "── Command Picture ──", Color(0.6, 0.9, 1.0, 0.9))
	py += lh + 4

	if GameWorld.enemy_cmd == null:
		return

	for grp_data in debug_data.get("groups", []):
		var gid: int              = grp_data.get("group_id", -1)
		var strategy: String      = grp_data.get("strategy", "?")
		var picture: CommandPicture = grp_data.get("picture", null)
		var channel: CommandChannel = grp_data.get("channel", null)
		var contracts: Dictionary = grp_data.get("active_contracts", {})

		_label(panel_x, py, "Grp%d  strat: %s" % [gid, strategy],
			Color(0.9, 0.7, 0.3, 0.9))
		py += lh

		if channel != null:
			_label(panel_x, py, "  " + channel.debug_label(),
				Color(0.7, 0.7, 0.7, 0.85))
			py += lh

			# Recent reports delivered this tick
			if not channel.delivered_this_tick.is_empty():
				_label(panel_x, py, "  delivered this tick:", Color(0.6, 1.0, 0.6, 0.85))
				py += lh
				for r_obj in channel.delivered_this_tick:
					var r := r_obj as CommandReport
					_label(panel_x, py, "    " + r.debug_label(tick),
						Color(0.5, 0.9, 0.5, 0.80))
					py += lh

		if picture != null:
			_label(panel_x, py, "  " + picture.debug_summary(tick),
				Color(0.75, 0.55, 1.0, 0.85))
			py += lh

			# Per-contact age breakdown
			var ac := picture.active_contacts()
			for contact in ac:
				var age: int = tick - contact.get("tick_updated", tick)
				var cconf: float = contact.get("confidence", 0.0)
				_label(panel_x, py,
					"    (%d,%d) conf:%.0f%%  age:%dt  unc:%.1f" % [
					contact["pos"].x, contact["pos"].y,
					cconf * 100.0, age, contact["uncertainty"]],
					Color(1.0, 0.3, 0.95, clampf(cconf * 1.2, 0.3, 0.9)))
				py += lh

		# Contract summary
		if not contracts.is_empty():
			_label(panel_x, py, "  contracts (%d):" % contracts.size(),
				Color(0.9, 0.85, 0.3, 0.85))
			py += lh
			for cid in contracts.keys():
				var c: ObjectiveContract = contracts[cid]
				_label(panel_x, py, "    " + c.debug_label(tick),
					CONTRACT_COLORS.get(c.objective_type, Color(0.7, 0.7, 0.7, 0.75)))
				py += lh

		py += 6  # group spacer

	_label(panel_x, py, "Cyan ◆ = true pos   Magenta ○ = believed",
		Color(0.5, 0.8, 0.8, 0.7))
	py += lh
	_label(panel_x, py, "White ○ = true guard  Squares = contracts",
		Color(0.5, 0.8, 0.8, 0.7))


# --- Command mode overlay ---

const ORDER_LABELS: Array = [
	"1 Attack", "2 Recon", "3 Recruit", "4 Propaganda",
	"5 Sabotage", "6 Guard", "7 Ambush", "8 Move", "9 Extract",
]

func _draw_command_overlay() -> void:
	# Dim the game world
	var gw = Constants.GRID_W * CELL_SIZE
	var gh = Constants.GRID_H * CELL_SIZE
	_draw_node.draw_rect(Rect2(0, 0, gw, gh), Color(0, 0, 0, 0.45))

	var px = 10
	var py = 20
	var lh = 20

	match GameWorld.command_phase:
		"cell":
			_label(px, py, "[ COMMAND — select cell ]", Color(0.9, 0.8, 0.2))
			py += lh + 4
			_label(px, py, "1-9 / LB·RB to cycle  A/Enter to confirm  B/Esc to cancel",
				Color(0.5, 0.5, 0.5))
			py += lh * 2
			var cells = GameWorld.resistance_cells
			var ctrl_idx = GameWorld.command_controller_idx
			for i in range(cells.size()):
				var cell = cells[i] as ResistanceCellAgent
				var cur_ord2 = cell.current_order()
				var ord_str = "idle" if cur_ord2 == null else "%s(%d)" % [cur_ord2.order_type, cur_ord2.ticks_remaining]
				var col = Color(0.4, 0.9, 0.5) if i < 9 else Color(0.4, 0.4, 0.4)
				var prefix = "→ " if i == ctrl_idx else "  "
				_label(px, py, "%s%d  [%s] at (%d,%d)  %s  mor:%.0f%%" % [
					prefix, i + 1, cell.role, cell.x, cell.y, ord_str, cell.morale * 100
				], col)
				# Highlight cell position on map
				var map_col = Color(1.0, 0.9, 0.3, 0.8) if i == ctrl_idx else Color(0.4, 0.9, 0.5, 0.6)
				_draw_node.draw_rect(
					Rect2(cell.x * CELL_SIZE - 2, cell.y * CELL_SIZE - 2, CELL_SIZE + 3, CELL_SIZE + 3),
					map_col, false, 2.0)
				_label(cell.x * CELL_SIZE + 1, cell.y * CELL_SIZE - 2,
					str(i + 1), Color(0.4, 0.9, 0.5))
				py += lh

		"order":
			var cell = GameWorld.command_cell
			_label(px, py, "[ COMMAND — Cell %d [%s] — select order ]" % [
				GameWorld.resistance_cells.find(cell) + 1, cell.role
			], Color(0.9, 0.8, 0.2))
			py += lh + 4
			_label(px, py, "1-9 / LB·RB to cycle  A/Enter to confirm  B/Esc = back",
				Color(0.5, 0.5, 0.5))
			py += lh * 2
			# Highlight selected cell on map
			_draw_node.draw_rect(
				Rect2(cell.x * CELL_SIZE - 3, cell.y * CELL_SIZE - 3, CELL_SIZE + 5, CELL_SIZE + 5),
				Color(1.0, 0.8, 0.2, 0.8), false, 2.5)
			var ord_ctrl_idx = GameWorld.command_controller_idx
			for oi in range(ORDER_LABELS.size()):
				var lbl: String = ORDER_LABELS[oi]
				var prefix2 = "→ " if oi == ord_ctrl_idx else "  "
				_label(px, py, prefix2 + lbl,
					Color(0.9, 0.95, 0.7) if oi == ord_ctrl_idx else Color(0.7, 0.9, 0.7))
				py += lh

		"target":
			var cell = GameWorld.command_cell
			_label(px, py, "[ COMMAND — %s — move cursor, Enter to confirm ]" % GameWorld.command_order.to_upper(),
				Color(0.9, 0.8, 0.2))
			py += lh + 4
			_label(px, py, "WASD / arrows / left-stick / D-pad  |  A/Enter confirm  B/Esc back",
				Color(0.5, 0.5, 0.5))
			# Draw target cursor
			var cur = GameWorld.command_cursor
			_draw_node.draw_rect(
				Rect2(cur.x * CELL_SIZE - 2, cur.y * CELL_SIZE - 2, CELL_SIZE + 3, CELL_SIZE + 3),
				Color(1.0, 0.4, 0.1, 0.9), false, 2.5)
			_label(cur.x * CELL_SIZE, cur.y * CELL_SIZE - 16,
				"(%d,%d)" % [cur.x, cur.y], Color(1.0, 0.6, 0.2))
			# Keep cell highlight
			_draw_node.draw_rect(
				Rect2(cell.x * CELL_SIZE - 3, cell.y * CELL_SIZE - 3, CELL_SIZE + 5, CELL_SIZE + 5),
				Color(0.4, 0.9, 0.5, 0.6), false, 2.0)


# --- Squad command mode overlay ---

const SQUAD_ORDER_LABELS: Array = [
	"1  Move To",
	"2  Hold",
	"3  Go Objective",
	"4  Evade",
]

func _draw_squad_cmd_overlay() -> void:
	var gw := Constants.GRID_W * CELL_SIZE
	var gh := Constants.GRID_H * CELL_SIZE
	# Dim overlay
	_draw_node.draw_rect(Rect2(0, 0, gw, gh), Color(0, 0, 0, 0.50))

	var px := 10
	var py := 20
	var lh := 20

	var ops: Array = GameWorld.operatives

	match GameWorld.squad_cmd_phase:
		"select_op":
			_label(px, py, "[ SQUAD — select operative ]", Color(0.3, 0.85, 1.0))
			py += lh + 4
			_label(px, py, "1-9 to select  X/Esc to cancel", Color(0.5, 0.5, 0.5))
			py += lh * 2
			if ops.is_empty():
				_label(px, py, "  (no operatives in field)", Color(0.6, 0.4, 0.4))
				return
			for i in range(mini(ops.size(), 9)):
				var op = ops[i] as ResistanceOperativeAgent
				var cur_idx: int = GameWorld.squad_cmd_op_idx
				var prefix := "→ " if i == cur_idx else "  "
				var col := Color(0.4, 0.95, 0.5) if i < 9 else Color(0.4, 0.4, 0.4)
				var hp_str := "%d hp" % op.agent_state.hp if op.agent_state != null else "proxy"
				_label(px, py, "%s%d  Op#%d  pos:(%d,%d)  %s" % [
					prefix, i + 1, op.operative_id, op.pos.x, op.pos.y, hp_str
				], col)
				# Highlight on minimap
				var map_col := Color(0.3, 0.9, 1.0, 0.9) if i == cur_idx else Color(0.3, 0.7, 0.9, 0.55)
				_draw_node.draw_rect(
					Rect2(op.pos.x * CELL_SIZE - 2, op.pos.y * CELL_SIZE - 2,
						CELL_SIZE + 3, CELL_SIZE + 3),
					map_col, false, 2.0)
				_label(op.pos.x * CELL_SIZE + 1, op.pos.y * CELL_SIZE - 2,
					str(i + 1), Color(0.3, 0.9, 1.0))
				py += lh

		"select_order":
			var op := GameWorld.squad_cmd_op as ResistanceOperativeAgent
			var op_idx: int = ops.find(op) if op != null else -1
			_label(px, py, "[ SQUAD — Op#%d (%s) — select order ]" % [
				op_idx + 1 if op_idx >= 0 else 0,
				op.res_role if op != null else "?"],
				Color(0.3, 0.85, 1.0))
			py += lh + 4
			_label(px, py, "1-4 to select  Esc = back", Color(0.5, 0.5, 0.5))
			py += lh * 2
			if op != null:
				# Highlight operative on map
				_draw_node.draw_rect(
					Rect2(op.pos.x * CELL_SIZE - 3, op.pos.y * CELL_SIZE - 3,
						CELL_SIZE + 5, CELL_SIZE + 5),
					Color(0.3, 0.9, 1.0, 0.85), false, 2.5)
			for oi in range(SQUAD_ORDER_LABELS.size()):
				_label(px, py, SQUAD_ORDER_LABELS[oi],
					Color(0.9, 0.95, 0.7))
				py += lh

		"select_target":
			var op := GameWorld.squad_cmd_op as ResistanceOperativeAgent
			_label(px, py, "[ SQUAD — %s — pick target tile ]" % GameWorld.squad_cmd_order.to_upper(),
				Color(0.3, 0.85, 1.0))
			py += lh + 4
			_label(px, py, "WASD / arrows to move cursor  Enter=confirm  Esc=back",
				Color(0.5, 0.5, 0.5))
			# Target cursor
			var cur := GameWorld.squad_cmd_cursor
			_draw_node.draw_rect(
				Rect2(cur.x * CELL_SIZE - 2, cur.y * CELL_SIZE - 2,
					CELL_SIZE + 3, CELL_SIZE + 3),
				Color(1.0, 0.55, 0.1, 0.9), false, 2.5)
			_label(cur.x * CELL_SIZE, cur.y * CELL_SIZE - 16,
				"(%d,%d)" % [cur.x, cur.y], Color(1.0, 0.65, 0.2))
			# Keep operative highlight
			if op != null:
				_draw_node.draw_rect(
					Rect2(op.pos.x * CELL_SIZE - 3, op.pos.y * CELL_SIZE - 3,
						CELL_SIZE + 5, CELL_SIZE + 5),
					Color(0.3, 0.9, 1.0, 0.55), false, 2.0)
