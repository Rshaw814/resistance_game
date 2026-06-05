class_name StrategicSim
extends RefCounted

# ============================================================================
# StrategicSim — the strategic substrate (campaign slice #1).
#
# Layers a slow "strategic turn" on top of the 1 Hz tactical sim. It tracks,
# per district, the connective-tissue state that both faction AIs will later read
# and write: popular support, unrest (heat), occupier control, occupier troop
# presence, and the occupier's fog-of-war intel about resistance activity.
#
# This slice ONLY maintains the substrate + a reporting API. Resource pools,
# safehouses, recruitment, and the two commander AIs plug into these numbers in
# later slices.
# ============================================================================

const STRATEGIC_PERIOD: int = 300     # sim ticks per strategic turn (== DAY_TICKS)

# Per-turn decay toward calm / forgetting (multiplicative).
const HEAT_DECAY:  float = 0.88       # unrest cools if nothing keeps stoking it (lingers → builds pressure)
const INTEL_DECAY: float = 0.90       # occupier intel goes stale slowly

# A district is considered fully garrisoned at this many alive guards inside it.
const PRESENCE_SATURATION: float = 6.0

var gw                     = null     # GameWorld reference
var districts:   Array     = []       # parallel state dicts (see _make_state)
var _by_id:      Dictionary = {}      # district id -> state dict
var turn:        int       = 0

# ---------------------------------------------------------------------------

func initialize(game_world) -> void:
	gw = game_world
	districts = []
	_by_id = {}
	turn = 0
	for d in gw.districts:
		var st := _make_state(d)
		districts.append(st)
		_by_id[st["id"]] = st
	_compute_anchors()   # a guaranteed in-district tile per district (centroid may not be)
	_recompute_support()
	_recompute_population()
	_recompute_presence()
	_recompute_control()

# Find one real tile per district whose district_at() actually returns that id.
# The geometric centroid frequently lands in a neighbouring district, so callers
# that need an in-district reference point (raids, UI pins) should use "anchor".
func _compute_anchors() -> void:
	var found: Dictionary = {}
	var grid: Array = gw.district_grid
	if grid.is_empty():
		return
	for y in range(gw.height):
		var row: Array = grid[y]
		for x in range(gw.width):
			var id: int = row[x]
			if id >= 0 and _by_id.has(id) and not found.has(id):
				found[id] = true
				(_by_id[id] as Dictionary)["anchor"] = Vector2i(x, y)
		if found.size() >= _by_id.size():
			break

func _make_state(d: Dictionary) -> Dictionary:
	return {
		"id":                int(d.get("id", districts.size())),
		"type":              String(d.get("type", "")),
		"name":              String(d.get("name", "")),
		"centroid":          d.get("centroid", Vector2i.ZERO),
		"anchor":            d.get("centroid", Vector2i.ZERO),  # real in-district tile (set by _compute_anchors)
		"support":           0.5,    # 0 = pro-occupier, 1 = pro-resistance
		"heat":              0.0,    # 0..1 unrest / recent activity
		"occupier_control":  0.7,    # 0..1 how firmly the occupier holds it
		"occupier_presence": 0,      # alive guards currently inside the district
		"known_resistance":  0.0,    # 0..1 occupier intel confidence (fog of war)
		"population":        0,      # civilians who live here
		"incidents":         0,      # recent incident count (decays each turn)
	}

# ---------------------------------------------------------------------------
# Tick — called every sim tick from GameWorld.advance_tick(); only does work on
# the strategic period boundary. Returns log messages for that turn (or []).

func tick(sim_tick: int) -> Array:
	if districts.is_empty():
		return []
	if sim_tick % STRATEGIC_PERIOD != 0:
		return []
	return _strategic_turn()

func _strategic_turn() -> Array:
	turn += 1
	_recompute_support()
	_recompute_presence()
	for d in districts:
		d["heat"]             = d["heat"] * HEAT_DECAY
		d["known_resistance"] = d["known_resistance"] * INTEL_DECAY
		d["incidents"]        = int(d["incidents"] * 0.5)
	_recompute_control()

	var hot = hottest_district()
	var msg := "[STRAT] Turn %d — control %.0f%%  support %.0f%%  mean-heat %.2f" % [
		turn, global_control() * 100.0, global_support() * 100.0, mean_heat()]
	if hot != null and hot["heat"] > 0.05:
		msg += "  | hottest: %s (heat %.2f, intel %.2f)" % [
			_label(hot), hot["heat"], hot["known_resistance"]]
	return [msg]

# ---------------------------------------------------------------------------
# Reporting API — tactical events call this to perturb the substrate.
#   kind:      "atrocity" | "collateral" | "guard_killed" | "sabotage" | "gunfire" | ...
#   faction:   who caused it ("occupier" | "resistance")
#   magnitude: 0..1 strength of the bump.

func report_incident(tile: Vector2i, kind: String, faction: String, magnitude: float) -> void:
	if gw == null or districts.is_empty():
		return
	var id: int = gw.district_at(tile)
	if id < 0 or not _by_id.has(id):
		return
	var d: Dictionary = _by_id[id]
	d["incidents"] = int(d["incidents"]) + 1

	# Unrest rises from BOTH occupier brutality and visible resistance activity.
	d["heat"] = clampf(d["heat"] + magnitude, 0.0, 1.0)

	# Occupier intel rises when the resistance acts somewhere guards can witness it.
	# An atrocity by the occupier teaches them nothing about the resistance.
	if faction == "resistance":
		var witnessed: float = 0.30 + 0.70 * _presence_factor(d)
		d["known_resistance"] = clampf(
			d["known_resistance"] + magnitude * witnessed, 0.0, 1.0)

