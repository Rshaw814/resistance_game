class_name OperativeBody3D
extends CharacterBody3D

## Lightweight AI physics body for resistance operatives that are not the main
## player character.  Created programmatically by ResistanceMissionAIController.
##
## Differences from Player3D:
##  - No camera, no keyboard/mouse input
##  - Driven entirely by ai_wish_dir (written by the controller each frame)
##  - Emits grid_moved(gx, gy) when the body crosses a tile boundary so the
##    agent can read its grid position back via agent_state.x / agent_state.y
##  - Colour coded by operative_id for visual identification

signal grid_moved(gx: int, gy: int)

## Must be set BEFORE _ready() (or before add_child) so the mesh colour is
## applied from the first frame.
var operative_id: int = 0

## Written by ResistanceMissionAIController._process() each frame.
var ai_wish_dir:  Vector3 = Vector3.ZERO
var ai_crouching: bool    = false

# Operative colours — index = operative_id % COLORS.size()
const COLORS: Array = [
	Color(0.10, 0.95, 0.30),   # bright green  (op 0 — matches legacy AI marker)
	Color(0.15, 0.55, 1.00),   # sky blue       (op 1)
	Color(1.00, 0.88, 0.08),   # gold           (op 2)
	Color(1.00, 0.40, 0.12),   # orange         (op 3)
]

const MOVE_SPEED:   float = 5.5
const CROUCH_SPEED: float = 2.5
const GRAVITY:      float = 20.0
const JUMP_SPEED:   float = 7.5    # auto-hop to clear low obstacles / stair lips

var _grid_x:   int             = -999
var _grid_y:   int             = -999

func _ready() -> void:
	_build_visuals()

func _build_visuals() -> void:
	var col: Color = COLORS[operative_id % COLORS.size()]

	# Unshaded emissive material so the operative is clearly visible.
	var mat := StandardMaterial3D.new()
	mat.albedo_color              = col
	mat.shading_mode              = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.emission_enabled          = true
	mat.emission                  = col * 0.55
	mat.emission_energy_multiplier = 1.4

	# Humanoid body — offset so the body centre (y=0) sits 0.75 m above feet.
	var body          := SoldierBodyBuilder.build(mat)
	body.position     = Vector3(0.0, 0.75, 0.0)
	add_child(body)

	# Collision shape required by move_and_slide().
	var shape         := CapsuleShape3D.new()
	shape.radius      = 0.24
	shape.height      = 1.50
	var col_shape     := CollisionShape3D.new()
	col_shape.shape   = shape
	col_shape.position = Vector3(0.0, 0.75, 0.0)
	add_child(col_shape)

func _physics_process(delta: float) -> void:
	var wants_move: bool = Vector2(ai_wish_dir.x, ai_wish_dir.z).length_squared() > 0.001

	# Gravity — keep body grounded.
	if not is_on_floor():
		velocity.y -= GRAVITY * delta
	else:
		velocity.y = 0.0
		# Auto-jump — trying to move but blocked by a low obstacle / stair lip:
		# hop to clear it instead of stalling against the geometry.
		if wants_move and is_on_wall():
			velocity.y = JUMP_SPEED

	# Horizontal movement from wish direction (xz plane only).
	var speed: float = CROUCH_SPEED if ai_crouching else MOVE_SPEED
	var wish   := Vector3(ai_wish_dir.x, 0.0, ai_wish_dir.z)
	if wish.length_squared() > 0.001:
		wish = wish.normalized()
		velocity.x = wish.x * speed
		velocity.z = wish.z * speed
		# Face movement direction.
		var angle := atan2(wish.x, wish.z)
		rotation.y = lerp_angle(rotation.y, angle, 12.0 * delta)
	else:
		var decel := speed * 6.0 * delta
		velocity.x = move_toward(velocity.x, 0.0, decel)
		velocity.z = move_toward(velocity.z, 0.0, decel)

	move_and_slide()

	# Detect grid boundary crossings and notify the agent.
	var ts := Constants.TILE_SIZE
	var gx := clampi(int(global_position.x / ts), 0, Constants.GRID_W - 1)
	var gy := clampi(int(global_position.z / ts), 0, Constants.GRID_H - 1)
	if gx != _grid_x or gy != _grid_y:
		_grid_x = gx
		_grid_y = gy
		grid_moved.emit(gx, gy)
