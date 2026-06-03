extends "res://systems/WorldGenBase.gd"

# Industrial-archetype world generator — now fully config-driven.
#
# All layout decisions (floor, perimeter, density, district biomes, building
# sizes, prop tables, rail chance, guard counts) come from a WorldGenConfig.
# The placement CODE here is generic; the FEEL of a map is data.  Producing a
# new industrial environment = author a new WorldGenConfig preset, no code edit.
#
# Mission buildings + resistance remain archetype-neutral and are delegated to
# the WorldGenSystem methods.  Shared primitives live in WorldGenBase.

# Preload (not the global class_name) so this resolves in headless mode too —
# a freshly-added class_name isn't in the global cache until an editor import.
const WGConfig = preload("res://systems/WorldGenConfig.gd")

# Typed via the preloaded const (not the global class_name) so member access
# like `_cfg.fence_inset` stays typed and `:=` inference works downstream.
var _cfg: WGConfig = null


func generate(width: int, height: int,
		out_patrols: Array, out_cells: Array,
		out_buildings: Array = [], config: WGConfig = null) -> Array:
	_cfg = config if config != null else WGConfig.industrial()

	var world := _blank_world(width, height)
	var rng := RandomNumberGenerator.new()
	rng.seed = int(Time.get_ticks_usec()) ^ (width * 7919 + height * 104729)

	_fill_floor(world)
	if _cfg.border_road:
		_border_roads(world, width, height)
	_loading_lanes(world, width, height)
	if _cfg.perimeter_terrain != "":
		_perimeter_fence(world, width, height)

	# Rail spur BEFORE buildings: it converts floor tiles to rail, so the
	# filler's floor-only placement check naturally keeps a clear corridor.
	_maybe_rail_spur(world, width, height, rng)

	# Mission buildings FIRST so the district filler can collision-check against
	# them and never overlap.
	# Config-driven zoning fill.  Every placement keeps a 1-tile passable buffer,
	# preserving connectivity.
	_fill_districts(world, out_patrols, width, height, rng)

	_perimeter_guards(world, out_patrols, width, height)
	WorldGenSystem._place_resistance(world, out_cells, width, height)

	return world


# =============================================================================
# Environment
# =============================================================================

## Whole interior floor is the config's floor terrain.
func _fill_floor(world: Array) -> void:
	for row in world:
		for t_obj in row:
			(t_obj as Tile).terrain = _cfg.floor_terrain


## Border ring stays road — vehicle access / spawn / extraction lanes.
func _border_roads(world: Array, w: int, h: int) -> void:
	for x in range(w):
		(world[0][x] as Tile).terrain     = "road"
		(world[h - 1][x] as Tile).terrain = "road"
	for y in range(h):
		(world[y][0] as Tile).terrain     = "road"
		(world[y][w - 1] as Tile).terrain = "road"


## Loading lanes at the config's axis fractions, framing the central complex.
func _loading_lanes(world: Array, w: int, h: int) -> void:
	for frac in _cfg.loading_lane_fracs:
		var ly: int = int(float(h) * float(frac))
		var lx: int = int(float(w) * float(frac))
		for x in range(1, w - 1):
			(world[ly][x] as Tile).terrain = "road"
		for y in range(1, h - 1):
			(world[y][lx] as Tile).terrain = "road"


## Perimeter ring one tile inside the border, with a gate gap mid-side.
func _perimeter_fence(world: Array, w: int, h: int) -> void:
	var lo := _cfg.fence_inset
	var hx := w - 1 - _cfg.fence_inset
	var hy := h - 1 - _cfg.fence_inset
	var mid_x := w >> 1
	var mid_y := h >> 1

	for x in range(lo, hx + 1):
		if absi(x - mid_x) > _cfg.gate_half:
			_set_fence(world, x, lo)
			_set_fence(world, x, hy)
	for y in range(lo, hy + 1):
		if absi(y - mid_y) > _cfg.gate_half:
			_set_fence(world, lo, y)
			_set_fence(world, hx, y)


## Only convert a floor tile to perimeter (never overwrite roads/gates).
func _set_fence(world: Array, x: int, y: int) -> void:
	if not _in_bounds(x, y, world):
		return
	var t := world[y][x] as Tile
	if t.terrain == _cfg.floor_terrain:
		t.terrain = _cfg.perimeter_terrain


# =============================================================================
# District fill
# =============================================================================

## Map a position to its district biome via the config's quadrant table.
func _district_at(x: int, y: int, cx: int, cy: int) -> String:
	var key: String
	if y < cy:
		key = "nw" if x < cx else "ne"
	else:
		key = "sw" if x < cx else "se"
	return str(_cfg.district_biomes.get(key, "warehouse"))


