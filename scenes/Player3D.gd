extends CharacterBody3D

# Continuous movement in both strategic and tactical modes.
# Tactical:  camera-relative WASD + mouse look, mouse captured.
# Strategic: world-axis WASD, capsule turns to face movement, overhead camera.
#
# Movement philosophy (RDR2-style):
#   - Acceleration ramps up slowly → heavy feel
#   - Deceleration is quicker but not instant → momentum / slide
#   - Sprint deceleration is slower (more momentum to shed)
#   - Body rotation slows with speed → can't pivot sharply while running
#   - Camera bobs with footstep rhythm in FP
#   - Strafe lean in FP
#   - ADS (LT / RMB) zooms FOV and slows movement

# ---- Constants ---------------------------------------------------------------

const GRAVITY:           float = 18.0
const JUMP_SPEED:        float = 7.0    # ~1.3 m hop — clears low objects / steps onto stairs
const EYE_HEIGHT:        float = 0.75
const CROUCH_EYE_HEIGHT: float = 0.30
const MOUSE_SENSITIVITY: float = 0.0025

# Controller
const JOY_DEAD:       float = 0.18
const JOY_LOOK_YAW:   float = 2.8    # rad/s horizontal
const JOY_LOOK_PITCH: float = 2.2    # rad/s vertical

# Movement inertia
const ACCEL:          float = 10.0   # m/s² ramp-up (slow build = heavy feel)
const DECEL:          float = 48.0   # m/s² brake (plant-and-stop, very snappy)
const DECEL_SPRINT:   float = 22.0   # m/s² sprint brake (more committed, still stops cleanly)

# Body rotation (strategic mode) — lerp factor varies with speed
const TURN_STILL:     float = 14.0   # nearly stopped → fast pivot
const TURN_WALK:      float =  6.0   # walking
const TURN_RUN:       float =  3.2   # running
const TURN_SPRINT:    float =  1.6   # sprinting → wide arc turns only

# Camera bob (FP)
const BOB_WALK_HZ:    float = 1.65   # step frequency walking
const BOB_RUN_HZ:     float = 2.70   # step frequency running
const BOB_AMP:        float = 0.052  # peak vertical displacement (metres)

# Aim-down-sights
const ADS_FOV:        float = 55.0
const ADS_SPEED_MULT: float = 0.40   # movement speed penalty while ADS
const NORMAL_FOV:     float = 80.0

# Aim feel
const LOOK_MOMENTUM:          float = 0.35  # 0.0=instant, 1.0=never responds — subtle inertia on the stick/mouse
const AIM_ASSIST_STR:         float = 4.2   # pull strength (rad/s) toward locked target
const AIM_ASSIST_CONE_ACQ:    float = 0.22  # half-angle to ACQUIRE a new lock (~12.5°)
const AIM_ASSIST_CONE_RET:    float = 0.46  # half-angle to RETAIN an existing lock (~26°)
const AIM_ASSIST_LOCK_GRACE:  float = 0.18  # seconds lock persists after target leaves retain cone

# Corner lean (FP, while wall-hugged)
const LEAN_DIST:  float = 0.55  # metres the camera shifts laterally during a corner peek
const LEAN_SPEED: float = 8.0   # lerp factor for the corner-lean camera blend

# Window / sill peek (FP)
const WINDOW_PEEK_Z:     float = -0.35  # metres camera shifts forward into window gap
const WINDOW_PEEK_SPEED: float = 9.0    # blend factor

# Gun recoil
const RECOIL_PITCH:      float = 0.055  # radians kick upward per shot (~3°)
const RECOIL_YAW:        float = 0.012  # radians rightward drift per shot (~0.7°)
const RECOIL_RECOVER:    float = 6.0    # settle-back speed — higher = snappier return

# Damage shake (camera trauma)
const TRAUMA_DECAY:      float = 4.5    # shake fade speed (per second)
const SHAKE_AMP:         float = 0.045  # peak angular shake (~2.5°) — raise for more violence

# ---- State -------------------------------------------------------------------

var tactical_mode: bool = false

var _camera:        Camera3D
var _body_mesh:     Node3D
var _viewmodels:    Dictionary = {}   # weapon_id -> Node3D, all parented to camera
var _active_vm:     Node3D = null     # currently visible viewmodel
var _muzzle_marker: Node3D = null     # "Muzzle" child of active viewmodel

## ADS movement speed multiplier — updated per-weapon via set_weapon().
var weapon_ads_speed_mult: float = ADS_SPEED_MULT
var _yaw:           float = 0.0
var _pitch:         float = 0.0
var _cam_height_target: float = EYE_HEIGHT
var _joy_sprint:    bool  = false

# Camera feel
var _bob_t:         float = 0.0
var _bob_y:         float = 0.0
var _bob_x:         float = 0.0

# Aim smoothing + assist
var _look_vel:      Vector2 = Vector2.ZERO   # smoothed look delta (radians this frame)
var _mouse_acc:     Vector2 = Vector2.ZERO   # raw mouse input accumulated per frame
var _aim_lock_id:   int     = -1             # patrol id of currently locked assist target
var _aim_lock_t:    float   = 0.0            # grace timer; lock retained while > 0

# Cover scan
var _cover_tick:    int     = 0              # frame counter; scan runs every 3 frames

