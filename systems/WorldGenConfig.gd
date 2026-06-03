extends RefCounted

# NOTE: intentionally NO `class_name`.  A freshly-added global class isn't in
# Godot's class cache until an editor import pass, so it fails to resolve in
# headless runs.  Everything references this script via preload() instead.
# The static factories instantiate via a runtime load() (NOT a self-preload
# const, which would be a cyclic parse-time dependency) — fully headless-safe.

const _PATH := "res://systems/WorldGenConfig.gd"

# WorldGenConfig — data description of a generated environment.
#
# This is the "what" that drives the generator's "how".  A generator reads a
# config and lays out the world accordingly; producing a NEW environment is
# therefore a matter of authoring a new config (or tweaking ranges), not writing
# new placement code.  Configs are plain data built by the static presets below.
#
# District biomes map the four map quadrants to a biome name the filler
# understands: "warehouse" | "container" | "office" | "logistics".  Swapping the
# biome mix is the single biggest lever on how a map feels.

var name: String = "industrial"

# ---- Floor & perimeter ------------------------------------------------------
var floor_terrain:       String = "concrete"
var perimeter_terrain:   String = "fence"     # "" disables the perimeter ring
var fence_inset:         int    = 1
var gate_half:           int    = 1
var center_clear_radius: int    = 8           # keep buildings this far from HQ

# ---- Roads / lanes ----------------------------------------------------------
var border_road:        bool  = true
var loading_lane_fracs: Array = [0.25, 0.75]  # road lanes at these axis fractions

# ---- Fill density -----------------------------------------------------------
var fill_step:     int = 4                    # candidate grid spacing (smaller = denser)
var max_buildings: int = 16                   # warehouse + office cap

# ---- District → biome (per quadrant) ----------------------------------------
var district_biomes: Dictionary = {
	"nw": "office", "ne": "warehouse",
	"sw": "container", "se": "logistics",
}

# ---- Warehouse biome --------------------------------------------------------
var warehouse_sizes: Array = [
	Vector2i(5, 6), Vector2i(6, 4), Vector2i(4, 6),
	Vector2i(5, 4), Vector2i(4, 4), Vector2i(4, 3),
]
var warehouse_guard_min_area: int  = 16
var loading_docks:            bool = true

# ---- Office biome -----------------------------------------------------------
var office_sizes:  Array = [Vector2i(3, 3), Vector2i(3, 4), Vector2i(4, 3)]
var office_chance: float = 0.45               # fraction of office-zone slots used
var parking_lots:  bool  = true

# ---- Container biome --------------------------------------------------------
var container_shapes: Array = [
	Vector2i(2, 2), Vector2i(3, 2), Vector2i(2, 3),
	Vector2i(1, 3), Vector2i(3, 1), Vector2i(3, 3),
]
var container_skip_chance: float = 0.35       # chance to drop a corner (L-shapes)

# ---- Logistics biome (warehouse / container mix) ----------------------------
var logistics_warehouse_chance: float = 0.6

# ---- Rail spur --------------------------------------------------------------
var rail_chance: float   = 0.45
var rail_y_band: Vector2 = Vector2(0.62, 0.72)

# ---- Guards -----------------------------------------------------------------
var perimeter_guard_count: int = 4


# =============================================================================
# Presets — each is a distinct industrial environment built from the same code.
# =============================================================================

## Balanced industrial park (the original baseline — behaviour unchanged).
static func industrial():
	return load(_PATH).new()


## Dense container port: storage-dominated, tightly packed, rail almost always
## present, very few offices.  Reads as a cramped logistics terminal.
static func dense_port():
	var c = load(_PATH).new()
	c.name = "dense_port"
	c.fill_step = 3
	c.max_buildings = 22
	c.district_biomes = {
		"nw": "container", "ne": "logistics",
		"sw": "container", "se": "logistics",
	}
	c.rail_chance = 0.90
	c.container_skip_chance = 0.20
	c.office_chance = 0.20
	c.logistics_warehouse_chance = 0.45      # more containers in the mix
	c.warehouse_sizes = [
		Vector2i(6, 6), Vector2i(6, 5), Vector2i(5, 6), Vector2i(5, 5),
	]
	return c


## Sparse storage depot: big open lots, scattered large sheds, little clutter,
## no rail.  Reads as a quiet out-of-town depot.
static func storage_depot():
	var c = load(_PATH).new()
	c.name = "storage_depot"
	c.fill_step = 6
	c.max_buildings = 10
	c.district_biomes = {
		"nw": "office", "ne": "warehouse",
		"sw": "warehouse", "se": "warehouse",
	}
	c.rail_chance = 0.15
	c.office_chance = 0.35
	c.warehouse_sizes = [Vector2i(6, 6), Vector2i(6, 5), Vector2i(5, 5)]
	return c


## Look up a preset by name; falls back to balanced industrial.
static func preset(preset_name: String):
	match preset_name:
		"dense_port":    return dense_port()
		"storage_depot": return storage_depot()
		_:               return industrial()
