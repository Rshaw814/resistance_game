extends "res://systems/WorldGenBase.gd"

# Suburban procedural world generator.
#
# Phase 1 — Road grid: N-S and E-W lines at irregular intervals form a
#           fully-connected street network (borders are always roads).
# Phase 2 — House placement: walk each edge of every block and scatter
#           house segments facing outward. World3D._pick_door_dir() then
#           detects the adjacent road tile and orients the door correctly.
# Phase 3 — Patrol beats: guards walk segments of the road network.
# Phase 4 — Resistance hideout + contacts.

func generate(width: int, height: int,
		out_patrols: Array, out_cells: Array,
		out_buildings: Array = []) -> Array:
	var world = _blank_world(width, height)

	var road_xs = _road_lines(0, width  - 1)
	var road_ys = _road_lines(0, height - 1)

	_mark_roads(world, road_xs, road_ys, width, height)
	_place_forest_zones(world, width, height)
	_place_houses(world, road_xs, road_ys)
	_place_street_trees(world, width, height)
	_place_patrols(world, out_patrols, road_xs, road_ys, width, height)
	_place_resistance(world, out_cells, width, height)
	return world

# ---- Phase 1: Road lines ------------------------------------------------

func _road_lines(start: int, end: int) -> Array:
	var lines = [start]
	var pos   = start + randi_range(5, 9)
	while pos < end - 4:
		lines.append(pos)
		pos += randi_range(5, 9)
	lines.append(end)
	return lines

func _mark_roads(world: Array, road_xs: Array, road_ys: Array,
		w: int, h: int) -> void:
	for rx in road_xs:
		for y in range(h):
			(world[y][rx] as Tile).terrain = "road"
	for ry in road_ys:
		for x in range(w):
			(world[ry][x] as Tile).terrain = "road"

# ---- Phase 2: Houses along block edges ----------------------------------

func _place_houses(world: Array, road_xs: Array, road_ys: Array) -> void:
	for i in range(road_xs.size() - 1):
		for j in range(road_ys.size() - 1):
			var left  = road_xs[i]     + 1
			var right = road_xs[i + 1] - 1
			var top   = road_ys[j]     + 1
			var bot   = road_ys[j + 1] - 1
			var bw = right - left + 1
			var bh = bot   - top  + 1
			if bw < 2 or bh < 2:
				continue

			# North row: walk east, depth goes south
			_edge_houses(world, left, top, 1, 0,  0,  1, bw)
			# South row: walk east, depth goes north
			_edge_houses(world, left, bot, 1, 0,  0, -1, bw)
			# East/west columns only when block is tall enough
			if bh >= 6:
				var ew_top = top + 2
				var ew_bot = bot - 2
				if ew_bot >= ew_top:
					var ew_len = ew_bot - ew_top + 1
					# West column: walk south, depth goes east
					_edge_houses(world, left,  ew_top, 0, 1,  1, 0, ew_len)
					# East column: walk south, depth goes west
					_edge_houses(world, right, ew_top, 0, 1, -1, 0, ew_len)

# Place a run of house segments along one edge.
# ax/ay: unit vector walking along the edge.
# ix/iy: unit vector stepping inward (for house depth).
func _edge_houses(world: Array, sx: int, sy: int,
		ax: int, ay: int, ix: int, iy: int, length: int) -> void:
	var pos = 0
	while pos < length:
		if randf() < 0.22:   # yard gap — skip one tile
			pos += 1
			continue
		var hw    = randi_range(1, mini(3, length - pos))
		var depth = 2 if randf() < 0.38 else 1
		# 20% chance this house segment gets a second story (only on larger segments)
		var two_story := (hw >= 2 and depth >= 2 and randf() < 0.20)
		for wi in range(hw):
			for di in range(depth):
				var tx = sx + (pos + wi) * ax + di * ix
				var ty = sy + (pos + wi) * ay + di * iy
				if _in_bounds(tx, ty, world) \
						and (world[ty][tx] as Tile).terrain == "open":
					var t := world[ty][tx] as Tile
					t.terrain = "building"
					if two_story:
						t.stories = 2
		pos += hw + 1   # advance past this segment plus a one-tile gap

