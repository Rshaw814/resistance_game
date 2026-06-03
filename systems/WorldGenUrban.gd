extends "res://systems/WorldGenBase.gd"

# Urban world generator.
#
# Dense city grid with tight blocks, alley cuts, district zoning, and
# street-level detail props. Shorter sightlines and more vertical structure
# than suburban — very different tactical pressure for AI training.
#
# Layout passes (order matters):
#   1. Tight road grid  — block width 4–7 tiles, border always road
#   2. District zoning  — four quadrants assigned a district type
#   3. Block fill       — each block built edge-to-edge per its district
#   4. Alley cuts       — narrow passages punched through large blocks
#   5. Plaza            — one civic open square in the civic quadrant
#   6. Street detail    — parked containers, market stalls, street trees
#   7. Resistance       — hideout + contacts
#
# Occupation is handled by OccupationPlanner after generation.


# =============================================================================
# District definitions
# =============================================================================

# Each district determines how its blocks are filled.
#   fill_depth    how many tile rows inward from the road edge get buildings
#   stories_2_p   probability a building tile gets a second story
#   alley_p       per-block chance to punch an alley through
#   market_front  replace the road-facing tile row with market terrain
const DISTRICTS: Dictionary = {
	"commercial": {
		"fill_depth":  3,    "stories_2_p": 0.55,
		"alley_p":     0.30, "market_front": true,
	},
	"residential": {
		"fill_depth":  2,    "stories_2_p": 0.25,
		"alley_p":     0.50, "market_front": false,
	},
	"civic": {
		"fill_depth":  3,    "stories_2_p": 0.60,
		"alley_p":     0.15, "market_front": false,
	},
	"industrial_edge": {
		"fill_depth":  2,    "stories_2_p": 0.10,
		"alley_p":     0.20, "market_front": false,
	},
}

# Quadrant → district.  Civic always in one quadrant (command post location).
# Shuffle the other three each run for variety.
const BASE_DISTRICTS: Array = ["commercial", "residential", "industrial_edge"]


# =============================================================================
# Entry point
# =============================================================================

func generate(width: int, height: int,
		out_patrols: Array, out_cells: Array,
		out_buildings: Array = []) -> Array:
	var world := _blank_world(width, height)

	var road_xs := _road_lines(0, width  - 1)
	var road_ys := _road_lines(0, height - 1)

	_mark_roads(world, road_xs, road_ys, width, height)

	var quad_districts := _assign_districts()

	_fill_blocks(world, road_xs, road_ys, quad_districts, width, height)
	_cut_alleys(world, road_xs, road_ys, quad_districts, width, height)
	_stamp_plaza(world, road_xs, road_ys, quad_districts, width, height)
	_place_street_detail(world, road_xs, road_ys, width, height)
	WorldGenSystem._place_resistance(world, out_cells, width, height)
	return world


# =============================================================================
# Phase 1 — Road grid
# =============================================================================

# Tighter spacing than suburban (4–7 tiles per block vs 5–9).
func _road_lines(start: int, end: int) -> Array:
	var lines: Array = [start]
	var pos: int = start + randi_range(4, 7)
	while pos < end - 3:
		lines.append(pos)
		pos += randi_range(4, 7)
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


# =============================================================================
# Phase 2 — District assignment
# =============================================================================

# Returns a dict: quadrant key ("nw"|"ne"|"sw"|"se") → district name.
# Civic is placed in the quadrant closest to the map centre for defensibility.
# The other three districts are shuffled for variety.
func _assign_districts() -> Dictionary:
	var others: Array = BASE_DISTRICTS.duplicate()
	others.shuffle()
	return {
		"nw": others[0],
		"ne": "civic",        # civic always north-east (command post zone)
		"sw": others[1],
		"se": others[2],
	}


func _quadrant(x: int, y: int, w: int, h: int) -> String:
	var cx: int = w >> 1
	var cy: int = h >> 1
	if y < cy:
		return "nw" if x < cx else "ne"
	else:
		return "sw" if x < cx else "se"


