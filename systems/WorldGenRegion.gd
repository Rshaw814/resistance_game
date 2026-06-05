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

	# Minor street grids (Phase 3) — per-zone spacing so downtown reads tighter
	# than the suburbs, with a different offset so the two grids don't align.
	"minor_urban_spacing":    5,
	"minor_suburban_spacing": 9,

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

	# Roads first — everything connects to them.  Hierarchy: minor grid, then the
	# major avenue skeleton overlaid on top (overwrites road on the skeleton),
	# then connectors and rural lanes that tie into it.
	_roads_minor()
	_roads_major()
	_roads_installation_connectors()
	_roads_rural_lanes()
	_roads_alleys()   # bisect large blocks with 1-tile service lanes
	_place_markets()  # crowd-gathering plazas (high foot traffic)
	_place_parks_and_bars()   # green recreation + nightlife

	# Civic landmarks claim whole blocks BEFORE normal block fill, so they're
	# never overwritten (their terrain isn't "open", so block fill skips it).
	_place_civic_buildings()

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

	# Populate GameWorld's district index (downtown / midtown / suburb / etc.).
	_build_districts()
	return _world


# Per-zone district index written into GameWorld (id grid + districts list).
func _build_districts() -> void:
	var type_to_id: Dictionary = {}
	var dlist: Array = []
	var sums: Dictionary = {}   # type -> [sumx, sumy, count]
	var grid: Array = []
	for y in range(_h):
		var row: Array = []
		for x in range(_w):
			var ty: String = _district_type(x, y)
			if not type_to_id.has(ty):
				type_to_id[ty] = dlist.size()
				dlist.append({"id": dlist.size(), "type": ty,
					"centroid": Vector2i.ZERO, "name": ""})
				sums[ty] = [0, 0, 0]
			row.append(int(type_to_id[ty]))
			var s: Array = sums[ty]
			s[0] += x; s[1] += y; s[2] += 1
		grid.append(row)
	for ty in sums:
		var s: Array = sums[ty]
		(dlist[int(type_to_id[ty])] as Dictionary)["centroid"] = \
			Vector2i(s[0] / maxi(s[2], 1), s[1] / maxi(s[2], 1))
	GameWorld.district_grid = grid
	GameWorld.districts      = dlist


func _district_type(x: int, y: int) -> String:
	match _zones[y][x]:
		Z_URBAN:
			return "downtown" if _devlevel[y][x] >= float(P["downtown_level"]) else "midtown"
		Z_SUBURBAN:   return "suburb"
		Z_INDUSTRIAL: return "industrial"
		Z_MILITARY:   return "compound"
		_:            return "rural"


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
	GameWorld.city_center = _city   # expose for player spawn placement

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

# Minor street grids — a TIGHT grid in the urban core and a LOOSER, offset grid
# in the suburbs.  Painted on developed open ground; never over avenues (majors)
# or installations, so local streets naturally meet the arterial skeleton.
func _roads_minor() -> void:
	_arterials = []   # connectors fall back to routing toward the city centre
	if _developed.is_empty():
		return
	var sp_u: int = int(P["minor_urban_spacing"])
	var sp_s: int = int(P["minor_suburban_spacing"])
	# Different anchors so the two grids don't line up at the urban/suburban seam.
	var oxu: int = _city.x % sp_u
	var oyu: int = _city.y % sp_u
	var oxs: int = (_city.x + sp_s / 2) % sp_s
	var oys: int = (_city.y + sp_s / 2) % sp_s

	for y in range(_h):
		for x in range(_w):
			if not _developed[y][x] or _protected[y][x]:
				continue
			var t := _world[y][x] as Tile
			if t.terrain != "open":
				continue   # never overwrite avenues, existing roads, etc.
			var on_grid := false
			match _zones[y][x]:
				Z_URBAN:
					on_grid = (x - oxu) % sp_u == 0 or (y - oyu) % sp_u == 0
				Z_SUBURBAN:
					on_grid = (x - oxs) % sp_s == 0 or (y - oys) % sp_s == 0
			if on_grid:
				t.terrain = "road"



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


