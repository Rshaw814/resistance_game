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
const POP_CAP:        int = 220   # hard cap on total civilians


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


# Calm behaviour — follow the (jittered) daily schedule:
#   work hours → workplace, evening → stroll outdoors, otherwise → home.
func _schedule_move(c, world: Array, tod: float) -> void:
	var phase: float = fmod(tod + c.commute_jitter + 1.0, 1.0)
	var at := Vector2i(c.x, c.y)

	# Day — go to work.
	if phase >= WORK_START and phase < WORK_END and c.work_tile != Vector2i(-1, -1):
		if at == c.work_tile:
			c.state = "at_work"
			c.path = []
		else:
			c.state = "commuting"
			_advance_along(c, world, c.work_tile)
		return

	# Evening — out and about, strolling the streets near home.
	if phase >= LEISURE_START and phase < LEISURE_END:
		_stroll(c, world)
		return

	# Night — go home.
	if at == c.home_tile:
		c.state = "at_home"
		c.path = []
	else:
		c.state = "commuting"
		_advance_along(c, world, c.home_tile)


# Wander between random nearby street tiles — keeps civilians visible and active.
func _stroll(c, world: Array) -> void:
	c.state = "stroll"
	var at := Vector2i(c.x, c.y)
	if at == c.wander_target or c.wander_target.x < 0:
		if c.wander_cd > 0:
			c.wander_cd -= 1
			return   # pausing at a spot (window-shopping)
		c.wander_target = _pick_wander(world, c)
		c.wander_cd = randi_range(4, 12)
	_advance_along(c, world, c.wander_target)


# Pick a random reachable street tile within WANDER_R of home (prefers roads).
func _pick_wander(world: Array, c) -> Vector2i:
	var base: Vector2i = c.home_tile
	var fallback := base
	for _i in range(10):
		var rx: int = base.x + randi_range(-WANDER_R, WANDER_R)
		var ry: int = base.y + randi_range(-WANDER_R, WANDER_R)
		if rx < 0 or rx >= GameWorld.width or ry < 0 or ry >= GameWorld.height:
			continue
		var t := world[ry][rx] as Tile
		if not t.is_passable():
			continue
		if t.terrain == "road":
			return Vector2i(rx, ry)        # streets are ideal
		if fallback == base:
			fallback = Vector2i(rx, ry)
	return fallback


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