# =============================================================================
# Phase 3 — Block fill (edge-to-edge)
# =============================================================================

func _fill_blocks(world: Array, road_xs: Array, road_ys: Array,
		quad_districts: Dictionary, w: int, h: int) -> void:
	for i in range(road_xs.size() - 1):
		for j in range(road_ys.size() - 1):
			var left:  int = road_xs[i]     + 1
			var right: int = road_xs[i + 1] - 1
			var top:   int = road_ys[j]     + 1
			var bot:   int = road_ys[j + 1] - 1
			var bw:    int = right - left + 1
			var bh:    int = bot   - top  + 1
			if bw < 1 or bh < 1:
				continue

			# District for this block (sample block centre)
			var cx: int = left + bw / 2
			var cy: int = top  + bh / 2
			var quad: String = _quadrant(cx, cy, w, h)
			var dist: Dictionary = DISTRICTS[quad_districts.get(quad, "residential")] as Dictionary

			_fill_one_block(world, left, top, bw, bh, dist)


func _fill_one_block(world: Array, left: int, top: int, bw: int, bh: int,
		dist: Dictionary) -> void:
	var depth: int    = int(dist["fill_depth"])
	var s2p:   float  = float(dist["stories_2_p"])
	var market: bool  = bool(dist["market_front"])

	# Fill the entire block with building tiles (edge-to-edge urban density).
	for dy in range(bh):
		for dx in range(bw):
			var tx: int = left + dx
			var ty: int = top  + dy
			if not _in_bounds(tx, ty, world):
				continue
			var t := world[ty][tx] as Tile

			# Market district: front row (north edge) gets market terrain.
			if market and dy == 0:
				t.terrain = "market"
				continue

			# Keep a small interior courtyard in deeper blocks so operatives
			# can navigate through the building footprint.
			var from_edge: int = mini(mini(dx, bw - 1 - dx), mini(dy, bh - 1 - dy))
			if from_edge >= depth and bw >= 5 and bh >= 5:
				# Interior void — passable courtyard / alley space
				t.terrain = "alley"
				continue

			t.terrain = "building"
			if randf() < s2p:
				t.stories = 2


# =============================================================================
# Phase 4 — Alley cuts
# =============================================================================

# For blocks wide or tall enough, punch a 1-tile alley through the middle
# so operatives have shortcut routes across blocks.
func _cut_alleys(world: Array, road_xs: Array, road_ys: Array,
		quad_districts: Dictionary, w: int, h: int) -> void:
	for i in range(road_xs.size() - 1):
		for j in range(road_ys.size() - 1):
			var left:  int = road_xs[i]     + 1
			var right: int = road_xs[i + 1] - 1
			var top:   int = road_ys[j]     + 1
			var bot:   int = road_ys[j + 1] - 1
			var bw:    int = right - left + 1
			var bh:    int = bot   - top  + 1

			var cx: int    = left + bw / 2
			var cy: int    = top  + bh / 2
			var quad: String  = _quadrant(cx, cy, w, h)
			var dist: Dictionary = DISTRICTS[quad_districts.get(quad, "residential")] as Dictionary
			if randf() > float(dist["alley_p"]):
				continue

			# Horizontal alley through the block mid-row
			if bh >= 4:
				var aly: int = top + bh / 2
				for x in range(left, right + 1):
					if _in_bounds(x, aly, world):
						var t := world[aly][x] as Tile
						if t.terrain == "building":
							t.terrain = "alley"
							t.stories  = 1

			# Vertical alley through the block mid-column on wider blocks
			if bw >= 5 and randf() < 0.45:
				var alx: int = left + bw / 2
				for y in range(top, bot + 1):
					if _in_bounds(alx, y, world):
						var t := world[y][alx] as Tile
						if t.terrain == "building":
							t.terrain = "alley"
							t.stories  = 1


# =============================================================================
# Phase 5 — Civic plaza
# =============================================================================

