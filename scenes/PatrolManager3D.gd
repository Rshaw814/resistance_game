extends Node3D

var _visuals: Dictionary = {}  # patrol_id (int) -> PatrolVisual
var _show_paths: bool = false

func _ready() -> void:
	GameWorld.patrol_manager_3d = self   # expose to aim assist and other systems
	GameWorld.world_generated.connect(_rebuild)
	SimulationRunner.post_tick.connect(_on_tick)
	set_process_unhandled_key_input(true)
	if not GameWorld.world.is_empty():
		_rebuild()

func _unhandled_key_input(event: InputEvent) -> void:
	if not (event is InputEventKey) or not event.pressed or event.echo:
		return
	var key = (event as InputEventKey).keycode
	if key == KEY_B:
		_show_paths = not _show_paths
	elif key == KEY_L:
		_dump_los_debug()

func _dump_los_debug() -> void:
	var player = GameWorld.player
	if player == null:
		print("[LOS debug] No player found.")
		return
	var world = GameWorld.world
	print("\n[LOS debug] Player at (%d,%d) — checking all living guards" \
		% [player.x, player.y])
	var any_open = false
	for p_obj in GameWorld.patrols:
		var p = p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var open = LosSystem.debug_los(p.x, p.y, player.x, player.y, world, p.id)
		if open:
			any_open = true
	if not any_open:
		print("[LOS debug] All guards blocked — no guard has clear LOS to player right now.")
	print("[LOS debug] Done.\n")

func get_visual(pid: int) -> Node3D:
	return _visuals.get(pid, null)

func _rebuild() -> void:
	for v in _visuals.values():
		(v as Node3D).queue_free()
	_visuals.clear()

	for p_obj in GameWorld.patrols:
		var agent = p_obj as PatrolAgent
		_spawn_visual(agent)

func _spawn_visual(agent: PatrolAgent) -> void:
	var vis = load("res://scenes/PatrolVisual.gd").new()
	add_child(vis)
	vis.setup(agent)
	_visuals[agent.id] = vis

func _on_tick(_tick: int) -> void:
	# Update existing visuals
	for p_obj in GameWorld.patrols:
		var agent = p_obj as PatrolAgent
		if _visuals.has(agent.id):
			var vis = _visuals[agent.id] as Node3D
			vis.call("update", agent)
			vis.call("update_debug", _show_paths, agent)
		else:
			_spawn_visual(agent)  # reinforcement arrived

	# Hide visuals for patrols that no longer exist
	var live_ids: Dictionary = {}
	for p_obj in GameWorld.patrols:
		live_ids[(p_obj as PatrolAgent).id] = true
	for pid in _visuals.keys():
		if not live_ids.has(pid):
			(_visuals[pid] as Node3D).visible = false
