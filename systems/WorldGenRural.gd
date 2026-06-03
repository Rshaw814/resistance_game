extends "res://systems/WorldGenBase.gd"

# Rural farmland world generator.
#
# Long sightlines across open fields create a fundamentally different training
# challenge from the urban archetypes. Sparse guard coverage (6 guards max) on
# long dirt-track beats forces the AI to work with far fewer and more isolated
# threats. Crop fields ("field" terrain) provide partial concealment without
# the hard LOS blocks of forest or buildings.
#
# Layout passes (order matters):
#   1. Blank world (all "open" — farmland ground)
#   2. Irregular dirt track network
#   3. Crop field zones ("field" terrain)
#   4. Scattered farmhouse clusters
#   5. Tree copses at field edges
#   6. Command building (WorldGenSystem shared — 5×5 at centre)
#   7. Secondary mission buildings (WorldGenSystem shared)
#   8. Track patrols (sparse — rural = light occupation)
#   9. Resistance cells (WorldGenSystem shared)


func generate(width: int, height: int,
		out_patrols: Array, out_cells: Array,
		out_buildings: Array = []) -> Array:
	var world := _blank_world(width, height)

	_lay_dirt_tracks(world, width, height)
	_place_crop_fields(world, width, height)
	_place_farmhouse_clusters(world, width, height)
	_place_tree_copses(world, width, height)
	_place_track_patrols(world, out_patrols, width, height)
	WorldGenSystem._place_resistance(world, out_cells, width, height)
	return world


# =============================================================================
# Phase 1 — Dirt track network
# =============================================================================

# Two main through-routes (roughly E-W and N-S) plus one connecting spur.
# Each route is drawn with a biased drunk-walk so tracks meander naturally
# rather than following a grid.
func _lay_dirt_tracks(world: Array, w: int, h: int) -> void:
	var ey: int = randi_range(h / 4, h * 3 / 4)          # E-W track y anchor
	var nx: int = randi_range(w / 4, w * 3 / 4)          # N-S track x anchor

	# Main E-W track: left edge → right edge
	_walk_track(world, 0, ey, w - 1, ey + randi_range(-4, 4))
	# Main N-S track: top edge → bottom edge
	_walk_track(world, nx + randi_range(-3, 3), 0, nx, h - 1)
	# Short connector spur between them near the centre region
	var jx: int = randi_range(w / 3, w * 2 / 3)
	var jy: int = randi_range(h / 3, h * 2 / 3)
	_walk_track(world, nx + randi_range(-6, 6), ey + randi_range(-6, 6), jx, jy)


# Biased random walk from (x0,y0) to (x1,y1), stamping "dirt" on open tiles.
# The walk is 80 % directional, 20 % perpendicular jog — creates organic bends.
func _walk_track(world: Array, x0: int, y0: int, x1: int, y1: int) -> void:
	var h: int = world.size()
	var row_w: int = (world[0] as Array).size()
	var cx: int = clamp(x0, 0, row_w - 1)
	var cy: int = clamp(y0, 0, h - 1)
	var ex: int = clamp(x1, 0, row_w - 1)
	var ey: int = clamp(y1, 0, h - 1)
	var jog_cd: int = 0   # ticks until the next allowed jog

	while cx != ex or cy != ey:
		_stamp_dirt(world, cx, cy)

		var dx: int = signi(ex - cx)
		var dy: int = signi(ey - cy)
		jog_cd -= 1

		if jog_cd <= 0 and randf() < 0.22:
			# Perpendicular jog
			if dx != 0 and dy == 0:
				cy = clamp(cy + (1 if randf() < 0.5 else -1), 0, h - 1)
			elif dy != 0 and dx == 0:
				cx = clamp(cx + (1 if randf() < 0.5 else -1), 0, row_w - 1)
			elif randf() < 0.5:
				cy = clamp(cy + (1 if randf() < 0.5 else -1), 0, h - 1)
			else:
				cx = clamp(cx + (1 if randf() < 0.5 else -1), 0, row_w - 1)
			jog_cd = randi_range(3, 7)
		else:
			# Directional step: prefer the longer remaining axis
			if abs(ex - cx) >= abs(ey - cy):
				cx = clamp(cx + dx, 0, row_w - 1)
			else:
				cy = clamp(cy + dy, 0, h - 1)


func _stamp_dirt(world: Array, x: int, y: int) -> void:
	if _in_bounds(x, y, world):
		var t := world[y][x] as Tile
		if t.terrain == "open":
			t.terrain = "dirt"


# =============================================================================
# Phase 2 — Crop fields
# =============================================================================

# Scatter 5-8 rectangular crop field zones across non-road open ground.
# Each tile within a zone has an 80 % chance of becoming "field" so edges
# are slightly ragged (more natural than a perfect rectangle).
func _place_crop_fields(world: Array, w: int, h: int) -> void:
	var cx: int = w >> 1
	var cy: int = h >> 1

	for _i in range(randi_range(5, 8)):
		var fw: int = randi_range(4, 9)
		var fh: int = randi_range(3, 7)
		var fx: int = randi_range(3, w - fw - 3)
		var fy: int = randi_range(3, h - fh - 3)

		# Skip fields that would sit on top of the centre command-building reserve
		if abs(fx + fw / 2 - cx) < 9 and abs(fy + fh / 2 - cy) < 9:
			continue

		for dy in range(fh):
			for dx in range(fw):
				var tx: int = fx + dx
				var ty: int = fy + dy
				if _in_bounds(tx, ty, world) \
						and (world[ty][tx] as Tile).terrain == "open" \
						and randf() < 0.80:
					(world[ty][tx] as Tile).terrain = "field"


