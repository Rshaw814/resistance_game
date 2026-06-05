extends RefCounted

# ============================================================================
# ResistanceStrategy — the resistance's strategic op-selection AI (slice #6).
#
# Replaces the simple acquisition driver from slice #4. Each strategic turn it
# evaluates a MENU of operations, scores each by expected value
#     score = reward * P(success) - risk * P(failure)
# gated by preconditions + affordability (FactionEconomy), and executes the best
# few within a per-turn action budget. The executors are the slice-#4 weapon
# channels (black market / armory raid) plus new strategic ops implemented here
# (sabotage, ambush, propaganda) and a defensive "lay low" when exposure is high.
#
# Recruitment + organic spread stay in ResistanceNetwork (baseline growth); this
# layer decides the ACTIVE operations the cells undertake.
# ============================================================================

const ACTIONS_PER_TURN: int = 2

# Op tuning ------------------------------------------------------------------
const LOW_ARSENAL:    float = 6.0
const PROP_COST       := {"funds": 12.0}
const SABOTAGE_COST   := {"funds": 20.0, "weapons": 2.0}
const AMBUSH_COST     := {"ammo": 8.0}
const AMBUSH_MIN_MEMBERS: int = 3
const SABOTAGE_MIN_MEMBERS: int = 4

const SITE_VALUE := {
	"command_center": 1.0, "armory": 0.8, "barracks": 0.7, "fuel_depot": 0.6,
	"radio_tower": 0.6, "prison": 0.5, "supply_cache": 0.5, "motor_pool": 0.5,
	"power_station": 0.6,
}

# ---------------------------------------------------------------------------
var gw   = null
var _rng := RandomNumberGenerator.new()
var last_choice: Array = []   # names of ops run last turn (for UI/debug)

func initialize(game_world) -> void:
	gw = game_world
	_rng.randomize()
	last_choice = []

# ---------------------------------------------------------------------------

func on_strategic_turn() -> Array:
	if gw == null or gw.resistance_net == null or gw.resistance_net.cells.is_empty():
		return []
	var msgs: Array = []
	last_choice = []

	var candidates := _evaluate_all()
	candidates.sort_custom(func(a, b): return float(a["score"]) > float(b["score"]))

	var run: int = 0
	for cand in candidates:
		if run >= ACTIONS_PER_TURN:
			break
		if float(cand["score"]) <= 0.0:
			break
		var fn: Callable = cand["fn"]
		var result: Array = fn.call()
		if not result.is_empty():
			msgs.append_array(result)
			last_choice.append(cand["name"])
			run += 1

	if run == 0:
		msgs.append("[RES-AI] Cells lie low this turn — no favourable operation.")
	return msgs

# ---------------------------------------------------------------------------
# Evaluation — each builder returns a candidate {name, score, fn} or {} if the
# operation is impossible/unaffordable right now.

func _evaluate_all() -> Array:
	var c: Array = []
	for cand in [_eval_arm(), _eval_armory_raid(), _eval_sabotage(),
				 _eval_ambush(), _eval_propaganda(), _eval_lay_low()]:
		if not cand.is_empty():
			c.append(cand)
	return c

func _eval_arm() -> Dictionary:
	var weapons: float = gw.economy.amount("resistance", "weapons")
	if weapons >= LOW_ARSENAL:
		return {}
	if not gw.economy.can_afford("resistance", {"funds": 35.0}):
		return {}
	# More urgent the more under-armed; cheap and reliable.
	var score: float = (LOW_ARSENAL - weapons) * 1.2 + 1.5
	return {"name": "black_market", "score": score,
			"fn": func(): return gw.arms.black_market_buy()}

func _eval_armory_raid() -> Dictionary:
	var cell := _strongest_cell()
	if cell.is_empty() or not gw.arms.can_raid_armory(cell):
		return {}
	var p := _raid_chance(cell)
	# Reward: weapons cache + site capture + support swing.
	var score: float = 12.0 * p - 4.0 * (1.0 - p)
	return {"name": "armory_raid", "score": score,
			"fn": func(): return gw.arms.armory_raid(cell)}

func _eval_sabotage() -> Dictionary:
	var cell := _strongest_cell()
	if cell.is_empty() or int(cell["member_ids"].size()) < SABOTAGE_MIN_MEMBERS:
		return {}
	if not gw.economy.can_afford("resistance", SABOTAGE_COST):
		return {}
	var site := _best_target_site()
	if site.is_empty():
		return {}
	var p := _op_chance(cell, site.get("center", Vector2i.ZERO), 0.50)
	var val: float = 6.0 * float(SITE_VALUE.get(String(site["type"]), 0.3))
	var score: float = val * p - 3.0 * (1.0 - p)
	return {"name": "sabotage", "score": score,
			"fn": func(): return _do_sabotage(cell, site)}

