extends Node

# Issue an order to a resistance cell. Returns a message string or empty string on failure.
func issue_order(cell: ResistanceCellAgent, order_type: String,
		target_x: int, target_y: int, player: PlayerState) -> String:
	if not order_type in Constants.ORDER_TYPES:
		return "Unknown order type: %s" % order_type

	var new_ord = Order.new(order_type, target_x, target_y)
	cell.add_order(new_ord)

	player.award_xp("command_skill", 10)
	return "Ordered Cell %d [%s]: %s → (%d,%d)" % [
		cell.id, cell.role, order_type, target_x, target_y
	]

# Tick all cells; returns all messages.
func execute_all(world: Array, cells: Array, patrols: Array, player: PlayerState, sim_tick: int) -> Array:
	var messages: Array = []
	for cell in cells:
		var cell_msgs = (cell as ResistanceCellAgent).tick(world, patrols, player, sim_tick)
		messages.append_array(cell_msgs)
	return messages

# Cancel all orders on a cell.
func cancel_orders(cell: ResistanceCellAgent) -> void:
	cell.orders.clear()
