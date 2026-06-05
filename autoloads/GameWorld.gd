extends Node

# Central world state. All systems read from here.

# Preload (not the global class_name) so the freshly-added WorldGenConfig
# resolves in headless mode before an editor import pass updates the cache.
const WGConfig = preload("res://systems/WorldGenConfig.gd")
# Same reason: preload the freshly-added StrategicSim so it resolves in headless
# mode before an editor import pass registers its class_name global.
const StrategicSimScript = preload("res://systems/StrategicSim.gd")
# Same reason: preload FactionEconomy so it resolves in headless mode.
const FactionEconomyScript = preload("res://systems/FactionEconomy.gd")
# Same reason: preload the strategic ResistanceNetwork (org/safehouses/recruitment).
const ResistanceNetworkScript = preload("res://systems/ResistanceNetwork.gd")
# Same reason: preload WeaponAcquisition (loot / black market / armory raid).
const WeaponAcquisitionScript = preload("res://systems/WeaponAcquisition.gd")
# Same reason: preload OccupierStrategy (garrison allocation + targeted raids).
const OccupierStrategyScript = preload("res://systems/OccupierStrategy.gd")
# Same reason: preload ResistanceStrategy (op-selection AI).
const ResistanceStrategyScript = preload("res://systems/ResistanceStrategy.gd")
# Same reason: preload CampaignState (win/lose + occupier escalation).
const CampaignStateScript = preload("res://systems/CampaignState.gd")

var world: Array = []          # 2D Array[Array[Tile]]
var patrols: Array = []        # Array[PatrolAgent]
var _alive_patrol_cache: int = 0   # maintained by record_kill/_spawn_reinforcement
var resistance_cells: Array = [] # Array[ResistanceCellAgent]
var operatives: Array = []     # Array[ResistanceOperativeAgent] — AI operatives not proxying GameWorld.player
var player: PlayerState = null

# When false, guards treat the main player as an ordinary civilian — merely
# seeing them does NOT raise suspicion (the player must blend in).  The upcoming
# suspicion model will flip this true when the player acts suspiciously (weapon
# drawn, restricted zone, committing an act).  Guards still react to gunfire /
# being attacked regardless.
var player_is_suspect: bool = false

# City centre of the region world (set by WorldGenRegion) — used to spawn the
# player near the populated area instead of the rural corner.
var city_center: Vector2i = Vector2i(-1, -1)


# Pick a reachable road/open tile partway from the city centre toward the safe
# corner (the suburbs) so the player spawns amid activity.  (-1,-1) if none.
func _region_spawn() -> Vector2i:
	var ps := Constants.PLAYER_START
	var reach := _flood_reachable(ps)
	# Target: ~40% of the way from the city centre out toward the safe corner.
	var tx: int = int(lerpf(float(city_center.x), float(ps.x), 0.40))
	var ty: int = int(lerpf(float(city_center.y), float(ps.y), 0.40))
	# Nearest reachable passable tile to that target.
	for r in range(0, 60):
		for dy in range(-r, r + 1):
			for dx in range(-r, r + 1):
				if maxi(abs(dx), abs(dy)) != r:
					continue
				var n := Vector2i(tx + dx, ty + dy)
				if reach.has(n):
					return n
	return Vector2i(-1, -1)
var player_body_3d_y: float = 0.0   # set by Player3D each physics frame; used for floor LOS and guard nav
var player_floor:     int   = 0     # floor index (0=ground, 1=first upper, …); derived from player_body_3d_y

## Set by PatrolManager3D on _ready(); used by Player3D aim assist to read true 3D guard positions.
var patrol_manager_3d: Node = null
var world_3d: Node = null   # World3D scene node — exposes ground_surface_y()

## 0 = fully exposed, 1 = fully covered from all active threats.
## Written by Player3D cover scan each physics tick; read by Main.gd HUD.
var player_cover_score: float = 0.0

## World-space wall normal of the strongest cover surface found, or Vector3.ZERO.
var player_cover_normal: Vector3 = Vector3.ZERO

## Lean / window state — written by Player3D each physics frame; read by Main.gd HUD.
var player_lean_dir:       int   = 0     # -1 = leaning left, 0 = centre, 1 = leaning right
var player_lean_corner_l:  bool  = false # corner open on player's left
var player_lean_corner_r:  bool  = false # corner open on player's right
var player_window_ahead:   bool  = false # sill+window opening detected forward

# ---- Multi-floor staircase registry -----------------------------------------
# Populated by World3D._make_staircase() for every guard-accessible staircase.
# Each entry: { tile: Vector2i, from_y: float, to_y: float }
var floor_stairs: Array = []

# Y-coordinate of each floor's walkable surface, ascending order.
# Index 0 = ground (always 0.0); additional entries added as stairs are registered.
var floor_heights: Array = [0.0]

var width: int = Constants.GRID_W
var height: int = Constants.GRID_H

var sim_tick: int = 0
var event_log: Array = []       # Array of {tick, message}

# Time of day in [0,1) — 0 = midnight, 0.5 = midday.  Currently derived from
# sim_tick; when a real day/night cycle is added, repoint this to the clock and
# civilian schedules follow automatically.
const DAY_TICKS: int = 300      # sim ticks per full day (placeholder)
func time_of_day() -> float:
	return fmod(float(sim_tick) / float(DAY_TICKS), 1.0)

# Enemy command system — created/reset by generate(); ticked in advance_tick().
var enemy_cmd: EnemyCommandSystem = null
var strategic                     = null   # campaign substrate (StrategicSim; districts/heat/intel)
var economy                       = null   # faction resource pools (FactionEconomy)
var resistance_net                = null   # strategic resistance org (ResistanceNetwork)
var arms                          = null   # weapon acquisition (WeaponAcquisition)
var occupier_strategy             = null   # occupier strategic AI (OccupierStrategy)
var resistance_strategy           = null   # resistance op-selection AI (ResistanceStrategy)
var campaign                      = null   # win/lose + escalation (CampaignState)

# Mission state
var command_building_tile: Vector2i = Vector2i(-1, -1)
var command_building_stories: int = 2   # set by WorldGenSystem
var intel_position: Vector3 = Vector3.ZERO
var mission_state: String = "searching"   # "searching" | "has_intel" | "escaped"
var mission_type:  String = "intel"       # "intel" | "assassination" | "sabotage" | "rescue" | "overtake"
var mission_type_override: String = ""    # when set, WorldGenSystem uses this instead of random
## Map archetype selects which world generator runs.
## "suburban" (default) → WorldGenSystem; "industrial" → WorldGenIndustrial.
var world_archetype: String = "region"   # primary playable world (mixed biome city)
## Industrial sub-variant preset name (see WorldGenConfig.preset).
## "" → balanced industrial; "dense_port", "storage_depot", … select variants.
var industrial_preset: String = ""
var commander_id:  int    = -1
var commander_eliminated: bool = false
var bomb_planted:  bool  = false
var bomb_timer:    int   = 0

