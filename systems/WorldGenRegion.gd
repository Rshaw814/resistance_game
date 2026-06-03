extends "res://systems/WorldGenBase.gd"

# WorldGenRegion — large multi-biome map (default 192×192).
#
# Two distinct placement philosophies:
#
#   BLENDED settlement  — city → suburb → rural is a continuous radial DENSITY
#     field (noise-perturbed distance from the city centre).  The three grade
#     smoothly into one another; there is no hard border between them.
#
#   DISCRETE installations — military compound and industrial zone are stamped
#     as self-contained, hard-edged sites out in the suburban/rural band.  They
#     do NOT blend: a fence/wall rings them and their interior is theirs alone.
#
# A real road network ties everything together: a city grid, arterials radiating
# out through the suburbs into the countryside, and connector roads to each
# installation.  Dirt lanes appear only as rural branches to farmsteads.
#
# Tunables live in `P` so they can later be optimised against user ratings.


# =============================================================================
# Zone tags
# =============================================================================

const Z_RURAL:      int = 0
const Z_SUBURBAN:   int = 1
const Z_URBAN:      int = 2
const Z_INDUSTRIAL: int = 3   # discrete installation
const Z_MILITARY:   int = 4   # discrete installation

# Terrain the planner / building passes may overwrite with new structures.
const STAMPABLE: Dictionary = {"open": true, "field": true, "concrete": true, "forest": true}


# =============================================================================
# Tunable parameters (future learned-optimisation surface)
# =============================================================================

var P: Dictionary = {
	# Settlement density field — developed area (city+suburb) dominates the map;
	# rural is only the outer band.  Large reach + low suburban threshold push
	# the suburban sprawl most of the way to the edges.
	"city_reach_frac":     0.98,   # city influence radius as fraction of map half-extent
	"field_warp":          0.20,   # noise perturbation of the density field
	"u_urban":             0.62,   # density ≥ this → urban core (big downtown)
	"u_suburban":          0.24,   # density in [this, u_urban) → suburban (the majority)
	"u_fringe":            0.12,   # rural with density ≥ this → residential rural (more houses)

	# Street grid (Phase B) — a uniform hierarchical grid over the developed area.
	"block_size":          8,        # tiles between local street centre-lines
	"arterial_every":      4,        # every Nth grid line is a wide arterial
	"arterial_width":      2,        # arterial road width in tiles (locals are 1)

	# Block fill (Phase C) — devlevel thresholds + per-type building depth.
	"downtown_level":      0.55,     # devlevel ≥ this → downtown block (deep, tall)
	"mid_level":           0.22,     # devlevel ≥ this → midtown block; below → suburban
	"downtown_depth":      3,        # perimeter building depth for downtown blocks
	"mid_depth":           2,        # perimeter building depth for midtown blocks
	"downtown_two_story_p":0.75,     # extra-storey chance downtown (→ 2–3 stories)
	"mid_two_story_p":     0.45,
	"sub_house_p":         0.60,     # chance a suburban edge lot gets a house

	# Installations — scattered industrial zones + small enemy outposts + one
	# larger compound at the edge.
	"ind_count":           [2, 3],   # industrial zones integrated into the sprawl
	"ind_size":            [16, 24],
	"outpost_count":       [3, 5],   # small fenced enemy outposts through the developed area
	"outpost_size":        [7, 11],
	"mil_size":            [20, 28],

	# Rural density (per-area scaling divisors — smaller = denser)
	"farm_div":            420.0,    # denser rural housing overall
	"crop_div":            260.0,
	"copse_div":           520.0,

	# Terrain-aware placement (metres).  With gentle terrain these rarely reject,
	# but they keep structures off cliffs and installations on level ground.
	"max_build_slope":     1.1,      # neighbour height delta above which a tile is too steep to build
	"install_flat_tol":    2.5,      # max height range across an installation footprint
	"slope_ref":           2.0,      # slope (m) that maps to buildability 0
}


# =============================================================================
# Shared state
# =============================================================================

var _world: Array = []
var _w: int = 192
var _h: int = 192
var _zones: Array = []          # Array[Array[int]]
var _density: Array = []        # Array[Array[float]] settlement density 0..1
var _protected: Array = []      # Array[Array[bool]] installation tiles — no blend / no override

# Phase A outputs — the developed footprint the street grid will sit on.
var _developed: Array = []      # Array[Array[bool]] true = city/suburb, false = rural
var _devlevel: Array  = []      # Array[Array[float]] 0 = developed edge, 1 = downtown core

