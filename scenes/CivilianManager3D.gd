extends Node3D

# Spawns and updates a CivilianVisual per civilian agent (mirrors PatrolManager3D).

var _visuals: Dictionary = {}   # civilian id -> CivilianVisual


func _ready() -> void:
	GameWorld.world_generated.connect(_rebuild)
	SimulationRunner.post_tick.connect(_on_tick)
	if not GameWorld.world.is_empty():
		_rebuild()


func _rebuild() -> void:
	for v in _visuals.values():
		(v as Node3D).queue_free()
	_visuals.clear()
	for c in GameWorld.civilians:
		_spawn(c)


func _spawn(c) -> void:
	var vis = load("res://scenes/CivilianVisual.gd").new()
	add_child(vis)
	vis.setup(c)
	_visuals[c.id] = vis


func _on_tick(_tick: int) -> void:
	for c in GameWorld.civilians:
		if _visuals.has(c.id):
			(_visuals[c.id] as Node3D).call("update", c)
		else:
			_spawn(c)