# Civilians (lightly-simulated non-combatants)
var civilians: Array = []   # Array[CivilianAgent]
var markets:   Array = []   # Array[Vector2i] — crowd-gathering plazas
var parks:     Array = []   # Array[Vector2i] — green recreation (daytime)
var bars:      Array = []   # Array[Vector2i] — nightlife spots
var churches:  Array = []   # Array[Vector2i] — worship (periodic)
var civilian_casualties: int   = 0
var resistance_support:  float = 0.5   # 0–1 popular support for the resistance

# --- Street & address indexing (R5) -----------------------------------------
# Names are empty for now; the structure is what we set up so navigation,
# addresses, and district-aware logic can plug in later.
var street_grid:   Array = []   # 2D int, -1 = not a street tile
var streets:       Array = []   # [{id, class, tiles, name}]
var district_grid: Array = []   # 2D int, -1 = no district
var districts:     Array = []   # [{id, type, centroid, name}]

const _STREET_CLASS: Dictionary = {
	"avenue": "major", "road": "minor", "dirt": "minor", "alley": "alley",
}


# Street id at a tile, or -1.
func street_at(t: Vector2i) -> int:
	if street_grid.is_empty() or t.y < 0 or t.y >= height or t.x < 0 or t.x >= width:
		return -1
	return (street_grid[t.y] as Array)[t.x]


# District id at a tile, or -1.
func district_at(t: Vector2i) -> int:
	if district_grid.is_empty() or t.y < 0 or t.y >= height or t.x < 0 or t.x >= width:
		return -1
	return (district_grid[t.y] as Array)[t.x]


# Address of a tile: nearest street + house number (position along it) + district.
func address_of(t: Vector2i) -> Dictionary:
	var best_sid: int = -1
	var best_d: int   = 999
	var best_tile := Vector2i(-1, -1)
	for r in range(0, 5):
		for dy in range(-r, r + 1):
			for dx in range(-r, r + 1):
				if maxi(abs(dx), abs(dy)) != r:
					continue
				var n := Vector2i(t.x + dx, t.y + dy)
				var sid := street_at(n)
				if sid >= 0:
					var dd: int = abs(dx) + abs(dy)
					if dd < best_d:
						best_d = dd; best_sid = sid; best_tile = n
		if best_sid >= 0:
			break
	var house: int = 0
	if best_sid >= 0:
		var st := streets[best_sid] as Dictionary
		house = (st["tiles"] as Array).find(best_tile)
	return {"street": best_sid, "house_number": maxi(house, 0),
		"district": district_at(t)}


# Build the street index from road/avenue/alley tiles.  A "street" is a maximal
# straight run; each tile joins whichever run (horizontal vs vertical) is longer.
func _build_street_index() -> void:
	streets.clear()
	street_grid = []
	if world.is_empty():
		return
	var hlen: Array = []
	var vlen: Array = []
	for y in range(height):
		var sr: Array = []; var hr: Array = []; var vr: Array = []
		for _x in range(width):
			sr.append(-1); hr.append(0); vr.append(0)
		street_grid.append(sr); hlen.append(hr); vlen.append(vr)

	# Run lengths.
	for y in range(height):
		var x: int = 0
		while x < width:
			if _is_street_tile(x, y):
				var x2: int = x
				while x2 < width and _is_street_tile(x2, y): x2 += 1
				for xi in range(x, x2): (hlen[y] as Array)[xi] = x2 - x
				x = x2
			else: x += 1
	for x in range(width):
		var y: int = 0
		while y < height:
			if _is_street_tile(x, y):
				var y2: int = y
				while y2 < height and _is_street_tile(x, y2): y2 += 1
				for yi in range(y, y2): (vlen[yi] as Array)[x] = y2 - y
				y = y2
			else: y += 1

	var sid: int = 0
	# Horizontal-dominant streets.
	for y in range(height):
		var x: int = 0
		while x < width:
			if _is_street_tile(x, y) and (hlen[y] as Array)[x] >= (vlen[y] as Array)[x] \
					and (street_grid[y] as Array)[x] == -1:
				var tiles: Array = []
				var xi: int = x
				while xi < width and _is_street_tile(xi, y) \
						and (hlen[y] as Array)[xi] >= (vlen[y] as Array)[xi] \
						and (street_grid[y] as Array)[xi] == -1:
					(street_grid[y] as Array)[xi] = sid
					tiles.append(Vector2i(xi, y)); xi += 1
				streets.append({"id": sid, "class": _class_of(tiles[0]),
					"tiles": tiles, "name": ""})
				sid += 1
				x = maxi(xi, x + 1)
			else: x += 1
	# Vertical-dominant streets.
	for x in range(width):
		var y: int = 0
		while y < height:
			if _is_street_tile(x, y) and (street_grid[y] as Array)[x] == -1:
				var tiles: Array = []
				var yi: int = y
				while yi < height and _is_street_tile(x, yi) \
						and (street_grid[yi] as Array)[x] == -1:
					(street_grid[yi] as Array)[x] = sid
					tiles.append(Vector2i(x, yi)); yi += 1
				streets.append({"id": sid, "class": _class_of(tiles[0]),
					"tiles": tiles, "name": ""})
				sid += 1
				y = maxi(yi, y + 1)
			else: y += 1


# One district over the whole map (used by single-biome archetypes; region
# populates per-zone districts itself in WorldGenRegion).
func _build_default_district() -> void:
	districts = [{"id": 0, "type": "town", "centroid": Vector2i(width / 2, height / 2),
		"name": ""}]
	district_grid = []
	for y in range(height):
		var row: Array = []
		for _x in range(width): row.append(0)
		district_grid.append(row)


func _is_street_tile(x: int, y: int) -> bool:
	return _STREET_CLASS.has((world[y][x] as Tile).terrain)


func _class_of(t: Vector2i) -> String:
	return _STREET_CLASS.get((world[t.y][t.x] as Tile).terrain, "minor")


# Apply harm to a civilian, attributing the killing faction for consequences.
# faction: "occupier" (atrocities rally support) | "resistance" (collateral erodes it)
func harm_civilian(civ, amount: int, faction: String) -> void:
	if civ == null or not civ.is_alive():
		return
	civ.take_damage(amount, faction)
	if not civ.is_alive():
		civilian_casualties += 1
		if faction == "occupier":
			resistance_support = minf(1.0, resistance_support + 0.03)
			log_event("A civilian killed by the occupation — anger spreads (support %.0f%%)."
				% (resistance_support * 100.0))
			if strategic != null:
				strategic.report_incident(Vector2i(civ.x, civ.y), "atrocity", "occupier", 0.30)
		elif faction == "resistance":
			resistance_support = maxf(0.0, resistance_support - 0.05)
			log_event("A civilian died in resistance crossfire — support falls (%.0f%%)."
				% (resistance_support * 100.0))
			if strategic != null:
				strategic.report_incident(Vector2i(civ.x, civ.y), "collateral", "resistance", 0.12)

