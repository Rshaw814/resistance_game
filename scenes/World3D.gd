extends Node3D

const TS: float = Constants.TILE_SIZE

var _mats:       Dictionary = {}
var _roofs:      Array      = []  # [{node: MeshInstance3D, tiles: Array[Vector2i]}]
var _intel_item: MeshInstance3D = null
var _street_lights: Array   = []  # [{light: OmniLight3D, mat: StandardMaterial3D}]
var _lights_on:  bool       = false
# Interior building lights — many citywide, so only those near the player stay
# energised (the rest are zeroed). See _cull_interior_lights().
var _interior_lights: Array = []  # [{light: OmniLight3D, energy: float}]
# Tree instance transforms, accumulated during _make_tiles() and flushed into a
# few MultiMeshInstance3D nodes (one draw call each) instead of 2 MeshInstances
# per tree — forests/parks would otherwise spawn thousands of nodes.
var _tree_trunk_xf:    Array = []  # Array[Transform3D]
var _tree_foliage_l_xf: Array = [] # light foliage
var _tree_foliage_d_xf: Array = [] # dark foliage

# ---- Building geometry batching ---------------------------------------------
# Each building used to emit ~16 separate StaticBody3D + MeshInstance3D for its
# walls/slabs — citywide that's thousands of physics bodies and draw calls (the
# dominant perf cost). While a cluster renders we batch all wall/slab boxes into
# ONE StaticBody3D (many CollisionShape children) plus one merged MeshInstance3D
# per material. Visual-only boxes batch into the mesh but skip collision.
var _batch_active: bool = false
var _batch_st:     Dictionary = {}   # material -> SurfaceTool (merged visual mesh)
var _batch_shapes: Array      = []   # [{xf: Transform3D, size: Vector3}] solid collision

func _begin_batch() -> void:
	_batch_active = true
	_batch_st.clear()
	_batch_shapes.clear()

func _batch_box(xf: Transform3D, size: Vector3, mat: StandardMaterial3D, solid: bool) -> void:
	var st: SurfaceTool = _batch_st.get(mat)
	if st == null:
		st = SurfaceTool.new()
		st.begin(Mesh.PRIMITIVE_TRIANGLES)
		_batch_st[mat] = st
	var bm := BoxMesh.new()
	bm.size = size
	st.append_from(bm, 0, xf)
	if solid:
		_batch_shapes.append({"xf": xf, "size": size})

# Convenience for axis-aligned boxes (no rotation).
func _batch_add_box(pos: Vector3, size: Vector3, mat: StandardMaterial3D, solid: bool) -> void:
	_batch_box(Transform3D(Basis(), pos), size, mat, solid)

func _flush_batch() -> void:
	_batch_active = false
	# Merged visual meshes — one MeshInstance3D per material.
	for mat in _batch_st:
		var st: SurfaceTool = _batch_st[mat]
		var mesh := st.commit()
		mesh.surface_set_material(0, mat)
		var mi := MeshInstance3D.new()
		mi.mesh = mesh
		add_child(mi)
	# Single collision body holding every solid box's shape.
	if not _batch_shapes.is_empty():
		var body := StaticBody3D.new()
		body.add_to_group("nav_source")
		for s in _batch_shapes:
			var cs := CollisionShape3D.new()
			var bsh := BoxShape3D.new()
			bsh.size = s["size"]
			cs.shape = bsh
			cs.transform = s["xf"]
			body.add_child(cs)
		add_child(body)
	_batch_st.clear()
	_batch_shapes.clear()

# Set before rendering each building cluster or terrain tile so all leaf
# geometry functions (_make_wall_box, _make_slab_piece, _make_box) automatically
# sit at the correct world-space elevation without parameter threading.
#
# IMPORTANT: the y argument you pass to those leaf helpers is LOCAL (relative to
# the building pad). They add _terrain_y for you. NEVER pass `... + _terrain_y`
# into them or it gets counted twice and the geometry floats on sloped sites.
# Pieces added with add_child() directly (spire, beacon, decals) DO need to add
# _terrain_y manually. This is a shared mutable set/reset around each cluster in
# _make_tiles(); rendering is strictly sequential so nested renders must not
# stomp it.
var _terrain_y: float = 0.0

# Single source of truth for ground elevation. Corner height field, indexed
# [cy][cx] over (gw+1)×(gh+1) corners. Built ONCE per world in
# _compute_corner_heights(); the visual mesh, the physics body, and every
# object placement all read from it via _ground_y() so nothing can desync.
var _corner_h: Array = []   # Array[Array[float]]

# Above-ground structures whose footprint flattens the terrain into a level pad
# (terrain is graded, then the building sits on the graded surface). Props like
# trees and sandbags are NOT here — they conform to the natural ground instead.
const _STRUCTURE_TERRAINS: Dictionary = {
	"building": true, "wall": true, "armory": true, "barracks": true,
	"prison": true, "warehouse": true, "container": true, "fence": true,
	"watchtower": true, "silo": true, "radio_mast": true,
	"town_hall": true, "church": true, "police": true, "clinic": true,
	"bar": true,
}

# ---- Lifecycle ---------------------------------------------------------------

func _ready() -> void:
	_build_materials()
	GameWorld.world_3d = self   # expose to civilians/others for ground-height queries
	GameWorld.world_generated.connect(_rebuild)
	if not GameWorld.world.is_empty():
		_rebuild()


## Public: smoothed ground surface height (metres) at a tile centre — the same
## surface the rendered terrain mesh uses.  For agents that need to sit on it.
func ground_surface_y(gx: int, gy: int) -> float:
	return _ground_y(gx, gy)


## Public: continuous ground height at an arbitrary WORLD (x,z), bilinearly
## interpolated from the corner field — exactly the rendered mesh surface.  Use
## this for moving agents so they follow slopes smoothly instead of floating /
## sinking between tile centres.
func ground_surface_y_world(wx: float, wz: float) -> float:
	if _corner_h.is_empty():
		return 0.0
	var gw: int = GameWorld.width
	var gh: int = GameWorld.height
	var fx: float = clampf(wx / TS, 0.0, float(gw))
	var fz: float = clampf(wz / TS, 0.0, float(gh))
	var x0: int = int(floor(fx)); var z0: int = int(floor(fz))
	var x1: int = mini(x0 + 1, gw); var z1: int = mini(z0 + 1, gh)
	var tx: float = fx - x0; var tz: float = fz - z0
	var h00: float = (_corner_h[z0] as Array)[x0]
	var h10: float = (_corner_h[z0] as Array)[x1]
	var h01: float = (_corner_h[z1] as Array)[x0]
	var h11: float = (_corner_h[z1] as Array)[x1]
	return lerpf(lerpf(h00, h10, tx), lerpf(h01, h11, tx), tz)

func _rebuild() -> void:
	_roofs.clear()
	_intel_item = null
	_street_lights.clear()
	_interior_lights.clear()
	_tree_trunk_xf.clear()
	_tree_foliage_l_xf.clear()
	_tree_foliage_d_xf.clear()
	for child in get_children():
		child.queue_free()
	_compute_corner_heights()   # must run first — everything else reads it
	_make_ground()
	_make_terrain_mesh()
	_make_escape_zone()
	_make_tiles()
	_flush_trees()
	_make_street_lights()

var _light_cull_accum: float = 0.0

func _process(delta: float) -> void:
	if GameWorld.player == null:
		return

	# Re-cull street lights to the player a few times a second (cheap; follows
	# the player so the lit set moves with them at night).
	_light_cull_accum += delta
	if _light_cull_accum >= 0.4:
		_light_cull_accum = 0.0
		if _lights_on:
			_cull_lights()
		_cull_interior_lights()

	# Hide objective item once picked up / bomb planted
	if _intel_item != null and GameWorld.mission_state != "searching":
		_intel_item.visible = false

	if _roofs.is_empty():
		return
	var pt = Vector2i(GameWorld.player.x, GameWorld.player.y)
	for r in _roofs:
		r["node"].visible = not (pt in r["tiles"])

# ---- Terrain height field (single source of truth) ---------------------------

# Build the (gw+1)×(gh+1) corner height field in world metres.  Two passes:
#   1. Each corner = average of its up-to-4 surrounding tile heights (smoothing).
#   2. Pad pass — any corner touching a structure tile is lowered to the lowest
#      structure-tile height around it, grading a flat pad the building sits on.
func _compute_corner_heights() -> void:
	_corner_h = []
	var world = GameWorld.world
	if world.is_empty():
		return
	var gw: int = GameWorld.width
	var gh: int = GameWorld.height

	# Pass 1 — smoothed corner heights
	for cy in range(gh + 1):
		var row: Array = []
		for cx in range(gw + 1):
			var s: float = 0.0
			var n: int   = 0
			for dy in range(-1, 1):
				for dx in range(-1, 1):
					var tx: int = cx + dx; var ty: int = cy + dy
					if tx >= 0 and tx < gw and ty >= 0 and ty < gh:
						var t := world[ty][tx] as Tile
						if t != null:
							s += t.height * Constants.HILL_SCALE; n += 1
			row.append(s / float(maxi(n, 1)))
		_corner_h.append(row)

	# Pass 2 — flatten each connected structure footprint to ONE uniform pad
	# (the cluster maximum, so buildings perch on a platform rather than dig in).
	# Where a corner borders two clusters, take the LOWER pad so neither cluster
	# gets terrain poking above its floor.
	var pad_of := _compute_structure_pads(world, gw, gh)
	for cy in range(gh + 1):
		for cx in range(gw + 1):
			var pad: float = INF
			for dy in range(-1, 1):
				for dx in range(-1, 1):
					var tx: int = cx + dx; var ty: int = cy + dy
					if tx >= 0 and tx < gw and ty >= 0 and ty < gh:
						var p: float = (pad_of[ty] as Array)[tx]
						if p > -INF:
							pad = minf(pad, p)
			if pad < INF:
				(_corner_h[cy] as Array)[cx] = pad


# Per-tile pad height: every tile in a connected run of structure tiles shares
# the run's MAXIMUM ground height, so the footprint grades UP to one level and
# the building perches on a flat platform at or above grade (foundation/retaining
# wall on the downhill side) — never dug into the hill.
# Non-structure tiles get -INF (no pad).
func _compute_structure_pads(world: Array, gw: int, gh: int) -> Array:
	var pad_of: Array = []
	var visited: Array = []
	for y in range(gh):
		var prow: Array = []; var vrow: Array = []
		for x in range(gw):
			prow.append(-INF); vrow.append(false)
		pad_of.append(prow); visited.append(vrow)

	for y in range(gh):
		for x in range(gw):
			if visited[y][x]:
				continue
			var t := world[y][x] as Tile
			if t == null or not _STRUCTURE_TERRAINS.has(t.terrain):
				continue
			# Flood-fill this connected structure region (4-connectivity).
			var stack: Array = [Vector2i(x, y)]
			var cells: Array = []
			var max_h: float = -INF
			while not stack.is_empty():
				var p := stack.pop_back() as Vector2i
				if p.x < 0 or p.x >= gw or p.y < 0 or p.y >= gh:
					continue
				if visited[p.y][p.x]:
					continue
				var ct := world[p.y][p.x] as Tile
				if ct == null or not _STRUCTURE_TERRAINS.has(ct.terrain):
					continue
				visited[p.y][p.x] = true
				cells.append(p)
				max_h = maxf(max_h, ct.height * Constants.HILL_SCALE)
				stack.append(Vector2i(p.x + 1, p.y))
				stack.append(Vector2i(p.x - 1, p.y))
				stack.append(Vector2i(p.x, p.y + 1))
				stack.append(Vector2i(p.x, p.y - 1))
			for c_obj in cells:
				var c := c_obj as Vector2i
				(pad_of[c.y] as Array)[c.x] = max_h
	return pad_of


# Ground surface height (metres) at the CENTRE of tile (tx, ty) — the average of
# its four corner heights, exactly matching the rendered mesh surface there.
func _ground_y(tx: int, ty: int) -> float:
	if _corner_h.is_empty():
		var t := _tile_at(tx, ty)
		return (t.height * Constants.HILL_SCALE) if t != null else 0.0
	tx = clampi(tx, 0, GameWorld.width  - 1)
	ty = clampi(ty, 0, GameWorld.height - 1)
	var h00: float = (_corner_h[ty]     as Array)[tx]
	var h10: float = (_corner_h[ty]     as Array)[tx + 1]
	var h01: float = (_corner_h[ty + 1] as Array)[tx]
	var h11: float = (_corner_h[ty + 1] as Array)[tx + 1]
	return (h00 + h10 + h01 + h11) * 0.25


# ---- Ground ------------------------------------------------------------------

func _make_ground() -> void:
	var gw: int  = GameWorld.width
	var gh: int  = GameWorld.height
	var world    = GameWorld.world

	# HeightMapShape3D built from the SAME corner field as the visual mesh, so
	# the collision surface is identical to what's rendered (no sink-through).
	if not _corner_h.is_empty():
		var cw: int = gw + 1   # corner columns
		var cd: int = gh + 1   # corner rows
		var shape      := HeightMapShape3D.new()
		shape.map_width = cw
		shape.map_depth = cd
		var data := PackedFloat32Array()
		data.resize(cw * cd)
		for cy in range(cd):
			for cx in range(cw):
				data[cy * cw + cx] = (_corner_h[cy] as Array)[cx]
		shape.map_data = data

		var body   := StaticBody3D.new()
		var cshape := CollisionShape3D.new()
		cshape.shape = shape
		body.add_child(cshape)
		# HeightMapShape spans (cw-1)=gw units in X; scale to TS so 1 unit = 1 tile.
		body.scale    = Vector3(TS, 1.0, TS)
		# Centred at origin → shift so corner (0,0) lands at world (0,0).
		body.position = Vector3(float(gw) * TS * 0.5, 0.0, float(gh) * TS * 0.5)
		body.add_to_group("nav_source")
		add_child(body)
	else:
		# Fallback flat slab when world data isn't ready yet.
		var body   := StaticBody3D.new()
		var cshape := CollisionShape3D.new()
		var box    := BoxShape3D.new()
		box.size     = Vector3(float(gw) * TS, 0.2, float(gh) * TS)
		cshape.shape = box
		body.add_child(cshape)
		body.position = Vector3(float(gw) * TS * 0.5, -0.1, float(gh) * TS * 0.5)
		body.add_to_group("nav_source")
		add_child(body)

