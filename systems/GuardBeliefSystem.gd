class_name GuardBeliefSystem
extends RefCounted

## Manages probabilistic belief distributions for all guards observed by one
## resistance operative.
##
## Each guard gets a GuardBeliefState — a sparse probability distribution over
## tile positions.  Every tick:
##   1. tick_diffuse()   — spreads distributions (guard may have moved)
##   2. Sight/sound updates arrive via update_from_sight / update_from_sound
##   3. apply_los_exclusions() — tiles in LOS with no guard observed are zeroed
##   4. precompute_danger_grid() — sums expected contributions over all guards
##                                  into a flat tile cache
##
## ResistanceOperativeAgent replaces all danger.danger_at() calls with
## _danger_score() which reads from this cache (when valid) or falls back to
## the classic DangerMapSystem.

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

## guard_id (int) → GuardBeliefState
var _beliefs: Dictionary = {}

## Guards observed THIS tick (set at tick start, cleared by tick_diffuse).
## Used by apply_los_exclusions to skip guards we just directly saw.
var _observed_this_tick: Dictionary = {}   # guard_id → true

## Precomputed expected-danger grid: Vector2i → float.
## Valid only while _cache_valid is true.
var _danger_cache: Dictionary = {}
var _cache_valid:  bool       = false

# =============================================================================
# Observation intake
# =============================================================================

## Record a direct sighting of guard `gid` at (gx, gy).
func update_from_sight(gid: int, gx: int, gy: int,
		tick: int, conf: float, alert: String) -> void:
	_observed_this_tick[gid] = true
	_cache_valid = false

	if _beliefs.has(gid):
		(_beliefs[gid] as GuardBeliefState).update_from_sight(gx, gy, conf, alert, tick)
	else:
		var b := GuardBeliefState.new()
		b.initialize_from_sight(gid, gx, gy, conf, alert, tick)
		_beliefs[gid] = b

## Record an approximate position from a sound cue.
func update_from_sound(gid: int, approx_gx: int, approx_gy: int,
		tick: int, conf: float, alert: String, jitter: int, world: Array) -> void:
	_observed_this_tick[gid] = true
	_cache_valid = false

	if _beliefs.has(gid):
		(_beliefs[gid] as GuardBeliefState).update_from_sound(
			approx_gx, approx_gy, conf, alert, jitter, world, tick)
	else:
		var b := GuardBeliefState.new()
		b.initialize_from_sound(gid, approx_gx, approx_gy, conf, alert, jitter, world, tick)
		_beliefs[gid] = b

## Remove a guard from all belief tracking (confirmed neutralised).
func mark_guard_dead(gid: int) -> void:
	_beliefs.erase(gid)
	_observed_this_tick.erase(gid)
	_cache_valid = false

# =============================================================================
# Per-tick update pipeline
# =============================================================================

## Step 1 — call at the START of each operative tick (before observations).
## Clears the observed-this-tick set and diffuses all distributions one step.
## Also prunes stale beliefs.
func tick_diffuse(world: Array, sim_tick: int) -> void:
	_observed_this_tick.clear()
	_cache_valid = false

	var to_remove: Array = []
	for gid in _beliefs:
		var b := _beliefs[gid] as GuardBeliefState
		if b.is_stale(sim_tick) or not b.is_active():
			to_remove.append(gid)
		else:
			b.diffuse_step(world)
	for gid in to_remove:
		_beliefs.erase(gid)

## Step 3 — call AFTER observations for this tick.
## For every guard NOT directly sighted this tick, apply negative evidence to
## all tiles within the operative's LOS (the operative can see those tiles are
## empty — the guard isn't there right now).
func apply_los_exclusions(op_pos: Vector2i, world: Array) -> void:
	if _beliefs.is_empty():
		return

	# Collect the set of tiles the operative can currently see.
	var visible_tiles: Array = _gather_visible_tiles(op_pos, world)
	if visible_tiles.is_empty():
		return

	for gid in _beliefs:
		# Skip guards we just observed — their distribution is already accurate.
		if _observed_this_tick.has(gid):
			continue
		var b := _beliefs[gid] as GuardBeliefState
		for t in visible_tiles:
			b.apply_exclusion(t as Vector2i)

	_cache_valid = false

# =============================================================================
# Danger grid precomputation
# =============================================================================