# Mission framework (OvertakeCommandCenter and future structured missions)
var buildings:       Array               = []   # Array of building dicts from WorldGenSystem
var mission_manager: MissionManager      = null
var readiness:       EnemyReadinessSystem = null

# Structured objective data — set by WorldGenSystem, read by AI and any system
# that needs to know where the objective physically is.
#
#   objective_world_tile         — grid-space center of the command building.
#                                  May be impassable (solid wall); use only as an
#                                  interaction anchor, never as an A* destination.
#   objective_access_tile        — nearest passable tile from which the operative
#                                  can interact with the objective (entrance/doorway).
#                                  Safe to use as an A* destination.
#   objective_interaction_radius — Manhattan-tile radius around objective_world_tile
#                                  within which an interaction is considered valid.
#                                  Mirrors the human player's TILE_SIZE * 3 check.
var objective_world_tile:         Vector2i = Vector2i(-1, -1)
var objective_access_tile:        Vector2i = Vector2i(-1, -1)
var objective_interaction_radius: int      = 4

# Corpses and reinforcements
var corpses: Array = []                   # Array of {x, y}
var reinforcement_queue: int = 0
var _reinforcement_timer: int = 0
var _next_patrol_id: int = 0

# Command mode state — written by Main, read by DebugUI
var command_mode: bool = false
var command_phase: String = "cell"   # "cell" | "order" | "target"
var command_cell: ResistanceCellAgent = null
var command_order: String = ""
var command_cursor: Vector2i = Vector2i(0, 0)
var command_controller_idx: int = 0  # controller D-pad selection highlight

# Squad command mode — written by Main, read by DebugUI
var squad_cmd_mode:   bool                    = false
var squad_cmd_phase:  String                  = "select_op"  # "select_op" | "select_order" | "select_target"
var squad_cmd_op:     ResistanceOperativeAgent = null
var squad_cmd_order:  String                  = ""
var squad_cmd_cursor: Vector2i                = Vector2i(0, 0)
var squad_cmd_op_idx: int                     = 0   # highlighted row for controller cycling

signal world_generated
signal generation_progress(frac: float, label: String)   # 0..1 + phase text for the loading bar
signal strategic_turn(turn: int)                          # fired once per strategic turn
signal campaign_over(result: String)                      # "liberated" | "crushed"
signal tick_completed(tick: int, messages: Array)
signal patrol_spotted_player(patrol: PatrolAgent)
signal player_died
signal player_hit(damage: int)
signal mission_complete(success: bool)
signal prisoners_freed(count: int, spawn_pos: Vector2i)   # controller listens to spawn fighters

func _ready() -> void:
	# Defer two frames so the Main scene's loading overlay can paint before the
	# (heavy, blocking) world generation begins — otherwise the screen is frozen.
	await get_tree().process_frame
	await get_tree().process_frame
	await generate()

func register_operative(op: ResistanceOperativeAgent) -> void:
	if not operatives.has(op):
		operatives.append(op)

func unregister_operative(op: ResistanceOperativeAgent) -> void:
	operatives.erase(op)

func clear_operatives() -> void:
	operatives.clear()

## Returns every alive PlayerState that guards should perceive and react to:
## the main player plus any extra AI-operative agent_states.
# ---- Multi-floor helpers -----------------------------------------------------

## Called by World3D._make_staircase() for every guard-accessible staircase.
## tile is the grid-space tile at the staircase base.
## from_y / to_y are world-space Y of the lower/upper floor surfaces.
func register_staircase(tile: Vector2i, from_y: float, to_y: float) -> void:
	floor_stairs.append({"tile": tile, "from_y": from_y, "to_y": to_y})
	# Register to_y as a known floor height if not already recorded (±0.4 m tolerance).
	var known := false
	for fy_obj in floor_heights:
		if absf(float(fy_obj) - to_y) < 0.4:
			known = true
			break
	if not known:
		floor_heights.append(to_y)
		floor_heights.sort()

## Returns the floor index (0-based) whose registered Y is closest to world_y.
func floor_index_at_y(world_y: float) -> int:
	var best_i: int   = 0
	var best_d: float = absf(world_y - float(floor_heights[0]))
	for i in range(1, floor_heights.size()):
		var d: float = absf(world_y - float(floor_heights[i]))
		if d < best_d:
			best_d = d
			best_i = i
	return best_i

func get_all_threats() -> Array:
	var threats: Array = [player]
	for op_obj in operatives:
		var op := op_obj as ResistanceOperativeAgent
		if op != null and op.agent_state != null and op.agent_state.is_alive():
			threats.append(op.agent_state)
	return threats