var _city: Vector2i = Vector2i()
var _installs: Array = []       # [{rect:Rect2i, type:int, gate:Vector2i}]
var _arterials: Array = []      # [Vector2i] arterial road anchor points for connectors
var _vlines: Array = []         # [Vector2i(x, width)] vertical grid road lines
var _hlines: Array = []         # [Vector2i(y, width)] horizontal grid road lines


# =============================================================================
# Entry point
# =============================================================================

func generate(width: int, height: int,
		out_patrols: Array, out_cells: Array,
		out_buildings: Array = []) -> Array:
	_w = width
	_h = height
	_world = _blank_world(width, height)

	# TERRAIN FIRST — heights exist before any zone/road/building decision, so
	# placement can read slope and buildability (see _slope / _is_flat_patch).
	TerrainPass.apply(_world, "region", width, height)

	_build_density_field()
	_classify_zones()
	_place_installations()
	_apply_base_terrain()

	# Roads first — everything connects to them.
	_roads_grid()
	_roads_installation_connectors()
	_roads_rural_lanes()

	# Buildings.
	_buildings_blocks()
	_buildings_installations()
	_buildings_rural()

	# Props.
	_props_fields()
	_props_forests()
	_props_street_trees()

	# Guards garrison each installation.
	_place_installation_guards(out_patrols)

	WorldGenSystem._place_resistance(_world, out_cells, width, height)
	return _world


# Garrison each installation with a small perimeter patrol so outposts, the
# compound, and industrial zones are actually defended.
func _place_installation_guards(out_patrols: Array) -> void:
	for ins_obj in _installs:
		var ins := ins_obj as Dictionary
		var r := ins["rect"] as Rect2i
		# Patrol route = passable tiles just inside the perimeter.
		var route := _rect_perimeter_route(_world,
			r.position.x + 1, r.position.y + 1, r.end.x - 2, r.end.y - 2)
		if route.size() < 4:
			continue
		var kind := String(ins["kind"])
		var count: int = 2 if kind == "outpost" else 4
		var sz := route.size()
		for qi in range(count):
			var start := route[(sz * qi) / count] as Vector2i
			var g := PatrolAgent.new(out_patrols.size(), start.x, start.y)
			g.patrol_route = route
			g.route_idx    = (sz * qi) / count
			g.guard_group  = "perimeter"
			g.guard_type   = "perimeter"
			g.randomize_action_params_for_exploration()
			out_patrols.append(g)


# =============================================================================
# Phase 0 — Settlement density field
# =============================================================================

func _build_density_field() -> void:
	var noise := FastNoiseLite.new()
	noise.noise_type = FastNoiseLite.TYPE_SIMPLEX
	noise.seed       = randi()
	noise.frequency  = 0.03

	# City centre near map middle, jittered.
	_city = Vector2i(
		clampi(_w / 2 + randi_range(-_w / 12, _w / 12), 20, _w - 20),
		clampi(_h / 2 + randi_range(-_h / 12, _h / 12), 20, _h - 20))

	var reach: float = minf(_w, _h) * 0.5 * float(P["city_reach_frac"])
	var warp:  float = float(P["field_warp"])

	_density = []
	for y in range(_h):
		var row: Array = []
		for x in range(_w):
			var d: float = sqrt(float((x - _city.x) * (x - _city.x) \
				+ (y - _city.y) * (y - _city.y)))
			var base: float = clampf(1.0 - d / reach, 0.0, 1.0)
			# Perturb with noise so bands are irregular, not perfect rings.
			var n: float = noise.get_noise_2d(float(x), float(y)) * warp
			row.append(clampf(base + n, 0.0, 1.0))
		_density.append(row)


# Phase A — derive a CLEAN developed footprint from the density field.
# Raw thresholding of noisy density produces speckle (isolated developed tiles in
# the country, isolated rural holes downtown). Two majority-smoothing passes give
# a contiguous footprint with a smooth boundary that the street grid can sit on.
func _classify_zones() -> void:
	var u_urb: float = float(P["u_urban"])
	var u_sub: float = float(P["u_suburban"])   # developed boundary threshold

	# 1. Raw developed mask = density at/above the suburban threshold.
	_developed = []
	for y in range(_h):
		var row: Array = []
		for x in range(_w):
			row.append(_density[y][x] >= u_sub)
		_developed.append(row)

	# 2. Majority smoothing — clean speckle and round the boundary.
	for _pass in range(2):
		_smooth_developed()

	# 3. Derive devlevel (downtown intensity) and the compatibility zone grid.
	_devlevel = []
	_zones = []
	_protected = []
	for y in range(_h):
		var dl_row: Array = []
		var z_row:  Array = []
		var p_row:  Array = []
		for x in range(_w):
			var u: float = _density[y][x]
			if _developed[y][x]:
				# 0 at the developed edge → 1 deep downtown.
				dl_row.append(clampf((u - u_sub) / maxf(1.0 - u_sub, 0.001), 0.0, 1.0))
				z_row.append(Z_URBAN if u >= u_urb else Z_SUBURBAN)
			else:
				dl_row.append(0.0)
				z_row.append(Z_RURAL)
			p_row.append(false)
		_devlevel.append(dl_row)
		_zones.append(z_row)
		_protected.append(p_row)