## Build the expected-danger cache by summing all guards' contributions.
## Call once before each A* run (or batch of danger queries) to amortise the
## O(beliefs × dist_size) cost.
func precompute_danger_grid(world: Array) -> void:
	_danger_cache.clear()
	_cache_valid = false

	if _beliefs.is_empty():
		_cache_valid = true
		return

	# For each guard belief, iterate its distribution and radiate danger outward.
	# We iterate the guard's possible positions, not every map tile, so sparse
	# distributions are efficient.
	const RADIUS:     int   = 11   # maximum tile radius to radiate danger into
	const MIN_PROB:   float = 0.003
	const MIN_DIST:   float = 0.8
	const LOS_PENALTY: float = 2.5
	const LOS_CHECK:  int   = 9
	const LOS_P_THRESH: float = 0.02

	for gid in _beliefs:
		var b := _beliefs[gid] as GuardBeliefState
		if not b.is_active():
			continue
		var weight: float = DangerMapSystem.ALERT_WEIGHTS.get(b.alert_state, 1.0)

		for guard_tile in b.dist:
			var gp: float = float(b.dist[guard_tile])
			if gp < MIN_PROB:
				continue
			var gt := guard_tile as Vector2i

			# Radiate into a square window around this guard position.
			var x0 := maxi(0, gt.x - RADIUS)
			var x1 := mini(Constants.GRID_W - 1, gt.x + RADIUS)
			var y0 := maxi(0, gt.y - RADIUS)
			var y1 := mini(Constants.GRID_H - 1, gt.y + RADIUS)

			for qy in range(y0, y1 + 1):
				for qx in range(x0, x1 + 1):
					var d_m: int = abs(qx - gt.x) + abs(qy - gt.y)
					if d_m > RADIUS:
						continue

					var contrib: float = gp * weight / maxf(float(d_m), MIN_DIST)

					# LOS bonus — compute only for tiles with enough probability
					# and within meaningful range.
					if d_m <= LOS_CHECK and d_m > 0 and gp >= LOS_P_THRESH:
						if LosSystem.has_los(qx, qy, gt.x, gt.y, world):
							contrib += gp * LOS_PENALTY * (weight / maxf(float(d_m), 1.0))

					var key := Vector2i(qx, qy)
					_danger_cache[key] = _danger_cache.get(key, 0.0) + contrib

	_cache_valid = true

# =============================================================================
# Public queries
# =============================================================================

## Read precomputed expected danger at (qx, qy).
## Returns 0.0 if no beliefs or cache not built yet.
func cached_danger_at(qx: int, qy: int) -> float:
	return float(_danger_cache.get(Vector2i(qx, qy), 0.0))

## True if the precomputed grid is ready to read.
func is_grid_valid() -> bool:
	return _cache_valid

## Mean positional spread across all active guard distributions.
## High value = guards' positions are mostly unknown (wide distributions).
## Used by the operative to modulate confidence.
func mean_spread() -> float:
	if _beliefs.is_empty():
		return 0.0
	var total: float = 0.0
	var count: int   = 0
	for gid in _beliefs:
		var b := _beliefs[gid] as GuardBeliefState
		if b.is_active():
			total += b.spread()
			count += 1
	return total / float(count) if count > 0 else 0.0

## Uncertainty contribution at (qx, qy): sum of spread-weighted mass within
## a small radius of the query tile.  Higher = more uncertain near that tile.
func uncertainty_at(qx: int, qy: int) -> float:
	var result: float = 0.0
	const RADIUS: int = 4
	for gid in _beliefs:
		var b := _beliefs[gid] as GuardBeliefState
		if not b.is_active():
			continue
		var sp := b.spread()
		for t in b.dist:
			var tv := t as Vector2i
			if abs(tv.x - qx) + abs(tv.y - qy) <= RADIUS:
				result += float(b.dist[t]) * sp
	return result

## Number of guards currently tracked with active distributions.
func tracked_count() -> int:
	var n: int = 0
	for gid in _beliefs:
		if (_beliefs[gid] as GuardBeliefState).is_active():
			n += 1
	return n

# =============================================================================
# Internal helpers
# =============================================================================

## BFS / raytrace to collect tiles visible from op_pos within operative vision.
## We reuse LosSystem.has_los for accuracy — only sample a grid of candidate
## tiles to keep this O(vision_radius²) rather than O(map).
func _gather_visible_tiles(op_pos: Vector2i, world: Array) -> Array:
	const VIS_RADIUS: int = 7   # must match ResistanceOperativeAgent.OPERATIVE_VISION_RADIUS
	var result: Array = []

	var x0 := maxi(0, op_pos.x - VIS_RADIUS)
	var x1 := mini(Constants.GRID_W - 1, op_pos.x + VIS_RADIUS)
	var y0 := maxi(0, op_pos.y - VIS_RADIUS)
	var y1 := mini(Constants.GRID_H - 1, op_pos.y + VIS_RADIUS)

	for ty in range(y0, y1 + 1):
		for tx in range(x0, x1 + 1):
			var dm: int = abs(tx - op_pos.x) + abs(ty - op_pos.y)
			if dm > VIS_RADIUS:
				continue
			if LosSystem.has_los(op_pos.x, op_pos.y, tx, ty, world):
				result.append(Vector2i(tx, ty))

	return result
