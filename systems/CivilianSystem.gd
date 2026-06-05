extends Node

# CivilianSystem — builds a home/workplace registry from the generated world and
# spawns a light civilian population whose homes and workplaces are kept local.
#
# Phase 1 only: registry + spawning (civilians start at home, no movement yet).
#
# Classification (no zone data needed — works off terrain + cluster size):
#   home      — small "building" clusters (suburban / rural houses)
#   workplace — civic buildings, warehouses, and large "building" clusters
#               (downtown commercial / office blocks)

# Preload (not the global class_name) so this resolves in headless runs too —
# a freshly-added class_name isn't in Godot's cache until an editor import.
const CivAgent = preload("res://core/CivilianAgent.gd")

const WORK_TERRAINS: Dictionary = {
	"town_hall": true, "church": true, "police": true, "clinic": true,
	"warehouse": true,
}
const HOME_MAX_AREA: int = 4     # building clusters this small are homes
const MAX_WORK_DIST:  int = 55    # a home must have a workplace within this range
const POP_DIVISOR:    int = 2     # populate ~1 in N homes
const POP_CAP:        int = 340   # hard cap on total civilians


# Daily schedule windows (fractions of the day; placeholder until a real clock).
#   night  → home   |   day → work   |   evening → out and about (stroll)
const WORK_START:    float = 0.30
const WORK_END:      float = 0.60
const LEISURE_START: float = 0.60
const LEISURE_END:   float = 0.90
const WANDER_R:      int   = 14    # stroll wander radius around home
const REPATH_CD:  int   = 8       # min ticks between path recomputes per civilian
const BFS_CAP:    int   = 6000    # max tiles explored before giving up

# Threat response (Phase 3).
const FEAR_RADIUS:        int   = 8     # guards / corpses sensed within this range
const FEAR_RADIUS_PLAYER: int   = 6     # armed player sensed within this range
const PANIC_THRESHOLD:    float = 0.35  # fear at/above which a civilian abandons routine
const FEAR_RISE:          float = 0.55  # fear gained per unit of sensed danger
const FEAR_DECAY:         float = 0.06  # fear lost per safe tick
const CIVILIAN_MELEE_DMG: int   = 3     # desperate-swing damage when fighting back

const _DIRS: Array = [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]


# =============================================================================
# Per-tick update (Phase 2: schedule + commute movement)
# =============================================================================

func tick(world: Array, civilians: Array) -> void:
	if civilians.is_empty() or world.is_empty():
		return
	var tod: float = GameWorld.time_of_day()
	for c_obj in civilians:
		var c = c_obj
		if not c.is_alive():
			continue
		_update_civilian(c, world, tod)
		_maybe_crossfire(c)
	# Feed the normalcy map with where civilians actually are right now.
	TrafficField.record(civilians, tod)


# Lightweight schedule-only step (no threat/combat) — used to pre-warm the
# traffic field by fast-forwarding civilian routines.
func schedule_step(world: Array, civilians: Array, tod: float) -> void:
	for c_obj in civilians:
		var c = c_obj
		if c.is_alive():
			_schedule_move(c, world, tod)


# A civilian next to a guard in an active hunt may be caught in a raid/crossfire.
# Occupation casualties rally popular support for the resistance.
const CROSSFIRE_CHANCE: float = 0.05

func _maybe_crossfire(c) -> void:
	for p_obj in GameWorld.patrols:
		var p = p_obj
		if p.is_alive() and p.alert_state == "hunting" \
				and abs(p.x - c.x) + abs(p.y - c.y) <= 1:
			if randf() < CROSSFIRE_CHANCE:
				GameWorld.harm_civilian(c, randi_range(8, 16), "occupier")
			return


func _update_civilian(c, world: Array, tod: float) -> void:
	# Perceive danger and update fear.
	var threat := _sense_threat(c)
	if threat["danger"] > 0.0:
		c.fear = minf(1.0, c.fear + float(threat["danger"]) * FEAR_RISE)
		c.last_threat = threat["src"]
	else:
		c.fear = maxf(0.0, c.fear - FEAR_DECAY)

	if c.fear >= PANIC_THRESHOLD:
		_respond_to_threat(c, world, threat)
	else:
		c.fight_committed = false   # encounter over
		_schedule_move(c, world, tod)


