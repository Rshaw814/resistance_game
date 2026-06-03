class_name KnowledgeBase
extends RefCounted

# Sparse map of (x,y) -> IntelRecord. Only tiles ever seen are stored.
var _records: Dictionary = {}  # String key "x,y" -> IntelRecord

func _key(x: int, y: int) -> String:
	return "%d,%d" % [x, y]

func get_record(x: int, y: int) -> IntelRecord:
	return _records.get(_key(x, y), null)

func set_record(x: int, y: int, rec: IntelRecord) -> void:
	_records[_key(x, y)] = rec

func observe(tile: Tile, patrol_ref, tick: int) -> void:
	var k = _key(tile.x, tile.y)
	var rec: IntelRecord = _records.get(k, null)
	if rec == null:
		rec = IntelRecord.new(tile.x, tile.y)
		_records[k] = rec
	rec.update(tile, patrol_ref, tick)

func is_known(x: int, y: int) -> bool:
	var rec = get_record(x, y)
	return rec != null and not rec.is_unknown()

func decay_all(current_tick: int) -> void:
	for rec in _records.values():
		var age = current_tick - rec.tick_observed
		if age > 0:
			rec.decay(age)
		# prune records that have fully faded
		# (leave them in — they represent "I once knew this")

func visible_tiles() -> Array:
	var out: Array = []
	for rec in _records.values():
		if rec.is_fresh():
			out.append(rec)
	return out
