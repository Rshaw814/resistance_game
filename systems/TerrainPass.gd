extends Node

# TerrainPass — noise-based heightmap applied to the world grid before 3D rendering.
#
# All noise and flattening values live in `params` so they can be extracted into
# a training dataset, rated by the user, and optimised via learned models later.
#
# Calling convention (GameWorld.generate):
#   TerrainPass.apply(world, archetype, width, height)
#
# Tile.height values are in abstract "height units" (0.0 = flat).
# Constants.HILL_SCALE converts them to metres; larger amplitude = taller hills.


# =============================================================================
# Learnable parameters
# =============================================================================

var params: Dictionary = {
	# Noise shape
	"frequency":   0.018,   # lower = broader, more rolling hills (large map)
	"amplitude":   1.5,     # height units; ×HILL_SCALE → modest hills while render/nav stabilise
	"octaves":     4,
	"lacunarity":  2.1,
	"gain":        0.55,

	# Per-archetype flatten strength (0 = untouched terrain, 1 = perfectly flat).
	# Cities grade earth heavily; rural land keeps natural contours.
	"flatten": {
		"suburban":      0.30,
		"urban":         0.82,
		"industrial":    0.72,
		"military_camp": 0.65,
		"rural":         0.0,    # no flatten — full natural terrain
		"region":        0.0,    # region run — handled per-zone below
	},

	# Region radial flatten — only the urban core is graded flat.  Strength is
	# full inside `region_flat_radius_frac` of the map half-extent, then falls
	# to zero by `region_falloff_frac`, leaving all surrounding terrain natural.
	"region_centre_flatten":   0.92,
	"region_flat_radius_frac": 0.10,   # only the dense city core grades flat
	"region_falloff_frac":     0.22,   # rural beyond this keeps full natural hills
}


# =============================================================================
# Public API
# =============================================================================

## Apply heightmap to every tile in `world`.
## For "region" archetype, flatten is radially weighted (strong at centre = urban core).
func apply(world: Array, archetype: String, w: int, h: int) -> void:
	var noise := FastNoiseLite.new()
	noise.noise_type        = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	noise.seed              = randi()
	noise.frequency         = float(params["frequency"])
	noise.fractal_octaves   = int(params["octaves"])
	noise.fractal_lacunarity = float(params["lacunarity"])
	noise.fractal_gain      = float(params["gain"])

	var amp: float = float(params["amplitude"])

	# Write raw noise height to every tile
	for y in range(h):
		for x in range(w):
			var raw: float = (noise.get_noise_2d(float(x), float(y)) + 1.0) * 0.5
			(world[y][x] as Tile).height = raw * amp

	# Flatten based on archetype
	var flatten_table := params["flatten"] as Dictionary
	if archetype == "region":
		_flatten_radial(world, w, h)
	else:
		var strength: float = float(flatten_table.get(archetype, 0.0))
		if strength > 0.0:
			_flatten_uniform(world, strength, w, h)


# =============================================================================
# Flattening helpers
# =============================================================================

# Lerp every tile toward the map-wide median by `strength`.
func _flatten_uniform(world: Array, strength: float, w: int, h: int) -> void:
	var median: float = _map_median(world, w, h)
	for row in world:
		for t_obj in row:
			var t := t_obj as Tile
			t.height = lerpf(t.height, median, strength)


# For region maps: flatten ONLY the urban core into a graded plateau, leaving
# the ring and rural terrain fully natural so hills read with strong contrast.
# Tiles are pulled toward the core's own average height (a realistic graded pad),
# not the map median — so the city sits level without dragging the whole map flat.
func _flatten_radial(world: Array, w: int, h: int) -> void:
	var cx: float       = float(w) * 0.5
	var cy: float       = float(h) * 0.5
	var half: float     = minf(cx, cy)
	var r_flat: float   = half * float(params["region_flat_radius_frac"])
	var r_zero: float   = half * float(params["region_falloff_frac"])
	var s_max:  float   = float(params["region_centre_flatten"])

	# Core target = average height within the flat radius (the graded pad level).
	var sum: float = 0.0
	var n:   int   = 0
	for y in range(h):
		for x in range(w):
			var d: float = sqrt(float((x - cx) * (x - cx) + (y - cy) * (y - cy)))
			if d <= r_flat:
				sum += (world[y][x] as Tile).height
				n   += 1
	var core_target: float = (sum / float(n)) if n > 0 else 0.0

	for y in range(h):
		for x in range(w):
			var d: float = sqrt(float((x - cx) * (x - cx) + (y - cy) * (y - cy)))
			if d >= r_zero:
				continue   # outside falloff — leave natural
			var falloff: float = 1.0
			if d > r_flat:
				falloff = 1.0 - (d - r_flat) / maxf(r_zero - r_flat, 0.001)
			var strength: float = s_max * clampf(falloff, 0.0, 1.0)
			var t := world[y][x] as Tile
			t.height = lerpf(t.height, core_target, strength)


func _map_median(world: Array, w: int, h: int) -> float:
	var heights: Array = []
	heights.resize(w * h)
	var i: int = 0
	for row in world:
		for t_obj in row:
			heights[i] = (t_obj as Tile).height
			i += 1
	heights.sort()
	return float(heights[heights.size() / 2])
