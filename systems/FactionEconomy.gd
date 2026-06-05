class_name FactionEconomy
extends RefCounted

# ============================================================================
# FactionEconomy — resource pools for both factions (campaign slice #2).
#
# Each faction holds a small set of resources. Income and upkeep are resolved
# once per strategic turn (driven by StrategicSim) from the live world state:
# population, control, support, troop count, and which strategic sites the
# occupier holds. Later slices SPEND these pools — recruitment (#3), weapon
# acquisition (#4), and the two commander AIs (#5/#6) — via spend()/can_afford().
#
# Resource meanings
#   Resistance: funds, weapons, ammo, intel, recruits, supplies
#   Occupier:   funds, supplies, intel, reinforcement_budget, manpower_reserve
# ============================================================================

# ---- Starting pools ---------------------------------------------------------
const START := {
	"resistance": {"funds": 50.0, "weapons": 3.0, "ammo": 30.0,
				   "intel": 5.0, "recruits": 0.0, "supplies": 20.0},
	"occupier":   {"funds": 500.0, "supplies": 200.0, "intel": 50.0,
				   "reinforcement_budget": 10.0, "manpower_reserve": 20.0},
}

# ---- Tuning (per strategic turn) -------------------------------------------
# Occupier
const TAX_PER_CAPITA:    float = 0.45   # funds per civilian, scaled by control
const OCC_SUPPLY_BASE:   float = 24.0   # baseline supply line
const OCC_SUPPLY_CACHE:  float = 14.0   # bonus per held supply_cache site
const OCC_INTEL_BASE:    float = 4.0
const OCC_INTEL_RADIO:   float = 6.0    # bonus per held radio_tower
const GUARD_UPKEEP:      float = 3.2    # funds per alive guard per turn
const OCC_REINFORCE_RATE: float = 0.5   # reinforcement budget regen per turn (needs funds)

# Resistance
const DONATION_PER_CAPITA: float = 0.30 # funds per civilian, scaled by support
const RECRUIT_PER_CAPITA:  float = 0.020# willing recruits per civilian, only from pro-resistance support
const RES_SUPPLY_BASE:     float = 3.0
const RES_SUPPLY_SUPPORT:  float = 10.0 # supplies scaled by support
const RES_INTEL_BASE:      float = 2.0
const SUPPLY_PER_MEMBER:   float = 1.0  # supplies consumed per active operative/turn
const FUNDS_PER_MEMBER:    float = 0.8  # funds consumed per active operative/turn

# ---------------------------------------------------------------------------
var gw           = null
var res: Dictionary = {}      # faction -> {resource: amount}
# Per-turn ledger (last resolve), for UI / debugging.
var last_income: Dictionary = {}
var last_upkeep: Dictionary = {}

func initialize(game_world) -> void:
	gw = game_world
	res = {}
	for faction in START:
		res[faction] = (START[faction] as Dictionary).duplicate(true)
	last_income = {}
	last_upkeep = {}

# ---- Pool access ------------------------------------------------------------

func amount(faction: String, key: String) -> float:
	return float((res.get(faction, {}) as Dictionary).get(key, 0.0))

func add(faction: String, key: String, delta: float) -> void:
	var pool: Dictionary = res.get(faction, {})
	pool[key] = maxf(0.0, float(pool.get(key, 0.0)) + delta)

func can_afford(faction: String, cost: Dictionary) -> bool:
	for key in cost:
		if amount(faction, key) < float(cost[key]):
			return false
	return true

# Spend a cost dict atomically; returns false (and spends nothing) if unaffordable.
func spend(faction: String, cost: Dictionary) -> bool:
	if not can_afford(faction, cost):
		return false
	for key in cost:
		add(faction, key, -float(cost[key]))
	return true

# ---------------------------------------------------------------------------
# Resolve income & upkeep for one strategic turn. Returns log lines.