# Lightweight reset between bulk episodes: resets all per-run tactical state
# (patrols, civilians, player, mission, campaign systems) WITHOUT regenerating
# the world grid, buildings, terrain, or street/district data. Every call to
# generate() produces a full world; within a bulk session each additional
# episode just calls this and respawns the operative on the same map.
# This drops per-episode overhead from ~52 s to < 1 s in the region.
func reset_tactical() -> void:
	# NOTE: patrols and civilians are NOT cleared here — their objects are reused
	# and reset in-place below. Clearing them would destroy the patrol routes and
	# civilian social networks that took ~52s to generate.
	_alive_patrol_cache = 0
	resistance_cells.clear()
	operatives.clear()
	corpses.clear()
	event_log.clear()
	civilian_casualties = 0
	resistance_support  = 0.5
	floor_stairs.clear()
	floor_heights        = [0.0]
	player_floor         = 0
	player_lean_dir      = 0
	player_lean_corner_l = false
	player_lean_corner_r = false
	player_window_ahead  = false
	sim_tick = 0
	mission_state       = "searching"
	mission_type        = "intel"
	commander_id        = -1
	commander_eliminated = false
	bomb_planted        = false
	bomb_timer          = 0
	reinforcement_queue = 0
	_reinforcement_timer = 0
	command_building_tile        = Vector2i(-1, -1)
	intel_position               = Vector3.ZERO
	objective_world_tile         = Vector2i(-1, -1)
	objective_access_tile        = Vector2i(-1, -1)
	objective_interaction_radius = 4
	mission_manager = null
	readiness       = null
	strategic       = null
	economy         = null
	resistance_net  = null
	arms            = null
	occupier_strategy    = null
	resistance_strategy  = null
	campaign             = null
	player_is_suspect    = false

	# Reset guards and civilians IN PLACE — no world rebuild, no re-pathing.
	# Patrols return to their route start; civilians return home.
	# The social network, support, personalities, patrol routes, site positions,
	# and world geometry are preserved from the original generate().
	# TrafficField prewarm is skipped (expensive; good enough from initial gen).
	_alive_patrol_cache = 0
	for p_obj in patrols:
		var p := p_obj as PatrolAgent
		p.reset_for_episode()
		_alive_patrol_cache += 1   # all start alive after reset
	for c_obj in civilians:
		c_obj.reset_for_episode()

	# Restore mission type from buildings (OccupationPlanner stamped it during generate).
	mission_type = "overtake"   # region always runs overtake

	# Re-derive objective tiles from the preserved buildings array.
	for b_obj in buildings:
		var b := b_obj as Dictionary
		if String(b.get("type", "")) == "command_center":
			var c: Vector2i = b.get("center", Vector2i(-1,-1))
			var bh: int = int(b.get("bh", 1))
			command_building_tile = Vector2i(c.x, c.y - bh / 2)
			objective_world_tile  = c
			objective_access_tile = b.get("access_tile", Vector2i(c.x, c.y + bh))
			break

	readiness = EnemyReadinessSystem.new()
	mission_manager = OvertakeCommandCenter.create_mission(buildings)

	_next_patrol_id = 0
	for p_obj in patrols:
		_next_patrol_id = maxi(_next_patrol_id, (p_obj as PatrolAgent).id + 1)

	player = PlayerState.new()
	player.x = Constants.PLAYER_START.x
	player.y = Constants.PLAYER_START.y
	player.is_suspect = player_is_suspect
	if world_archetype == "region" and city_center.x >= 0:
		var sp := _region_spawn()
		if sp.x >= 0:
			player.x = sp.x
			player.y = sp.y

	enemy_cmd = EnemyCommandSystem.new()
	enemy_cmd.initialize(patrols, command_building_tile)

	strategic = StrategicSimScript.new()
	strategic.initialize(self)
	economy = FactionEconomyScript.new()
	economy.initialize(self)
	resistance_net = ResistanceNetworkScript.new()
	resistance_net.initialize(self)
	arms = WeaponAcquisitionScript.new()
	arms.initialize(self)
	resistance_strategy = ResistanceStrategyScript.new()
	resistance_strategy.initialize(self)
	occupier_strategy = OccupierStrategyScript.new()
	occupier_strategy.initialize(self)
	campaign = CampaignStateScript.new()
	campaign.initialize(self)

	_update_player_knowledge()
	world_generated.emit()


func generate() -> void:
	patrols.clear()
	_alive_patrol_cache = 0
	resistance_cells.clear()
	operatives.clear()
	corpses.clear()
	event_log.clear()
	buildings.clear()
	civilians.clear()
	markets.clear()
	parks.clear()
	bars.clear()
	churches.clear()
	city_center = Vector2i(-1, -1)
	civilian_casualties = 0
	resistance_support  = 0.5
	streets.clear()
	districts.clear()
	street_grid   = []
	district_grid = []
	floor_stairs.clear()
	floor_heights        = [0.0]
	player_floor         = 0
	player_lean_dir      = 0
	player_lean_corner_l = false
	player_lean_corner_r = false
	player_window_ahead  = false
	sim_tick = 0
	mission_state      = "searching"
	mission_type       = "intel"
	commander_id       = -1
	commander_eliminated = false
	bomb_planted       = false
	bomb_timer         = 0
	reinforcement_queue = 0
	_reinforcement_timer = 0
	command_building_tile        = Vector2i(-1, -1)
	intel_position               = Vector3.ZERO
	objective_world_tile         = Vector2i(-1, -1)
	objective_access_tile        = Vector2i(-1, -1)
	objective_interaction_radius = 4
	mission_manager = null
	readiness       = null
	strategic       = null
	economy         = null
	resistance_net  = null
	arms            = null
	occupier_strategy = null
	resistance_strategy = null
	campaign        = null

	# Select world generator by archetype.  Each generator fills patrols,
	# resistance_cells, and buildings in place and returns the tile grid.
	# Region runs use a larger grid; single-biome runs keep 48×48.
	if world_archetype == "region":
		width  = 192
		height = 192

	# Sync Constants.GRID_W/H to the actual world size so all nav/belief/danger
	# systems (operative A*, guard belief_map, DangerMapSystem, etc.) use the right
	# bounds. This was the root cause of "no path" in the 192×192 region — the AI
	# rejected every tile beyond x/y 47 (the old 48-map constant).
	Constants.GRID_W = width
	Constants.GRID_H = height

	generation_progress.emit(0.05, "Generating terrain & layout…")
	await get_tree().process_frame
	match world_archetype:
		"industrial":
			world = WorldGenIndustrial.generate(width, height, patrols, resistance_cells,
				buildings, WGConfig.preset(industrial_preset))
		"rural":
			world = WorldGenRural.generate(width, height, patrols, resistance_cells, buildings)
		"military_camp":
			world = WorldGenMilitaryCamp.generate(width, height, patrols, resistance_cells, buildings)
		"urban":
			world = WorldGenUrban.generate(width, height, patrols, resistance_cells, buildings)
		"region":
			# Region is terrain-FIRST: it applies TerrainPass internally before
			# laying out zones/roads/buildings so placement is terrain-aware.
			world = WorldGenRegion.generate(width, height, patrols, resistance_cells, buildings)
		_:
			world = WorldGenSystem.generate(width, height, patrols, resistance_cells, buildings)

	# Single-biome generators are not yet terrain-aware, so terrain is applied
	# after them (visual only). Region already applied it internally.
	if world_archetype != "region":
		TerrainPass.apply(world, world_archetype, width, height)

	# Occupation layer: score + stamp strategic sites, place guards, populate buildings[].
	# Connectivity gate — objective sites must be reachable from the player start.
	generation_progress.emit(0.45, "Placing occupation forces…")
	await get_tree().process_frame
	var reach := _flood_reachable(Constants.PLAYER_START)
	OccupationPlanner.place(world, patrols, buildings, world_archetype, width, height, reach)

	# Populate a light civilian presence (homes + nearby workplaces).  Recompute
	# reachability first — occupation just stamped new objective buildings.
	generation_progress.emit(0.62, "Populating civilians…")
	await get_tree().process_frame
	reach = _flood_reachable(Constants.PLAYER_START)
	CivilianSystem.populate(world, civilians, width, height, reach)

	# Traffic-normalcy field — pre-warm from civilian routines so "blend in"
	# works from the first frame.
	TrafficField.reset(width, height)
	TrafficField.prewarm(world, civilians, 1)

	# Street + address indexing (names empty for now).
	generation_progress.emit(0.82, "Indexing streets & districts…")
	await get_tree().process_frame
	_build_street_index()
	if district_grid.is_empty():
		_build_default_district()   # region populates districts itself; others get one

	# Validate the generated world — log any reachability problems.
	_validate_world()

	_alive_patrol_cache = patrols.size()   # all spawned guards start alive

	# Initialise enemy readiness tracker for every run.
	readiness = EnemyReadinessSystem.new()

	# Build mission framework for overtake runs (always set by OccupationPlanner).
	if mission_type == "overtake":
		mission_manager = OvertakeCommandCenter.create_mission(buildings)

	# Track highest assigned patrol ID for reinforcement spawning
	_next_patrol_id = 0
	for p_obj in patrols:
		_next_patrol_id = maxi(_next_patrol_id, (p_obj as PatrolAgent).id + 1)

	player = PlayerState.new()
	player.x = Constants.PLAYER_START.x
	player.y = Constants.PLAYER_START.y
	# Blend-in is now a per-actor property (no privileged main character); seed the
	# player's from the legacy global so existing callers still work.
	player.is_suspect = player_is_suspect
	# In the region, drop the player into a populated suburb (near the action)
	# rather than the empty rural corner.
	if world_archetype == "region" and city_center.x >= 0:
		var sp := _region_spawn()
		if sp.x >= 0:
			player.x = sp.x
			player.y = sp.y

	# Initialise the enemy command system with all generated patrols and the
	# priority objective position (the command building tile).
	enemy_cmd = EnemyCommandSystem.new()
	enemy_cmd.initialize(patrols, command_building_tile)

	# Strategic substrate — per-district support/heat/control/intel layers that the
	# campaign AIs (later slices) read and write.
	strategic = StrategicSimScript.new()
	strategic.initialize(self)

	# Faction resource pools — income/upkeep resolved each strategic turn.
	economy = FactionEconomyScript.new()
	economy.initialize(self)

	# Strategic resistance organization — safehouses, cells, recruitment growth.
	resistance_net = ResistanceNetworkScript.new()
	resistance_net.initialize(self)

	# Weapon acquisition — looting, black market, armory raids.
	arms = WeaponAcquisitionScript.new()
	arms.initialize(self)

	# Resistance op-selection AI — chooses active operations each strategic turn.
	resistance_strategy = ResistanceStrategyScript.new()
	resistance_strategy.initialize(self)

	# Occupier strategic AI — garrison allocation + targeted safehouse raids.
	occupier_strategy = OccupierStrategyScript.new()
	occupier_strategy.initialize(self)

	# Campaign state — measures the war, drives escalation, decides win/lose.
	campaign = CampaignStateScript.new()
	campaign.initialize(self)

	# Initial knowledge update around player start
	_update_player_knowledge()

	# This is the last and heaviest blocking step: World3D listens to
	# world_generated and builds all 3D geometry + bakes the navmesh. Paint the
	# label first so the user sees it before the freeze.
	generation_progress.emit(0.94, "Building world geometry…")
	await get_tree().process_frame
	world_generated.emit()
	generation_progress.emit(1.0, "Ready")