# Wall hug / cover snap
var _hug_cam_x:            float = 0.0   # lateral camera offset (m); blended into bob_x in _update_camera
var _cover_entry_cooldown: float = 0.0   # seconds until auto-snap can fire again after a manual exit
var _was_in_cover:         bool  = false # previous-frame cover state; detects exits + fresh entries

# Corner lean
var _lean_dir:      int   = 0     # -1 = lean left, 0 = centred, 1 = lean right
var _lean_corner_l: bool  = false # corner open on player's left  (refreshed by _scan_cover)
var _lean_corner_r: bool  = false # corner open on player's right
var _corner_cam_x:  float = 0.0  # camera X offset from lean; added to hug lean in _update_camera

# Window / sill peek
var _window_ahead: bool  = false  # sill hit + eye-height clear in forward direction
var _window_peek:  bool  = false  # peek currently active (R / D-pad-up held)
var _window_cam_z: float = 0.0   # camera local-Z offset; negative = forward toward sill

# Recoil + shake
var _recoil:        Vector2 = Vector2.ZERO   # accumulated recoil offset (decays back to zero)
var _trauma:        float   = 0.0            # shake intensity [0–1], decays over time
var _shake_t:       float   = 0.0            # oscillator phase for trauma shake

signal grid_moved(x: int, y: int)

# ---- AI control override ----------------------------------------------------
# When ai_controlled is true the operative injects ai_wish_dir each frame;
# keyboard/controller input is ignored so the AI drives the physics body.
var ai_controlled: bool    = false
var ai_wish_dir:   Vector3 = Vector3.ZERO
var ai_crouching:  bool    = false

# ---- Setup -------------------------------------------------------------------

func _ready() -> void:
	floor_max_angle = deg_to_rad(50.0)   # allows 50° ramp (roof staircase); guards' nav mesh is capped at 45°
	var cs  = CollisionShape3D.new()
	var cap = CapsuleShape3D.new()
	cap.radius = 0.38
	cap.height = 1.0
	cs.shape   = cap
	add_child(cs)

	var _player_mat          := StandardMaterial3D.new()
	_player_mat.albedo_color  = Color(0.2, 0.8, 0.25)
	_body_mesh               = SoldierBodyBuilder.build(_player_mat)
	_body_mesh.name          = "BodyMesh"
	add_child(_body_mesh)

	_camera          = Camera3D.new()
	_camera.name     = "FPCamera"
	_camera.position = Vector3(0, EYE_HEIGHT, 0)
	_camera.fov      = NORMAL_FOV
	add_child(_camera)

	# FP viewmodels — one per weapon, all parented to the camera.
	# Barrel points forward (-Z in camera space) via rotation_y = PI on each.
	# Only the active weapon is visible; all hidden until set_tactical(true).
	_build_viewmodel("rifle",   RifleMeshBuilder.build(),
		Vector3(0.17, -0.18, -0.42), Vector3(-0.06, PI, 0.0))
	_build_viewmodel("pistol",  PistolMeshBuilder.build(),
		Vector3(0.14, -0.21, -0.32), Vector3(-0.04, PI, 0.0))
	_build_viewmodel("shotgun", ShotgunMeshBuilder.build(),
		Vector3(0.18, -0.15, -0.46), Vector3(-0.06, PI, 0.0))
	# Default to rifle.
	_activate_viewmodel("rifle")

	GameWorld.world_generated.connect(_snap_to_player)
	_snap_to_player()

func _snap_to_player() -> void:
	var p = GameWorld.player
	if p == null:
		return
	var ts: float = Constants.TILE_SIZE
	# Read terrain height from the spawn tile so the player lands on the hill surface.
	var terrain_y: float = 0.0
	if not GameWorld.world.is_empty() \
			and p.y < GameWorld.world.size() \
			and p.x < (GameWorld.world[p.y] as Array).size():
		var tile := GameWorld.world[p.y][p.x] as Tile
		if tile != null:
			terrain_y = tile.height * Constants.HILL_SCALE
	position = Vector3(p.x * ts + ts * 0.5, terrain_y + 0.9, p.y * ts + ts * 0.5)
	velocity = Vector3.ZERO

func set_tactical(enabled: bool) -> void:
	tactical_mode      = enabled
	_camera.current    = enabled
	_body_mesh.visible = not enabled
	if _active_vm != null:
		_active_vm.visible = enabled
	if enabled:
		Input.set_mouse_mode(Input.MOUSE_MODE_CAPTURED)
		_yaw       = rotation.y
		_look_vel  = Vector2.ZERO
		_mouse_acc = Vector2.ZERO
	else:
		Input.set_mouse_mode(Input.MOUSE_MODE_VISIBLE)
		_camera.rotation.z = 0.0   # clear any strafe lean on exit

func get_fp_camera() -> Camera3D:
	return _camera

## Returns the world-space position of the active barrel tip.
func get_muzzle_pos() -> Vector3:
	if _muzzle_marker != null:
		return _muzzle_marker.global_position
	return _camera.global_position + -_camera.global_transform.basis.z * 0.4


## Switch the active weapon viewmodel.  Called by Main.gd on weapon switch.
func set_weapon(weapon_id: String, ads_spd: float) -> void:
	weapon_ads_speed_mult = ads_spd
	if _active_vm != null:
		_active_vm.visible = false
	_activate_viewmodel(weapon_id)
	if _active_vm != null:
		_active_vm.visible = tactical_mode


# ---- Viewmodel helpers -------------------------------------------------------

