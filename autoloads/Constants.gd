extends Node

# --- World ---
const TILE_SIZE:  float = 4.0   # metres per tile in 3D world
const HILL_SCALE: float = 3.5   # multiplier: tile.height units → world metres
# Updated at generation to match the actual world size (48 for single-biome
# archetypes, 192 for the region). ALL nav/belief/danger/pathfinding systems
# read from here — no hardcoded 48 anywhere else.
var GRID_W: int = 48
var GRID_H: int = 48
const PLAYER_START: Vector2i = Vector2i(2, 2)  # player and world-gen safe zone origin

# --- Simulation ---
const SIM_TICK_INTERVAL: float = 1.0  # seconds between strategic ticks

# --- Player real-time ---
const PLAYER_MAX_HP: int = 150
const PLAYER_MAX_STAMINA: float = 100.0
const PLAYER_STAMINA_REGEN: float = 8.0       # per second (standing still)
const PLAYER_STAMINA_REGEN_MOVE: float = 3.0  # per second (walking)
const PLAYER_MOVE_SPEED: float = 6.0          # m/s base
const PLAYER_VISION_RADIUS: int = 7           # tiles, Bresenham

# Wound-level move speed multipliers
const WOUND_SPEED_MULT: Array = [1.0, 0.85, 0.65, 0.45]  # none/light/serious/critical

# Action cooldowns (seconds)
const ACTION_COOLDOWNS: Dictionary = {
	"move":        0.07,  # seconds between grid steps
	"shoot":       0.2,
	"aim":         1.2,
	"grenade":     4.0,
	"melee":       1.0,
	"suppress":    0.4,
	"heal":        8.0,
	"sabotage":   12.0,
	"recon":       6.0,
	"recruit":    10.0,
	"gather":      8.0,
	"call_backup":15.0,
	"throw_rock":  1.5,
}

# Stamina costs (absolute drain on use)
const STAMINA_COSTS: Dictionary = {
	"shoot":    5.0,
	"grenade": 10.0,
	"melee":   20.0,
	"sprint":  25.0,  # per second while sprinting
	"suppress": 3.0,
}

# --- Patrol ---
const PATROL_VISION_RADIUS: int = 6
const PATROL_ALERT_VISION_RADIUS: int = 8
const PATROL_VISION_ARC_DEG: float = 90.0
const PATROL_ALERT_ARC_DEG: float = 160.0
const PATROL_BASE_HP: int = 90
const PATROL_REINFORCEMENT_TICKS: int = 8

# Alert state tick thresholds
const ALERT_SUSPICIOUS_TICKS: int = 2
const ALERT_SEARCH_TICKS: int = 12   # base hunt/sweep duration (was 6 — felt too short)
const ALERT_RETURN_TICKS: int = 8    # cautious-return duration  (was 4)

# Probabilistic action tuning (Phase 3)
const HUNTING_ABANDON_CONF:     float = 0.35  # retained for DebugUI / external reads

# On-hit escalation — taking a bullet is a major event
const ON_HIT_HUNT_TICKS:    int = 45   # shot guard hunts this many ticks before sweeping
const ON_HIT_SWEEP_TICKS:   int = 42   # shot guard sweeps this many ticks  (was 60 — reduced with tier-2 duration)
const SHOT_ALERT_RADIUS:    int = 10   # tiles — guards within this range are force-alerted
const SHOT_NEARBY_HUNT_TICKS:  int = 30   # nearby force-alerted guards hunt this long
const SHOT_NEARBY_SWEEP_TICKS: int = 28   # nearby force-alerted guards sweep  (was 40)

# Alert tier — slow-moving ratchet that persists independently of suspicion.
# Tier 2 = confirmed sighting; tier 1 = heard something / received radio intel.
# Each tier sets a suspicion floor (so guards don't fully calm down mid-search)
# and widens senses (vision arc and hearing threshold).
# NOTE: tier 2 was 80 ticks — data showed 47.9% of all guard ticks were at tier 2
# with only a 25.7% win rate (vs 37.9% at tier 1). Persistent tier 2 traps guards in
# unproductive sweep loops.  45 ticks is still a strong response to a confirmed sighting
# but lets guards normalise faster when the operative has clearly slipped away.
const ALERT_TIER_2_DURATION:  int   = 45    # ticks before tier 2 drops to tier 1  (was 80)
const ALERT_TIER_1_DURATION:  int   = 120   # ticks before tier 1 drops to tier 0  (unchanged — tier 1 wins most)
const ALERT_TIER_SUS_FLOOR:   Array = [0.0, 0.15, 0.35]   # min suspicion at tier 0/1/2
const ALERT_TIER_ARC_BONUS:   float = 20.0  # extra vision-arc degrees per tier level

