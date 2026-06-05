extends RefCounted

# ============================================================================
# ResistanceNetwork — the strategic resistance organization (campaign slice #3).
#
# Distinct from the tactical ResistanceCellAgent (player-commandable fighters):
# this is the clandestine org that GROWS over the campaign. It owns safehouses
# and strategic cells, and runs a recruitment loop once per strategic turn that
# spends the resistance's economy pools (recruits/funds/supplies) and rolls each
# attempt against the target's hidden support + social ties. Failed approaches
# can be betrayed, feeding the occupier's intel (StrategicSim.known_resistance).
#
# Data-first: cells and safehouses are plain Dictionaries so the eventual UI and
# the later op-selection AI (slice #6) can read them without coupling.
#
#   safehouse: {id, tile, district, capacity, stash{weapons,ammo,supplies},
#               occupants[civ_id], exposure(0..1), discovered}
#   cell:      {id, district, leader_id, member_ids[], morale, exposure,
#               safehouse_id}
# ============================================================================

# ---- Tuning ----------------------------------------------------------------
const RECRUIT_SUPPORT_MIN: float = 0.05   # hidden support (−1..1) to even consider
const NEW_CELL_SUPPORT:    float = 0.55   # district support (0..1) needed to spread
const MAX_ATTEMPTS_PER_CELL: int = 3      # recruitment approaches per cell per turn
const CELL_CAPACITY:       int   = 8      # members before a cell needs to split (later)

# Costs (spent from FactionEconomy).
const APPROACH_COST  := {"funds": 4.0}                       # per recruitment attempt
const FOUND_COST     := {"funds": 40.0, "supplies": 15.0}    # found a new cell + safehouse

# Recruitment roll weights.
const BASE_SUCCESS: float = 0.25
const SUP_W:        float = 0.50   # candidate support
const TIE_W:        float = 0.30   # fraction of their social circle already in
const EXP_W:        float = 0.40   # cell exposure penalty
const INTEL_W:      float = 0.30   # occupier intel in district penalty

const SAFEHOUSE_CAPACITY: int   = 6
const EXPOSURE_DECAY:     float = 0.85   # per turn, if the cell lies low

# ---------------------------------------------------------------------------
var gw                = null
var safehouses: Array = []
var cells:      Array = []
var _next_sh:   int   = 0
var _next_cell: int   = 0
var _rng        := RandomNumberGenerator.new()
var _civ_by_id: Dictionary = {}   # id -> CivilianAgent

func initialize(game_world) -> void:
	gw = game_world
	safehouses = []
	cells = []
	_next_sh = 0
	_next_cell = 0
	_rng.randomize()
	_civ_by_id = {}
	for c in gw.civilians:
		_civ_by_id[c.id] = c
		c.recruited = false
		c.cell_id = -1
	_found_initial_cell()

# ---------------------------------------------------------------------------
# Founding

# Seed one founding cell wherever the single most-sympathetic civilian lives.
# (Picking by district-mean support can land on a tiny high-support district with
# no actually-recruitable resident; anchoring on a real candidate guarantees a
# viable nucleus.) Costs nothing — the movement already exists in spirit.
func _found_initial_cell() -> void:
	if gw.strategic == null or gw.strategic.districts.is_empty():
		return
	var leader = null
	var best_s: float = RECRUIT_SUPPORT_MIN
	for c in gw.civilians:
		if c.recruited or not c.is_alive():
			continue
		if gw.district_at(c.home_tile) < 0:
			continue
		if c.support > best_s:
			best_s = c.support
			leader = c
	if leader == null:
		return
	_create_cell(gw.district_at(leader.home_tile))

func _create_cell(district_id: int) -> Dictionary:
	# Leader = most supportive un-recruited civilian living in the district.
	var leader = _best_candidate(district_id, null)
	if leader == null:
		return {}
	var sh := _place_safehouse(district_id)
	var cell := {
		"id":          _next_cell,
		"district":    district_id,
		"leader_id":   leader.id,
		"member_ids":  [leader.id],
		"morale":      0.7,
		"exposure":    0.0,
		"safehouse_id": sh.get("id", -1),
	}
	_next_cell += 1
	cells.append(cell)
	_enlist(leader, cell)
	if not sh.is_empty():
		sh["occupants"].append(leader.id)
	return cell

func _place_safehouse(district_id: int) -> Dictionary:
	# Choose a quiet, high-support home tile inside the district.
	var best_tile := Vector2i(-1, -1)
	var best_score: float = -INF
	for c in gw.civilians:
		if gw.district_at(c.home_tile) != district_id:
			continue
		# Prefer supportive neighbourhoods; later we'll also weight low traffic.
		var score: float = CivilianSystem.support_near(c.home_tile, 10)
		if score > best_score:
			best_score = score
			best_tile = c.home_tile
	if best_tile == Vector2i(-1, -1):
		# Fall back to the district anchor.
		var st: Dictionary = gw.strategic.state_of(district_id)
		best_tile = st.get("anchor", Vector2i(-1, -1))
	var sh := {
		"id":        _next_sh,
		"tile":      best_tile,
		"district":  district_id,
		"capacity":  SAFEHOUSE_CAPACITY,
		"stash":     {"weapons": 0.0, "ammo": 0.0, "supplies": 0.0},
		"occupants": [],
		"exposure":  0.0,
		"discovered": false,
	}
	_next_sh += 1
	safehouses.append(sh)
	return sh

