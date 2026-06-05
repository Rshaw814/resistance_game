class_name PatrolAgent
extends RefCounted

var id: int
var x:  int
var y:  int
var hp:     int = Constants.PATROL_BASE_HP
var max_hp: int = Constants.PATROL_BASE_HP


# ---- Action / intent ---------------------------------------------------------
# current_action drives behavior each tick. alert_state is derived from it
# so all downstream rendering and signal code stays unchanged.
var current_action:    String = "patrol"   # patrol|investigate|pursue|engage|sweep|return
var _action_commitment: int   = 0          # ticks remaining before re-scoring
var alert_state:       String = "patrol"   # derived — set at top of update()

# ---- Learnable guard action parameters --------------------------------------
# These are the guard-side equivalent of the resistance action parameters.
# They start as hand-tuned defaults, can later be randomized for exploration,
# and are read by the guard data logger as param_* training targets.
const DEFAULT_ACTION_PARAMS: Dictionary = {
	"pursue_threshold": 0.25,
	"sweep_conf_threshold": 0.08,
	"sweep_score_weight": 2.20,
	"pursue_score_weight": 3.80,
	"investigate_score_weight": 2.80,
	"return_score_weight": 1.80,
	"commit_bonus": 0.70,
	"sample_temperature": 0.85,
	"objective_bias_scale": 1.00,
	"off_post_return_scale": 1.00,
	"cover_search_radius": 4.00,
	"cover_distance_penalty": 0.12,
	"cover_flank_bonus": 0.25,
	"cover_range_bonus": 0.15,
	"source": "default",
}

var action_params: Dictionary = DEFAULT_ACTION_PARAMS.duplicate(true)

# Shared ML models — loaded once for all guard instances.
# Null = model not in active_models/; all hand-crafted behavior applies unchanged.
static var _guard_param_model:          LearnedGuardParamModel  = null
static var _guard_action_model:         LearnedGuardActionModel = null
static var _guard_model_load_attempted: bool                    = false

## True once apply_learned_params() has run for this guard.
## Prevents re-applying on every update() tick.
var _params_applied: bool = false

# Reset all per-episode runtime state without touching identity, spawn position,
# patrol_route, guard_group, or guard_type — those are world-level data.
# Called by GameWorld.reset_tactical() to avoid re-running OccupationPlanner.
func reset_for_episode() -> void:
	hp                   = max_hp
	current_action       = "patrol"
	_action_commitment   = 0
	alert_state          = "patrol"
	alert_tier           = 0
	_alert_tier_timer    = 0
	_params_applied      = false
	is_crouching         = false
	is_aiming            = false
	is_moving            = false
	suspicion            = 0.0
	fear                 = 0.0
	shoot_timer          = 0
	chaos_timer          = 0
	suppressed           = false
	suppressed_until     = 0.0
	_search_target       = Vector2i(-1, -1)
	_cover_target        = Vector2i(-1, -1)
	_cover_peek_timer    = 0
	_is_peeking          = false
	_pursue_extensions   = 0
	_last_event_tick     = -20
	_look_timer          = 0
	route_idx            = 0
	current_assignment   = null
	tactical_role        = ""
	active_contract      = null
	strategic_role       = ""
	strategic_district   = -1
	communication_quality = 0.80
	belief               = BeliefState.new()
	if belief_map != null and belief_map.is_initialized():
		belief_map.initialize(belief_map.width, belief_map.height, id, "occupier")
	# Restore spawn position (first waypoint on the patrol route).
	if not patrol_route.is_empty():
		x = (patrol_route[0] as Vector2i).x
		y = (patrol_route[0] as Vector2i).y

# Facing direction (8-directional)
var facing_dx: int = 1
var facing_dy: int = 0

# ---- Physics / action states -------------------------------------------------
var is_crouching: bool = false
var is_aiming:    bool = false
var is_moving:    bool = false
var _prev_x: int = -999
var _prev_y: int = -999

# ---- Suspicion / alertness ---------------------------------------------------
# arousal level (0–1); decays at _sus_decay_rate per tick when no sight
var suspicion: float = 0.0
var _sus_decay_rate: float = 0.15   # raised to slow rate on on_hit_by_player

# ---- Persistent search waypoint for "sweep" action --------------------------
var _search_target: Vector2i = Vector2i(-1, -1)

# ---- Pursue-staleness counter -----------------------------------------------
# Counts consecutive commitment extensions where the guard is still > 2 tiles
# from belief.pos.  Reset on convergence, stale-exit, or fresh pursue entry.
var _pursue_extensions: int = 0

# ---- Cover position sought during "engage" -----------------------------------
var _cover_target: Vector2i = Vector2i(-1, -1)
var _cover_peek_timer: int  = 0    # ticks until peek state toggles
var _is_peeking:       bool = false   # guard is currently exposed at cover edge

# ---- Enemy command structure -------------------------------------------------
# Set by EnemyCommandSystem.initialize() at mission start.
var command_group_id:      int    = -1
var rank:                  String = "guard"        # commander/squad_leader/veteran/guard/recruit
var structural_role:       String = "patrolman"    # commander/sentry/objective_guard/patrolman/…
var can_command:           bool   = false
var discipline:            float  = 0.70
var fear:                  float  = 0.0
var communication_quality: float  = 0.80

# Active tactical assignment from the commander.  Null = free agent.
# Set/cleared by EnemyCommandSystem._sync_assignments(); expires automatically.
var current_assignment: TacticalAssignment = null
var tactical_role:      String = ""

# Active objective contract from the hierarchical command system.
# Mirrors current_assignment but carries scoring/lifecycle metadata.
# Set by EnemyCommandSystem._sync_assignments() alongside current_assignment.
var active_contract: ObjectiveContract = null

# Chaos countdown (ticks).  While > 0 the guard reacts locally and does not
# execute assignments or deliberate movement.
var chaos_timer: int = 0

# ---- Alert tier — slow ratchet independent of suspicion ---------------------
# Raised by confirmed sightings (→2) and radio/sound intel (→1).
# Decays on its own clock so guards stay on heightened alert long after
# suspicion itself has fallen.  Sets a suspicion floor and widens senses.
var alert_tier:        int = 0
var _alert_tier_timer: int = 0   # ticks until the tier decrements

# Throttle guard-initiated event registration (corpse found, visual contact).
var _last_event_tick: int = -20

# ---- Detection timestamps (ms) — read by HUD to show SEEN / HEARD -----------
var last_saw_player_msec:   int = 0
var last_heard_player_msec: int = 0

# ---- Look-around timer -------------------------------------------------------
var _look_timer: int = 0

# ---- Guard configuration -----------------------------------------------------
var suppressed:      bool   = false
var suppressed_until: float = 0.0
var patrol_route:    Array  = []
var route_idx:       int    = 0
var guard_group:     String = ""
var guard_type:      String = "road"

# Strategic (campaign) assignment — set by OccupierStrategy (slice #5). A guard
# peeled off site duty into a roving "street" patrol carries the district it has
# been deployed to; "raid" guards are temporarily redirected to a safehouse.
var strategic_role:     String = ""    # "" (site) | "street" | "raid"
var strategic_district: int    = -1

# ---- Per-guard personality ---------------------------------------------------
# Randomised at spawn so identical-evidence guards still diverge in behavior.
var personality: Dictionary = {}

# ---- Belief ------------------------------------------------------------------
var belief: BeliefState = BeliefState.new()

# ---- Per-actor unified belief map -------------------------------------------
# Additive alongside BeliefState (not replaced in Phase 1).
# Populated via _perceive() visual/negative-evidence callbacks.
var belief_map: ActorBeliefMap = null

# ---- Return fire -------------------------------------------------------------
const SHOOT_COOLDOWN_TICKS: int = 2
var shoot_timer: int = 0
## Weapon profile from Constants.GUARD_WEAPON_PROFILES — set lazily on first shot.
## Contains: weapon_type, engage_range, dmg_min, dmg_max, cooldown, hit_base, hit_dropoff.
var weapon_profile: Dictionary = {}
var _current_target: PlayerState = null   # nearest / most-visible threat this tick

# ---- Knowledge ---------------------------------------------------------------
var knowledge: KnowledgeBase = KnowledgeBase.new()

# ---- Action → alert_state mapping -------------------------------------------
const ACTION_TO_STATE: Dictionary = {
	"patrol":      "patrol",
	"investigate": "curious",
	"pursue":      "hunting",
	"engage":      "hunting",
	"sweep":       "sweeping",
	"return":      "cautious_return",
}

