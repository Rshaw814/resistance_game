class_name GymWorld
extends RefCounted

## Lightweight self-contained 2D grid for headless gym scenarios.
##
## No dependency on GameWorld, Tile, or any scene-tree node.
## Provides:
##   - Tile grid (passable, cover, building, indoor flags)
##   - Bresenham line-of-sight
##   - Adjacency / pathfinding helpers
##   - Simple procedural map generators (open, rooms, corridors)
##   - Serialisation for logging / reproducibility

# ---------------------------------------------------------------------------
# Tile data (flat parallel arrays, indexed y*width+x)
# ---------------------------------------------------------------------------

var width:  int = 0
var height: int = 0

## 0 = open ground, 1 = wall/impassable
var _wall:     PackedByteArray
## Cover quality [0, 1]  (0.5 = partial, 1.0 = full)
var _cover:    PackedFloat32Array
## Building interior flag (1 = indoor)
var _building: PackedByteArray
## Objective spawn flag (gym places objectives on marked tiles)
var _obj_tile: PackedByteArray

var _size: int = 0
var _rng: RandomNumberGenerator = null

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

const WALL_COVER:     float = 1.0
const PARTIAL_COVER:  float = 0.5
const DEFAULT_COVER:  float = 0.0


# =============================================================================
# Construction helpers
# =============================================================================

func _init() -> void:
	_rng = RandomNumberGenerator.new()


## Initialise all arrays for a w×h grid.
func setup(w: int, h: int, seed: int = 0) -> void:
	width  = w
	height = h
	_size  = w * h
	_rng.seed = seed

	_wall.resize(_size)
	_cover.resize(_size)
	_building.resize(_size)
	_obj_tile.resize(_size)

	_wall.fill(0)
	_cover.fill(0.0)
	_building.fill(0)
	_obj_tile.fill(0)


# =============================================================================
# Tile accessors
# =============================================================================

func _idx(x: int, y: int) -> int:
	return y * width + x


func in_bounds(x: int, y: int) -> bool:
	return x >= 0 and x < width and y >= 0 and y < height


func is_passable(x: int, y: int) -> bool:
	if not in_bounds(x, y): return false
	return _wall[_idx(x, y)] == 0


func is_wall(x: int, y: int) -> bool:
	if not in_bounds(x, y): return true
	return _wall[_idx(x, y)] != 0


func cover_at(x: int, y: int) -> float:
	if not in_bounds(x, y): return 0.0
	return _cover[_idx(x, y)]


func is_building(x: int, y: int) -> bool:
	if not in_bounds(x, y): return false
	return _building[_idx(x, y)] != 0


func is_obj_tile(x: int, y: int) -> bool:
	if not in_bounds(x, y): return false
	return _obj_tile[_idx(x, y)] != 0


func set_wall(x: int, y: int, v: bool) -> void:
	if not in_bounds(x, y): return
	_wall[_idx(x, y)] = 1 if v else 0


func set_cover(x: int, y: int, v: float) -> void:
	if not in_bounds(x, y): return
	_cover[_idx(x, y)] = clampf(v, 0.0, 1.0)


func set_building(x: int, y: int, v: bool) -> void:
	if not in_bounds(x, y): return
	_building[_idx(x, y)] = 1 if v else 0


func set_obj_tile(x: int, y: int, v: bool) -> void:
	if not in_bounds(x, y): return
	_obj_tile[_idx(x, y)] = 1 if v else 0


# =============================================================================
# Line of sight (Bresenham)
# =============================================================================

## Returns true if there is unobstructed LOS from (x0,y0) to (x1,y1).
## Walls block LOS; cover does not (it only reduces detection probability).
func has_los(x0: int, y0: int, x1: int, y1: int) -> bool:
	var dx := absi(x1 - x0)
	var dy := absi(y1 - y0)
	var sx := 1 if x0 < x1 else -1
	var sy := 1 if y0 < y1 else -1
	var err := dx - dy
	var cx := x0
	var cy := y0

	while true:
		if cx == x1 and cy == y1:
			return true
		# Check this cell for blocking — don't block at the source tile
		if not (cx == x0 and cy == y0) and is_wall(cx, cy):
			return false
		var e2 := 2 * err
		if e2 > -dy:
			err -= dy
			cx += sx
		if e2 < dx:
			err += dx
			cy += sy

	return true  # unreachable