func _build_viewmodel(weapon_id: String, node: Node3D,
		pos: Vector3, rot: Vector3) -> void:
	node.position = pos
	node.rotation = rot
	node.visible  = false
	_camera.add_child(node)
	_viewmodels[weapon_id] = node


func _activate_viewmodel(weapon_id: String) -> void:
	_active_vm     = _viewmodels.get(weapon_id) as Node3D
	_muzzle_marker = _active_vm.get_node_or_null("Muzzle") if _active_vm else null

# ---- Public API --------------------------------------------------------------

# Call this every time the gun fires (intensity 1.0 = normal shot).
func add_recoil(intensity: float = 1.0) -> void:
	if not tactical_mode or _camera == null:
		return
	var kick  = Vector2(-RECOIL_YAW, RECOIL_PITCH) * intensity
	_recoil  += kick
	# Immediately snap the camera to the kicked position
	_pitch   += kick.y
	_yaw     += kick.x
	_pitch    = clampf(_pitch, -PI / 2.4, PI / 2.4)
	rotation.y         = _yaw
	_camera.rotation.x = _pitch

# Call this when the player is hit (amount 0–1, maps to shake intensity).
func add_trauma(amount: float) -> void:
	_trauma = minf(1.0, _trauma + amount)

# ---- Physics -----------------------------------------------------------------