# Calm behaviour: work during work hours, otherwise free time spent at a
# personality-chosen destination (home / market / park / bar / church).
func _schedule_move(c, world: Array, tod: float) -> void:
	var phase: float = fmod(tod + c.commute_jitter + 1.0, 1.0)
	var at := Vector2i(c.x, c.y)

	# Work hours — go to work.
	if phase >= WORK_START and phase < WORK_END and c.work_tile != Vector2i(-1, -1):
		if at == c.work_tile:
			c.state = "at_work"
			c.path = []
		else:
			c.state = "commuting"
			_advance_along(c, world, c.work_tile)
		return

	# Free time — choose & travel to a destination, then linger there.
	_free_time(c, world, phase)


# Choose, travel to, and linger at a personality-driven leisure destination.
const COMMUTE_CAP: int = 90   # give up on an unreachable/too-far venue after this

func _free_time(c, world: Array, tod: float) -> void:
	var at := Vector2i(c.x, c.y)
	var dest: Vector2i = c.dest_tile if c.dest_tile.x >= 0 else c.home_tile
	var arrived: bool = abs(at.x - dest.x) + abs(at.y - dest.y) <= 1

	# Re-roll a destination when arrived & the stay has elapsed, when none is set,
	# or when a commute has dragged on too long (unreachable / too far).
	var reroll: bool = c.dest_tile.x < 0
	if arrived:
		c.dest_cd -= 1
		c.commute_guard = 0
		if c.dest_cd <= 0:
			reroll = true
	else:
		c.commute_guard += 1
		if c.commute_guard > COMMUTE_CAP:
			reroll = true
	if reroll:
		c.dest_kind = _choose_destination(c, tod)
		c.dest_tile = _dest_tile_for(c, c.dest_kind)
		c.dest_cd   = randi_range(20, 50)   # how long they linger once there
		c.commute_guard = 0
		dest = c.dest_tile if c.dest_tile.x >= 0 else c.home_tile
		arrived = abs(at.x - dest.x) + abs(at.y - dest.y) <= 1

	if not arrived:
		c.state = "commuting"
		_advance_along(c, world, dest)
		return

	# At the destination — linger (market/park stay lively via local wander).
	match c.dest_kind:
		"market": c.state = "at_market"; _local_wander(c, world, dest)
		"park":   c.state = "at_park";   _local_wander(c, world, dest)
		"bar":    c.state = "at_bar";     c.path = []
		"church": c.state = "at_church";  c.path = []
		_:        c.state = "at_home";    c.path = []


# Score destinations by personality × time-of-day appeal × randomness so each
# civilian's choice varies by person and by occasion (non-deterministic).
func _choose_destination(c, tod: float) -> String:
	var day: int = int(GameWorld.sim_tick / GameWorld.DAY_TICKS)
	var scores: Dictionary = {
		"home": 0.30 + (1.0 - c.sociability) * 0.40 + randf() * 0.15
	}
	var jit := func() -> float: return 0.6 + randf() * 0.4
	if not GameWorld.markets.is_empty():
		scores["market"] = _appeal_market(tod) * c.sociability * jit.call()
	if not GameWorld.parks.is_empty():
		scores["park"] = _appeal_park(tod) * c.fitness * jit.call()
	if not GameWorld.bars.is_empty():
		scores["bar"] = _appeal_bar(tod) * c.drinking * jit.call()
	if not GameWorld.churches.is_empty():
		var churchy: float = c.religiousness * (1.0 if (day % 4) == c.church_day else 0.12)
		scores["church"] = _appeal_church(tod) * churchy * jit.call()
	var best: String = "home"
	var best_v: float = -1.0
	for k in scores:
		if scores[k] > best_v:
			best_v = scores[k]; best = k
	return best


# Time-of-day appeal curves (0–1) per destination type.
func _appeal_market(tod: float) -> float:
	return 1.0 if (tod >= 0.30 and tod < 0.65) else 0.2
func _appeal_park(tod: float) -> float:
	return 1.0 if (tod >= 0.30 and tod < 0.62) else 0.15
func _appeal_bar(tod: float) -> float:
	return 1.0 if (tod >= 0.72 or tod < 0.06) else 0.1   # nightlife
func _appeal_church(tod: float) -> float:
	return 1.0 if (tod >= 0.28 and tod < 0.45) else 0.1