# ---------------------------------------------------------------------------
# Recompute passes.

func _recompute_support() -> void:
	# Mean civilian support per district (civ.support is -1..1 → mapped to 0..1),
	# blended toward the global resistance_support as a prior so empty districts
	# aren't stuck at neutral.
	var sum: Dictionary = {}
	var cnt: Dictionary = {}
	for c_obj in gw.civilians:
		var c = c_obj
		if not c.is_alive():
			continue
		var id: int = gw.district_at(c.home_tile)
		if id < 0:
			continue
		sum[id] = float(sum.get(id, 0.0)) + (c.support * 0.5 + 0.5)
		cnt[id] = int(cnt.get(id, 0)) + 1
	for d in districts:
		var id: int = d["id"]
		if int(cnt.get(id, 0)) > 0:
			d["support"] = float(sum[id]) / float(cnt[id])
		else:
			d["support"] = gw.resistance_support

func _recompute_population() -> void:
	var cnt: Dictionary = {}
	for c_obj in gw.civilians:
		var id: int = gw.district_at(c_obj.home_tile)
		if id >= 0:
			cnt[id] = int(cnt.get(id, 0)) + 1
	for d in districts:
		d["population"] = int(cnt.get(d["id"], 0))

func _recompute_presence() -> void:
	var cnt: Dictionary = {}
	for p_obj in gw.patrols:
		var p = p_obj
		if not p.is_alive():
			continue
		var id: int = gw.district_at(Vector2i(p.x, p.y))
		if id >= 0:
			cnt[id] = int(cnt.get(id, 0)) + 1
	for d in districts:
		d["occupier_presence"] = int(cnt.get(d["id"], 0))

func _recompute_control() -> void:
	for d in districts:
		var occ: float = 0.5
		occ += 0.40 * _presence_factor(d)        # boots on the ground hold it
		occ -= 0.50 * float(d["heat"])           # unrest erodes control
		occ -= 0.30 * (float(d["support"]) - 0.5) * 2.0  # hostile populace erodes it
		d["occupier_control"] = clampf(occ, 0.0, 1.0)

# ---------------------------------------------------------------------------
# Queries (used by later-slice AIs + UI).

func _presence_factor(d: Dictionary) -> float:
	return clampf(float(d["occupier_presence"]) / PRESENCE_SATURATION, 0.0, 1.0)

## Ground-truth district state — simulation use only. Do NOT call from faction
## decision code (ResistanceStrategy / OccupierStrategy) — use the faction views.
func state_of(district_id: int) -> Dictionary:
	return _by_id.get(district_id, {})

## Occupier's VIEW of a district: what the occupation apparatus actually knows.
## It measures heat (incidents), its own troop presence, and its intel on the
## resistance. It does NOT know true civilian support (hidden in hearts and minds).
## It infers unrest from heat and its grip from control, not from polling civilians.
func occupier_view(district_id: int) -> Dictionary:
	var d: Dictionary = _by_id.get(district_id, {})
	if d.is_empty():
		return {}
	return {
		"id":                d["id"],
		"heat":              d["heat"],              # observable: incidents/unrest
		"occupier_control":  d["occupier_control"],  # observable: its own grip
		"occupier_presence": d["occupier_presence"], # observable: its own troops
		"known_resistance":  d["known_resistance"],  # occupier's own intel
		# Inferred support proxy: low control + high heat → hostile population.
		# The occupier estimates, not measures.
		"support_estimate":  clampf(1.0 - float(d["occupier_control"]) + float(d["heat"]) * 0.5, 0.0, 1.0),
	}

## Resistance's VIEW of a district: what the network knows through informants.
## It knows civilian sentiment well (through trusted contacts), can observe
## guard activity roughly, but doesn't have precise occupier control figures.
func resistance_view(district_id: int) -> Dictionary:
	var d: Dictionary = _by_id.get(district_id, {})
	if d.is_empty():
		return {}
	return {
		"id":             d["id"],
		"support":        d["support"],              # known: civilian informants
		"heat":           d["heat"],                 # observable: visible incidents
		"population":     d["population"],
		"anchor":         d["anchor"],
		# Guard presence is estimated from street observation, not surveillance.
		"guards_estimate": d["occupier_presence"],   # roughly right, may lag
		# The resistance doesn't know the occupier's intel on itself.
	}

func global_control() -> float:
	var num: float = 0.0
	var den: float = 0.0
	for d in districts:
		var w: float = float(maxi(int(d["population"]), 1))
		num += float(d["occupier_control"]) * w
		den += w
	return (num / den) if den > 0.0 else 0.7

func global_support() -> float:
	var num: float = 0.0
	var den: float = 0.0
	for d in districts:
		var w: float = float(maxi(int(d["population"]), 1))
		num += float(d["support"]) * w
		den += w
	return (num / den) if den > 0.0 else gw.resistance_support

func mean_heat() -> float:
	if districts.is_empty():
		return 0.0
	var s: float = 0.0
	for d in districts:
		s += float(d["heat"])
	return s / float(districts.size())

func hottest_district() -> Dictionary:
	var best: Dictionary = {}
	var best_h: float = -1.0
	for d in districts:
		if float(d["heat"]) > best_h:
			best_h = float(d["heat"])
			best = d
	return best

# District the occupier is most confident hides resistance activity (raid target).
func most_known_district() -> Dictionary:
	var best: Dictionary = {}
	var best_k: float = -1.0
	for d in districts:
		if float(d["known_resistance"]) > best_k:
			best_k = float(d["known_resistance"])
			best = d
	return best

func _label(d: Dictionary) -> String:
	var n: String = String(d["name"])
	return n if n != "" else ("%s #%d" % [d["type"], d["id"]])
