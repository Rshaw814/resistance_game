extends Node

# Bresenham line-of-sight through terrain opacity.

func has_los(ax: int, ay: int, bx: int, by: int, world: Array) -> bool:
	var points = _bresenham(ax, ay, bx, by)
	if points.size() <= 1:
		return true

	var opacity_sum: float = 0.0

	# Iterate every step of the path including the last (so diagonal corner checks
	# run even when the endpoint is only one tile away), but only accumulate
	# opacity for intermediate tiles — the endpoint is the player/target tile.
	for i in range(1, points.size()):
		var pt:   Vector2i = points[i]
		var prev: Vector2i = points[i - 1]

		# --- Diagonal corner check -------------------------------------------
		# Bresenham skips the two tiles that share a corner with a diagonal step.
		# Without this, guards see through building edges when approaching at 45°.
		if pt.x != prev.x and pt.y != prev.y:
			# hc: same column as the new point, same row as the old
			# vc: same column as the old point, same row as the new
			var hc = Vector2i(pt.x, prev.y)
			var vc = Vector2i(prev.x, pt.y)
			if _in_bounds(hc.x, hc.y, world) and \
					(world[hc.y][hc.x] as Tile).los_opacity() >= 1.0:
				return false
			if _in_bounds(vc.x, vc.y, world) and \
					(world[vc.y][vc.x] as Tile).los_opacity() >= 1.0:
				return false

		# --- Intermediate tile opacity (skip the endpoint) -------------------
		if i < points.size() - 1:
			if not _in_bounds(pt.x, pt.y, world):
				return false
			opacity_sum += (world[pt.y][pt.x] as Tile).los_opacity()
			if opacity_sum >= 1.0:
				return false

	return true

# Debug: print every tile on the Bresenham path with terrain + opacity, then
# return whether LOS is open. Call from PatrolManager3D with the L key.
func debug_los(ax: int, ay: int, bx: int, by: int, world: Array, guard_id: int) -> bool:
	var points = _bresenham(ax, ay, bx, by)
	print("=== LOS debug: guard %d (%d,%d) → player (%d,%d)  path_len=%d ===" \
		% [guard_id, ax, ay, bx, by, points.size()])

	var opacity_sum: float = 0.0
	var blocked      = false
	var block_reason = ""

	for i in range(1, points.size()):
		var pt:   Vector2i = points[i]
		var prev: Vector2i = points[i - 1]

		# Diagonal corner check
		if pt.x != prev.x and pt.y != prev.y:
			for corner in [Vector2i(pt.x, prev.y), Vector2i(prev.x, pt.y)]:
				if _in_bounds(corner.x, corner.y, world):
					var ct = world[corner.y][corner.x] as Tile
					var co = ct.los_opacity()
					print("  corner (%d,%d) terrain='%s' opacity=%.2f%s" \
						% [corner.x, corner.y, ct.terrain, co,
						   " ← BLOCKED (corner)" if co >= 1.0 else ""])
					if co >= 1.0 and not blocked:
						blocked      = true
						block_reason = "corner (%d,%d) terrain='%s'" \
							% [corner.x, corner.y, ct.terrain]

		# Intermediate tile (skip endpoint)
		if i < points.size() - 1:
			if not _in_bounds(pt.x, pt.y, world):
				print("  [%d] (%d,%d) OUT OF BOUNDS ← BLOCKED" % [i, pt.x, pt.y])
				if not blocked:
					blocked      = true
					block_reason = "out of bounds at (%d,%d)" % [pt.x, pt.y]
				continue
			var t = world[pt.y][pt.x] as Tile
			opacity_sum += t.los_opacity()
			print("  [%d] (%d,%d) terrain='%s' opacity=%.2f  cumulative=%.2f%s" \
				% [i, pt.x, pt.y, t.terrain, t.los_opacity(), opacity_sum,
				   " ← BLOCKED (cumulative)" if opacity_sum >= 1.0 and not blocked else ""])
			if opacity_sum >= 1.0 and not blocked:
				blocked      = true
				block_reason = "cumulative opacity at (%d,%d) terrain='%s'" \
					% [pt.x, pt.y, t.terrain]
		else:
			# Endpoint
			if _in_bounds(pt.x, pt.y, world):
				var t = world[pt.y][pt.x] as Tile
				print("  [%d] (%d,%d) terrain='%s'  ← ENDPOINT (player)" \
					% [i, pt.x, pt.y, t.terrain])

	if blocked:
		print("  RESULT: BLOCKED by %s" % block_reason)
	else:
		print("  RESULT: OPEN — guard CAN see player!")
	return not blocked