func _dest_tile_for(c, kind: String) -> Vector2i:
	match kind:
		"market": return _nearest_place(c.home_tile, GameWorld.markets)
		"park":   return _nearest_place(c.home_tile, GameWorld.parks)
		"bar":    return _nearest_place(c.home_tile, GameWorld.bars)
		"church": return _nearest_place(c.home_tile, GameWorld.churches)
		_:        return c.home_tile


func _nearest_place(from: Vector2i, list: Array) -> Vector2i:
	var best := Vector2i(-1, -1)
	var best_d: int = 1 << 30
	for p_obj in list:
		var p: Vector2i = p_obj
		var d: int = abs(p.x - from.x) + abs(p.y - from.y)
		if d < best_d:
			best_d = d; best = p
	return best


# Wander within ~4 tiles of a plaza centre so market/park visitors stay lively.
func _local_wander(c, world: Array, center: Vector2i) -> void:
	var at := Vector2i(c.x, c.y)
	if at == c.wander_target or c.wander_target.x < 0:
		if c.wander_cd > 0:
			c.wander_cd -= 1
			return
		for _i in range(8):
			var n := Vector2i(clampi(center.x + randi_range(-4, 4), 0, GameWorld.width - 1),
				clampi(center.y + randi_range(-4, 4), 0, GameWorld.height - 1))
			if (world[n.y][n.x] as Tile).is_passable():
				c.wander_target = n; break
		c.wander_cd = randi_range(3, 8)
	_advance_along(c, world, c.wander_target)

# =============================================================================
# Threat perception + response (Phase 3)
# =============================================================================

# Senses danger within sight/earshot — alerted guards, corpses, an armed player
# nearby.  Returns {danger: float 0–1, src: Vector2i}.  No omniscience.
func _sense_threat(c) -> Dictionary:
	var at := Vector2i(c.x, c.y)
	var best: float = 0.0
	var src := Vector2i(-1, -1)

	for p_obj in GameWorld.patrols:
		var p = p_obj
		if not p.is_alive():
			continue
		if p.alert_state in ["hunting", "searching", "alert"]:
			var d: int = abs(p.x - at.x) + abs(p.y - at.y)
			if d <= FEAR_RADIUS:
				var lvl: float = (1.0 - float(d) / float(FEAR_RADIUS)) \
					* (1.0 if p.alert_state == "hunting" else 0.6)
				if lvl > best: best = lvl; src = Vector2i(p.x, p.y)

	for cp_obj in GameWorld.corpses:
		var cp := cp_obj as Dictionary
		var d: int = abs(int(cp["x"]) - at.x) + abs(int(cp["y"]) - at.y)
		if d <= FEAR_RADIUS:
			var lvl: float = (1.0 - float(d) / float(FEAR_RADIUS)) * 0.5
			if lvl > best: best = lvl; src = Vector2i(int(cp["x"]), int(cp["y"]))

	var pl = GameWorld.player
	if pl != null and pl.is_alive():
		var d: int = abs(pl.x - at.x) + abs(pl.y - at.y)
		if d <= FEAR_RADIUS_PLAYER:
			var lvl: float = (1.0 - float(d) / float(FEAR_RADIUS_PLAYER)) * 0.7
			if lvl > best: best = lvl; src = Vector2i(pl.x, pl.y)

	return {"danger": best, "src": src}


# Self + family first: flee toward home (where the household regroups), dodge a
# close threat directly, hide once home, and — rarely, if cornered — fight back.
func _respond_to_threat(c, world: Array, threat: Dictionary) -> void:
	var at := Vector2i(c.x, c.y)
	var src: Vector2i = threat["src"] if threat["src"] != Vector2i(-1, -1) else c.last_threat
	var d_threat: int = 99
	if src.x >= 0:
		d_threat = abs(at.x - src.x) + abs(at.y - src.y)

	# Cornered → maybe fight back (rolled once per encounter).
	if d_threat <= 1 and src.x >= 0:
		if not c.fight_committed and randf() < c.fight_back_chance:
			c.fight_committed = true
		if c.fight_committed:
			c.state = "fight"
			_civilian_melee(c, src)
			return

	# Reached home → cower with family.
	if at == c.home_tile:
		c.state = "hide"
		c.path = []
		return

	# Flee: dodge an adjacent threat, otherwise head home to regroup.
	c.state = "flee"
	if d_threat <= 3 and src.x >= 0:
		_step_away(c, world, src)
	else:
		_advance_along(c, world, c.home_tile)


