class_name MissionObjective
extends RefCounted

# ============================================================================
# MissionObjective — data class for a single mission sub-objective.
#
# Objectives begin UNDISCOVERED.  ResistanceCommandSystem discovers them when
# an operative is close enough to the building, and files a TYPE_BUILDING_FOUND
# report.  The commander learns about objectives only through that report flow
# (information boundary).
#
# MissionManager holds the ground-truth state; ResistanceWorldModel holds the
# commander's imperfect view (discovered_objectives dict).
# ============================================================================

# ---- State constants -------------------------------------------------------
const STATE_UNDISCOVERED: String = "undiscovered"
## Existence is known (from pre-mission intel) but exact location is not yet scouted.
const STATE_KNOWN:        String = "known"
const STATE_DISCOVERED:   String = "discovered"
const STATE_ACTIVE:       String = "active"
const STATE_COMPLETED:    String = "completed"
const STATE_FAILED:       String = "failed"

# ---- Objective type constants -----------------------------------------------
const TYPE_CAPTURE_COMMAND:      String = "capture_command_center"
const TYPE_DESTROY_BARRACKS:     String = "destroy_barracks"
const TYPE_RESCUE_PRISONERS:     String = "rescue_prisoners"
const TYPE_SABOTAGE_ARMORY:      String = "sabotage_armory"
const TYPE_CAPTURE_ARMORY:       String = "capture_armory"
# Extended site objectives
const TYPE_DESTROY_RADIO_TOWER:  String = "destroy_radio_tower"
const TYPE_SABOTAGE_FUEL_DEPOT:  String = "sabotage_fuel_depot"
const TYPE_CAPTURE_GRAIN_SILO:   String = "capture_grain_silo"
const TYPE_SABOTAGE_POWER:       String = "sabotage_power_station"
const TYPE_DESTROY_MOTOR_POOL:   String = "destroy_motor_pool"
const TYPE_LIBERATE_DETENTION:   String = "liberate_detention_facility"
const TYPE_RAID_SUPPLY_CACHE:    String = "raid_supply_cache"
const TYPE_DESTROY_WATCHTOWER:   String = "destroy_watchtower_post"
const TYPE_CLEAR_CHECKPOINT:     String = "clear_checkpoint"
const TYPE_SECURE_SAFE_HOUSE:    String = "secure_safe_house"

# ---- Identity ---------------------------------------------------------------
var objective_id:    int      = -1
var objective_type:  String   = ""
var building_type:   String   = ""    # "command_center" | "barracks" | "prison" | "armory"
var building_id:     int      = -1

# ---- Position ---------------------------------------------------------------
var position:        Vector2i = Vector2i(-1, -1)   # building center
var access_tile:     Vector2i = Vector2i(-1, -1)   # first passable tile outside south wall

# ---- State ------------------------------------------------------------------
var state:           String   = STATE_UNDISCOVERED
var required:        bool     = false   # must complete to win
var completed:       bool     = false
var failed:          bool     = false
var active:          bool     = false
var known:           bool     = false   # existence known, location not yet scouted
var discovered:      bool     = false

# ---- Tuning -----------------------------------------------------------------
var reward_value:    float    = 0.0
var risk_value:      float    = 0.0
var interaction_radius: int   = 3   # Manhattan-tile radius for valid interaction

# ---- Tick tracking ----------------------------------------------------------
var discovered_tick: int      = -1
var active_tick:     int      = -1
var completed_tick:  int      = -1
var failed_tick:     int      = -1


# =============================================================================
# State transitions
# =============================================================================

## Move from UNDISCOVERED to KNOWN (existence revealed, location still hidden).
func make_known(tick: int) -> void:
	if state == STATE_UNDISCOVERED:
		state = STATE_KNOWN
		known = true


## Move from UNDISCOVERED or KNOWN to DISCOVERED.  No-op if already discovered.
func discover(tick: int) -> void:
	if state in [STATE_UNDISCOVERED, STATE_KNOWN]:
		state          = STATE_DISCOVERED
		discovered     = true
		discovered_tick = tick


## Move from DISCOVERED to ACTIVE (operative on-site and interacting).
func activate(tick: int) -> void:
	if state == STATE_DISCOVERED:
		state       = STATE_ACTIVE
		active      = true
		active_tick = tick


## Mark completed.  Idempotent if already terminal.
func complete(tick: int) -> void:
	if state not in [STATE_COMPLETED, STATE_FAILED]:
		state          = STATE_COMPLETED
		completed      = true
		completed_tick = tick


## Mark failed (e.g., conflicting objective completed).  Idempotent.
func fail(tick: int) -> void:
	if state not in [STATE_COMPLETED, STATE_FAILED]:
		state      = STATE_FAILED
		failed     = true
		failed_tick = tick


# =============================================================================
# Query helpers
# =============================================================================

## True if actor_tile is within interaction_radius of the access tile.
func in_range(actor_tile: Vector2i) -> bool:
	return abs(actor_tile.x - access_tile.x) \
		+ abs(actor_tile.y - access_tile.y) <= interaction_radius
