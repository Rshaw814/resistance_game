extends RefCounted

# ============================================================================
# OccupierStrategy — the occupying commander's STRATEGIC brain (campaign slice #5).
#
# Sits ABOVE the tactical EnemyCommandSystem (which handles per-contact firefight
# behaviour). Once per strategic turn the commander:
#   1. Scores each district's threat priority (heat + intel + lost control + site
#      value) from the StrategicSim substrate.
#   2. Allocates the garrison: peels calm site guards into roving STREET patrols
#      and pushes them toward the highest-priority districts (real relocation by
#      rewriting their patrol_route), keeping the rest on site defense.
#   3. Launches a TARGETED RAID on the district it is most confident hides the
#      resistance (highest known_resistance) — redirecting guards to the suspected
#      safehouse and resolving the outcome against that cell.
#
# Reassignment is made physical but conflict-safe: only CALM guards (alert_state
# == "patrol", no active tactical contract) are repurposed, and route rebuilds
# are capped per turn so the tactical layer keeps priority during contact.
# ============================================================================

# ---- Tuning ----------------------------------------------------------------
# Priority weights
const W_HEAT:     float = 1.0
const W_INTEL:    float = 0.8
const W_LOWCTRL:  float = 0.6
const W_SITE:     float = 0.4

# Allocation
const STREET_FRACTION:     float = 0.35   # share of the garrison roving streets
const MAX_CONVERT_PER_TURN: int  = 4      # site→street conversions per turn
const MAX_REASSIGN_PER_TURN: int = 6      # street guards re-routed per turn
const ROUTE_WAYPOINTS:     int   = 5

# Targeted raid
const RAID_INTEL_THRESHOLD: float = 0.35  # min known_resistance to act on
const RAID_COST            := {"funds": 25.0}
const RAID_GUARDS:         int   = 4      # guards committed to a raid
const RAID_BASE:           float = 0.30
const RAID_PER_GUARD:      float = 0.06
const RAID_INTEL_W:        float = 0.55   # better intel → likelier to actually find the cell

# Per-site strategic value (defense priority contribution).
const SITE_VALUE := {
	"command_center": 1.0, "armory": 0.8, "barracks": 0.7, "fuel_depot": 0.6,
	"radio_tower": 0.6, "prison": 0.5, "supply_cache": 0.5, "motor_pool": 0.5,
}

# ---------------------------------------------------------------------------
var gw   = null
var _rng := RandomNumberGenerator.new()
var last_plan: Dictionary = {}   # district_id -> desired street guards (for UI)

func initialize(game_world) -> void:
	gw = game_world
	_rng.randomize()
	last_plan = {}

# ---------------------------------------------------------------------------

func on_strategic_turn() -> Array:
	if gw == null or gw.strategic == null or gw.strategic.districts.is_empty():
		return []
	var msgs: Array = []
	var prio := _priorities()
	msgs.append_array(_allocate_street_patrols(prio))
	msgs.append_array(_maybe_raid())
	msgs.append("[OCC] Garrison: %d street, %d on sites; focus district %d" % [
		_count_role("street"), _count_role(""), _top_priority_district(prio)])
	return msgs

# ---- Priorities -------------------------------------------------------------

func _priorities() -> Dictionary:
	var site_val := _site_value_by_district()
	var prio: Dictionary = {}
	# Use the occupier's VIEW — it knows its own heat/control/presence/intel but
	# not true civilian support (it estimates from heat and its grip).
	for d in gw.strategic.districts:
		var id: int = int(d["id"])
		var v: Dictionary = gw.strategic.occupier_view(id)
		if v.is_empty():
			continue
		var p: float = W_HEAT    * float(v["heat"]) \
					 + W_INTEL   * float(v["known_resistance"]) \
					 + W_LOWCTRL * (1.0 - float(v["occupier_control"])) \
					 + W_SITE    * float(site_val.get(id, 0.0))
		prio[id] = maxf(0.0, p)
	return prio

