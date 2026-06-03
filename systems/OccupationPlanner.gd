extends Node

# OccupationPlanner — strategic site placement for the occupation layer.
#
# Called by GameWorld.generate() after the biome generator finishes terrain.
# Reads the world tile grid, scores candidate positions for each site type,
# stamps buildings, places guards, and populates GameWorld.buildings[].
#
# Each biome has a "palette" — an ordered list of sites to attempt placing.
# Sites early in the palette are more important; later ones are skipped if the
# map can't fit them.  The same overtake mission framework reads the resulting
# buildings[] regardless of which biome generated them.
#
# Site resistance effects (what the player gains by completing each objective):
#   command_center     — Seizing command post breaks occupation control
#   barracks           — Destroyed: occupation cannot call reinforcements
#   armory             — Sabotaged: guard weapon quality degrades
#   radio_tower        — Destroyed: guards lose cross-map intel sharing
#   fuel_depot         — Sabotaged: roving patrols are recalled permanently
#   grain_silo         — Captured: elevated overwatch denied; usable as resistance OP
#   power_station      — Sabotaged: guard belief decay accelerates (slower response)
#   motor_pool         — Destroyed: removes the roving patrol from the map
#   detention_facility — Liberated: frees operatives; boosts resistance cell morale
#   supply_cache       — Raided: guards can no longer resupply between engagements
#   watchtower_post    — Destroyed: removes perimeter overwatch; creates blind spot
#   checkpoint         — Cleared: opens a controlled movement corridor
#   safe_house         — Secured: resistance unlocks a hidden secondary objective


# =============================================================================
# Site definitions
# =============================================================================

# Each entry describes one occupiable site type.
#
#   bw / bh           footprint in tiles
#   terrain           tile type stamped into the footprint
#   stories           rendering hint (1 or 2)
#   obj_type          MissionObjective type string
#   required          whether the mission fails if this is left standing
#   reward / risk     AI objective scoring values
#   guards            number of PatrolAgents to assign
#   guard_group       PatrolAgent.guard_group value
#   guard_type        PatrolAgent.guard_type value
#   sandbags          stamp corner/door sandbags around the footprint
#   near_center       if true, site must be within CENTER_RADIUS tiles of map centre
#   min_cmd / max_cmd Manhattan-distance bounds from the command centre (0 = skip check)
#   weights           scoring metric multipliers (see _score_position)

const CENTER_RADIUS: int = 10   # max Manhattan distance for near_center sites