func _eval_ambush() -> Dictionary:
	var cell := _strongest_cell()
	if cell.is_empty() or int(cell["member_ids"].size()) < AMBUSH_MIN_MEMBERS:
		return {}
	if not gw.economy.can_afford("resistance", AMBUSH_COST):
		return {}
	if gw.economy.amount("resistance", "weapons") < 1.0:
		return {}
	var did: int = int(cell["district"])
	var anchor: Vector2i = gw.strategic.resistance_view(did).get("anchor", Vector2i.ZERO)
	var guards: int = _guards_in_district(did)
	if guards <= 0:
		return {}
	var p := _op_chance(cell, anchor, 0.55)
	var score: float = (2.0 + minf(guards, 4)) * p - 2.0 * (1.0 - p)
	return {"name": "ambush", "score": score,
			"fn": func(): return _do_ambush(cell, did)}

func _eval_propaganda() -> Dictionary:
	if not gw.economy.can_afford("resistance", PROP_COST):
		return {}
	var d := _propaganda_target()
	if d.is_empty():
		return {}
	# Worth most when recruitment is starved (low support but lots of people).
	var pop: float = float(d["population"])
	var headroom: float = 1.0 - float(d["support"])
	var score: float = 3.0 * headroom * clampf(pop / 150.0, 0.2, 1.5)
	return {"name": "propaganda", "score": score,
			"fn": func(): return _do_propaganda(d)}

func _eval_lay_low() -> Dictionary:
	var max_exp: float = 0.0
	for cell in gw.resistance_net.cells:
		max_exp = maxf(max_exp, float(cell["exposure"]))
	if max_exp < 0.35:
		return {}
	# Defensive: scoring rises with exposure so it beats risky ops when hot.
	return {"name": "lay_low", "score": 6.0 * max_exp,
			"fn": func(): return _do_lay_low()}

# ---------------------------------------------------------------------------
# Executors (new strategic ops; arm/raid reuse WeaponAcquisition)

func _do_sabotage(cell: Dictionary, site: Dictionary) -> Array:
	if not gw.economy.spend("resistance", SABOTAGE_COST):
		return []
	var target: Vector2i = site.get("center", Vector2i.ZERO)
	if gw.strategic != null:
		gw.strategic.report_incident(target, "sabotage", "resistance", 0.28)
	var p := _op_chance(cell, target, 0.50)
	if _rng.randf() < p:
		site["held_by"] = "resistance"     # site neutralised — occupier loses its bonus
		cell["morale"] = minf(1.0, float(cell["morale"]) + 0.08)
		gw.resistance_support = minf(1.0, gw.resistance_support + 0.03)
		return ["[RES-AI] SABOTAGE — %s in district %d neutralised." % [
			String(site["type"]), gw.district_at(target)]]
	else:
		_hurt_cell(cell, 1, 0.15)
		return ["[RES-AI] Sabotage on %s failed — a cell member was lost." % String(site["type"])]

func _do_ambush(cell: Dictionary, district_id: int) -> Array:
	if not gw.economy.spend("resistance", AMBUSH_COST):
		return []
	var anchor: Vector2i = gw.strategic.state_of(district_id).get("anchor", Vector2i.ZERO)
	if gw.strategic != null:
		gw.strategic.report_incident(anchor, "ambush", "resistance", 0.26)
	var p := _op_chance(cell, anchor, 0.55)
	if _rng.randf() < p:
		var killed := _kill_guards_in_district(district_id, 2)
		cell["morale"] = minf(1.0, float(cell["morale"]) + 0.05)
		return ["[RES-AI] AMBUSH in district %d — %d guards killed (weapons looted)." % [district_id, killed]]
	else:
		_hurt_cell(cell, 1, 0.12)
		return ["[RES-AI] Ambush in district %d went wrong — a fighter was lost." % district_id]

func _do_propaganda(d: Dictionary) -> Array:
	if not gw.economy.spend("resistance", PROP_COST):
		return []
	var did: int = int(d["id"])
	# Nudge a sample of residents toward the resistance — feeds future recruiting.
	var bumped: int = 0
	for c in gw.civilians:
		if not c.is_alive() or gw.district_at(c.home_tile) != did:
			continue
		c.support = clampf(c.support + 0.10, -1.0, 1.0)
		bumped += 1
		if bumped >= 120:
			break
	gw.resistance_support = minf(1.0, gw.resistance_support + 0.02)
	# Leaflets get noticed — a small intel bump.
	if gw.strategic != null:
		gw.strategic.report_incident(d.get("anchor", Vector2i.ZERO), "propaganda", "resistance", 0.05)
	return ["[RES-AI] PROPAGANDA in district %d — sentiment shifted (%d reached)." % [did, bumped]]

func _do_lay_low() -> Array:
	for cell in gw.resistance_net.cells:
		cell["exposure"] = float(cell["exposure"]) * 0.5
	return ["[RES-AI] Cells go dark to shed heat."]

# ---------------------------------------------------------------------------
# Shared helpers

func _strongest_cell() -> Dictionary:
	var best: Dictionary = {}
	var best_s: float = -1.0
	for cell in gw.resistance_net.cells:
		var s: float = float(cell["member_ids"].size()) * float(cell["morale"])
		if s > best_s:
			best_s = s
			best = cell
	return best