# ---- Smooth terrain mesh -----------------------------------------------------
# One vertex per tile CORNER, height averaged from surrounding tiles, color
# blended from surrounding terrain types.  Smooth normals computed via gradient.
# Replaces the old per-tile PlaneMesh approach — one draw call, no stepping.

# Above-ground structures — the terrain mesh shows the earth UNDER them, not
# their own colour.  Maps each to the ground type it sits on.
const _GROUND_UNDER: Dictionary = {
	"building":   "open",     "wall":       "open",
	"armory":     "concrete", "barracks":   "open",
	"prison":     "open",     "warehouse":  "concrete",
	"container":  "concrete", "fence":      "concrete",
	"watchtower": "open",     "silo":       "dirt",
	"radio_mast": "open",     "sandbag":    "open",
	"rubble":     "open",     "forest":     "open",
	"town_hall":  "open",     "church":     "open",
	"police":     "open",     "clinic":     "open",
	"bar":        "open",     "park":       "open",
}

func _ground_color(terrain: String) -> Color:
	var ground: String = _GROUND_UNDER.get(terrain, terrain)
	var mat := _mats.get(ground, _mats["open"]) as StandardMaterial3D
	return mat.albedo_color


func _make_terrain_mesh() -> void:
	var world = GameWorld.world
	if world.is_empty() or _corner_h.is_empty():
		return
	var gw: int = GameWorld.width
	var gh: int = GameWorld.height

	# Reuse the shared corner field (already pad-flattened under structures).
	var ch_arr: Array = _corner_h
	var min_h: float =  INF
	var max_h: float = -INF
	for cy in range(gh + 1):
		for cx in range(gw + 1):
			var chy: float = (ch_arr[cy] as Array)[cx]
			min_h = minf(min_h, chy)
			max_h = maxf(max_h, chy)
	var h_range: float = maxf(max_h - min_h, 0.001)

	var num_verts: int = (gw + 1) * (gh + 1)
	var verts   := PackedVector3Array(); verts.resize(num_verts)
	var col_arr := PackedColorArray();   col_arr.resize(num_verts)
	var norms   := PackedVector3Array(); norms.resize(num_verts)
	var idx_arr := PackedInt32Array();   idx_arr.resize(gw * gh * 6)

	# Vertex positions and colours
	for cy in range(gh + 1):
		for cx in range(gw + 1):
			var vi: int   = cy * (gw + 1) + cx
			var chy: float = float((ch_arr[cy] as Array)[cx])
			verts[vi]     = Vector3(float(cx) * TS, chy, float(cy) * TS)

			# Blend GROUND colour from up-to-4 surrounding tiles.  Above-ground
			# structures (buildings, walls, etc.) contribute their underlying
			# earth colour, never the structure colour — buildings sit ON the
			# ground, the ground beneath them is still soil/road/concrete.
			var r: float = 0.0; var g: float = 0.0; var b: float = 0.0
			var cnt: int = 0
			for dy in range(-1, 1):
				for dx in range(-1, 1):
					var tx: int = cx + dx; var ty: int = cy + dy
					if tx >= 0 and tx < gw and ty >= 0 and ty < gh:
						var c: Color = _ground_color((world[ty][tx] as Tile).terrain)
						r += c.r; g += c.g; b += c.b; cnt += 1
			var fc: float = 1.0 / float(maxi(cnt, 1))

			# Height tint — darken low ground, lighten high ground for depth.
			var h_norm: float = (chy - min_h) / h_range          # 0..1
			var tint:   float = lerpf(0.82, 1.18, h_norm)
			col_arr[vi] = Color(r * fc * tint, g * fc * tint, b * fc * tint)

			# Smooth normal from height gradient (fast, no triangle accumulation needed)
			var hl: float = float((ch_arr[cy] as Array)[maxi(cx - 1, 0)])
			var hr: float = float((ch_arr[cy] as Array)[mini(cx + 1, gw)])
			var hd: float = float((ch_arr[maxi(cy - 1, 0)] as Array)[cx])
			var hu: float = float((ch_arr[mini(cy + 1, gh)] as Array)[cx])
			norms[vi] = Vector3(-(hr - hl) / (2.0 * TS),
								1.0,
								-(hu - hd) / (2.0 * TS)).normalized()

	# Two triangles per tile
	var ii: int = 0
	for ty in range(gh):
		for tx in range(gw):
			var i00: int = ty * (gw + 1) + tx
			var i10: int = i00 + 1
			var i01: int = i00 + (gw + 1)
			var i11: int = i01 + 1
			idx_arr[ii]   = i00; idx_arr[ii+1] = i10; idx_arr[ii+2] = i01
			idx_arr[ii+3] = i10; idx_arr[ii+4] = i11; idx_arr[ii+5] = i01
			ii += 6

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_COLOR]  = col_arr
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_INDEX]  = idx_arr

	var amesh := ArrayMesh.new()
	amesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)

	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	mat.roughness = 0.88
	amesh.surface_set_material(0, mat)

	var mi := MeshInstance3D.new()
	mi.mesh = amesh
	add_child(mi)


# ---- Tiles -------------------------------------------------------------------

func _make_tiles() -> void:
	var visited: Dictionary = {}
	for row in GameWorld.world:
		for tile_obj in row:
			var tile = tile_obj as Tile
			if tile.terrain == "building":
				var k = _key(tile.x, tile.y)
				if not visited.has(k):
					var cl = _find_cluster(tile.x, tile.y, visited)
					_terrain_y = _cluster_base_y(cl.tx, cl.ty, cl.w, cl.h)
					_begin_batch()
					if cl.w >= 4 and cl.h >= 4:
						_make_command_building(cl.tx, cl.ty, cl.w, cl.h)
					else:
						_make_house(cl.tx, cl.ty, cl.w, cl.h)
					_flush_batch()
					_terrain_y = 0.0
			elif tile.terrain in ["armory", "barracks", "prison", "warehouse",
					"town_hall", "church", "police", "clinic", "bar"]:
				var k = _key(tile.x, tile.y)
				if not visited.has(k):
					var cl = _find_cluster_typed(tile.x, tile.y, tile.terrain, visited)
					_terrain_y = _cluster_base_y(cl.tx, cl.ty, cl.w, cl.h)
					_begin_batch()
					match tile.terrain:
						"armory":    _make_armory(cl.tx, cl.ty, cl.w, cl.h)
						"barracks":  _make_barracks(cl.tx, cl.ty, cl.w, cl.h)
						"prison":    _make_prison(cl.tx, cl.ty, cl.w, cl.h)
						"warehouse": _make_warehouse(cl.tx, cl.ty, cl.w, cl.h)
						"town_hall": _make_civic(cl.tx, cl.ty, cl.w, cl.h, "town_hall")
						"police":    _make_civic(cl.tx, cl.ty, cl.w, cl.h, "police")
						"clinic":    _make_civic(cl.tx, cl.ty, cl.w, cl.h, "clinic")
						"bar":       _make_civic(cl.tx, cl.ty, cl.w, cl.h, "bar")
						"church":    _make_church(cl.tx, cl.ty, cl.w, cl.h)
					_flush_batch()
					_terrain_y = 0.0
			else:
				_make_terrain_tile(tile)

## Building floor elevation — the MAXIMUM graded ground height across the
## footprint.  The corner field was flattened to the cluster's platform level, so
## taking the max keeps the floor at or above all ground beneath it (never sunk
## below grade); for a clean single cluster every footprint tile equals the pad.
func _cluster_base_y(tx: int, ty: int, w: int, h: int) -> float:
	var max_y: float = -INF
	for dy in range(h):
		for dx in range(w):
			max_y = maxf(max_y, _ground_y(tx + dx, ty + dy))
	return max_y if max_y > -INF else 0.0


func _make_terrain_tile(tile: Tile) -> void:
	_terrain_y = _ground_y(tile.x, tile.y)
	var cx = tile.x * TS + TS * 0.5
	var cz = tile.y * TS + TS * 0.5
	match tile.terrain:
		"wall":       _make_box(cx, cz, TS - 0.08, 4.0,  TS - 0.08, _mats["wall"],   true)
		"rubble":     _make_box(cx, cz, TS * 0.65, 0.45, TS * 0.65, _mats["rubble"], false)
		"forest":     _make_trees(tile.x, tile.y, cx, cz)
		"sandbag":    _make_sandbag_barrier(cx, cz)
		# Fence: thin, waist-high barrier — blocks movement, minimal sight block.
		"fence":      _make_box(cx, cz, TS - 0.10, 1.4,  TS * 0.18, _mats["fence"], false)
		# Watchtower: tall structure base — impassable, high cover, full sight block.
		"watchtower": _make_box(cx, cz, TS * 0.7,  6.0,  TS * 0.7,  _mats["watchtower"], true)
		# Container: per-tile steel box, colour varied per instance for a real yard.
		"container":  _make_container(cx, cz, tile.x, tile.y)
		# (warehouse is rendered as an enterable cluster building, not a per-tile box)
		# Radio mast: lattice tower with crossarms and blinking beacon.
		"radio_mast": _make_radio_mast(cx, cz)
		# Grain silo: tall narrow cylinder with dome cap.
		"silo":       _make_silo(cx, cz)
		# Market: scattered canopied booths over a walkable plaza.
		"market":     _make_market_booth(tile.x, tile.y, cx, cz)
		# Park: green space with occasional trees/benches.
		"park":       _make_park_prop(tile.x, tile.y, cx, cz)
	_terrain_y = 0.0

# ---- Cluster detection -------------------------------------------------------

func _find_cluster(tx: int, ty: int, visited: Dictionary) -> Dictionary:
	var w = 0
	while tx + w < GameWorld.width and w < 5:
		var t = _tile_at(tx + w, ty)
		if t == null or t.terrain != "building" or visited.has(_key(tx + w, ty)):
			break
		w += 1
	w = maxi(w, 1)

	var h = 1
	while ty + h < GameWorld.height and h < 5:
		var row_ok = true
		for xi in range(w):
			var t = _tile_at(tx + xi, ty + h)
			if t == null or t.terrain != "building" or visited.has(_key(tx + xi, ty + h)):
				row_ok = false
				break
		if not row_ok:
			break
		h += 1

	for yi in range(h):
		for xi in range(w):
			visited[_key(tx + xi, ty + yi)] = true
	return {"tx": tx, "ty": ty, "w": w, "h": h}

# ---- House -------------------------------------------------------------------

func _make_house(tx: int, ty: int, w: int, h: int) -> void:
	var cx  = (tx + w * 0.5) * TS
	var cz  = (ty + h * 0.5) * TS
	var bw  = w * TS - 0.08
	var bd  = h * TS - 0.08
	var hw  = bw * 0.5
	var hd  = bd * 0.5
	var wt  = 0.28
	var dw  = 1.6
	var dh  = 2.1
	var door = _pick_door_dir(tx, ty, w, h)
	var stories: int = (_tile_at(tx, ty).stories if _tile_at(tx, ty) != null else 1)
	# Dense (3+ story) clusters render as taller concrete/glass commercial mid-rises
	# so downtown reads differently from the suburban houses around it.
	var commercial: bool = stories >= 3
	var wh: float = (3.4 + (stories - 1) * 0.9) if commercial else (2.5 + (w + h - 2) * 0.25)
	var mat = _mats["commercial"] if commercial else _mats["building"]
	var roof_mat: StandardMaterial3D = _mats["commercial_roof"] if commercial else _mats["house_roof"]

	_wall_with_windows(cx,                 cz - hd + wt * 0.5, 0.0, wh, wt, bw, true,  door == 0, dw, dh, mat)
	_wall_with_windows(cx,                 cz + hd - wt * 0.5, 0.0, wh, wt, bw, true,  door == 2, dw, dh, mat)
	_wall_with_windows(cx + hw - wt * 0.5, cz,                 0.0, wh, wt, bd, false, door == 1, dw, dh, mat)
	_wall_with_windows(cx - hw + wt * 0.5, cz,                 0.0, wh, wt, bd, false, door == 3, dw, dh, mat)

	# Interior floor
	var fi    = MeshInstance3D.new()
	var fmesh = PlaneMesh.new()
	fmesh.size     = Vector2(bw - wt * 2.0, bd - wt * 2.0)
	fmesh.material = _mats["house_interior"]
	fi.mesh        = fmesh
	fi.position    = Vector3(cx, 0.02 + _terrain_y, cz)
	add_child(fi)

	var tile_set: Array = []
	for yi in range(h):
		for xi in range(w):
			tile_set.append(Vector2i(tx + xi, ty + yi))

	if stories >= 2:
		var mat2: StandardMaterial3D = mat
		var floor2_y: float = wh + 0.14
		# Staircase — near east wall, or near west wall if east has the door
		var s_rise:     float = floor2_y - 0.14 * cos(deg_to_rad(40.0))
		var s_run:      float = s_rise / tan(deg_to_rad(40.0))
		var s_width:    float = 1.2
		var s_x: float = cx + hw - wt - s_width * 0.5 - 0.10
		if door == 1:   # east door → shift stair to west wall
			s_x = cx - hw + wt + s_width * 0.5 + 0.10
		var s_z_bottom: float = cz + hd * 0.35
		var s_z_top:    float = s_z_bottom - s_run
		_make_staircase(Vector3(s_x, _terrain_y, s_z_bottom), s_rise, s_run, s_width, 0.0)
		# North edge sits 0.10 m past the stair top (minimal drop onto floor).
		# South edge at s_z_top+3.0 clears the player's head (1.76 m capsule)
		# before the slab closes in — head first reaches slab-bottom at ~s_z_top+2.56.
		var hole: Dictionary = {
			"cx": s_x,
			"cz": s_z_top + 1.45,   # centre = (−0.10 + 3.00) / 2 + s_z_top
			"w":  s_width + 0.80,    # 2.0 m — well clear of 0.76 m capsule
			"d":  3.1                # north edge s_z_top−0.10, south edge s_z_top+3.00
		}
		_make_upper_story(cx, cz, bw, bd, floor2_y, 2.2, wt, mat2, false, [], hole)
		_place_interior_lights(cx, cz, bw, bd, floor2_y + 2.2 - 0.40, 0.9, Color(1.0, 0.85, 0.65))
		# First-floor roof hidden when player is inside ground floor
		var ri    = MeshInstance3D.new()
		var rmesh = BoxMesh.new()
		rmesh.size     = Vector3(bw + 0.04, 0.12, bd + 0.04)
		rmesh.material = roof_mat
		ri.mesh     = rmesh
		ri.position = Vector3(cx, wh + 0.06 + _terrain_y, cz)
		add_child(ri)
		_roofs.append({"node": ri, "tiles": tile_set})
	else:
		# Single-story: roof hidden when player is inside
		var ri    = MeshInstance3D.new()
		var rmesh = BoxMesh.new()
		rmesh.size     = Vector3(bw + 0.04, 0.12, bd + 0.04)
		rmesh.material = roof_mat
		ri.mesh        = rmesh
		ri.position    = Vector3(cx, wh + 0.06 + _terrain_y, cz)
		add_child(ri)
		_roofs.append({"node": ri, "tiles": tile_set})

	_place_furniture(cx, cz, bw, bd, wt, tx, ty, w, h)
	_place_interior_lights(cx, cz, bw, bd, wh - 0.40, 1.1, Color(1.0, 0.85, 0.65))