# Punch an open civic square in the civic district's largest block.
# This becomes the natural command-post approach zone.
func _stamp_plaza(world: Array, road_xs: Array, road_ys: Array,
		quad_districts: Dictionary, w: int, h: int) -> void:
	# Find the civic quadrant centre
	var cx_map: int = w >> 1
	var cy_map: int = h >> 1

	# Civic is always "ne" — find the ne quadrant's first large block
	var best_area: int  = 0
	var best_left: int  = -1
	var best_top:  int  = -1
	var best_bw:   int  = 0
	var best_bh:   int  = 0

	for i in range(road_xs.size() - 1):
		for j in range(road_ys.size() - 1):
			var left:  int = road_xs[i]     + 1
			var right: int = road_xs[i + 1] - 1
			var top:   int = road_ys[j]     + 1
			var bot:   int = road_ys[j + 1] - 1
			var bw:    int = right - left + 1
			var bh:    int = bot   - top  + 1
			var bcx:   int = left + bw / 2
			var bcy:   int = top  + bh / 2
			# Must be in the civic quadrant (ne = x > mid, y < mid)
			if bcx <= cx_map or bcy >= cy_map:
				continue
			var area: int = bw * bh
			if area > best_area:
				best_area = area
				best_left = left; best_top = top
				best_bw = bw;     best_bh = bh

	if best_left < 0:
		return

	# Stamp a 3×3 open plaza in the centre of that block.
	var px: int = best_left + (best_bw - 3) / 2
	var py: int = best_top  + (best_bh - 3) / 2
	for dy in range(3):
		for dx in range(3):
			var tx: int = px + dx
			var ty: int = py + dy
			if _in_bounds(tx, ty, world):
				var t := world[ty][tx] as Tile
				t.terrain = "open"
				t.stories  = 1


# =============================================================================
# Phase 6 — Street detail
# =============================================================================

func _place_street_detail(world: Array, road_xs: Array, road_ys: Array,
		w: int, h: int) -> void:
	_place_parked_containers(world, w, h)
	_place_street_trees(world, road_xs, road_ys, w, h)


# Scatter 1×1 container tiles along road edges as parked cover.
# Only placed in the outer half of road tiles (away from intersections)
# so pathing stays clear.
func _place_parked_containers(world: Array, w: int, h: int) -> void:
	for y in range(1, h - 1):
		for x in range(1, w - 1):
			if (world[y][x] as Tile).terrain != "road":
				continue
			# Only on roads adjacent to a building (parked against a wall)
			var adj_building: bool = false
			for d in [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]:
				var nx: int = x + d.x; var ny: int = y + d.y
				if _in_bounds(nx, ny, world) \
						and (world[ny][nx] as Tile).terrain == "building":
					adj_building = true
					break
			if not adj_building:
				continue
			# Avoid intersections — skip tiles adjacent to a perpendicular road
			var near_cross: bool = false
			for d in [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]:
				var nx: int = x + d.x; var ny: int = y + d.y
				if _in_bounds(nx, ny, world) \
						and (world[ny][nx] as Tile).terrain == "road":
					near_cross = true
					break
			if near_cross:
				continue
			if randf() < 0.10:
				(world[y][x] as Tile).terrain = "container"


# Street trees on open tiles that border a road (sparser than suburban —
# city street trees, not park density).
func _place_street_trees(world: Array, _road_xs: Array, _road_ys: Array,
		w: int, h: int) -> void:
	for y in range(1, h - 1):
		for x in range(1, w - 1):
			# Only player-start zone exempt
			if x <= 4 and y <= 4:
				continue
			var t := world[y][x] as Tile
			if t.terrain != "open":
				continue
			if randf() > 0.12:
				continue
			for d in [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]:
				var nx: int = x + d.x; var ny: int = y + d.y
				if _in_bounds(nx, ny, world) \
						and (world[ny][nx] as Tile).terrain == "road":
					t.terrain = "forest"
					break