# Market plazas — open "market" terrain in the developed core where civilians
# gather, creating natural crowd cover.  Centres stored in GameWorld.markets.
func _place_markets() -> void:
	var count: int = randi_range(2, 3)
	var sz: int = 6
	var placed: int = 0
	for _a in range(600):
		if placed >= count:
			break
		var mx: int = randi_range(6, _w - sz - 4)
		var my: int = randi_range(6, _h - sz - 4)
		if _try_market(mx, my, sz):
			placed += 1
	# Guarantee at least one market: spiral out from the city centre.
	if placed == 0:
		for r in range(0, maxi(_w, _h), 4):
			var done := false
			for ang in range(0, 360, 30):
				var mx: int = _city.x + int(cos(deg_to_rad(ang)) * r) - sz / 2
				var my: int = _city.y + int(sin(deg_to_rad(ang)) * r) - sz / 2
				if _try_market(mx, my, sz, true):
					done = true; break
			if done:
				break


# Try to stamp a market plaza at (mx,my). `force` skips the flat/density checks.
func _try_market(mx: int, my: int, sz: int, force: bool = false) -> bool:
	if mx < 2 or my < 2 or mx + sz >= _w - 2 or my + sz >= _h - 2:
		return false
	var cx: int = mx + sz / 2
	var cy: int = my + sz / 2
	if not force:
		if _zones[cy][cx] != Z_URBAN and _zones[cy][cx] != Z_SUBURBAN:
			return false
		if _devlevel[cy][cx] < 0.25:
			return false
		if not _is_flat_patch(mx, my, sz, sz, float(P["install_flat_tol"]) + 1.5):
			return false
	# Need a substantial open plaza (roads/alleys may cross it — that's fine).
	var open_n: int = 0
	for dy in range(sz):
		for dx in range(sz):
			if _protected[my + dy][mx + dx]:
				return false
			if (_world[my + dy][mx + dx] as Tile).terrain == "open":
				open_n += 1
	if open_n < int(sz * sz * 0.5):
		return false
	# Keep markets apart.
	for m_obj in GameWorld.markets:
		var m: Vector2i = m_obj
		if abs(m.x - cx) + abs(m.y - cy) < 22:
			return false
	for dy in range(sz):
		for dx in range(sz):
			var t := _world[my + dy][mx + dx] as Tile
			if t.terrain == "open":   # preserve roads/avenues running through
				t.terrain = "market"
	GameWorld.markets.append(Vector2i(cx, cy))
	return true


# Parks (large open green plazas, daytime recreation) + bars (small nightlife
# buildings).  Recorded in GameWorld.parks / GameWorld.bars for civilian AI.
func _place_parks_and_bars() -> void:
	# Parks — open green areas (plaza-style stamp of "park").
	var pcount: int = randi_range(2, 3)
	var psz: int = 7
	var pp: int = 0
	for _a in range(500):
		if pp >= pcount: break
		var mx: int = randi_range(6, _w - psz - 4)
		var my: int = randi_range(6, _h - psz - 4)
		if _try_plaza(mx, my, psz, "park", GameWorld.parks, 24, 0.12):
			pp += 1

	# Bars — small buildings on open ground.
	var bcount: int = randi_range(2, 4)
	var bsz: int = 3
	var bp: int = 0
	for _a in range(500):
		if bp >= bcount: break
		var mx: int = randi_range(6, _w - bsz - 4)
		var my: int = randi_range(6, _h - bsz - 4)
		var cx: int = mx + bsz / 2
		var cy: int = my + bsz / 2
		if _zones[cy][cx] != Z_URBAN and _zones[cy][cx] != Z_SUBURBAN: continue
		if _devlevel[cy][cx] < 0.2: continue
		var ok := true
		for dy in range(bsz):
			for dx in range(bsz):
				if _protected[my + dy][mx + dx] or (_world[my + dy][mx + dx] as Tile).terrain != "open":
					ok = false; break
			if not ok: break
		if not ok: continue
		var too_close := false
		for b_obj in GameWorld.bars:
			var b: Vector2i = b_obj
			if abs(b.x - cx) + abs(b.y - cy) < 16: too_close = true; break
		if too_close: continue
		_fill_rect(mx, my, bsz, bsz, "bar")
		# access tile just south of the footprint
		GameWorld.bars.append(Vector2i(cx, my + bsz))
		bp += 1