func _init(aid: int, gx: int, gy: int) -> void:
	id      = aid
	x       = gx
	y       = gy
	_prev_x = gx
	_prev_y = gy
	# Per-guard behavioral variance
	personality = {
		"aggression": randf_range(0.75, 1.30),   # multiplier on pursue/engage scores
		"caution":    randf_range(0.75, 1.25),   # multiplier on investigate/sweep scores
		"alertness":  randf_range(0.80, 1.20),   # multiplier on suspicion sensitivity
	}
	action_params = DEFAULT_ACTION_PARAMS.duplicate(true)
	# Per-actor belief map — sized to the full grid.
	belief_map = ActorBeliefMap.new()
	belief_map.initialize(Constants.GRID_W, Constants.GRID_H, aid, "occupier")

	# Learned models — loaded once, shared across all guard instances.
	# Loaded here (in _init) so they are ready before the first update() tick.
	if not _guard_model_load_attempted:
		_guard_model_load_attempted = true
		var pm := LearnedGuardParamModel.new()
		if pm.load_model():
			_guard_param_model = pm
			print("[AI] Guard: Loaded guard_param_trees.json — ML behavioral parameters active")
		else:
			print("[AI] Guard: No guard_param_trees.json found — using default parameters")
		var am := LearnedGuardActionModel.new()
		if am.load_model():
			_guard_action_model = am
			print("[AI] Guard: Loaded guard_action_tree.json — ML action biases active")

# =============================================================================
# Main tick
# =============================================================================
func update(world: Array, player: PlayerState, tick: int) -> Array:
	var messages: Array = []
	if hp <= 0:
		return messages

	# Lazy-apply learned params on the first tick.
	# Deferred from _init() so guard_type and rank are set by the spawner first.
	# Skipped when params were already set via randomize_action_params_for_exploration()
	# (bulk/training mode) — exploration noise must not be overwritten by the model.
	if not _params_applied:
		apply_learned_params()

	_prev_x = x
	_prev_y = y

	# Identify the nearest / most-visible threat from the full operative squad.
	# This ensures every operative is treated identically to the main player.
	_current_target = _pick_nearest_threat(world)
	var effective_player := _current_target

	if suppressed:
		suppressed = false

	# Decay the alert tier on its own slow clock.
	_tick_alert_tier()

	# Periodic belief map decay and danger recompute.
	if belief_map != null and belief_map.is_initialized():
		if tick % 5 == 0:
			belief_map.decay(tick)
		if tick % 10 == 0:
			belief_map.recompute_danger()

	# Tick down chaos timer (set externally by EnemyCommandSystem).
	if chaos_timer > 0:
		chaos_timer -= 1

	# Auto-expire stale tactical assignment.
	if current_assignment != null and not current_assignment.is_valid(GameWorld.sim_tick):
		current_assignment = null
		tactical_role      = ""

	is_aiming    = false
	is_crouching = false

	# Derive alert_state for downstream consumers before anything else runs.
	alert_state = ACTION_TO_STATE.get(current_action, "patrol")

	# No live threat anywhere to perceive or hunt (e.g. the player is down): the
	# guard simply continues its beat. Avoids any privileged-player sentinel.
	if effective_player == null:
		belief.tick_decay()
		_do_patrol_move(world)
		_look_around_occasionally()
		is_moving = (x != _prev_x or y != _prev_y)
		return messages

	# 1. Perception — decay existing evidence, then gather fresh evidence
	_perceive(world, effective_player, tick, messages)

	# 2. Action selection — probabilistic scoring, with commitment
	_select_action(world, effective_player, messages, tick)

	# Re-derive alert_state after action selection may have changed current_action.
	alert_state = ACTION_TO_STATE.get(current_action, "patrol")

	# 3. Execute chosen action
	_execute_action(world, effective_player, messages, tick)

	# 4. Corpse discovery
	_check_corpses(world, messages)

	# 5. Movement flag
	is_moving = (x != _prev_x or y != _prev_y)

	return messages

# =============================================================================
# Alert tier management
# =============================================================================

# Raise the alert tier to at least `level` and reset the decay timer.
# Calling with a lower level than the current tier is a no-op.
func raise_alert_tier(level: int) -> void:
	if level <= alert_tier:
		# Refresh timer if same tier (incident re-confirmed).
		if level == alert_tier:
			var dur := Constants.ALERT_TIER_2_DURATION if alert_tier == 2 \
				else Constants.ALERT_TIER_1_DURATION
			_alert_tier_timer = maxi(_alert_tier_timer, dur)
		return
	alert_tier        = clampi(level, 0, 2)
	_alert_tier_timer = Constants.ALERT_TIER_2_DURATION if alert_tier == 2 \
		else Constants.ALERT_TIER_1_DURATION

func _tick_alert_tier() -> void:
	if alert_tier == 0:
		return
	_alert_tier_timer -= 1
	if _alert_tier_timer <= 0:
		alert_tier       -= 1
		_alert_tier_timer = Constants.ALERT_TIER_1_DURATION if alert_tier == 1 else 0

# =============================================================================
# Perception layer
# =============================================================================

func get_action_param(name: String, fallback: float = 0.0) -> float:
	var v = action_params.get(name, fallback)
	if typeof(v) == TYPE_INT or typeof(v) == TYPE_FLOAT:
		return float(v)
	return fallback

func get_action_param_source() -> String:
	return str(action_params.get("source", "default"))

func randomize_action_params_for_exploration() -> void:
	# Called only during bulk/training simulation. This creates the target variance
	# needed by train_guard_action_params.py. Runtime/in-game guards should keep
	# default or learned parameters unless deliberately put into exploration mode.
	action_params = DEFAULT_ACTION_PARAMS.duplicate(true)

	# Decision thresholds
	action_params["pursue_threshold"] = randf_range(0.14, 0.42)
	action_params["sweep_conf_threshold"] = randf_range(0.035, 0.16)

	# Action score weights
	action_params["sweep_score_weight"] = randf_range(1.20, 3.60)
	action_params["pursue_score_weight"] = randf_range(2.20, 5.60)
	action_params["investigate_score_weight"] = randf_range(1.40, 4.30)
	action_params["return_score_weight"] = randf_range(0.90, 2.80)

	# Action persistence / randomness
	action_params["commit_bonus"] = randf_range(0.20, 1.30)
	action_params["sample_temperature"] = randf_range(0.45, 1.35)

	# Commander-objective compliance
	action_params["objective_bias_scale"] = randf_range(0.35, 1.75)
	action_params["off_post_return_scale"] = randf_range(0.45, 1.80)

	# Cover selection behavior
	action_params["cover_search_radius"] = randf_range(2.0, 6.0)
	action_params["cover_distance_penalty"] = randf_range(0.04, 0.24)
	action_params["cover_flank_bonus"] = randf_range(0.05, 0.55)
	action_params["cover_range_bonus"] = randf_range(0.03, 0.35)

	action_params["source"] = "exploration"

func set_action_params(params: Dictionary, source: String = "learned") -> void:
	# Safe setter for future learned-param wiring. Missing keys fall back to defaults.
	action_params = DEFAULT_ACTION_PARAMS.duplicate(true)
	for key in params.keys():
		if action_params.has(key):
			action_params[key] = params[key]
	action_params["source"] = source


## Apply learned behavioral parameters from guard_param_trees.json.
##
## Called automatically from update() on the first tick so that guard_type and
## rank (set by the spawner after _init()) are available for feature building.
## Also callable externally when you need to force a refresh mid-mission.
##
## Does nothing when:
##   • The param model is not loaded (active_models/ is empty).
##   • The current source is "exploration" (bulk-sim randomization is active —
##     do not overwrite exploration noise with learned values).
func apply_learned_params() -> void:
	_params_applied = true   # mark even if we bail early, so we don't retry each tick
	if _guard_param_model == null or not _guard_param_model.is_loaded():
		return
	if action_params.get("source", "default") == "exploration":
		return   # bulk-sim exploration noise takes precedence
	var predicted := _guard_param_model.predict(self)
	if not predicted.is_empty():
		set_action_params(predicted, "learned")