func _physics_process(delta: float) -> void:
	var p = GameWorld.player
	if p == null or ((GameWorld.command_mode or GameWorld.squad_cmd_mode) and not ai_controlled):
		velocity = Vector3.ZERO
		move_and_slide()
		return

	# Gravity
	if not is_on_floor():
		velocity.y -= GRAVITY * delta
	else:
		velocity.y = 0.0
		# Jump (human only) — Space. Clears low obstacles and steps onto stairs.
		if not ai_controlled and Input.is_key_pressed(KEY_SPACE):
			velocity.y = JUMP_SPEED

	# Basis vectors for this view mode
	var forward: Vector3
	var right:   Vector3
	if tactical_mode:
		forward = Vector3(-sin(_yaw), 0.0, -cos(_yaw))
		right   = Vector3( cos(_yaw), 0.0, -sin(_yaw))
	else:
		forward = Vector3(0.0, 0.0, -1.0)
		right   = Vector3(1.0, 0.0,  0.0)

	# ---- Wish direction + player state flags ---------------------------------
	var wish_dir = Vector3.ZERO
	if ai_controlled:
		# AI injects a world-space direction directly each frame.
		wish_dir       = ai_wish_dir
		p.is_crouching = ai_crouching
		p.is_sprinting = false
		p.is_aiming    = false
	else:
		# Human: keyboard + D-pad + left stick
		if Input.is_key_pressed(KEY_W) or Input.is_key_pressed(KEY_UP):    wish_dir += forward
		if Input.is_key_pressed(KEY_S) or Input.is_key_pressed(KEY_DOWN):  wish_dir -= forward
		if Input.is_key_pressed(KEY_A) or Input.is_key_pressed(KEY_LEFT):  wish_dir -= right
		if Input.is_key_pressed(KEY_D) or Input.is_key_pressed(KEY_RIGHT): wish_dir += right
		# D-pad is reserved entirely for lean/peek (left/right = corner lean,
		# up = window peek).  All movement comes from the left stick or WASD.
		var lx = Input.get_joy_axis(0, JOY_AXIS_LEFT_X)
		var ly = Input.get_joy_axis(0, JOY_AXIS_LEFT_Y)
		if absf(lx) < JOY_DEAD: lx = 0.0
		if absf(ly) < JOY_DEAD: ly = 0.0
		wish_dir += right * lx - forward * ly
		# Clamp to unit length (diagonal or stick+keys can exceed 1)
		if wish_dir.length_squared() > 1.0:
			wish_dir = wish_dir.normalized()

		# Player state flags
		p.is_crouching = Input.is_key_pressed(KEY_Q) \
			or Input.is_joy_button_pressed(0, JOY_BUTTON_LEFT_SHOULDER)
		if p.is_crouching:
			_joy_sprint = false
		p.is_sprinting = (Input.is_key_pressed(KEY_SHIFT) or _joy_sprint) \
			and not p.is_crouching

		# Aim-down-sights: LT axis or right mouse button (FP only)
		var lt = Input.get_joy_axis(0, JOY_AXIS_TRIGGER_LEFT)
		p.is_aiming = tactical_mode and \
			(lt > 0.4 or Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT))

	# ---- Look (FP): mouse + right stick, with momentum + aim assist ----------
	if tactical_mode and not ai_controlled:
		var rx = Input.get_joy_axis(0, JOY_AXIS_RIGHT_X)
		var ry = Input.get_joy_axis(0, JOY_AXIS_RIGHT_Y)
		if absf(rx) < JOY_DEAD: rx = 0.0
		if absf(ry) < JOY_DEAD: ry = 0.0

		# Raw input this frame (radians): accumulated mouse + controller stick
		var raw    = _mouse_acc + Vector2(-rx * JOY_LOOK_YAW, -ry * JOY_LOOK_PITCH) * delta
		_mouse_acc = Vector2.ZERO

		# Momentum: blend toward raw input each frame
		# LOOK_MOMENTUM=0 → instant response, LOOK_MOMENTUM=0.35 → gentle inertia
		_look_vel = _look_vel.lerp(raw, 1.0 - LOOK_MOMENTUM)

		# Soft aim assist — only while ADS, pulls crosshair toward nearest patrol
		if p.is_aiming:
			_look_vel += _aim_assist_delta(delta)

		# Apply
		_yaw   += _look_vel.x
		_pitch  = clampf(_pitch + _look_vel.y, -PI / 2.4, PI / 2.4)
		rotation.y         = _yaw
		_camera.rotation.x = _pitch

		# Recoil settle — exponentially returns aim to natural position after each shot
		if _recoil.length_squared() > 0.00001:
			var recover         = _recoil * (1.0 - exp(-RECOIL_RECOVER * delta))
			_pitch             -= recover.y
			_yaw               -= recover.x
			_recoil            -= recover
			_pitch              = clampf(_pitch, -PI / 2.4, PI / 2.4)
			rotation.y          = _yaw
			_camera.rotation.x  = _pitch
	elif not ai_controlled:
		_mouse_acc = Vector2.ZERO   # discard any stray mouse events in strategic mode

	# ---- Speed ---------------------------------------------------------------
	var speed = p.move_speed()
	if p.is_crouching: speed *= 0.42
	if p.is_aiming:    speed *= weapon_ads_speed_mult

	# ---- Inertia: accelerate/decelerate toward target velocity ---------------
	var cur_xz    = Vector3(velocity.x, 0.0, velocity.z)
	var target_xz = wish_dir * speed
	var accel_rate: float

	if wish_dir.length_squared() < 0.001:
		# No input — brake to a stop
		accel_rate = DECEL_SPRINT if p.is_sprinting else DECEL
	else:
		# Check alignment between current velocity and desired direction.
		# If they oppose each other the player is changing direction — brake first
		# so movement feels grounded rather than slippery.
		var cur_flat  = Vector2(cur_xz.x, cur_xz.z)
		var wish_flat = Vector2(wish_dir.x, wish_dir.z)
		var dir_dot   = cur_flat.normalized().dot(wish_flat) \
						if cur_flat.length_squared() > 0.04 else 1.0
		if dir_dot < 0.3:
			# Opposing or strongly perpendicular — plant feet and brake
			accel_rate = DECEL_SPRINT if p.is_sprinting else DECEL
		else:
			# Broadly same direction — normal gradual acceleration
			accel_rate = ACCEL

	cur_xz     = cur_xz.move_toward(target_xz, accel_rate * delta)
	velocity.x = cur_xz.x
	velocity.z = cur_xz.z

	# Wall hug + lean + window peek (all must run before move_and_slide)
	if not ai_controlled:
		_update_wall_hug(p, delta)
		_update_corner_lean(p, delta)
		_update_window_peek(p, delta)

	move_and_slide()
	GameWorld.player_body_3d_y = global_position.y   # keep 3D height fresh for LOS + guard nav
	GameWorld.player_floor     = GameWorld.floor_index_at_y(global_position.y)

	# Actual horizontal speed after collision response
	var horiz_speed = Vector2(velocity.x, velocity.z).length()

	# ---- Body rotation (strategic: face wish direction, rate drops with speed)
	if not tactical_mode and wish_dir.length_squared() > 0.001:
		var target_yaw = atan2(-wish_dir.x, -wish_dir.z)
		var max_spd    = Constants.PLAYER_MOVE_SPEED * (1.6 if p.is_sprinting else 1.0)
		var spd_frac   = clampf(horiz_speed / maxf(max_spd, 0.1), 0.0, 1.0)
		# Interpolate turn rate: fast at rest → sluggish at full sprint
		var turn_rate  = lerpf(TURN_STILL, TURN_SPRINT, spd_frac)
		_yaw       = lerp_angle(_yaw, target_yaw, delta * turn_rate)
		rotation.y = _yaw

	# ---- Grid sync -----------------------------------------------------------
	var ts = Constants.TILE_SIZE
	var gx = clampi(int(position.x / ts), 0, Constants.GRID_W - 1)
	var gy = clampi(int(position.z / ts), 0, Constants.GRID_H - 1)
	if gx != p.x or gy != p.y:
		p.x = gx
		p.y = gy
		grid_moved.emit(gx, gy)

	# ---- Cover scan (throttled — every 3 frames) --------------------------------
	_cover_tick += 1
	if _cover_tick >= 3:
		_cover_tick = 0
		_scan_cover()

	# ---- Camera effects -------------------------------------------------------
	_update_camera(p, delta, horiz_speed, wish_dir)

# ---- Camera effects ----------------------------------------------------------