# Sweep-abandon thresholds — when BOTH conditions hold, a guard mid-sweep exits
# early rather than grinding through its full commitment timer.
# Derived from the ML action model: belief_conf ≤ 0.325 + suspicion ≤ 0.111 → return.
# We use effective_confidence (cleared-zone-aware) and a suspicion threshold
# relative to the tier floor so the check scales correctly at all alert levels.
const SWEEP_ABANDON_CONF:      float = 0.10  # effective_confidence below this → consider stopping
const SWEEP_ABANDON_SUS_DELTA: float = 0.10  # suspicion must be within this margin above the tier floor

# Pursue-staleness cap — guards chasing a moving belief never close to within 2 tiles
# because the belief position updates each tick the player moves.  The 330k dataset
# showed a 93.8% pursue self-loop with median dist_to_belief = 11 tiles.
# After PURSUE_STALE_EXTENSIONS consecutive 5–9-tick commitment extensions without
# convergence, the guard abandons pursuit and sweeps the last known area instead.
# 3 extensions ≈ 3 × 7 ticks = ~21 extra pursuit ticks after initial 2–4, capped total ~25.
const PURSUE_STALE_EXTENSIONS: int = 3
# Guards alerted via group radio within this range receive force_alert (active pursuit);
# beyond it they receive a softer inject_group_intel (belief update + tier raise).
const GROUP_RADIO_ACTIVE_RADIUS: int = 12

# --- Weapon profiles ---
#
# Guards and resistance operatives each carry one weapon profile determined by
# their guard_type/rank or res_role at spawn time.  Profiles drive combat
# outcomes directly so variant guard compositions create different tactical
# situations and generate richer training data.
#
# Guard assignment (rank checked first, guard_type if rank is generic):
#   commander / squad_leader → scoped_rifle   (long range, high damage, slow fire)
#   veteran                  → rifle          (standard issue)
#   interior guard_type      → smg            (close-quarters, rapid fire)
#   perimeter guard_type     → smg            (building perimeter)
#   road guard_type          → pistol         (checkpoint sidearm)
#   guard / recruit          → rifle / pistol
#
# Resistance assignment by res_role:
#   scout    → suppressed_pistol   (very quiet, short range — stealth-focused)
#   saboteur → smg                 (aggressive CQC infiltration)
#   fighter  → pistol              (freed prisoners, improvised)
#   others   → rifle               (standard operative loadout)

const GUARD_WEAPON_PROFILES: Dictionary = {
    "pistol": {
        "weapon_type":  "pistol",
        "engage_range": 5,
        "dmg_min":      8,
        "dmg_max":      16,
        "cooldown":     2,
        "hit_base":     0.50,
        "hit_dropoff":  0.07,
    },
    "smg": {
        "weapon_type":  "smg",
        "engage_range": 6,
        "dmg_min":      8,
        "dmg_max":      18,
        "cooldown":     1,     # faster rate of fire than rifle
        "hit_base":     0.48,
        "hit_dropoff":  0.07,
    },
    "rifle": {
        "weapon_type":  "rifle",
        "engage_range": 9,
        "dmg_min":      14,
        "dmg_max":      26,
        "cooldown":     2,
        "hit_base":     0.62,
        "hit_dropoff":  0.04,
    },
    "scoped_rifle": {
        "weapon_type":  "scoped_rifle",
        "engage_range": 13,
        "dmg_min":      22,
        "dmg_max":      38,
        "cooldown":     3,     # bolt-action — slower follow-up shots
        "hit_base":     0.72,
        "hit_dropoff":  0.025,
    },
}