# =============================================================================
# Perception layer
# =============================================================================
# Whether this guard can perceive `target` as a threat. Every operative (the
# player included — there is no privileged main character) BLENDS IN: merely
# being seen doesn't register UNLESS the target is flagged suspicious (overt act)
# or this guard is already alerted (shot at / heard gunfire / hunting).
func _player_perceivable(target: PlayerState, raw_can_see: bool) -> bool:
	if not target.is_suspect:
		var alerted: bool = suspicion >= 0.3 \
			or current_action in ["pursue", "sweep", "investigate", "engage"]
		if not alerted:
			return false
	return raw_can_see


func _perceive(world: Array, player: PlayerState, _tick: int, _messages: Array) -> void:
	# Decay all evidence one tick.
	belief.tick_decay()

	# Attempt direct visual contact (gated so a blending player isn't noticed).
	var can_see = _player_perceivable(player, LosSystem.patrol_can_see(self, player, world))
	if can_see:
		var dist: int = abs(x - player.x) + abs(y - player.y)
		# Confidence and radius scale with distance — a glimpse at max vision
		# range is far less certain than seeing someone two tiles away.
		var vr         := vision_radius()
		var dist_frac  := clampf(float(dist) / float(vr), 0.0, 1.0)
		var sight_conf := lerpf(0.95, 0.50, dist_frac)
		var sight_rad  := lerpf(0.4,  2.2,  dist_frac)
		# A crouching player is harder to pin down — softer edges, lower confidence.
		if player.is_crouching:
			sight_conf *= 0.65
			sight_rad  *= 1.5
		belief.add_visual_contact(player.x, player.y, sight_conf, sight_rad)
		belief.set_observed_floor(GameWorld.player_floor, sight_conf)
		last_saw_player_msec = Time.get_ticks_msec()
		# Mirror into unified belief map.
		if belief_map != null and belief_map.is_initialized():
			belief_map.mark_friendly_observed(
				"operative_proxy", player.x, player.y, _tick,
				sight_conf, "alive", "operative")
		var rate := _suspicion_rate(dist, player)
		suspicion = minf(1.0, suspicion + rate)
	else:
		# Decay slower while actively searching — losing the player's visual
		# doesn't mean the threat is gone; the guard knows they're somewhere nearby.
		var active_search := current_action in ["pursue", "sweep", "investigate"]
		var effective_decay := _sus_decay_rate * (0.15 if active_search else 1.0)
		suspicion = maxf(0.0, suspicion - effective_decay)
		# Recover to normal decay rate only when not in an active search action.
		if not active_search:
			_sus_decay_rate = lerpf(_sus_decay_rate, 0.15, 0.025)
		# Negative evidence: while actively searching, record which tiles near the
		# belief centre the guard can see but the target is NOT on.  This prevents
		# the belief radius from diffusing through visible exits — the "trapped
		# inside the building" scenario the user described.
		if active_search and belief.is_active():
			_add_negative_evidence(world)

	# Suspicion floor: alert tier prevents full de-escalation.
	# A tier-2 guard who just confirmed a sighting stays at least 35% suspicious
	# even if they momentarily lose visual contact; tier-1 stays at least 15%.
	var sus_floor: float = Constants.ALERT_TIER_SUS_FLOOR[alert_tier]
	suspicion = maxf(suspicion, sus_floor)

func _add_negative_evidence(world: Array) -> void:
	var bx: int = roundi(belief.pos.x)
	var by: int = roundi(belief.pos.y)
	# Search a radius around the belief centre proportional to belief spread,
	# capped at 5 tiles to keep the per-tick cost bounded.
	var search_r: int = clampi(ceili(belief.radius * 0.6), 1, 5)
	for dy in range(-search_r, search_r + 1):
		for dx in range(-search_r, search_r + 1):
			if abs(dx) + abs(dy) > search_r:
				continue
			var tx: int = bx + dx
			var ty: int = by + dy
			# Skip tiles we don't have line of sight to
			if not LosSystem.has_los(x, y, tx, ty, world):
				continue
			# This tile is visible and the target is not here — record it.
			# Confidence is highest at the belief centre and falls off toward the edge.
			var dist_frac: float = clampf(
				float(abs(dx) + abs(dy)) / float(search_r + 1), 0.0, 1.0)
			var clear_conf: float = lerpf(0.72, 0.32, dist_frac)
			belief.add_cleared_zone(float(tx), float(ty), clear_conf, 1.0)
			# Mirror negative evidence into unified belief map.
			if belief_map != null and belief_map.is_initialized():
				belief_map.mark_tile_clear(tx, ty, GameWorld.sim_tick, clear_conf * 0.5)

func _suspicion_rate(dist: int, player: PlayerState) -> float:
	var dist_frac = clampf(float(dist) / float(vision_radius()), 0.0, 1.0)
	# Raised the far-range floor from 0.12 → 0.20 so a guard who catches a glimpse
	# at max range still builds meaningful suspicion within 2–3 ticks.
	var rate      = lerpf(0.65, 0.20, dist_frac)
	if player.is_crouching:
		rate *= 0.45
	if player.is_sprinting:
		rate *= 1.7
	rate *= personality.alertness
	# Stealth skill reduces how quickly guards build suspicion on visual contact.
	# At stealth 1: no bonus. At stealth 10: 45% reduction.
	rate *= lerpf(1.0, 0.55, float(player.stealth - 1) / 9.0)
	return rate

# =============================================================================
# Action selection
# =============================================================================
func _select_action(world: Array, player: PlayerState, messages: Array, _tick: int) -> void:
	var dist     = abs(x - player.x) + abs(y - player.y)
	var can_see  = _player_perceivable(player, LosSystem.patrol_can_see(self, player, world))
	var in_range = dist <= vision_radius()

	# Hard override: player directly visible and in range → engage immediately.
	if can_see and in_range:
		if current_action != "engage":
			_log_transition(current_action, "engage", messages)
			current_action     = "engage"
			_cover_target      = Vector2i(-1, -1)   # seek cover fresh on entry
			current_assignment = null               # direct engagement overrides orders
			tactical_role      = ""
			# Confirmed visual contact → tier 2 and full group radio broadcast.
			# This is the key moment: the guard has eyes on the enemy and their
			# entire group should coordinate a search even if the player escapes.
			raise_alert_tier(2)
			# Broadcast belief.pos rather than exact player position so the
			# shared intel reflects this guard's epistemic state (belief has an
			# uncertainty radius even when confidence is high), not ground truth.
			# If BeliefState is inactive, fall back to the current player pos as
			# the guard can still see them — it's their freshest data point.
			var bcast_x := roundi(belief.pos.x) if belief.is_active() else player.x
			var bcast_y := roundi(belief.pos.y) if belief.is_active() else player.y
			GameWorld.broadcast_group_alert(self, bcast_x, bcast_y, belief.confidence)
			# Register visual-contact event with the command system (throttled).
			if GameWorld.enemy_cmd != null and GameWorld.sim_tick - _last_event_tick > 8:
				_last_event_tick = GameWorld.sim_tick
				var bc := belief.confidence
				var bx := roundi(belief.pos.x) if belief.is_active() else player.x
				var by := roundi(belief.pos.y) if belief.is_active() else player.y
				GameWorld.enemy_cmd.register_visual_contact(self, bx, by, bc, GameWorld.sim_tick)
		_action_commitment = 1   # re-evaluate every tick
		return

	# Sweep-exit: abandon sweep early when evidence is spent.
	# The data showed guards get stuck in a 97.6% sweep self-loop because the
	# commitment timer is long and the score floor keeps rescoring sweep.
	# If effective_confidence (cleared-zone-aware) has dropped below the abandon
	# threshold AND suspicion is barely above the tier's natural floor, there is
	# nothing productive left to search — let the guard rescore this tick.
	if current_action == "sweep" and _action_commitment > 2:
		var _eff_c: float  = belief.effective_confidence()
		var _sus_fl: float = Constants.ALERT_TIER_SUS_FLOOR[alert_tier]
		if _eff_c < Constants.SWEEP_ABANDON_CONF \
				and suspicion < _sus_fl + Constants.SWEEP_ABANDON_SUS_DELTA:
			_action_commitment = 0   # fall through to rescore below

	# Tick down commitment; do nothing else until it expires.
	_action_commitment -= 1
	if _action_commitment > 0:
		return

	# Structured de-escalation: pursue flows into sweep, but only after the guard
	# has closed on the last known location. If still far away, extend pursuit —
	# but only up to PURSUE_STALE_EXTENSIONS times. The 330k dataset revealed a
	# 93.8% pursue self-loop (median dist_to_belief = 11 tiles) because the belief
	# position tracks the moving player, so guards never close within 2 tiles.
	# After the extension cap, the guard sweeps the last known area instead.
	if current_action == "pursue":
		var dist_to_belief: int = abs(x - roundi(belief.pos.x)) + abs(y - roundi(belief.pos.y))
		if belief.is_active() and dist_to_belief > 2:
			_pursue_extensions += 1
			if _pursue_extensions <= Constants.PURSUE_STALE_EXTENSIONS:
				# Haven't reached last known location yet — keep pushing.
				_action_commitment = randi_range(5, 9)
				return
			# Stale pursuit: guard has chased dist_to_belief > 2 too many times
			# without converging.  Fall through to sweep transition below.
		_pursue_extensions = 0   # reset on convergence or stale exit
		# Scale sweep commitment with alert tier: a guard who confirmed a
		# visual sighting keeps searching longer before giving up.
		# Reduced from (50-70 / 34-48 / 24-36): data showed tier-2 sweep had the
		# worst guard win rate (24.4%) and guards were locked in it for entire runs.
		# The sweep-exit check can cut these short further when evidence expires.
		var sweep_dur: int
		match alert_tier:
			2:    sweep_dur = randi_range(30, 44)   # was 50-70; tier 2 now normalises sooner
			1:    sweep_dur = randi_range(20, 32)   # was 34-48
			_:    sweep_dur = randi_range(14, 22)   # was 24-36
		_log_transition("pursue", "sweep", messages)
		current_action     = "sweep"
		_action_commitment = sweep_dur
		_search_target     = Vector2i(-1, -1)
		return

	# Probabilistic rescore at all other commitment boundaries.
	var scores  = _score_actions(world, player, can_see)
	var chosen  = _sample_action(scores)
	if chosen != current_action:
		_log_transition(current_action, chosen, messages)
		current_action = chosen
		# Reset search target when entering sweep fresh
		if chosen == "sweep":
			_search_target = Vector2i(-1, -1)
		# Reset pursue-staleness counter on fresh pursue entry from the scorer
		if chosen == "pursue":
			_pursue_extensions = 0

	_action_commitment = _action_duration(current_action)