# ---- Phase 2b: Forest zones and street trees ----------------------------

func _place_forest_zones(world: Array, w: int, h: int) -> void:
	var zone_count = randi_range(2, 4)
	for _i in range(zone_count):
		for _attempt in range(30):
			var fx = randi_range(4, w - 5)
			var fy = randi_range(4, h - 5)
			# Stay away from player start
			if fx < 6 and fy < 6:
				continue
			if (world[fy][fx] as Tile).terrain == "road":
				continue
			_grow_blob(world, fx, fy, randi_range(3, 6))
			break

func _grow_blob(world: Array, cx: int, cy: int, radius: int) -> void:
	var r2 = radius * radius
	for dy in range(-radius, radius + 1):
		for dx in range(-radius, radius + 1):
			if dx * dx + dy * dy > r2:
				continue
			var tx = cx + dx
			var ty = cy + dy
			if not _in_bounds(tx, ty, world):
				continue
			var t = world[ty][tx] as Tile
			if t.terrain == "road":
				continue
			# Denser toward centre, sparse at edge
			var dist_frac = sqrt(float(dx * dx + dy * dy)) / radius
			if randf() < lerp(0.92, 0.35, dist_frac):
				t.terrain = "forest"

# Street trees: ~18% of open tiles that directly border a road
func _place_street_trees(world: Array, w: int, h: int) -> void:
	for y in range(1, h - 1):
		for x in range(1, w - 1):
			if x <= 4 and y <= 4:
				continue   # protect player start zone
			var t = world[y][x] as Tile
			if t.terrain != "open":
				continue
			if randf() > 0.18:
				continue
			# Only cardinal neighbours count (no diagonal road check)
			for delta in [[1, 0], [-1, 0], [0, 1], [0, -1]]:
				var tx = x + delta[0]
				var ty = y + delta[1]
				if _in_bounds(tx, ty, world) \
						and (world[ty][tx] as Tile).terrain == "road":
					t.terrain = "forest"
					break

# ---- Phase 3: Patrol road beats -----------------------------------------

func _place_patrols(_world: Array, out_patrols: Array,
		road_xs: Array, road_ys: Array, w: int, h: int) -> void:
	var pid = 0
	var cap = 10

	# Horizontal beats — one patrol per road segment between intersections
	for ry in road_ys:
		if ry == 0 or ry == h - 1:
			continue
		for i in range(road_xs.size() - 1):
			if out_patrols.size() >= cap:
				return
			if randf() < 0.55:
				continue
			var route: Array = []
			for x in range(road_xs[i], road_xs[i + 1] + 1):
				route.append(Vector2i(x, ry))
			if route.size() < 3:
				continue
			var p = PatrolAgent.new(pid, route[0].x, route[0].y)
			p.patrol_route = route
			p.randomize_action_params_for_exploration()
			out_patrols.append(p)
			pid += 1

	# Vertical beats
	for rx in road_xs:
		if rx == 0 or rx == w - 1:
			continue
		for j in range(road_ys.size() - 1):
			if out_patrols.size() >= cap:
				return
			if randf() < 0.55:
				continue
			var route: Array = []
			for y in range(road_ys[j], road_ys[j + 1] + 1):
				route.append(Vector2i(rx, y))
			if route.size() < 3:
				continue
			var p = PatrolAgent.new(pid, route[0].x, route[0].y)
			p.patrol_route = route
			p.randomize_action_params_for_exploration()
			out_patrols.append(p)
			pid += 1

# ---- Phase 4: Resistance hideout + contacts -----------------------------

func _place_resistance(world: Array, out_cells: Array, w: int, h: int) -> void:
	# Clear a safe zone around the player start tile.
	var sx := Constants.PLAYER_START.x
	var sy := Constants.PLAYER_START.y
	for dy in range(-2, 3):
		for dx in range(-2, 3):
			var tx = sx + dx
			var ty = sy + dy
			if _in_bounds(tx, ty, world):
				var t = world[ty][tx] as Tile
				if t.terrain == "building":
					t.terrain = "open"
	(world[sy][sx] as Tile).base_level = 1   # player heal zone

	# Scatter resistance contacts in open yards (not roads, not buildings)
	var placed = 0
	for _attempt in range(300):
		if placed >= 5:
			break
		var rx = randi_range(5, w - 3)
		var ry = randi_range(5, h - 3)
		var t  = world[ry][rx] as Tile
		if t.terrain == "open" and not t.resistance_contact:
			t.resistance_contact = true
			placed += 1

	# Two resistance cells seeded in the player-side half of the map
	var roles = ["scout", "organizer"]
	for i in range(2):
		out_cells.append(ResistanceCellAgent.new(
			i, randi_range(3, w >> 1), randi_range(3, h >> 1), roles[i]))