# Called by SimulationRunner every tick
# Runs ONE full strategic turn: substrate recompute → faction income/upkeep →
# resistance growth → resistance op-AI → occupier AI. Called on the strategic-turn
# boundary from advance_tick(), and on demand from the strategic overlay's
# debug "step turn" control. Returns the turn's log messages.
func run_strategic_turn() -> Array:
	var msgs: Array = []
	if strategic == null:
		return msgs
	msgs.append_array(strategic._strategic_turn())
	if economy != null:
		msgs.append_array(economy.resolve_turn())
	if resistance_net != null:
		msgs.append_array(resistance_net.on_strategic_turn())
	if resistance_strategy != null:
		msgs.append_array(resistance_strategy.on_strategic_turn())
	if occupier_strategy != null:
		msgs.append_array(occupier_strategy.on_strategic_turn())
	# Campaign measurement / escalation / win-lose runs last, with the turn settled.
	if campaign != null:
		msgs.append_array(campaign.on_strategic_turn())
	strategic_turn.emit(strategic.turn)
	return msgs


func advance_tick() -> void:
	sim_tick += 1
	var messages: Array = []

	# 0. Mission framework per-tick updates.
	if readiness != null:
		readiness.tick_decay()
	if mission_manager != null:
		mission_manager.tick_phase_update(sim_tick)

	# 1. Patrol AI update
	for patrol in patrols:
		var p = patrol as PatrolAgent
		if not p.is_alive():
			continue
		var pm = p.update(world, player, sim_tick)
		messages.append_array(pm)
		if p.alert_state == "hunting":
			patrol_spotted_player.emit(p)

	# Group alerting: any hunting building guard raises all building guards.
	# The alert is sourced from the hunting guard's OWN belief, not player truth —
	# a radioed "I see someone!" is less precise than actually seeing them yourself.
	var alert_src: PatrolAgent = null
	for p_obj in patrols:
		var p = p_obj as PatrolAgent
		if p.guard_group == "building" and p.is_alive() and p.alert_state == "hunting":
			alert_src = p
			break
	if alert_src != null:
		for p_obj in patrols:
			var p = p_obj as PatrolAgent
			if p.guard_group == "building" and p.is_alive() \
					and p.alert_state != "hunting" and p.alert_state != "sweeping":
				if alert_src.belief.is_active():
					p.force_alert(
						roundi(alert_src.belief.pos.x), roundi(alert_src.belief.pos.y),
						alert_src.belief.confidence * 0.65,
						Constants.ALERT_SEARCH_TICKS)
				else:
					# Hunting but belief just faded — relay guard's own position as rough fix
					p.force_alert(alert_src.x, alert_src.y, 0.40, Constants.ALERT_SEARCH_TICKS)
				messages.append("Building guard %d raised to hunting!" % p.id)

	# 1b. Belief sync — share strongest intel within named guard groups (radio)
	_sync_group_beliefs()
	# 1c. Proximity relay — hunting/sweeping guards shout to any nearby guard
	_sync_proximity_beliefs()

	# 2. Patrol return fire — shoot at whichever operative is nearest / in LOS.
	# get_all_threats() returns the main player + every extra operative's agent_state
	# so guards perceive and engage all squad members equally.
	var all_threats := get_all_threats()
	for patrol in patrols:
		var p = patrol as PatrolAgent
		if not p.is_alive():
			continue
		var shot = p.try_shoot(all_threats, world)
		if shot.is_empty():
			continue
		if shot["hit"]:
			var hit_target := shot["target"] as PlayerState
			if hit_target == player:
				messages.append("PATROL %d HITS YOU — -%d HP (%d remain)" % [
					shot["id"], shot["damage"], shot["player_hp"]
				])
				player_hit.emit(shot["damage"])
				if not player.is_alive():
					_log_messages(messages)
					player_died.emit()
					return
			else:
				messages.append("PATROL %d hits an operative — -%d HP (%d remain)" % [
					shot["id"], shot["damage"], shot["player_hp"]
				])
				if not hit_target.is_alive():
					log_event("An operative has been eliminated!")
		else:
			messages.append("Patrol %d fires — miss." % shot["id"])

	# 3. Noise propagation — clear per-tick accumulation
	for row in world:
		for tile in row:
			(tile as Tile).noise_level = 0

	# 4. Enemy command system tick (after patrols have updated their beliefs).
	if enemy_cmd != null:
		var cmd_msgs = enemy_cmd.update_tick(patrols, world, sim_tick)
		messages.append_array(cmd_msgs)

	# 4b. Strategic substrate — advances only on the strategic-turn boundary.
	if strategic != null and sim_tick > 0 \
			and sim_tick % strategic.STRATEGIC_PERIOD == 0:
		messages.append_array(run_strategic_turn())

	# 5. Resistance cell orders
	var cell_msgs = CommandSystem.execute_all(world, resistance_cells, patrols, player, sim_tick)
	messages.append_array(cell_msgs)

	# 5b. Civilians — schedule + commute movement.
	CivilianSystem.tick(world, civilians)

	# 6. Knowledge decay
	player.knowledge.decay_all(sim_tick)
	for patrol in patrols:
		(patrol as PatrolAgent).knowledge.decay_all(sim_tick)

	# 7. Update player knowledge from current position LOS
	_update_player_knowledge()

	# 8. Passive effects
	_passive_effects()

	# 8b. Site effects — drain MissionManager's pending physical changes, then
	# apply any continuous modifiers (extra belief decay when power is out).
	if mission_manager != null:
		_drain_mission_effects()
		if mission_manager.power_sabotaged:
			# Power station down: guards forget faster.  One extra decay tick per
			# sim tick makes belief confidence collapse roughly twice as fast.
			for p_obj in patrols:
				var p := p_obj as PatrolAgent
				if p.is_alive():
					p.belief.tick_decay()

	# 9. Reinforcement spawning (skip if barracks destroyed)
	if reinforcement_queue > 0:
		if mission_manager != null and mission_manager.reinforcement_disabled:
			reinforcement_queue = 0   # clear queue — barracks gone
		else:
			_reinforcement_timer -= 1
			if _reinforcement_timer <= 0:
				_spawn_reinforcement()
				reinforcement_queue -= 1
				_reinforcement_timer = 5  # next reinforcement in 5 ticks

	# 10. Bomb countdown
	if bomb_planted and bomb_timer > 0:
		bomb_timer -= 1
		messages.append("BOMB: %d ticks remaining!" % bomb_timer)
		if bomb_timer <= 0:
			messages.append("BOMB DETONATED — mission complete!")
			mission_state = "escaped"
			mission_complete.emit(true)

	# 11. Check win/lose
	if not player.is_alive():
		player_died.emit()

	# 12. Escape zone check: assassination needs commander dead first
	if mission_state == "has_intel":
		var etile = world[player.y][player.x] as Tile
		if etile.base_level >= 1:
			mission_state = "escaped"
			messages.append("MISSION COMPLETE!")
			mission_complete.emit(true)

	if mission_type == "assassination" and commander_eliminated:
		var etile2 = world[player.y][player.x] as Tile
		if etile2.base_level >= 1 and mission_state != "escaped":
			mission_state = "escaped"
			messages.append("MISSION COMPLETE — Commander eliminated and extracted!")
			mission_complete.emit(true)

	_log_messages(messages)
	tick_completed.emit(sim_tick, messages)