# One 3×3 majority pass over the developed mask: a tile flips to match its
# neighbourhood, removing isolated tiles and filling small holes.
func _smooth_developed() -> void:
	var src: Array = []
	for y in range(_h):
		src.append((_developed[y] as Array).duplicate())
	for y in range(_h):
		for x in range(_w):
			var dev_n: int = 0
			var total: int = 0
			for dy in range(-1, 2):
				for dx in range(-1, 2):
					if dx == 0 and dy == 0:
						continue
					var nx: int = x + dx; var ny: int = y + dy
					if nx < 0 or nx >= _w or ny < 0 or ny >= _h:
						continue
					total += 1
					if (src[ny] as Array)[nx]:
						dev_n += 1
			if dev_n >= 5:
				_developed[y][x] = true
			elif dev_n <= 2:
				_developed[y][x] = false


# =============================================================================
# Phase 1 — Discrete installations (hard-edged, non-blended)
# =============================================================================

func _place_installations() -> void:
	_installs = []
	# Industrial zones integrated into the developed sprawl (mid density).
	for _i in range(randi_range(int(P["ind_count"][0]), int(P["ind_count"][1]))):
		_try_install("industrial", Z_INDUSTRIAL, P["ind_size"], 0.22, 0.58, 0.12)
	# Small enemy outposts scattered THROUGH the developed area (any density).
	for _i in range(randi_range(int(P["outpost_count"][0]), int(P["outpost_count"][1]))):
		_try_install("outpost", Z_MILITARY, P["outpost_size"], 0.26, 0.95, 0.0)
	# One larger compound out toward the rural edge.
	_try_install("military", Z_MILITARY, P["mil_size"], 0.10, 0.30, 0.22)


# kind: "industrial" | "outpost" | "military".  Placed where centre density is in
# [u_min, u_max]; `clear_frac` keeps it that fraction of the map clear of the city
# centre (0 = may sit anywhere, used for outposts).
func _try_install(kind: String, ztype: int, size_range: Array,
		u_min: float, u_max: float, clear_frac: float) -> void:
	for _attempt in range(120):
		var sw: int = randi_range(int(size_range[0]), int(size_range[1]))
		var sh: int = randi_range(int(size_range[0]), int(size_range[1]))
		var bx: int = randi_range(4, _w - sw - 4)
		var by_: int = randi_range(4, _h - sh - 4)
		var ctr := Vector2i(bx + sw / 2, by_ + sh / 2)

		var u: float = _density[ctr.y][ctr.x]
		if u < u_min or u > u_max:
			continue
		if clear_frac > 0.0 and ctr.distance_to(Vector2(_city)) < minf(_w, _h) * clear_frac:
			continue
		# Clear of other installations (+6 tile buffer).
		var ok := true
		for ins_obj in _installs:
			if Rect2i(bx - 6, by_ - 6, sw + 12, sh + 12).intersects(ins_obj["rect"] as Rect2i):
				ok = false; break
		if not ok:
			continue
		# Keep clear of the player start corner.
		var ps := Constants.PLAYER_START
		if ctr.distance_to(Vector2(ps)) < 10.0:
			continue
		# Terrain-aware: installations need level ground (fenced compounds, lots).
		if not _is_flat_patch(bx, by_, sw, sh, float(P["install_flat_tol"])):
			continue

		var rect := Rect2i(bx, by_, sw, sh)
		for y in range(by_, by_ + sh):
			for x in range(bx, bx + sw):
				_zones[y][x]     = ztype
				_protected[y][x] = true
		_installs.append({"rect": rect, "kind": kind, "type": ztype,
			"gate": _gate_toward_city(rect)})
		return


# Gate tile centred on whichever edge faces the city.
func _gate_toward_city(r: Rect2i) -> Vector2i:
	var c := r.get_center()
	var dx: int = _city.x - c.x
	var dy: int = _city.y - c.y
	if abs(dx) >= abs(dy):
		return Vector2i(r.end.x - 1 if dx > 0 else r.position.x, c.y)
	else:
		return Vector2i(c.x, r.end.y - 1 if dy > 0 else r.position.y)