func _site_value_by_district() -> Dictionary:
	var out: Dictionary = {}
	for b in gw.buildings:
		if String(b.get("held_by", "occupier")) != "occupier":
			continue
		var id: int = gw.district_at(b.get("center", Vector2i(-1, -1)))
		if id < 0:
			continue
		out[id] = float(out.get(id, 0.0)) + float(SITE_VALUE.get(String(b.get("type", "")), 0.2))
	return out

# ---- Street-patrol allocation ----------------------------------------------

func _allocate_street_patrols(prio: Dictionary) -> Array:
	var msgs: Array = []
	var alive := _alive_guards()
	var street_budget: int = int(round(STREET_FRACTION * alive.size()))
	if street_budget <= 0:
		return msgs

	# 1. Top the street pool up to budget by converting calm site guards.
	var pool := _guards_with_role("street")
	var converts: int = 0
	while pool.size() < street_budget and converts < MAX_CONVERT_PER_TURN:
		var g = _find_calm_site_guard()
		if g == null:
			break
		g.strategic_role = "street"
		pool.append(g)
		converts += 1
	if converts > 0:
		msgs.append("[OCC] %d guards reassigned to street patrol." % converts)

	# 2. Desired street count per district, proportional to priority.
	var desired := _apportion(prio, pool.size())
	last_plan = desired

	# 3. Re-route guards from over-served districts (and the unassigned) into
	#    under-served high-priority districts — capped per turn.
	var current := _street_count_by_district(pool)
	var reassigns: int = 0
	for id in _districts_by_priority(prio):
		var need: int = int(desired.get(id, 0)) - int(current.get(id, 0))
		while need > 0 and reassigns < MAX_REASSIGN_PER_TURN:
			var g = _pick_movable_street_guard(pool, id, desired, current)
			if g == null:
				break
			var from_id: int = g.strategic_district
			if from_id >= 0:
				current[from_id] = int(current.get(from_id, 0)) - 1
			_deploy_to_district(g, id)
			current[id] = int(current.get(id, 0)) + 1
			need -= 1
			reassigns += 1
	if reassigns > 0:
		msgs.append("[OCC] %d street patrols redeployed to higher-threat districts." % reassigns)
	return msgs

# Pick a street guard worth moving INTO district `target`: prefer the unassigned,
# else one from a district that is currently over its desired count.
func _pick_movable_street_guard(pool: Array, target: int,
		desired: Dictionary, current: Dictionary):
	for g in pool:
		if g.strategic_district == target:
			continue
		if not _is_calm(g):
			continue
		var from_id: int = g.strategic_district
		if from_id < 0:
			return g
		if int(current.get(from_id, 0)) > int(desired.get(from_id, 0)):
			return g
	return null

func _deploy_to_district(g, district_id: int) -> void:
	g.strategic_district = district_id
	var route := _district_route(district_id)
	if route.size() >= 2:
		g.patrol_route = route
		g.route_idx = 0

# ---- Targeted raid ----------------------------------------------------------

func _maybe_raid() -> Array:
	var msgs: Array = []
	# Decide WHERE to strike from the occupier's own intel (known_resistance) — it
	# does NOT read the true safehouse address. It picks the district it most
	# suspects and commits guards to a BELIEVED location there.
	var d: Dictionary = gw.strategic.most_known_district()
	if d.is_empty() or float(d.get("known_resistance", 0.0)) < RAID_INTEL_THRESHOLD:
		return msgs
	var district_id: int = int(d["id"])
	if gw.economy != null and not gw.economy.spend("occupier", RAID_COST):
		return msgs

	var v: Dictionary = gw.strategic.occupier_view(district_id)
	var intel: float = float(v.get("known_resistance", 0.0))
	var guess: Vector2i = _believed_safehouse_tile(district_id)
	var raiders: int = _dispatch_raiders(guess, RAID_GUARDS)
	# Whether the raid actually finds the cell depends on intel quality + force —
	# not on knowing the address. A confident raid can still come up empty.
	var p: float = clampf(RAID_BASE + RAID_INTEL_W * intel + RAID_PER_GUARD * raiders, 0.05, 0.95)
	# Acting on the lead consumes most of it, win or lose.
	d["known_resistance"] = intel * 0.5

	if _rng.randf() < p:
		# The raid hit home — the WORLD now resolves what was actually there
		# (legitimate: the simulation knows the truth, the occupier didn't).
		var sh: Dictionary = _true_safehouse(district_id)
		var cell: Dictionary = gw.resistance_net.cell_of_district(district_id)
		if sh.is_empty():
			msgs.append("[OCC] Raid swept district %d but the lead was stale — nothing there." % district_id)
		else:
			msgs.append_array(_raid_success(d, sh, cell))
	else:
		msgs.append("[OCC] Raid on district %d found nothing — bad intel." % district_id)
	return msgs