# Returns cumulative cover value along the line (for ranged attack penalties)
func line_cover_bonus(ax: int, ay: int, bx: int, by: int, world: Array) -> float:
	var points = _bresenham(ax, ay, bx, by)
	var total: float = 0.0
	for i in range(1, points.size()):
		var pt: Vector2i = points[i]
		if not _in_bounds(pt.x, pt.y, world):
			break
		total += (world[pt.y][pt.x] as Tile).cover_value()
	return minf(total, 0.9)

func in_vision_arc(viewer_dx: int, viewer_dy: int, target_x: int, target_y: int,
		from_x: int, from_y: int, arc_deg: float) -> bool:
	if viewer_dx == 0 and viewer_dy == 0:
		return true
	var to_target = Vector2(target_x - from_x, target_y - from_y)
	if to_target.length_squared() < 0.001:
		return true
	var facing = Vector2(viewer_dx, viewer_dy).normalized()
	var cos_half = cos(deg_to_rad(arc_deg * 0.5))
	return facing.dot(to_target.normalized()) >= cos_half

func patrol_can_see(patrol: PatrolAgent, player: PlayerState, world: Array) -> bool:
	# Player is fully behind cover — the wall tile physically blocks sight.
	if player.is_in_cover and not player.is_peeking:
		return false
	var dist = abs(patrol.x - player.x) + abs(patrol.y - player.y)
	if dist > patrol.vision_radius():
		return false
	# Peripheral awareness: within 2 tiles the arc check is skipped.
	# A guard notices movement right beside them even without turning to look.
	if dist > 2:
		if not in_vision_arc(patrol.facing_dx, patrol.facing_dy, player.x, player.y,
				patrol.x, patrol.y, patrol.vision_arc_deg()):
			return false
	# Block LOS when the player is on a different floor (slab between them).
	# Guard body centre is ~0.75 m.  If the player's 3D body centre is more than
	# 1.8 m above that, a floor slab separates them — sight is physically blocked.
	if absf(GameWorld.player_body_3d_y - 0.75) > 1.8:
		return false
	return has_los(patrol.x, patrol.y, player.x, player.y, world)

func flanking_multiplier(attacker_dx: int, attacker_dy: int,
		target_facing_dx: int, target_facing_dy: int) -> float:
	if target_facing_dx == 0 and target_facing_dy == 0:
		return 1.0
	var attack_dir = Vector2(attacker_dx, attacker_dy).normalized()
	var target_fwd = Vector2(target_facing_dx, target_facing_dy).normalized()
	var dot = attack_dir.dot(target_fwd)
	if dot > 0.5:
		return Constants.COMBAT_REAR_MULTIPLIER
	elif dot > -0.3:
		return Constants.COMBAT_FLANK_MULTIPLIER
	return 1.0

func _bresenham(x0: int, y0: int, x1: int, y1: int) -> Array:
	var points: Array = []
	var dx = abs(x1 - x0)
	var dy = abs(y1 - y0)
	var sx = 1 if x0 < x1 else -1
	var sy = 1 if y0 < y1 else -1
	var err = dx - dy
	var cx = x0
	var cy = y0
	while true:
		points.append(Vector2i(cx, cy))
		if cx == x1 and cy == y1:
			break
		var e2 = err * 2
		if e2 > -dy:
			err -= dy
			cx += sx
		if e2 < dx:
			err += dx
			cy += sy
	return points

# Returns how many noise levels to subtract for walls between (sx,sy) and (dx,dy).
# Uses los_opacity so building and wall terrain correctly block sound.
# Each 1.0 of cumulative opacity cuts noise by 3 levels:
#   footstep (2) through one wall → 2-3 = 0  (silent outside)
#   gunshot  (8) through one wall → 8-3 = 5  (heard but range-limited)
#   explosion(12) through one wall→ 12-3 = 9 (still loud)
func wall_noise_reduction(sx: int, sy: int, dx: int, dy: int, world: Array) -> int:
	var points = _bresenham(sx, sy, dx, dy)
	var opacity_sum: float = 0.0
	for i in range(1, points.size() - 1):   # skip source tile and endpoint
		var pt: Vector2i = points[i]
		if _in_bounds(pt.x, pt.y, world):
			opacity_sum += (world[pt.y][pt.x] as Tile).los_opacity()
	return int(opacity_sum * 3.0)

func _in_bounds(x: int, y: int, world: Array) -> bool:
	if y < 0 or y >= world.size():
		return false
	var row = world[y]
	return x >= 0 and x < row.size()