## Called by ResistanceOperativeAgent immediately after a secondary objective completes.
## Broadcasts log messages and emits signals so other systems can react.
func on_secondary_objective_completed(obj_type: String, pos: Vector2i, _tick: int) -> void:
	if mission_manager == null:
		return
	match obj_type:
		MissionObjective.TYPE_RESCUE_PRISONERS:
			var count: int = mission_manager.operatives_freed
			log_event("[MISSION] Prison breached — %d fighters freed and joining the assault!" % count)
			prisoners_freed.emit(count, pos)

		MissionObjective.TYPE_DESTROY_BARRACKS:
			reinforcement_queue = 0   # immediately cancel any pending spawns
			log_event("[MISSION] Barracks destroyed — enemy reinforcements permanently halted!")
			# Cascade: explosion panics guards and degrades their communication.
			# Guards take 12 ticks of chaos (can't execute deliberate movement)
			# and their radio quality drops to 50% of normal — slowing command
			# propagation and weakening coordinated response to the assault.
			for p_obj in patrols:
				var p := p_obj as PatrolAgent
				if not p.is_alive(): continue
				p.chaos_timer = maxi(p.chaos_timer, 12)
				p.communication_quality = maxf(0.15, p.communication_quality * 0.50)

		MissionObjective.TYPE_SABOTAGE_ARMORY:
			log_event("[MISSION] Armory sabotaged — enemy weapons degraded to %.0f%% effectiveness!" % \
				[mission_manager.enemy_weapon_modifier * 100.0])
			# Guards within 10 tiles of the armory are suppressed by the blast.
			for p_obj in patrols:
				var p := p_obj as PatrolAgent
				if not p.is_alive(): continue
				var dist: int = abs(p.x - pos.x) + abs(p.y - pos.y)
				if dist <= 10:
					p.chaos_timer    = maxi(p.chaos_timer, 8)
					p.suppressed     = true
					p.suppressed_until = Time.get_ticks_msec() + 2000.0

		MissionObjective.TYPE_CAPTURE_ARMORY:
			log_event("[MISSION] Armory captured — resistance weapons upgraded to %.0f%% effectiveness!" % \
				[mission_manager.resistance_weapon_modifier * 100.0])


## O(1) alive guard count — updated by record_kill and _spawn_reinforcement.
func alive_patrol_count() -> int:
	return _alive_patrol_cache


# Quietly remove up to n alive guards from the map (no loot, no incident) — used
# when the occupation can no longer pay its garrison and troops withdraw. Prefers
# roving street guards over site defenders.
func disband_guards(n: int) -> int:
	var removed: int = 0
	# Two passes: street/reserve first, then anyone.
	for prefer in [true, false]:
		for p_obj in patrols:
			if removed >= n:
				break
			var p := p_obj as PatrolAgent
			if not p.is_alive():
				continue
			if prefer and p.strategic_role == "":
				continue
			p.hp = 0
			_alive_patrol_cache = maxi(0, _alive_patrol_cache - 1)
			corpses.append({"x": p.x, "y": p.y})
			removed += 1
	return removed