func _score_actions(_world: Array, _player: PlayerState, _can_see: bool) -> Dictionary:
	# Use effective_confidence (positive minus cleared) so a guard who has
	# looked at the search area and not found the target correctly de-escalates
	# rather than continuing to hunt an area they know is empty.
	var conf := belief.effective_confidence()
	var sus  := maxf(suspicion, belief.suspicion)   # own arousal + belief-derived
	var scores: Dictionary = {}

	# patrol: the baseline — walks the route, eyes open
	scores["patrol"] = maxf(0.0, (1.0 - sus * 1.6) * 2.0)

	# investigate: cautious approach when there is some lead
	var investigate_weight := get_action_param("investigate_score_weight", 2.8)
	if belief.is_active():
		var urgency = (sus + conf) * 0.5
		scores["investigate"] = personality.caution * urgency * lerpf(investigate_weight, 0.4, conf)
	else:
		# Heard something but no active belief — move toward last known sound
		scores["investigate"] = personality.caution * sus * 1.2

	# pursue: high confidence AND high suspicion → sprint to last known pos
	var pursue_threshold := get_action_param("pursue_threshold", 0.25)
	var pursue_weight := get_action_param("pursue_score_weight", 3.8)
	if belief.is_active() and sus > pursue_threshold:
		scores["pursue"] = personality.aggression * sus * conf * pursue_weight
	else:
		scores["pursue"] = 0.0

	# sweep: evidence is present but fading — comb the area
	var sweep_conf_threshold := get_action_param("sweep_conf_threshold", 0.08)
	var sweep_weight := get_action_param("sweep_score_weight", 2.2)
	if conf > sweep_conf_threshold:
		scores["sweep"] = personality.caution * (0.6 - conf * 0.4) * sus * sweep_weight
	else:
		scores["sweep"] = 0.0

	# return: calming down — belief spent, suspicion waning.
	# ONLY score "return" when the guard has something to return FROM: recently
	# elevated suspicion or a recently-active belief. A guard at baseline (sus=0,
	# conf=0) with no recent contact should patrol normally, not drift into
	# cautious_return indefinitely. This fixes the "4000 cautious_return with no
	# belief" anomaly the debug logger surfaced.
	var return_weight: float = 0.0
	var had_contact: bool = suspicion > 0.05 or belief.is_active() \
		or current_action == "return"   # already in return — allow it to complete
	if had_contact:
		return_weight = (1.0 - sus) * (1.0 - conf) * get_action_param("return_score_weight", 1.8)
	scores["return"] = maxf(0.0, return_weight * personality.caution)

	# Alert tier suppresses de-escalation: a guard who just confirmed a sighting
	# won't wander back to their patrol route after a few quiet ticks.
	# At tier 1: patrol/return score halved.  At tier 2: reduced to ~30%.
	if alert_tier >= 1:
		var suppression := lerpf(0.50, 0.30, float(alert_tier - 1))
		scores["patrol"] = scores.get("patrol", 0.0) * suppression
		scores["return"] = scores.get("return", 0.0) * suppression
		# Keep sweep viable during high alert only when there is still meaningful
		# evidence to act on.  If effective_confidence has dropped below the abandon
		# threshold the guard has searched the area and found nothing — applying a
		# floor score here is what causes the 97.6% self-loop the data revealed.
		if belief.is_active() and conf > Constants.SWEEP_ABANDON_CONF \
				and scores.get("sweep", 0.0) < 0.25:
			scores["sweep"] = 0.25 + float(alert_tier) * 0.15

	# Objective contract bias — skew scores toward commander-assigned role
	_apply_objective_bias(scores)

	# ML action model bias — additive so local evidence still dominates.
	# Skipped in exploration/bulk mode: exploration params already vary behavior;
	# running tree inference on every rescore is expensive and redundant there.
	if _guard_action_model != null and _guard_action_model.is_loaded() \
			and action_params.get("source", "default") != "exploration":
		var biases := _guard_action_model.score_biases(self)
		for action in biases:
			scores[action] = scores.get(action, 0.0) + float(biases[action])

	# Prune scores below a minimum to avoid noise-sampling them
	var pruned: Dictionary = {}
	for action in scores:
		if scores[action] >= 0.12:
			pruned[action] = scores[action]

	# Always keep at least one option
	if pruned.is_empty():
		pruned["patrol"] = 1.0

	return pruned