# ---- Door direction ----------------------------------------------------------

func _pick_door_dir(tx: int, ty: int, w: int, h: int) -> int:
	var walkable = {"open": true, "road": true, "alley": true, "market": true,
		"concrete": true, "dirt": true, "field": true, "avenue": true, "park": true}
	var open_dirs: Array = []

	if ty > 0:
		for xi in range(w):
			var t = _tile_at(tx + xi, ty - 1)
			if t != null and walkable.has(t.terrain):
				open_dirs.append(0); break
	if ty + h < GameWorld.height:
		for xi in range(w):
			var t = _tile_at(tx + xi, ty + h)
			if t != null and walkable.has(t.terrain):
				open_dirs.append(2); break
	if tx + w < GameWorld.width:
		for yi in range(h):
			var t = _tile_at(tx + w, ty + yi)
			if t != null and walkable.has(t.terrain):
				open_dirs.append(1); break
	if tx > 0:
		for yi in range(h):
			var t = _tile_at(tx - 1, ty + yi)
			if t != null and walkable.has(t.terrain):
				open_dirs.append(3); break

	var sv = (tx * 1619 + ty * 31337) & 0x7FFFFFFF
	return open_dirs[sv % open_dirs.size()] if not open_dirs.is_empty() else sv % 4

# ---- Wall helpers ------------------------------------------------------------

func _house_wall(wx: float, wz: float, wh: float, wt: float,
		wall_len: float, along_x: bool, has_door: bool,
		dw: float, dh: float, mat: StandardMaterial3D) -> void:
	if not has_door:
		if along_x:
			_make_wall_box(wx, wh * 0.5, wz, wall_len, wh, wt, mat)
		else:
			_make_wall_box(wx, wh * 0.5, wz, wt, wh, wall_len, mat)
		return

	var side = (wall_len - dw) * 0.5
	var lin  = wh - dh
	if along_x:
		_make_wall_box(wx - side * 0.5 - dw * 0.5, wh * 0.5,    wz, side, wh,  wt, mat)
		_make_wall_box(wx + side * 0.5 + dw * 0.5, wh * 0.5,    wz, side, wh,  wt, mat)
		if lin > 0.01: _make_wall_box(wx, dh + lin * 0.5, wz, dw, lin, wt, mat)
	else:
		_make_wall_box(wx, wh * 0.5, wz - side * 0.5 - dw * 0.5, wt, wh,  side, mat)
		_make_wall_box(wx, wh * 0.5, wz + side * 0.5 + dw * 0.5, wt, wh,  side, mat)
		if lin > 0.01: _make_wall_box(wx, dh + lin * 0.5, wz, wt, lin, dw, mat)

# ---- Wall with real window openings -----------------------------------------
# Replaces the _house_wall + _add_windows pair.
# base_y   : bottom Y of the wall (0 for ground floor, floor_y for upper stories).
# height   : total wall height.
# sill_off : window sill height above base_y (default 0.80 m — eye-level visible).

func _wall_with_windows(wx: float, wz: float, base_y: float, height: float,
		wt: float, wall_len: float, along_x: bool, has_door: bool,
		dw: float, dh: float, mat: StandardMaterial3D,
		sill_off: float = 0.80) -> void:

	if has_door:
		var side: float = (wall_len - dw) * 0.5
		var lin:  float = height - dh
		if along_x:
			_make_wall_box(wx - side * 0.5 - dw * 0.5, base_y + height * 0.5,   wz, side, height, wt, mat)
			_make_wall_box(wx + side * 0.5 + dw * 0.5, base_y + height * 0.5,   wz, side, height, wt, mat)
			if lin > 0.01: _make_wall_box(wx, base_y + dh + lin * 0.5, wz, dw, lin, wt, mat)
		else:
			_make_wall_box(wx, base_y + height * 0.5, wz - side * 0.5 - dw * 0.5, wt, height, side, mat)
			_make_wall_box(wx, base_y + height * 0.5, wz + side * 0.5 + dw * 0.5, wt, height, side, mat)
			if lin > 0.01: _make_wall_box(wx, base_y + dh + lin * 0.5, wz, wt, lin, dw, mat)
		return

	var win_w:    float = 0.90
	var win_h:    float = 0.70
	var win_sill: float = base_y + sill_off
	var win_top:  float = win_sill + win_h
	var count:    int   = maxi(1, int(wall_len / 3.5))
	var spacing:  float = wall_len / (count + 1)

	# Full-height columns in the gaps between / around window openings
	var cursor: float = -wall_len * 0.5
	for i in range(count):
		var off: float = -wall_len * 0.5 + spacing * float(i + 1)
		var gap: float = (off - win_w * 0.5) - cursor
		if gap > 0.01:
			var gc: float = cursor + gap * 0.5
			if along_x: _make_wall_box(wx + gc, base_y + height * 0.5, wz, gap, height, wt, mat)
			else:        _make_wall_box(wx, base_y + height * 0.5, wz + gc, wt, height, gap, mat)
		cursor = off + win_w * 0.5
	var last: float = wall_len * 0.5 - cursor
	if last > 0.01:
		var gc: float = cursor + last * 0.5
		if along_x: _make_wall_box(wx + gc, base_y + height * 0.5, wz, last, height, wt, mat)
		else:        _make_wall_box(wx, base_y + height * 0.5, wz + gc, wt, height, last, mat)

	# Sill + lintel for each window column
	for i in range(count):
		var off: float = -wall_len * 0.5 + spacing * float(i + 1)
		var sill_h: float = sill_off
		if sill_h > 0.01:
			if along_x: _make_wall_box(wx + off, base_y + sill_h * 0.5, wz, win_w, sill_h, wt, mat)
			else:        _make_wall_box(wx, base_y + sill_h * 0.5, wz + off, wt, sill_h, win_w, mat)
		var lin_h: float = (base_y + height) - win_top
		if lin_h > 0.01:
			var lc: float = win_top + lin_h * 0.5
			if along_x: _make_wall_box(wx + off, lc, wz, win_w, lin_h, wt, mat)
			else:        _make_wall_box(wx, lc, wz + off, wt, lin_h, win_w, mat)

		# Glass pane filling the opening (visual only) so the hole reads as a window
		# rather than a gap you can see straight through. Sits centred in the wall
		# thickness; the dark-glass material already gives it a framed look.
		var pane_cy: float = win_sill + win_h * 0.5
		var gsize: Vector3 = Vector3(win_w, win_h, wt * 0.5) if along_x else Vector3(wt * 0.5, win_h, win_w)
		var gpos:  Vector3 = Vector3(wx + off, pane_cy + _terrain_y, wz) if along_x \
			else Vector3(wx, pane_cy + _terrain_y, wz + off)
		if _batch_active:
			_batch_add_box(gpos, gsize, _mats["window"], false)
		else:
			var glass := MeshInstance3D.new()
			var gbm   := BoxMesh.new()
			gbm.size     = gsize
			gbm.material = _mats["window"]
			glass.mesh   = gbm
			glass.position = gpos
			add_child(glass)

func _make_wall_box(wx: float, wy: float, wz: float,
		sx: float, sy: float, sz: float, mat: StandardMaterial3D,
		solid: bool = true) -> void:
	# solid=false → purely visual (no collision body, no nav_source). Use for
	# decorative pieces well above head height (silo cap, radio crossarms, bars).
	if _batch_active:
		_batch_add_box(Vector3(wx, wy + _terrain_y, wz), Vector3(sx, sy, sz), mat, solid)
		return
	if not solid:
		var dmi = MeshInstance3D.new()
		var dbm = BoxMesh.new()
		dbm.size     = Vector3(sx, sy, sz)
		dbm.material = mat
		dmi.mesh     = dbm
		dmi.position = Vector3(wx, wy + _terrain_y, wz)
		add_child(dmi)
		return
	var body = StaticBody3D.new()
	body.add_to_group("nav_source")
	var cs  = CollisionShape3D.new()
	var bsh = BoxShape3D.new()
	bsh.size = Vector3(sx, sy, sz)
	cs.shape = bsh
	body.add_child(cs)
	var mi = MeshInstance3D.new()
	var bm = BoxMesh.new()
	bm.size     = Vector3(sx, sy, sz)
	bm.material = mat
	mi.mesh     = bm
	body.add_child(mi)
	body.position = Vector3(wx, wy + _terrain_y, wz)
	add_child(body)

func _make_slab_piece(wx: float, wz: float, sx: float, sz: float,
		center_y: float, slab_t: float, mat: StandardMaterial3D) -> void:
	if sx <= 0.01 or sz <= 0.01:
		return
	if _batch_active:
		_batch_add_box(Vector3(wx, center_y + _terrain_y, wz), Vector3(sx, slab_t, sz), mat, true)
		return
	var body = StaticBody3D.new()
	body.add_to_group("nav_source")
	var cs  = CollisionShape3D.new()
	var bsh = BoxShape3D.new()
	bsh.size = Vector3(sx, slab_t, sz)
	cs.shape = bsh
	body.add_child(cs)
	var mi = MeshInstance3D.new()
	var bm = BoxMesh.new()
	bm.size     = Vector3(sx, slab_t, sz)
	bm.material = mat
	mi.mesh = bm
	body.add_child(mi)
	body.position = Vector3(wx, center_y + _terrain_y, wz)
	add_child(body)

## Shipping container — a per-tile steel box with a position-hashed colour so
## adjacent containers in a yard differ (rust/blue/green/grey).  Impassable,
## collidable, and a nav source so the navmesh bakes around it.
const _CONTAINER_COLORS: Array = [
	Color(0.55, 0.30, 0.20),   # rust red
	Color(0.20, 0.34, 0.48),   # marine blue
	Color(0.24, 0.42, 0.28),   # forest green
	Color(0.46, 0.46, 0.48),   # weathered grey
	Color(0.52, 0.42, 0.16),   # ochre
]

## Radio mast — a tall steel lattice tower with two horizontal crossarms and a
## red warning beacon at the apex.  Visually distinct from the squat watchtower.
## The main mast has collision; crossarms and beacon are visual-only.
func _make_radio_mast(cx: float, cz: float) -> void:
	var mat: StandardMaterial3D = _mats["radio_mast"]

	# Main mast — 13 m tall, very thin (0.22 m square section)
	_make_box(cx, cz, 0.22, 13.0, 0.22, mat, true)

	# Upper crossarm at 11.5 m  (2.8 m span, visual only)
	_make_wall_box(cx, 11.5, cz, 2.8, 0.14, 0.14, mat, false)

	# Lower crossarm at 6 m  (1.6 m span, visual only)
	_make_wall_box(cx, 6.0, cz, 1.6, 0.12, 0.12, mat, false)

	# Red beacon at the very top — unshaded emissive so it reads at distance
	var beacon_mat := StandardMaterial3D.new()
	beacon_mat.albedo_color    = Color(1.0, 0.10, 0.05)
	beacon_mat.emission_enabled = true
	beacon_mat.emission         = Color(1.0, 0.10, 0.05)
	beacon_mat.emission_energy_multiplier = 1.8
	beacon_mat.shading_mode    = BaseMaterial3D.SHADING_MODE_UNSHADED
	var bmi := MeshInstance3D.new()
	var bbm := BoxMesh.new()
	bbm.size     = Vector3(0.30, 0.30, 0.30)
	bbm.material = beacon_mat
	bmi.mesh     = bbm
	bmi.position = Vector3(cx, _terrain_y + 13.15, cz)
	add_child(bmi)