# Generic plaza stamp (open terrain) used for markets and parks.
func _try_plaza(mx: int, my: int, sz: int, terrain: String, out_list: Array,
		sep: int, min_devlevel: float) -> bool:
	if mx < 2 or my < 2 or mx + sz >= _w - 2 or my + sz >= _h - 2:
		return false
	var cx: int = mx + sz / 2
	var cy: int = my + sz / 2
	if _zones[cy][cx] != Z_URBAN and _zones[cy][cx] != Z_SUBURBAN:
		return false
	if _devlevel[cy][cx] < min_devlevel:
		return false
	if not _is_flat_patch(mx, my, sz, sz, float(P["install_flat_tol"]) + 1.5):
		return false
	var open_n: int = 0
	for dy in range(sz):
		for dx in range(sz):
			if _protected[my + dy][mx + dx]:
				return false
			if (_world[my + dy][mx + dx] as Tile).terrain == "open":
				open_n += 1
	if open_n < int(sz * sz * 0.5):
		return false
	for m_obj in out_list:
		var m: Vector2i = m_obj
		if abs(m.x - cx) + abs(m.y - cy) < sep:
			return false
	for dy in range(sz):
		for dx in range(sz):
			var t := _world[my + dy][mx + dx] as Tile
			if t.terrain == "open":
				t.terrain = terrain
	out_list.append(Vector2i(cx, cy))
	return true


# Service alleys — bisect each large block with a 1-tile through-lane connecting
# opposite streets.  Runs after roads, before buildings, so block fill splits
# around the alley (and buildings gain alley frontage).
const ALLEY_MIN_BLOCK: int = 8   # min block dimension that earns an alley

func _roads_alleys() -> void:
	for blk in _flood_blocks():
		var tiles := blk["tiles"] as Array
		var mnx := _w; var mny := _h; var mxx := 0; var mxy := 0
		for p_obj in tiles:
			var p := p_obj as Vector2i
			mnx = mini(mnx, p.x); mny = mini(mny, p.y)
			mxx = maxi(mxx, p.x); mxy = maxi(mxy, p.y)
		var bw: int = mxx - mnx + 1
		var bh: int = mxy - mny + 1
		if maxi(bw, bh) < ALLEY_MIN_BLOCK:
			continue
		var tset := blk["set"] as Dictionary
		var c := blk["centroid"] as Vector2i
		# Carve along the longer axis through the centroid.
		if bw >= bh:
			for x in range(mnx, mxx + 1):
				var q := Vector2i(x, c.y)
				if tset.has(q):
					(_world[q.y][q.x] as Tile).terrain = "alley"
		else:
			for y in range(mny, mxy + 1):
				var q := Vector2i(c.x, y)
				if tset.has(q):
					(_world[q.y][q.x] as Tile).terrain = "alley"


# Bresenham-ish line.  `stop_on_road` ends the line when it meets existing road.
# Real roads (`terrain=="road"`) never overwrite installation interiors.
# =============================================================================
# Major roads (avenues) — the primary skeleton, slope-routed, 2 tiles wide.
# Built AFTER the minor grid so avenues overwrite road on the skeleton lines.
# =============================================================================

const AVENUE_W: int = 2

func _roads_major() -> void:
	# Ring road around the urban core.  Core radius ≈ where the density field
	# drops below the urban threshold (no rectangle exists in the radial model).
	var reach: float = minf(_w, _h) * 0.5 * float(P["city_reach_frac"])
	var core_r: int  = int(reach * (1.0 - float(P["u_urban"]))) + 3
	var ring := Rect2i(_city.x - core_r, _city.y - core_r, core_r * 2, core_r * 2)
	ring = ring.intersection(Rect2i(1, 1, _w - 2, _h - 2))
	if ring.size.x > 4 and ring.size.y > 4:
		_avenue_ring(ring)
	# Radials from the city centre to the four map edges (slope-aware).
	_draw_avenue(_city, Vector2i(_city.x, 0))
	_draw_avenue(_city, Vector2i(_city.x, _h - 1))
	_draw_avenue(_city, Vector2i(0, _city.y))
	_draw_avenue(_city, Vector2i(_w - 1, _city.y))
	# Spurs from each installation gate to the network.
	for ins_obj in _installs:
		_draw_avenue((ins_obj as Dictionary)["gate"], _city, true)


# Stamp a `width`×`width` patch of avenue (overlapping patches form a wide road).
func _stamp_avenue(x: int, y: int) -> void:
	for dy in range(AVENUE_W):
		for dx in range(AVENUE_W):
			var tx: int = x + dx; var ty: int = y + dy
			if tx < 0 or tx >= _w or ty < 0 or ty >= _h:
				continue
			if _protected[ty][tx]:
				continue   # never carve through installation interiors
			(_world[ty][tx] as Tile).terrain = "avenue"