# Generic success chance for a cell operating at `target`, scaled by cell size,
# morale, and the local guard presence.
func _op_chance(cell: Dictionary, target: Vector2i, base: float) -> float:
	var members: int = int(cell["member_ids"].size())
	var defenders: int = _guards_near(target, 10)
	var p: float = base \
		+ 0.04 * members \
		+ 0.15 * (float(cell["morale"]) - 0.5) \
		- 0.05 * defenders \
		- 0.30 * float(cell["exposure"])
	return clampf(p, 0.05, 0.95)

func _raid_chance(cell: Dictionary) -> float:
	var armory: Dictionary = gw.arms._find_armory()
	if armory.is_empty():
		return 0.0
	return _op_chance(cell, armory.get("center", Vector2i.ZERO), 0.30)

# Sites the resistance targets for sabotage — only those it has reason to know
# about. A site is "knowable" when the district it's in has enough support/heat
# that civilian informants would have passed word through the network. We pick
# the highest-value site in the most-known district rather than reading the whole
# buildings list with god-view.
func _best_target_site() -> Dictionary:
	if gw.strategic == null:
		return {}
	# Find the district the resistance knows best (high support = good informants).
	var best_site: Dictionary = {}
	var best_v: float = 0.0
	for d in gw.strategic.districts:
		var rv: Dictionary = gw.strategic.resistance_view(int(d["id"]))
		var support: float = float(rv.get("support", 0.5))
		if support < 0.45:   # too hostile — no reliable informants here
			continue
		var did: int = int(d["id"])
		for b in gw.buildings:
			var t: String = String(b.get("type", ""))
			if t == "command_center":
				continue
			if String(b.get("held_by", "occupier")) != "occupier":
				continue
			if gw.district_at(b.get("center", Vector2i(-1,-1))) != did:
				continue
			# Site value scaled by local support (better informants = more confident intel).
			var v: float = float(SITE_VALUE.get(t, 0.0)) * support
			if v > best_v:
				best_v = v
				best_site = b
	return best_site

func _propaganda_target() -> Dictionary:
	# Populous district where the resistance knows support has room to grow.
	# Uses the resistance VIEW (which has true support via informants) — this is
	# legitimate: the resistance knows what civilians actually think through its
	# network. We target districts where support is low but population is high.
	var best: Dictionary = {}
	var best_s: float = -1.0
	for d in gw.strategic.districts:
		var rv: Dictionary = gw.strategic.resistance_view(int(d["id"]))
		if rv.is_empty() or int(rv.get("population", 0)) <= 0:
			continue
		var s: float = (1.0 - float(rv["support"])) * float(rv["population"])
		if s > best_s:
			best_s = s
			best = rv
	return best

# Guard count estimate from the strategic substrate — uses the occupier's
# OBSERVED presence (guards counted when they were last spotted in the district),
# NOT the true patrol positions. The resistance estimates from what its network
# can observe at street level, not omniscience over the whole map.
func _guards_in_district(district_id: int) -> int:
	if gw.strategic == null:
		return 0
	return int(gw.strategic.resistance_view(district_id).get("guards_estimate", 0))

# Estimated defenders near a tile: scale the district's presence count by the
# fraction of the district area the radius covers — a plausible guess, not truth.
func _guards_near(tile: Vector2i, radius: int) -> int:
	var district_id: int = gw.district_at(tile)
	var district_total: int = _guards_in_district(district_id)
	# Rough area fraction: (2r+1)² / district area. District area approximated as
	# width × height / num_districts. Clamped to the district total.
	var approx_area: float = float(gw.width * gw.height) / float(maxi(gw.strategic.districts.size(), 1))
	var sweep_area: float  = float((2 * radius + 1) * (2 * radius + 1))
	var frac: float = clampf(sweep_area / approx_area, 0.0, 1.0)
	return clampi(int(round(float(district_total) * frac)), 0, district_total)

# Ambush: the resistance doesn't know which guards to target by true position.
# Kill `count` guards that are in the operative's last known patrol area — which
# is the district anchor, not true coordinates. Operationally, the cell sets an
# ambush at the likely patrol route; any guard who passes through is at risk.
# We pick guards whose patrol route passes through the district.
func _kill_guards_in_district(district_id: int, count: int) -> int:
	var killed: int = 0
	for p in gw.patrols:
		if killed >= count:
			break
		# Use district-level routing — if the guard's strategic district or
		# patrol route anchor matches, they could plausibly walk into the ambush.
		if not p.is_alive():
			continue
		var p_district: int = gw.district_at(Vector2i(p.x, p.y))
		if p_district == district_id:
			p.hp = 0
			gw.record_kill(p)   # loots weapons + reports incident
			killed += 1
	return killed

# Scatter `count` members and dent morale (failed op fallout).
func _hurt_cell(cell: Dictionary, count: int, morale_hit: float) -> void:
	var members: Array = cell["member_ids"]
	for _i in range(count):
		if members.size() <= 1:
			break
		var mid = members.pop_back()
		var c = gw.resistance_net._civ_by_id.get(mid)
		if c != null:
			c.recruited = false
			c.cell_id = -1
	cell["morale"] = maxf(0.0, float(cell["morale"]) - morale_hit)
	cell["exposure"] = minf(1.0, float(cell["exposure"]) + 0.10)
