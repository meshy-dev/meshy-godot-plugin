extends SceneTree
# godot --headless --script test_import_results.gd -- <path to import_results.gd>

func _init() -> void:
	var results = load(OS.get_cmdline_user_args()[0]).new()
	var running: String = results.create(0)
	var done: String = results.create(0)
	results.update(done, {"status": "ok"}, 0)
	var ok: bool = results.fetch(done, 599_000) == {"status": "ok"} and results.fetch(done, 601_000) == null
	var finished := []
	for i in 32:
		finished.append(results.create(700_000 + i))
		results.update(finished[i], {"status": "ok"}, 700_000 + i)
	ok = ok and results.fetch(running, 700_100) == {"status": "queued"}
	ok = ok and results.fetch(finished[0], 700_100) == null and results.fetch(finished[1], 700_100) != null
	print("retention ok" if ok else "retention wrong")
	quit(0 if ok else 1)