func _apply_base_terrain() -> void:
	for y in range(_h):
		for x in range(_w):
			if _zones[y][x] == Z_INDUSTRIAL or _zones[y][x] == Z_MILITARY:
				(_world[y][x] as Tile).terrain = "concrete"


# =============================================================================
# Phase 2 — Roads
# =============================================================================

# Continuous hierarchical street grid laid over the WHOLE developed footprint.
# Uniform spacing → consistent rectangular blocks (the basis for Phase C fill).
# Every Nth line is a 2-tile arterial; the rest are 1-tile local streets.  Roads
# are painted only on developed, non-installation tiles, so they stop cleanly at
# the rural boundary.  A grid over a contiguous footprint is fully connected.
func _roads_grid() -> void:
	_arterials = []   # kept for connector compatibility (anchors on grid lines)
	_vlines = []
	_hlines = []
	if _developed.is_empty():
		return
	var block: int    = int(P["block_size"])
	var art_every: int = int(P["arterial_every"])
	var art_w: int    = int(P["arterial_width"])

	# Anchor the grid to the city centre so downtown sits on clean intersections.
	var ox: int = _city.x % block
	var oy: int = _city.y % block

	# Vertical lines.
	var li: int = 0
	var x: int = ox
	while x < _w:
		var w_line: int = art_w if (li % art_every == 0) else 1
		for dx in range(w_line):
			_paint_road_line(x + dx, true)
		_vlines.append(Vector2i(x, w_line))
		if li % art_every == 0:
			_arterials.append(Vector2i(x, _city.y))
		x += block
		li += 1

	# Horizontal lines.
	li = 0
	var y: int = oy
	while y < _h:
		var w_line: int = art_w if (li % art_every == 0) else 1
		for dy in range(w_line):
			_paint_road_line(y + dy, false)
		_hlines.append(Vector2i(y, w_line))
		y += block
		li += 1


# Paint one full grid line (column if `vertical`, else row) on developed,
# non-installation tiles only.
func _paint_road_line(idx: int, vertical: bool) -> void:
	if vertical:
		if idx < 0 or idx >= _w: return
		for yy in range(_h):
			if _developed[yy][idx] and not _protected[yy][idx]:
				(_world[yy][idx] as Tile).terrain = "road"
	else:
		if idx < 0 or idx >= _h: return
		for xx in range(_w):
			if _developed[idx][xx] and not _protected[idx][xx]:
				(_world[idx][xx] as Tile).terrain = "road"


# Connect each installation gate to the road network with the SHORTEST link:
# a stub to the nearest existing grid road.  Installations out in rural (beyond
# the grid) fall back to a road drawn cityward that stops at the first road it
# meets — never a full diagonal slash to the centre.
func _roads_installation_connectors() -> void:
	for ins_obj in _installs:
		var ins := ins_obj as Dictionary
		var gate := ins["gate"] as Vector2i
		var near := _nearest_road(gate, 30)
		if near != Vector2i(-1, -1):
			_draw_road(gate, near, "road", false)
		else:
			# Rural installation — link toward the city, stopping at the grid edge.
			_draw_road(gate, _city, "road", false, true)


# Nearest non-installation road tile to `from`, searched in expanding rings up to
# `max_r`.  Returns (-1,-1) if none within range.
func _nearest_road(from: Vector2i, max_r: int) -> Vector2i:
	for r in range(1, max_r + 1):
		for dy in range(-r, r + 1):
			for dx in range(-r, r + 1):
				if maxi(abs(dx), abs(dy)) != r:
					continue
				var nx: int = from.x + dx
				var ny: int = from.y + dy
				if nx < 0 or nx >= _w or ny < 0 or ny >= _h:
					continue
				if _protected[ny][nx]:
					continue
				if (_world[ny][nx] as Tile).terrain == "road":
					return Vector2i(nx, ny)
	return Vector2i(-1, -1)


# Rural dirt lanes — a few short branches off arterials to farm country.
func _roads_rural_lanes() -> void:
	for _i in range(randi_range(5, 8)):
		var ax: int = randi_range(0, _w - 1)
		var ay: int = randi_range(0, _h - 1)
		if _zones[ay][ax] != Z_RURAL:
			continue
		# Walk toward the city until we hit a road, laying dirt on rural tiles.
		_draw_road(Vector2i(ax, ay), _city, "dirt", false, true)