func _update_camera(p: PlayerState, delta: float,
		horiz_speed: float, wish_dir: Vector3) -> void:

	var max_spd = Constants.PLAYER_MOVE_SPEED * (1.6 if p.is_sprinting else 1.0)

	# --- Footstep bob (FP only) ---
	if tactical_mode and horiz_speed > 0.5:
		var spd_frac = clampf(horiz_speed / max_spd, 0.0, 1.0)
		var freq     = lerpf(BOB_WALK_HZ, BOB_RUN_HZ, spd_frac)
		_bob_t      += freq * TAU * delta
		_bob_y       = sin(_bob_t)         * BOB_AMP * spd_frac
		_bob_x       = sin(_bob_t * 0.5)   * BOB_AMP * 0.35 * spd_frac
	else:
		# Settle back to neutral
		_bob_y = lerpf(_bob_y, 0.0, delta * 12.0)
		_bob_x = lerpf(_bob_x, 0.0, delta * 12.0)
		if absf(_bob_y) < 0.0005:
			_bob_t = 0.0   # reset phase so next footstep starts cleanly

	# Camera height: crouch lerp + bob; window peek overrides to standing height to clear sill
	_cam_height_target = EYE_HEIGHT if _window_peek \
		else (CROUCH_EYE_HEIGHT if p.is_crouching else EYE_HEIGHT)
	_camera.position.y = lerpf(_camera.position.y,
		_cam_height_target + _bob_y, delta * 14.0)
	# X: wall-hug micro-lean + corner peek shift
	_camera.position.x = lerpf(_camera.position.x, _bob_x + _hug_cam_x + _corner_cam_x, delta * 10.0)
	# Z: window peek shifts camera 35 cm forward so it clears the sill geometry
	_camera.position.z = lerpf(_camera.position.z, _window_cam_z, delta * WINDOW_PEEK_SPEED)

	# --- Strafe lean (FP only) ---
	if tactical_mode:
		var right_2d    = Vector2(cos(_yaw), -sin(_yaw))
		var vel_2d      = Vector2(velocity.x, velocity.z)
		var strafe_frac = 0.0
		if vel_2d.length_squared() > 0.05:
			strafe_frac = clampf(
				vel_2d.dot(right_2d) / maxf(vel_2d.length(), 0.01),
				-1.0, 1.0)
			strafe_frac *= clampf(horiz_speed / Constants.PLAYER_MOVE_SPEED, 0.0, 1.0)
		_camera.rotation.z = lerpf(_camera.rotation.z,
			-strafe_frac * 0.038, delta * 7.0)
	else:
		_camera.rotation.z = lerpf(_camera.rotation.z, 0.0, delta * 8.0)

	# --- ADS FOV ---
	var target_fov = ADS_FOV if p.is_aiming else NORMAL_FOV
	_camera.fov    = lerpf(_camera.fov, target_fov, delta * 12.0)

	# --- Damage shake (trauma) ---
	# Applied additively on top of pitch/lean; reset next frame when _pitch is reapplied.
	if _trauma > 0.0:
		_trauma  = maxf(0.0, _trauma - TRAUMA_DECAY * delta)
		var sh   = _trauma * _trauma * SHAKE_AMP   # square for punchier onset
		_shake_t += delta * 58.0
		_camera.rotation.x += sin(_shake_t * 1.30) * sh
		_camera.rotation.z += sin(_shake_t * 0.97) * sh * 0.55

# ---- Wall hug ---------------------------------------------------------------
#
# Whenever any wall is nearby (wall_n != zero), the camera leans slightly toward
# the open side — no crouch or cover state needed.  The amount is derived by
# projecting the wall normal onto the player's right axis.
#
# A separate auto-snap still sets the is_in_cover flag (used by AI/game-logic),
# which fires automatically when crouching near a wall and clears on stand-up.
# The camera lean is independent of that flag.

func _update_wall_hug(p: PlayerState, delta: float) -> void:
	_cover_entry_cooldown = maxf(0.0, _cover_entry_cooldown - delta)

	var wall_n: Vector3 = GameWorld.player_cover_normal
	var cs:     float   = GameWorld.player_cover_score

	# ── Auto-exit cover ───────────────────────────────────────────────────────
	# Exit when the player stands up OR steps away from all walls.
	# This is the only code that clears is_in_cover; without it the flag sticks forever.
	if p.is_in_cover and (not p.is_crouching or wall_n == Vector3.ZERO):
		p.is_in_cover = false

	# Detect the exit that just happened (stand-up or walk-away) and impose cooldown
	# so the player can deliberately step between positions without immediately re-snapping.
	if _was_in_cover and not p.is_in_cover:
		_cover_entry_cooldown = 1.5

	# ── Auto cover snap ───────────────────────────────────────────────────────
	# Fire whenever any wall is detected while crouching — the cover score colours
	# the HUD but should not gate entry (score is only 0.18 with no active threats).
	var just_entered := false
	if not p.is_in_cover \
			and p.is_crouching \
			and not p.is_sprinting \
			and wall_n != Vector3.ZERO \
			and _cover_entry_cooldown <= 0.0:
		p.is_in_cover = true
		# Derive cover_wall_pos: step 1.2 m toward wall, convert to tile coord
		var ts: float    = Constants.TILE_SIZE
		var into: Vector3 = -wall_n
		var wx: int = clampi(roundi((global_position.x + into.x * 1.2) / ts),
			0, Constants.GRID_W - 1)
		var wz: int = clampi(roundi((global_position.z + into.z * 1.2) / ts),
			0, Constants.GRID_H - 1)
		p.cover_wall_pos = Vector2i(wx, wz)
		just_entered = true

	# ── Snap nudge (fires once on entry) ─────────────────────────────────────
	# Adds a brief velocity push toward the wall so the body presses flush.
	# move_and_slide() stops it at the surface — no tunnelling.
	if just_entered and wall_n != Vector3.ZERO:
		var into: Vector3 = -wall_n
		velocity += Vector3(into.x, 0.0, into.z) * 2.5

	# ── Camera lean ──────────────────────────────────────────────────────────
	# Whenever a wall is nearby, lean the camera slightly toward the open side.
	# No cover state or crouch required — just proximity to a wall.
	if wall_n != Vector3.ZERO and tactical_mode:
		var body_right: Vector3 = Vector3(cos(_yaw), 0.0, -sin(_yaw))
		var target_lean: float  = wall_n.dot(body_right) * 0.10
		_hug_cam_x = lerpf(_hug_cam_x, target_lean, delta * 12.0)
	else:
		_hug_cam_x = lerpf(_hug_cam_x, 0.0, delta * 10.0)

	_was_in_cover = p.is_in_cover

