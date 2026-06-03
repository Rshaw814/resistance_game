class_name CivilianAgent
extends RefCounted

# CivilianAgent — a lightly-simulated non-combatant.
#
# Phase 1: identity, home/work assignment, family links, and starting position.
# Movement (home↔work schedule) and threat response (flee / hide / protect
# family / rare fight-back) come in later phases.

var id:    int     = -1
var x:     int     = 0
var y:     int     = 0
var hp:    int     = 30
var alive: bool    = true

# Anchors (grid tiles) — access points at the building, not the wall itself.
var home_tile: Vector2i = Vector2i(-1, -1)
var work_tile: Vector2i = Vector2i(-1, -1)

# Other civilian ids sharing this home.
var family: Array = []

# Behaviour state machine (used from Phase 3 onward).
var state: String = "at_home"   # at_home | commuting | at_work | flee | hide | cower | fight
var fear:  float  = 0.0         # 0–1, rises near danger, decays when safe

# Small, per-civilian variable willingness to fight back when prompted.
var fight_back_chance: float = 0.0

# Schedule + movement (Phase 2).
var commute_jitter: float   = 0.0          # ±offset so households don't move in lockstep
var path:           Array   = []           # cached grid route (Array[Vector2i])
var path_idx:       int     = 0
var path_dest:      Vector2i = Vector2i(-999, -999)
var repath_cd:      int     = 0            # ticks until a fresh path may be computed

# Threat response (Phase 3).
var fight_committed: bool    = false        # rolled and chose to fight this encounter
var last_threat:     Vector2i = Vector2i(-1, -1)
var melee_cd:        int     = 0            # ticks until the next desperate swing

# Leisure strolling.
var wander_target:   Vector2i = Vector2i(-999, -999)
var wander_cd:       int      = 0


func _init(cid: int, hx: int, hy: int) -> void:
	id        = cid
	x         = hx
	y         = hy
	home_tile = Vector2i(hx, hy)
	fight_back_chance = randf_range(0.0, 0.18)
	commute_jitter    = randf_range(-0.06, 0.06)


var killed_by: String = ""   # faction attributed with the killing blow


func take_damage(amount: int, faction: String = "occupier") -> void:
	hp = maxi(0, hp - amount)
	if hp <= 0:
		alive     = false
		killed_by = faction


func is_alive() -> bool:
	return alive and hp > 0
