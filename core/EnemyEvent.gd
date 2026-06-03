class_name EnemyEvent
extends RefCounted

# ============================================================================
# EnemyEvent — a discrete, imperfect intelligence report fed into the enemy
# command loop.  Every event is created from the guard's or world's OBSERVED
# state, never from hidden player truth.
#
# Command delay and chaos scale with urgency/chaos_amount so distant or minor
# incidents produce only mild reorganisation while a guard being shot triggers
# a full command response.
# ============================================================================

# Numeric ID assigned by EnemyCommandSystem at creation time.
var event_id:        int      = 0

# Classification ---------------------------------------------------------------
# guard_shot       — a guard was hit by the player (victim position, not shooter)
# guard_killed     — a guard died
# gunshot_heard    — shot noise propagated to an area; approx location only
# visual_contact   — guard saw the player; guard's own belief position used
# corpse_found     — guard discovered a body
# objective_attacked — player interacted with objective tile
# noise_heard      — generic loud noise
var event_type:      String   = ""

# Approximate grid position — NEVER the true player tile unless the player was
# directly visible to the reporting guard at that exact tick.
var position:        Vector2i = Vector2i(-1, -1)

# IDs of guards involved (-1 = unknown/irrelevant)
var source_guard_id: int      = -1   # guard that generated the report
var target_guard_id: int      = -1   # guard the event happened to (e.g. who was shot)

# Confidence [0..1] — how certain the report is
var confidence:      float    = 0.5

# Urgency [0..1] — how time-sensitive this is for command response
var urgency:         float    = 0.5

# chaos_amount [0..1] — how much this disrupts discipline/organization
var chaos_amount:    float    = 0.3

# Spatial uncertainty — radius around position in tiles
var radius:          float    = 3.0

# Sim tick when this event was created
var created_tick:    int      = 0

# How the information reached command
# visual | sound | radio | pain_yell | command
var source_type:     String   = "unknown"

# ---------------------------------------------------------------------------
# Convenience constructors
# ---------------------------------------------------------------------------

static func make_guard_shot(victim: PatrolAgent, _approx_shooter_x: int,
		_approx_shooter_y: int, tick: int, next_id: int) -> EnemyEvent:
	# A guard was shot.  Position is the VICTIM's tile, not the shooter's exact
	# position.  Confidence is high (it definitely happened) but the radius
	# reflects that we don't know exactly where the shot came from.
	var ev               := EnemyEvent.new()
	ev.event_id          = next_id
	ev.event_type        = "guard_shot"
	ev.position          = Vector2i(victim.x, victim.y)
	ev.target_guard_id   = victim.id
	ev.confidence        = 0.85
	ev.urgency           = 0.90
	ev.chaos_amount      = 0.70
	ev.radius            = 4.0
	ev.created_tick      = tick
	ev.source_type       = "pain_yell"
	return ev

static func make_guard_killed(victim: PatrolAgent, tick: int,
		next_id: int) -> EnemyEvent:
	var ev               := EnemyEvent.new()
	ev.event_id          = next_id
	ev.event_type        = "guard_killed"
	ev.position          = Vector2i(victim.x, victim.y)
	ev.target_guard_id   = victim.id
	ev.confidence        = 1.0
	ev.urgency           = 1.0
	ev.chaos_amount      = 0.90
	ev.radius            = 3.0
	ev.created_tick      = tick
	ev.source_type       = "radio"
	return ev

static func make_gunshot_heard(gx: int, gy: int, tick: int,
		next_id: int) -> EnemyEvent:
	# Gunshot noise — position is approximate (up to ±2 tiles of true source).
	var ev               := EnemyEvent.new()
	ev.event_id          = next_id
	ev.event_type        = "gunshot_heard"
	ev.position          = Vector2i(gx, gy)
	ev.confidence        = 0.65
	ev.urgency           = 0.75
	ev.chaos_amount      = 0.50
	ev.radius            = 5.0
	ev.created_tick      = tick
	ev.source_type       = "sound"
	return ev

static func make_corpse_found(finder: PatrolAgent, cx: int, cy: int,
		tick: int, next_id: int) -> EnemyEvent:
	var ev               := EnemyEvent.new()
	ev.event_id          = next_id
	ev.event_type        = "corpse_found"
	ev.position          = Vector2i(cx, cy)
	ev.source_guard_id   = finder.id
	ev.confidence        = 0.55
	ev.urgency           = 0.60
	ev.chaos_amount      = 0.45
	ev.radius            = 5.0
	ev.created_tick      = tick
	ev.source_type       = "visual"
	return ev

static func make_visual_contact(spotter: PatrolAgent, belief_x: int,
		belief_y: int, conf: float, tick: int, next_id: int) -> EnemyEvent:
	# Guard spotted the player — position is the guard's current BELIEF position,
	# not truth.  Confidence mirrors the belief confidence.
	var ev               := EnemyEvent.new()
	ev.event_id          = next_id
	ev.event_type        = "visual_contact"
	ev.position          = Vector2i(belief_x, belief_y)
	ev.source_guard_id   = spotter.id
	ev.confidence        = clampf(conf, 0.3, 1.0)
	ev.urgency           = 0.95
	ev.chaos_amount      = 0.55
	ev.radius            = 2.5
	ev.created_tick      = tick
	ev.source_type       = "visual"
	return ev
