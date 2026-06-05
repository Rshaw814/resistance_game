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

# Social network (static for now) — friend ids (includes family + neighbours).
var friends: Array = []

# Political leaning ∈ [-1, 1]: -1 = pro-occupation, +1 = pro-resistance.
# Seeded sparsely then diffused along the friend network at world-gen.
# Hidden from other actors — recruiting/sharing intel will be a risky roll
# against this value (added soon, not yet).
var support: float = 0.0

# Resistance organization (campaign slice #3). A recruited civilian secretly
# belongs to a strategic cell; they still live their civilian life on the surface.
var recruited: bool = false
var cell_id:   int  = -1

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

# Personality / tendencies (0–1) — bias which leisure destinations are chosen,
# making free-time activity varied and non-deterministic per person.
var religiousness: float = 0.0   # likelihood of visiting church
var drinking:      float = 0.0   # likelihood of visiting bars (esp. at night)
var fitness:       float = 0.0   # likelihood of visiting parks
var sociability:   float = 0.0   # general appetite to go out vs stay home
var church_day:    int   = 0     # which day-of-cycle this person attends church

# Free-time destination (chosen by personality + time, re-rolled per outing).
var dest_kind: String  = "home"  # home | market | park | bar | church
var dest_tile: Vector2i = Vector2i(-1, -1)
var dest_cd:   int      = 0       # stay timer (ticks down only once arrived)
var commute_guard: int  = 0       # ticks spent commuting; caps to avoid stuck routes


# Reset runtime state for a new episode without touching identity, home/work,
# family/friend network, support, or personality — those are world-level data
# that don't change between episodes on the same map.
func reset_for_episode() -> void:
	x              = home_tile.x if home_tile != Vector2i(-1,-1) else 0
	y              = home_tile.y if home_tile != Vector2i(-1,-1) else 0
	hp             = 30
	alive          = true
	recruited      = false
	cell_id        = -1
	state          = "at_home"
	fear           = 0.0
	fight_committed = false
	last_threat    = Vector2i(-1,-1)
	melee_cd       = 0
	path           = []
	path_idx       = 0
	path_dest      = Vector2i(-999,-999)
	repath_cd      = 0
	wander_target  = Vector2i(-999,-999)
	wander_cd      = 0
	dest_kind      = "home"
	dest_tile      = Vector2i(-1,-1)
	dest_cd        = 0
	commute_guard  = 0
	killed_by      = ""

func _init(cid: int, hx: int, hy: int) -> void:
	id        = cid
	x         = hx
	y         = hy
	home_tile = Vector2i(hx, hy)
	fight_back_chance = randf_range(0.0, 0.18)
	commute_jitter    = randf_range(-0.06, 0.06)
	religiousness     = randf()
	drinking          = randf()
	fitness           = randf()
	sociability       = randf_range(0.2, 1.0)
	church_day        = randi() % 4


var killed_by: String = ""   # faction attributed with the killing blow


func take_damage(amount: int, faction: String = "occupier") -> void:
	hp = maxi(0, hp - amount)
	if hp <= 0:
		alive     = false
		killed_by = faction


func is_alive() -> bool:
	return alive and hp > 0
