class_name CommandChannel
extends RefCounted

# ============================================================================
# CommandChannel — the communication link between a guard group and its
# commander.
#
# Realistic constraints:
#   • Reports don't arrive instantly — they are queued with a random delay.
#   • Some reports are lost entirely (radio silence, jamming, chaos).
#   • Confidence degrades during transit to model the unreliability of
#     second-hand information over time.
#
# The channel is a one-way pipe from field → commander.
# Guards call submit_report(); the commander calls tick() each sim tick and
# reads delivered_this_tick to consume what arrived.
# ============================================================================

# ---- Tunables ---------------------------------------------------------------
## Min/max tick delay before a submitted report is delivered.
var delay_min:         int   = 3
var delay_max:         int   = 8

## Probability [0..1] that any given report is silently dropped.
var loss_probability:  float = 0.05

## Confidence subtracted per tick the report is in transit.
var conf_decay_per_tick: float = 0.025

## If true, no reports get through (total comms blackout).
var blackout: bool = false

# ---- State ------------------------------------------------------------------
## Reports currently in transit: Array of {report: CommandReport, deliver_at: int}
var _in_transit: Array = []

## Reports delivered on the last tick() call — consumed by the commander.
var delivered_this_tick: Array = []   # Array[CommandReport]

## Statistics for debug overlay.
var stat_submitted: int = 0
var stat_delivered: int = 0
var stat_lost:      int = 0

# =============================================================================
# API
# =============================================================================

## Called by a guard to file a report.
## Returns false if the report was immediately dropped (loss).
func submit_report(report: CommandReport, current_tick: int) -> bool:
	stat_submitted += 1

	if blackout:
		report.was_lost = true
		stat_lost += 1
		return false

	if randf() < loss_probability:
		report.was_lost = true
		stat_lost += 1
		return false

	var delay:      int = randi_range(delay_min, delay_max)
	var deliver_at: int = current_tick + delay

	report.tick_sent = current_tick

	_in_transit.append({
		"report":     report,
		"deliver_at": deliver_at
	})
	return true


## Advance the channel one sim tick.
## Populates delivered_this_tick with any reports whose delay has elapsed.
func tick(current_tick: int) -> void:
	delivered_this_tick.clear()

	var still_in_transit: Array = []
	for entry in _in_transit:
		var report: CommandReport = entry["report"]
		var ticks_in_transit: int = current_tick - report.tick_sent

		# Degrade confidence while in transit
		var decayed_conf: float = report.confidence - conf_decay_per_tick * ticks_in_transit
		report.confidence = maxf(decayed_conf, 0.01)

		if current_tick >= entry["deliver_at"]:
			report.tick_received = current_tick
			delivered_this_tick.append(report)
			stat_delivered += 1
		else:
			still_in_transit.append(entry)

	_in_transit = still_in_transit


## Number of reports currently queued (in transit).
func queue_depth() -> int:
	return _in_transit.size()


## One-line status for debug overlay.
func debug_label() -> String:
	var rate: float = 0.0
	if stat_submitted > 0:
		rate = 100.0 * float(stat_delivered) / float(stat_submitted)
	return "channel  q:%d  sub:%d  del:%d  lost:%d  (%.0f%% delivery)  %s" % [
		queue_depth(), stat_submitted, stat_delivered, stat_lost, rate,
		"[BLACKOUT]" if blackout else ""]