# Bresenham-ish line.  `stop_on_road` ends the line when it meets existing road.
# Real roads (`terrain=="road"`) never overwrite installation interiors.
func _draw_road(a: Vector2i, b: Vector2i, terrain: String,
		_arterial: bool = false, stop_on_road: bool = false) -> void:
	var x: int = a.x; var y: int = a.y
	var dx: int = abs(b.x - x); var sx: int = 1 if x < b.x else -1
	var dy: int = -abs(b.y - y); var sy: int = 1 if y < b.y else -1
	var err: int = dx + dy
	var steps: int = 0
	while steps < _w + _h:
		steps += 1
		if x >= 0 and x < _w and y >= 0 and y < _h:
			var t := _world[y][x] as Tile
			# Don't pave through installation interiors (except the gate row).
			if not _protected[y][x]:
				if stop_on_road and t.terrain == "road":
					return
				# dirt only paints rural ground; road can cross most ground
				if terrain == "dirt":
					if t.terrain in ["open", "field", "forest"]:
						t.terrain = "dirt"
				else:
					if t.terrain != "building" or true:
						t.terrain = "road"
		if x == b.x and y == b.y:
			return
		var e2: int = 2 * err
		if e2 >= dy: err += dy; x += sx
		if e2 <= dx: err += dx; y += sy


# =============================================================================
# Phase 3 — Buildings
# =============================================================================

# Phase C — fill each grid block as a coherent unit.  Block type is chosen from
# the devlevel at the block centre: downtown (deep perimeter, tall), midtown
# (shallow perimeter, mid height), or suburban (spaced detached houses).
func _buildings_blocks() -> void:
	if _vlines.size() < 2 or _hlines.size() < 2:
		return
	for j in range(_hlines.size() - 1):
		var y0: int = (_hlines[j] as Vector2i).x + (_hlines[j] as Vector2i).y
		var y1: int = (_hlines[j + 1] as Vector2i).x - 1
		if y1 < y0: continue
		for i in range(_vlines.size() - 1):
			var x0: int = (_vlines[i] as Vector2i).x + (_vlines[i] as Vector2i).y
			var x1: int = (_vlines[i + 1] as Vector2i).x - 1
			if x1 < x0: continue
			_fill_block(x0, y0, x1, y1)


func _fill_block(x0: int, y0: int, x1: int, y1: int) -> void:
	# Classify by the block centre tile.
	var cx: int = (x0 + x1) / 2
	var cy: int = (y0 + y1) / 2
	if cx < 0 or cx >= _w or cy < 0 or cy >= _h: return
	if not _developed[cy][cx] or _protected[cy][cx]: return   # rural / installation block

	var lvl: float = _devlevel[cy][cx]
	if lvl >= float(P["downtown_level"]):
		_fill_perimeter(x0, y0, x1, y1, int(P["downtown_depth"]),
			2, float(P["downtown_two_story_p"]))
	elif lvl >= float(P["mid_level"]):
		_fill_perimeter(x0, y0, x1, y1, int(P["mid_depth"]),
			1, float(P["mid_two_story_p"]))
	else:
		_fill_suburban_block(x0, y0, x1, y1)


# Ring of buildings `depth` tiles thick around the block edge; interior left as
# open courtyard.  Small blocks (≤ 2·depth) fill solid.  stories = base (+1 by p).
func _fill_perimeter(x0: int, y0: int, x1: int, y1: int,
		depth: int, base_story: int, two_p: float) -> void:
	for y in range(y0, y1 + 1):
		for x in range(x0, x1 + 1):
			var edge: int = mini(mini(x - x0, x1 - x), mini(y - y0, y1 - y))
			if edge >= depth:
				continue   # interior courtyard
			_stamp_block_building(x, y, base_story, two_p)


# Detached houses spaced along the block's outer ring; interior stays lawn (open).
func _fill_suburban_block(x0: int, y0: int, x1: int, y1: int) -> void:
	var hp: float = float(P["sub_house_p"])
	# Walk the four edges, placing 1–2-tile houses with a yard gap between them.
	_house_run(x0, y0, 1, 0, x1 - x0 + 1, hp)   # top edge → east
	_house_run(x0, y1, 1, 0, x1 - x0 + 1, hp)   # bottom edge → east
	_house_run(x0, y0, 0, 1, y1 - y0 + 1, hp)   # left edge → south
	_house_run(x1, y0, 0, 1, y1 - y0 + 1, hp)   # right edge → south


