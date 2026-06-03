class_name GuardBeliefState
extends RefCounted

## Sparse probability distribution over tile positions for one guard.
##
## Instead of a point estimate "guard is at (x,y)", we track a probability mass
## function: P(guard at tile t) for every tile with non-trivial probability.
## Each tick the distribution diffuses outward (guard may have moved); Bayesian
## updates sharpen it when we observe the guard directly or hear them.
##
## Expected danger from this guard toward a query tile is:
##   Σ P(guard at g) × DangerMapSystem_formula(g → query)
## which is computed by expected_contribution().

# ---------------------------------------------------------------------------
# Tuning constants
# ---------------------------------------------------------------------------

## Fraction of each tile's probability that spreads to its passable neighbours
## per tick.  Higher = guard position uncertainty grows faster.
const SPREAD_FACTOR:  float = 0.35

## Global mass decay per tick — models the chance the guard has been
## neutralised or left the map entirely.
const DECAY_PER_TICK: float = 0.015

## Tiles with probability below this are pruned for performance.
const MIN_PROB:       float = 0.001

## After this many ticks without any update the whole distribution is cleared
## (guard position is completely unknown — treat as absent).
const STALE_AFTER_TICKS: int = 80

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

## guard_id this state belongs to (informational only).
var guard_id: int = -1

## alert state string last recorded for this guard.
var alert_state: String = "patrol"

## Sparse probability distribution: Vector2i → float (probability mass).
var dist: Dictionary = {}

## sim_tick of the last observation (sight or sound).
var last_update_tick: int = -1

## Total probability mass (maintained incrementally for cheap queries).
var total_mass: float = 0.0

# =============================================================================
# Initialisation
# =============================================================================

## Initialise from a direct sighting: point mass at (gx, gy), scaled by conf.
func initialize_from_sight(gid: int, gx: int, gy: int,
		conf: float, alert: String, tick: int) -> void:
	guard_id        = gid
	alert_state     = alert
	last_update_tick = tick
	dist.clear()
	dist[Vector2i(gx, gy)] = conf
	total_mass = conf

## Initialise from a sound detection: blob of probability within jitter radius.
## Probability is distributed uniformly over passable tiles in the jitter disc,
## then scaled by conf so uncertain sound intel contributes less mass.
func initialize_from_sound(gid: int, cx: int, cy: int,
		conf: float, alert: String, jitter: int, world: Array, tick: int) -> void:
	guard_id         = gid
	alert_state      = alert
	last_update_tick = tick
	dist.clear()
	total_mass = 0.0

	var tiles: Array = []
	for dx in range(-jitter, jitter + 1):
		for dy in range(-jitter, jitter + 1):
			if abs(dx) + abs(dy) > jitter:
				continue
			var tx := cx + dx
			var ty := cy + dy
			if _passable(tx, ty, world):
				tiles.append(Vector2i(tx, ty))

	if tiles.is_empty():
		# Fallback — single tile even if notionally impassable.
		dist[Vector2i(cx, cy)] = conf
		total_mass = conf
		return

	var p_each := conf / float(tiles.size())
	for t in tiles:
		dist[t] = p_each
	total_mass = conf

# =============================================================================
# Bayesian updates
# =============================================================================

## Strong update from a direct sighting.
## Concentrates mass at the observed tile; older probability elsewhere is diluted.
func update_from_sight(gx: int, gy: int, conf: float,
		alert: String, tick: int) -> void:
	alert_state      = alert
	last_update_tick = tick

	# Weight existing distribution down by (1 - conf), then add conf at observed tile.
	var tile := Vector2i(gx, gy)
	var new_dist: Dictionary = {}
	var new_mass: float = 0.0

	for t in dist:
		var p: float = float(dist[t]) * (1.0 - conf)
		if p >= MIN_PROB:
			new_dist[t] = p
			new_mass += p

	# Add observation mass.
	var existing: float = new_dist.get(tile, 0.0)
	new_dist[tile] = existing + conf
	new_mass += conf

	dist       = new_dist
	total_mass = new_mass

## Noisy update from a sound detection — spreads mass around the heard position.
func update_from_sound(cx: int, cy: int, conf: float,
		alert: String, jitter: int, world: Array, tick: int) -> void:
	alert_state      = alert
	last_update_tick = tick

	# Collect candidate tiles within jitter radius.
	var tiles: Array = []
	for dx in range(-jitter, jitter + 1):
		for dy in range(-jitter, jitter + 1):
			if abs(dx) + abs(dy) > jitter:
				continue
			var tx := cx + dx
			var ty := cy + dy
			if _passable(tx, ty, world):
				tiles.append(Vector2i(tx, ty))

	if tiles.is_empty():
		tiles.append(Vector2i(cx, cy))

	var p_each := conf / float(tiles.size())

	# Blend: keep (1 - conf) of old distribution, add conf spread over heard area.
	var new_dist: Dictionary = {}
	var new_mass: float = 0.0

	for t in dist:
		var p: float = float(dist[t]) * (1.0 - conf)
		if p >= MIN_PROB:
			new_dist[t] = p
			new_mass += p

	for t in tiles:
		var existing: float = new_dist.get(t, 0.0)
		new_dist[t] = existing + p_each
		new_mass += p_each

	dist       = new_dist
	total_mass = new_mass

# =============================================================================
# Diffusion
# =============================================================================