const SITES: Dictionary = {
	"command_center": {
		"bw": 5, "bh": 5, "terrain": "building", "stories": 2,
		"obj_type": "capture_command_center",
		"required": true, "reward": 10.0, "risk": 8.0,
		"guards": 6, "guard_group": "building", "guard_type": "perimeter",
		"sandbags": true, "near_center": true, "min_cmd": 0, "max_cmd": 0,
		"weights": {"road_adj": 0.8, "center_dist": -2.0, "start_dist": 0.8},
		"effect": "Seizing command post breaks occupation control of the region",
	},
	"barracks": {
		"bw": 3, "bh": 5, "terrain": "barracks", "stories": 1,
		"obj_type": "destroy_barracks",
		"required": false, "reward": 7.0, "risk": 5.0,
		"guards": 2, "guard_group": "building", "guard_type": "perimeter",
		"sandbags": true, "near_center": false, "min_cmd": 8, "max_cmd": 20,
		"weights": {"road_adj": 0.5, "separation": 0.8, "start_dist": 0.5, "center_dist": 0.3},
		"effect": "Destroy barracks — occupation cannot call reinforcements",
	},
	"armory": {
		"bw": 3, "bh": 3, "terrain": "armory", "stories": 1,
		"obj_type": "sabotage_armory",
		"required": false, "reward": 7.0, "risk": 5.0,
		"guards": 2, "guard_group": "building", "guard_type": "interior",
		"sandbags": true, "near_center": false, "min_cmd": 10, "max_cmd": 35,
		"weights": {"road_adj": -0.4, "separation": 1.0, "start_dist": 0.8, "center_dist": 0.5},
		"effect": "Sabotage armory — guard weapon quality degrades",
	},
	"radio_tower": {
		"bw": 1, "bh": 1, "terrain": "radio_mast", "stories": 1,
		"obj_type": "destroy_radio_tower",
		"required": false, "reward": 6.0, "risk": 3.0,
		"guards": 1, "guard_group": "building", "guard_type": "interior",
		"sandbags": false, "near_center": false, "min_cmd": 10, "max_cmd": 40,
		"weights": {"road_adj": 0.3, "separation": 1.2, "start_dist": 0.6, "perimeter": 0.8},
		"effect": "Destroy radio tower — guards lose cross-map intel sharing",
	},
	"fuel_depot": {
		"bw": 3, "bh": 2, "terrain": "container", "stories": 1,
		"obj_type": "sabotage_fuel_depot",
		"required": false, "reward": 5.0, "risk": 3.0,
		"guards": 1, "guard_group": "building", "guard_type": "interior",
		"sandbags": false, "near_center": false, "min_cmd": 8, "max_cmd": 35,
		"weights": {"road_adj": 0.6, "separation": 0.8, "start_dist": 0.4, "center_dist": 0.3},
		"effect": "Sabotage fuel depot — roving patrols are recalled permanently",
	},
	"grain_silo": {
		"bw": 1, "bh": 1, "terrain": "silo", "stories": 2,
		"obj_type": "capture_grain_silo",
		"required": false, "reward": 5.0, "risk": 2.0,
		"guards": 1, "guard_group": "building", "guard_type": "interior",
		"sandbags": false, "near_center": false, "min_cmd": 8, "max_cmd": 40,
		"weights": {"road_adj": -0.2, "separation": 1.0, "start_dist": 0.4, "perimeter": 0.5},
		"effect": "Capture grain silo — denies elevated overwatch; usable as resistance OP",
	},
	"power_station": {
		"bw": 3, "bh": 3, "terrain": "building", "stories": 1,
		"obj_type": "sabotage_power_station",
		"required": false, "reward": 6.0, "risk": 4.0,
		"guards": 2, "guard_group": "building", "guard_type": "perimeter",
		"sandbags": false, "near_center": false, "min_cmd": 10, "max_cmd": 35,
		"weights": {"road_adj": 0.5, "separation": 0.8, "start_dist": 0.5, "center_dist": 0.4},
		"effect": "Sabotage power station — guard belief decay accelerates",
	},
	"motor_pool": {
		"bw": 4, "bh": 3, "terrain": "container", "stories": 1,
		"obj_type": "destroy_motor_pool",
		"required": false, "reward": 5.0, "risk": 3.0,
		"guards": 1, "guard_group": "building", "guard_type": "interior",
		"sandbags": false, "near_center": false, "min_cmd": 8, "max_cmd": 30,
		"weights": {"road_adj": 0.9, "separation": 0.7, "start_dist": 0.4, "center_dist": 0.2},
		"effect": "Destroy motor pool — removes roving patrol from the map",
	},
	"detention_facility": {
		"bw": 4, "bh": 4, "terrain": "prison", "stories": 1,
		"obj_type": "liberate_detention_facility",
		"required": false, "reward": 7.0, "risk": 4.0,
		"guards": 3, "guard_group": "building", "guard_type": "perimeter",
		"sandbags": true, "near_center": false, "min_cmd": 12, "max_cmd": 35,
		"weights": {"road_adj": -0.3, "separation": 1.0, "start_dist": 0.8, "perimeter": 0.5},
		"effect": "Liberate detention facility — frees operatives and boosts cell morale",
	},
	"supply_cache": {
		"bw": 2, "bh": 2, "terrain": "armory", "stories": 1,
		"obj_type": "raid_supply_cache",
		"required": false, "reward": 4.0, "risk": 2.0,
		"guards": 1, "guard_group": "building", "guard_type": "interior",
		"sandbags": false, "near_center": false, "min_cmd": 8, "max_cmd": 40,
		"weights": {"road_adj": -0.5, "separation": 1.2, "start_dist": 0.3, "perimeter": 0.6},
		"effect": "Raid supply cache — guards can no longer resupply between engagements",
	},
	"watchtower_post": {
		"bw": 1, "bh": 1, "terrain": "watchtower", "stories": 1,
		"obj_type": "destroy_watchtower_post",
		"required": false, "reward": 4.0, "risk": 2.0,
		"guards": 1, "guard_group": "perimeter", "guard_type": "perimeter",
		"sandbags": false, "near_center": false, "min_cmd": 8, "max_cmd": 40,
		"weights": {"road_adj": 0.2, "separation": 1.0, "start_dist": 0.3, "perimeter": 1.5},
		"effect": "Destroy watchtower — removes overwatch and creates a perimeter blind spot",
	},
	"checkpoint": {
		"bw": 1, "bh": 2, "terrain": "sandbag", "stories": 1,
		"obj_type": "clear_checkpoint",
		"required": false, "reward": 4.0, "risk": 3.0,
		"guards": 2, "guard_group": "building", "guard_type": "interior",
		"sandbags": false, "near_center": false, "min_cmd": 5, "max_cmd": 40,
		"weights": {"road_adj": 2.0, "separation": 0.8, "start_dist": 0.4},
		"effect": "Clear checkpoint — opens a controlled movement corridor",
	},
	"safe_house": {
		"bw": 2, "bh": 1, "terrain": "building", "stories": 1,
		"obj_type": "secure_safe_house",
		"required": false, "reward": 3.0, "risk": 1.0,
		"guards": 0, "guard_group": "", "guard_type": "",
		"sandbags": false, "near_center": false, "min_cmd": 8, "max_cmd": 40,
		"weights": {"road_adj": 0.5, "separation": 1.0, "start_dist": 0.6},
		"effect": "Secure safe house — resistance unlocks a hidden secondary objective",
	},
}