# =============================================================================
# Phase 3 — Farmhouse clusters
# =============================================================================

# Place 3-4 small farmhouses (1-3 "building" tiles each) in open ground, well
# clear of the map centre and roads.  A bare-earth yard is cleared around each
# one to give guards and AI clear movement near the building.
func _place_farmhouse_clusters(world: Array, w: int, h: int) -> void:
	var cx: int = w >> 1
	var cy: int = h >> 1
	var placed: int = 0

	for _attempt in range(250):
		if placed >= 4:
			break

		var fw: int = randi_range(1, 3)   # footprint width (1-3 tiles)
		var fh: int = 1                   # always 1 tile deep (row of buildings)
		var fx: int = randi_range(4, w - fw - 4)
		var fy: int = randi_range(4, h - fh - 4)

		# Stay away from map centre (command building zone) and player start
		if abs(fx - cx) < 11 and abs(fy - cy) < 11:
			continue
		if fx <= 5 and fy <= 5:
			continue

		# Need clear open/field ground for the footprint + 2-tile buffer
		var ok := true
		for dy in range(-1, fh + 2):
			for dx in range(-1, fw + 2):
				if not _in_bounds(fx + dx, fy + dy, world):
					ok = false; break
				var terrain: String = (world[fy + dy][fx + dx] as Tile).terrain
				if terrain == "dirt":
					ok = false; break   # don't plant houses on roads
			if not ok:
				break
		if not ok:
			continue

		# Stamp building tiles
		for dx in range(fw):
			(world[fy][fx + dx] as Tile).terrain = "building"

		# Clear a small yard to the south (convert field → open)
		for dy in range(1, 3):
			for dx in range(-1, fw + 1):
				var tx: int = fx + dx
				var ty: int = fy + dy
				if _in_bounds(tx, ty, world):
					var t := world[ty][tx] as Tile
					if t.terrain == "field":
						t.terrain = "open"

		placed += 1


# =============================================================================
# Phase 4 — Tree copses
# =============================================================================

# 2-4 small forest blobs, typically at field edges or map corners.
func _place_tree_copses(world: Array, w: int, h: int) -> void:
	var cx: int = w >> 1
	var cy: int = h >> 1

	for _i in range(randi_range(2, 4)):
		for _attempt in range(30):
			var tx: int = randi_range(4, w - 5)
			var ty: int = randi_range(4, h - 5)
			if abs(tx - cx) < 9 and abs(ty - cy) < 9:
				continue
			if (world[ty][tx] as Tile).terrain == "dirt":
				continue
			_grow_copse(world, tx, ty, randi_range(2, 4))
			break


func _grow_copse(world: Array, cx: int, cy: int, radius: int) -> void:
	var r_sq: int = radius * radius
	for dy in range(-radius, radius + 1):
		for dx in range(-radius, radius + 1):
			if dx * dx + dy * dy > r_sq:
				continue
			var tx: int = cx + dx
			var ty: int = cy + dy
			if not _in_bounds(tx, ty, world):
				continue
			var t := world[ty][tx] as Tile
			if t.terrain in ["dirt", "building", "armory", "barracks",
					"prison", "warehouse"]:
				continue
			var dist_frac: float = sqrt(float(dx * dx + dy * dy)) / float(radius)
			if randf() < lerp(0.88, 0.28, dist_frac):
				t.terrain = "forest"


# =============================================================================
# Phase 5 — Track patrols
# =============================================================================

# Find connected dirt segments and assign one guard per segment of ≥4 tiles.
# Rural occupation is light: capped at 6 guards total.
func _place_track_patrols(world: Array, out_patrols: Array, w: int, h: int) -> void:
	var cx: int = w >> 1
	var cy: int = h >> 1
	var used: Dictionary = {}
	var max_guards: int = 6

	for y in range(h):
		for x in range(w):
			if out_patrols.size() >= max_guards:
				return
			# Skip HQ zone
			if abs(x - cx) < 7 and abs(y - cy) < 7:
				continue
			var t := world[y][x] as Tile
			if t.terrain != "dirt":
				continue
			var key := Vector2i(x, y)
			if used.has(key):
				continue

			var route := _trace_dirt_route(world, x, y, used, 18)
			if route.size() < 4:
				continue

			var start := route[0] as Vector2i
			var g := PatrolAgent.new(out_patrols.size(), start.x, start.y)
			g.patrol_route = route
			g.randomize_action_params_for_exploration()
			out_patrols.append(g)


# Walk along connected dirt tiles from (sx, sy), preferring to continue in the
# same direction.  Returns the route and marks all visited tiles in `used`.
func _trace_dirt_route(world: Array, sx: int, sy: int,
		used: Dictionary, max_len: int) -> Array:
	var route: Array = []
	var cx: int = sx
	var cy: int = sy
	var ldx: int = 1   # last direction x
	var ldy: int = 0   # last direction y

	for _step in range(max_len):
		var key := Vector2i(cx, cy)
		if used.has(key):
			break
		used[key] = true
		route.append(key)

		# Try: same direction, then right-turn, left-turn, reverse
		var dirs: Array = [
			Vector2i(ldx,  ldy),
			Vector2i(ldy,  ldx),
			Vector2i(-ldy, -ldx),
			Vector2i(-ldx, -ldy),
		]
		var moved := false
		for d_obj in dirs:
			var d := d_obj as Vector2i
			var nx: int = cx + d.x
			var ny: int = cy + d.y
			if _in_bounds(nx, ny, world) \
					and (world[ny][nx] as Tile).terrain == "dirt" \
					and not used.has(Vector2i(nx, ny)):
				ldx = d.x
				ldy = d.y
				cx  = nx
				cy  = ny
				moved = true
				break
		if not moved:
			break

	return route