# ---- Corner lean (FP only) ---------------------------------------------------
#
# Hold E / D-pad-right to peek right, Z / D-pad-left to peek left.
# No prerequisites: works standing, crouching, no guard alertness needed.
# Only requirement: tactical FP mode + open corner detected in that direction.
#
# D-pad left/right is the controller binding because it is free in FP mode
# (movement is on the left stick there) and has no conflicts with Main.gd's
# tactical actions (throw-rock stays on R1, face buttons stay on ABXY).
#
# Corner availability is refreshed by _scan_cover() every 3 frames via two
# short rays probing from the would-be lean positions toward the nearest wall.
# A miss = wall ends there = lean permitted.  A hit = wall continues = blocked.
#
# _corner_cam_x is summed with _hug_cam_x in _update_camera so the subtle
# wall-proximity lean and the wider corner peek compose without coupling.

func _update_corner_lean(_p: PlayerState, delta: float) -> void:
	# Lean is purely proximity-based: no cover state, no crouch, no guard alertness.
	# Just: corner detected in that direction + button held = camera peeks around it.
	if not tactical_mode:
		_lean_dir     = 0
		_corner_cam_x = lerpf(_corner_cam_x, 0.0, delta * LEAN_SPEED)
		GameWorld.player_lean_dir      = 0
		GameWorld.player_lean_corner_l = false
		GameWorld.player_lean_corner_r = false
		return

	# Keyboard: E = lean right, Z = lean left
	# Controller: D-pad right = lean right, D-pad left = lean left
	# (D-pad left/right are free in FP mode — left stick handles movement there)
	var want_lean: int = 0
	if Input.is_key_pressed(KEY_E) \
			or Input.is_joy_button_pressed(0, JOY_BUTTON_DPAD_RIGHT):
		want_lean = 1
	elif Input.is_key_pressed(KEY_Z) \
			or Input.is_joy_button_pressed(0, JOY_BUTTON_DPAD_LEFT):
		want_lean = -1

	# Only gate on geometry — is there actually open space in that direction?
	if want_lean ==  1 and not _lean_corner_r: want_lean = 0
	if want_lean == -1 and not _lean_corner_l: want_lean = 0

	_lean_dir = want_lean
	_corner_cam_x = lerpf(_corner_cam_x, float(_lean_dir) * LEAN_DIST, delta * LEAN_SPEED)

	# Publish state for HUD + fire system
	GameWorld.player_lean_dir      = _lean_dir
	GameWorld.player_lean_corner_l = _lean_corner_l
	GameWorld.player_lean_corner_r = _lean_corner_r

# ---- Cover scan -------------------------------------------------------------
#
# Casts 8 horizontal rays from the player's chest outward to detect nearby solid
# walls.  For each wall hit, scores how well it would block the line from the
# player to each active threat.  Writes a 0–1 quality score and the best wall
# normal to GameWorld so the HUD can show meaningful cover feedback.
#
# Rays start just outside the player capsule (0.42 m) to avoid self-intersection
# without needing to exclude the player's own RID, and extend to 1.1 m so only
# walls the player is actually hugging register as cover.