# =============================================================================
# Biome palettes
# =============================================================================

# Each archetype lists sites in priority order.  The planner attempts them
# top-to-bottom; a site is skipped if no valid position is found.
const PALETTES: Dictionary = {
	"suburban": [
		"command_center", "barracks", "radio_tower",
		"checkpoint", "checkpoint", "detention_facility",
		"supply_cache", "safe_house",
	],
	"rural": [
		"command_center", "grain_silo", "fuel_depot",
		"radio_tower", "checkpoint", "supply_cache", "watchtower_post",
	],
	"industrial": [
		"command_center", "motor_pool", "fuel_depot",
		"power_station", "armory", "supply_cache", "radio_tower",
	],
	"military_camp": [
		"command_center", "barracks", "detention_facility",
		"armory", "motor_pool", "watchtower_post", "watchtower_post", "fuel_depot",
	],
	"urban": [
		"command_center", "checkpoint", "checkpoint", "checkpoint",
		"radio_tower", "detention_facility", "barracks",
		"supply_cache", "safe_house", "fuel_depot",
	],
	# Region uses urban palette — command post always lands in the urban core.
	"region": [
		"command_center", "checkpoint", "checkpoint", "checkpoint",
		"radio_tower", "detention_facility", "barracks",
		"armory", "supply_cache", "safe_house", "fuel_depot", "motor_pool",
	],
}

# Terrain types OccupationPlanner is allowed to overwrite.  Includes urban
# fabric (building/alley/road) so the occupation can commandeer a city block for
# its command post — essential on dense developed maps where open land is scarce.
const STAMPABLE: Dictionary = {
	"open": true, "field": true, "concrete": true, "forest": true,
	"building": true, "alley": true, "road": true, "avenue": true,
}

# Minimum Manhattan separation between any two placed site centres.
const MIN_SITE_SEP: int = 8


# =============================================================================
# State
# =============================================================================

var _placed_centers: Array  = []   # Array[Vector2i]
var _cmd_center:     Vector2i = Vector2i(-1, -1)
var _reachable:      Dictionary = {}   # player-start reachable tiles (connectivity gate)