# ---------------------------------------------------------------------------
# Strategic turn — recruit + spread.

func on_strategic_turn() -> Array:
	if gw == null or cells.is_empty():
		return []
	var msgs: Array = []

	# 1. Existing cells recruit.
	for cell in cells:
		msgs.append_array(_cell_recruit(cell))
		# Exposure cools if they were not heavily active.
		cell["exposure"] = float(cell["exposure"]) * EXPOSURE_DECAY

	# 2. Organic spread: found a cell in a newly-sympathetic district.
	msgs.append_array(_maybe_spread())

	var summary := "[RESIST] cells=%d  members=%d  safehouses=%d" % [
		cells.size(), total_members(), safehouses.size()]
	msgs.append(summary)
	return msgs

func _cell_recruit(cell: Dictionary) -> Array:
	var msgs: Array = []
	var district_id: int = int(cell["district"])
	var st: Dictionary = gw.strategic.state_of(district_id)
	var district_intel: float = float(st.get("known_resistance", 0.0))

	for _i in range(MAX_ATTEMPTS_PER_CELL):
		if int(cell["member_ids"].size()) >= CELL_CAPACITY:
			break
		if not gw.economy.can_afford("resistance", APPROACH_COST):
			break
		var cand = _best_candidate(district_id, cell)
		if cand == null:
			break
		gw.economy.spend("resistance", APPROACH_COST)

		var p: float = _success_chance(cand, cell, district_intel)
		var roll: float = _rng.randf()
		if roll < p:
			_enlist(cand, cell)
			cell["member_ids"].append(cand.id)
			cell["morale"] = minf(1.0, float(cell["morale"]) + 0.02)
			# Consume one unit of willing-recruit potential if available.
			gw.economy.add("resistance", "recruits", -1.0)
		else:
			# Failure: chance of betrayal scales with how lukewarm they were.
			var betray: float = clampf(0.18 - 0.16 * cand.support, 0.03, 0.30)
			if _rng.randf() < betray:
				cell["exposure"] = minf(1.0, float(cell["exposure"]) + 0.12)
				gw.strategic.report_incident(cand.home_tile, "informant", "resistance", 0.10)
				msgs.append("[RESIST] A recruitment approach in district %d was reported to the occupier." % district_id)
	return msgs

func _maybe_spread() -> Array:
	var msgs: Array = []
	if not gw.economy.can_afford("resistance", FOUND_COST):
		return msgs
	for d in gw.strategic.districts:
		var id: int = int(d["id"])
		if _has_cell(id):
			continue
		if int(d["population"]) <= 0:
			continue
		if float(d["support"]) < NEW_CELL_SUPPORT:
			continue
		# Need at least one willing candidate to lead it.
		if _best_candidate(id, null) == null:
			continue
		if not gw.economy.spend("resistance", FOUND_COST):
			break
		var cell := _create_cell(id)
		if not cell.is_empty():
			msgs.append("[RESIST] New cell established in district %d (support %.2f)." % [id, d["support"]])
		break   # at most one new cell per turn — grow steadily, not explosively
	return msgs

# ---------------------------------------------------------------------------
# Recruitment helpers

# Best un-recruited, sympathetic civilian living in the district. If a cell is
# given, social ties to its members raise priority.
func _best_candidate(district_id: int, cell):
	var best = null
	var best_score: float = -INF
	for c in gw.civilians:
		if c.recruited or not c.is_alive():
			continue
		if c.support < RECRUIT_SUPPORT_MIN:
			continue
		if gw.district_at(c.home_tile) != district_id:
			continue
		var score: float = c.support
		if cell != null:
			score += TIE_W * _tie_fraction(c, cell)
		if score > best_score:
			best_score = score
			best = c
	return best

# Fraction of a candidate's social circle (friends+family) already in the cell.
func _tie_fraction(c, cell) -> float:
	var circle: Array = c.friends if not c.friends.is_empty() else c.family
	if circle.is_empty():
		return 0.0
	var members: Dictionary = {}
	for mid in cell["member_ids"]:
		members[mid] = true
	var hit: int = 0
	for fid in circle:
		if members.has(fid):
			hit += 1
	return float(hit) / float(circle.size())

func _success_chance(cand, cell, district_intel: float) -> float:
	var p: float = BASE_SUCCESS
	p += SUP_W * maxf(0.0, cand.support)
	p += TIE_W * _tie_fraction(cand, cell)
	p -= EXP_W * float(cell["exposure"])
	p -= INTEL_W * district_intel
	return clampf(p, 0.02, 0.95)

func _enlist(c, cell) -> void:
	c.recruited = true
	c.cell_id = int(cell["id"])

# ---------------------------------------------------------------------------
# Queries

func _has_cell(district_id: int) -> bool:
	for cell in cells:
		if int(cell["district"]) == district_id:
			return true
	return false

func total_members() -> int:
	var n: int = 0
	for cell in cells:
		n += int(cell["member_ids"].size())
	return n

func cell_of_district(district_id: int) -> Dictionary:
	for cell in cells:
		if int(cell["district"]) == district_id:
			return cell
	return {}