## Return all cells visible from (ox, oy) within radius using Bresenham casts.
## cover_reduction: if > 0, cells behind cover reduce the returned confidence.
## Returns Array of {x, y, distance, confidence, cover}.
func get_visible_cells(ox: int, oy: int, radius: int,
		cover_reduction: float = 0.3) -> Array:
	var out: Array = []
	var r2 := radius * radius
	for dy in range(-radius, radius + 1):
		for dx in range(-radius, radius + 1):
			if dx * dx + dy * dy > r2: continue
			var tx := ox + dx
			var ty := oy + dy
			if not in_bounds(tx, ty): continue
			if not has_los(ox, oy, tx, ty): continue
			var dist := sqrt(float(dx * dx + dy * dy))
			var cov  := cover_at(tx, ty)
			var conf := clampf(1.0 - cov * cover_reduction, 0.1, 1.0)
			out.append({"x": tx, "y": ty, "distance": dist,
				"confidence": conf, "cover": cov})
	return out


## Simpler bool-only LOS check list (all passable cells in radius with LOS).
func get_los_set(ox: int, oy: int, radius: int) -> Array:
	var out: Array = []
	var r2 := radius * radius
	for dy in range(-radius, radius + 1):
		for dx in range(-radius, radius + 1):
			if dx * dx + dy * dy > r2: continue
			var tx := ox + dx
			var ty := oy + dy
			if not in_bounds(tx, ty): continue
			if has_los(ox, oy, tx, ty):
				out.append(Vector2i(tx, ty))
	return out


# =============================================================================
# Adjacency
# =============================================================================

const DIRS_4: Array = [
	Vector2i(1, 0), Vector2i(-1, 0),
	Vector2i(0, 1), Vector2i(0, -1),
]
const DIRS_8: Array = [
	Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1),
	Vector2i(1, 1), Vector2i(-1, 1), Vector2i(1, -1), Vector2i(-1, -1),
]

## Return passable 4-connected neighbours.
func passable_neighbours(x: int, y: int) -> Array:
	var out: Array = []
	for d in DIRS_4:
		var dv := d as Vector2i
		var nx: int = x + dv.x
		var ny: int = y + dv.y
		if is_passable(nx, ny):
			out.append(Vector2i(nx, ny))
	return out


## BFS shortest path. Returns Array[Vector2i] (empty = no path).
## max_steps: safety cap (default 500).
func find_path(x0: int, y0: int, x1: int, y1: int,
		max_steps: int = 500) -> Array:
	if not is_passable(x0, y0) or not is_passable(x1, y1):
		return []
	if x0 == x1 and y0 == y1:
		return [Vector2i(x0, y0)]

	var queue: Array = [Vector2i(x0, y0)]
	var parent: Dictionary = { Vector2i(x0, y0): Vector2i(-1, -1) }
	var steps := 0
	var goal  := Vector2i(x1, y1)

	while not queue.is_empty() and steps < max_steps:
		steps += 1
		var cur: Vector2i = queue.pop_front()
		if cur == goal:
			# Reconstruct path
			var path: Array = []
			var c := goal
			while c != Vector2i(-1, -1):
				path.push_front(c)
				c = parent[c] as Vector2i
			return path
		for nb in passable_neighbours(cur.x, cur.y):
			var nv := nb as Vector2i
			if not parent.has(nv):
				parent[nv] = cur
				queue.append(nv)

	return []   # no path found


## Manhattan distance.
func manhattan(x0: int, y0: int, x1: int, y1: int) -> int:
	return absi(x1 - x0) + absi(y1 - y0)


## Chebyshev distance (8-dir movement).
func chebyshev(x0: int, y0: int, x1: int, y1: int) -> int:
	return maxi(absi(x1 - x0), absi(y1 - y0))


# =============================================================================
# Random tile selection
# =============================================================================

## Return a random passable tile.
func random_passable(rng: RandomNumberGenerator = null) -> Vector2i:
	var r := rng if rng != null else _rng
	for _i in range(500):
		var x := r.randi_range(0, width - 1)
		var y := r.randi_range(0, height - 1)
		if is_passable(x, y):
			return Vector2i(x, y)
	return Vector2i(0, 0)


## Return a random passable tile at least min_dist from (ox,oy).
func random_passable_far(ox: int, oy: int, min_dist: int,
		rng: RandomNumberGenerator = null) -> Vector2i:
	var r := rng if rng != null else _rng
	for _i in range(1000):
		var x := r.randi_range(0, width - 1)
		var y := r.randi_range(0, height - 1)
		if is_passable(x, y) and manhattan(ox, oy, x, y) >= min_dist:
			return Vector2i(x, y)
	return random_passable(r)


## Return all passable tiles in a rectangle.
func passable_in_rect(rx0: int, ry0: int, rx1: int, ry1: int) -> Array:
	var out: Array = []
	for cy in range(ry0, ry1 + 1):
		for cx in range(rx0, rx1 + 1):
			if is_passable(cx, cy):
				out.append(Vector2i(cx, cy))
	return out