# =============================================================================
# Entry point
# =============================================================================

func place(world: Array, out_patrols: Array, out_buildings: Array,
		archetype: String, w: int, h: int, reachable: Dictionary = {}) -> void:
	_placed_centers.clear()
	_cmd_center = Vector2i(-1, -1)
	_reachable  = reachable

	# Mission type is always "overtake" — the specific objectives are
	# determined by which sites get stamped this run.
	if GameWorld.mission_type_override != "":
		GameWorld.mission_type = GameWorld.mission_type_override
	else:
		GameWorld.mission_type = "overtake"

	var palette: Array = _build_run_palette(archetype)
	var next_bid: int  = 0

	for site_name in palette:
		var site: Dictionary = SITES.get(site_name, {}) as Dictionary
		if site.is_empty():
			continue

		var pos: Vector2i = _find_best_position(world, site_name, site, w, h)
		if pos == Vector2i(-1, -1):
			continue   # couldn't fit this site — skip

		var bw: int = int(site["bw"])
		var bh: int = int(site["bh"])

		_stamp_site(world, pos.x, pos.y, bw, bh, site)

		if bool(site["sandbags"]):
			_place_sandbags(world, pos.x, pos.y, bw, bh)

		var guard_count: int = int(site["guards"])
		if guard_count > 0:
			_place_guards(world, out_patrols, pos.x, pos.y, bw, bh,
				guard_count, String(site["guard_group"]), String(site["guard_type"]))

		var center := Vector2i(pos.x + bw / 2, pos.y + bh / 2)
		var access := Vector2i(pos.x + bw / 2, pos.y + bh)

		# Connectivity — if the access tile is walled off, carve a short corridor
		# to the reachable component instead of rejecting the site.
		_ensure_reachable(world, access)

		if site_name == "command_center":
			_register_command_center(pos.x, pos.y, bw, bh)

		out_buildings.append({
			"id":          next_bid,
			"type":        site_name,
			"center":      center,
			"access_tile": access,
			"bw":          bw,
			"bh":          bh,
			"effect":      String(site["effect"]),
		})

		_placed_centers.append(center)
		if site_name == "command_center":
			_cmd_center = center
		next_bid += 1


# =============================================================================
# Palette randomisation
# =============================================================================

# Build the per-run site list from the biome's palette.
#
# Rules:
#   • command_center always goes first (required anchor).
#   • Remaining secondary slots are shuffled.
#   • Each secondary has a 70 % base inclusion chance.
#   • Total secondaries capped at a random value in [2, 5] per run.
#
# Result: same biome can feel very different run-to-run — sometimes heavy on
# offensive targets (armory + motor_pool), sometimes intel-focused (radio +
# safe_house), sometimes bare-minimum (just command + 2 secondaries).
func _build_run_palette(archetype: String) -> Array:
	var base: Array    = PALETTES.get(archetype, PALETTES["suburban"])
	var result: Array  = []

	# Always include command_center first.
	if not base.is_empty() and base[0] == "command_center":
		result.append("command_center")

	# Shuffle the secondaries and select a random subset.
	var secondaries: Array = base.slice(1)
	secondaries.shuffle()
	var max_secondary: int = randi_range(2, 5)
	for site_name in secondaries:
		if result.size() - 1 >= max_secondary:
			break
		if randf() < 0.70:
			result.append(site_name)

	# Guarantee at least 2 secondaries if the palette has them.
	if result.size() < 3 and secondaries.size() >= 2:
		for site_name in secondaries:
			if not result.has(site_name):
				result.append(site_name)
			if result.size() >= 3:
				break

	return result


# =============================================================================
# Position finding
# =============================================================================

