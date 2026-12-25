@tool
extends EditorPlugin
# Test helper, copied into a throwaway project by test_bridge.py. It starts the bridge, and
# whenever snapshot.request appears it saves the scene and writes what the saved file holds.

const REQUEST := "res://snapshot.request"

var _panel: Node


func _process(_delta: float) -> void:
	if not _panel:
		for child in get_editor_interface().get_editor_main_screen().get_children():
			if child.has_method("_on_run_bridge_pressed"):
				_panel = child
				_panel.server_port = OS.get_environment("BRIDGE_PORT").to_int()
				_panel._on_run_bridge_pressed()
	elif FileAccess.file_exists(REQUEST):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(REQUEST))
		var file := FileAccess.open("res://snapshot.tmp", FileAccess.WRITE)
		file.store_string(JSON.stringify(_snapshot()))
		file.close()
		DirAccess.rename_absolute(ProjectSettings.globalize_path("res://snapshot.tmp"), ProjectSettings.globalize_path("res://snapshot.json"))


func _snapshot() -> Dictionary:
	var models := {}
	if get_editor_interface().get_edited_scene_root():
		get_editor_interface().save_scene()
		var path: String = get_editor_interface().get_edited_scene_root().scene_file_path
		var root: Node = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE).instantiate()
		for model in root.get_children():
			var bones := []
			for skeleton: Skeleton3D in model.find_children("*", "Skeleton3D", true, false):
				for i in skeleton.get_bone_count():
					var parent := skeleton.get_bone_parent(i)
					bones.append([skeleton.get_bone_name(i), skeleton.get_bone_name(parent) if parent >= 0 else ""])
			var animations := []
			for player: AnimationPlayer in model.find_children("*", "AnimationPlayer", true, false):
				animations.append_array(player.get_animation_list())
			models[model.name] = {"bones": bones, "animations": animations, "meshes": model.find_children("*", "MeshInstance3D", true, false).size()}
		root.free()
	return models