const OPERATIVE_WEAPON_PROFILES: Dictionary = {
    "suppressed_pistol": {
        "weapon_type":  "suppressed_pistol",
        "engage_range": 6,
        "dmg_min":      8,
        "dmg_max":      14,
        "noise_action": "crouch_move",   # suppressed: barely louder than a footstep
    },
    "pistol": {
        "weapon_type":  "pistol",
        "engage_range": 6,
        "dmg_min":      10,
        "dmg_max":      18,
        "noise_action": "shoot",
    },
    "smg": {
        "weapon_type":  "smg",
        "engage_range": 7,
        "dmg_min":      10,
        "dmg_max":      22,
        "noise_action": "shoot",
    },
    "rifle": {
        "weapon_type":  "rifle",
        "engage_range": 9,
        "dmg_min":      15,
        "dmg_max":      30,
        "noise_action": "shoot",
    },
}

# --- Noise ---
const NOISE_LEVELS: Dictionary = {
	"silent":   0,
	"whisper":  1,
	"quiet":    2,
	"normal":   3,
	"loud":     5,
	"gunshot":  8,
	"explosion":12,
}

const NOISE_ACTIONS: Dictionary = {
	"move":         "quiet",      # normal walking — inaudible to calm guards, heard by alert guards at close range
	"crouch_move":  "whisper",    # near-silent; only hunting/sweeping guards at 0–1 tiles notice
	"sprint":       "loud",       # was "normal" — running is very noticeable; heard by patrol within ~7 tiles
	"shoot":        "gunshot",
	"melee":        "normal",
	"grenade":      "explosion",
	"suppress":     "loud",
	"sabotage":     "loud",
	"door_break":   "loud",
	"throw_rock":   "loud",
	"guard_hit":    "loud",       # impact + shout when a guard takes a bullet
}

# Patrol hearing thresholds by alert state (noise level that triggers a state change)
const PATROL_HEAR_THRESHOLD: Dictionary = {
	"patrol":          3,    # was 4 — guards now hear sprinting and loud sounds; walking still silent
	"curious":         2,    # investigating — lower threshold keeps guard alert
	"hunting":         1,
	"sweeping":        1,
	"cautious_return": 2,    # elevated over normal patrol; guard is still wary
}

# --- Cover ---
# Guard peek cycle: how long a guard is exposed when popping out to fire,
# and how long they wait hugged behind cover between peeks.
const COVER_PEEK_DURATION_MIN: int = 2
const COVER_PEEK_DURATION_MAX: int = 3
const COVER_PEEK_INTERVAL_MIN: int = 4
const COVER_PEEK_INTERVAL_MAX: int = 8

const COVER_VALUES: Dictionary = {
	"open":       0.0,
	"low_cover":  0.3,
	"high_cover": 0.6,
	"wall":       0.85,
	"rubble":     0.4,
	"sandbag":    0.68,
	"armory":     0.85,
	"barracks":   0.85,
	"prison":     0.85,
	# Industrial / compound terrain
	"concrete":   0.0,    # flat lot — open ground, no cover
	"dirt":       0.0,    # open ground variant (parking / loading apron)
	"fence":      0.5,    # chain-link / barrier — partial cover, impassable
	"watchtower": 0.85,   # structure base — high cover
	"warehouse":  0.85,   # large interior building
	"container":  0.75,   # shipping container — strong cover, impassable
	"rail":       0.0,    # rail spur — walkable, no cover
	# Rural terrain
	"field":      0.35,   # crop rows — partial concealment, passable
	# Distinct site structures
	"radio_mast": 0.0,    # lattice mast — no cover, impassable
	"silo":       0.85,   # grain silo — solid cylinder, impassable
	# Civic buildings
	"town_hall":  0.85,
	"church":     0.85,
	"police":     0.85,
	"clinic":     0.85,
	# Major road
	"avenue":     0.0,
	# Recreation
	"park":       0.25,   # open green — light cover from trees/benches, passable
	"bar":        0.85,   # building
}