## Grain silo — a narrow, very tall corrugated-metal cylinder (represented as a
## rounded box).  Includes a slightly wider dome cap and a footing ring.
## Fully collidable and opaque — acts as cover from all angles.
func _make_silo(cx: float, cz: float) -> void:
	var mat: StandardMaterial3D = _mats["silo"]
	var body_w: float = TS * 0.54   # narrower than a full tile

	# Main body — 9 m tall
	_make_box(cx, cz, body_w, 9.0, body_w, mat, true)

	# Dome cap — slightly wider flat ring at the top (visual only, above head height)
	_make_wall_box(cx, 9.35, cz, body_w + 0.40, 0.70, body_w + 0.40, mat, false)

	# Hatch ring just below the cap — darker band (visual only)
	_make_wall_box(cx, 8.65, cz, body_w + 0.08, 0.20, body_w + 0.08,
		_mats.get("rooftop", mat), false)

	# Concrete footing ring at ground level
	_make_wall_box(cx, 0.28, cz, body_w + 0.30, 0.55, body_w + 0.30, mat)


# Market booth — a wooden counter under a brightly-coloured awning on posts.
# Placed on ~45% of market tiles (deterministic), leaving open lanes to walk.
# Visual only (no collision) so the plaza stays a free-flowing crowd space.
const _AWNING_COLORS: Array = [
	Color(0.80, 0.20, 0.18),   # red
	Color(0.20, 0.55, 0.30),   # green
	Color(0.85, 0.70, 0.15),   # yellow
	Color(0.25, 0.45, 0.70),   # blue
	Color(0.85, 0.85, 0.82),   # white
]

# Park prop — a tree on some tiles, a bench on a few, most tiles open green lawn.
func _make_park_prop(tx: int, ty: int, cx: float, cz: float) -> void:
	var hsh: int = absi((tx * 39916801) ^ (ty * 86028157))
	var r: int = hsh % 100
	if r < 22:
		_make_trees(tx, ty, cx, cz)        # ~22% trees
	elif r < 30:
		# Bench — a seat slab on two legs plus a backrest.
		var wood := _mats.get("crate", _mats["open"]) as StandardMaterial3D
		var seat_y: float = 0.45
		# Seat
		var seat := MeshInstance3D.new()
		var sbb  := BoxMesh.new()
		sbb.size = Vector3(1.4, 0.10, 0.42)
		sbb.material = wood
		seat.mesh = sbb
		seat.position = Vector3(cx, _terrain_y + seat_y, cz)
		add_child(seat)
		# Two legs
		for sx in [-0.55, 0.55]:
			var leg := MeshInstance3D.new()
			var lbb := BoxMesh.new()
			lbb.size = Vector3(0.10, seat_y, 0.36)
			lbb.material = wood
			leg.mesh = lbb
			leg.position = Vector3(cx + sx, _terrain_y + seat_y * 0.5, cz)
			add_child(leg)
		# Backrest
		var back := MeshInstance3D.new()
		var bbb  := BoxMesh.new()
		bbb.size = Vector3(1.4, 0.34, 0.08)
		bbb.material = wood
		back.mesh = bbb
		back.position = Vector3(cx, _terrain_y + seat_y + 0.20, cz - 0.17)
		add_child(back)
	# else: open lawn (just the green ground mesh)


func _make_market_booth(tx: int, ty: int, cx: float, cz: float) -> void:
	var hsh: int = absi((tx * 73856093) ^ (ty * 19349663))
	if hsh % 100 >= 45:
		return   # open lane — no booth here
	var wood := _mats.get("crate", _mats["open"]) as StandardMaterial3D
	var bw: float = TS * 0.72
	var counter_h: float = 0.85
	var post_h: float = 2.0

	# Counter
	var cm := MeshInstance3D.new()
	var cmb := BoxMesh.new()
	cmb.size = Vector3(bw, counter_h, TS * 0.46)
	cmb.material = wood
	cm.mesh = cmb
	cm.position = Vector3(cx, _terrain_y + counter_h * 0.5, cz)
	add_child(cm)

	# Four corner posts
	var post_off_x: float = bw * 0.5
	var post_off_z: float = TS * 0.30
	for sx in [-1.0, 1.0]:
		for sz in [-1.0, 1.0]:
			var pm := MeshInstance3D.new()
			var pmb := BoxMesh.new()
			pmb.size = Vector3(0.08, post_h, 0.08)
			pmb.material = wood
			pm.mesh = pmb
			pm.position = Vector3(cx + sx * post_off_x, _terrain_y + post_h * 0.5,
				cz + sz * post_off_z)
			add_child(pm)

	# Bright awning canopy on top
	var awn_mat := StandardMaterial3D.new()
	awn_mat.albedo_color = _AWNING_COLORS[hsh % _AWNING_COLORS.size()]
	awn_mat.roughness    = 0.85
	var aw := MeshInstance3D.new()
	var awb := BoxMesh.new()
	awb.size = Vector3(bw + 0.30, 0.12, TS * 0.62)
	awb.material = awn_mat
	aw.mesh = awb
	aw.position = Vector3(cx, _terrain_y + post_h + 0.06, cz)
	aw.rotation.x = deg_to_rad(6.0)   # slight tilt for a market-stall look
	add_child(aw)


func _make_container(cx: float, cz: float, tx: int, ty: int) -> void:
	var idx: int = absi((tx * 73856093) ^ (ty * 19349663)) % _CONTAINER_COLORS.size()
	var mat := StandardMaterial3D.new()
	mat.albedo_color = _CONTAINER_COLORS[idx]
	mat.roughness    = 0.92
	_make_box(cx, cz, TS - 0.10, 2.6, TS - 0.10, mat, true)

func _make_box(cx: float, cz: float, sx: float, sy: float, sz: float,
		mat: StandardMaterial3D, with_collision: bool) -> void:
	var mesh_inst = MeshInstance3D.new()
	var box_mesh  = BoxMesh.new()
	box_mesh.size     = Vector3(sx, sy, sz)
	box_mesh.material = mat
	mesh_inst.mesh    = box_mesh
	if with_collision:
		var body = StaticBody3D.new()
		var cs   = CollisionShape3D.new()
		var box  = BoxShape3D.new()
		box.size     = Vector3(sx, sy, sz)
		cs.shape     = box
		body.add_child(cs)
		body.add_child(mesh_inst)
		body.position = Vector3(cx, sy * 0.5 + _terrain_y, cz)
		body.add_to_group("nav_source")
		add_child(body)
	else:
		mesh_inst.position = Vector3(cx, sy * 0.5 + _terrain_y, cz)
		add_child(mesh_inst)

# ---- Furniture ---------------------------------------------------------------

func _place_furniture(cx: float, cz: float, bw: float, bd: float, wt: float,
		tx: int, ty: int, w: int, h: int) -> void:
	var rng = RandomNumberGenerator.new()
	rng.seed = (tx * 73856093) ^ (ty * 19349663)
	var iw  = bw - wt * 2.0
	var id_ = bd - wt * 2.0
	var mg  = 0.42
	var cnt = 2 + rng.randi_range(0, w + h - 1)
	for i in range(cnt):
		var rx = rng.randf_range(-iw * 0.5 + mg, iw * 0.5 - mg)
		var rz = rng.randf_range(-id_ * 0.5 + mg, id_ * 0.5 - mg)
		match rng.randi() % 4:
			0, 1: _place_crate( cx + rx, cz + rz, rng.randf_range(0.0, TAU))
			2:    _place_table( cx + rx, cz + rz, rng.randf_range(0.0, TAU))
			3:    _place_barrel(cx + rx, cz + rz)

# Furniture defaults to VISUAL-ONLY (solid=false): no collision body, no nav
# source. Interior props line every building citywide, so colliding bodies here
# meant thousands of static bodies (perf) AND a player/AI mismatch — the player
# was blocked but AI walked through. When solid=true (e.g. command-centre cover)
# the piece is both collidable and a nav_source so player and AI agree on it.
func _place_crate(fx: float, fz: float, rot: float, solid: bool = false) -> void:
	var s = 0.52
	if _batch_active:
		_batch_box(Transform3D(Basis.from_euler(Vector3(0, rot, 0)),
			Vector3(fx, _terrain_y + s * 0.5, fz)), Vector3(s, s, s), _mats["crate"], solid)
		return
	var mi = MeshInstance3D.new()
	var bm = BoxMesh.new()
	bm.size     = Vector3(s, s, s)
	bm.material = _mats["crate"]
	mi.mesh     = bm
	if not solid:
		mi.position   = Vector3(fx, _terrain_y + s * 0.5, fz)
		mi.rotation.y = rot
		add_child(mi)
		return
	var body = StaticBody3D.new()
	body.add_to_group("nav_source")
	body.position   = Vector3(fx, _terrain_y + s * 0.5, fz)
	body.rotation.y = rot
	var cs  = CollisionShape3D.new()
	var bsh = BoxShape3D.new()
	bsh.size = Vector3(s, s, s)
	cs.shape = bsh
	body.add_child(cs)
	body.add_child(mi)
	add_child(body)

func _place_table(fx: float, fz: float, rot: float, solid: bool = false) -> void:
	var tw = 0.9; var th = 0.72; var td = 0.5
	if _batch_active:
		_batch_box(Transform3D(Basis.from_euler(Vector3(0, rot, 0)),
			Vector3(fx, _terrain_y + th * 0.5, fz)), Vector3(tw, th, td), _mats["furniture"], solid)
		return
	var mi = MeshInstance3D.new()
	var bm = BoxMesh.new()
	bm.size     = Vector3(tw, th, td)
	bm.material = _mats["furniture"]
	mi.mesh     = bm
	if not solid:
		mi.position   = Vector3(fx, _terrain_y + th * 0.5, fz)
		mi.rotation.y = rot
		add_child(mi)
		return
	var body = StaticBody3D.new()
	body.add_to_group("nav_source")
	body.position   = Vector3(fx, _terrain_y + th * 0.5, fz)
	body.rotation.y = rot
	var cs  = CollisionShape3D.new()
	var bsh = BoxShape3D.new()
	bsh.size = Vector3(tw, th, td)
	cs.shape = bsh
	body.add_child(cs)
	body.add_child(mi)
	add_child(body)

func _place_barrel(fx: float, fz: float, solid: bool = false) -> void:
	var r = 0.28; var bh = 0.72
	var mi = MeshInstance3D.new()
	var cm = CylinderMesh.new()
	cm.top_radius = r; cm.bottom_radius = r; cm.height = bh
	cm.material   = _mats["barrel"]
	mi.mesh       = cm
	if not solid:
		mi.position = Vector3(fx, _terrain_y + bh * 0.5, fz)
		add_child(mi)
		return
	var body = StaticBody3D.new()
	body.add_to_group("nav_source")
	body.position = Vector3(fx, _terrain_y + bh * 0.5, fz)
	var cs  = CollisionShape3D.new()
	var cap = CapsuleShape3D.new()
	cap.radius = r; cap.height = bh
	cs.shape = cap
	body.add_child(cs)
	body.add_child(mi)
	add_child(body)

# ---- Trees -------------------------------------------------------------------

func _make_trees(tx: int, ty: int, cx: float, cz: float) -> void:
	var rng = RandomNumberGenerator.new()
	rng.seed = (tx * 73856093) ^ (ty * 19349663)

	var count = 1 if rng.randf() < 0.48 else 2

	for _i in range(count):
		var ox = rng.randf_range(-TS * 0.30, TS * 0.30)
		var oz = rng.randf_range(-TS * 0.30, TS * 0.30)
		var sc = rng.randf_range(0.75, 1.30)
		# Uniform scale baked into the instance transform (base meshes are unit-sized).
		var basis := Basis().scaled(Vector3(sc, sc, sc))
		_tree_trunk_xf.append(Transform3D(basis,
			Vector3(cx + ox, _terrain_y + 0.6 * sc, cz + oz)))
		var fxf := Transform3D(basis, Vector3(cx + ox, _terrain_y + 1.80 * sc, cz + oz))
		if rng.randf() < 0.5: _tree_foliage_l_xf.append(fxf)
		else:                 _tree_foliage_d_xf.append(fxf)

# Build the base trunk/foliage meshes once (unit scale) and flush all accumulated
# tree transforms into MultiMeshInstance3D nodes — one draw call per mesh/material.
func _flush_trees() -> void:
	var trunk_mesh := CylinderMesh.new()
	trunk_mesh.top_radius = 0.09; trunk_mesh.bottom_radius = 0.13; trunk_mesh.height = 1.2
	trunk_mesh.material = _mats["tree_trunk"]
	_emit_multimesh(trunk_mesh, _tree_trunk_xf)

	var fol_l := SphereMesh.new()
	fol_l.radius = 0.70; fol_l.height = 1.40; fol_l.material = _mats["foliage_light"]
	_emit_multimesh(fol_l, _tree_foliage_l_xf)

	var fol_d := SphereMesh.new()
	fol_d.radius = 0.70; fol_d.height = 1.40; fol_d.material = _mats["foliage_dark"]
	_emit_multimesh(fol_d, _tree_foliage_d_xf)

func _emit_multimesh(mesh: Mesh, xforms: Array) -> void:
	if xforms.is_empty():
		return
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.mesh = mesh
	mm.instance_count = xforms.size()
	for i in range(xforms.size()):
		mm.set_instance_transform(i, xforms[i])
	var mmi := MultiMeshInstance3D.new()
	mmi.multimesh = mm
	add_child(mmi)

# ---- Escape zone marker ------------------------------------------------------

# ---- Street lights -----------------------------------------------------------
# Lamp posts on a coarse grid over road tiles.  Lights start OFF and are toggled
# on at night by DayNightCycle via set_lights_on().

const LAMP_SPACING: int   = 10     # tiles between lamps along the grid
const LAMP_CAP:     int   = 90     # hard cap (omni-light budget)
const LAMP_HEIGHT:  float = 4.2
const LAMP_ENERGY:  float = 2.2
const LAMP_RANGE:   float = 9.0
const LAMP_COLOR:   Color = Color(1.0, 0.85, 0.55)   # warm sodium glow

