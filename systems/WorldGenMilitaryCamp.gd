extends "res://systems/WorldGenBase.gd"

# Military camp world generator.
#
# A fenced compound on a concrete pad — the occupation's most fortified
# archetype. Watchtowers at each corner, a gated perimeter fence, internal
# spine roads, and a container motor pool create a structured defensive layout.
# High guard density (8-10 guards) trains the AI against near-ideal coverage.
#
# All terrain types used here already exist in Constants and World3D:
#   concrete, fence, watchtower, road, container, sandbag, building, barracks,
#   armory, prison (the last three via WorldGenSystem shared placement).
#
# Layout passes (order matters):
#   1. Fill interior with concrete
#   2. Perimeter fence + corner watchtowers + N/S gates
#   3. Cross-shaped internal spine roads
#   4. Motor pool (container cluster, NE quadrant)
#   5. Command building (WorldGenSystem shared — 5×5 at centre)
#   6. Secondary mission buildings (WorldGenSystem shared)
#   7. Camp patrols (dense — military = heavy occupation)
#   8. Resistance cells (WorldGenSystem shared)

const FENCE_INSET: int = 1   # fence sits 1 tile inside the map border
const GATE_HALF:   int = 2   # gate gap = 2 tiles either side of centre


func generate(width: int, height: int,
		out_patrols: Array, out_cells: Array,
		out_buildings: Array = []) -> Array:
	var world := _blank_world(width, height)

	_fill_concrete(world, width, height)
	_build_perimeter(world, width, height)
	_place_spine_roads(world, width, height)
	_place_camp_patrols(world, out_patrols, width, height)
	WorldGenSystem._place_resistance(world, out_cells, width, height)
	return world


# =============================================================================
# Phase 1 — Concrete ground
# =============================================================================

func _fill_concrete(world: Array, w: int, h: int) -> void:
	for y in range(h):
		for x in range(w):
			(world[y][x] as Tile).terrain = "concrete"


# =============================================================================
# Phase 2 — Perimeter fence + watchtowers + gates
# =============================================================================

func _build_perimeter(world: Array, w: int, h: int) -> void:
	var lo:   int = FENCE_INSET
	var hi_x: int = w - 1 - FENCE_INSET
	var hi_y: int = h - 1 - FENCE_INSET
	var mid_x: int = w >> 1
	var mid_y: int = h >> 1

	# North and south walls with gate gaps at centre
	for x in range(lo, hi_x + 1):
		_try_fence(world, x, lo,   mid_x, mid_y, false)   # north
		_try_fence(world, x, hi_y, mid_x, mid_y, false)   # south
	# East and west walls — no gates (entry only from N/S)
	for y in range(lo, hi_y + 1):
		(world[y][lo]   as Tile).terrain = "fence"
		(world[y][hi_x] as Tile).terrain = "fence"

	# Corner watchtowers overwrite fence (impassable, tall, full LOS block)
	for pt in [Vector2i(lo, lo), Vector2i(hi_x, lo),
			   Vector2i(lo, hi_y), Vector2i(hi_x, hi_y)]:
		if _in_bounds(pt.x, pt.y, world):
			(world[pt.y][pt.x] as Tile).terrain = "watchtower"

	# Sandbag emplacements just inside each gate (flanking cover)
	for sx in [mid_x - GATE_HALF - 1, mid_x + GATE_HALF + 1]:
		for sy in [lo + 1, hi_y - 1]:
			if _in_bounds(sx, sy, world):
				(world[sy][sx] as Tile).terrain = "sandbag"


# Only stamp fence if tile is outside the gate gap (and not a watchtower corner).
func _try_fence(world: Array, x: int, y: int,
		mid_x: int, _mid_y: int, is_ew: bool) -> void:
	if not _in_bounds(x, y, world):
		return
	if not is_ew and absi(x - mid_x) <= GATE_HALF:
		return   # gate gap on N/S walls
	(world[y][x] as Tile).terrain = "fence"


# =============================================================================
# Phase 3 — Internal spine roads
# =============================================================================