# ---- Phase 5: Command building + heavy guards ---------------------------------

func _place_command_building(world: Array, out_patrols: Array,
		width: int, height: int, out_buildings: Array = []) -> void:
	# Pick a mission type for this run (unless overridden externally).
	if GameWorld.mission_type_override != "":
		GameWorld.mission_type = GameWorld.mission_type_override
	else:
		var types = ["intel", "assassination", "sabotage", "rescue"]
		GameWorld.mission_type = types[randi() % types.size()]

	var bsize = 5
	var bx = (width  >> 1) - (bsize >> 1)
	var by = (height >> 1) - (bsize >> 1)

	# Stamp 5×5 building tiles at map centre — always 2 stories
	for dy in range(bsize):
		for dx in range(bsize):
			if _in_bounds(bx + dx, by + dy, world):
				var t := world[by + dy][bx + dx] as Tile
				t.terrain = "building"
				t.stories = 2
	GameWorld.command_building_stories = 2

	# Clear a 2-tile buffer (remove forest/stray buildings, keep existing roads)
	for dy in range(-2, bsize + 2):
		for dx in range(-2, bsize + 2):
			if dy >= 0 and dy < bsize and dx >= 0 and dx < bsize:
				continue
			var tx = bx + dx; var ty = by + dy
			if not _in_bounds(tx, ty, world): continue
			var t = world[ty][tx] as Tile
			if t.terrain == "forest" or t.terrain == "building":
				t.terrain = "open"

	# Store tile anchors in GameWorld.
	# command_building_tile: legacy top-left corner used by World3D and enemy command.
	# objective_world_tile:  grid-center of the building — interaction anchor (may be a wall).
	# objective_access_tile: first passable tile just outside the south wall — safe A* target.
	# objective_interaction_radius: how close the operative must be to interact.
	GameWorld.command_building_tile        = Vector2i(bx, by)
	var _obj_cx: int = bx + (bsize >> 1)
	GameWorld.objective_world_tile         = Vector2i(_obj_cx, by + (bsize >> 1))
	GameWorld.objective_access_tile        = Vector2i(_obj_cx, by + bsize)
	GameWorld.objective_interaction_radius = 4

	# Export building data for mission framework.
	out_buildings.append({
		"id":          0,
		"type":        "command_center",
		"center":      Vector2i(_obj_cx, by + (bsize >> 1)),
		"access_tile": Vector2i(_obj_cx, by + bsize),
		"bw":          bsize,
		"bh":          bsize,
	})

	# Perimeter patrol route — loop 1 tile outside the building footprint
	var py_top = by - 1; var py_bot = by + bsize
	var px_lft = bx - 1; var px_rgt = bx + bsize
	var route: Array = []
	for x in range(px_lft, px_rgt + 1):
		if _in_bounds(x, py_top, world): route.append(Vector2i(x, py_top))
	for y in range(py_top + 1, py_bot + 1):
		if _in_bounds(px_rgt, y, world): route.append(Vector2i(px_rgt, y))
	for x in range(px_rgt - 1, px_lft - 1, -1):
		if _in_bounds(x, py_bot, world): route.append(Vector2i(x, py_bot))
	for y in range(py_bot - 1, py_top, -1):
		if _in_bounds(px_lft, y, world): route.append(Vector2i(px_lft, y))

	if route.size() >= 3:
		var pid = out_patrols.size()
		var sz  = route.size()
		# Four guards evenly spaced around the perimeter loop
		for qi in range(4):
			var ri = (sz * qi) >> 2
			var g = PatrolAgent.new(pid + qi,
					route[ri].x, route[ri].y)
			g.patrol_route = route
			g.route_idx    = ri
			g.guard_group  = "building"
			g.guard_type   = "perimeter"
			g.randomize_action_params_for_exploration()
			out_patrols.append(g)

	# Entrance guards — short back-and-forth routes at N and S doors
	var cx_b = bx + (bsize >> 1)
	var pid2 = out_patrols.size()

	# North entrance: patrol the open strip just outside the north wall
	var ng_route: Array = []
	for step in range(3):
		var ty = by - 1 - step
		if _in_bounds(cx_b, ty, world) \
				and (world[ty][cx_b] as Tile).terrain != "building":
			ng_route.append(Vector2i(cx_b, ty))
	if ng_route.size() >= 2:
		var ng = PatrolAgent.new(pid2, ng_route[0].x, ng_route[0].y)
		ng.patrol_route = ng_route
		ng.guard_group  = "building"
		ng.guard_type   = "interior"
		ng.randomize_action_params_for_exploration()
		out_patrols.append(ng)
		pid2 += 1

	# South entrance guard
	var sg_route: Array = []
	for step in range(3):
		var ty = by + bsize + step
		if _in_bounds(cx_b, ty, world) \
				and (world[ty][cx_b] as Tile).terrain != "building":
			sg_route.append(Vector2i(cx_b, ty))
	if sg_route.size() >= 2:
		var sg = PatrolAgent.new(pid2, sg_route[0].x, sg_route[0].y)
		sg.patrol_route = sg_route
		sg.guard_group  = "building"
		sg.guard_type   = "interior"
		sg.randomize_action_params_for_exploration()
		out_patrols.append(sg)

	# Assassination: pick one perimeter guard as commander (double HP)
	if GameWorld.mission_type == "assassination":
		var building_guards: Array = []
		for p_obj in out_patrols:
			var p = p_obj as PatrolAgent
			if p.guard_group == "building":
				building_guards.append(p)
		if not building_guards.is_empty():
			building_guards.shuffle()
			var commander = building_guards[0] as PatrolAgent
			commander.guard_type = "commander"
			commander.max_hp = Constants.PATROL_BASE_HP * 2
			commander.hp     = commander.max_hp
			GameWorld.commander_id = commander.id

