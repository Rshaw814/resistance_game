extends Node

# WorldGenBase — shared primitives for all world-generation archetypes.
#
# NOT an autoload.  Concrete generators (WorldGenSystem, WorldGenIndustrial)
# are autoloads that `extends "res://systems/WorldGenBase.gd"` and inherit
# these helpers.  Only logic that is genuinely shared by more than one
# archetype lives here — archetype-specific layout stays in the subclass.
#
# This base grew out of two working archetypes (suburban + industrial), so its
# contents are proven-shared rather than speculative.  It is the foundation the
# future data-driven config layer will plug into.

# =============================================================================
# Grid helpers
# =============================================================================

## Allocate a fresh w×h tile grid, all "open" terrain.
func _blank_world(w: int, h: int) -> Array:
	var world: Array = []
	for y in range(h):
		var row: Array = []
		for x in range(w):
			row.append(Tile.new(x, y, "open"))
		world.append(row)
	return world


## Bounds check against a (possibly ragged) tile grid.
func _in_bounds(x: int, y: int, world: Array) -> bool:
	return y >= 0 and y < world.size() \
		and x >= 0 and x < (world[y] as Array).size()


# =============================================================================
# Route helpers
# =============================================================================

## Build a clockwise loop of tiles around the rectangle [lo_x..hi_x, lo_y..hi_y]
## and return only the passable tiles on it.  Used to lay perimeter/patrol
## routes that automatically skip walls, fences, and buildings on the line.
func _rect_perimeter_route(world: Array,
		lo_x: int, lo_y: int, hi_x: int, hi_y: int) -> Array:
	var route: Array = []
	for x in range(lo_x, hi_x + 1):
		route.append(Vector2i(x, lo_y))
	for y in range(lo_y + 1, hi_y + 1):
		route.append(Vector2i(hi_x, y))
	for x in range(hi_x - 1, lo_x - 1, -1):
		route.append(Vector2i(x, hi_y))
	for y in range(hi_y - 1, lo_y, -1):
		route.append(Vector2i(lo_x, y))

	var clean: Array = []
	for p_obj in route:
		var p := p_obj as Vector2i
		if _in_bounds(p.x, p.y, world) and (world[p.y][p.x] as Tile).is_passable():
			clean.append(p)
	return clean
