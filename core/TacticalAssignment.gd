class_name TacticalAssignment
extends RefCounted

# ============================================================================
# TacticalAssignment — a standing order from the commander to a specific guard.
#
# Assignments tell a guard WHERE to go and WHAT role to fulfil.  Guards retain
# their individual initiative — they will still engage the player directly if
# they see them, but between contacts they follow the assignment.
#
# Role → expected behaviour mapping (executed in PatrolAgent._execute_assignment):
#   objective_guard     hold near the priority objective; scan, do not pursue far
#   primary_investigator move toward hypothesis centre cautiously; search on arrival
#   secondary_cover     follow behind primary; overwatch from cover
#   route_blocker       move to likely path between event and objective; hold
#   flanker             approach hypothesis from a lateral angle
#   searcher            sample targets within hypothesis radius
#   radio_reporter      hold safe; share beliefs with group on each tick
#   reserve             stay mid-way; react quickly to new contacts
#   fallback_guard      retreat toward objective; protect it if group is weak
# ============================================================================

var assignment_id:    int      = 0
var role:             String   = ""

# Grid tile the guard should navigate toward.
var target_position:  Vector2i = Vector2i(-1, -1)

# Tolerance radius — guard is "at target" when manhattan dist ≤ this.
var target_radius:    float    = 2.5

# Importance of this role in the current strategy [0..1].
var priority:         float    = 0.5

# Which event caused this assignment.
var source_event_id:  int      = -1

# Guard ID of the commander who issued the order.
var assigned_by:      int      = -1

# Sim tick after which this assignment auto-expires.  -1 = never.
var expires_at:       int      = -1

# Which high-level strategy this assignment is part of.
var strategy_name:    String   = ""

# Confidence in the intelligence underlying this assignment [0..1].
# Low confidence → guard should be more cautious and deviate more freely.
var confidence:       float    = 0.5

# Whether the individual guard is allowed to deviate based on local conditions.
var allow_deviation:  bool     = true

# ---- Validity ---------------------------------------------------------------
func is_valid(current_tick: int) -> bool:
	if target_position == Vector2i(-1, -1):
		return false
	if expires_at >= 0 and current_tick > expires_at:
		return false
	return true

func at_target(gx: int, gy: int) -> bool:
	var dist = abs(gx - target_position.x) + abs(gy - target_position.y)
	return dist <= int(maxf(1.0, target_radius * 0.5))