func record_kill(patrol: PatrolAgent) -> void:
	_alive_patrol_cache = maxi(0, _alive_patrol_cache - 1)
	corpses.append({"x": patrol.x, "y": patrol.y})
	# Strategic substrate: a downed guard is overt resistance activity — it stokes
	# unrest and, if other guards are around to report it, feeds occupier intel.
	if strategic != null:
		strategic.report_incident(Vector2i(patrol.x, patrol.y), "guard_killed", "resistance", 0.22)
	# Strip the body for weapons — flows into the nearest safehouse stash.
	if arms != null:
		arms.loot_guard(patrol)
	if patrol.guard_group == "building":
		# Only queue reinforcements if the barracks hasn't been destroyed.
		if mission_manager == null or not mission_manager.reinforcement_disabled:
			if reinforcement_queue == 0:
				_reinforcement_timer = 6  # 6-tick delay before first reinforcement
			reinforcement_queue += 1
		if mission_manager != null:
			mission_manager.reinforcements_spawned += 1
	if patrol.id == commander_id:
		commander_eliminated = true
		log_event("Commander eliminated!")
	# Raise enemy readiness for a guard killed.
	if readiness != null:
		readiness.add(EnemyReadinessSystem.GAIN_GUARD_KILLED, "guard_killed", sim_tick)
	# Notify enemy command system — triggers chaos and command reorganisation.
	if enemy_cmd != null:
		enemy_cmd.register_guard_killed(patrol, sim_tick)

func _spawn_reinforcement() -> void:
	if world.is_empty():
		return
	# Find a road tile on the map border
	var border_tiles: Array = []
	for x in range(width):
		if (world[0][x] as Tile).terrain == "road":
			border_tiles.append(Vector2i(x, 0))
		if (world[height - 1][x] as Tile).terrain == "road":
			border_tiles.append(Vector2i(x, height - 1))
	for y in range(1, height - 1):
		if (world[y][0] as Tile).terrain == "road":
			border_tiles.append(Vector2i(0, y))
		if (world[y][width - 1] as Tile).terrain == "road":
			border_tiles.append(Vector2i(width - 1, y))
	if border_tiles.is_empty():
		return
	border_tiles.shuffle()
	var spawn = border_tiles[0]

	var cb = command_building_tile
	var dest = cb if cb != Vector2i(-1, -1) else Vector2i(width >> 1, height >> 1)

	var p = PatrolAgent.new(_next_patrol_id, spawn.x, spawn.y)
	_next_patrol_id += 1
	p.guard_group  = "building"
	p.guard_type   = "perimeter"
	p.suspicion    = 1.0
	p.belief.add_report(dest.x, dest.y, 0.75)
	p.current_action     = "pursue"
	p._action_commitment = Constants.ALERT_SEARCH_TICKS * 3
	p.randomize_action_params_for_exploration()
	# Simple route: from spawn to building centre
	p.patrol_route = [spawn, dest]
	patrols.append(p)
	_alive_patrol_cache += 1
	log_event("Reinforcement incoming from (%d,%d)!" % [spawn.x, spawn.y])

# Share the highest-confidence belief within each guard group.
# Simulates radio contact / shouted warnings between grouped guards.
# Result: if one building guard spots the player, every other building guard
# immediately updates their belief and their suspicion rises accordingly.
func _sync_group_beliefs() -> void:
	# Radio tower destroyed — guards are isolated; skip all cross-group sharing.
	if mission_manager != null and mission_manager.radio_disabled:
		return

	# Find the most confident belief per group
	var group_best: Dictionary = {}   # group_name → PatrolAgent
	for p_obj in patrols:
		var p = p_obj as PatrolAgent
		if not p.is_alive() or p.guard_group == "":
			continue
		var current = group_best.get(p.guard_group, null) as PatrolAgent
		if current == null or p.belief.confidence > current.belief.confidence:
			group_best[p.guard_group] = p

	# Broadcast best belief to every other member of the group
	for p_obj in patrols:
		var p = p_obj as PatrolAgent
		if not p.is_alive() or p.guard_group == "":
			continue
		var best = group_best.get(p.guard_group, null) as PatrolAgent
		if best == null or best == p:
			continue
		# Only relay if the group's intel is meaningfully better.
		# Radio transmission degrades confidence and widens the uncertainty area —
		# hearing about a contact is less reliable than seeing it yourself.
		if best.belief.confidence > p.belief.confidence + 0.15:
			p.inject_group_intel(best.belief.pos, best.belief.confidence * 0.55, best.belief.radius + 2.0)

# Force-alert all guards within SHOT_ALERT_RADIUS of a gunfight at (cx, cy).
# Belief is seeded toward (bx, by) — the known shooter position.
# The shot guard itself is excluded (it has on_hit_by_player called separately).
func alert_guards_near(cx: int, cy: int, bx: int, by: int, exclude_id: int = -1) -> void:
	for p_obj in patrols:
		var p = p_obj as PatrolAgent
		if not p.is_alive() or p.id == exclude_id:
			continue
		var dist = abs(p.x - cx) + abs(p.y - cy)
		if dist > Constants.SHOT_ALERT_RADIUS:
			continue
		# Confidence scales with proximity — guards right next to the shot get near-perfect intel
		var recv_conf = lerpf(0.60, 0.95, 1.0 - float(dist) / float(Constants.SHOT_ALERT_RADIUS))
		# Use force_alert for calm guards; inject_group_intel for already-alerted ones.
		if p.alert_state not in ["hunting", "sweeping"]:
			p.force_alert(bx, by, recv_conf, Constants.SHOT_NEARBY_HUNT_TICKS)
		else:
			p.inject_group_intel(Vector2(bx, by), recv_conf, 2.0)

# Full group radio broadcast — called when a guard confirms a visual sighting.
# Unlike alert_guards_near (range-limited) this reaches every guard in the
# same command group regardless of distance, modelling radio communication.
# Guards within GROUP_RADIO_ACTIVE_RADIUS receive force_alert (they actively
# converge); farther guards receive inject_group_intel (belief update + tier raise).
func broadcast_group_alert(source: PatrolAgent, bx: int, by: int, conf: float) -> void:
	for p_obj in patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive() or p == source:
			continue
		if p.command_group_id != source.command_group_id or p.command_group_id == -1:
			continue
		var dist: int = abs(p.x - source.x) + abs(p.y - source.y)
		if dist <= Constants.GROUP_RADIO_ACTIVE_RADIUS:
			# Close enough to respond immediately — converge on the sighting location.
			p.force_alert(bx, by, conf * 0.88, Constants.SHOT_NEARBY_HUNT_TICKS)
		else:
			# Distant guard — update belief and stay on heightened alert.
			p.inject_group_intel(Vector2(float(bx), float(by)), conf * 0.75, 3.0)
		# All group members know something serious happened regardless of distance.
		p.raise_alert_tier(2 if conf >= 0.70 else 1)