func _house_run(sx: int, sy: int, ax: int, ay: int, length: int, hp: float) -> void:
	var pos: int = 0
	while pos < length:
		if randf() > hp:
			pos += 1
			continue
		var hw: int = randi_range(1, 2)
		for k in range(hw):
			_stamp_block_building(sx + (pos + k) * ax, sy + (pos + k) * ay, 1, 0.10)
		pos += hw + 1   # advance past the house plus a one-tile yard gap


# Stamp a building tile only on developed, open, non-installation ground.
func _stamp_block_building(x: int, y: int, base_story: int, two_p: float) -> void:
	if x < 0 or x >= _w or y < 0 or y >= _h: return
	if not _developed[y][x] or _protected[y][x]: return
	var t := _world[y][x] as Tile
	if t.terrain != "open": return   # never overwrite roads
	# Terrain-aware: don't build on steep ground — leave it as an open lot.
	if _slope(x, y) > float(P["max_build_slope"]): return
	t.terrain = "building"
	t.stories = base_story + (1 if randf() < two_p else 0)


func _buildings_installations() -> void:
	for ins_obj in _installs:
		var ins := ins_obj as Dictionary
		var r := ins["rect"] as Rect2i
		match String(ins["kind"]):
			"industrial": _build_industrial(r)
			"outpost":    _build_outpost(r)
			_:            _build_military(r)


# Small fenced enemy outpost — perimeter fence with a gate, a guard building or
# two inside, and a watchtower in one corner.
func _build_outpost(r: Rect2i) -> void:
	var lo_x := r.position.x; var hi_x := r.end.x - 1
	var lo_y := r.position.y; var hi_y := r.end.y - 1
	var gate := _nearest_install_gate(r)
	for x in range(lo_x, hi_x + 1):
		_fence_unless_gate(x, lo_y, gate); _fence_unless_gate(x, hi_y, gate)
	for y in range(lo_y + 1, hi_y):
		_fence_unless_gate(lo_x, y, gate); _fence_unless_gate(hi_x, y, gate)
	# One watchtower corner.
	(_world[lo_y][lo_x] as Tile).terrain = "watchtower"
	# A guard building (barracks) inside, sized to the outpost.
	var iw: int = hi_x - lo_x - 1
	var ih: int = hi_y - lo_y - 1
	if iw >= 2 and ih >= 2:
		_fill_if(r, lo_x + 1, lo_y + 1, mini(iw, 3), mini(ih, 2), "barracks")
	if iw >= 4 and ih >= 4:
		_fill_if(r, hi_x - 2, hi_y - 2, 2, 1, "armory")


func _build_military(r: Rect2i) -> void:
	var lo_x := r.position.x; var hi_x := r.end.x - 1
	var lo_y := r.position.y; var hi_y := r.end.y - 1
	var gate := _nearest_install_gate(r)
	# Fence perimeter (skip the gate tile), watchtowers at corners.
	for x in range(lo_x, hi_x + 1):
		_fence_unless_gate(x, lo_y, gate); _fence_unless_gate(x, hi_y, gate)
	for y in range(lo_y + 1, hi_y):
		_fence_unless_gate(lo_x, y, gate); _fence_unless_gate(hi_x, y, gate)
	for c in [Vector2i(lo_x,lo_y),Vector2i(hi_x,lo_y),Vector2i(lo_x,hi_y),Vector2i(hi_x,hi_y)]:
		(_world[c.y][c.x] as Tile).terrain = "watchtower"
	# Spine roads + barracks rows + motor pool.
	var mx := (lo_x + hi_x) / 2; var my := (lo_y + hi_y) / 2
	for y in range(lo_y + 1, hi_y):
		if (_world[y][mx] as Tile).terrain == "concrete": (_world[y][mx] as Tile).terrain = "road"
	for x in range(lo_x + 1, hi_x):
		if (_world[my][x] as Tile).terrain == "concrete": (_world[my][x] as Tile).terrain = "road"
	_fill_if(r, lo_x + 2, lo_y + 2, 3, 5, "barracks")
	_fill_if(r, lo_x + 2, my + 2, 4, 3, "container")
	_fill_if(r, mx + 3, lo_y + 2, 3, 5, "barracks")