func _make_street_lights() -> void:
	var placed: int = 0
	for ty in range(0, GameWorld.height, LAMP_SPACING):
		for tx in range(0, GameWorld.width, LAMP_SPACING):
			if placed >= LAMP_CAP:
				_lights_on = false
				return
			var t := _tile_at(tx, ty)
			if t == null or t.terrain != "road":
				continue
			_make_lamp(tx, ty)
			placed += 1
	_lights_on = false


func _make_lamp(tx: int, ty: int) -> void:
	var cx: float = tx * TS + TS * 0.5
	var cz: float = ty * TS + TS * 0.5
	var gy: float = _ground_y(tx, ty)

	# Pole (visual only — no collision, so it never blocks pathing).
	var pole_mat := StandardMaterial3D.new()
	pole_mat.albedo_color = Color(0.18, 0.18, 0.20)
	pole_mat.roughness    = 0.7
	var pole := MeshInstance3D.new()
	var pm   := CylinderMesh.new()
	pm.top_radius = 0.08; pm.bottom_radius = 0.10; pm.height = LAMP_HEIGHT
	pm.material   = pole_mat
	pole.mesh     = pm
	pole.position = Vector3(cx, gy + LAMP_HEIGHT * 0.5, cz)
	add_child(pole)

	# Lamp head (emissive so it reads as glowing when on).
	var head_mat := StandardMaterial3D.new()
	head_mat.albedo_color     = LAMP_COLOR
	head_mat.emission_enabled = true
	head_mat.emission         = LAMP_COLOR
	head_mat.emission_energy_multiplier = 0.0   # off by day
	var head := MeshInstance3D.new()
	var hm   := BoxMesh.new()
	hm.size      = Vector3(0.5, 0.22, 0.5)
	hm.material  = head_mat
	head.mesh    = hm
	head.position = Vector3(cx, gy + LAMP_HEIGHT, cz)
	add_child(head)

	# Omni light (starts off).
	var light := OmniLight3D.new()
	light.omni_range       = LAMP_RANGE
	light.light_color      = LAMP_COLOR
	light.light_energy     = 0.0
	light.position         = Vector3(cx, gy + LAMP_HEIGHT - 0.2, cz)
	add_child(light)

	_street_lights.append({"light": light, "mat": head_mat})


## Toggle all street lights (called by DayNightCycle on the day↔night flip).
func set_lights_on(on: bool) -> void:
	if on == _lights_on:
		return
	_lights_on = on
	# Emissive heads (cheap) glow whenever it's night; the expensive OmniLights
	# are managed by _cull_lights() so only those near the player are active.
	for l in _street_lights:
		(l["mat"] as StandardMaterial3D).emission_energy_multiplier = 2.5 if on else 0.0
	_cull_lights()


const LIGHT_CULL_DIST: float = 55.0   # metres — only lamps this close stay lit

# Keep only the OmniLights near the player switched on (omni lights are the
# priciest render cost; 90 of them at night tanks FPS, ~12 near the player don't).
func _cull_lights() -> void:
	if _street_lights.is_empty() or GameWorld.player == null:
		return
	var px: float = GameWorld.player.x * TS
	var pz: float = GameWorld.player.y * TS
	var r2: float = LIGHT_CULL_DIST * LIGHT_CULL_DIST
	for l in _street_lights:
		var lt := l["light"] as OmniLight3D
		var near: bool = _lights_on and \
			(Vector2(lt.position.x - px, lt.position.z - pz).length_squared() < r2)
		lt.light_energy = LAMP_ENERGY if near else 0.0


const INTERIOR_LIGHT_CULL_DIST: float = 38.0   # metres — interior lamps this close stay lit

# Only energise interior OmniLights near the player. Citywide there are hundreds
# of them; real-time lights are the priciest render cost, so the far ones stay at
# zero energy (their emissive look comes from materials, not the light itself).
func _cull_interior_lights() -> void:
	if _interior_lights.is_empty() or GameWorld.player == null:
		return
	var px: float = GameWorld.player.x * TS
	var pz: float = GameWorld.player.y * TS
	var r2: float = INTERIOR_LIGHT_CULL_DIST * INTERIOR_LIGHT_CULL_DIST
	for l in _interior_lights:
		var lt := l["light"] as OmniLight3D
		var near: bool = Vector2(lt.position.x - px, lt.position.z - pz).length_squared() < r2
		lt.light_energy = (l["energy"] as float) if near else 0.0


func _make_escape_zone() -> void:
	# Single-mission leftover: a fixed marker at tile (2,2). Meaningless in the
	# region/campaign world (no fixed extraction corner), so skip it there.
	if GameWorld.world_archetype == "region":
		return
	var mat = StandardMaterial3D.new()
	mat.albedo_color = Color(0.15, 0.85, 0.20, 0.50)
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	var plane = PlaneMesh.new()
	plane.size     = Vector2(TS * 2.2, TS * 2.2)
	plane.material = mat
	var mi = MeshInstance3D.new()
	mi.mesh     = plane
	mi.position = Vector3(2.5 * TS, _ground_y(2, 2) + 0.04, 2.5 * TS)
	add_child(mi)

# ---- Command building --------------------------------------------------------

func _make_command_building(tx: int, ty: int, w: int, h: int) -> void:
	var cx  = (tx + w * 0.5) * TS
	var cz  = (ty + h * 0.5) * TS
	var bw  = w * TS - 0.08
	var bd  = h * TS - 0.08
	var hw  = bw * 0.5
	var hd  = bd * 0.5
	var wt  = 0.38
	var wh  = 4.2
	var dw  = 2.0
	var dh  = 2.6
	var mat = _mats["command_wall"]

	# Ground-floor walls — doors on N and S faces
	_wall_with_windows(cx,                 cz - hd + wt * 0.5, 0.0, wh, wt, bw, true,  true,  dw, dh, mat)
	_wall_with_windows(cx,                 cz + hd - wt * 0.5, 0.0, wh, wt, bw, true,  true,  dw, dh, mat)
	_wall_with_windows(cx + hw - wt * 0.5, cz,                 0.0, wh, wt, bd, false, false, dw, dh, mat)
	_wall_with_windows(cx - hw + wt * 0.5, cz,                 0.0, wh, wt, bd, false, false, dw, dh, mat)

	# Interior floor
	var fi    = MeshInstance3D.new()
	var fmesh = PlaneMesh.new()
	fmesh.size     = Vector2(bw - wt * 2.0, bd - wt * 2.0)
	fmesh.material = _mats["command_floor"]
	fi.mesh     = fmesh
	fi.position = Vector3(cx, 0.02 + _terrain_y, cz)
	add_child(fi)

	var tile_set: Array = []
	for yi in range(h):
		for xi in range(w):
			tile_set.append(Vector2i(tx + xi, ty + yi))

	# Ground-floor roof slab — hidden when player is inside
	var ri    = MeshInstance3D.new()
	var rmesh = BoxMesh.new()
	rmesh.size     = Vector3(bw + 0.05, 0.18, bd + 0.05)
	rmesh.material = mat
	ri.mesh     = rmesh
	ri.position = Vector3(cx, wh + 0.09 + _terrain_y, cz)
	add_child(ri)
	_roofs.append({"node": ri, "tiles": tile_set})

	# ── Staircase params: near west inner wall, running south→north ─────────
	var floor2_y: float    = wh + 0.18
	var stair_run: float   = 5.6
	var stair_rise: float  = floor2_y - 0.14 * cos(atan2(floor2_y, stair_run))
	var stair_width: float = 1.6
	var stair_x: float     = cx - hw + wt + stair_width * 0.5 + 0.10
	var stair_z_bottom: float = cz + hd * 0.30
	var stair_z_top: float    = stair_z_bottom - stair_run

	# ── Second story with stairwell floor opening ────────────────────────────
	var cmd_hole: Dictionary = {
		"cx": stair_x,
		"cz": stair_z_top + 1.20,
		"w":  stair_width + 1.00,
		"d":  4.0
	}
	_make_upper_story(cx, cz, bw, bd, floor2_y, 3.4, wt, mat, false, [], cmd_hole)

	# ── Staircase ────────────────────────────────────────────────────────────
	_make_staircase(
		Vector3(stair_x, _terrain_y, stair_z_bottom),
		stair_rise, stair_run, stair_width, 0.0)

	_place_command_furniture(cx, cz, bw, bd, wt)
	_place_interior_lights(cx, cz, bw, bd, wh - 0.50, 1.4, Color(0.85, 0.90, 1.0))
	_place_interior_lights(cx, cz, bw, bd, floor2_y + 3.4 - 0.50, 1.2, Color(0.85, 0.90, 1.0))

	# Objective item — visual and position depend on mission type.
	# In the region world EVERY large block routes through here; placing an item in
	# each would scatter glowing objectives citywide and clobber intel_position. The
	# region uses its own objective system, so skip per-building objective spawning.
	if GameWorld.world_archetype == "region":
		return
	var intel_x = cx
	var intel_z = cz - hd * 0.25
	match GameWorld.mission_type:
		"intel":
			_intel_item = _place_intel_item(intel_x, intel_z)
			GameWorld.intel_position = Vector3(intel_x, _terrain_y + 0.75, intel_z)
		"rescue":
			_intel_item = _place_rescue_item(intel_x, intel_z)
			GameWorld.intel_position = Vector3(intel_x, _terrain_y + 0.75, intel_z)
		"sabotage":
			_intel_item = _place_sabotage_target(intel_x, intel_z)
			GameWorld.intel_position = Vector3(intel_x, _terrain_y + 0.5, intel_z)
		"assassination":
			GameWorld.intel_position = Vector3.ZERO  # no item — kill the commander

func _place_command_furniture(cx: float, cz: float,
		bw: float, bd: float, wt: float) -> void:
	var rng = RandomNumberGenerator.new()
	rng.seed = 0xC0DE_BABE
	var iw = bw - wt * 2.0
	var id_ = bd - wt * 2.0
	var mg = 0.5
	# Place several heavy cover pieces
	for _i in range(6):
		var rx = rng.randf_range(-iw * 0.5 + mg, iw * 0.5 - mg)
		var rz = rng.randf_range(-id_ * 0.5 + mg, id_ * 0.5 - mg)
		match rng.randi() % 3:
			0: _place_crate( cx + rx, cz + rz, rng.randf_range(0.0, TAU), true)
			1: _place_table( cx + rx, cz + rz, rng.randf_range(0.0, TAU), true)
			2: _place_barrel(cx + rx, cz + rz, true)

func _place_intel_item(px: float, pz: float) -> MeshInstance3D:
	var mat = StandardMaterial3D.new()
	mat.albedo_color              = Color(0.05, 0.70, 1.00)
	mat.emission_enabled          = true
	mat.emission                  = Color(0.05, 0.70, 1.00)
	mat.emission_energy_multiplier = 4.0
	mat.shading_mode              = BaseMaterial3D.SHADING_MODE_UNSHADED
	var bm = BoxMesh.new()
	bm.size     = Vector3(0.42, 0.42, 0.42)
	bm.material = mat
	var mi = MeshInstance3D.new()
	mi.mesh     = bm
	mi.position = Vector3(px, 0.72, pz)
	add_child(mi)
	return mi

func _place_rescue_item(px: float, pz: float) -> MeshInstance3D:
	# Green glowing capsule — represents the trapped agent
	var mat = StandardMaterial3D.new()
	mat.albedo_color              = Color(0.15, 0.95, 0.35)
	mat.emission_enabled          = true
	mat.emission                  = Color(0.10, 0.80, 0.25)
	mat.emission_energy_multiplier = 3.5
	mat.shading_mode              = BaseMaterial3D.SHADING_MODE_UNSHADED
	var cm = CapsuleMesh.new()
	cm.radius   = 0.22
	cm.height   = 0.90
	cm.material = mat
	var mi = MeshInstance3D.new()
	mi.mesh     = cm
	mi.position = Vector3(px, 0.55, pz)
	add_child(mi)
	return mi

func _place_sabotage_target(px: float, pz: float) -> MeshInstance3D:
	# Red/orange pulsing device — represents the sabotage target
	var mat = StandardMaterial3D.new()
	mat.albedo_color              = Color(0.85, 0.20, 0.05)
	mat.emission_enabled          = true
	mat.emission                  = Color(1.00, 0.35, 0.0)
	mat.emission_energy_multiplier = 5.0
	mat.shading_mode              = BaseMaterial3D.SHADING_MODE_UNSHADED
	var bm = BoxMesh.new()
	bm.size     = Vector3(0.55, 0.38, 0.38)
	bm.material = mat
	var mi = MeshInstance3D.new()
	mi.mesh     = bm
	mi.position = Vector3(px, 0.50, pz)
	add_child(mi)
	return mi

# ---- Typed cluster finder (armory / barracks / prison) ----------------------

func _find_cluster_typed(tx: int, ty: int, terrain: String,
		visited: Dictionary) -> Dictionary:
	var w = 0
	while tx + w < GameWorld.width and w < 8:
		var t = _tile_at(tx + w, ty)
		if t == null or t.terrain != terrain or visited.has(_key(tx + w, ty)):
			break
		w += 1
	w = maxi(w, 1)

	var h = 1
	while ty + h < GameWorld.height and h < 8:
		var row_ok = true
		for xi in range(w):
			var t = _tile_at(tx + xi, ty + h)
			if t == null or t.terrain != terrain or visited.has(_key(tx + xi, ty + h)):
				row_ok = false
				break
		if not row_ok:
			break
		h += 1

	for yi in range(h):
		for xi in range(w):
			visited[_key(tx + xi, ty + yi)] = true
	return {"tx": tx, "ty": ty, "w": w, "h": h}


# ---- Armory -----------------------------------------------------------------
# A fortified concrete block — thick walls, tall, dark steel-blue.
# One door on the south face; no windows.