# --- LOS opacity per terrain ---
const LOS_OPACITY: Dictionary = {
	"open":      0.0,
	"building":  1.0,
	"wall":      1.0,
	"rubble":    0.4,
	"forest":    0.5,
	"road":      0.0,
	"alley":     0.0,
	"market":    0.2,
	"sandbag":   0.25,
	"armory":    1.0,
	"barracks":  1.0,
	"prison":    1.0,
	# Industrial / compound terrain
	"concrete":   0.0,    # flat lot — full sightlines (open ground)
	"dirt":       0.0,
	"fence":      0.3,    # chain-link — see through, but breaks LOS slightly
	"watchtower": 1.0,    # solid structure
	"warehouse":  1.0,
	"container":  0.9,    # stacked steel — near-total sightline block
	"rail":       0.0,    # flat tracks — no sightline block
	# Rural terrain
	"field":      0.40,   # tall crops — moderate sightline break
	# Distinct site structures
	"radio_mast": 0.0,    # lattice tower — line of sight passes through
	"silo":       1.0,    # solid grain silo — full sightline block
	# Civic buildings
	"town_hall":  1.0,
	"church":     1.0,
	"police":     1.0,
	"clinic":     1.0,
	# Major road
	"avenue":     0.0,
	# Recreation
	"park":       0.25,
	"bar":        1.0,
}

# --- Skills ---
const SKILL_XP_PER_LEVEL: int = 100
const SKILL_NAMES: Array = ["stealth", "combat", "medicine", "command_skill"]

# --- Resistance cells ---
const CELL_ROLES: Dictionary = {
	"scout":     {"recon_bonus": 0.3, "stealth_bonus": 0.2},
	"fighter":   {"combat_bonus": 0.3, "attack_bonus": 0.2},
	"organizer": {"recruit_bonus": 0.4, "propaganda_bonus": 0.3},
}

# --- Order types ---
const ORDER_TYPES: Array = [
	"attack", "recon", "recruit", "propaganda",
	"sabotage_infra", "guard", "ambush", "move", "extract",
]

const ORDER_DURATION: Dictionary = {
	"attack":        3,
	"recon":         2,
	"recruit":       4,
	"propaganda":    3,
	"sabotage_infra":2,
	"guard":         5,
	"ambush":        4,
	"move":          1,
	"extract":       2,
}

# --- Combat ---
const COMBAT_BASE_HIT_CHANCE: float = 0.6
const COMBAT_SUPPRESS_DURATION: float = 2.5  # seconds patrol is suppressed
const COMBAT_FLANK_MULTIPLIER: float = 1.5
const COMBAT_REAR_MULTIPLIER: float = 2.0

# --- Resources ---
const BASE_AMMO: int = 100
const BASE_GRENADES: int = 5
const BASE_MEDICINE: int = 2

# --- Colors (used by DebugUI) ---
const COLORS: Dictionary = {
	"player":            Color(0.2, 0.8, 0.2),
	"patrol":                 Color(0.8, 0.2, 0.2),
	"patrol_curious":         Color(0.9, 0.7, 0.1),
	"patrol_hunting":         Color(1.0, 0.1, 0.1),
	"patrol_sweeping":        Color(0.9, 0.5, 0.2),
	"patrol_cautious_return": Color(0.6, 0.3, 0.8),
	"resistance_cell":   Color(0.2, 0.6, 1.0),
	"cell_scout":        Color(0.3, 0.9, 0.8),
	"cell_fighter":      Color(1.0, 0.4, 0.2),
	"cell_organizer":    Color(0.9, 0.8, 0.2),
	"open":              Color(0.15, 0.15, 0.15),
	"road":              Color(0.25, 0.22, 0.18),
	"building":          Color(0.35, 0.30, 0.25),
	"rubble":            Color(0.45, 0.38, 0.28),
	"forest":            Color(0.1, 0.35, 0.1),
	"alley":             Color(0.18, 0.16, 0.13),
	"market":            Color(0.3, 0.25, 0.15),
	"hideout":           Color(0.2, 0.6, 1.0),
	"base":              Color(0.3, 0.9, 0.8),
	"contact":           Color(1.0, 0.9, 0.2),
	"unknown":           Color(0.05, 0.05, 0.05),
	"armory":            Color(0.25, 0.28, 0.42),
	"barracks":          Color(0.22, 0.34, 0.18),
	"prison":            Color(0.28, 0.20, 0.30),
	"sandbag":           Color(0.55, 0.46, 0.28),
	"concrete":          Color(0.34, 0.34, 0.36),
	"dirt":              Color(0.32, 0.26, 0.18),
	"fence":             Color(0.40, 0.40, 0.42),
	"watchtower":        Color(0.30, 0.27, 0.22),
	"warehouse":         Color(0.38, 0.38, 0.40),
	"container":         Color(0.50, 0.32, 0.22),   # rust/red shipping container
	"rail":              Color(0.18, 0.17, 0.16),   # dark ballast + tracks
}