## Apply multiplicative biases to the action score dict based on the guard's
## active ObjectiveContract.  Mutates scores in place.
##
## Design intent
## -------------
## Biases are multiplicative so the guard's local perception (suspicion, conf)
## still dominates when stimuli are strong — a guard who clearly sees the
## operative will pursue regardless of a protect_site order — but in the
## absence of strong local evidence the commander's assigned objective steers
## the default behavior.
##
## A secondary "off-post penalty" scales patrol/return upward when the guard
## is far from the contract's target position so displaced guards trend back
## before doing anything else.
func _apply_objective_bias(scores: Dictionary) -> void:
	if active_contract == null:
		return

	var otype: String = active_contract.objective_type
	var objective_bias_scale := get_action_param("objective_bias_scale", 1.0)

	# ---- Multiplier table per objective type ---------------------------------
	# Keys absent from this dict → factor 1.0 (no change).
	var mult: Dictionary = {}

	match otype:
		ObjectiveContract.TYPE_PROTECT_SITE:
			# Stay on post.  Suppress ranging behaviour; return is the most
			# important action when displaced.
			mult = {
				"patrol":      1.80,   # alert patrol around the site
				"return":      2.20,   # strong pull back to post if drifted
				"investigate": 0.70,   # mild caution — don't range far
				"sweep":       0.45,   # limited area search only
				"pursue":      0.25,   # suppressed — don't leave post to chase
			}

		ObjectiveContract.TYPE_PURSUE_CONTACT:
			# Commander ordered active pursuit.  De-escalation strongly penalised.
			mult = {
				"pursue":      2.50,
				"sweep":       1.50,   # search after contact lost
				"investigate": 1.30,
				"patrol":      0.20,   # don't revert to routine
				"return":      0.15,
			}

		ObjectiveContract.TYPE_SEARCH_AREA:
			# Systematic zone clearance.  Sweep and investigate are primary.
			mult = {
				"investigate": 2.00,
				"sweep":       1.80,
				"pursue":      1.20,   # follow up if contact found
				"patrol":      0.40,
				"return":      0.35,
			}

		ObjectiveContract.TYPE_BLOCK_ROUTE:
			# Hold a chokepoint.  Similar to protect_site but with wider patrol.
			mult = {
				"patrol":      1.60,
				"return":      2.00,   # return to block position if displaced
				"investigate": 0.60,
				"sweep":       0.50,
				"pursue":      0.30,   # don't abandon the chokepoint
			}

		ObjectiveContract.TYPE_REGROUP:
			# Fall back to rally point — override almost everything.
			mult = {
				"return":      3.50,   # dominant pull
				"patrol":      0.25,
				"investigate": 0.30,
				"sweep":       0.20,
				"pursue":      0.15,
			}

		ObjectiveContract.TYPE_EXTRACT:
			# Evacuate — similar to regroup but slightly less aggressive.
			mult = {
				"return":      2.80,
				"patrol":      0.30,
				"investigate": 0.40,
				"sweep":       0.25,
				"pursue":      0.20,
			}

		ObjectiveContract.TYPE_COMPLETE_PRIMARY:
			# Mission-critical — push hard toward contact while maintaining coverage.
			mult = {
				"pursue":      1.80,
				"investigate": 1.60,
				"sweep":       1.40,
				"patrol":      0.40,
				"return":      0.30,
			}

	# Apply multipliers
	for action in mult.keys():
		if scores.has(action):
			var raw_mult := float(mult[action])
			var scaled_mult := 1.0 + (raw_mult - 1.0) * objective_bias_scale
			scores[action] = scores[action] * scaled_mult

	# ---- Off-post distance penalty -------------------------------------------
	# When the guard is far from their assigned target position, further boost
	# return (and suppress pure combat actions) so they trend back to position
	# first.  Only applies to objectives that have a meaningful position.
	if otype in [ObjectiveContract.TYPE_PROTECT_SITE,
				  ObjectiveContract.TYPE_BLOCK_ROUTE,
				  ObjectiveContract.TYPE_REGROUP,
				  ObjectiveContract.TYPE_EXTRACT]:
		var tpos: Vector2i = active_contract.target_position
		if tpos != Vector2i(-1, -1):
			var dist: int = abs(x - tpos.x) + abs(y - tpos.y)
			var radius: float = maxf(2.0, active_contract.target_radius)
			if dist > int(radius):
				# How many radii away — capped at 3
				var off_factor: float = clampf(float(dist) / radius, 1.0, 3.0)
				# Scale return boost linearly: 1 radius away → ×1.5, 3 radii → ×2.5
				var return_boost: float = lerpf(1.5, 2.5, (off_factor - 1.0) / 2.0)
				return_boost = 1.0 + (return_boost - 1.0) * get_action_param("off_post_return_scale", 1.0)
				if scores.has("return"):
					scores["return"] = scores["return"] * return_boost
				# Also inject a floor return score so it survives pruning
				scores["return"] = maxf(scores.get("return", 0.0), 0.30 * return_boost)


func _sample_action(scores: Dictionary) -> String:
	var temperature := get_action_param("sample_temperature", 0.85)   # lower = more decisive; higher = more random

	# Soft-sticky commitment bonus so guards don't flip every rescore
	var commit_bonus := get_action_param("commit_bonus", 0.7)

	var total: float = 0.0
	var exps: Dictionary = {}
	for action in scores:
		var s: float = scores[action]
		if action == current_action:
			s += commit_bonus
		var e: float = exp(s / maxf(0.05, temperature))
		exps[action] = e
		total       += e

	var r: float = randf() * total
	var cum: float = 0.0
	for action in exps:
		cum += exps[action]
		if r <= cum:
			return action

	return scores.keys()[0]

func _action_duration(action: String) -> int:
	match action:
		"patrol":      return randi_range(4, 7)
		"investigate": return randi_range(4 + alert_tier * 2, 8 + alert_tier * 3)
		"pursue":      return randi_range(2, 4)
		"engage":      return 1
		"sweep":
			match alert_tier:
				2:    return randi_range(30, 44)
				1:    return randi_range(20, 32)
				_:    return randi_range(14, 22)
		"return":
			# High-alert guards linger in cautious-return rather than fully relaxing
			return randi_range(5 + alert_tier * 4, 9 + alert_tier * 6)
	return 4

# =============================================================================
# Action execution
# =============================================================================
func _execute_action(world: Array, player: PlayerState, _messages: Array, tick: int) -> void:
	# ── Chaos phase: local panic reaction overrides all deliberate behaviour ──
	if chaos_timer > 0:
		_do_chaos_behavior(world, tick)
		return

	# ── Assignment execution: commander-issued orders guide non-combat movement ─
	# Direct engagement (player visible) or active personal pursuit always wins.
	if current_assignment != null and current_action != "engage":
		# A guard who is actively chasing the player on their own intel ignores orders.
		var threat_override := suspicion > 0.70 and belief.confidence > 0.40
		if not threat_override:
			_execute_assignment(world, tick)
			return

	match current_action:
		"patrol":
			_do_patrol_move(world)
			_look_around_occasionally()   # guards scan as they walk, not just at waypoints

		"investigate":
			is_crouching = true
			if tick % 2 == 0:   # half-speed
				if belief.is_active():
					_step_toward(roundi(belief.pos.x), roundi(belief.pos.y), world)
				else:
					_do_patrol_move(world)
			_look_around_occasionally()

		"pursue":
			if belief.is_meaningful():
				# Belief centre is not cleared — head straight for it.
				_move_toward(roundi(belief.pos.x), roundi(belief.pos.y), world)
			elif belief.is_active():
				# Belief centre has been confirmed empty — sample an un-cleared
				# location within the still-active belief cloud instead.
				var tgt := belief.sample_search_target(float(id) * 0.618)
				_move_toward(tgt.x, tgt.y, world)
			else:
				# BeliefState has fully dissipated. Before wandering, check whether
				# belief_map holds a recent intel record (e.g. from group radio) that
				# BeliefState has already cleared through. This is the "cold lead" that
				# keeps guards searching instead of immediately resuming patrol.
				var cold_lead := _belief_map_cold_lead(tick)
				if cold_lead != Vector2i(-1, -1):
					_move_toward(cold_lead.x, cold_lead.y, world)
				else:
					_do_patrol_move(world)

		"engage":
			var dist: int = abs(x - player.x) + abs(y - player.y)
			var can_see   = LosSystem.patrol_can_see(self, player, world)
			if can_see and dist <= vision_radius():
				is_crouching = true
				_face(signi(player.x - x), signi(player.y - y))
				# Refresh cover target more aggressively when player is also in cover
				# (guard should seek a flanking angle rather than the same direct line).
				var refresh_interval: int = 5 if player.is_in_cover else 10
				if _cover_target == Vector2i(-1, -1) or tick % refresh_interval == 0:
					_cover_target = _find_cover(player.x, player.y, world)
				if _cover_target != Vector2i(-1, -1) and Vector2i(x, y) != _cover_target:
					# Still moving to cover — not yet peeking
					_step_toward(_cover_target.x, _cover_target.y, world)
					_is_peeking = false
				else:
					# At cover (or no usable cover) — run peek/fire cycle:
					# guard hugs the wall for several ticks, then pops out briefly to aim
					# and shoot, then ducks back.  This creates visible exposure windows
					# that the player can exploit and the ML model can learn.
					_cover_peek_timer -= 1
					if _cover_peek_timer <= 0:
						_is_peeking = not _is_peeking
						if _is_peeking:
							_cover_peek_timer = randi_range(
								Constants.COVER_PEEK_DURATION_MIN,
								Constants.COVER_PEEK_DURATION_MAX)
						else:
							_cover_peek_timer = randi_range(
								Constants.COVER_PEEK_INTERVAL_MIN,
								Constants.COVER_PEEK_INTERVAL_MAX)
					if _is_peeking:
						is_aiming    = true
						is_crouching = false   # briefly exposed at cover edge
					# else: is_crouching stays true — guard is hugging the wall
			else:
				_cover_target      = Vector2i(-1, -1)
				_is_peeking        = false
				_cover_peek_timer  = 0
				current_action     = "pursue"
				_action_commitment = randi_range(3, 5)

		"sweep":
			is_crouching = suspicion > 0.25 or belief.confidence > 0.3
			if _search_target == Vector2i(-1, -1) or tick % 5 == 0:
				var raw = belief.sample_search_target(float(id) * 0.618)
				_search_target = _valid_search_target(raw, world)
			_step_toward(_search_target.x, _search_target.y, world)
			_look_around_occasionally()

		"return":
			is_crouching = suspicion > 0.45
			if tick % 2 == 0:   # half-speed
				_do_patrol_move(world)
			_look_around_occasionally()