# A plausible location the occupier BELIEVES a safehouse might be — derived from
# district-level intel only (the district anchor), never the true tile.
func _believed_safehouse_tile(district_id: int) -> Vector2i:
	var st: Dictionary = gw.strategic.state_of(district_id)
	return st.get("anchor", Vector2i(gw.width / 2, gw.height / 2))

func _raid_success(d: Dictionary, sh: Dictionary, cell: Dictionary) -> Array:
	var msgs: Array = []
	sh["discovered"] = true
	# Disrupt the cell: scatter several members; destroy a small cell outright.
	var losses: int = 0
	if not cell.is_empty():
		var members: Array = cell["member_ids"]
		var to_lose: int = clampi(int(ceil(members.size() * 0.5)), 1, members.size())
		for _i in range(to_lose):
			if members.is_empty():
				break
			var mid = members.pop_back()
			var c = gw.resistance_net._civ_by_id.get(mid)
			if c != null:
				c.recruited = false
				c.cell_id = -1
			losses += 1
		cell["morale"] = maxf(0.0, float(cell["morale"]) - 0.25)
		cell["exposure"] = 0.0   # the heat is off this address now
	# Remove the discovered safehouse (its stash is lost with it).
	gw.resistance_net.safehouses.erase(sh)
	# Strategic feedback: intel consumed, control reasserted... but brutality
	# against the neighbourhood nudges popular support toward the resistance.
	d["known_resistance"] = float(d["known_resistance"]) * 0.2
	d["heat"] = maxf(0.0, float(d["heat"]) - 0.15)
	d["occupier_control"] = minf(1.0, float(d["occupier_control"]) + 0.10)
	gw.resistance_support = minf(1.0, gw.resistance_support + 0.03)
	msgs.append("[OCC] RAID SUCCESS — safehouse in district %d seized, %d operatives lost." % [
		int(d["id"]), losses])
	return msgs

# Redirect up to `n` calm guards nearest the target to a loop around it.
func _dispatch_raiders(target: Vector2i, n: int) -> int:
	var calm: Array = []
	for p_obj in gw.patrols:
		var p = p_obj
		if p.is_alive() and _is_calm(p):
			calm.append(p)
	calm.sort_custom(func(a, b):
		return (abs(a.x - target.x) + abs(a.y - target.y)) < (abs(b.x - target.x) + abs(b.y - target.y)))
	var route := _ring_route(target)
	var sent: int = 0
	for p in calm:
		if sent >= n:
			break
		p.strategic_role = "raid"
		if route.size() >= 2:
			p.patrol_route = route
			p.route_idx = 0
		sent += 1
	return sent

# WORLD RESOLUTION ONLY — reads ground truth to determine what a raid that has
# already succeeded actually found. Never called from the targeting/decision path.
func _true_safehouse(district_id: int) -> Dictionary:
	for sh in gw.resistance_net.safehouses:
		if int(sh["district"]) == district_id:
			return sh
	return {}

# ---- Route building ---------------------------------------------------------