func _build_industrial(r: Rect2i) -> void:
	var lo_x := r.position.x; var hi_x := r.end.x - 1
	var lo_y := r.position.y; var hi_y := r.end.y - 1
	# Border road ring.
	for x in range(lo_x, hi_x + 1):
		(_world[lo_y][x] as Tile).terrain = "road"; (_world[hi_y][x] as Tile).terrain = "road"
	for y in range(lo_y, hi_y + 1):
		(_world[y][lo_x] as Tile).terrain = "road"; (_world[y][hi_x] as Tile).terrain = "road"
	# Loading lane through the middle.
	var my := (lo_y + hi_y) / 2
	for x in range(lo_x + 1, hi_x):
		(_world[my][x] as Tile).terrain = "road"
	# Warehouses on a step grid inside.
	var placed := 0
	for gy in range(lo_y + 2, hi_y - 3, 5):
		for gx in range(lo_x + 2, hi_x - 4, 6):
			if placed >= 12: break
			if randf() < 0.30:
				_fill_if(r, gx, gy, 2, 2, "container")
			elif _can_place(gx, gy, 4, 3, Z_INDUSTRIAL):
				_fill_rect(gx, gy, 4, 3, "warehouse"); placed += 1


func _buildings_rural() -> void:
	var u_sub: float = float(P["u_suburban"])
	var target: int = int(float(_w * _h) / float(P["farm_div"]))
	var placed: int = 0
	for _a in range(target * 16):
		if placed >= target: break
		var rx: int = randi_range(4, _w - 7)
		var ry: int = randi_range(4, _h - 7)
		if _zones[ry][rx] != Z_RURAL or _protected[ry][rx]: continue
		# Density gradient — houses concentrate near the developed edge and thin
		# out toward the map border (real farmland country).
		var u_norm: float = clampf(_density[ry][rx] / u_sub, 0.0, 1.0)
		if randf() > lerpf(0.12, 1.0, u_norm):
			continue
		var fw: int = randi_range(1, 3); var fh: int = randi_range(1, 2)
		if _can_place(rx, ry, fw, fh, Z_RURAL):
			_fill_rect(rx, ry, fw, fh, "building"); placed += 1
			if randf() < 0.4 and _can_place(rx + fw + 1, ry, 2, 2, Z_RURAL):
				_fill_rect(rx + fw + 1, ry, 2, 2, "warehouse")


# =============================================================================
# Phase 4 — Props
# =============================================================================

func _props_fields() -> void:
	var u_fr: float = float(P["u_fringe"])
	var n: int = int(float(_w * _h) / float(P["crop_div"]))
	for _i in range(n):
		var fx: int = randi_range(3, _w - 14); var fy: int = randi_range(3, _h - 14)
		if _zones[fy][fx] != Z_RURAL or _protected[fy][fx]: continue
		# Real farmland sits in the DEEP rural band (low density) — big fields.
		if _density[fy][fx] > u_fr and randf() < 0.6:
			continue
		var fw: int = randi_range(7, 14); var fh: int = randi_range(6, 12)
		for dy in range(fh):
			for dx in range(fw):
				var tx := fx + dx; var ty := fy + dy
				if _in_bounds(tx, ty, _world) and _zones[ty][tx] == Z_RURAL \
						and not _protected[ty][tx] \
						and (_world[ty][tx] as Tile).terrain == "open" \
						and randf() < 0.85:
					(_world[ty][tx] as Tile).terrain = "field"


func _props_forests() -> void:
	var u_fr: float = float(P["u_fringe"])
	var n: int = int(float(_w * _h) / float(P["copse_div"]))
	for _i in range(n):
		var cx: int = randi_range(4, _w - 5); var cy: int = randi_range(4, _h - 5)
		if _zones[cy][cx] != Z_RURAL or _protected[cy][cx]: continue
		# Dense forest belongs at the map edge (deep rural, low density) — larger
		# copses out there, sparse small ones nearer the suburbs.
		var deep: bool = _density[cy][cx] < u_fr
		if not deep and randf() < 0.5:
			continue
		var radius: int = randi_range(3, 7) if deep else randi_range(2, 4)
		var r2 := radius * radius
		for dy in range(-radius, radius + 1):
			for dx in range(-radius, radius + 1):
				if dx*dx + dy*dy > r2: continue
				var tx := cx + dx; var ty := cy + dy
				if not _in_bounds(tx, ty, _world): continue
				if _zones[ty][tx] != Z_RURAL or _protected[ty][tx]: continue
				var t := _world[ty][tx] as Tile
				if t.terrain not in ["open", "field"]: continue
				if randf() < lerpf(0.85, 0.25, sqrt(float(dx*dx+dy*dy))/float(radius)):
					t.terrain = "forest"


# Light street trees on open tiles bordering roads in suburb/urban.
func _props_street_trees() -> void:
	for y in range(1, _h - 1):
		for x in range(1, _w - 1):
			var z: int = _zones[y][x]
			if z != Z_SUBURBAN and z != Z_URBAN: continue
			if _protected[y][x]: continue
			var t := _world[y][x] as Tile
			if t.terrain != "open": continue
			if randf() > (0.08 if z == Z_URBAN else 0.12): continue
			if _dist_to_road(x, y, 1) == 1:
				t.terrain = "forest"