# A cross of roads from gate to gate through the camp centre.  These define the
# main movement corridors guards patrol and operatives must cross.
func _place_spine_roads(world: Array, w: int, h: int) -> void:
	var lo:    int = FENCE_INSET + 1
	var hi_x:  int = w - 2 - FENCE_INSET
	var hi_y:  int = h - 2 - FENCE_INSET
	var mid_x: int = w >> 1
	var mid_y: int = h >> 1

	# N-S spine
	for y in range(lo, hi_y + 1):
		var t := world[y][mid_x] as Tile
		if t.terrain == "concrete":
			t.terrain = "road"

	# E-W spine
	for x in range(lo, hi_x + 1):
		var t := world[mid_y][x] as Tile
		if t.terrain == "concrete":
			t.terrain = "road"


# =============================================================================
# Phase 4 — Motor pool (container cluster)
# =============================================================================

# A 2×3 + 1×3 container cluster in the NE quadrant — supply / vehicle storage.
# Placed well clear of the command building zone and secondary building offsets.
func _place_motor_pool(world: Array, w: int, h: int) -> void:
	# Target upper-right quadrant, 6 tiles from the centre road crossing
	var px: int = clamp((w * 3 / 4) - 3, FENCE_INSET + 2, w - FENCE_INSET - 7)
	var py: int = clamp((h / 4) - 2,      FENCE_INSET + 2, h - FENCE_INSET - 6)

	_stamp_containers(world, px,     py, 2, 3)   # left block
	_stamp_containers(world, px + 3, py, 1, 3)   # right block (1-tile gap between)


func _stamp_containers(world: Array, bx: int, by: int, bw: int, bh: int) -> void:
	for dy in range(bh):
		for dx in range(bw):
			var tx: int = bx + dx
			var ty: int = by + dy
			if _in_bounds(tx, ty, world) \
					and (world[ty][tx] as Tile).terrain == "concrete":
				(world[ty][tx] as Tile).terrain = "container"


# =============================================================================
# Phase 5 — Camp patrols
# =============================================================================

# Three patrol groups: perimeter loop, N-S spine, E-W spine.
# Total guard count scales with perimeter length but is capped at 10.
func _place_camp_patrols(world: Array, out_patrols: Array, w: int, h: int) -> void:
	var lo:    int = FENCE_INSET + 1
	var hi_x:  int = w - 2 - FENCE_INSET
	var hi_y:  int = h - 2 - FENCE_INSET
	var mid_x: int = w >> 1
	var mid_y: int = h >> 1

	# --- Perimeter guards (inside the fence ring) ---
	var perim := _rect_perimeter_route(world, lo, lo, hi_x, hi_y)
	if perim.size() >= 4:
		var sz:     int = perim.size()
		var count:  int = clampi(sz / 10, 4, 6)
		for qi in range(count):
			var ri:    int     = (sz * qi) / count
			var start: Vector2i = perim[ri]
			var g := PatrolAgent.new(out_patrols.size(), start.x, start.y)
			g.patrol_route = perim
			g.route_idx    = ri
			g.guard_group  = "perimeter"
			g.guard_type   = "perimeter"
			g.randomize_action_params_for_exploration()
			out_patrols.append(g)

	# --- N-S spine patrol ---
	var ns: Array = []
	for y in range(lo + 1, hi_y):
		var t := world[y][mid_x] as Tile
		if t.is_passable():
			ns.append(Vector2i(mid_x, y))
	_add_spine_guard(out_patrols, ns)

	# --- E-W spine patrol ---
	var ew: Array = []
	for x in range(lo + 1, hi_x):
		var t := world[mid_y][x] as Tile
		if t.is_passable():
			ew.append(Vector2i(x, mid_y))
	_add_spine_guard(out_patrols, ew)


func _add_spine_guard(out_patrols: Array, route: Array) -> void:
	if route.size() < 4:
		return
	var start := route[0] as Vector2i
	var g := PatrolAgent.new(out_patrols.size(), start.x, start.y)
	g.patrol_route = route
	g.guard_group  = "building"
	g.guard_type   = "interior"
	g.randomize_action_params_for_exploration()
	out_patrols.append(g)