# =============================================================================
# Corpse discovery
# =============================================================================
func _check_corpses(world: Array, messages: Array) -> void:
	for corpse in GameWorld.corpses:
		if abs(corpse.x - x) + abs(corpse.y - y) <= 2:
			if LosSystem.has_los(x, y, corpse.x, corpse.y, world):
				belief.add_corpse(corpse.x, corpse.y)
				suspicion = minf(1.0, suspicion + 0.55)
				# Report corpse discovery to command (throttled — once per ~15 ticks).
				if GameWorld.enemy_cmd != null \
						and GameWorld.sim_tick - _last_event_tick > 15:
					_last_event_tick = GameWorld.sim_tick
					GameWorld.enemy_cmd.register_corpse_found(
						self, corpse.x, corpse.y, GameWorld.sim_tick)
				if suspicion >= 0.9 and current_action in ["patrol", "return"]:
					_log_transition(current_action, "pursue", messages)
					current_action     = "pursue"
					_action_commitment = randi_range(4, 8)
					messages.append("Patrol %d found a body!" % id)
				break

# =============================================================================
# Noise hearing
# =============================================================================
func hear_noise(noise_level: int, src_x: int, src_y: int, messages: Array) -> void:
	# Use tier-adjusted threshold: alert guards hear quieter sounds.
	if noise_level < _effective_hear_threshold():
		return

	last_heard_player_msec = Time.get_ticks_msec()
	belief.add_sound(src_x, src_y, noise_level)

	var sdx := signi(src_x - x)
	var sdy := signi(src_y - y)
	if sdx != 0 or sdy != 0:
		_face(sdx, sdy)

	var sus_from_noise := float(noise_level) / float(Constants.NOISE_LEVELS.get("explosion", 12))
	suspicion = maxf(suspicion, sus_from_noise * personality.alertness)

	# Significant sounds (sprinting, gunshots, explosions) raise the alert tier.
	# Quiet footsteps on their own are suspicious but not tier-escalating — guards
	# should not treat a distant shuffle the same as hearing a gunfight.
	if noise_level >= Constants.NOISE_LEVELS.get("loud", 5):
		raise_alert_tier(1)

	# Force an immediate rescore on the next tick if this is significant
	if suspicion >= 0.6 and current_action in ["patrol", "return"]:
		_action_commitment = 0

	_check_message_worthy(noise_level, messages)

func _check_message_worthy(noise_level: int, messages: Array) -> void:
	if noise_level >= Constants.NOISE_LEVELS.get("gunshot", 8):
		messages.append("Patrol %d: heard gunshot!" % id)

# =============================================================================
# External alert injection
# =============================================================================
# Called by GameWorld when a guard is force-alerted due to proximity to a gunfight
# or radio / shouted intel from other guards.
func force_alert(at_x: int, at_y: int, recv_conf: float, commitment_ticks: int) -> void:
	suspicion = maxf(suspicion, recv_conf)
	belief.add_report(at_x, at_y, recv_conf, 2.0)
	# High-confidence reports (direct radio from a guard who saw the enemy) warrant
	# tier 2; lower-confidence (noise, indirect intel) warrant tier 1.
	raise_alert_tier(2 if recv_conf >= 0.70 else 1)
	if current_action in ["patrol", "return", "investigate"]:
		_log_transition_silent(current_action, "pursue")
		current_action     = "pursue"
		_action_commitment = commitment_ticks
		_search_target     = Vector2i(-1, -1)
	# Mirror radio intel into unified belief map so group broadcasts persist
	# as cold leads after BeliefState dissipates.
	if belief_map != null and belief_map.is_initialized():
		belief_map.mark_friendly_observed(
			"operative_proxy", at_x, at_y, GameWorld.sim_tick,
			recv_conf, "alive", "operative")

# Inject group radio intel without forcing a state change.
# The belief system will naturally escalate the guard via action scoring.
func inject_group_intel(from_pos: Vector2, from_conf: float, from_radius: float) -> void:
	var report_conf := from_conf * 0.90
	var rx := roundi(from_pos.x)
	var ry := roundi(from_pos.y)
	belief.add_report(rx, ry, report_conf, from_radius + 0.5)
	suspicion = maxf(suspicion, report_conf * 0.82)
	raise_alert_tier(1)   # radio chatter means something happened — stay sharp
	# Trigger rescore next tick if guard is currently calm
	if current_action in ["patrol", "return"]:
		_action_commitment = 0
	# Mirror into unified belief map.
	if belief_map != null and belief_map.is_initialized():
		belief_map.mark_friendly_observed(
			"operative_proxy", rx, ry, GameWorld.sim_tick,
			report_conf, "alive", "operative")

# =============================================================================
# Belief map helpers
# =============================================================================

## Returns the best pursuit target from belief_map when BeliefState has fully
## dissipated.  Provides a "cold lead" so guards don't immediately resume patrol
## after losing the target — they check whether group radio gave them any intel
## that BeliefState has already cleared through.
##
## Returns Vector2i(-1,-1) when no useful intel remains.
## Staleness window: 60 ticks — old enough to not override real BeliefState,
## fresh enough to reflect recent group broadcasts.
func _belief_map_cold_lead(current_tick: int) -> Vector2i:
	if belief_map == null or not belief_map.is_initialized():
		return Vector2i(-1, -1)
	var rec := belief_map.get_entity("operative_proxy")
	if rec.is_empty():
		return Vector2i(-1, -1)
	var rec_conf: float = float(rec.get("confidence", 0.0))
	var rec_tick: int   = int(rec.get("tick_observed", -1))
	var age: int        = current_tick - rec_tick if rec_tick >= 0 else 999
	# Only act on recent, non-trivial intel that isn't the guard's own home tile.
	if rec_conf < 0.15 or age > 60:
		return Vector2i(-1, -1)
	var tx := int(rec.get("x", x))
	var ty := int(rec.get("y", y))
	if tx == x and ty == y:   # already standing on it — no use chasing own position
		return Vector2i(-1, -1)
	return Vector2i(tx, ty)

# =============================================================================
# On-hit escalation
# =============================================================================
func on_hit_by_player(shooter_x: int, shooter_y: int) -> void:
	suspicion       = 1.0
	_sus_decay_rate = 0.022   # slow decay — being shot is traumatic
	raise_alert_tier(2)       # being shot is a confirmed enemy contact
	# Pain tells the guard the approximate direction a shot came from,
	# not the shooter's exact tile. Moderate confidence, meaningful radius.
	belief.add_visual_contact(shooter_x, shooter_y, 0.75, 2.0)

	# Being shot is an immediate threat — cancel any standing orders and
	# enter a brief flinch phase before chasing the shooter.
	current_assignment = null
	tactical_role      = ""
	chaos_timer        = randi_range(2, 4)

	_log_transition_silent(current_action, "pursue")
	current_action     = "pursue"
	_action_commitment = Constants.ON_HIT_HUNT_TICKS
	_search_target     = Vector2i(-1, -1)

# =============================================================================
# Takedown eligibility
# =============================================================================
func can_takedown(player: PlayerState, world: Array) -> bool:
	return not LosSystem.patrol_can_see(self, player, world) and suspicion < 0.5