func _scan_cover() -> void:
	if not is_inside_tree() or GameWorld.world.is_empty():
		return

	var space := get_world_3d().direct_space_state
	var origin := global_position + Vector3(0.0, 0.72, 0.0)   # chest height
	const INNER: float = 0.42   # clear the capsule radius
	const OUTER: float = 1.10   # wall must be within ~1.1 m to count

	# Eight horizontal scan directions: cardinal + diagonal
	var dirs: Array[Vector3] = [
		Vector3( 1,  0,  0), Vector3(-1,  0,  0),
		Vector3( 0,  0,  1), Vector3( 0,  0, -1),
		Vector3( 1,  0,  1).normalized(), Vector3( 1,  0, -1).normalized(),
		Vector3(-1,  0,  1).normalized(), Vector3(-1,  0, -1).normalized(),
	]

	# Collect normals of walls found within scan range
	var wall_normals: Array[Vector3] = []
	var best_normal: Vector3         = Vector3.ZERO

	for d in dirs:
		var q := PhysicsRayQueryParameters3D.create(
			origin + d * INNER,
			origin + d * OUTER)
		q.collision_mask = 1   # static geometry only; ignores guard areas (layer 2)
		var hit := space.intersect_ray(q)
		if not hit.is_empty():
			wall_normals.append(hit["normal"] as Vector3)

	if wall_normals.is_empty():
		GameWorld.player_cover_score  = 0.0
		GameWorld.player_cover_normal = Vector3.ZERO
		_lean_corner_l = false
		_lean_corner_r = false
		return

	# Score cover quality against every living, alert-enough guard.
	# For each guard we find the wall that most directly blocks the path to them.
	# protection = max(0, -dot(wall_normal, to_guard))
	#   → 1.0 when the wall faces directly toward the guard (ideal cover)
	#   → 0.0 when the wall is perpendicular to the threat direction
	var pm   := GameWorld.patrol_manager_3d
	var ts   := Constants.TILE_SIZE
	var total_score:  float = 0.0
	var total_weight: float = 0.0
	var best_prot:    float = 0.0

	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive() or p.suspicion < 0.05:
			continue

		var guard_pos: Vector3
		if pm != null:
			var vis := pm.call("get_visual", p.id) as Node3D
			guard_pos = vis.global_position if vis != null \
				else Vector3(p.x * ts + ts * 0.5, 0.75, p.y * ts + ts * 0.5)
		else:
			guard_pos = Vector3(p.x * ts + ts * 0.5, 0.75, p.y * ts + ts * 0.5)

		var to_guard := (guard_pos - global_position).normalized()

		var guard_best: float = 0.0
		var guard_best_n: Vector3 = Vector3.ZERO
		for n in wall_normals:
			var prot: float = maxf(0.0, -(n as Vector3).dot(to_guard))
			if prot > guard_best:
				guard_best   = prot
				guard_best_n = n

		# Weight by threat level: hunting guards matter most
		var weight: float = p.suspicion
		match p.alert_state:
			"hunting":         weight *= 2.0
			"sweeping":        weight *= 1.3
			"cautious_return": weight *= 0.8

		total_score  += guard_best * weight
		total_weight += weight

		if guard_best > best_prot:
			best_prot   = guard_best
			best_normal = guard_best_n

	if total_weight > 0.001:
		GameWorld.player_cover_score  = clampf(total_score / total_weight, 0.0, 1.0)
		GameWorld.player_cover_normal = best_normal
	else:
		# No active threats: walls present but nothing to hide from.
		# Show a low "potential cover" score so the player knows cover is nearby.
		GameWorld.player_cover_score  = 0.18
		GameWorld.player_cover_normal = wall_normals[0] if not wall_normals.is_empty() else Vector3.ZERO

	# ── Corner detection for lean ──────────────────────────────────────────────
	# From the would-be lean position (±LEAN_DIST sideways), cast a short ray
	# in the into-wall direction.  A miss means the wall ends there — corner open.
	#
	# Alignment gate: only probe when the player is roughly facing along the wall
	# (|wall_n · body_right| < 0.6).  When the wall is to the player's direct
	# left or right the probe start would end up inside the wall geometry, so we
	# disable lean in that orientation instead.
	var scan_n: Vector3 = best_normal if best_normal != Vector3.ZERO else wall_normals[0]
	var body_right: Vector3 = Vector3(cos(_yaw), 0.0, -sin(_yaw))
	if absf(scan_n.dot(body_right)) < 0.6:
		var into_wall: Vector3 = -scan_n
		const LEAN_PROBE_STEP:  float = 0.55
		const LEAN_PROBE_DEPTH: float = 0.80
		var q_lr := PhysicsRayQueryParameters3D.create(
			origin + body_right * LEAN_PROBE_STEP,
			origin + body_right * LEAN_PROBE_STEP + into_wall * LEAN_PROBE_DEPTH)
		q_lr.collision_mask = 1
		_lean_corner_r = space.intersect_ray(q_lr).is_empty()
		var q_ll := PhysicsRayQueryParameters3D.create(
			origin - body_right * LEAN_PROBE_STEP,
			origin - body_right * LEAN_PROBE_STEP + into_wall * LEAN_PROBE_DEPTH)
		q_ll.collision_mask = 1
		_lean_corner_l = space.intersect_ray(q_ll).is_empty()
	else:
		_lean_corner_l = false
		_lean_corner_r = false

	# ── Window / sill peek detection ───────────────────────────────────────────
	# Fixed two-height probes failed when the player stood at full floor height
	# because both rays ended up inside the window opening (both missed → no
	# detection).  The fix: sweep 7 heights from body-centre to +1.20 m in
	# 0.20 m steps and look for any adjacent pair where the lower ray hits
	# (solid wall / sill) and the upper ray misses (open gap).  This catches
	# windows at any position within that vertical range regardless of which
	# floor the player is on.
	var fwd_h: Vector3 = Vector3(-sin(_yaw), 0.0, -cos(_yaw))
	const WIN_DIST:   float = 1.20
	const WIN_STEP:   float = 0.20
	const WIN_LEVELS: int   = 7       # heights: 0.0, 0.20, 0.40, 0.60, 0.80, 1.00, 1.20
	_window_ahead = false
	var prev_hit: bool = false
	for i in range(WIN_LEVELS):
		var h: float = float(i) * WIN_STEP
		var q_w := PhysicsRayQueryParameters3D.create(
			global_position + Vector3(0.0, h, 0.0),
			global_position + Vector3(0.0, h, 0.0) + fwd_h * WIN_DIST)
		q_w.collision_mask = 1
		var cur_hit: bool = not space.intersect_ray(q_w).is_empty()
		if i > 0 and prev_hit and not cur_hit:
			_window_ahead = true
			break
		prev_hit = cur_hit
	GameWorld.player_window_ahead = _window_ahead

# ---- Window peek ------------------------------------------------------------
#
# Holding R (keyboard) or D-pad-up (controller) while a sill/window opening
# is detected in the forward direction shifts the camera 35 cm forward and
# raises it to standing eye height, clearing the sill geometry so the player
# can see into the space beyond.  The body never moves.
#
# D-pad-up normally contributes to forward wish_dir; it is suppressed when
# _window_ahead is true so the gesture is unambiguous (the physics body is
# already blocked by the sill and can't advance anyway).