func resolve_turn() -> Array:
	if gw == null:
		return []
	var pop:      float = float(_alive_civilians())
	var gctrl:    float = gw.strategic.global_control()  if gw.strategic != null else 0.7
	var gsupport: float = gw.strategic.global_support()  if gw.strategic != null else gw.resistance_support
	var guards:   float = float(gw.alive_patrol_count())
	var members:  float = float(gw.operatives.size())
	var sites:    Dictionary = _count_sites()

	# ---- Occupier ----
	var occ_funds_in: float = TAX_PER_CAPITA * pop * gctrl
	var occ_supply_in: float = OCC_SUPPLY_BASE \
		+ OCC_SUPPLY_CACHE * float(sites.get("supply_cache", 0))
	var occ_intel_in: float = OCC_INTEL_BASE \
		+ OCC_INTEL_RADIO * float(sites.get("radio_tower", 0))
	var occ_upkeep: float = GUARD_UPKEEP * guards

	add("occupier", "funds", occ_funds_in - occ_upkeep)
	add("occupier", "supplies", occ_supply_in)
	add("occupier", "intel", occ_intel_in)
	# Reinforcement budget regenerates only while the treasury is solvent.
	if amount("occupier", "funds") > 0.0:
		add("occupier", "reinforcement_budget", OCC_REINFORCE_RATE)

	# ---- Resistance ----
	var res_funds_in: float = DONATION_PER_CAPITA * pop * gsupport
	var res_recruit_in: float = RECRUIT_PER_CAPITA * pop * maxf(0.0, (gsupport - 0.5) * 2.0)
	var res_supply_in: float = RES_SUPPLY_BASE + RES_SUPPLY_SUPPORT * gsupport
	var res_intel_in: float = RES_INTEL_BASE
	var res_supply_upkeep: float = SUPPLY_PER_MEMBER * members
	var res_funds_upkeep: float = FUNDS_PER_MEMBER * members

	add("resistance", "funds", res_funds_in - res_funds_upkeep)
	add("resistance", "recruits", res_recruit_in)
	add("resistance", "supplies", res_supply_in - res_supply_upkeep)
	add("resistance", "intel", res_intel_in)

	last_income = {
		"occupier":   {"funds": occ_funds_in, "supplies": occ_supply_in, "intel": occ_intel_in},
		"resistance": {"funds": res_funds_in, "recruits": res_recruit_in,
					   "supplies": res_supply_in, "intel": res_intel_in},
	}
	last_upkeep = {
		"occupier":   {"funds": occ_upkeep},
		"resistance": {"funds": res_funds_upkeep, "supplies": res_supply_upkeep},
	}

	var msgs: Array = []
	msgs.append("[ECON] Occupier: funds %.0f (+%.0f −%.0f)  supplies %.0f  intel %.0f  reinf %.1f" % [
		amount("occupier", "funds"), occ_funds_in, occ_upkeep,
		amount("occupier", "supplies"), amount("occupier", "intel"),
		amount("occupier", "reinforcement_budget")])
	msgs.append("[ECON] Resistance: funds %.0f  recruits %.1f  supplies %.0f  weapons %.0f  intel %.0f" % [
		amount("resistance", "funds"), amount("resistance", "recruits"),
		amount("resistance", "supplies"), amount("resistance", "weapons"),
		amount("resistance", "intel")])
	if amount("occupier", "funds") <= 0.0:
		msgs.append("[ECON] Occupier treasury strained — control too low to fund the garrison.")
	return msgs

# ---------------------------------------------------------------------------

func _alive_civilians() -> int:
	var n: int = 0
	for c in gw.civilians:
		if c.is_alive():
			n += 1
	return n

# Count strategic sites the occupier currently holds (all of them, for now —
# ownership/capture flags arrive with the raid system in a later slice).
func _count_sites() -> Dictionary:
	var counts: Dictionary = {}
	for b in gw.buildings:
		# Captured sites no longer pay the occupier their bonus.
		if String((b as Dictionary).get("held_by", "occupier")) != "occupier":
			continue
		var t: String = String((b as Dictionary).get("type", ""))
		counts[t] = int(counts.get(t, 0)) + 1
	return counts