# =============================================================================
# Nearest threat helper — multi-operative support
# =============================================================================
## Returns the PlayerState (main player or extra operative agent_state) this guard
## should focus on this tick.  Visible threats take priority; among those, nearest
## wins.  Falls back to nearest overall when nobody is in LOS.
func _pick_nearest_threat(world: Array) -> PlayerState:
	var threats := GameWorld.get_all_threats()
	var best_visible:      PlayerState = null
	var best_visible_dist: int         = 999999
	# When nobody is visible the guard must NOT home in on a threat's true position
	# (it can't see them). Instead it focuses on whichever threat best matches what
	# it currently BELIEVES — its tracked search centre. Only if it has no belief
	# at all does it fall back to nearest-overall as a last resort.
	var has_belief: bool = belief.is_active()
	var bx: int = roundi(belief.pos.x)
	var by: int = roundi(belief.pos.y)
	var best_belief:      PlayerState = null
	var best_belief_dist: int         = 999999
	var best_overall:     PlayerState = null
	var best_overall_dist: int        = 999999

	for t_obj in threats:
		var t := t_obj as PlayerState
		if t == null or not t.is_alive():
			continue
		var d: int = abs(x - t.x) + abs(y - t.y)
		if d < best_overall_dist:
			best_overall_dist = d
			best_overall      = t
		if LosSystem.patrol_can_see(self, t, world) and d < best_visible_dist:
			best_visible_dist = d
			best_visible      = t
		if has_belief:
			var bd: int = abs(t.x - bx) + abs(t.y - by)
			if bd < best_belief_dist:
				best_belief_dist = bd
				best_belief      = t

	if best_visible != null:
		return best_visible          # honest: actually in line of sight
	if best_belief != null:
		return best_belief           # tracking whoever fits the current belief
	return best_overall              # last resort (null only if no live threats)

# =============================================================================
# Weapon profile
# =============================================================================

## Returns this guard's weapon profile, initialising it lazily on first call.
## Priority: named ranks (commander, squad_leader, veteran) → guard_type → fallback.
func get_weapon_profile() -> Dictionary:
	if not weapon_profile.is_empty():
		return weapon_profile
	var key: String
	match rank:
		"commander", "squad_leader":
			key = "scoped_rifle"
		"veteran":
			key = "rifle"
		"recruit":
			key = "pistol"
		_:
			match guard_type:
				"interior", "perimeter":
					key = "smg"
				"road":
					key = "pistol"
				_:
					key = "rifle"
	weapon_profile = (Constants.GUARD_WEAPON_PROFILES.get(key,
		Constants.GUARD_WEAPON_PROFILES["rifle"]) as Dictionary).duplicate()
	return weapon_profile


# =============================================================================
# Return fire
# =============================================================================
func try_shoot(threats: Array, world: Array) -> Dictionary:
	if alert_state != "hunting" or suppressed:
		return {}
	if shoot_timer > 0:
		shoot_timer -= 1
		return {}
	# Guard at cover position but not in peek phase — weapon is behind the wall.
	if _cover_target != Vector2i(-1, -1) and Vector2i(x, y) == _cover_target and not _is_peeking:
		return {}

	var wp := get_weapon_profile()
	var max_range: int = int(wp["engage_range"])

	# Find the nearest alive threat within weapon range that this guard has LOS to.
	var target:      PlayerState = null
	var target_dist: int        = max_range + 1
	for t_obj in threats:
		var t := t_obj as PlayerState
		if t == null or not t.is_alive():
			continue
		var d: int = abs(x - t.x) + abs(y - t.y)
		if d > max_range:
			continue
		if not LosSystem.has_los(x, y, t.x, t.y, world):
			continue
		if d < target_dist:
			target_dist = d
			target      = t
	if target == null:
		return {}

	if not _facing_toward_target(target.x, target.y):
		_face(signi(target.x - x), signi(target.y - y))
		return {}

	shoot_timer = int(wp["cooldown"])

	var cover      := LosSystem.line_cover_bonus(x, y, target.x, target.y, world)
	var hit_base:   float = float(wp["hit_base"])
	var hit_drop:   float = float(wp["hit_dropoff"])
	var hit_chance: float = clampf(
		hit_base - float(target_dist) * hit_drop,
		0.08, 0.88) * (1.0 - cover * 0.6)

	if is_moving:
		hit_chance *= 0.52
	if is_aiming:
		hit_chance = minf(hit_chance * 1.40, 0.90)
	if is_crouching and not is_moving:
		hit_chance *= 1.12

	if randf() < hit_chance:
		var dmg := randi_range(int(wp["dmg_min"]), int(wp["dmg_max"]))
		# Armory sabotage degrades enemy weapons.
		if GameWorld.mission_manager != null:
			dmg = maxi(1, roundi(float(dmg) * GameWorld.mission_manager.enemy_weapon_modifier))
		target.take_damage(dmg)
		return {"hit": true, "damage": dmg, "id": id, "target": target, "player_hp": target.hp}
	return {"hit": false, "id": id}

# =============================================================================
# Helpers
# =============================================================================
func _facing_toward_target(tx: int, ty: int) -> bool:
	var to_target = Vector2(float(tx - x), float(ty - y))
	if to_target.length_squared() < 0.001:
		return true
	var facing = Vector2(float(facing_dx), float(facing_dy))
	if facing.length_squared() < 0.001:
		return true
	var dot      = facing.normalized().dot(to_target.normalized())
	var half_rad = deg_to_rad(vision_arc_deg() * 0.5)
	return dot >= cos(half_rad)

func _look_around_occasionally() -> void:
	_look_timer -= 1
	if _look_timer <= 0:
		_look_timer = randi_range(3, 7)
		var dirs = [
			Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1),  Vector2i(0, -1),
			Vector2i(1, 1), Vector2i(1,-1),  Vector2i(-1, 1), Vector2i(-1,-1),
		]
		var d = dirs[randi() % dirs.size()]
		_face(d.x, d.y)

func _do_patrol_move(world: Array) -> void:
	if patrol_route.is_empty():
		return
	var wp: Vector2i = patrol_route[route_idx]
	if Vector2i(x, y) == wp:
		route_idx = (route_idx + 1) % patrol_route.size()
		wp = patrol_route[route_idx]
	_step_toward(wp.x, wp.y, world)

func _valid_search_target(tgt: Vector2i, world: Array) -> Vector2i:
	var tx = clampi(tgt.x, 0, Constants.GRID_W - 1)
	var ty = clampi(tgt.y, 0, Constants.GRID_H - 1)
	if _tile_passable(tx, ty, world):
		return Vector2i(tx, ty)
	return Vector2i(roundi(belief.pos.x), roundi(belief.pos.y))

func _move_toward(tx: int, ty: int, world: Array) -> void:
	_step_toward(tx, ty, world)

func _step_toward(tx: int, ty: int, world: Array) -> void:
	var dx = signi(tx - x)
	var dy = signi(ty - y)
	# Lead with the axis that has more distance remaining; reduces wall-hugging
	# on long diagonal approaches by spreading X/Y attempts more evenly.
	if abs(tx - x) >= abs(ty - y):
		if dx != 0 and _tile_passable(x + dx, y, world):
			_face(dx, 0); x += dx; return
		if dy != 0 and _tile_passable(x, y + dy, world):
			_face(0, dy); y += dy; return
	else:
		if dy != 0 and _tile_passable(x, y + dy, world):
			_face(0, dy); y += dy; return
		if dx != 0 and _tile_passable(x + dx, y, world):
			_face(dx, 0); x += dx; return

func _face(dx: int, dy: int) -> void:
	if dx != 0 or dy != 0:
		facing_dx = dx
		facing_dy = dy

func _tile_passable(nx: int, ny: int, world: Array) -> bool:
	if ny < 0 or ny >= world.size():
		return false
	var row = world[ny]
	if nx < 0 or nx >= row.size():
		return false
	return (row[nx] as Tile).is_passable()

# =============================================================================
# Chaos behavior
# =============================================================================
# Called while chaos_timer > 0.  Guard flinches, takes cover, looks around,
# but does NOT advance toward the player or execute assignments.
func _do_chaos_behavior(world: Array, tick: int) -> void:
	is_crouching = true
	fear         = minf(1.0, fear + 0.12)
	_look_around_occasionally()

	# Try to duck behind the nearest cover object.
	if _cover_target == Vector2i(-1, -1) or tick % 5 == 0:
		# Use facing direction as a rough "incoming fire direction" proxy.
		_cover_target = _find_cover(x + facing_dx * 4, y + facing_dy * 4, world)

	if _cover_target != Vector2i(-1, -1) and Vector2i(x, y) != _cover_target:
		_step_toward(_cover_target.x, _cover_target.y, world)