# Avenue along the four edges of a rectangle.
func _avenue_ring(r: Rect2i) -> void:
	for x in range(r.position.x, r.end.x):
		_stamp_avenue(x, r.position.y); _stamp_avenue(x, r.end.y - 1)
	for y in range(r.position.y, r.end.y):
		_stamp_avenue(r.position.x, y); _stamp_avenue(r.end.x - 1, y)


# Slope-aware avenue from a to b: steps toward b, but detours to the gentler
# axis when the direct step is significantly steeper.
func _draw_avenue(a: Vector2i, b: Vector2i, stop_on_road: bool = false) -> void:
	var x: int = a.x; var y: int = a.y
	var guard: int = 0
	while (x != b.x or y != b.y) and guard < _w + _h:
		guard += 1
		if stop_on_road and guard > 3:
			var here := _world[y][x] as Tile
			if here.terrain in ["road", "avenue"]:
				return
		_stamp_avenue(x, y)
		var dx: int = signi(b.x - x)
		var dy: int = signi(b.y - y)
		var primary_x: bool = abs(b.x - x) >= abs(b.y - y)
		var nx: int = x + (dx if primary_x else 0)
		var ny: int = y + (0 if primary_x else dy)
		# If both axes are open, prefer the gentler-slope neighbour.
		if dx != 0 and dy != 0:
			var ax: int = x + (0 if primary_x else dx)
			var ay: int = y + (dy if primary_x else 0)
			if _slope(nx, ny) > _slope(ax, ay) + 0.4:
				nx = ax; ny = ay
		x = clampi(nx, 0, _w - 1)
		y = clampi(ny, 0, _h - 1)
	_stamp_avenue(b.x, b.y)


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
				if stop_on_road and t.terrain in ["road", "avenue"]:
					return
				# dirt only paints rural ground; road can cross most ground
				if terrain == "dirt":
					if t.terrain in ["open", "field", "forest"]:
						t.terrain = "dirt"
				elif t.terrain != "avenue":      # never downgrade a major road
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
const _BDIRS: Array = [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]

# Phase 3/4 — blocks are flood-fill components of connected open developed
# ground bounded by roads/avenues.  Each is filled by its devlevel + shape.
func _buildings_blocks() -> void:
	for blk in _flood_blocks():
		_fill_component(blk)


# Connected "open" developed (non-installation) tiles → block components.
# Each: {tiles: Array[Vector2i], set: Dictionary, centroid: Vector2i}.
func _flood_blocks() -> Array:
	var blocks: Array = []
	var seen: Array = []
	for y in range(_h):
		var row: Array = []
		for _x in range(_w): row.append(false)
		seen.append(row)
	for y in range(_h):
		for x in range(_w):
			if seen[y][x] or not _developed[y][x] or _protected[y][x]:
				continue
			if (_world[y][x] as Tile).terrain != "open":
				continue
			var tiles: Array = []
			var tset: Dictionary = {}
			var sx := 0; var sy := 0
			var stack: Array = [Vector2i(x, y)]
			while not stack.is_empty():
				var p := stack.pop_back() as Vector2i
				if p.x < 0 or p.x >= _w or p.y < 0 or p.y >= _h: continue
				if seen[p.y][p.x]: continue
				if not _developed[p.y][p.x] or _protected[p.y][p.x]: continue
				if (_world[p.y][p.x] as Tile).terrain != "open": continue
				seen[p.y][p.x] = true
				tiles.append(p); tset[p] = true; sx += p.x; sy += p.y
				stack.append(Vector2i(p.x+1,p.y)); stack.append(Vector2i(p.x-1,p.y))
				stack.append(Vector2i(p.x,p.y+1)); stack.append(Vector2i(p.x,p.y-1))
			if tiles.size() >= 2:
				blocks.append({"tiles": tiles, "set": tset,
					"centroid": Vector2i(sx / tiles.size(), sy / tiles.size())})
	return blocks