func _make_armory(tx: int, ty: int, w: int, h: int) -> void:
	var cx  = (tx + w * 0.5) * TS
	var cz  = (ty + h * 0.5) * TS
	var bw  = w * TS - 0.08
	var bd  = h * TS - 0.08
	var hw  = bw * 0.5
	var hd  = bd * 0.5
	var wt  = 0.42
	var wh  = 3.8
	var dw  = 1.6
	var dh  = 2.4
	var mat = _mats["armory_wall"]

	# Walls — single door on south face only
	_house_wall(cx,            cz - hd + wt * 0.5, wh, wt, bw, true,  false, dw, dh, mat)
	_house_wall(cx,            cz + hd - wt * 0.5, wh, wt, bw, true,  true,  dw, dh, mat)
	_house_wall(cx + hw - wt * 0.5, cz,            wh, wt, bd, false, false, dw, dh, mat)
	_house_wall(cx - hw + wt * 0.5, cz,            wh, wt, bd, false, false, dw, dh, mat)

	# Interior
	var fi    = MeshInstance3D.new()
	var fmesh = PlaneMesh.new()
	fmesh.size     = Vector2(bw - wt * 2.0, bd - wt * 2.0)
	fmesh.material = _mats["armory_floor"]
	fi.mesh     = fmesh
	fi.position = Vector3(cx, 0.02 + _terrain_y, cz)
	add_child(fi)

	# Flat roof (always visible — fortified, no roof-hide mechanic needed)
	var ri    = MeshInstance3D.new()
	var rmesh = BoxMesh.new()
	rmesh.size     = Vector3(bw + 0.05, 0.22, bd + 0.05)
	rmesh.material = mat
	ri.mesh     = rmesh
	ri.position = Vector3(cx, wh + 0.11 + _terrain_y, cz)
	add_child(ri)

	# Interior — weapon racks (crates in a row)
	var rng = RandomNumberGenerator.new()
	rng.seed = (tx * 91267) ^ (ty * 53891)
	var iw = bw - wt * 2.0
	var id_ = bd - wt * 2.0
	for _i in range(4):
		var rx = rng.randf_range(-iw * 0.4, iw * 0.4)
		var rz = rng.randf_range(-id_ * 0.4, id_ * 0.4)
		_place_crate(cx + rx, cz + rz, rng.randf_range(0.0, TAU))
	_place_interior_lights(cx, cz, bw, bd, wh - 0.50, 0.9, Color(0.65, 0.90, 0.65))


# ---- Warehouse --------------------------------------------------------------
# Tall corrugated-metal storage shed.  Big open interior, wide roller door on
# the south face (plus a north door on larger units), crates/barrels inside,
# overhead industrial lighting.  Roof hides when the player is inside.

func _make_warehouse(tx: int, ty: int, w: int, h: int) -> void:
	var cx  = (tx + w * 0.5) * TS
	var cz  = (ty + h * 0.5) * TS
	var bw  = w * TS - 0.08
	var bd  = h * TS - 0.08
	var hw  = bw * 0.5
	var hd  = bd * 0.5
	var wt  = 0.34
	var wh  = 4.6                      # tall — warehouses tower over houses
	var dw  = 2.8                      # wide roller door
	var dh  = 3.2
	var mat = _mats["warehouse"]
	# Through-access on big units: door on south, and north too when wide enough.
	var north_door := (w >= 5 or h >= 5)

	# Walls
	_house_wall(cx,            cz - hd + wt * 0.5, wh, wt, bw, true,  north_door, dw, dh, mat)
	_house_wall(cx,            cz + hd - wt * 0.5, wh, wt, bw, true,  true,       dw, dh, mat)
	_house_wall(cx + hw - wt * 0.5, cz,            wh, wt, bd, false, false,      dw, dh, mat)
	_house_wall(cx - hw + wt * 0.5, cz,            wh, wt, bd, false, false,      dw, dh, mat)

	# Interior concrete floor
	var fi    = MeshInstance3D.new()
	var fmesh = PlaneMesh.new()
	fmesh.size     = Vector2(bw - wt * 2.0, bd - wt * 2.0)
	fmesh.material = _mats["concrete"]
	fi.mesh     = fmesh
	fi.position = Vector3(cx, 0.02 + _terrain_y, cz)
	add_child(fi)

	# Flat roof — registered for the hide-when-inside mechanic.
	var tile_set: Array = []
	for yi in range(h):
		for xi in range(w):
			tile_set.append(Vector2i(tx + xi, ty + yi))
	var ri    = MeshInstance3D.new()
	var rmesh = BoxMesh.new()
	rmesh.size     = Vector3(bw + 0.05, 0.16, bd + 0.05)
	rmesh.material = _mats["rooftop"]
	ri.mesh     = rmesh
	ri.position = Vector3(cx, wh + 0.08 + _terrain_y, cz)
	add_child(ri)
	_roofs.append({"node": ri, "tiles": tile_set})

	# Interior stock — rows of crates and a few barrels.
	var rng = RandomNumberGenerator.new()
	rng.seed = (tx * 73421) ^ (ty * 19237)
	var iw = bw - wt * 2.0
	var id_ = bd - wt * 2.0
	var crate_n: int = clampi(int(w * h / 3), 3, 10)
	for _i in range(crate_n):
		var rx = rng.randf_range(-iw * 0.42, iw * 0.42)
		var rz = rng.randf_range(-id_ * 0.42, id_ * 0.42)
		if rng.randf() < 0.75:
			_place_crate(cx + rx, cz + rz, rng.randf_range(0.0, TAU))
		else:
			_place_barrel(cx + rx, cz + rz)
	# Overhead industrial lighting — cool white.
	_place_interior_lights(cx, cz, bw, bd, wh - 0.45, 1.0, Color(0.85, 0.90, 1.0))


# ---- Barracks ---------------------------------------------------------------
# Long military accommodation block — low profile, multiple entry points.

func _make_barracks(tx: int, ty: int, w: int, h: int) -> void:
	var cx  = (tx + w * 0.5) * TS
	var cz  = (ty + h * 0.5) * TS
	var bw  = w * TS - 0.08
	var bd  = h * TS - 0.08
	var hw  = bw * 0.5
	var hd  = bd * 0.5
	var wt  = 0.26
	var wh  = 2.6
	var dw  = 1.4
	var dh  = 2.1
	var mat = _mats["barracks_wall"]

	# Walls — doors on north and south (both long faces)
	_house_wall(cx,            cz - hd + wt * 0.5, wh, wt, bw, true,  true,  dw, dh, mat)
	_house_wall(cx,            cz + hd - wt * 0.5, wh, wt, bw, true,  true,  dw, dh, mat)
	_house_wall(cx + hw - wt * 0.5, cz,            wh, wt, bd, false, false, dw, dh, mat)
	_house_wall(cx - hw + wt * 0.5, cz,            wh, wt, bd, false, false, dw, dh, mat)

	# Interior floor
	var fi    = MeshInstance3D.new()
	var fmesh = PlaneMesh.new()
	fmesh.size     = Vector2(bw - wt * 2.0, bd - wt * 2.0)
	fmesh.material = _mats["barracks_floor"]
	fi.mesh     = fmesh
	fi.position = Vector3(cx, 0.02 + _terrain_y, cz)
	add_child(fi)

	# Low flat roof — hidden when player is inside
	var ri    = MeshInstance3D.new()
	var rmesh = BoxMesh.new()
	rmesh.size     = Vector3(bw + 0.04, 0.14, bd + 0.04)
	rmesh.material = _mats["barracks_roof"]
	ri.mesh     = rmesh
	ri.position = Vector3(cx, wh + 0.07 + _terrain_y, cz)
	add_child(ri)

	var tile_set: Array = []
	for yi in range(h):
		for xi in range(w):
			tile_set.append(Vector2i(tx + xi, ty + yi))
	_roofs.append({"node": ri, "tiles": tile_set})

	# Bunk beds (pairs of stacked crates/tables)
	var rng = RandomNumberGenerator.new()
	rng.seed = (tx * 73127) ^ (ty * 41941)
	var iw  = bw - wt * 2.0
	var id_ = bd - wt * 2.0
	var bunks = maxi(3, h + w - 1)
	for _i in range(bunks):
		var rx = rng.randf_range(-iw * 0.4, iw * 0.4)
		var rz = rng.randf_range(-id_ * 0.4, id_ * 0.4)
		_place_table(cx + rx, cz + rz, rng.randf_range(0.0, TAU))
	_place_interior_lights(cx, cz, bw, bd, wh - 0.40, 1.1, Color(0.95, 0.90, 0.75))


# ---- Prison -----------------------------------------------------------------
# Heavy concrete cell block — thick walls, barred windows, single entry.

func _make_prison(tx: int, ty: int, w: int, h: int) -> void:
	var cx  = (tx + w * 0.5) * TS
	var cz  = (ty + h * 0.5) * TS
	var bw  = w * TS - 0.08
	var bd  = h * TS - 0.08
	var hw  = bw * 0.5
	var hd  = bd * 0.5
	var wt  = 0.44
	var wh  = 3.4
	var dw  = 1.6
	var dh  = 2.2
	var mat = _mats["prison_wall"]

	# Walls — single door on south face
	_house_wall(cx,            cz - hd + wt * 0.5, wh, wt, bw, true,  false, dw, dh, mat)
	_house_wall(cx,            cz + hd - wt * 0.5, wh, wt, bw, true,  true,  dw, dh, mat)
	_house_wall(cx + hw - wt * 0.5, cz,            wh, wt, bd, false, false, dw, dh, mat)
	_house_wall(cx - hw + wt * 0.5, cz,            wh, wt, bd, false, false, dw, dh, mat)

	# Barred windows — thin vertical bars across the upper portion of each wall
	var bar_mat = _mats["prison_bars"]
	var bar_h   = 0.70
	var bar_y   = wh * 0.65
	var bar_w   = 0.06

	# North and south window bars
	for sign_z in [-1, 1]:
		var wz = cz + sign_z * (hd - wt * 0.5)
		for bi in range(-1, 2):
			var bx_pos = cx + bi * (bw * 0.22)
			_make_wall_box(bx_pos, bar_y, wz, bar_w, bar_h, wt + 0.02, bar_mat, false)

	# Interior floor
	var fi    = MeshInstance3D.new()
	var fmesh = PlaneMesh.new()
	fmesh.size     = Vector2(bw - wt * 2.0, bd - wt * 2.0)
	fmesh.material = _mats["prison_floor"]
	fi.mesh     = fmesh
	fi.position = Vector3(cx, 0.02 + _terrain_y, cz)
	add_child(fi)

	# Heavy flat roof
	var ri    = MeshInstance3D.new()
	var rmesh = BoxMesh.new()
	rmesh.size     = Vector3(bw + 0.05, 0.24, bd + 0.05)
	rmesh.material = mat
	ri.mesh     = rmesh
	ri.position = Vector3(cx, wh + 0.12 + _terrain_y, cz)
	add_child(ri)

	# Interior — a few barrels suggesting cells
	var rng = RandomNumberGenerator.new()
	rng.seed = (tx * 61819) ^ (ty * 37423)
	var iw  = bw - wt * 2.0
	var id_ = bd - wt * 2.0
	for _i in range(3):
		var rx = rng.randf_range(-iw * 0.35, iw * 0.35)
		var rz = rng.randf_range(-id_ * 0.35, id_ * 0.35)
		_place_barrel(cx + rx, cz + rz)
	_place_interior_lights(cx, cz, bw, bd, wh - 0.50, 1.2, Color(0.95, 0.95, 1.0))


# ---- Sandbag barrier --------------------------------------------------------
# Low stacked-bag visual — no collision (cover is handled via Tile.cover_value).

func _make_sandbag_barrier(cx: float, cz: float) -> void:
	# A small compact sandbag position — three bags wide, two rows tall.
	# Occupies roughly 1.4 m × 0.9 m, centred on the tile.
	var mat  = _mats["sandbag"]
	var bw   = 0.46   # individual bag width
	var bd   = 0.34   # bag depth
	var bh   = 0.20   # bag height
	var gap  = 0.04   # gap between bags

	# Bottom row: three bags side by side
	for i in range(3):
		var ox = (i - 1) * (bw + gap)
		var mi   = MeshInstance3D.new()
		var mesh = BoxMesh.new()
		mesh.size     = Vector3(bw, bh, bd)
		mesh.material = mat
		mi.mesh     = mesh
		mi.position = Vector3(cx + ox, _terrain_y + bh * 0.5, cz)
		add_child(mi)

	# Top row: two bags offset (staggered, like real sandbags)
	for i in range(2):
		var ox = (i - 0.5) * (bw + gap)
		var mi   = MeshInstance3D.new()
		var mesh = BoxMesh.new()
		mesh.size     = Vector3(bw, bh * 0.9, bd * 0.9)
		mesh.material = mat
		mi.mesh     = mesh
		mi.position = Vector3(cx + ox, _terrain_y + bh + bh * 0.45, cz)
		add_child(mi)


# ---- Windows -----------------------------------------------------------------
# Fake window panels: a dark glass box overlaid on a wall face, plus a thin
# frame around it.  Purely visual — no collision.
#
# wx,wz   = wall segment centre (same coords passed to _house_wall)
# wall_h  = wall height
# wt      = wall thickness
# along_x = true → wall runs along X (faces ±Z); false → runs along Z (faces ±X)
# has_door = skip windows if this segment has a door