const MELEE_CD: int = 3   # ticks between desperate swings

# A frightened civilian's desperate swing at an adjacent hostile (player/guard).
func _civilian_melee(c, src: Vector2i) -> void:
	if c.melee_cd > 0:
		c.melee_cd -= 1
		return
	c.melee_cd = MELEE_CD
	var pl = GameWorld.player
	if pl != null and pl.is_alive() and Vector2i(pl.x, pl.y) == src:
		pl.take_damage(CIVILIAN_MELEE_DMG)
		GameWorld.player_hit.emit(CIVILIAN_MELEE_DMG)
		return
	for p_obj in GameWorld.patrols:
		var p = p_obj
		if p.is_alive() and Vector2i(p.x, p.y) == src:
			p.take_damage(CIVILIAN_MELEE_DMG)
			if not p.is_alive():
				GameWorld.record_kill(p)
			return


# Step to the adjacent passable tile that maximises distance from `threat`.
func _step_away(c, world: Array, threat: Vector2i) -> void:
	var at := Vector2i(c.x, c.y)
	var best := at
	var best_d: int = abs(at.x - threat.x) + abs(at.y - threat.y)
	for d in _DIRS:
		var n: Vector2i = at + (d as Vector2i)
		if not _passable(world, n):
			continue
		var dd: int = abs(n.x - threat.x) + abs(n.y - threat.y)
		if dd > best_d:
			best_d = dd
			best = n
	c.x = best.x
	c.y = best.y
	c.path = []


# Shared BFS path-follow used by both commuting and fleeing-home.
func _advance_along(c, world: Array, dest: Vector2i) -> void:
	var at := Vector2i(c.x, c.y)
	if at == dest:
		c.path = []
		return
	if c.repath_cd > 0:
		c.repath_cd -= 1
	var need_path: bool = c.path.is_empty() or c.path_idx >= c.path.size() \
		or c.path_dest != dest
	if need_path and c.repath_cd <= 0:
		c.path     = _bfs_path(world, at, dest)
		c.path_idx = 0
		c.path_dest = dest
		c.repath_cd = REPATH_CD
	if c.path_idx < c.path.size():
		var nxt: Vector2i = c.path[c.path_idx]
		if _passable(world, nxt):
			c.x = nxt.x
			c.y = nxt.y
			c.path_idx += 1
		else:
			c.path = []
			c.repath_cd = 0


func _passable(world: Array, p: Vector2i) -> bool:
	if p.x < 0 or p.x >= GameWorld.width or p.y < 0 or p.y >= GameWorld.height:
		return false
	return (world[p.y][p.x] as Tile).is_passable()


# Bounded BFS shortest path (excludes the start tile).  Empty if unreachable.
func _bfs_path(world: Array, start: Vector2i, dest: Vector2i) -> Array:
	if start == dest:
		return []
	var w: int = GameWorld.width
	var h: int = GameWorld.height
	var came: Dictionary = {start: start}
	var q: Array = [start]
	var head: int = 0
	var found: bool = false
	while head < q.size():
		var cur := q[head] as Vector2i
		head += 1
		if cur == dest:
			found = true
			break
		if head > BFS_CAP:
			break
		for d in _DIRS:
			var n: Vector2i = cur + (d as Vector2i)
			if n.x < 0 or n.x >= w or n.y < 0 or n.y >= h:
				continue
			if came.has(n):
				continue
			if not (world[n.y][n.x] as Tile).is_passable():
				continue
			came[n] = cur
			q.append(n)
	if not found:
		return []
	var path: Array = []
	var cur := dest
	while cur != start:
		path.append(cur)
		cur = came[cur]
	path.reverse()
	return path