## One diffusion step: probability spreads from each tile to passable neighbours.
## Models the guard moving one tile in any direction since last observation.
## Call once per sim tick via GuardBeliefSystem.
func diffuse_step(world: Array) -> void:
	if dist.is_empty():
		return

	# Build spread contributions from all current tiles.
	var spread_into: Dictionary = {}   # Vector2i → float

	var dirs: Array[Vector2i] = [
		Vector2i(1, 0), Vector2i(-1, 0),
		Vector2i(0, 1), Vector2i(0, -1),
	]

	for t in dist:
		var p: float = float(dist[t])
		var outflow := p * SPREAD_FACTOR

		# Count passable neighbours so we distribute evenly.
		var nb_passable: Array = []
		for d in dirs:
			var nb := (t as Vector2i) + d
			if _passable(nb.x, nb.y, world):
				nb_passable.append(nb)

		if nb_passable.is_empty():
			continue

		var p_each := outflow / float(nb_passable.size())
		for nb in nb_passable:
			spread_into[nb] = spread_into.get(nb, 0.0) + p_each

	# Build new distribution: retained mass + spread in.
	var new_dist: Dictionary = {}
	var new_mass: float = 0.0

	# Retained mass from original tiles.
	for t in dist:
		var retained: float = float(dist[t]) * (1.0 - SPREAD_FACTOR)
		if retained >= MIN_PROB:
			new_dist[t] = retained
			new_mass += retained

	# Add spread-in mass.
	for t in spread_into:
		var incoming: float = float(spread_into[t])
		var existing: float = new_dist.get(t, 0.0)
		var combined: float = existing + incoming
		if combined >= MIN_PROB:
			new_dist[t] = combined
			if existing < MIN_PROB:
				# New tile entering the distribution.
				new_mass += combined
			else:
				new_mass += incoming

	# Global decay — reduces total mass to reflect uncertainty about whether
	# the guard is still in the area at all.
	new_mass *= (1.0 - DECAY_PER_TICK)
	if new_mass > 0.0 and new_mass < 1.0:
		# Scale all entries by the decay factor.
		var scale := (1.0 - DECAY_PER_TICK)
		for t in new_dist:
			new_dist[t] = float(new_dist[t]) * scale

	dist       = new_dist
	total_mass = new_mass

# =============================================================================
# Negative evidence (LOS exclusion)
# =============================================================================

## Apply negative evidence: the operative has LOS to `tile` and sees no guard
## there.  Multiply that tile's probability by a small factor (strong evidence
## the guard is NOT there right now).
func apply_exclusion(tile: Vector2i) -> void:
	if not dist.has(tile):
		return
	var old_p: float = float(dist[tile])
	var new_p: float = old_p * 0.10   # strong negative evidence
	if new_p < MIN_PROB:
		total_mass -= old_p
		dist.erase(tile)
	else:
		total_mass -= old_p - new_p
		dist[tile] = new_p

# =============================================================================
# Expected danger contribution
# =============================================================================

## Expected danger this guard contributes to query tile (qx, qy).
## Mirrors DangerMapSystem.danger_at() formula, integrated over the distribution.
##
## For each possible guard position g with probability P(g):
##   contribution += P(g) × [ alert_weight / max(dist, 0.8)
##                            + LOS_bonus when dist ≤ 9 ]
##
## LOS is expensive to compute per-tile — we approximate it by checking only
## tiles with probability above a threshold, and skip very-far tiles entirely.
func expected_contribution(qx: int, qy: int, world: Array) -> float:
	if dist.is_empty() or total_mass < MIN_PROB:
		return 0.0

	var weight: float = DangerMapSystem.ALERT_WEIGHTS.get(alert_state, 1.0)
	var result: float = 0.0

	const LOS_CHECK_DIST: int   = 9
	const MIN_DIST:       float = 0.8
	const LOS_PENALTY:    float = 2.5
	const LOS_PROB_THRESH: float = 0.02   # skip LOS check for very-low-prob tiles

	for t in dist:
		var p: float = float(dist[t])
		if p < MIN_PROB:
			continue
		var tv  := t as Vector2i
		var d_m: int = abs(qx - tv.x) + abs(qy - tv.y)

		# Base contribution.
		result += p * weight / maxf(float(d_m), MIN_DIST)

		# LOS bonus — only check nearby tiles with meaningful probability.
		if d_m <= LOS_CHECK_DIST and d_m > 0 and p >= LOS_PROB_THRESH:
			if LosSystem.has_los(qx, qy, tv.x, tv.y, world):
				result += p * LOS_PENALTY * (weight / maxf(float(d_m), 1.0))

	return result

# =============================================================================
# Queries
# =============================================================================

## Most-likely position (mode of the distribution).
func mode_pos() -> Vector2i:
	var best_tile := Vector2i(0, 0)
	var best_prob: float = -1.0
	for t in dist:
		var p: float = float(dist[t])
		if p > best_prob:
			best_prob = p
			best_tile = t as Vector2i
	return best_tile

## Spread: weighted mean Manhattan distance from the mode.
## High spread = high positional uncertainty.
func spread() -> float:
	if dist.is_empty() or total_mass < MIN_PROB:
		return 0.0
	var mode := mode_pos()
	var wsum: float = 0.0
	for t in dist:
		var tv := t as Vector2i
		wsum += float(dist[t]) * float(abs(tv.x - mode.x) + abs(tv.y - mode.y))
	return wsum / total_mass

## True if the distribution has non-trivial mass (guard considered present).
func is_active() -> bool:
	return total_mass >= MIN_PROB * 5.0

## True if the last update is older than STALE_AFTER_TICKS.
func is_stale(sim_tick: int) -> bool:
	return last_update_tick >= 0 and (sim_tick - last_update_tick) > STALE_AFTER_TICKS

# =============================================================================
# Internal helpers
# =============================================================================

func _passable(gx: int, gy: int, world: Array) -> bool:
	if gy < 0 or gy >= world.size():
		return false
	var row := world[gy] as Array
	if gx < 0 or gx >= row.size():
		return false
	return (row[gx] as Tile).is_passable()