# ---- Secondary buildings (armory, barracks, prison) + sandbags ---------------

func _place_secondary_buildings(world: Array, out_patrols: Array,
		width: int, height: int, out_buildings: Array = []) -> void:
	var cx = width  >> 1
	var cy = height >> 1

	# Command building footprint (for sandbag placement).
	# Mirrors _place_command_building: bsize=5, top-left = (cx-2, cy-2).
	var cmd_bx = cx - 2
	var cmd_by = cy - 2

	# Each entry: terrain type, footprint size, quadrant offset from centre.
	# Offsets scaled for a 48×48 map (centre ≈ 24,24).
	# Three different quadrants — all well clear of the command building and
	# the player start zone (top-left corner).
	# building_id matches the IDs expected by OvertakeCommandCenter (0=cmd,1=armory,2=prison,3=barracks).
	var specs = [
		{"terrain": "armory",   "bw": 3, "bh": 3, "qx": +14, "qy": -13, "bid": 1},
		{"terrain": "prison",   "bw": 4, "bh": 3, "qx": -15, "qy": +13, "bid": 2},
		{"terrain": "barracks", "bw": 3, "bh": 5, "qx": +14, "qy": +12, "bid": 3},
	]

	var placed: Array = []   # [{bx, by, bw, bh}]

	for spec in specs:
		# Desired top-left corner — centred on the quadrant target
		var tx = clamp(cx + spec["qx"] - spec["bw"] / 2, 2, width  - spec["bw"] - 2)
		var ty = clamp(cy + spec["qy"] - spec["bh"] / 2, 2, height - spec["bh"] - 2)
		var bw: int = spec["bw"]
		var bh: int = spec["bh"]
		var pos = _stamp_building(world, tx, ty, bw, bh, spec["terrain"])
		placed.append({"bx": pos.x, "by": pos.y, "bw": bw, "bh": bh})
		_add_building_guards(world, out_patrols, pos.x, pos.y, bw, bh)

		# Export building data for mission framework.
		var b_center := Vector2i(pos.x + bw / 2, pos.y + bh / 2)
		var b_access := Vector2i(pos.x + bw / 2, pos.y + bh)  # south wall exterior
		out_buildings.append({
			"id":          int(spec["bid"]),
			"type":        String(spec["terrain"]),
			"center":      b_center,
			"access_tile": b_access,
			"bw":          bw,
			"bh":          bh,
		})

	# Sandbags around every priority building including command HQ.
	placed.append({"bx": cmd_bx, "by": cmd_by, "bw": 5, "bh": 5})
	for b in placed:
		_place_sandbags(world, b["bx"], b["by"], b["bw"], b["bh"])