func _find_best_position(world: Array, site_name: String,
		site: Dictionary, w: int, h: int) -> Vector2i:
	var bw: int    = int(site["bw"])
	var bh: int    = int(site["bh"])
	var weights    = site["weights"] as Dictionary
	var best_pos   := Vector2i(-1, -1)
	var best_score: float = -INF

	# Sample on a 3-tile grid — dense enough to find good spots, fast enough
	# to run for every site in the palette without a noticeable hitch.
	for gy in range(2, h - bh - 2, 3):
		for gx in range(2, w - bw - 2, 3):
			if not _can_place(world, gx, gy, bw, bh, w, h, site_name, site):
				continue
			var score: float = _score_position(world, gx, gy, bw, bh, w, h, weights)
			if score > best_score:
				best_score = score
				best_pos   = Vector2i(gx, gy)

	return best_pos


func _can_place(world: Array, bx: int, by: int, bw: int, bh: int,
		w: int, h: int, site_name: String, site: Dictionary) -> bool:
	var cx_site: int = bx + bw / 2
	var cy_site: int = by + bh / 2
	var cx_map:  int = w >> 1
	var cy_map:  int = h >> 1

	# Command centre must be near map centre.
	if bool(site.get("near_center", false)):
		if abs(cx_site - cx_map) + abs(cy_site - cy_map) > CENTER_RADIUS:
			return false

	# All other sites must be outside map centre reserve.
	if site_name != "command_center":
		if abs(cx_site - cx_map) + abs(cy_site - cy_map) < 6:
			return false

	# Distance constraints relative to placed command centre.
	var min_cmd: int = int(site.get("min_cmd", 0))
	var max_cmd: int = int(site.get("max_cmd", 0))
	if _cmd_center.x >= 0 and site_name != "command_center" and max_cmd > 0:
		var d: int = abs(cx_site - _cmd_center.x) + abs(cy_site - _cmd_center.y)
		if d < min_cmd or d > max_cmd:
			return false

	# Away from player start.
	var ps := Constants.PLAYER_START
	if abs(cx_site - ps.x) + abs(cy_site - ps.y) < 6:
		return false

	# Minimum separation from every already-placed site.
	for pc_obj in _placed_centers:
		var pc := pc_obj as Vector2i
		if abs(cx_site - pc.x) + abs(cy_site - pc.y) < MIN_SITE_SEP:
			return false

	# Footprint + 1-tile buffer must all be stampable terrain.
	for dy in range(-1, bh + 1):
		for dx in range(-1, bw + 1):
			var tx: int = bx + dx
			var ty: int = by + dy
			if not _in_bounds(tx, ty, world):
				return false
			if not STAMPABLE.has((world[ty][tx] as Tile).terrain):
				return false

	return true


func _score_position(world: Array, bx: int, by: int, bw: int, bh: int,
		w: int, h: int, weights: Dictionary) -> float:
	var score: float = 0.0
	var cx: float    = float(bx) + float(bw) * 0.5
	var cy: float    = float(by) + float(bh) * 0.5
	var cx_map: float = float(w) * 0.5
	var cy_map: float = float(h) * 0.5

	# road_adj — fraction of road tiles in a 4-tile halo (0 = none, 1 = saturated)
	var w_road: float = weights.get("road_adj", 0.0)
	if w_road != 0.0:
		var count: int = 0
		for dy in range(-4, bh + 4):
			for dx in range(-4, bw + 4):
				var tx: int = bx + dx; var ty: int = by + dy
				if _in_bounds(tx, ty, world) and (world[ty][tx] as Tile).terrain == "road":
					count += 1
		score += w_road * clampf(float(count) / 12.0, 0.0, 1.0)

	# center_dist — 0 at map centre, 1 at furthest corner
	var w_cd: float = weights.get("center_dist", 0.0)
	if w_cd != 0.0:
		var max_d: float = sqrt(cx_map * cx_map + cy_map * cy_map)
		var d: float     = sqrt(pow(cx - cx_map, 2.0) + pow(cy - cy_map, 2.0))
		score += w_cd * clampf(d / max_d, 0.0, 1.0)

	# start_dist — distance from player start normalised to map diagonal
	var w_sd: float = weights.get("start_dist", 0.0)
	if w_sd != 0.0:
		var ps := Constants.PLAYER_START
		var d: float = abs(cx - float(ps.x)) + abs(cy - float(ps.y))
		score += w_sd * clampf(d / float(w + h), 0.0, 1.0)

	# separation — minimum distance to any already-placed site centre
	var w_sep: float = weights.get("separation", 0.0)
	if w_sep != 0.0 and not _placed_centers.is_empty():
		var min_d: float = INF
		for pc_obj in _placed_centers:
			var pc := pc_obj as Vector2i
			var d: float = sqrt(pow(cx - float(pc.x), 2.0) + pow(cy - float(pc.y), 2.0))
			min_d = minf(min_d, d)
		score += w_sep * clampf(min_d / float(w), 0.0, 1.0)

	# perimeter — 1 near map edge, 0 at centre
	var w_peri: float = weights.get("perimeter", 0.0)
	if w_peri != 0.0:
		var edge_d: float = minf(minf(cx, float(w) - cx), minf(cy, float(h) - cy))
		score += w_peri * clampf(1.0 - edge_d / (float(w) * 0.5), 0.0, 1.0)

	return score


