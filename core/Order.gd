class_name Order
extends RefCounted

var order_type: String
var target_x: int
var target_y: int
var ticks_remaining: int
var completed: bool = false

func _init(otype: String, tx: int, ty: int) -> void:
	order_type = otype
	target_x = tx
	target_y = ty
	ticks_remaining = Constants.ORDER_DURATION.get(otype, 1)

func tick() -> bool:
	if completed:
		return true
	ticks_remaining -= 1
	if ticks_remaining <= 0:
		completed = true
	return completed