func _update_window_peek(_p: PlayerState, delta: float) -> void:
	if not tactical_mode:
		_window_peek  = false
		_window_cam_z = lerpf(_window_cam_z, 0.0, delta * WINDOW_PEEK_SPEED)
		return

	_window_peek = _window_ahead and \
		(Input.is_key_pressed(KEY_R) or \
		 Input.is_joy_button_pressed(0, JOY_BUTTON_DPAD_UP))

	_window_cam_z = lerpf(_window_cam_z,
		WINDOW_PEEK_Z if _window_peek else 0.0,
		delta * WINDOW_PEEK_SPEED)

# ---- Aim assist (ADS only) --------------------------------------------------
#
# Two-cone sticky system:
#   Acquire cone (narrow):  pick up any new target that enters the crosshair.
#   Retain cone  (wide):    keep pulling toward the locked target even when the
#                           crosshair drifts.  A short grace timer lets the lock
#                           survive brief obstructions.
#
# Target positions are read from the actual PatrolVisual node so floor height
# is always correct (no more hardcoded y=0.9 that breaks on upper storeys).

func _aim_assist_delta(delta: float) -> Vector2:
	if _camera == null:
		return Vector2.ZERO

	_aim_lock_t = maxf(0.0, _aim_lock_t - delta)

	# Clear stale lock (target died or grace ran out)
	if _aim_lock_id >= 0:
		var lock_alive := false
		for p_obj in GameWorld.patrols:
			if (p_obj as PatrolAgent).id == _aim_lock_id and (p_obj as PatrolAgent).is_alive():
				lock_alive = true
				break
		if not lock_alive:
			_aim_lock_id = -1
			_aim_lock_t  = 0.0

	var cam_basis := _camera.global_transform.basis
	var cam_pos   := _camera.global_position
	var pm        := GameWorld.patrol_manager_3d

	var best_id:     int     = -1
	var best_angle:  float   = INF
	var best_offset: Vector2 = Vector2.ZERO

	for p_obj in GameWorld.patrols:
		var patrol := p_obj as PatrolAgent
		if not patrol.is_alive():
			continue

		# True 3D body position from the live visual node; falls back to tile
		# estimate only when the visual isn't spawned yet (e.g. first frame).
		var target_pos: Vector3
		if pm != null:
			var vis := pm.call("get_visual", patrol.id) as Node3D
			target_pos = vis.global_position if vis != null \
				else Vector3(patrol.x * Constants.TILE_SIZE + Constants.TILE_SIZE * 0.5,
							 0.75,
							 patrol.y * Constants.TILE_SIZE + Constants.TILE_SIZE * 0.5)
		else:
			var ts: float = Constants.TILE_SIZE
			target_pos = Vector3(patrol.x * ts + ts * 0.5, 0.75, patrol.y * ts + ts * 0.5)

		var to_target := (target_pos - cam_pos).normalized()
		var local_dir := cam_basis.inverse() * to_target
		if local_dir.z >= 0.0:
			continue   # behind camera

		# Angular offset of this target from crosshair centre
		var h: float = atan2( local_dir.x, -local_dir.z)   # + = target right
		var v: float = atan2( local_dir.y, -local_dir.z)   # + = target above
		var angle: float = sqrt(h * h + v * v)

		# Currently locked target gets the wider retain cone (+ grace period).
		# Any other target only qualifies via the narrow acquire cone.
		var cone: float = AIM_ASSIST_CONE_RET \
			if (patrol.id == _aim_lock_id and _aim_lock_t > 0.0) \
			else AIM_ASSIST_CONE_ACQ

		if angle >= cone:
			continue

		if angle < best_angle:
			best_angle  = angle
			best_id     = patrol.id
			# Pull strength fades quadratically toward the cone edge so the
			# assist feels like a gentle magnet rather than a snap.
			var frac: float = 1.0 - clampf(angle / cone, 0.0, 1.0)
			# Sign convention: _yaw += look_vel.x, _pitch += look_vel.y
			# Turn right  (h > 0) → need negative x contribution
			# Look up     (v > 0) → need positive y contribution
			best_offset = Vector2(-h, v) * (frac * frac)

	if best_id >= 0:
		_aim_lock_id = best_id
		_aim_lock_t  = AIM_ASSIST_LOCK_GRACE   # refresh grace every frame we see the target
		return best_offset * AIM_ASSIST_STR * delta

	# No target in either cone — let grace tick down; clear lock when it expires
	if _aim_lock_t <= 0.0:
		_aim_lock_id = -1
	return Vector2.ZERO

# ---- Mouse look (tactical only) ---------------------------------------------

func _unhandled_input(event: InputEvent) -> void:
	# L3 — toggle sprint
	if event is InputEventJoypadButton:
		var jbe = event as InputEventJoypadButton
		if jbe.button_index == JOY_BUTTON_LEFT_STICK and jbe.pressed:
			_joy_sprint = not _joy_sprint
			return

	if not tactical_mode:
		return
	if event is InputEventMouseMotion:
		# Accumulate raw delta — applied with momentum in _physics_process
		var rel = (event as InputEventMouseMotion).relative
		_mouse_acc += Vector2(-rel.x, -rel.y) * MOUSE_SENSITIVITY
