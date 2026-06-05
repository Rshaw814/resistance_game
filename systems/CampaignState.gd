extends RefCounted

# ============================================================================
# CampaignState — win/lose + occupier escalation ladder (campaign slice #8).
#
# Run last on every strategic turn. It:
#   1. Measures the campaign: a "liberation progress" from support, occupier
#      control, and captured sites; and a "threat" the occupier feels.
#   2. Drives the occupier ESCALATION LADDER (tiers 0–3): more reinforcements and,
#      at higher tiers, CRACKDOWNS that suppress the hottest district but radicalise
#      it (the core tension — brute force buys short-term control at the cost of
#      long-term support).
#   3. Checks win/lose: LIBERATED (resistance) or CRUSHED (occupier).
# ============================================================================

# ---- Win / lose thresholds -------------------------------------------------
const LIBERATION_SUPPORT: float = 0.72   # popular support to tip toward freedom
const LIBERATION_CONTROL: float = 0.38   # occupier control must fall below this (with support)
const COLLAPSE_CONTROL:   float = 0.20   # …or control collapses outright (occupation can't hold)
const COLLAPSE_TURNS:     int   = 3      # control must stay collapsed this many turns (not a blip)
const LIBERATION_SITES:   float = 0.60   # …or this fraction of sites captured
const CRUSHED_SUPPORT:    float = 0.18   # support floor → resistance loses heart
const MIN_TURNS:          int   = 3      # no result before this (let it warm up)

# ---- Escalation ------------------------------------------------------------
const TIER_T := [0.12, 0.24, 0.40]       # threat cut points for tiers 1/2/3
const REINFORCE_BY_TIER := [0, 1, 2, 3]  # reinforcement queue added per turn
const CRACKDOWN_CIVS_BY_TIER := [0, 0, 2, 4]  # civilians harmed in a crackdown

# ---------------------------------------------------------------------------
var gw                  = null
var status:    String   = "ongoing"
var tier:      int      = 0
var threat:    float    = 0.0
var liberation: float   = 0.0            # 0..1 progress toward liberation
var _collapse_streak: int = 0            # consecutive turns of collapsed control
var _rng       := RandomNumberGenerator.new()

func initialize(game_world) -> void:
	gw = game_world
	status = "ongoing"
	tier = 0
	threat = 0.0
	liberation = 0.0
	_rng.randomize()

# ---------------------------------------------------------------------------

func on_strategic_turn() -> Array:
	if gw == null or gw.strategic == null:
		return []
	var msgs: Array = []
	_measure()
	if status == "ongoing":
		msgs.append_array(_escalate())
		msgs.append_array(_check_result())
	msgs.append("[CITY] %s | liberation %.0f%%  occupier-grip %.0f%%  threat %.2f (tier %d)" % [
		status.to_upper(), liberation * 100.0, gw.strategic.global_control() * 100.0,
		threat, tier])
	return msgs

# ---- Measurement -----------------------------------------------------------

func _measure() -> void:
	var support: float = gw.strategic.global_support()
	var control: float = gw.strategic.global_control()
	var sites_lost: float = _sites_lost_fraction()

	# Liberation progress: high support, collapsed control, captured sites.
	liberation = clampf(
		0.45 * support + 0.35 * (1.0 - control) + 0.20 * sites_lost, 0.0, 1.0)

	# Threat the occupier perceives (drives escalation).
	var members: float = float(gw.resistance_net.total_members()) if gw.resistance_net != null else 0.0
	threat = clampf(
		0.45 * gw.strategic.mean_heat() \
		+ 0.30 * maxf(0.0, support - 0.40) \
		+ 0.15 * sites_lost \
		+ 0.10 * clampf(members / 40.0, 0.0, 1.0), 0.0, 1.0)

	# Escalation tier from threat (ratchets up; eases down slowly).
	var want: int = 0
	for t in TIER_T:
		if threat >= t:
			want += 1
	tier = want if want > tier else maxi(tier - 1, want)

func _sites_lost_fraction() -> float:
	var total: int = 0
	var lost: int = 0
	for b in gw.buildings:
		total += 1
		if String(b.get("held_by", "occupier")) != "occupier":
			lost += 1
	return float(lost) / float(maxi(total, 1))

# ---- Escalation effects ----------------------------------------------------

