class_name ObjectiveContract
extends RefCounted

# ============================================================================
# ObjectiveContract — a standing mission order issued by the commander.
#
# Contracts are assigned to guards (via TacticalAssignment) and track their
# own execution quality.  The commander issues them based on the CommandPicture
# (its imperfect view of the world) and updates or cancels them as new reports
# arrive.
#
# Scoring philosophy
# ------------------
# Each contract type accumulates a score each tick via tick_score().
# Positive: guard is at the right place, operatives in the area, contact is fresh.
# Negative: guard drifting away, no contact for a long time, objective expired.
# The commander uses score to decide whether to renew, redirect, or cancel.
# ============================================================================

# ---- Objective type constants -----------------------------------------------
const TYPE_SEARCH_AREA:      String = "search_area"       # sweep a zone for suspected contact
const TYPE_PROTECT_SITE:     String = "protect_site"      # stand guard at a strategic location
const TYPE_PURSUE_CONTACT:   String = "pursue_contact"    # chase a believed operative position
const TYPE_BLOCK_ROUTE:      String = "block_route"       # intercept possible escape route
const TYPE_REGROUP:          String = "regroup"           # fall back to assembly point
const TYPE_EXTRACT:          String = "extract"           # evacuate a guard / casualty
const TYPE_COMPLETE_PRIMARY: String = "complete_primary"  # mission-critical goal (high priority)

# ---- Identity ---------------------------------------------------------------
var contract_id:    int    = 0
var group_id:       int    = -1
var assigned_actor: int    = -1   # guard ID this contract was issued to (-1 = any)
var tick_issued:    int    = 0    # sim tick when commander issued this
var tick_expires:   int    = -1   # -1 = no hard expiry; commander re-evaluates

# ---- Type and target --------------------------------------------------------
var objective_type:   String   = TYPE_SEARCH_AREA
var target_position:  Vector2i = Vector2i(-1, -1)  # grid position of the objective
var target_radius:    float    = 4.0                # tiles; search radius / area size
var priority:         int      = 1                  # 1 (low) .. 3 (critical)

# ---- Commander's belief inputs (snapshot at issue time) --------- -----------
# These are the commander's BELIEVED values — may be wrong or stale.
var believed_contact_pos:  Vector2i = Vector2i(-1, -1)
var believed_confidence:   float    = 0.5
var believed_contact_tick: int      = -1   # tick the underlying report was created

# ---- Execution tracking -----------------------------------------------------
var score_so_far:     float = 0.0   # accumulated score; commander monitors this
var ticks_active:     int   = 0     # ticks since this contract was issued
var ticks_on_target:  int   = 0     # ticks the assigned guard was within target_radius
var ticks_no_contact: int   = 0     # ticks without any fresh contact report nearby
var completed:        bool  = false
var cancelled:        bool  = false
var cancel_reason:    String = ""

# ---- Progress measurements (logged to CSV each tick) ------------------------

## How many times this guard has been issued a replacement contract for the
## same role/area (incremented by EnemyCommandSystem when reissuing).
var reassignments:    int   = 0

## Count of ticks where the score delta was significantly negative (< -1.0).
## Proxy for "the guard was on this objective but things went wrong."
var failed_attempts:  int   = 0

## Ring buffer of the last PROGRESS_WINDOW score deltas.
## Used to compute recent_progress() — short-term momentum signal.
const PROGRESS_WINDOW: int  = 5
var _recent_deltas:   Array = []   # Array[float], max length PROGRESS_WINDOW

# ---- Result tracking --------------------------------------------------------
var outcome:          String = ""   # "success" | "failure" | "cancelled" | "expired"
var tick_closed:      int    = -1

# =============================================================================
# Per-type scoring helpers
# =============================================================================

