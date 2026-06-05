extends RefCounted

# ============================================================================
# WeaponAcquisition — how the resistance arms itself (campaign slice #4).
#
# Three channels, cheapest/safest to riskiest/biggest:
#   1. Loot off guards   — event-driven. Every guard the resistance kills drops a
#                          weapon + ammo into the nearest safehouse stash.
#   2. Black market      — strategic action. Spend funds for weapons/ammo, with a
#                          sting risk that feeds occupier intel & heat.
#   3. Armory raid       — strategic operation. A strong cell assaults an armory
#                          site: success seizes a large cache and CAPTURES the
#                          site (removing the occupier's supply/arsenal benefit);
#                          failure costs members and exposure.
#
# Source of truth for arsenal SIZE is FactionEconomy ("weapons"/"ammo"); safehouse
# stashes track WHERE recent gains are kept (so raids on a safehouse can seize
# them later, slice #5). This slice ships the mechanisms + a minimal driver so
# they fire and are observable; the full preference policy is the op AI (slice #6).
# ============================================================================

# ---- Tuning ----------------------------------------------------------------
# Looting
const LOOT_WEAPONS: float = 1.0    # a downed guard yields ~one weapon
const LOOT_AMMO:    float = 4.0

# Black market
const BM_PRICE_WEAPON: float = 35.0   # funds per weapon
const BM_AMMO_PER_BUY: float = 6.0    # ammo bundled per weapon bought
const BM_STING_CHANCE: float = 0.18   # base chance a deal is a sting
const BM_MAX_BATCH:    int   = 3      # weapons bought per market run

# Armory raid
const RAID_MIN_MEMBERS: int   = 5
const RAID_COST       := {"funds": 30.0}
const RAID_BASE:        float = 0.30
const RAID_PER_MEMBER:  float = 0.05   # each raider adds to success odds
const RAID_DEF_PER_GUARD: float = 0.06 # each defending guard subtracts
const RAID_HAUL_WEAPONS: float = 8.0   # seized on success
const RAID_HAUL_AMMO:    float = 40.0
const RAID_MEMBER_LOSS_FAIL: int = 2   # members lost on a failed raid

# Driver thresholds
const LOW_ARSENAL: float = 6.0    # below this the resistance shops the black market

# ---------------------------------------------------------------------------
var gw         = null
var _rng       := RandomNumberGenerator.new()

func initialize(game_world) -> void:
	gw = game_world
	_rng.randomize()

# ---------------------------------------------------------------------------
# 1. Loot — called from GameWorld.record_kill() when any guard dies.

func loot_guard(patrol) -> void:
	if gw == null or gw.economy == null:
		return
	gw.economy.add("resistance", "weapons", LOOT_WEAPONS)
	gw.economy.add("resistance", "ammo", LOOT_AMMO)
	var sh = _nearest_safehouse(Vector2i(patrol.x, patrol.y))
	if not sh.is_empty():
		var stash: Dictionary = sh["stash"]
		stash["weapons"] = float(stash.get("weapons", 0.0)) + LOOT_WEAPONS
		stash["ammo"]    = float(stash.get("ammo", 0.0)) + LOOT_AMMO

# ---------------------------------------------------------------------------
# 2. Black market — buy weapons with funds; risk a sting.

func black_market_buy(batch: int = BM_MAX_BATCH) -> Array:
	var msgs: Array = []
	if gw == null or gw.economy == null:
		return msgs
	var qty: int = batch
	# Clamp to affordability.
	while qty > 0 and not gw.economy.can_afford("resistance", {"funds": BM_PRICE_WEAPON * qty}):
		qty -= 1
	if qty <= 0:
		return msgs

	gw.economy.spend("resistance", {"funds": BM_PRICE_WEAPON * qty})

	# A sting: the contact is an informant. Goods don't arrive and the meet feeds
	# occupier intel/heat where it happened.
	var deal_tile: Vector2i = _market_district_tile()
	if _rng.randf() < BM_STING_CHANCE:
		if gw.strategic != null:
			gw.strategic.report_incident(deal_tile, "black_market_sting", "resistance", 0.18)
		msgs.append("[ARMS] Black-market deal was a sting — funds lost, the meet was watched.")
		return msgs

	var sh = _nearest_safehouse(deal_tile)
	_deposit(sh, qty * 1.0, qty * BM_AMMO_PER_BUY)
	msgs.append("[ARMS] Black market: acquired %d weapons (−%.0f funds)." % [qty, BM_PRICE_WEAPON * qty])
	return msgs

# ---------------------------------------------------------------------------
# 3. Armory raid — a cell assaults an armory site.

func can_raid_armory(cell: Dictionary) -> bool:
	if cell.is_empty() or int(cell["member_ids"].size()) < RAID_MIN_MEMBERS:
		return false
	if not gw.economy.can_afford("resistance", RAID_COST):
		return false
	return not _find_armory().is_empty()