func _escalate() -> Array:
	var msgs: Array = []

	# Bankruptcy spiral: if the occupation can't fund its garrison, troops withdraw.
	# Fewer boots → lower presence → control slips → more sites fall → income drops
	# further. This is the resistance's economic path to liberation.
	if gw.economy != null and gw.economy.amount("occupier", "funds") <= 0.0:
		var gone: int = gw.disband_guards(2)
		if gone > 0:
			msgs.append("[CITY] Occupier treasury empty — %d troops withdrawn for lack of pay." % gone)

	if tier <= 0:
		return msgs

	# Reinforcements — feed the existing spawn queue so real guards arrive.
	var reinf: int = REINFORCE_BY_TIER[mini(tier, REINFORCE_BY_TIER.size() - 1)]
	if reinf > 0 and gw.economy != null \
			and gw.economy.amount("occupier", "reinforcement_budget") >= reinf:
		gw.economy.add("occupier", "reinforcement_budget", -reinf)
		gw.reinforcement_queue += reinf
		msgs.append("[CITY] Escalation tier %d — %d reinforcements called up." % [tier, reinf])

	# Crackdown — suppress the hottest district, at a cost in popular support.
	var civs: int = CRACKDOWN_CIVS_BY_TIER[mini(tier, CRACKDOWN_CIVS_BY_TIER.size() - 1)]
	if civs > 0:
		msgs.append_array(_crackdown(civs))
	return msgs

func _crackdown(max_civs: int) -> Array:
	var d: Dictionary = gw.strategic.hottest_district()
	if d.is_empty() or float(d["heat"]) < 0.15:
		return []
	var did: int = int(d["id"])
	# Harm civilians in the district (occupier brutality → support backlash via
	# harm_civilian), then suppress local heat and reassert control.
	var harmed: int = 0
	for c in gw.civilians:
		if harmed >= max_civs:
			break
		if c.is_alive() and gw.district_at(c.home_tile) == did:
			gw.harm_civilian(c, 999, "occupier")
			harmed += 1
	d["heat"] = maxf(0.0, float(d["heat"]) - 0.30)
	d["occupier_control"] = minf(1.0, float(d["occupier_control"]) + 0.12)
	# Intimidation: survivors in the district are cowed (support falls). This is the
	# occupier's lever AGAINST the martyrdom backlash that harm_civilian creates —
	# brute force can break a population's will, not only enrage it.
	var cowed: int = 0
	for c in gw.civilians:
		if cowed >= 80:
			break
		if c.is_alive() and gw.district_at(c.home_tile) == did:
			c.support = clampf(c.support - 0.10, -1.0, 1.0)
			cowed += 1
	if harmed > 0:
		return ["[CITY] CRACKDOWN in district %d — %d civilians killed; the district is cowed but seething." % [did, harmed]]
	return []

# ---- Win / lose ------------------------------------------------------------

func _check_result() -> Array:
	if gw.strategic.turn < MIN_TURNS:
		return []
	var support: float = gw.strategic.global_support()
	var control: float = gw.strategic.global_control()

	# Track a SUSTAINED control collapse (a transient early dip must not end it).
	_collapse_streak = (_collapse_streak + 1) if control <= COLLAPSE_CONTROL else 0

	# Liberation: command centre taken, OR control collapses for several turns,
	# OR a popular uprising with broken grip, OR enough strategic sites captured.
	if _command_center_lost() \
			or _collapse_streak >= COLLAPSE_TURNS \
			or (support >= LIBERATION_SUPPORT and control <= LIBERATION_CONTROL) \
			or _sites_lost_fraction() >= LIBERATION_SITES:
		status = "liberated"
		gw.campaign_over.emit("liberated")
		return ["[CITY] *** THE CITY IS LIBERATED — the occupation has lost control. ***"]

	# Crushed: the network is gone, or support has been beaten out of the people.
	var members: int = gw.resistance_net.total_members() if gw.resistance_net != null else 0
	var cells: int = gw.resistance_net.cells.size() if gw.resistance_net != null else 0
	if (cells == 0 and members == 0) or support <= CRUSHED_SUPPORT:
		status = "crushed"
		gw.campaign_over.emit("crushed")
		return ["[CITY] *** THE RESISTANCE IS CRUSHED — the occupation reasserts its grip. ***"]
	return []

func _command_center_lost() -> bool:
	for b in gw.buildings:
		if String(b.get("type", "")) == "command_center" \
				and String(b.get("held_by", "occupier")) != "occupier":
			return true
	return false