# =============================================================================
# Stamping
# =============================================================================

func _stamp_site(world: Array, bx: int, by: int, bw: int, bh: int,
		site: Dictionary) -> void:
	var terrain: String = String(site["terrain"])
	var stories: int    = int(site.get("stories", 1))
	for dy in range(bh):
		for dx in range(bw):
			var t := world[by + dy][bx + dx] as Tile
			t.terrain = terrain
			t.stories  = stories


func _place_sandbags(world: Array, bx: int, by: int, bw: int, bh: int) -> void:
	# Corner sandbags
	for corner in [Vector2i(bx - 1, by - 1), Vector2i(bx + bw, by - 1),
			Vector2i(bx - 1, by + bh), Vector2i(bx + bw, by + bh)]:
		if _in_bounds(corner.x, corner.y, world):
			var t := world[corner.y][corner.x] as Tile
			if STAMPABLE.has(t.terrain):
				t.terrain = "sandbag"
	# South-face door flanks
	var mid_x: int = bx + bw / 2
	for fx in [mid_x - 1, mid_x + 1]:
		var fy: int = by + bh
		if _in_bounds(fx, fy, world):
			var t := world[fy][fx] as Tile
			if STAMPABLE.has(t.terrain):
				t.terrain = "sandbag"


# =============================================================================
# Guard placement
# =============================================================================

func _place_guards(world: Array, out_patrols: Array, bx: int, by: int,
		bw: int, bh: int, count: int, group: String, gtype: String) -> void:
	var route: Array
	if bw * bh <= 2:
		# Tiny site (watchtower, radio_tower, checkpoint) — patrol adjacent tiles
		route = _adjacent_route(world, bx, by, bw, bh)
	else:
		# Larger site — clockwise perimeter loop 2 tiles outside footprint
		route = _perimeter_route(world, bx - 2, by - 2, bx + bw + 1, by + bh + 1)

	if route.size() < 2:
		return

	var sz: int = route.size()
	for qi in range(count):
		var ri: int     = (sz * qi) / count
		var start       := route[ri] as Vector2i
		var g           := PatrolAgent.new(out_patrols.size(), start.x, start.y)
		g.patrol_route  = route
		g.route_idx     = ri
		g.guard_group   = group
		g.guard_type    = gtype
		g.randomize_action_params_for_exploration()
		out_patrols.append(g)


# Collect up to max_tiles passable tiles adjacent to the site footprint.
func _adjacent_route(world: Array, bx: int, by: int, bw: int, bh: int,
		max_tiles: int = 8) -> Array:
	var route: Array = []
	# Walk clockwise: south → west → north → east
	for x in range(bx - 1, bx + bw + 1):
		_try_add(world, x, by + bh, route)
	for y in range(by + bh - 1, by - 1, -1):
		_try_add(world, bx - 1, y, route)
	for x in range(bx, bx + bw + 1):
		_try_add(world, x, by - 1, route)
	for y in range(by + 1, by + bh + 1):
		_try_add(world, bx + bw, y, route)
	if route.size() > max_tiles:
		route = route.slice(0, max_tiles)
	return route


