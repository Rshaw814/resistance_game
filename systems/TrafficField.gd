extends Node

# TrafficField — a learned "normalcy" map built from where civilians actually
# go, bucketed by time of day.  It answers: "how normal is it for someone to be
# at this tile at this time?"  The suspicion system will read this so blending
# in means matching real civilian foot traffic; deviating from it draws notice.
#
# Storage: BUCKETS time slices × a flat presence accumulator per tile, plus a
# per-bucket sample count.  normalcy() returns the average civilian presence at
# a tile/time (3×3 blurred), so standing near a crowd reads as normal too.

const BUCKETS: int = 6

var _w: int = 0
var _h: int = 0
var _field:   Array          = []   # BUCKETS × PackedFloat32Array (summed presence)
var _samples: PackedInt32Array = PackedInt32Array()


func reset(w: int, h: int) -> void:
	_w = w
	_h = h
	_field = []
	_samples = PackedInt32Array()
	for _b in range(BUCKETS):
		var g := PackedFloat32Array()
		g.resize(w * h)
		g.fill(0.0)
		_field.append(g)
		_samples.append(0)


func bucket_of(tod: float) -> int:
	return clampi(int(tod * BUCKETS), 0, BUCKETS - 1)


# Record current civilian positions into the time-bucket for `tod`.
func record(civilians: Array, tod: float) -> void:
	if _field.is_empty():
		return
	var b: int = bucket_of(tod)
	var g: PackedFloat32Array = _field[b]
	for c_obj in civilians:
		var c = c_obj
		if not c.is_alive():
			continue
		if c.x < 0 or c.x >= _w or c.y < 0 or c.y >= _h:
			continue
		g[c.y * _w + c.x] += 1.0
	_samples[b] += 1


# Average civilian presence at a tile/time (3×3 blurred).  ~0 = nobody is ever
# here at this time (anomalous); higher = busy foot traffic (easy to blend).
func normalcy(tile: Vector2i, tod: float) -> float:
	if _field.is_empty():
		return 0.0
	var b: int = bucket_of(tod)
	var g: PackedFloat32Array = _field[b]
	var s: float = float(maxi(_samples[b], 1))
	var sum: float = 0.0
	var n: int = 0
	for dy in range(-1, 2):
		for dx in range(-1, 2):
			var x: int = tile.x + dx
			var y: int = tile.y + dy
			if x < 0 or x >= _w or y < 0 or y >= _h:
				continue
			sum += g[y * _w + x]
			n += 1
	return (sum / float(maxi(n, 1))) / s


# Warm the field by fast-forwarding civilian schedules for `days` simulated days
# (lightweight: schedule movement only, no threat/combat), so blending works
# from the first frame of play instead of needing a day to fill in.
func prewarm(world: Array, civilians: Array, days: int = 1) -> void:
	if civilians.is_empty():
		return
	var steps: int = GameWorld.DAY_TICKS * days
	for i in range(steps):
		var tod: float = fmod(float(i) / float(GameWorld.DAY_TICKS), 1.0)
		CivilianSystem.schedule_step(world, civilians, tod)
		record(civilians, tod)
