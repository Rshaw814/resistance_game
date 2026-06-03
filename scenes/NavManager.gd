extends Node

# Owns the NavigationRegion3D and drives async baking whenever the world is (re)generated.
# World3D tags its StaticBody3D nodes with the "nav_source" group so the mesh
# geometry parser can find them via SOURCE_GEOMETRY_GROUPS_WITH_CHILDREN.

signal nav_baked

var _region: NavigationRegion3D

func _ready() -> void:
	_region = NavigationRegion3D.new()
	add_child(_region)

	var mesh = NavigationMesh.new()
	mesh.geometry_parsed_geometry_type  = NavigationMesh.PARSED_GEOMETRY_STATIC_COLLIDERS
	mesh.geometry_source_geometry_mode  = NavigationMesh.SOURCE_GEOMETRY_GROUPS_WITH_CHILDREN
	mesh.geometry_source_group_name     = "nav_source"
	mesh.agent_radius       = 0.40
	mesh.agent_height       = 1.8
	mesh.agent_max_climb    = 0.5    # clear the lip where a ramp meets a floor slab
	mesh.agent_max_slope    = 50.0   # comfortably above the 40° interior stair ramps
	mesh.cell_size          = 0.20   # finer voxels → thin ramps bake more reliably
	mesh.cell_height        = 0.18
	_region.navigation_mesh = mesh

	# Forgiving link-connection radius so the stair NavigationLink3D endpoints
	# attach to the navmesh even when they sit slightly off the baked surface
	# (e.g. near a stair hole or on an upper-floor slab edge).
	NavigationServer3D.map_set_link_connection_radius(_region.get_navigation_map(), 2.5)
	# Match the navigation map's cell size/height to the mesh to avoid the
	# "rasterization mismatch" warnings.
	NavigationServer3D.map_set_cell_size(_region.get_navigation_map(), mesh.cell_size)
	NavigationServer3D.map_set_cell_height(_region.get_navigation_map(), mesh.cell_height)

	GameWorld.world_generated.connect(_on_world_generated)
	if not GameWorld.world.is_empty():
		_do_bake()

func _on_world_generated() -> void:
	# Wait two frames so World3D's queue_free() children are fully purged
	# before we scan the tree for nav_source geometry.
	await get_tree().process_frame
	await get_tree().process_frame
	_do_bake()

func _do_bake() -> void:
	_region.bake_finished.connect(_on_bake_finished, CONNECT_ONE_SHOT)
	_region.bake_navigation_mesh(true)  # async (threaded)

func _on_bake_finished() -> void:
	nav_baked.emit()