func _try_add(world: Array, x: int, y: int, route: Array) -> void:
	if _in_bounds(x, y, world) and (world[y][x] as Tile).is_passable():
		route.append(Vector2i(x, y))


# Clockwise perimeter route between lo and hi corners, passable tiles only.
func _perimeter_route(world: Array, lo_x: int, lo_y: int,
		hi_x: int, hi_y: int) -> Array:
	var raw: Array = []
	for x in range(lo_x, hi_x + 1):
		raw.append(Vector2i(x, lo_y))
	for y in range(lo_y + 1, hi_y + 1):
		raw.append(Vector2i(hi_x, y))
	for x in range(hi_x - 1, lo_x - 1, -1):
		raw.append(Vector2i(x, hi_y))
	for y in range(hi_y - 1, lo_y, -1):
		raw.append(Vector2i(lo_x, y))

	var clean: Array = []
	for p_obj in raw:
		var p := p_obj as Vector2i
		if _in_bounds(p.x, p.y, world) and (world[p.y][p.x] as Tile).is_passable():
			clean.append(p)
	return clean


# =============================================================================
# GameWorld registration
# =============================================================================

func _register_command_center(bx: int, by: int, bw: int, bh: int) -> void:
	var cx: int = bx + bw / 2
	GameWorld.command_building_tile        = Vector2i(bx, by)
	GameWorld.command_building_stories     = 2
	GameWorld.objective_world_tile         = Vector2i(cx, by + bh / 2)
	GameWorld.objective_access_tile        = Vector2i(cx, by + bh)
	GameWorld.objective_interaction_radius = 4
	GameWorld.commander_id                 = -1


# =============================================================================
# Helpers
# =============================================================================

func _in_bounds(x: int, y: int, world: Array) -> bool:
	return y >= 0 and y < world.size() \
		and x >= 0 and x < (world[y] as Array).size()


const _CARVE_DIRS: Array = [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]

# Guarantee `access` connects to the player-reachable component. If it doesn't,
# BFS (through walls) to the nearest reachable tile, punch the impassable tiles
# along that route open, then fold the newly-connected pocket into _reachable.
func _ensure_reachable(world: Array, access: Vector2i) -> void:
	if _reachable.is_empty() or _reachable.has(access):
		return

	# Find the nearest reachable tile, searching through everything.
	var came: Dictionary = {access: access}
	var q: Array = [access]
	var head: int = 0
	var target := Vector2i(-1, -1)
	while head < q.size():
		var cur := q[head] as Vector2i
		head += 1
		if cur != access and _reachable.has(cur):
			target = cur
			break
		for d in _CARVE_DIRS:
			var n: Vector2i = cur + (d as Vector2i)
			if not _in_bounds(n.x, n.y, world) or came.has(n):
				continue
			came[n] = cur
			q.append(n)
	if target == Vector2i(-1, -1):
		return   # degenerate — nothing reachable anywhere

	# Carve the route: convert impassable tiles to open ground (a doorway/path).
	var cur := target
	while cur != access:
		var t := world[cur.y][cur.x] as Tile
		if not t.is_passable():
			t.terrain = "open"
		cur = came[cur] as Vector2i
	var at := world[access.y][access.x] as Tile
	if not at.is_passable():
		at.terrain = "open"

	# Fold the access tile's now-connected pocket into the reachable set.
	_flood_union(world, access)


func _flood_union(world: Array, start: Vector2i) -> void:
	var q: Array = [start]
	var head: int = 0
	_reachable[start] = true
	while head < q.size():
		var cur := q[head] as Vector2i
		head += 1
		for d in _CARVE_DIRS:
			var n: Vector2i = cur + (d as Vector2i)
			if not _in_bounds(n.x, n.y, world) or _reachable.has(n):
				continue
			if not (world[n.y][n.x] as Tile).is_passable():
				continue
			_reachable[n] = true
			q.append(n)