# Proximity voice relay — hunting / sweeping guards shout to any guard within
# SHOUT_RADIUS tiles regardless of group membership. The receiving guard's
# belief is updated (with a confidence cut for distance) and suspicion rises
# enough to immediately enter "curious" if they were on patrol.
func _sync_proximity_beliefs() -> void:
	const SHOUT_RADIUS:    int   = 6     # tiles — how far a guard's voice carries
	const RELAY_CONF_MULT: float = 0.72  # confidence reduction per shouted hop

	for broadcaster_obj in patrols:
		var b = broadcaster_obj as PatrolAgent
		if not b.is_alive() or not b.belief.is_active():
			continue
		if b.alert_state != "hunting" and b.alert_state != "sweeping":
			continue

		for p_obj in patrols:
			var p = p_obj as PatrolAgent
			if not p.is_alive() or p == b:
				continue
			var dist = abs(b.x - p.x) + abs(b.y - p.y)
			if dist > SHOUT_RADIUS:
				continue

			# Confidence degrades with distance — far away shouts are harder to hear
			var dist_frac = float(dist) / float(SHOUT_RADIUS)
			var recv_conf = b.belief.confidence * RELAY_CONF_MULT * (1.0 - dist_frac * 0.45)
			if recv_conf <= p.belief.confidence + 0.12:
				continue   # receiver already has equal or better intel

			# Inject as a report event; belief system fuses it with the guard's own evidence.
			p.inject_group_intel(b.belief.pos, recv_conf, b.belief.radius + 0.8)

func _update_player_knowledge() -> void:
	var r = Constants.PLAYER_VISION_RADIUS
	for dy in range(-r, r + 1):
		for dx in range(-r, r + 1):
			var tx = player.x + dx
			var ty = player.y + dy
			if not _in_bounds(tx, ty):
				continue
			if not LosSystem.has_los(player.x, player.y, tx, ty, world):
				continue
			var tile = world[ty][tx] as Tile
			var patrol_at = _patrol_at(tx, ty)
			player.knowledge.observe(tile, patrol_at, sim_tick)

func _patrol_at(tx: int, ty: int) -> PatrolAgent:
	for p in patrols:
		var pa = p as PatrolAgent
		if pa.x == tx and pa.y == ty and pa.is_alive():
			return pa
	return null

func _passive_effects() -> void:
	# Passive heal at hideout/base
	var tile = world[player.y][player.x] as Tile
	if tile.base_level >= 1 and player.hp < player.max_hp:
		player.heal(2)


# Post-generation sanity checks. Flood-fills passable tiles from the player start
# and verifies every objective's access tile is reachable. Logs warnings rather
# than failing — surfaces broken layouts during development without crashing.
func _validate_world() -> void:
	if world.is_empty():
		return
	var ps := Constants.PLAYER_START
	# Player spawn must be on passable ground.
	if not (world[ps.y][ps.x] as Tile).is_passable():
		push_warning("[VALIDATE] player start tile is not passable")

	var reach := _flood_reachable(ps)
	var issues: int = 0
	for b_obj in buildings:
		var b := b_obj as Dictionary
		var at: Vector2i = b.get("access_tile", Vector2i(-1, -1))
		if at.x < 0 or at.y < 0 or at.x >= width or at.y >= height:
			continue
		if not reach.has(at):
			push_warning("[VALIDATE] %s access tile %s unreachable from player start"
				% [b.get("type", "?"), str(at)])
			issues += 1
	if issues == 0:
		log_event("[VALIDATE] all %d objective sites reachable" % buildings.size())
	else:
		log_event("[VALIDATE] %d objective site(s) UNREACHABLE" % issues)


# Set of passable tiles reachable from `start` via 4-connectivity (Vector2i keys).
func _flood_reachable(start: Vector2i) -> Dictionary:
	var seen: Dictionary = {}
	if not (world[start.y][start.x] as Tile).is_passable():
		return seen
	var stack: Array = [start]
	seen[start] = true
	while not stack.is_empty():
		var p := stack.pop_back() as Vector2i
		for d in [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]:
			var n: Vector2i = p + (d as Vector2i)
			if n.x < 0 or n.x >= width or n.y < 0 or n.y >= height:
				continue
			if seen.has(n):
				continue
			if (world[n.y][n.x] as Tile).is_passable():
				seen[n] = true
				stack.append(n)
	return seen


# Drain MissionManager.pending_effects and apply each one physically.
func _drain_mission_effects() -> void:
	var mm := mission_manager as MissionManager
	if mm == null or mm.pending_effects.is_empty():
		return
	for eff_obj in mm.pending_effects:
		var eff := eff_obj as Dictionary
		match eff.get("type", ""):
			"remove_road_patrols":
				_remove_road_patrols(int(eff.get("data", 2)))
			"kill_guards_near":
				_kill_guards_near(eff.get("data", Vector2i(-1, -1)), 4)
	mm.pending_effects.clear()


# Kill up to `count` alive guards whose guard_group is "" (road / track beats —
# not assigned to a building perimeter).  Simulates patrols being recalled.
func _remove_road_patrols(count: int) -> void:
	var removed: int = 0
	for p_obj in patrols:
		if removed >= count:
			break
		var p := p_obj as PatrolAgent
		if p.is_alive() and p.guard_group == "":
			p.hp = 0
			record_kill(p)
			removed += 1
			log_event("Road patrol %d recalled / disbanded." % p.id)


# Kill all alive guards within `radius` Manhattan tiles of `pos`.
# Used for watchtower and checkpoint clearing.
func _kill_guards_near(pos: Vector2i, radius: int) -> void:
	if pos == Vector2i(-1, -1):
		return
	for p_obj in patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive():
			continue
		if abs(p.x - pos.x) + abs(p.y - pos.y) <= radius:
			p.hp = 0
			record_kill(p)
			log_event("Guard %d neutralised (site cleared)." % p.id)

func _log_messages(messages: Array) -> void:
	for msg in messages:
		event_log.append({"tick": sim_tick, "message": msg})
	# Keep last 200 entries
	if event_log.size() > 200:
		event_log = event_log.slice(event_log.size() - 200)

func log_event(message: String) -> void:
	event_log.append({"tick": sim_tick, "message": message})

func recent_events(count: int = 8) -> Array:
	return event_log.slice(maxi(0, event_log.size() - count))

## Current global enemy readiness [0..100].  0 if readiness system not active.
func get_readiness() -> float:
	return readiness.readiness if readiness != null else 0.0


## Current mission phase string.  Empty string if no mission manager.
func get_mission_phase() -> String:
	return mission_manager.phase if mission_manager != null else ""


func _in_bounds(x: int, y: int) -> bool:
	return x >= 0 and x < width and y >= 0 and y < height