func populate(world: Array, out_civilians: Array, w: int, h: int,
		reachable: Dictionary = {}) -> void:
	if world.is_empty():
		return
	var homes: Array = []   # [{anchor:Vector2i}]
	var works: Array = []
	_scan_buildings(world, w, h, homes, works)

	# Connectivity gate — drop homes/workplaces whose access tile can't be
	# reached from the player start, so civilians are never stranded and a
	# home is only ever paired with a workplace in the same component.
	if not reachable.is_empty():
		homes = homes.filter(func(hm): return reachable.has(hm["anchor"]))
		works = works.filter(func(wk): return reachable.has(wk["anchor"]))

	if homes.is_empty() or works.is_empty():
		return

	homes.shuffle()
	var target_total: int = clampi(homes.size() / POP_DIVISOR, 0, POP_CAP)
	var cid: int   = 0
	var count: int = 0

	for home_obj in homes:
		if count >= target_total:
			break
		var home := home_obj as Dictionary
		var ha: Vector2i = home["anchor"]
		var work := _nearest_work(ha, works, MAX_WORK_DIST)
		if work == Vector2i(-1, -1):
			continue   # no nearby workplace — leave this home empty

		# A household of 1–4 sharing this home, all working the same nearby place.
		var fam_size: int = randi_range(1, 4)
		var fam_ids: Array = []
		var members: Array = []
		for _i in range(fam_size):
			if count >= POP_CAP:
				break
			var c = CivAgent.new(cid, ha.x, ha.y)
			c.work_tile = work
			out_civilians.append(c)
			members.append(c)
			fam_ids.append(cid)
			cid += 1
			count += 1
		# Link family (each member knows the others).
		for c_obj in members:
			var c = c_obj
			c.family = fam_ids.filter(func(fid): return fid != c.id)

	# Build the static social network + seed/diffuse political support.
	_build_social(out_civilians)
	# Macro meter reflects the seeded population (mean support → 0..1).
	var tot: float = 0.0
	for c_obj in out_civilians:
		tot += c_obj.support
	if not out_civilians.is_empty():
		GameWorld.resistance_support = clampf((tot / out_civilians.size() + 1.0) * 0.5, 0.0, 1.0)


# =============================================================================
# Social network + support (static, built once at world-gen)
# =============================================================================

const FRIEND_HOME_RADIUS: int = 16   # neighbours within this many tiles befriend
const FRIENDS_PER_CIV:    int = 4    # extra (non-family) friends
const SEED_FRACTION:      float = 0.10   # share of civilians with a strong opinion
const SEED_POS_BIAS:      float = 0.55   # of seeds, fraction that are pro-resistance
const DIFFUSE_ITERS:      int   = 4
const DIFFUSE_BLEND:      float = 0.40   # how far each civ moves toward friends' mean

func _build_social(civs: Array) -> void:
	if civs.is_empty():
		return
	# civs[i].id == i (populate appends sequentially), so id indexes directly.

	# 1. Friends = family + nearest non-family neighbours (symmetric).
	for c_obj in civs:
		(c_obj as Object).friends = (c_obj.family as Array).duplicate()
	for i in range(civs.size()):
		var c = civs[i]
		var cand: Array = []
		for j in range(civs.size()):
			if j == i or civs[j].home_tile == c.home_tile:
				continue
			var d: int = abs(civs[j].home_tile.x - c.home_tile.x) \
				+ abs(civs[j].home_tile.y - c.home_tile.y)
			if d <= FRIEND_HOME_RADIUS:
				cand.append([d, j])
		cand.sort_custom(func(a, b): return a[0] < b[0])
		for k in range(mini(FRIENDS_PER_CIV, cand.size())):
			var jid: int = cand[k][1]
			if not c.friends.has(jid):
				c.friends.append(jid)
			if not civs[jid].friends.has(c.id):
				civs[jid].friends.append(c.id)

	# 2. Seed sparse, strong opinions; everyone else starts neutral.
	var is_seed: Array = []
	for _i in range(civs.size()): is_seed.append(false)
	var order: Array = range(civs.size())
	order.shuffle()
	var seed_n: int = int(civs.size() * SEED_FRACTION)
	for s in range(seed_n):
		var idx: int = order[s]
		is_seed[idx] = true
		if randf() < SEED_POS_BIAS:
			civs[idx].support = randf_range(0.6, 1.0)    # strong supporter
		else:
			civs[idx].support = randf_range(-1.0, -0.6)   # strong opposer

	# 3. Diffuse opinions outward along the network (seeds stay fixed as anchors).
	for _it in range(DIFFUSE_ITERS):
		var next: Array = []
		for i in range(civs.size()):
			if is_seed[i] or civs[i].friends.is_empty():
				next.append(civs[i].support)
				continue
			var sum: float = 0.0
			for fid in civs[i].friends:
				sum += civs[fid].support
			var mean_f: float = sum / float(civs[i].friends.size())
			next.append(lerpf(civs[i].support, mean_f, DIFFUSE_BLEND))
		for i in range(civs.size()):
			civs[i].support = clampf(next[i], -1.0, 1.0)