# A spread of passable waypoints inside a district for a roving street patrol.
func _district_route(district_id: int) -> Array:
	var tiles: Array = []
	var grid: Array = gw.district_grid
	if grid.is_empty():
		return tiles
	# Coarse scan (step 3) to keep it cheap on the 192² grid.
	for y in range(0, gw.height, 3):
		var row: Array = grid[y]
		for x in range(0, gw.width, 3):
			if row[x] == district_id and (gw.world[y][x] as Tile).is_passable():
				tiles.append(Vector2i(x, y))
	if tiles.size() <= ROUTE_WAYPOINTS:
		return tiles
	var route: Array = []
	var stride: int = tiles.size() / ROUTE_WAYPOINTS
	for i in range(ROUTE_WAYPOINTS):
		route.append(tiles[i * stride])
	return route

# A small ring of passable tiles around a point (raid cordon).
func _ring_route(center: Vector2i) -> Array:
	var route: Array = []
	for off in [Vector2i(2,0), Vector2i(0,2), Vector2i(-2,0), Vector2i(0,-2),
				Vector2i(2,2), Vector2i(-2,-2)]:
		var t: Vector2i = center + off
		if t.x >= 0 and t.x < gw.width and t.y >= 0 and t.y < gw.height \
				and (gw.world[t.y][t.x] as Tile).is_passable():
			route.append(t)
	if route.is_empty():
		route.append(center)
	return route

# ---- Helpers ----------------------------------------------------------------

func _alive_guards() -> Array:
	var out: Array = []
	for p in gw.patrols:
		if p.is_alive():
			out.append(p)
	return out

func _guards_with_role(role: String) -> Array:
	var out: Array = []
	for p in gw.patrols:
		if p.is_alive() and p.strategic_role == role:
			out.append(p)
	return out

func _count_role(role: String) -> int:
	var n: int = 0
	for p in gw.patrols:
		if p.is_alive() and p.strategic_role == role:
			n += 1
	return n

func _is_calm(p) -> bool:
	return p.alert_state == "patrol" and p.active_contract == null

# A calm guard still on site duty (not already street/raid), preferring roving
# road guards over building/perimeter sentries so sites keep their defenders.
func _find_calm_site_guard():
	var fallback = null
	for p in gw.patrols:
		if not p.is_alive() or p.strategic_role != "" or not _is_calm(p):
			continue
		if p.guard_group == "":
			return p          # roving road guard — ideal
		if fallback == null:
			fallback = p
	return fallback

func _street_count_by_district(pool: Array) -> Dictionary:
	var out: Dictionary = {}
	for g in pool:
		if g.strategic_district >= 0:
			out[g.strategic_district] = int(out.get(g.strategic_district, 0)) + 1
	return out

# Distribute `total` guards across districts proportional to priority (largest
# remainder), so the counts sum exactly to `total`.
func _apportion(prio: Dictionary, total: int) -> Dictionary:
	var sum: float = 0.0
	for id in prio:
		sum += float(prio[id])
	var out: Dictionary = {}
	if sum <= 0.0 or total <= 0:
		return out
	var rema: Array = []
	var assigned: int = 0
	for id in prio:
		var exact: float = float(prio[id]) / sum * float(total)
		var base: int = int(floor(exact))
		out[id] = base
		assigned += base
		rema.append({"id": id, "frac": exact - base})
	rema.sort_custom(func(a, b): return a["frac"] > b["frac"])
	var i: int = 0
	while assigned < total and i < rema.size():
		out[rema[i]["id"]] = int(out[rema[i]["id"]]) + 1
		assigned += 1
		i += 1
	return out

func _districts_by_priority(prio: Dictionary) -> Array:
	var ids: Array = prio.keys()
	ids.sort_custom(func(a, b): return float(prio[a]) > float(prio[b]))
	return ids

func _top_priority_district(prio: Dictionary) -> int:
	var best: int = -1
	var best_p: float = -1.0
	for id in prio:
		if float(prio[id]) > best_p:
			best_p = float(prio[id])
			best = id
	return best