func _fill_component(blk: Dictionary) -> void:
	var c := blk["centroid"] as Vector2i
	var lvl: float = _devlevel[c.y][c.x]
	if lvl >= float(P["downtown_level"]):
		_fill_comp_perimeter(blk, int(P["downtown_depth"]), 2, float(P["downtown_two_story_p"]))
	elif lvl >= float(P["mid_level"]):
		_fill_comp_perimeter(blk, int(P["mid_depth"]), 1, float(P["mid_two_story_p"]))
	else:
		_fill_comp_suburban(blk)


# Perimeter buildings (within `depth` of the block edge) + interior courtyard,
# then a punched doorway so the courtyard connects to the street.
func _fill_comp_perimeter(blk: Dictionary, depth: int, base_story: int, two_p: float) -> void:
	var tset := blk["set"] as Dictionary
	for p_obj in blk["tiles"]:
		var p := p_obj as Vector2i
		if _is_perimeter(p, tset, depth):
			_stamp_block_building(p.x, p.y, base_story, two_p)
	_punch_doorway(blk, depth)


# True if any tile within Chebyshev `depth` lies outside the block (road/edge).
func _is_perimeter(p: Vector2i, tset: Dictionary, depth: int) -> bool:
	for dy in range(-depth, depth + 1):
		for dx in range(-depth, depth + 1):
			if not tset.has(Vector2i(p.x + dx, p.y + dy)):
				return true
	return false


# Clear a straight passage from a road-fronting edge tile inward so the interior
# courtyard isn't sealed.
func _punch_doorway(blk: Dictionary, depth: int) -> void:
	var tset := blk["set"] as Dictionary
	for p_obj in blk["tiles"]:
		var p := p_obj as Vector2i
		for d in _BDIRS:
			var n: Vector2i = p + (d as Vector2i)
			if n.x < 0 or n.x >= _w or n.y < 0 or n.y >= _h: continue
			var nt: String = (_world[n.y][n.x] as Tile).terrain
			if nt == "road" or nt == "avenue":
				var inward: Vector2i = -(d as Vector2i)
				for k in range(depth + 1):
					var q: Vector2i = p + inward * k
					if tset.has(q):
						(_world[q.y][q.x] as Tile).terrain = "open"
				return


# Detached houses on block tiles fronting a road, with yard gaps (probability +
# skip-if-neighbour-built keeps them spaced).
func _fill_comp_suburban(blk: Dictionary) -> void:
	var hp: float = float(P["sub_house_p"])
	for p_obj in blk["tiles"]:
		var p := p_obj as Vector2i
		var fronts := false
		for d in _BDIRS:
			var n: Vector2i = p + (d as Vector2i)
			if n.x >= 0 and n.x < _w and n.y >= 0 and n.y < _h:
				var nt: String = (_world[n.y][n.x] as Tile).terrain
				if nt == "road" or nt == "avenue":
					fronts = true; break
		if not fronts:
			continue
		# Yard gap: skip if an orthogonal neighbour is already a house.
		var crowded := false
		for d in _BDIRS:
			var n2: Vector2i = p + (d as Vector2i)
			if n2.x >= 0 and n2.x < _w and n2.y >= 0 and n2.y < _h \
					and (_world[n2.y][n2.x] as Tile).terrain == "building":
				crowded = true; break
		if not crowded and randf() < hp:
			_stamp_block_building(p.x, p.y, 1, 0.10)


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


# ---- Civic buildings ---------------------------------------------------------

# Place neutral civic landmarks across the developed area (and rural churches).
# Each claims a footprint within a suitable grid block (by devlevel) and is
# spread out via a minimum-separation rule.
func _place_civic_buildings() -> void:
	var blocks := _collect_blocks()
	blocks.shuffle()
	var centers: Array = []   # placed civic centres (Vector2i) for separation

	# Town hall — 1, downtown core, prefer the most central/dense block.
	_place_civic_block(blocks, "town_hall", 4, 4, 0.55, 1.0, centers, 0, true)
	# Police station — 1, midtown.
	_place_civic_block(blocks, "police", 3, 3, 0.28, 0.80, centers, 0, false)
	# Clinics — 1-2, residential.
	for _i in range(randi_range(1, 2)):
		_place_civic_block(blocks, "clinic", 3, 3, 0.05, 0.50, centers, 16, false)
	# Churches — 2-3, residential, well separated.
	for _i in range(randi_range(2, 3)):
		_place_civic_block(blocks, "church", 5, 6, 0.05, 0.55, centers, 26, false)
	# Rural churches — 1-2 standalone in the countryside.
	_place_rural_churches(randi_range(1, 2), centers)


