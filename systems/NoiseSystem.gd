extends Node

# Emit a noise event and notify nearby patrols.
# Returns array of message strings.
func emit(src_x: int, src_y: int, action: String, world: Array, patrols: Array) -> Array:
	var messages: Array = []
	var noise_key = Constants.NOISE_ACTIONS.get(action, "quiet")
	var noise_level: int = Constants.NOISE_LEVELS.get(noise_key, 2)

	if noise_level == 0:
		return messages

	# Apply terrain dampening at source
	if world.size() > src_y and (world[src_y] as Array).size() > src_x:
		var src_tile = world[src_y][src_x] as Tile
		if src_tile.terrain in ["building", "alley"]:
			noise_level = maxi(1, noise_level - 1)

	for patrol in patrols:
		var p = patrol as PatrolAgent
		if not p.is_alive():
			continue
		var dist = abs(p.x - src_x) + abs(p.y - src_y)
		var effective = _attenuate(noise_level, dist)
		if effective > 0:
			# Subtract noise levels for every wall/building tile on the path.
			# Footsteps (level 2) through one building wall → 0 (silent outside).
			# Gunshots (level 8) through one wall → 5 (heard but at reduced range).
			effective -= LosSystem.wall_noise_reduction(src_x, src_y, p.x, p.y, world)
		if effective > 0:
			# Sound gives direction, not exact coordinates.
			# Position error scales with distance; louder sounds are easier to locate.
			# A quiet footstep 10 tiles away is a vague rustle in some direction;
			# a gunshot gives a much tighter fix on the origin.
			var precision = clampf(float(effective) / 8.0, 0.25, 1.0)
			var error_r   = clampf(float(dist) * 0.35 / precision, 0.0, 5.0)
			var angle     = randf() * TAU
			var jitter    = randf() * error_r
			var hx = clampi(src_x + roundi(cos(angle) * jitter), 0, GameWorld.width - 1)
			var hy = clampi(src_y + roundi(sin(angle) * jitter), 0, GameWorld.height - 1)
			p.hear_noise(effective, hx, hy, messages)

	return messages

# Noise falls off with distance.
# Decay rate scales with loudness — gunshots carry much farther than footsteps.
#   quiet/normal (≤4)  : 1 point lost per 2 tiles  (footsteps ~4 tile radius for curious guards)
#   loud        (5–7)  : 1 point lost per 3 tiles  (suppress ~9 tile radius for patrol)
#   gunshot     (8–11) : 1 point lost per 5 tiles  (gunshot ~20 tile radius for patrol)
#   explosion   (12+)  : 1 point lost per 7 tiles  (heard across the whole 32×32 map)
func _attenuate(level: int, dist: int) -> int:
	if dist == 0:
		return level
	var step: int
	if level >= 12:
		step = 7
	elif level >= 8:
		step = 5
	elif level >= 5:
		step = 3
	else:
		step = 2
	return maxi(0, level - int(dist) / int(step))

# Terrain attenuates if signal must pass through opaque tiles.
func attenuated_through_los(level: int, src_x: int, src_y: int,
		dst_x: int, dst_y: int, world: Array) -> int:
	var cover = LosSystem.line_cover_bonus(src_x, src_y, dst_x, dst_y, world)
	var reduction = int(cover * 4.0)
	return maxi(0, level - reduction)
