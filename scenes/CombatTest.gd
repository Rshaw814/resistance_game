# File 1: res://scenes/CombatTest.gd

extends "res://scenes/Main.gd"

# Combat test bootstrap.
# Keeps the same procedural generation pipeline used by Main.gd / World3D.gd.
# This scene only moves the player into a useful combat-test start state,
# ensures a few nearby patrols exist, and starts in tactical mode.

@export var minimum_patrols: int = 3
@export var force_nearby_patrols: bool = true
@export var nearby_patrol_distance: int = 4

func _ready() -> void:
	super._ready()
	call_deferred("_start_combat_test")


func _start_combat_test() -> void:
	_prepare_player()
	_prepare_patrols()
	_rebuild_visual_world()
	_start_tactical_mode()
	GameWorld.log_event("Combat test loaded using procedural map generation.")
	GameWorld.log_event("Controls: LMB/F shoot, G grenade, H heal, Q crouch, Shift sprint, Esc exits first-person.")


func _prepare_player() -> void:
	if GameWorld.player == null:
		return

	var pos := _find_combat_test_start()
	GameWorld.player.x = pos.x
	GameWorld.player.y = pos.y
	GameWorld.player.hp = GameWorld.player.max_hp
	GameWorld.player.ammo = max(GameWorld.player.ammo, 60)
	GameWorld.player.grenades = max(GameWorld.player.grenades, 2)
	GameWorld.player.stamina = GameWorld.player.max_stamina
	GameWorld.player.combat = max(GameWorld.player.combat, 3)
	GameWorld.player.stealth = max(GameWorld.player.stealth, 2)

	if player_3d != null:
		player_3d.call_deferred("_snap_to_player")


func _find_combat_test_start() -> Vector2i:
	var preferred := ["urban", "suburban", "road", "rural"]

	for y in range(GameWorld.height):
		for x in range(GameWorld.width):
			var tile = GameWorld.world[y][x]
			if tile == null:
				continue
			if tile.terrain in preferred and tile.base_level == 0 and tile.control < 0.75:
				return Vector2i(x, y)

	return Vector2i(2, 2)


func _prepare_patrols() -> void:
	if not force_nearby_patrols:
		return
	if GameWorld.player == null:
		return

	while GameWorld.patrols.size() < minimum_patrols:
		var new_id := GameWorld.patrols.size() + 1
		var px := clampi(GameWorld.player.x + nearby_patrol_distance, 0, GameWorld.width - 1)
		var py := clampi(GameWorld.player.y, 0, GameWorld.height - 1)
		var patrol := PatrolAgent.new(new_id, px, py)
		patrol.hp = patrol.max_hp
		patrol.alert_state = "patrol"
		GameWorld.patrols.append(patrol)

	for i in range(min(minimum_patrols, GameWorld.patrols.size())):
		var patrol := GameWorld.patrols[i] as PatrolAgent
		if patrol == null:
			continue
		patrol.x = clampi(GameWorld.player.x + nearby_patrol_distance + i, 0, GameWorld.width - 1)
		patrol.y = clampi(GameWorld.player.y + i - 1, 0, GameWorld.height - 1)
		patrol.current_action     = "patrol"
		patrol._action_commitment = 0
		patrol.suspicion          = 0.0
		patrol.belief = BeliefState.new()   # fresh belief on reset


func _rebuild_visual_world() -> void:
	# Your actual project uses patrol_mgr from Main.gd, not patrol_manager_3d.
	if world_3d != null:
		if world_3d.has_method("_rebuild"):
			world_3d.call_deferred("_rebuild")
		elif world_3d.has_method("build_world"):
			world_3d.call_deferred("build_world")

	if patrol_mgr != null:
		if patrol_mgr.has_method("_rebuild"):
			patrol_mgr.call_deferred("_rebuild")


func _start_tactical_mode() -> void:
	SimulationRunner.unpause()
	_set_tactical(true)