## Called every sim tick by EnemyCommandSystem once the contract is active.
## Returns the delta score for this tick (may be negative).
##
## Parameters:
##   current_tick         — sim clock
##   guard_on_target      — true if the assigned guard is within target_radius of target_position
##   fresh_contact_report — true if a contact report arrived this tick for this area
##   contact_confidence   — confidence of the most recent contact in picture (0 if none)
func tick_score(current_tick: int, guard_on_target: bool,
		fresh_contact_report: bool, contact_confidence: float) -> float:

	ticks_active += 1
	if guard_on_target:
		ticks_on_target += 1

	if fresh_contact_report:
		ticks_no_contact = 0
	else:
		ticks_no_contact += 1

	var delta: float = 0.0

	match objective_type:

		TYPE_SEARCH_AREA:
			# Reward: guard is actively covering the area
			if guard_on_target:
				delta += 1.0
			else:
				delta -= 0.5   # guard drifted off assignment

			# Reward: a contact report confirms the search was useful
			if fresh_contact_report:
				delta += 3.0

			# Penalty: prolonged silence — area likely clear, contract is stale
			if ticks_no_contact > 20:
				delta -= 0.4

		TYPE_PROTECT_SITE:
			# Protection is constant: penalise absence hard
			if guard_on_target:
				delta += 1.0
			else:
				delta -= 2.0   # unguarded site — serious failure

			# Any contact near the site is an escalation — reward detection
			if fresh_contact_report and contact_confidence > 0.5:
				delta += 2.0

		TYPE_PURSUE_CONTACT:
			# Reward convergence; penalise static pursuit
			if guard_on_target:
				delta += 1.5
			else:
				delta -= 0.3

			# Fresh contact keeps pursuit alive and valuable
			if fresh_contact_report:
				delta += 2.0

			# Stale pursuit — target has likely moved; reduce score aggressively
			if ticks_no_contact > 12:
				delta -= 1.0

		TYPE_BLOCK_ROUTE:
			# Similar to protect: guard must be on position
			if guard_on_target:
				delta += 1.0
			else:
				delta -= 1.5

			# Intercept event would be registered as fresh contact
			if fresh_contact_report:
				delta += 4.0   # successfully blocking a route is high value

		TYPE_REGROUP:
			# Fast completion valued; penalise time spent
			delta -= 0.1   # small time cost to incentivise speed
			if guard_on_target:
				delta += 5.0   # reached rally point — mission essentially done
				completed = true

		TYPE_EXTRACT:
			delta -= 0.2   # time pressure
			if guard_on_target:
				delta += 6.0
				completed = true

		TYPE_COMPLETE_PRIMARY:
			# Mission-critical — heavy rewards and penalties
			if guard_on_target:
				delta += 2.0
			else:
				delta -= 1.0
			if fresh_contact_report and contact_confidence > 0.6:
				delta += 3.0
			if ticks_no_contact > 30:
				delta -= 0.8

	score_so_far += delta

	# Track failed attempts: sustained negative delta means something went wrong.
	if delta < -1.0:
		failed_attempts += 1

	# Rolling progress window (last PROGRESS_WINDOW deltas).
	_recent_deltas.append(delta)
	if _recent_deltas.size() > PROGRESS_WINDOW:
		_recent_deltas.pop_front()

	return delta


## Age of the commander's intelligence at issue time (ticks since believed contact).
func intel_age(current_tick: int) -> int:
	if believed_contact_tick < 0:
		return 9999
	return current_tick - believed_contact_tick


## Fraction of active ticks the guard has been on target [0..1].
## For binary-completion objectives (regroup/extract) this is 0 until done, then 1.
func completion_fraction() -> float:
	if ticks_active <= 0:
		return 0.0
	return clampf(float(ticks_on_target) / float(ticks_active), 0.0, 1.0)


## Sum of score deltas over the last PROGRESS_WINDOW ticks.
## Positive = making progress; negative = stalling or being pushed back.
## Returns 0.0 if no ticks have been scored yet.
func recent_progress() -> float:
	if _recent_deltas.is_empty():
		return 0.0
	var total: float = 0.0
	for d in _recent_deltas:
		total += d as float
	return total


## True if this contract is stale enough that the commander should consider cancelling.
func is_stale(current_tick: int) -> bool:
	match objective_type:
		TYPE_PURSUE_CONTACT:
			return intel_age(current_tick) > 25 and ticks_no_contact > 15
		TYPE_SEARCH_AREA:
			return ticks_no_contact > 35
		TYPE_BLOCK_ROUTE:
			return intel_age(current_tick) > 40
		_:
			return false


## True if the hard expiry tick has passed.
func is_expired(current_tick: int) -> bool:
	if tick_expires < 0:
		return false
	return current_tick >= tick_expires