# =============================================================================
# Procedural map generators
# =============================================================================

## Open field with border walls.
func generate_open(w: int, h: int, seed: int = 0) -> void:
	setup(w, h, seed)
	for y in range(h):
		for x in range(w):
			if x == 0 or y == 0 or x == w - 1 or y == h - 1:
				set_wall(x, y, true)


## Rooms-and-corridors map.
## Params are tuned for small gym maps (8–32 tiles).
func generate_rooms(w: int, h: int, seed: int = 0,
		room_count: int = 5, min_room: int = 3, max_room: int = 7) -> void:
	setup(w, h, seed)
	# Fill everything with walls, then carve rooms
	for i in range(_size):
		_wall[i] = 1

	var rooms: Array = []
	for _r in range(room_count * 6):
		if rooms.size() >= room_count:
			break
		var rw  := _rng.randi_range(min_room, max_room)
		var rh  := _rng.randi_range(min_room, max_room)
		var rx  := _rng.randi_range(1, w - rw - 1)
		var ry  := _rng.randi_range(1, h - rh - 1)
		# Check overlap
		var overlap := false
		for prev in rooms:
			var p := prev as Dictionary
			if rx < p.x + p.w + 1 and rx + rw + 1 > p.x \
					and ry < p.y + p.h + 1 and ry + rh + 1 > p.y:
				overlap = true
				break
		if overlap: continue
		rooms.append({"x": rx, "y": ry, "w": rw, "h": rh})
		# Carve room
		for cy in range(ry, ry + rh):
			for cx in range(rx, rx + rw):
				set_wall(cx, cy, false)
				set_building(cx, cy, true)
		# Mark room tiles as obj candidates
		set_obj_tile(rx + rw / 2, ry + rh / 2, true)

	# Connect rooms with corridors (in order)
	for i in range(rooms.size() - 1):
		var a := rooms[i]   as Dictionary
		var b := rooms[i+1] as Dictionary
		var ax: int = int(a.get("x", 0)) + int(a.get("w", 4)) / 2
		var ay: int = int(a.get("y", 0)) + int(a.get("h", 4)) / 2
		var bx: int = int(b.get("x", 0)) + int(b.get("w", 4)) / 2
		var by: int = int(b.get("y", 0)) + int(b.get("h", 4)) / 2
		_carve_corridor(ax, ay, bx, by)


## L-shaped corridor between two centre points (horizontal then vertical).
func _carve_corridor(x0: int, y0: int, x1: int, y1: int) -> void:
	var cx := x0
	while cx != x1:
		if in_bounds(cx, y0):
			set_wall(cx, y0, false)
		cx += 1 if x1 > x0 else -1
	var cy := y0
	while cy != y1:
		if in_bounds(x1, cy):
			set_wall(x1, cy, false)
		cy += 1 if y1 > y0 else -1
	if in_bounds(x1, y1):
		set_wall(x1, y1, false)


## Scatter random cover tiles on passable ground.
func add_cover_scatter(density: float = 0.08, seed: int = 0) -> void:
	var r := RandomNumberGenerator.new()
	r.seed = seed
	for y in range(height):
		for x in range(width):
			if is_passable(x, y) and not is_building(x, y):
				if r.randf() < density:
					set_cover(x, y, PARTIAL_COVER)


## Set cover=1.0 on all wall-adjacent passable tiles (natural cover from walls).
func add_wall_adjacent_cover() -> void:
	for y in range(height):
		for x in range(width):
			if not is_passable(x, y): continue
			for d in DIRS_4:
				if is_wall(x + d.x, y + d.y):
					set_cover(x, y, PARTIAL_COVER)
					break


# =============================================================================
# Serialisation (for logging)
# =============================================================================

## Compact JSON-able dict for recording the map layout.
func to_dict() -> Dictionary:
	var walls: Array = []
	for i in range(_size):
		if _wall[i] != 0:
			walls.append(i)
	var covers: Dictionary = {}
	for i in range(_size):
		if _cover[i] > 0.001:
			covers[str(i)] = snappedf(_cover[i], 0.01)
	return {
		"width": width, "height": height,
		"walls": walls, "covers": covers,
	}


## Debug string showing wall layout (# = wall, . = open).
func to_ascii(actors: Dictionary = {}) -> String:
	var lines: PackedStringArray = []
	for y in range(height):
		var row := ""
		for x in range(width):
			var key := "%d,%d" % [x, y]
			if actors.has(key):
				row += str(actors[key])
			elif is_wall(x, y):
				row += "#"
			elif cover_at(x, y) >= PARTIAL_COVER:
				row += "+"
			elif is_building(x, y):
				row += "_"
			else:
				row += "."
		lines.append(row)
	return "\n".join(lines)