# Average political support of civilians whose homes are near `tile` (for siting
# safehouses in friendly, quiet neighbourhoods).  Returns 0 if none nearby.
func support_near(tile: Vector2i, radius: int = 18) -> float:
	var sum: float = 0.0
	var n: int = 0
	for c_obj in GameWorld.civilians:
		var c = c_obj
		if abs(c.home_tile.x - tile.x) + abs(c.home_tile.y - tile.y) <= radius:
			sum += c.support
			n += 1
	return (sum / float(n)) if n > 0 else 0.0


# Civilians sympathetic enough to approach for recruitment (support ≥ threshold).
func recruitable(threshold: float = 0.45) -> Array:
	var out: Array = []
	for c_obj in GameWorld.civilians:
		if c_obj.is_alive() and c_obj.support >= threshold:
			out.append(c_obj)
	return out


# =============================================================================
# Building registry
# =============================================================================

func _scan_buildings(world: Array, w: int, h: int,
		homes: Array, works: Array) -> void:
	var visited: Array = []
	for y in range(h):
		var row: Array = []
		for _x in range(w): row.append(false)
		visited.append(row)

	for y in range(h):
		for x in range(w):
			if visited[y][x]:
				continue
			var terr: String = (world[y][x] as Tile).terrain
			var is_work_terr: bool = WORK_TERRAINS.has(terr)
			if terr != "building" and not is_work_terr:
				continue
			# Flood-fill the connected same-terrain cluster.
			var cells: Array = _flood_cluster(world, visited, x, y, terr, w, h)
			var anchor := _cluster_access(world, cells, w, h)
			if anchor == Vector2i(-1, -1):
				continue   # no adjacent passable tile — unreachable, skip
			if is_work_terr or cells.size() > HOME_MAX_AREA:
				works.append({"anchor": anchor})
			else:
				homes.append({"anchor": anchor})


func _flood_cluster(world: Array, visited: Array, sx: int, sy: int,
		terr: String, w: int, h: int) -> Array:
	var cells: Array = []
	var stack: Array = [Vector2i(sx, sy)]
	while not stack.is_empty():
		var p := stack.pop_back() as Vector2i
		if p.x < 0 or p.x >= w or p.y < 0 or p.y >= h:
			continue
		if visited[p.y][p.x]:
			continue
		if (world[p.y][p.x] as Tile).terrain != terr:
			continue
		visited[p.y][p.x] = true
		cells.append(p)
		stack.append(Vector2i(p.x + 1, p.y))
		stack.append(Vector2i(p.x - 1, p.y))
		stack.append(Vector2i(p.x, p.y + 1))
		stack.append(Vector2i(p.x, p.y - 1))
	return cells


# First passable tile adjacent to the cluster (prefers roads). (-1,-1) if none.
func _cluster_access(world: Array, cells: Array, w: int, h: int) -> Vector2i:
	var fallback := Vector2i(-1, -1)
	for c_obj in cells:
		var c := c_obj as Vector2i
		for d in [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]:
			var n: Vector2i = c + d
			if n.x < 0 or n.x >= w or n.y < 0 or n.y >= h:
				continue
			var t := world[n.y][n.x] as Tile
			if not t.is_passable():
				continue
			if t.terrain == "road":
				return n          # road access is ideal
			if fallback == Vector2i(-1, -1):
				fallback = n
	return fallback


func _nearest_work(from: Vector2i, works: Array, max_d: int) -> Vector2i:
	var best := Vector2i(-1, -1)
	var best_d: int = max_d + 1
	for wk_obj in works:
		var a: Vector2i = (wk_obj as Dictionary)["anchor"]
		var d: int = abs(a.x - from.x) + abs(a.y - from.y)
		if d < best_d:
			best_d = d
			best = a
	return best