# Interior rects of every developed grid block.
func _collect_blocks() -> Array:
	var rects: Array = []
	for blk in _flood_blocks():
		var mnx := _w; var mny := _h; var mxx := 0; var mxy := 0
		for p_obj in blk["tiles"]:
			var p := p_obj as Vector2i
			mnx = mini(mnx, p.x); mny = mini(mny, p.y)
			mxx = maxi(mxx, p.x); mxy = maxi(mxy, p.y)
		rects.append(Rect2i(mnx, mny, mxx - mnx + 1, mxy - mny + 1))
	return rects


# Find the best qualifying block for a civic building and stamp it.
func _place_civic_block(blocks: Array, kind: String, fw: int, fh: int,
		dl_min: float, dl_max: float, centers: Array, min_sep: int,
		prefer_downtown: bool) -> bool:
	var best: int        = -1
	var best_score: float = -INF
	for idx in range(blocks.size()):
		var r := blocks[idx] as Rect2i
		if r.size.x < fw or r.size.y < fh: continue
		var ccx: int = r.position.x + r.size.x / 2
		var ccy: int = r.position.y + r.size.y / 2
		var dl: float = _devlevel[ccy][ccx]
		if dl < dl_min or dl > dl_max: continue
		var bx: int = r.position.x + (r.size.x - fw) / 2
		var by_: int = r.position.y + (r.size.y - fh) / 2
		if not _is_flat_patch(bx, by_, fw, fh, float(P["install_flat_tol"])): continue
		var ok := true
		for c_obj in centers:
			var c := c_obj as Vector2i
			if abs(ccx - c.x) + abs(ccy - c.y) < min_sep: ok = false; break
		if not ok: continue
		var score: float = dl if prefer_downtown else randf()
		if score > best_score:
			best_score = score; best = idx
	if best < 0:
		return false
	var r := blocks[best] as Rect2i
	var bx: int = r.position.x + (r.size.x - fw) / 2
	var by_: int = r.position.y + (r.size.y - fh) / 2
	_stamp_civic(bx, by_, fw, fh, kind)
	var ctr := Vector2i(r.position.x + r.size.x / 2, r.position.y + r.size.y / 2)
	centers.append(ctr)
	if kind == "church":
		GameWorld.churches.append(Vector2i(bx + fw / 2, by_ + fh))   # access tile
	blocks.remove_at(best)
	return true


# Standalone rural churches on flat open/field ground.
func _place_rural_churches(count: int, centers: Array) -> void:
	var placed: int = 0
	for _a in range(count * 50):
		if placed >= count: break
		var rx: int = randi_range(5, _w - 8)
		var ry: int = randi_range(5, _h - 8)
		if _zones[ry][rx] != Z_RURAL or _protected[ry][rx]: continue
		if not _is_flat_patch(rx, ry, 5, 6, float(P["install_flat_tol"])): continue
		var ok := true
		for c_obj in centers:
			var c := c_obj as Vector2i
			if abs(rx - c.x) + abs(ry - c.y) < 24: ok = false; break
		if not ok: continue
		if not _civic_footprint_clear(rx, ry, 5, 6): continue
		_stamp_civic(rx, ry, 5, 6, "church")
		centers.append(Vector2i(rx + 2, ry + 3))
		GameWorld.churches.append(Vector2i(rx + 2, ry + 6))   # access tile
		placed += 1


# True if a footprint is entirely open/field rural ground (no roads/structures).
func _civic_footprint_clear(bx: int, by_: int, fw: int, fh: int) -> bool:
	for dy in range(fh):
		for dx in range(fw):
			var tx: int = bx + dx; var ty: int = by_ + dy
			if not _in_bounds(tx, ty, _world): return false
			if (_world[ty][tx] as Tile).terrain not in ["open", "field"]: return false
	return true


# Stamp civic terrain over a footprint, preserving roads.
func _stamp_civic(bx: int, by_: int, fw: int, fh: int, kind: String) -> void:
	for dy in range(fh):
		for dx in range(fw):
			var tx: int = bx + dx; var ty: int = by_ + dy
			if not _in_bounds(tx, ty, _world): continue
			var t := _world[ty][tx] as Tile
			if t.terrain in ["open", "field", "concrete"]:
				t.terrain = kind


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