func _stamp_building(world: Array, tx: int, ty: int,
		bw: int, bh: int, terrain: String) -> Vector2i:
	# Stamp terrain tiles, clear a 1-tile open buffer around the footprint.
	for dy in range(-1, bh + 1):
		for dx in range(-1, bw + 1):
			var gx = tx + dx
			var gy = ty + dy
			if not _in_bounds(gx, gy, world):
				continue
			var t = world[gy][gx] as Tile
			if dy >= 0 and dy < bh and dx >= 0 and dx < bw:
				t.terrain = terrain
			elif t.terrain in ["forest", "building"]:
				t.terrain = "open"   # clear buffer, preserve roads
	return Vector2i(tx, ty)


func _place_sandbags(world: Array, bx: int, by: int, bw: int, bh: int) -> void:
	# Strategic placement only — not a full ring.
	# 1. Four diagonal corner positions (natural guard cover at building corners).
	# 2. Two flanking tiles either side of the south door (guarded entrance look).
	# Roads are never converted; only open tiles are used.

	# Diagonal corners
	var corners = [
		Vector2i(bx - 1, by - 1), Vector2i(bx + bw, by - 1),
		Vector2i(bx - 1, by + bh), Vector2i(bx + bw, by + bh),
	]
	for c in corners:
		if _in_bounds(c.x, c.y, world):
			var t = world[c.y][c.x] as Tile
			if t.terrain == "open":
				t.terrain = "sandbag"

	# South-face door flanks — either side of the centre on the south exterior row
	var mid_x = bx + bw / 2
	for fx in [mid_x - 1, mid_x + 1]:
		var fy = by + bh   # one tile south of the building
		if _in_bounds(fx, fy, world):
			var t = world[fy][fx] as Tile
			if t.terrain == "open":
				t.terrain = "sandbag"


func _add_building_guards(world: Array, out_patrols: Array,
		bx: int, by: int, bw: int, bh: int) -> void:
	# Perimeter patrol route 2 tiles outside the building
	# (outside the sandbag ring, so guards aren't blocked by sandbags).
	var py_top = by - 2;  var py_bot = by + bh + 1
	var px_lft = bx - 2;  var px_rgt = bx + bw + 1
	var route: Array = []

	for x in range(px_lft, px_rgt + 1):
		if _in_bounds(x, py_top, world): route.append(Vector2i(x, py_top))
	for y in range(py_top + 1, py_bot + 1):
		if _in_bounds(px_rgt, y, world): route.append(Vector2i(px_rgt, y))
	for x in range(px_rgt - 1, px_lft - 1, -1):
		if _in_bounds(x, py_bot, world): route.append(Vector2i(x, py_bot))
	for y in range(py_bot - 1, py_top, -1):
		if _in_bounds(px_lft, y, world): route.append(Vector2i(px_lft, y))

	if route.size() < 3:
		return

	var pid = out_patrols.size()
	var sz  = route.size()
	# Two guards, evenly spaced around the loop
	for qi in range(2):
		var ri = (sz * qi) / 2
		var g  = PatrolAgent.new(pid + qi, route[ri].x, route[ri].y)
		g.patrol_route = route
		g.route_idx    = ri
		g.guard_group  = "building"
		g.guard_type   = "perimeter"
		g.randomize_action_params_for_exploration()
		out_patrols.append(g)


# ---- Helpers ----------------------------------------------------------------
# _blank_world() and _in_bounds() are inherited from WorldGenBase.gd.