func _add_windows(wx: float, wz: float, wall_len: float, wall_h: float,
		wt: float, along_x: bool, has_door: bool,
		floor_y: float = 0.0, win_count: int = -1) -> void:
	if has_door:
		return
	var win_w: float = 0.82
	var win_h: float = 0.68
	var win_y: float = floor_y + 1.30           # window sill height above floor
	var win_cy: float = win_y + win_h * 0.5
	var protrude: float = wt * 0.5 + 0.03       # place on outer face
	var count: int = win_count if win_count >= 0 else maxi(1, int(wall_len / 3.5))
	var spacing: float = wall_len / (count + 1)
	for i in range(count):
		var along_off: float = -wall_len * 0.5 + spacing * (i + 1)
		var glass = MeshInstance3D.new()
		var gm    = BoxMesh.new()
		gm.size   = Vector3(win_w if along_x else wt + 0.06,
							win_h,
							wt + 0.06 if along_x else win_w)
		gm.material = _mats["window"]
		glass.mesh = gm
		if along_x:
			glass.position = Vector3(wx + along_off, win_cy, wz)
		else:
			glass.position = Vector3(wx, win_cy, wz + along_off)
		add_child(glass)

		# Thin frame
		var fr   = MeshInstance3D.new()
		var fm   = BoxMesh.new()
		fm.size  = Vector3((win_w + 0.10) if along_x else wt + 0.04,
						   win_h + 0.10,
						   wt + 0.04 if along_x else (win_w + 0.10))
		fm.material = _mats["window_frame"]
		fr.mesh  = fm
		# Place frame flush against outer wall face (slight Z/X offset depending on orientation)
		if along_x:
			fr.position = Vector3(wx + along_off, win_cy, wz + sign(wz) * protrude * 0.5)
		else:
			fr.position = Vector3(wx + sign(wx) * protrude * 0.5, win_cy, wz + along_off)
		add_child(fr)

# ---- Civic buildings ---------------------------------------------------------

# Simple civic box building (town_hall / police / clinic).  Walls + flat roof +
# one signature element per type.  No interior detail yet.
func _make_civic(tx: int, ty: int, w: int, h: int, kind: String) -> void:
	var cx  = (tx + w * 0.5) * TS
	var cz  = (ty + h * 0.5) * TS
	var bw  = w * TS - 0.08
	var bd  = h * TS - 0.08
	var hw  = bw * 0.5
	var hd  = bd * 0.5
	var wt  = 0.36
	var wh: float = 4.2
	if kind == "town_hall": wh = 5.6   # civic landmark — taller
	elif kind == "clinic":  wh = 3.6
	elif kind == "bar":     wh = 3.4
	var mat     := _mats[kind] as StandardMaterial3D
	var roofmat := _mats.get(kind + "_roof", mat) as StandardMaterial3D

	# Walls — door on the south face.
	_house_wall(cx,                 cz - hd + wt * 0.5, wh, wt, bw, true,  false, 1.8, 2.4, mat)
	_house_wall(cx,                 cz + hd - wt * 0.5, wh, wt, bw, true,  true,  1.8, 2.4, mat)
	_house_wall(cx + hw - wt * 0.5, cz,                 wh, wt, bd, false, false, 1.8, 2.4, mat)
	_house_wall(cx - hw + wt * 0.5, cz,                 wh, wt, bd, false, false, 1.8, 2.4, mat)

	# Interior floor.
	var fi    = MeshInstance3D.new()
	var fmesh = PlaneMesh.new()
	fmesh.size     = Vector2(bw - wt * 2.0, bd - wt * 2.0)
	fmesh.material = roofmat
	fi.mesh     = fmesh
	fi.position = Vector3(cx, 0.02 + _terrain_y, cz)
	add_child(fi)

	# Flat roof.
	var ri    = MeshInstance3D.new()
	var rmesh = BoxMesh.new()
	rmesh.size     = Vector3(bw + 0.05, 0.20, bd + 0.05)
	rmesh.material = roofmat
	ri.mesh     = rmesh
	ri.position = Vector3(cx, wh + 0.10 + _terrain_y, cz)
	add_child(ri)

	# Signature element.
	match kind:
		"town_hall":
			# Shallow dome on the roof.
			var dome = MeshInstance3D.new()
			var dm   = SphereMesh.new()
			dm.radius = minf(bw, bd) * 0.22
			dm.height = dm.radius * 1.4
			dm.material = roofmat
			dome.mesh = dm
			dome.position = Vector3(cx, wh + 0.20 + dm.height * 0.5 + _terrain_y, cz)
			add_child(dome)
		"clinic":
			# Red cross flat on the roof.
			var cross_mat := _mats["cross_red"] as StandardMaterial3D
			var cross_y: float = wh + 0.22 + _terrain_y
			for bar in [Vector3(1.4, 0.10, 0.45), Vector3(0.45, 0.10, 1.4)]:
				var cmi = MeshInstance3D.new()
				var cbm = BoxMesh.new()
				cbm.size     = bar
				cbm.material = cross_mat
				cmi.mesh     = cbm
				cmi.position = Vector3(cx, cross_y, cz)
				add_child(cmi)
		"bar":
			# Glowing neon sign on the front (south) wall.
			var sign_mat := StandardMaterial3D.new()
			sign_mat.albedo_color     = _mats["bar_sign"].albedo_color
			sign_mat.emission_enabled = true
			sign_mat.emission         = _mats["bar_sign"].albedo_color
			sign_mat.emission_energy_multiplier = 2.5
			sign_mat.shading_mode     = BaseMaterial3D.SHADING_MODE_UNSHADED
			var sgn = MeshInstance3D.new()
			var sgm = BoxMesh.new()
			sgm.size     = Vector3(1.6, 0.5, 0.12)
			sgm.material = sign_mat
			sgn.mesh     = sgm
			sgn.position = Vector3(cx, wh * 0.7 + _terrain_y, cz + bd * 0.5)
			add_child(sgn)

	_place_interior_lights(cx, cz, bw, bd, wh - 0.5, 0.9, Color(0.9, 0.92, 1.0))


# Church — cream nave plus a tall bell tower with a REACHABLE belfry platform
# (a strategic vantage point higher than ordinary buildings) and a spire above.
func _make_church(tx: int, ty: int, w: int, h: int) -> void:
	var cx  = (tx + w * 0.5) * TS
	var cz  = (ty + h * 0.5) * TS
	var bw  = w * TS - 0.08
	var bd  = h * TS - 0.08
	var hw  = bw * 0.5
	var hd  = bd * 0.5
	var wt  = 0.36
	var nave_h: float = 5.0
	var mat     := _mats["church"] as StandardMaterial3D
	var roofmat := _mats["church_roof"] as StandardMaterial3D

	# --- Nave (main hall) — door on the south face. ---
	_house_wall(cx,                 cz + hd - wt * 0.5, nave_h, wt, bw, true,  true,  2.0, 2.8, mat)
	_house_wall(cx + hw - wt * 0.5, cz,                 nave_h, wt, bd, false, false, 2.0, 2.8, mat)
	_house_wall(cx - hw + wt * 0.5, cz,                 nave_h, wt, bd, false, false, 2.0, 2.8, mat)
	var fi    = MeshInstance3D.new()
	var fmesh = PlaneMesh.new()
	fmesh.size     = Vector2(bw - wt * 2.0, bd - wt * 2.0)
	fmesh.material = roofmat
	fi.mesh     = fmesh
	fi.position = Vector3(cx, 0.02 + _terrain_y, cz)
	add_child(fi)
	# Nave roof.
	var ri    = MeshInstance3D.new()
	var rmesh = BoxMesh.new()
	rmesh.size     = Vector3(bw + 0.05, 0.18, bd + 0.05)
	rmesh.material = roofmat
	ri.mesh     = rmesh
	ri.position = Vector3(cx, nave_h + 0.09 + _terrain_y, cz)
	add_child(ri)

	# --- Bell tower at the north end. ---
	var tower_s: float = minf(bw, 3.0 * TS) * 0.9      # tower footprint side
	var tcx: float = cx
	var tcz: float = cz - hd + tower_s * 0.5 + wt
	var belfry_y: float = 10.0                         # platform top — above most buildings
	var thw: float = tower_s * 0.5

	# Tower walls (north wall of nave doubles as tower back).
	# NOTE: y args are LOCAL (above the building pad); _make_wall_box / _make_slab_piece
	# add _terrain_y themselves, so do NOT add it again here (that bug floated the whole
	# tower off the nave on sloped sites).
	_make_wall_box(tcx,        belfry_y * 0.5, tcz - thw, tower_s, belfry_y, wt, mat)  # north
	_make_wall_box(tcx,        belfry_y * 0.5, tcz + thw, tower_s, belfry_y, wt, mat)  # south
	_make_wall_box(tcx - thw,  belfry_y * 0.5, tcz, wt, belfry_y, tower_s, mat)        # west
	_make_wall_box(tcx + thw,  belfry_y * 0.5, tcz, wt, belfry_y, tower_s, mat)        # east

	# Belfry platform slab (walkable, nav source).
	_make_slab_piece(tcx, tcz, tower_s, tower_s, belfry_y + 0.12, 0.24, roofmat)
	# Low parapet around the belfry (waist height, open above = vantage).
	var par_h: float = 0.9
	var par_y: float = belfry_y + 0.24 + par_h * 0.5
	_make_wall_box(tcx,       par_y, tcz - thw, tower_s, par_h, 0.16, mat)
	_make_wall_box(tcx,       par_y, tcz + thw, tower_s, par_h, 0.16, mat)
	_make_wall_box(tcx - thw, par_y, tcz, 0.16, par_h, tower_s, mat)
	_make_wall_box(tcx + thw, par_y, tcz, 0.16, par_h, tower_s, mat)

	# Spire — square pyramid above the belfry (visual landmark).
	var spire = MeshInstance3D.new()
	var sm    = CylinderMesh.new()
	sm.top_radius      = 0.0
	sm.bottom_radius   = tower_s * 0.72
	sm.height          = 4.5
	sm.radial_segments = 4
	sm.material        = roofmat
	spire.mesh     = sm
	spire.rotation.y = deg_to_rad(45.0)
	spire.position = Vector3(tcx, belfry_y + 0.24 + par_h + sm.height * 0.5 + _terrain_y, tcz)
	add_child(spire)

	# --- Reachable stair: ground → belfry, inside the tower. ---
	var st_run: float = tower_s - wt - 0.6
	var st_x:   float = tcx
	var st_z_bottom: float = tcz + thw - wt - 0.4
	_make_staircase(Vector3(st_x, _terrain_y, st_z_bottom), belfry_y, st_run,
		minf(tower_s - wt * 2.0, 1.6), 0.0)

	_place_interior_lights(cx, cz, bw, bd, nave_h - 0.5, 0.9, Color(1.0, 0.92, 0.78))


# ---- Staircase ---------------------------------------------------------------
# A single solid ramp (StaticBody3D + tilted BoxShape) for player traversal.
# bottom_pos: 3D world position of the lower end centre (at ground level).
# rise: vertical climb (metres).  run: horizontal length along ramp direction.
# width: staircase lateral width.  yaw: rotation around Y (0 = runs along -Z).

func _make_staircase(bottom_pos: Vector3, rise: float, run: float,
		width: float, yaw: float = 0.0, add_nav_link: bool = true) -> void:
	var hyp: float  = sqrt(rise * rise + run * run)
	var angle: float = atan2(rise, run)   # pitch up from horizontal

	var body = StaticBody3D.new()
	body.add_to_group("nav_source")
	var cs  = CollisionShape3D.new()
	var bsh = BoxShape3D.new()
	bsh.size = Vector3(width, 0.28, hyp)
	cs.shape = bsh
	body.add_child(cs)
	var mi = MeshInstance3D.new()
	var bm = BoxMesh.new()
	bm.size     = Vector3(width, 0.28, hyp)
	bm.material = _mats["stair"]
	mi.mesh = bm
	body.add_child(mi)

	# Centre the ramp: bottom is at floor level, top is at rise above floor.
	body.position = Vector3(
		bottom_pos.x,
		bottom_pos.y + rise * 0.5,
		bottom_pos.z - run * 0.5     # runs in -Z direction by default
	)
	body.rotation = Vector3(angle, yaw, 0.0)   # +angle: south end low, north end high
	add_child(body)

	# Handrail post at top and bottom (visual only)
	for end_t in [0.0, 1.0]:
		var rail_x: float = bottom_pos.x + width * 0.5 + 0.04
		var rail_y: float = bottom_pos.y + rise * end_t + 1.0
		var rail_z: float = bottom_pos.z - run * end_t
		var post = MeshInstance3D.new()
		var pm   = BoxMesh.new()
		pm.size  = Vector3(0.08, 0.9, 0.08)
		pm.material = _mats["stair"]
		post.mesh = pm
		post.position = Vector3(rail_x, rail_y + 0.45, rail_z)
		add_child(post)

	# NavigationLink3D — explicitly connects the two floor surfaces so guards
	# can pathfind between floors without relying on the nav mesh voxel bake
	# bridging the ramp geometry perfectly (which it often fails to do).
	# start/end positions are in this node's local space; since World3D sits at
	# the world origin the values are effectively world coordinates.
	# Roof-access stairs skip this (add_nav_link=false) to keep the rooftop
	# player-only — the 50° slope already exceeds the nav mesh max slope.
	if add_nav_link:
		var link = NavigationLink3D.new()
		link.bidirectional  = true
		# Bottom: 0.5 m south of stair base, on the lower floor surface
		link.start_position = Vector3(bottom_pos.x, bottom_pos.y + 0.05, bottom_pos.z + 0.5)
		# Top: 0.5 m past the stair head, on the upper floor surface
		link.end_position   = Vector3(bottom_pos.x, bottom_pos.y + rise + 0.05, bottom_pos.z - run - 0.5)
		add_child(link)

		# Register with GameWorld so the belief system knows where floors connect.
		var ts: float = Constants.TILE_SIZE
		var stair_tile := Vector2i(
			int(bottom_pos.x / ts),
			int(bottom_pos.z / ts)
		)
		GameWorld.register_staircase(stair_tile, bottom_pos.y, bottom_pos.y + rise)

# ---- Interior lighting -------------------------------------------------------
# Places OmniLight3D fixtures near the ceiling inside a building footprint.
# Scales light count with floor area; color tints buildings by type.