## Mark this contract as done.
func close(result: String, current_tick: int) -> void:
	outcome      = result
	completed    = result == "success"
	cancelled    = result == "cancelled"
	tick_closed  = current_tick


## One-line summary for debug overlay.
func debug_label(current_tick: int) -> String:
	var age_str: String = "age:%dt" % ticks_active
	var stale_str: String = "STALE" if is_stale(current_tick) else ""
	return "%s  G%d  pri:%d  score:%.1f  on:%d  nc:%d  %s" % [
		objective_type.replace("_", " ").left(14),
		assigned_actor, priority,
		score_so_far, ticks_on_target, ticks_no_contact, stale_str]


# =============================================================================
# Factory helpers
# =============================================================================

static func make_search_area(gid: int, actor: int, pos: Vector2i, radius: float,
		conf: float, contact_tick: int, tick: int, cid: int,
		expires_in: int = 40) -> ObjectiveContract:
	var c                    := ObjectiveContract.new()
	c.contract_id            = cid
	c.group_id               = gid
	c.assigned_actor         = actor
	c.tick_issued            = tick
	c.tick_expires           = tick + expires_in
	c.objective_type         = TYPE_SEARCH_AREA
	c.target_position        = pos
	c.target_radius          = radius
	c.priority               = 2
	c.believed_contact_pos   = pos
	c.believed_confidence    = conf
	c.believed_contact_tick  = contact_tick
	return c


static func make_protect_site(gid: int, actor: int, pos: Vector2i, radius: float,
		tick: int, cid: int) -> ObjectiveContract:
	var c                 := ObjectiveContract.new()
	c.contract_id         = cid
	c.group_id            = gid
	c.assigned_actor      = actor
	c.tick_issued         = tick
	c.tick_expires        = -1   # standing order — no expiry
	c.objective_type      = TYPE_PROTECT_SITE
	c.target_position     = pos
	c.target_radius       = radius
	c.priority            = 3
	c.believed_confidence = 1.0
	return c


static func make_pursue_contact(gid: int, actor: int, believed_pos: Vector2i,
		conf: float, contact_tick: int, tick: int, cid: int) -> ObjectiveContract:
	var c                    := ObjectiveContract.new()
	c.contract_id            = cid
	c.group_id               = gid
	c.assigned_actor         = actor
	c.tick_issued            = tick
	c.tick_expires           = tick + 30
	c.objective_type         = TYPE_PURSUE_CONTACT
	c.target_position        = believed_pos
	c.target_radius          = 3.0
	c.priority               = 3
	c.believed_contact_pos   = believed_pos
	c.believed_confidence    = conf
	c.believed_contact_tick  = contact_tick
	return c


static func make_block_route(gid: int, actor: int, pos: Vector2i, radius: float,
		tick: int, cid: int, expires_in: int = 50) -> ObjectiveContract:
	var c                 := ObjectiveContract.new()
	c.contract_id         = cid
	c.group_id            = gid
	c.assigned_actor      = actor
	c.tick_issued         = tick
	c.tick_expires        = tick + expires_in
	c.objective_type      = TYPE_BLOCK_ROUTE
	c.target_position     = pos
	c.target_radius       = radius
	c.priority            = 2
	c.believed_confidence = 0.7
	return c


static func make_regroup(gid: int, actor: int, rally_pos: Vector2i,
		tick: int, cid: int) -> ObjectiveContract:
	var c                 := ObjectiveContract.new()
	c.contract_id         = cid
	c.group_id            = gid
	c.assigned_actor      = actor
	c.tick_issued         = tick
	c.tick_expires        = tick + 20
	c.objective_type      = TYPE_REGROUP
	c.target_position     = rally_pos
	c.target_radius       = 2.0
	c.priority            = 1
	c.believed_confidence = 1.0
	return c


static func make_complete_primary(gid: int, actor: int, pos: Vector2i,
		tick: int, cid: int) -> ObjectiveContract:
	var c                 := ObjectiveContract.new()
	c.contract_id         = cid
	c.group_id            = gid
	c.assigned_actor      = actor
	c.tick_issued         = tick
	c.tick_expires        = -1
	c.objective_type      = TYPE_COMPLETE_PRIMARY
	c.target_position     = pos
	c.target_radius       = 5.0
	c.priority            = 3
	c.believed_confidence = 1.0
	return c
