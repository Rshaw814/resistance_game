class_name ResistanceCellAgent
extends RefCounted

var id: int
var x: int
var y: int
var role: String = "fighter"   # scout / fighter / organizer
var morale: float = 0.7        # 0.0–1.0
var equipped: bool = false
var orders: Array = []          # Array of Order

# Knowledge
var knowledge: KnowledgeBase = KnowledgeBase.new()

func _init(aid: int, gx: int, gy: int, arole: String = "fighter") -> void:
	id = aid
	x = gx
	y = gy
	role = arole

func add_order(order: Order) -> void:
	orders.append(order)

func current_order() -> Order:
	if orders.is_empty():
		return null
	return orders[0]

# Returns list of message strings
func tick(world: Array, patrols: Array, player: PlayerState, _sim_tick: int) -> Array:
	var messages: Array = []
	_decay_morale()

	var cur_order: Order = current_order()
	if cur_order != null:
		_execute_order(cur_order, world, patrols, player, messages)
		if cur_order.completed:
			orders.pop_front()
	else:
		_autonomous_behaviour(world, patrols, messages)

	return messages

func _execute_order(cur_order: Order, _world: Array, patrols: Array, player: PlayerState, messages: Array) -> void:
	var done = cur_order.tick()
	match cur_order.order_type:
		"recon":
			messages.append("Cell %d [%s]: scouting (%d,%d)" % [id, role, cur_order.target_x, cur_order.target_y])
			if done:
				messages.append("Cell %d: recon complete." % id)
		"attack":
			messages.append("Cell %d [%s]: engaging target at (%d,%d)" % [id, role, cur_order.target_x, cur_order.target_y])
			if done:
				var cmd_bonus := float(player.command_skill) * 0.02
				var hit = randf() < (0.5 + _role_bonus("combat_bonus") + cmd_bonus)
				if hit:
					var target := _find_patrol_at(cur_order.target_x, cur_order.target_y, patrols)
					if target != null:
						var dmg := randi_range(15, 40)
						target.take_damage(dmg)
						if not target.is_alive():
							GameWorld.record_kill(target)
							GameWorld.patrols.erase(target)
							messages.append("Cell %d: patrol %d eliminated!" % [id, target.id])
						else:
							messages.append("Cell %d: attack successful — guard %d hit (%d HP)." % [id, target.id, target.hp])
					else:
						messages.append("Cell %d: attack — no guard at target position." % id)
				else:
					messages.append("Cell %d: attack failed." % id)
		"recruit":
			if done:
				messages.append("Cell %d: recruited new sympathizers." % id)
		"propaganda":
			if done:
				messages.append("Cell %d: propaganda raised morale." % id)
				morale = minf(1.0, morale + 0.1)
		"sabotage_infra":
			if done:
				messages.append("Cell %d: sabotage complete at (%d,%d)." % [id, cur_order.target_x, cur_order.target_y])
		"guard":
			messages.append("Cell %d: guarding position." % id)
		"ambush":
			messages.append("Cell %d: in ambush position." % id)
		"move":
			if done:
				x = cur_order.target_x
				y = cur_order.target_y
				messages.append("Cell %d: moved to (%d,%d)." % [id, x, y])
		"extract":
			if done:
				messages.append("Cell %d: extraction complete." % id)

func _autonomous_behaviour(_world: Array, _patrols: Array, messages: Array) -> void:
	if morale < 0.3:
		messages.append("Cell %d [%s]: low morale, inactive." % [id, role])
		return
	if role == "organizer":
		morale = minf(1.0, morale + 0.003)   # partially offsets natural morale decay

func _role_bonus(bonus_key: String) -> float:
	var role_data = Constants.CELL_ROLES.get(role, {})
	return role_data.get(bonus_key, 0.0)

func _decay_morale() -> void:
	morale = maxf(0.0, morale - 0.005)

func _find_patrol_at(tx: int, ty: int, patrols: Array) -> PatrolAgent:
	var best: PatrolAgent = null
	var best_dist := 3   # max engagement range in tiles
	for p_obj in patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var dist: int = abs(p.x - tx) + abs(p.y - ty)
		if dist < best_dist:
			best_dist = dist
			best = p
	return best