## Zone-aware fill.  What gets placed at each grid anchor is decided by the
## district biome it falls in.  All placements use _can_place (1-tile buffer)
## so connectivity is always preserved.
func _fill_districts(world: Array, out_patrols: Array, w: int, h: int,
		rng: RandomNumberGenerator) -> void:
	var cx := w >> 1
	var cy := h >> 1
	var building_count := 0
	var step := _cfg.fill_step
	for gy in range(2, h - 3, step):
		for gx in range(2, w - 3, step):
			var bx: int = gx + rng.randi_range(-1, 1)
			var by: int = gy + rng.randi_range(-1, 1)
			match _district_at(gx, gy, cx, cy):
				"warehouse":
					if building_count < _cfg.max_buildings \
							and _try_warehouse(world, out_patrols, bx, by, cx, cy):
						building_count += 1
				"logistics":
					if rng.randf() < _cfg.logistics_warehouse_chance \
							and building_count < _cfg.max_buildings:
						if _try_warehouse(world, out_patrols, bx, by, cx, cy):
							building_count += 1
					else:
						_try_container_cluster(world, bx, by, cx, cy, rng)
				"container":
					_try_container_cluster(world, bx, by, cx, cy, rng)
				"office":
					if rng.randf() < _cfg.office_chance \
							and building_count < _cfg.max_buildings \
							and _try_office(world, bx, by, cx, cy):
						building_count += 1


## Warehouse + optional loading-dock apron.  Tries footprints largest-first.
func _try_warehouse(world: Array, out_patrols: Array,
		bx: int, by: int, cx: int, cy: int) -> bool:
	for size in _cfg.warehouse_sizes:
		var sv := size as Vector2i
		if _can_place(world, bx, by, sv.x, sv.y, cx, cy):
			_stamp_terrain(world, bx, by, sv.x, sv.y, "warehouse")
			if _cfg.loading_docks:
				_add_loading_dock(world, bx, by, sv.x, sv.y)
			if sv.x * sv.y >= _cfg.warehouse_guard_min_area:
				_add_warehouse_guard(world, out_patrols, bx, by, sv.x, sv.y)
			return true
	return false


## Loading dock: the apron row on the warehouse's south (door) side becomes
## dirt so the loading zone reads clearly.  Dirt is passable — no path impact.
func _add_loading_dock(world: Array, bx: int, by: int, bw: int, bh: int) -> void:
	var ay := by + bh
	for x in range(bx, bx + bw):
		if _in_bounds(x, ay, world) and (world[ay][x] as Tile).terrain == _cfg.floor_terrain:
			(world[ay][x] as Tile).terrain = "dirt"


## Small office/admin building (renders via the existing house renderer) plus a
## dirt parking lot.  Footprints kept smaller than warehouses.
func _try_office(world: Array, bx: int, by: int, cx: int, cy: int) -> bool:
	for size in _cfg.office_sizes:
		var sv := size as Vector2i
		if _can_place(world, bx, by, sv.x, sv.y, cx, cy):
			_stamp_office(world, bx, by, sv.x, sv.y)
			if _cfg.parking_lots:
				_paint_parking(world, bx, by, sv.x, sv.y)
			return true
	return false


## Stamp an office as "building" terrain.  Small footprints (<4×4) render as a
## house — windows + interior lighting — which reads fine as an admin block.
## The 1-tile buffer from _can_place guarantees no two stamps merge into a
## 4×4+ cluster (which would mis-render as a command building).
func _stamp_office(world: Array, bx: int, by: int, bw: int, bh: int) -> void:
	for dy in range(bh):
		for dx in range(bw):
			var gx := bx + dx
			var gy := by + dy
			if _in_bounds(gx, gy, world):
				var t := world[gy][gx] as Tile
				t.terrain = "building"
				t.stories = 1


## Paint a dirt parking lot in front of (south of) an office.
func _paint_parking(world: Array, bx: int, by: int, bw: int, bh: int) -> void:
	for ddy in range(0, 3):
		var py := by + bh + ddy
		for x in range(bx - 1, bx + bw + 1):
			if _in_bounds(x, py, world) and (world[py][x] as Tile).terrain == _cfg.floor_terrain:
				(world[py][x] as Tile).terrain = "dirt"


## Small shipping-container cluster used as cover / sightline blocker.
func _try_container_cluster(world: Array, bx: int, by: int,
		cx: int, cy: int, rng: RandomNumberGenerator) -> bool:
	var shapes: Array = _cfg.container_shapes
	var start := rng.randi() % shapes.size()
	for i in range(shapes.size()):
		var sv := shapes[(start + i) % shapes.size()] as Vector2i
		if _can_place(world, bx, by, sv.x, sv.y, cx, cy):
			_stamp_container(world, bx, by, sv.x, sv.y, rng)
			return true
	return false