# =============================================================================
# Assignment execution
# =============================================================================
# Executes the current tactical assignment.  Each role maps to a specific
# movement / posture pattern.
func _execute_assignment(world: Array, tick: int) -> void:
	var a    := current_assignment as TacticalAssignment
	var tpos := a.target_position

	# Safety check — invalid position falls through to normal behaviour.
	if tpos == Vector2i(-1, -1):
		current_assignment = null
		tactical_role      = ""
		return

	var at := a.at_target(x, y)

	match a.role:
		"objective_guard":
			# Hold near the objective; scan, do not move far.
			is_crouching = true
			if not at:
				if tick % 2 == 0:   # half-speed approach
					_step_toward(tpos.x, tpos.y, world)
			else:
				_look_around_occasionally()

		"primary_investigator":
			# Move cautiously toward hypothesis centre; full speed if high confidence.
			is_crouching = a.confidence < 0.65
			var stride := 1 if a.confidence > 0.65 else 2   # stride=2 means every-other-tick
			if tick % stride == 0 and not at:
				_step_toward(tpos.x, tpos.y, world)
			elif at:
				_look_around_occasionally()

		"secondary_cover":
			is_crouching = true
			if not at and tick % 2 == 0:
				_step_toward(tpos.x, tpos.y, world)
			else:
				_look_around_occasionally()

		"route_blocker":
			# Move to blocking position, then hold.
			is_crouching = at
			if not at:
				_step_toward(tpos.x, tpos.y, world)
			else:
				_look_around_occasionally()   # hold and scan

		"flanker":
			# Move quickly; approach from a lateral angle.
			if not at:
				_step_toward(tpos.x, tpos.y, world)

		"searcher":
			# Sweep the target area.
			is_crouching = true
			if tick % 2 == 0:
				_step_toward(tpos.x, tpos.y, world)
			_look_around_occasionally()

		"radio_reporter":
			# Stay put; reporting is handled by belief sync in GameWorld.
			is_crouching = true
			_look_around_occasionally()

		"reserve":
			# Hold mid-way; move at half speed.
			is_crouching = suspicion > 0.3
			if not at and tick % 2 == 0:
				_step_toward(tpos.x, tpos.y, world)

		"fallback_guard":
			# Retreat toward objective.
			is_crouching = suspicion > 0.2
			if not at and tick % 2 == 0:
				_step_toward(tpos.x, tpos.y, world)

		_:
			# Unknown role — generic move-toward.
			if not at:
				_step_toward(tpos.x, tpos.y, world)

func _find_cover(threat_x: int, threat_y: int, world: Array) -> Vector2i:
	var search_radius: int = clampi(roundi(get_action_param("cover_search_radius", 4.0)), 1, 8)
	var cover_distance_penalty := get_action_param("cover_distance_penalty", 0.12)
	var cover_flank_bonus_max := get_action_param("cover_flank_bonus", 0.25)
	var cover_range_bonus_max := get_action_param("cover_range_bonus", 0.15)
	var best_pos  := Vector2i(-1, -1)
	var best_score: float = -1.0

	var adj_dirs := [Vector2i(1,0), Vector2i(-1,0), Vector2i(0,1), Vector2i(0,-1)]

	# Pre-compute the direction from self toward the threat, and its perpendicular.
	# Positions at a flank angle score higher than head-on approaches.
	var to_threat := Vector2(float(threat_x - x), float(threat_y - y))
	var has_threat_dir := to_threat.length_squared() > 0.001

	for cy in range(y - search_radius, y + search_radius + 1):
		for cx in range(x - search_radius, x + search_radius + 1):
			if not _tile_passable(cx, cy, world):
				continue
			# Score how much solid cover is adjacent, weighted toward the threat side
			var cover_quality: float = 0.0
			var to_tx = signi(threat_x - cx)
			var to_ty = signi(threat_y - cy)
			for adj in adj_dirs:
				var ax: int = cx + adj.x
				var ay: int = cy + adj.y
				if ay < 0 or ay >= world.size():
					continue
				var arow = world[ay]
				if ax < 0 or ax >= arow.size():
					continue
				var tile = arow[ax] as Tile
				if tile == null:
					continue
				var op: float = tile.los_opacity()
				if op < 0.8:
					continue
				# Bonus if this solid tile is on the side facing the threat
				var facing_threat: bool = (adj.x == to_tx and to_tx != 0) or (adj.y == to_ty and to_ty != 0)
				cover_quality = maxf(cover_quality, op * (1.4 if facing_threat else 0.9))

			if cover_quality < 0.72:
				continue   # tile has no meaningful cover

			# Guard must still have LOS to threat to shoot from this spot
			if not LosSystem.has_los(cx, cy, threat_x, threat_y, world):
				continue

			var dist_to_self: int = abs(cx - x) + abs(cy - y)

			# Flank bonus: positions that approach the threat at ~90° score up to +cover_flank_bonus_max.
			# This makes guards prefer corner-of-building positions over walking
			# straight toward the player, which creates more tactically interesting fights.
			var flank_bonus: float = 0.0
			if has_threat_dir:
				var to_pos := Vector2(float(cx - x), float(cy - y))
				if to_pos.length_squared() > 0.001:
					var dot_val := to_threat.normalized().dot(to_pos.normalized())
					flank_bonus = (1.0 - absf(dot_val)) * cover_flank_bonus_max

			# Optimal range bonus: prefer positions 3–5 tiles from the threat.
			var dist_to_threat: int = abs(cx - threat_x) + abs(cy - threat_y)
			var range_bonus: float = (1.0 - clampf(absf(float(dist_to_threat) - 4.0) / 4.0, 0.0, 1.0)) * cover_range_bonus_max

			var score: float = cover_quality - float(dist_to_self) * cover_distance_penalty + flank_bonus + range_bonus

			if score > best_score:
				best_score = score
				best_pos   = Vector2i(cx, cy)

	return best_pos

func _log_transition(old: String, new_s: String, messages: Array) -> void:
	if old != new_s:
		messages.append("Patrol %d: %s → %s" % [id, old, new_s])

func _log_transition_silent(_old: String, _new: String) -> void:
	pass   # used when we don't have a messages array handy

# Returns the tile position this guard is currently navigating toward.
# Used by the debug overlay to visualise pathfinding intent.
func get_logical_target() -> Vector2i:
	# Active assignment overrides debug display so B-key shows where the guard
	# is ordered to go, not just where their free-agent logic would take them.
	if current_assignment != null and current_action != "engage":
		var tpos := current_assignment.target_position
		if tpos != Vector2i(-1, -1):
			return tpos

	match current_action:
		"patrol", "return":
			if not patrol_route.is_empty():
				return patrol_route[route_idx]
		"investigate", "pursue":
			if belief.is_active():
				return Vector2i(roundi(belief.pos.x), roundi(belief.pos.y))
			if not patrol_route.is_empty():
				return patrol_route[route_idx]
		"sweep":
			if _search_target != Vector2i(-1, -1):
				return _search_target
			if belief.is_active():
				return Vector2i(roundi(belief.pos.x), roundi(belief.pos.y))
		"engage":
			if _cover_target != Vector2i(-1, -1) and Vector2i(x, y) != _cover_target:
				return _cover_target   # show cover destination in debug
			if _current_target != null:
				return Vector2i(_current_target.x, _current_target.y)
			if belief.is_active():
				return Vector2i(roundi(belief.pos.x), roundi(belief.pos.y))
	return Vector2i(x, y)

func take_damage(amount: int) -> void:
	hp = maxi(0, hp - amount)

func is_alive() -> bool:
	return hp > 0

func vision_radius() -> int:
	return Constants.PATROL_ALERT_VISION_RADIUS \
		if current_action in ["pursue", "engage"] \
		else Constants.PATROL_VISION_RADIUS

func vision_arc_deg() -> float:
	var base: float = Constants.PATROL_ALERT_ARC_DEG \
		if current_action in ["pursue", "engage"] \
		else Constants.PATROL_VISION_ARC_DEG
	# Alert tier widens peripheral awareness: an alert guard keeps scanning more of
	# their surroundings even when not directly hunting.
	return minf(base + float(alert_tier) * Constants.ALERT_TIER_ARC_BONUS, 210.0)

# Hearing threshold adjusted for alert tier.
# A tier-2 guard on normal patrol hears quiet footsteps that would otherwise
# be below the detection threshold — they're actively listening, not just reacting.
func _effective_hear_threshold() -> int:
	var base: int = Constants.PATROL_HEAR_THRESHOLD.get(alert_state, 4)
	return maxi(1, base - alert_tier)
