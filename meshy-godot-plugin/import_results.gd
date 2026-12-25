@tool
extends RefCounted
# Outcome of recent /import requests, polled through GET /import_result.

const MAX_RESULTS := 32
const FINISHED_TTL_MSEC := 600_000
# Only for an import that never got to finish.
const UNFINISHED_TTL_MSEC := 1_800_000

# import id -> {"since": msec, "result": the reply}, oldest import first.
var _entries := {}


func create(now := Time.get_ticks_msec()) -> String:
	var import_id := Crypto.new().generate_random_bytes(16).hex_encode()
	_entries[import_id] = {"since": now, "result": {"status": "queued"}}
	_prune(now)
	return import_id


func update(import_id: String, result: Dictionary, now := Time.get_ticks_msec()) -> void:
	if _entries.has(import_id):
		_entries[import_id] = {"since": now, "result": result}


# Returns the result, or null when it is unknown or expired.
func fetch(import_id: String, now := Time.get_ticks_msec()) -> Variant:
	_prune(now)
	return _entries[import_id].result if _entries.has(import_id) else null


func _is_finished(import_id: String) -> bool:
	return _entries[import_id].result.status in ["ok", "error"]


func _prune(now: int) -> void:
	for import_id in _entries.keys():
		if now - _entries[import_id].since > (FINISHED_TTL_MSEC if _is_finished(import_id) else UNFINISHED_TTL_MSEC):
			_entries.erase(import_id)
	while _entries.size() > MAX_RESULTS:
		# The oldest finished result goes first; running imports stay as long as possible.
		var finished := _entries.keys().filter(_is_finished)
		_entries.erase(_entries.keys()[0] if finished.is_empty() else finished[0])