# =============================================================================
# Helpers
# =============================================================================

func _in_zone(x: int, y: int, zone: int) -> bool:
	return x >= 0 and x < _w and y >= 0 and y < _h and _zones[y][x] == zone


# Chebyshev distance to nearest road tile, capped at `cap` (0 = this tile is road).
func _dist_to_road(x: int, y: int, cap: int) -> int:
	if (_world[y][x] as Tile).terrain == "road": return 0
	for r in range(1, cap + 1):
		for dy in range(-r, r + 1):
			for dx in range(-r, r + 1):
				if maxi(abs(dx), abs(dy)) != r: continue
				var nx := x + dx; var ny := y + dy
				if nx < 0 or nx >= _w or ny < 0 or ny >= _h: continue
				if (_world[ny][nx] as Tile).terrain == "road": return r
	return cap + 1


func _fence_unless_gate(x: int, y: int, gate: Vector2i) -> void:
	if Vector2i(x, y) == gate: return
	if _in_bounds(x, y, _world):
		(_world[y][x] as Tile).terrain = "fence"


func _nearest_install_gate(r: Rect2i) -> Vector2i:
	for ins_obj in _installs:
		var ins := ins_obj as Dictionary
		if (ins["rect"] as Rect2i) == r:
			return ins["gate"] as Vector2i
	return Vector2i(-1, -1)


func _fill_if(r: Rect2i, bx: int, by_: int, bw: int, bh: int, terrain: String) -> void:
	if bx + bw > r.end.x - 1 or by_ + bh > r.end.y - 1: return
	_fill_rect(bx, by_, bw, bh, terrain)


func _can_place(bx: int, by_: int, bw: int, bh: int, zone: int) -> bool:
	for dy in range(-1, bh + 1):
		for dx in range(-1, bw + 1):
			var tx := bx + dx; var ty := by_ + dy
			if not _in_bounds(tx, ty, _world): return false
			if _zones[ty][tx] != zone: return false
			if not STAMPABLE.has((_world[ty][tx] as Tile).terrain): return false
	return true


func _fill_rect(bx: int, by_: int, bw: int, bh: int, terrain: String) -> void:
	for dy in range(bh):
		for dx in range(bw):
			if _in_bounds(bx + dx, by_ + dy, _world):
				(_world[by_ + dy][bx + dx] as Tile).terrain = terrain


# ---- Terrain awareness -------------------------------------------------------

func _height_m(x: int, y: int) -> float:
	return (_world[y][x] as Tile).height * Constants.HILL_SCALE


# Max absolute height difference (metres) between a tile and its 4 neighbours.
func _slope(x: int, y: int) -> float:
	var h: float = _height_m(x, y)
	var s: float = 0.0
	for d in [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]:
		var nx: int = x + d.x; var ny: int = y + d.y
		if nx >= 0 and nx < _w and ny >= 0 and ny < _h:
			s = maxf(s, absf(_height_m(nx, ny) - h))
	return s


# True if the height range across a w×h patch is within `tol` metres.
func _is_flat_patch(x: int, y: int, w: int, h: int, tol: float) -> bool:
	var mn: float = INF; var mx: float = -INF
	for dy in range(h):
		for dx in range(w):
			var tx: int = x + dx; var ty: int = y + dy
			if tx < 0 or tx >= _w or ty < 0 or ty >= _h:
				return false
			var hh: float = _height_m(tx, ty)
			mn = minf(mn, hh); mx = maxf(mx, hh)
	return (mx - mn) <= tol


# 1.0 = perfectly flat (ideal to build on) → 0.0 at slope_ref metres of slope.
func _buildability(x: int, y: int) -> float:
	return clampf(1.0 - _slope(x, y) / maxf(float(P["slope_ref"]), 0.001), 0.0, 1.0)


func _zone_bounds(zone: int) -> Rect2i:
	var mn_x := _w; var mn_y := _h; var mx_x := 0; var mx_y := 0
	var found := false
	for y in range(_h):
		for x in range(_w):
			if _zones[y][x] == zone:
				mn_x = mini(mn_x, x); mn_y = mini(mn_y, y)
				mx_x = maxi(mx_x, x); mx_y = maxi(mx_y, y); found = true
	if not found: return Rect2i(0, 0, 0, 0)
	return Rect2i(mn_x, mn_y, mx_x - mn_x + 1, mx_y - mn_y + 1)
