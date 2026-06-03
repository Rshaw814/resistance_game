class_name DangerMapSystem
extends RefCounted

# ============================================================================
# Lightweight tile danger scoring for the AI operative.
#
# Uses known/recently-seen guard positions — NOT hidden true state.
# Expensive full-map LOS is avoided: LOS is only checked per-tile on demand,
# and only for guards within LOS_CHECK_DIST tiles.
#
# External code calls danger_at() for specific candidate tiles, not the whole
# map. A* in ResistanceOperativeAgent calls it once per expanded node.
# ============================================================================

# How much each alert state multiplies the base danger contribution.
const ALERT_WEIGHTS: Dictionary = {
	"patrol":          1.0,
	"curious":         2.2,
	"sweeping":        3.5,
	"cautious_return": 1.8,
	"hunting":         6.0,
}

# Extra danger added when the guard has LOS to the tile being scored.
const LOS_PENALTY:    float = 2.5

# Only LOS-check guards within this distance (Manhattan tiles).
# Keeps per-tile cost acceptable inside A*.
const LOS_CHECK_DIST: int = 9

# Minimum distance divisor so point-blank guards don't produce infinite danger.
const MIN_DIST: float = 0.8

# ---- Public API -------------------------------------------------------------

# Score a single tile.  Lower = safer for the operative.
# known_guards: Array of {x, y, alert, id, last_tick}
func danger_at(gx: int, gy: int, world: Array,
		known_guards: Array) -> float:
	var danger: float = 0.0
	for entry in known_guards:
		var px:    int    = entry["x"]
		var py:    int    = entry["y"]
		var dist:  int    = abs(gx - px) + abs(gy - py)
		var alert: String = entry.get("alert", "patrol")
		var weight: float = ALERT_WEIGHTS.get(alert, 1.0)
		danger += weight / maxf(float(dist), MIN_DIST)
		# LOS check only for nearby, meaningful threats.
		if dist <= LOS_CHECK_DIST and dist > 0:
			if LosSystem.has_los(gx, gy, px, py, world):
				danger += LOS_PENALTY * (weight / maxf(float(dist), 1.0))
	return danger

# Return the maximum danger score among a list of Vector2i tiles.
# Used to quickly assess whether a path is safe before committing to it.
func max_path_danger(tiles: Array, world: Array,
		known_guards: Array) -> float:
	var peak: float = 0.0
	for tile in tiles:
		var v := tile as Vector2i
		peak = maxf(peak, danger_at(v.x, v.y, world, known_guards))
	return peak

# Identify the safest adjacent passable tile (used for hide-in-place logic).
func safest_adjacent(gx: int, gy: int, world: Array,
		known_guards: Array) -> Vector2i:
	var dirs: Array[Vector2i] = [
		Vector2i(1, 0), Vector2i(-1, 0),
		Vector2i(0, 1), Vector2i(0, -1),
	]
	var best_pos:    Vector2i = Vector2i(gx, gy)
	var best_danger: float    = danger_at(gx, gy, world, known_guards)

	for d in dirs:
		var nx: int = gx + d.x
		var ny: int = gy + d.y
		if nx < 0 or nx >= Constants.GRID_W or ny < 0 or ny >= Constants.GRID_H:
			continue
		if not _tile_passable(nx, ny, world):
			continue
		var d_score := danger_at(nx, ny, world, known_guards)
		if d_score < best_danger:
			best_danger = d_score
			best_pos    = Vector2i(nx, ny)
	return best_pos

func _tile_passable(gx: int, gy: int, world: Array) -> bool:
	if gy < 0 or gy >= world.size():
		return false
	var row := world[gy] as Array
	if gx < 0 or gx >= row.size():
		return false
	return (row[gx] as Tile).is_passable()