func armory_raid(cell: Dictionary) -> Array:
	var msgs: Array = []
	var armory := _find_armory()
	if armory.is_empty() or not gw.economy.spend("resistance", RAID_COST):
		return msgs
	var target: Vector2i = armory.get("center", Vector2i.ZERO)

	var raiders: int = int(cell["member_ids"].size())
	var defenders: int = _guards_near(target, 12)
	var p: float = RAID_BASE \
		+ RAID_PER_MEMBER * raiders \
		- RAID_DEF_PER_GUARD * defenders \
		+ 0.15 * (float(cell["morale"]) - 0.5)
	p = clampf(p, 0.05, 0.95)

	# A raid is loud regardless of outcome — heat + intel spike at the armory.
	if gw.strategic != null:
		gw.strategic.report_incident(target, "armory_raid", "resistance", 0.35)

	if _rng.randf() < p:
		armory["held_by"] = "resistance"     # site captured — occupier loses its benefit
		_deposit(_nearest_safehouse(target), RAID_HAUL_WEAPONS, RAID_HAUL_AMMO)
		cell["morale"] = minf(1.0, float(cell["morale"]) + 0.10)
		gw.resistance_support = minf(1.0, gw.resistance_support + 0.04)
		msgs.append("[ARMS] ARMORY RAID SUCCESS — site captured, %d weapons seized!" % int(RAID_HAUL_WEAPONS))
	else:
		_lose_members(cell, RAID_MEMBER_LOSS_FAIL)
		cell["morale"] = maxf(0.0, float(cell["morale"]) - 0.12)
		cell["exposure"] = minf(1.0, float(cell["exposure"]) + 0.20)
		msgs.append("[ARMS] Armory raid REPULSED — raiders lost, cell shaken.")
	return msgs

# ---------------------------------------------------------------------------
# Driver — minimal acquisition policy, run each strategic turn. The richer
# decision-making (weigh against other ops) lands in slice #6.

func on_strategic_turn() -> Array:
	var msgs: Array = []
	if gw == null or gw.resistance_net == null:
		return msgs

	# Shop the black market when the arsenal runs low and there is cash.
	if gw.economy.amount("resistance", "weapons") < LOW_ARSENAL \
			and gw.economy.can_afford("resistance", {"funds": BM_PRICE_WEAPON}):
		msgs.append_array(black_market_buy())

	# Opportunistic armory raid: pick the strongest cell that can pull it off, but
	# only occasionally (it is a major, risky undertaking).
	if not _find_armory().is_empty() and _rng.randf() < 0.25:
		var best := _strongest_raid_cell()
		if not best.is_empty():
			msgs.append_array(armory_raid(best))
	return msgs

# ---------------------------------------------------------------------------
# Helpers

func _deposit(sh: Dictionary, weapons: float, ammo: float) -> void:
	gw.economy.add("resistance", "weapons", weapons)
	gw.economy.add("resistance", "ammo", ammo)
	if not sh.is_empty():
		var stash: Dictionary = sh["stash"]
		stash["weapons"] = float(stash.get("weapons", 0.0)) + weapons
		stash["ammo"]    = float(stash.get("ammo", 0.0)) + ammo

func _nearest_safehouse(tile: Vector2i) -> Dictionary:
	var best: Dictionary = {}
	var best_d: int = 1 << 30
	for sh in gw.resistance_net.safehouses:
		var t: Vector2i = sh["tile"]
		var d: int = abs(t.x - tile.x) + abs(t.y - tile.y)
		if d < best_d:
			best_d = d
			best = sh
	return best

# Find an armory the resistance knows about — only in districts where local
# support is strong enough that civilian informants would have identified it.
func _find_armory() -> Dictionary:
	if gw.strategic == null:
		return {}
	for b in gw.buildings:
		if String(b.get("type", "")) != "armory":
			continue
		if String(b.get("held_by", "occupier")) != "occupier":
			continue
		var did: int = gw.district_at(b.get("center", Vector2i(-1,-1)))
		if did < 0:
			continue
		var st: Dictionary = gw.strategic.state_of(did)
		# Need at least moderate support in the district to have reliable intel.
		if float(st.get("support", 0.0)) >= 0.45:
			return b
	return {}

func _guards_near(tile: Vector2i, radius: int) -> int:
	var n: int = 0
	for p_obj in gw.patrols:
		var p = p_obj
		if p.is_alive() and abs(p.x - tile.x) + abs(p.y - tile.y) <= radius:
			n += 1
	return n

func _market_district_tile() -> Vector2i:
	# Deals happen where support is high and the occupier is thin — least risky.
	if gw.strategic == null:
		return Vector2i(gw.width / 2, gw.height / 2)
	var best: Dictionary = {}
	var best_s: float = -INF
	for d in gw.strategic.districts:
		var s: float = float(d["support"]) - 0.5 * gw.strategic._presence_factor(d)
		if s > best_s:
			best_s = s
			best = d
	return best.get("anchor", Vector2i(gw.width / 2, gw.height / 2))

func _strongest_raid_cell() -> Dictionary:
	var best: Dictionary = {}
	var best_n: int = RAID_MIN_MEMBERS - 1
	for cell in gw.resistance_net.cells:
		var n: int = int(cell["member_ids"].size())
		if n > best_n:
			best_n = n
			best = cell
	if best.is_empty() or not gw.economy.can_afford("resistance", RAID_COST):
		return {}
	return best

func _lose_members(cell: Dictionary, count: int) -> void:
	for _i in range(count):
		if int(cell["member_ids"].size()) <= 1:
			break   # keep the leader
		var mid = cell["member_ids"].pop_back()
		var c = gw.resistance_net._civ_by_id.get(mid)
		if c != null:
			c.recruited = false
			c.cell_id = -1