## Stamp a container cluster.  For 2×2+ groups there's a config-driven chance to
## skip one corner, producing the L / stepped arrangements seen in real yards.
func _stamp_container(world: Array, bx: int, by: int, bw: int, bh: int,
		rng: RandomNumberGenerator) -> void:
	var skip := bw >= 2 and bh >= 2 and rng.randf() < _cfg.container_skip_chance
	var skip_cx := bw - 1 if rng.randf() < 0.5 else 0
	var skip_cy := bh - 1 if rng.randf() < 0.5 else 0
	for dy in range(bh):
		for dx in range(bw):
			if skip and dx == skip_cx and dy == skip_cy:
				continue
			var gx := bx + dx
			var gy := by + dy
			if _in_bounds(gx, gy, world):
				(world[gy][gx] as Tile).terrain = "container"


## Optional single rail spur across the lower yard (visual identity only).
## Walkable; only converts floor tiles so road crossings stay intact.
func _maybe_rail_spur(world: Array, w: int, h: int,
		rng: RandomNumberGenerator) -> void:
	if rng.randf() > _cfg.rail_chance:
		return
	var ry: int = int(float(h) * rng.randf_range(_cfg.rail_y_band.x, _cfg.rail_y_band.y))
	if not _in_bounds(1, ry, world):
		return
	for x in range(1, w - 1):
		var t := world[ry][x] as Tile
		if t.terrain == _cfg.floor_terrain:
			t.terrain = "rail"


# =============================================================================
# Placement / guards
# =============================================================================

## True if a footprint + 1-tile buffer is entirely empty floor terrain and clear
## of the central command zone and the player start safe-zone.
func _can_place(world: Array, bx: int, by: int, bw: int, bh: int,
		cx: int, cy: int) -> bool:
	# Centre exclusion — keep the command HQ approaches open.
	var nx: int = clampi(cx, bx, bx + bw - 1)
	var ny: int = clampi(cy, by, by + bh - 1)
	if abs(nx - cx) + abs(ny - cy) <= _cfg.center_clear_radius:
		return false
	# Player start safe-zone exclusion.
	var ps := Constants.PLAYER_START
	if abs(clampi(ps.x, bx, bx + bw - 1) - ps.x) \
			+ abs(clampi(ps.y, by, by + bh - 1) - ps.y) <= 5:
		return false
	# Footprint + 1-tile buffer must all be empty floor.
	for dy in range(-1, bh + 1):
		for dx in range(-1, bw + 1):
			var gx := bx + dx
			var gy := by + dy
			if not _in_bounds(gx, gy, world):
				return false
			if (world[gy][gx] as Tile).terrain != _cfg.floor_terrain:
				return false
	return true


## Stamp a rectangular footprint of one terrain type.
func _stamp_terrain(world: Array, bx: int, by: int, bw: int, bh: int,
		terrain: String) -> void:
	for dy in range(bh):
		for dx in range(bw):
			var gx := bx + dx
			var gy := by + dy
			if _in_bounds(gx, gy, world):
				(world[gy][gx] as Tile).terrain = terrain


## One interior guard patrolling the apron beside a warehouse.
func _add_warehouse_guard(world: Array, out_patrols: Array,
		bx: int, by: int, bw: int, bh: int) -> void:
	var ay := by + bh   # one row south of the warehouse footprint
	var route: Array = []
	for x in range(bx, bx + bw):
		if _in_bounds(x, ay, world) and (world[ay][x] as Tile).is_passable():
			route.append(Vector2i(x, ay))
	if route.size() < 2:
		return
	var g := PatrolAgent.new(out_patrols.size(), route[0].x, route[0].y)
	g.patrol_route = route
	g.guard_group  = "building"
	g.guard_type   = "interior"   # → SMG weapon profile
	g.randomize_action_params_for_exploration()
	out_patrols.append(g)


## Guards patrolling the fence-line ring (just inside the perimeter).
func _perimeter_guards(world: Array, out_patrols: Array, w: int, h: int) -> void:
	var lo := _cfg.fence_inset + 1
	var clean := _rect_perimeter_route(world, lo, lo,
		w - 2 - _cfg.fence_inset, h - 2 - _cfg.fence_inset)
	if clean.size() < 4:
		return
	var sz := clean.size()
	for qi in range(_cfg.perimeter_guard_count):
		var ri := (sz * qi) / _cfg.perimeter_guard_count
		var start := clean[ri] as Vector2i
		var g := PatrolAgent.new(out_patrols.size(), start.x, start.y)
		g.patrol_route = clean
		g.route_idx    = ri
		g.guard_group  = "perimeter"
		g.guard_type   = "perimeter"   # → SMG weapon profile
		g.randomize_action_params_for_exploration()
		out_patrols.append(g)


# _blank_world(), _in_bounds(), and _rect_perimeter_route() are inherited
# from WorldGenBase.gd.