func _place_interior_lights(cx: float, cz: float, bw: float, bd: float,
		light_y: float, energy: float = 1.2,
		color: Color = Color(1.0, 0.92, 0.78)) -> void:
	var iw:   float = bw * 0.5 - 0.5
	var id_:  float = bd * 0.5 - 0.5
	var area: float = bw * bd
	var offsets: Array
	if area < 30.0:
		offsets = [Vector2(0.0, 0.0)]
	elif area < 80.0:
		offsets = [Vector2(-iw * 0.40, -id_ * 0.40), Vector2(iw * 0.40, id_ * 0.40)]
	else:
		offsets = [
			Vector2(-iw * 0.45, -id_ * 0.45),
			Vector2( iw * 0.45, -id_ * 0.45),
			Vector2(-iw * 0.45,  id_ * 0.45),
			Vector2( iw * 0.45,  id_ * 0.45),
		]
	for off in offsets:
		var omni = OmniLight3D.new()
		omni.light_color  = color
		omni.light_energy = 0.0   # starts off; _cull_interior_lights energises near ones
		omni.omni_range   = maxf(bw, bd) * 0.70
		omni.position     = Vector3(cx + off.x, light_y, cz + off.y)
		add_child(omni)
		_interior_lights.append({"light": omni, "energy": energy})

# ---- Second story shell ------------------------------------------------------
# Builds walls + floor slab + flat rooftop + parapet for a second floor.
# floor_y: y coordinate of the second floor slab top surface.
# Returns the y of the rooftop surface for further stacking.

func _make_upper_story(cx: float, cz: float, bw: float, bd: float,
		floor_y: float, story_h: float, wt: float,
		mat: StandardMaterial3D, with_doors: bool,
		tile_set: Array, slab_hole: Dictionary = {}) -> float:
	var hw: float     = bw * 0.5
	var hd: float     = bd * 0.5
	var slab_t: float = 0.28
	var slab_y: float = floor_y - slab_t * 0.5
	var floor_mat: StandardMaterial3D = _mats["command_floor"]

	# Floor slab — visible from below as ceiling, walkable from above.
	# When slab_hole is given, four pieces leave a stairwell opening.
	if slab_hole.is_empty():
		_make_slab_piece(cx, cz, bw, bd, slab_y, slab_t, floor_mat)
	else:
		var hx: float   = slab_hole.get("cx", cx)
		var hz: float   = slab_hole.get("cz", cz)
		var h_hw: float = slab_hole.get("w", 1.6) * 0.5
		var h_hd: float = slab_hole.get("d", 1.8) * 0.5
		# Left strip (west of hole, full building depth)
		var ls_w: float = (hx - h_hw) - (cx - hw)
		_make_slab_piece((cx - hw) + ls_w * 0.5, cz, ls_w, bd, slab_y, slab_t, floor_mat)
		# Right strip (east of hole, full building depth)
		var rs_w: float = (cx + hw) - (hx + h_hw)
		_make_slab_piece((hx + h_hw) + rs_w * 0.5, cz, rs_w, bd, slab_y, slab_t, floor_mat)
		# Front piece (south of hole, middle column only)
		var fp_d: float = (hz - h_hd) - (cz - hd)
		_make_slab_piece(hx, (cz - hd) + fp_d * 0.5, h_hw * 2.0, fp_d, slab_y, slab_t, floor_mat)
		# Back piece (north of hole, middle column only)
		var bp_d: float = (cz + hd) - (hz + h_hd)
		_make_slab_piece(hx, (hz + h_hd) + bp_d * 0.5, h_hw * 2.0, bp_d, slab_y, slab_t, floor_mat)

	# Second-story walls with real window openings
	_wall_with_windows(cx,                 cz - hd + wt * 0.5, floor_y, story_h, wt, bw, true,  with_doors, 2.0, 1.0, mat)
	_wall_with_windows(cx,                 cz + hd - wt * 0.5, floor_y, story_h, wt, bw, true,  with_doors, 2.0, 1.0, mat)
	_wall_with_windows(cx + hw - wt * 0.5, cz,                 floor_y, story_h, wt, bd, false, false,       2.0, 1.0, mat)
	_wall_with_windows(cx - hw + wt * 0.5, cz,                 floor_y, story_h, wt, bd, false, false,       2.0, 1.0, mat)

	# Interior floor surface (visual) — omit when hole is present; slab tops are visible
	if slab_hole.is_empty():
		var fi    = MeshInstance3D.new()
		var fmesh = PlaneMesh.new()
		fmesh.size     = Vector2(bw - wt * 2.0, bd - wt * 2.0)
		fmesh.material = _mats["command_floor"]
		fi.mesh     = fmesh
		fi.position = Vector3(cx, floor_y + 0.02 + _terrain_y, cz)
		add_child(fi)

	var roof_y: float = floor_y + story_h

	# ── Roof access staircase params (computed first so the slab knows the hole) ─
	# 50° slope: steep enough that the nav mesh (max 45°) won't route guards up it,
	# but traversable by the player once floor_max_angle is raised to 50°.
	var rss_angle: float = 50.0
	var rss_width: float = 1.0
	# Correct rise so ramp surface meets the slab top (roof_y + 0.22) exactly
	var rss_rise:  float = story_h + 0.22 - 0.14 * cos(deg_to_rad(rss_angle))
	var rss_run:   float = rss_rise / tan(deg_to_rad(rss_angle))
	var rss_x:     float = cx                          # centred on building
	var rss_z_bot: float = cz + hd * 0.25              # south quarter of building — accessible from all sides
	var rss_z_top: float = rss_z_bot - rss_run

	# ── Roof slab: 4 pieces with access hole above the staircase ────────────────
	var rslab_t:   float = 0.22
	var rslab_cy:  float = roof_y + rslab_t * 0.5
	var rslab_mat: StandardMaterial3D = _mats["rooftop"]
	var rh_w:  float = rss_width + 0.60   # hole width  (1.60 m — clears player capsule)
	var rh_d:  float = rss_run   + 0.60   # hole depth  (stair run + 0.60 m margin)
	var rh_cx: float = rss_x
	var rh_cz: float = rss_z_top + rh_d * 0.5 - 0.10  # north edge 0.10 m past stair top
	var rh_hw: float = rh_w * 0.5
	var rh_hd: float = rh_d * 0.5
	var rs_x0: float = cx - hw - 0.05    # slab west edge (matches original solid slab size)
	var rs_x1: float = cx + hw + 0.05    # slab east edge
	var rs_z0: float = cz - hd - 0.05   # slab north edge
	var rs_z1: float = cz + hd + 0.05   # slab south edge
	# Left strip (west of hole, full slab depth)
	var r_ls_w: float = (rh_cx - rh_hw) - rs_x0
	_make_slab_piece(rs_x0 + r_ls_w * 0.5, cz, r_ls_w, rs_z1 - rs_z0, rslab_cy, rslab_t, rslab_mat)
	# Right strip (east of hole, full slab depth)
	var r_rs_w: float = rs_x1 - (rh_cx + rh_hw)
	_make_slab_piece((rh_cx + rh_hw) + r_rs_w * 0.5, cz, r_rs_w, rs_z1 - rs_z0, rslab_cy, rslab_t, rslab_mat)
	# North piece (north of hole, hole-width column)
	var r_np_d: float = (rh_cz - rh_hd) - rs_z0
	_make_slab_piece(rh_cx, rs_z0 + r_np_d * 0.5, rh_w, r_np_d, rslab_cy, rslab_t, rslab_mat)
	# South piece (south of hole, hole-width column)
	var r_sp_d: float = rs_z1 - (rh_cz + rh_hd)
	_make_slab_piece(rh_cx, (rh_cz + rh_hd) + r_sp_d * 0.5, rh_w, r_sp_d, rslab_cy, rslab_t, rslab_mat)

	# Parapet walls around the rooftop perimeter (0.9 m tall)
	var par_h: float = 0.90
	var par_t: float = 0.20
	var par_y: float = roof_y + par_h * 0.5
	_make_wall_box(cx,                    par_y, cz - hd,  bw + par_t, par_h, par_t, mat)
	_make_wall_box(cx,                    par_y, cz + hd,  bw + par_t, par_h, par_t, mat)
	_make_wall_box(cx + hw + par_t * 0.5, par_y, cz,       par_t, par_h, bd,   mat)
	_make_wall_box(cx - hw - par_t * 0.5, par_y, cz,       par_t, par_h, bd,   mat)

	# Roof access staircase — player only (50° exceeds guard nav mesh max slope of 45°).
	# add_nav_link=false keeps the rooftop a guard-free zone.
	_make_staircase(Vector3(rss_x, floor_y + _terrain_y, rss_z_bot), rss_rise, rss_run, rss_width, 0.0, false)

	return roof_y + 0.22   # top surface of roof slab

# ---- Helpers -----------------------------------------------------------------

func _tile_at(x: int, y: int) -> Tile:
	if x < 0 or y < 0 or x >= GameWorld.width or y >= GameWorld.height:
		return null
	return GameWorld.world[y][x] as Tile

func _key(x: int, y: int) -> String:
	return "%d,%d" % [x, y]

# ---- Materials ---------------------------------------------------------------

func _build_materials() -> void:
	var palette: Dictionary = {
		"open":           Color(0.20, 0.28, 0.12),   # lawn / yard grass
		"road":           Color(0.28, 0.26, 0.22),   # asphalt
		"building":       Color(0.44, 0.36, 0.28),
		"wall":           Color(0.36, 0.32, 0.28),
		"rubble":         Color(0.52, 0.42, 0.30),
		"forest":         Color(0.09, 0.17, 0.06),   # dark forest floor
		"alley":          Color(0.16, 0.15, 0.12),
		"market":         Color(0.40, 0.30, 0.18),
		"house_interior": Color(0.24, 0.22, 0.20),
		"house_roof":     Color(0.30, 0.22, 0.16),
		"commercial":     Color(0.50, 0.50, 0.54),   # pale concrete/glass mid-rise
		"commercial_roof":Color(0.26, 0.27, 0.30),
		"crate":          Color(0.55, 0.38, 0.18),
		"barrel":         Color(0.22, 0.30, 0.18),
		"furniture":      Color(0.48, 0.32, 0.18),
		"tree_trunk":     Color(0.26, 0.16, 0.07),   # dark bark
		"foliage_light":  Color(0.18, 0.46, 0.10),   # bright leaf green
		"foliage_dark":   Color(0.08, 0.28, 0.06),   # deep canopy green
		"command_wall":   Color(0.30, 0.30, 0.34),   # grey concrete
		"command_floor":  Color(0.18, 0.18, 0.20),   # dark interior
		# New structure types
		"armory_wall":    Color(0.24, 0.28, 0.42),   # dark steel-blue concrete
		"armory_floor":   Color(0.14, 0.14, 0.20),
		"barracks_wall":  Color(0.26, 0.36, 0.18),   # military olive drab
		"barracks_floor": Color(0.16, 0.20, 0.12),
		"barracks_roof":  Color(0.22, 0.30, 0.14),
		"prison_wall":    Color(0.28, 0.22, 0.30),   # dark stone, slight purple
		"prison_floor":   Color(0.14, 0.12, 0.16),
		"prison_bars":    Color(0.40, 0.38, 0.36),   # oxidised iron
		"sandbag":        Color(0.56, 0.46, 0.26),   # sandy tan
		"window":         Color(0.10, 0.14, 0.20),   # dark glass
		"window_frame":   Color(0.32, 0.30, 0.26),   # pale trim
		"rooftop":        Color(0.22, 0.22, 0.24),   # flat roof surface
		"stair":          Color(0.30, 0.28, 0.26),   # concrete step
		# Industrial / compound terrain
		"concrete":       Color(0.34, 0.34, 0.36),   # pale grey lot
		"dirt":           Color(0.32, 0.26, 0.18),   # packed earth (parking / dock apron)
		"fence":          Color(0.40, 0.40, 0.42),   # chain-link / steel
		"watchtower":     Color(0.30, 0.27, 0.22),   # weathered timber/steel tower
		"warehouse":      Color(0.38, 0.38, 0.40),   # corrugated metal
		"container":      Color(0.50, 0.32, 0.22),   # base rust (varied per-instance)
		"rail":           Color(0.18, 0.17, 0.16),   # dark ballast
		# Rural terrain
		"field":          Color(0.42, 0.52, 0.14),   # crop green / golden stubble
		# Distinct site structures
		"radio_mast":     Color(0.52, 0.52, 0.58),   # galvanised steel lattice
		"silo":           Color(0.70, 0.67, 0.58),   # weathered corrugated metal
		# Civic buildings
		"town_hall":      Color(0.58, 0.55, 0.49),   # pale civic stone
		"town_hall_roof": Color(0.40, 0.38, 0.34),
		"church":         Color(0.80, 0.76, 0.66),   # cream plaster
		"church_roof":    Color(0.34, 0.26, 0.20),   # dark timber spire
		"police":         Color(0.28, 0.34, 0.46),   # blue-grey
		"police_roof":    Color(0.18, 0.22, 0.30),
		"clinic":         Color(0.82, 0.84, 0.85),   # clean white
		"clinic_roof":    Color(0.62, 0.64, 0.66),
		"cross_red":      Color(0.85, 0.15, 0.12),   # clinic cross
		# Major road — darker, wider asphalt than minor roads
		"avenue":         Color(0.20, 0.19, 0.18),
		# Recreation
		"park":           Color(0.22, 0.42, 0.16),   # mown green
		"bar":            Color(0.30, 0.20, 0.22),   # dark plum brick
		"bar_roof":       Color(0.18, 0.12, 0.14),
		"bar_sign":       Color(1.0, 0.45, 0.15),    # warm neon glow
	}
	for key in palette:
		var mat = StandardMaterial3D.new()
		mat.albedo_color = palette[key]
		mat.roughness    = 0.88
		_mats[key] = mat
