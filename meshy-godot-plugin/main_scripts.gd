@tool
extends CenterContainer

const ImportResults = preload("import_results.gd")

var bridge_running = false
var tcp_server: TCPServer
# Connections still receiving their request: [{peer, buf, since}]. Each request
# keeps its own socket until it is answered.
var _pending_peers: Array = []
# The connection waiting for the /import reply (only one import at a time).
var _import_peer: StreamPeerTCP = null
var _import_deadline_msec: int = 0
var server_port = 5325
const REQUEST_TIMEOUT_MSEC := 10000
const MAX_REQUEST_BYTES := 1048576
const DOWNLOAD_TIMEOUT_SEC := 90.0
const HTTP_REASONS := {200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 408: "Request Timeout", 409: "Conflict", 413: "Payload Too Large", 415: "Unsupported Media Type", 500: "Internal Server Error", 502: "Bad Gateway"}
var editor_interface: EditorInterface
var _plugin_version := ""
var _import_results := ImportResults.new()
# The import being recognized or added to the scene, "" when there is none.
var _import_id := ""
# The names the request says the file holds, or null when it did not say. An empty
# list means a rig without animations.
var _requested_animations = null
var _imported_animations: Array[String] = []

# --- Download / import progress toast (bottom-right editor overlay) ---
var _active_download: HTTPRequest = null
var _progress_panel: PanelContainer = null
var _progress_title: Label = null
var _progress_detail: Label = null
var _progress_bar: ProgressBar = null
var _progress_hide_at_msec: int = 0

func _ready():
	tcp_server = TCPServer.new()
	var config := ConfigFile.new()
	config.load(get_script().resource_path.get_base_dir().path_join("plugin.cfg"))
	_plugin_version = config.get_value("plugin", "version", "")
	
	# 检查editor_interface是否已初始化
	print("_ready: editor_interface initialization status: ", editor_interface != null)

	# update status label
	_update_status_label()

func _process(_delta):
	# process request every frame
	# print(bridge_running, tcp_server, tcp_server.get_local_port(), tcp_server.is_connection_available())
	while bridge_running and tcp_server and tcp_server.is_connection_available():
		_pending_peers.append({"peer": tcp_server.take_connection(), "buf": PackedByteArray(), "since": Time.get_ticks_msec()})
	for entry in _pending_peers.duplicate():
		_handle_peer_tcp(entry)
	# Safety net: if the download callback never answers, still reply before the webapp times out.
	if _import_peer and Time.get_ticks_msec() > _import_deadline_msec:
		_reply_import(500, "internal error")
	# Keep the download/import progress toast in sync each frame.
	_update_download_progress()


func _update_status_label():
	var status_label = $VBoxContainer/StatusLabel
	if status_label:
		status_label.text = "Bridge: " + ("Running" if bridge_running else "Stopped")
	
	# update button text
	var bridge_button = $VBoxContainer/Bridge
	if bridge_button:
		bridge_button.text = "Stop Meshy Bridge" if bridge_running else "Run Meshy Bridge"

# --- Progress toast -----------------------------------------------------------
# A small non-blocking overlay pinned to the editor's bottom-right corner, so the
# user sees download/import progress on any main-screen tab (not just the Meshy
# tab, and without watching the Output console).

func _ensure_progress_ui() -> void:
	if _progress_panel and is_instance_valid(_progress_panel):
		return
	if not editor_interface:
		return
	var base = editor_interface.get_base_control()
	if not base:
		return

	_progress_panel = PanelContainer.new()
	_progress_panel.name = "MeshyProgressToast"
	_progress_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	# Pin the panel's bottom-right corner 20px from the editor's bottom-right
	# corner and let it grow up-left to fit its content, so text is never
	# clipped regardless of the editor font scale / HiDPI. (A fixed-size rect
	# was too small for the scaled font and overflowed.)
	_progress_panel.anchor_left = 1.0
	_progress_panel.anchor_top = 1.0
	_progress_panel.anchor_right = 1.0
	_progress_panel.anchor_bottom = 1.0
	_progress_panel.offset_left = -20.0
	_progress_panel.offset_top = -20.0
	_progress_panel.offset_right = -20.0
	_progress_panel.offset_bottom = -20.0
	_progress_panel.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	_progress_panel.grow_vertical = Control.GROW_DIRECTION_BEGIN

	var margin = MarginContainer.new()
	margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 10)
	_progress_panel.add_child(margin)

	var vb = VBoxContainer.new()
	vb.mouse_filter = Control.MOUSE_FILTER_IGNORE
	margin.add_child(vb)

	_progress_title = Label.new()
	_progress_title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_progress_title.text = "Meshy"
	vb.add_child(_progress_title)

	_progress_detail = Label.new()
	_progress_detail.mouse_filter = Control.MOUSE_FILTER_IGNORE
	vb.add_child(_progress_detail)

	_progress_bar = ProgressBar.new()
	_progress_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_progress_bar.min_value = 0.0
	_progress_bar.max_value = 100.0
	_progress_bar.custom_minimum_size = Vector2(300, 0)
	vb.add_child(_progress_bar)

	base.add_child(_progress_panel)
	_progress_panel.visible = false

func _show_progress(title: String, detail: String, ratio: float) -> void:
	_ensure_progress_ui()
	if not _progress_panel:
		return
	_progress_panel.visible = true
	_progress_title.text = title
	_progress_detail.text = detail
	if ratio < 0.0:
		# Indeterminate phase (e.g. importing): hide the bar, keep the text.
		_progress_bar.visible = false
	else:
		_progress_bar.visible = true
		_progress_bar.value = clampf(ratio, 0.0, 1.0) * 100.0

func _finish_progress(detail: String) -> void:
	# Show a final line, then auto-hide the toast shortly after.
	_show_progress("Meshy", detail, 1.0)
	_progress_hide_at_msec = Time.get_ticks_msec() + 2500

func _update_download_progress() -> void:
	# Poll the active download's byte counts and reflect them in the toast.
	if _active_download and is_instance_valid(_active_download):
		var total = _active_download.get_body_size()
		var got = _active_download.get_downloaded_bytes()
		if total > 0:
			var pct = float(got) / float(total)
			_show_progress("Meshy · Downloading model",
				"%d%%  (%.1f / %.1f MB)" % [int(pct * 100.0), got / 1048576.0, total / 1048576.0], pct)
		else:
			_show_progress("Meshy · Downloading model", "%.1f MB downloaded" % (got / 1048576.0), -1.0)
	# Auto-hide once the finish timer elapses.
	if _progress_hide_at_msec > 0 and Time.get_ticks_msec() >= _progress_hide_at_msec:
		_progress_hide_at_msec = 0
		if _progress_panel and is_instance_valid(_progress_panel):
			_progress_panel.visible = false

func _exit_tree() -> void:
	# The toast is parented to the editor base control (not to us), so free it
	# explicitly on unload to avoid leaving an orphan overlay behind.
	if _progress_panel and is_instance_valid(_progress_panel):
		_progress_panel.queue_free()
		_progress_panel = null

# 创建一个新的3D场景
func _create_new_3d_scene() -> Node3D:
	if not editor_interface:
		return null
	
	# 创建新的3D根节点
	var root = Node3D.new()
	root.name = "MeshyScene"
	
	# 使用编辑器接口创建新场景
	# 首先需要将根节点包装成PackedScene并保存
	var packed_scene = PackedScene.new()
	packed_scene.pack(root)
	
	# 生成唯一的场景文件路径
	var scene_path = "res://imported_models/meshy_scene_%d.tscn" % Time.get_unix_time_from_system()
	
	# 确保目录存在
	var dir = DirAccess.open("res://")
	if not dir.dir_exists("res://imported_models"):
		dir.make_dir("res://imported_models")
	
	# 保存场景
	var error = ResourceSaver.save(packed_scene, scene_path)
	if error != OK:
		print("ERROR: Cannot save new scene: ", error)
		root.queue_free()
		return null
	
	# 在编辑器中打开这个场景
	editor_interface.open_scene_from_path(scene_path)
	
	# 获取编辑后的场景根节点
	var edited_root = editor_interface.get_edited_scene_root()
	if edited_root:
		print("New 3D scene created and opened: ", scene_path)
		return edited_root
	else:
		print("ERROR: Failed to get edited scene root after opening")
		return null

func _on_open_meshy_pressed() -> void:
	OS.shell_open("https://www.meshy.ai/")

func _on_run_bridge_pressed():
	bridge_running = !bridge_running
	
	if bridge_running:
		# start server
		var error = tcp_server.listen(server_port, "127.0.0.1")
		if error != OK:
			print("ERROR: cannot start server: ", error)
			bridge_running = false
		else:
			print("Meshy Bridge started, listening on port: ", server_port)
	else:
		# stop server
		tcp_server.stop()
		print("Meshy Bridge stopped")
	
	# update status label
	_update_status_label()

func _handle_peer_tcp(entry: Dictionary):
	# Accumulate bytes until the headers and Content-Length bytes of body have arrived.
	var peer: StreamPeerTCP = entry.peer
	peer.poll()
	var status = peer.get_status()
	if status != StreamPeerTCP.STATUS_CONNECTED:
		if status != StreamPeerTCP.STATUS_CONNECTING:
			_pending_peers.erase(entry)
		return
	var bytes := peer.get_available_bytes()
	if bytes > 0:
		var data := peer.get_data(bytes)
		if data[0] == OK:
			entry.buf = entry.buf + data[1]
	var buf: PackedByteArray = entry.buf
	var raw := _bytes_to_string(buf)
	var header_end := raw.find("\r\n\r\n")
	var content_length := 0
	if header_end >= 0:
		for line in raw.substr(0, header_end).split("\r\n"):
			if line.to_lower().begins_with("content-length:"):
				content_length = line.substr(15).strip_edges().to_int()
	if buf.size() > MAX_REQUEST_BYTES or content_length > MAX_REQUEST_BYTES:
		_pending_peers.erase(entry)
		_send_json_response(peer, {"status": "error", "message": "request too large"}, 413)
	elif header_end >= 0 and buf.size() >= header_end + 4 + content_length:
		_pending_peers.erase(entry)
		var body := buf.slice(header_end + 4, header_end + 4 + content_length).get_string_from_utf8()
		_handle_http_request(peer, raw.substr(0, header_end), body)
	elif Time.get_ticks_msec() - entry.since > REQUEST_TIMEOUT_MSEC:
		_pending_peers.erase(entry)
		_send_json_response(peer, {"status": "error", "message": "request timeout"}, 408)

func _bytes_to_string(bytes: PackedByteArray) -> String:
	return bytes.get_string_from_ascii()

func _handle_http_request(peer: StreamPeerTCP, head: String, body: String):
	
	# parse request line
	var request_line = head.split("\r\n")[0].split(" ")
	if request_line.size() < 2:
		_send_json_response(peer, {"status": "error", "message": "Invalid request format"}, 400)
		return
	
	var method = request_line[0]
	var path = request_line[1].get_slice("?", 0)
	# print("HTTP request: ", method, " ", path)

	var response = {}
	
	# handle request
	if method == "OPTIONS":
		_send_cors_headers(peer)
	elif method == "GET" and path == "/import_result":
		_send_import_result(peer, _get_header(head, "origin"), request_line[1])
	elif method == "GET" and (path == "/status" or path == "/ping"):
		# return status info
		response = {
			"status": "ok",
			"dcc": "godot",
			"version": Engine.get_version_info().string,
			"plugin_version": _plugin_version
		}
		_send_json_response(peer, response, 200)
	elif  path == "/import":
		if method == "POST":
			var origin = _get_header(head, "origin")
			if origin != null and not _origin_allowed(origin):
				_send_json_response(peer, {"status": "error", "message": "origin not allowed"}, 403)
				return
			var json = JSON.parse_string(body)
			var url = json.get("url") if json is Dictionary else null
			if not (json is Dictionary):
				_send_json_response(peer, {"status": "error", "message": "request body must be a JSON object"}, 400)
			elif not (url is String and (url.begins_with("http://") or url.begins_with("https://"))):
				_send_json_response(peer, {"status": "error", "message": "url must be an http(s) URL"}, 400)
			elif _import_peer or _active_download or _import_id != "":
				# One import at a time: the download/import pipeline state is single-slot.
				_send_json_response(peer, {"status": "error", "message": "another import is in progress"}, 409)
			else:
				# Answered from _on_download_completed once the file is downloaded and validated.
				_import_peer = peer
				_import_deadline_msec = Time.get_ticks_msec() + int(DOWNLOAD_TIMEOUT_SEC + 10.0) * 1000
				_download_and_import_file(json)
		else:
			# return error response
			response = {
				"status": "error",
				"message": "Invalid request format"
			}
			_send_json_response(peer, response, 400)
	else:
		# return 404 response
		response = {
			"status": "path not found"
		}
		_send_json_response(peer, response, 404)

# Returns the header value, or null when the header is absent.
func _get_header(head: String, name: String) -> Variant:
	for line in head.split("\r\n"):
		if line.to_lower().begins_with(name + ":"):
			return line.substr(name.length() + 1).strip_edges()
	return null

# Web origins allowed to trigger an import: https meshy.ai / meshy.cn and their
# subdomains (no port, path or userinfo).
func _origin_allowed(origin: String) -> bool:
	return RegEx.create_from_string("^https://([a-z0-9-]+\\.)*meshy\\.(ai|cn)$").search(origin.to_lower()) != null

func _reply_import(status_code: int, message: String) -> void:
	if _import_peer:
		var response = {"status": "ok" if status_code == 200 else "error", "message": message}
		if status_code == 200:
			response["import_id"] = _import_id
		_send_json_response(_import_peer, response, status_code)
	_import_peer = null

func _send_import_result(peer: StreamPeerTCP, origin: Variant, target: String) -> void:
	# Results hold names the user may have written, so other sites must not read them.
	if origin != null and not _origin_allowed(origin):
		_send_json_response(peer, {"status": "error", "message": "origin not allowed"}, 403, "https://www.meshy.ai")
		return
	var allowed_origin = origin if origin != null else "https://www.meshy.ai"
	var id := RegEx.create_from_string("[?&]id=([A-Za-z0-9_-]{1,64})(&|$)").search(target)
	var result = _import_results.fetch(id.get_string(1)) if id else null
	if not id:
		_send_json_response(peer, {"status": "error", "message": "missing or invalid id"}, 400, allowed_origin)
	elif result == null:
		_send_json_response(peer, {"status": "error", "message": "import not found"}, 404, allowed_origin)
	else:
		_send_json_response(peer, result, 200, allowed_origin)

func _send_cors_headers(client):
	var response = "HTTP/1.1 200 OK\r\n"
	response += "Access-Control-Allow-Origin: *\r\n"
	response += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
	response += "Access-Control-Allow-Headers: *\r\n"
	response += "Access-Control-Max-Age: 86400\r\n"
	response += "Content-Length: 0\r\n"
	response += "\r\n"
	
	client.put_data(response.to_utf8_buffer())

func _send_json_response(client, data, status_code = 200, allowed_origin = "*"):
	var json = JSON.stringify(data)
	var response = "HTTP/1.1 %d %s\r\n" % [status_code, HTTP_REASONS.get(status_code, "Error")]
	response += "Content-Type: application/json\r\n"
	response += "Access-Control-Allow-Origin: %s\r\n" % allowed_origin
	response += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
	response += "Access-Control-Allow-Headers: *\r\n"
	response += "Content-Length: " + str(json.to_utf8_buffer().size()) + "\r\n"
	response += "\r\n"
	response += json
	
	client.put_data(response.to_utf8_buffer())
	client.disconnect_from_host()

# Turn the webapp-supplied model name into a filesystem-safe file/dir name.
# Reserved characters (\ / : * ? " < > | and control chars) are stripped, but
# spaces are kept so the folder reads naturally ("Cute Dragon"). Trailing dots
# and spaces are trimmed because Windows rejects them on folder names.
func _sanitize_name(raw: String) -> String:
	var out := raw.strip_edges()
	for ch in ["/", "\\", ":", "*", "?", "\"", "<", ">", "|", "\n", "\r", "\t"]:
		out = out.replace(ch, "_")
	while out.contains("  "):
		out = out.replace("  ", " ")
	out = out.strip_edges()
	while out.ends_with(".") or out.ends_with(" "):
		out = out.substr(0, out.length() - 1)
	return out

# Recover a model name from the download URL when the request carries no `name`.
# The backend already embeds the resolved (family) model name in the signed
# URL's filename, e.g.
#   https://assets.meshy.ai/uploads/Meshy_AI_Breeze_Scout_0623093444_texture.glb?Expires=…
# We strip the query string and extension, then peel off Meshy's "Meshy_AI_"
# prefix and the trailing "_<timestamp>_<stage>" so it reads as "Breeze Scout".
# If the filename doesn't match that convention we fall back to the raw basename
# rather than guessing.
func _name_from_url(url: String) -> String:
	if url == "":
		return ""
	# Drop the query string, keep the last path segment, strip the extension.
	var raw := url.split("?")[0].get_file().get_basename()
	if raw == "":
		return ""
	var re := RegEx.new()
	re.compile("^Meshy_AI_(.+?)_\\d{6,}")
	var m := re.search(raw)
	if m:
		# Underscores stand in for spaces in Meshy's download filenames.
		return m.get_string(1).replace("_", " ")
	# Unknown naming convention: use the raw basename as-is.
	return raw

# Create a dedicated subfolder for one imported model and return its res:// path.
# On a name clash (re-importing the same model) append _1, _2, … so a new import
# never clobbers an earlier copy that may still be referenced in a scene.
func _make_unique_dir(parent_dir: String, base_name: String) -> String:
	var dir = DirAccess.open(parent_dir)
	if not dir:
		# Fallback: return a path without the uniqueness check if the dir won't open.
		return parent_dir.path_join(base_name)
	var candidate = base_name
	var n = 1
	while dir.dir_exists(candidate):
		candidate = "%s_%d" % [base_name, n]
		n += 1
	dir.make_dir(candidate)
	return parent_dir.path_join(candidate)

func _download_and_import_file(json_payload):
	print("Starting file download")
	
	# download file
	var http = HTTPRequest.new()
	add_child(http)
	# connect signal
	http.connect("request_completed", _on_download_completed.bind(json_payload))

	# Track this request so _process can poll its byte counts for the toast.
	_active_download = http
	_show_progress("Meshy · Downloading model", "Starting…", 0.0)

	# start download
	http.timeout = DOWNLOAD_TIMEOUT_SEC
	var error = http.request(json_payload.url)
	if error != OK:
		print("ERROR: download request failed: ", error)
		_active_download = null
		_finish_progress("Download failed")
		http.queue_free()
		_reply_import(502, "download failed: network error")

func _on_download_completed(result, response_code, headers, body, json_payload):
	print("Download completed: result=", result, " response_code=", response_code, " data_size=", body.size())

	# Stop polling the request for progress and release the node.
	if _active_download and is_instance_valid(_active_download):
		_active_download.queue_free()
	_active_download = null

	if result != HTTPRequest.RESULT_SUCCESS:
		print("ERROR: download failed: ", result)
		_finish_progress("Download failed")
		_reply_import(502, "download failed: timeout" if result == HTTPRequest.RESULT_TIMEOUT else "download failed: network error")
		return

	if response_code < 200 or response_code >= 300:
		print("ERROR: download response code error: ", response_code)
		_finish_progress("Download failed (HTTP %d)" % response_code)
		_reply_import(502, "download failed: HTTP %d" % response_code)
		return

	var detected_format = _detect_format(body)
	if detected_format.is_empty():
		print("ERROR: Unknown or unsupported file format. Magic bytes: ", body.slice(0, 21).hex_encode())
		_finish_progress("Unsupported file format")
		_reply_import(415, "unsupported file format")
		return
	
	# Save into a per-model subfolder named after the model, so each model's mesh
	# + textures + materials stay grouped under imported_models/<model name>/
	# instead of a flat pile of timestamp-named files. The webapp already sends
	# the model name in json_payload.name (the same name used for the node).
	var res_dir = "res://imported_models"
	var dir = DirAccess.open("res://")
	if not dir.dir_exists(res_dir):
		dir.make_dir(res_dir)

	var raw_name = json_payload.get("name")
	var base_name = _sanitize_name(raw_name if raw_name is String else "")
	if base_name == "":
		# No `name` in the request (e.g. an un-renamed remesh/texture child task,
		# whose name lives only on the root task). Recover it from the download
		# URL's filename, which the backend names after the model.
		base_name = _sanitize_name(_name_from_url(json_payload.get("url", "")))
	if base_name == "":
		base_name = "Meshy_Model"

	# A fresh subfolder per import (suffixed _1/_2 on name clash). Reuse the
	# actual folder leaf (e.g. "Breeze Scout_1") for the file AND node names, so a
	# re-imported same-named model gets a unique, predictable node name that
	# matches its folder. Otherwise both nodes are "Meshy_Breeze Scout" and Godot
	# silently auto-dedups the second to "Meshy_Breeze Scout2".
	var model_dir = _make_unique_dir(res_dir, base_name)
	var unique_name = model_dir.get_file()
	var ext = str(json_payload.get("format", ""))
	if not ext.is_valid_identifier():
		ext = detected_format
	var file_name = unique_name + "." + ext
	var file_path = model_dir.path_join(file_name)
	
	var file = FileAccess.open(file_path, FileAccess.WRITE)
	if file:
		# save file
		file.store_buffer(body)
		file.flush()
		file = null
		
		# ensure file exists and is accessible
		if FileAccess.file_exists(file_path):
			# _wait_for_file_recognition triggers a single up-front filesystem
			# scan and then polls until the import lands (with a GLTFDocument
			# fallback on timeout).
			print("File saved, waiting for Godot to recognize it...")

			# Remember the unique folder name so _continue_import names the imported
			# node to match its folder exactly (including any _1/_2 suffix).
			_pending_import_name = unique_name

			_import_id = _import_results.create()
			var names = json_payload.get("animation_names")
			_requested_animations = names if names is Array and names.all(func(n): return n is String) else null

			_show_progress("Meshy · Importing", "Processing model…", -1.0)
			_reply_import(200, "File downloaded, importing into Godot")

			# 使用定时器等待文件识别
			_wait_for_file_recognition(file_path)
		else:
			print("ERROR: file not found: ", file_path)
			_reply_import(500, "cannot save model file")
	else:
		print("ERROR: cannot save file: ", file_path)
		_reply_import(500, "cannot save model file")

# 存储待导入的文件路径和重试信息
var _pending_import_path: String = ""
# 来自前端请求 body 的模型名(与其它 bridge 对齐:优先用请求 name,缺失时回退文件名)
var _pending_import_name: String = ""
var _pending_import_retries: int = 0
const IMPORT_MAX_RETRIES: int = 30  # 使用常量避免脚本重载时被重置
var _import_check_timer: Timer = null

# 修改_wait_for_file_recognition函数，使用Timer而不是await（避免脚本重载问题）
func _wait_for_file_recognition(file_path: String) -> void:
	print("Waiting for file recognition")
	
	# 存储待导入的文件路径
	_pending_import_path = file_path
	_pending_import_retries = 0

	# Trigger ONE filesystem scan up front so the editor imports the file we
	# just wrote even while it is unfocused. Godot otherwise only rescans on
	# focus, so ResourceLoader never sees the file and we fall back to the
	# uncompressed GLTFDocument path. Scanning once, early, also lets the import
	# finish before any later focus-scan, avoiding the duplicate
	# "Task 'reimport' already exists" race.
	if editor_interface:
		var fs = editor_interface.get_resource_filesystem()
		if fs and not fs.is_scanning():
			fs.scan()

	# 如果已有定时器在运行，先停止
	if _import_check_timer and is_instance_valid(_import_check_timer):
		_import_check_timer.stop()
		_import_check_timer.queue_free()
	
	# 创建定时器
	_import_check_timer = Timer.new()
	_import_check_timer.wait_time = 0.3
	_import_check_timer.one_shot = false
	add_child(_import_check_timer)
	
	# 连接超时信号
	_import_check_timer.timeout.connect(_on_import_check_timeout)
	
	# 启动定时器
	_import_check_timer.start()

func _on_import_check_timeout() -> void:
	if _pending_import_path.is_empty():
		if _import_check_timer:
			_import_check_timer.stop()
			_import_check_timer.queue_free()
			_import_check_timer = null
		return
		
	_pending_import_retries += 1
	print("Waiting for file recognition... Attempts: ", _pending_import_retries)
	
	# 检查文件是否已被识别
	if ResourceLoader.exists(_pending_import_path):
		print("File recognized")
		var path_to_import = _pending_import_path
		_pending_import_path = ""
		
		if _import_check_timer:
			_import_check_timer.stop()
			_import_check_timer.queue_free()
			_import_check_timer = null
		
		# 延迟调用以确保文件系统完全就绪
		call_deferred("_continue_import", path_to_import)
		return
	
	# The up-front scan (in _wait_for_file_recognition) drives the import; here
	# we only poll. If recognition never lands, the timeout below imports via
	# GLTFDocument as a fallback.
		
	if _pending_import_retries >= IMPORT_MAX_RETRIES:
		print("File recognition timeout! Attempting to import anyway...")
		var path_to_import = _pending_import_path
		_pending_import_path = ""
		
		if _import_check_timer:
			_import_check_timer.stop()
			_import_check_timer.queue_free()
			_import_check_timer = null
		
		# 即使超时也尝试导入（会使用 GLTFDocument 后备方案）
		call_deferred("_continue_import", path_to_import)

# 添加新函数，继续导入过程
func _continue_import(file_path: String) -> void:
	# 优先使用前端请求 body 里的 name(与 Unity/Blender/3dsMax/Maya 对齐),
	# 为空时回退到从下载文件名推断
	var name = _pending_import_name if _pending_import_name != "" else file_path.get_file().get_basename()

	var json_payload = {
		# "format": format, # 格式将在_import_model中检测
		"name": name
	}
	
	# 导入模型
	_import_results.update(_import_id, {"status": "importing"})
	_imported_animations.clear()
	var error = await _import_model(file_path, json_payload)
	if error == "" and not _pending_import_path.is_empty():
		return # A zip was unpacked; the import goes on with the model it held.

	if error == "":
		var result = {"status": "ok", "imported_animations": _imported_animations.duplicate(), "imported_animation_count": _imported_animations.size()}
		if _requested_animations != null:
			result["imported_animation_count"] = _count_requested(_imported_animations, _requested_animations)
			result["expected_animation_count"] = _requested_animations.size()
			var missing = _requested_animations.size() - result["imported_animation_count"]
			if missing > 0:
				push_warning("Meshy: %d of %d animations are missing" % [missing, _requested_animations.size()])
		_import_results.update(_import_id, result)
		_finish_progress("Imported: " + name)
	else:
		# A script error during the import leaves null instead of a message.
		var message = error if error is String else "Godot could not import the model"
		print("ERROR: Import failed: ", message)
		_import_results.update(_import_id, {"status": "error", "message": message})
		_finish_progress("Import failed")
	_import_id = ""

# Detect fbx / glb / zip from the file's leading magic bytes; "" if unsupported.
func _detect_format(magic_bytes: PackedByteArray) -> String:
	var detected_format = ""
	
	if magic_bytes.size() >= 21: # Check for FBX magic number
		# FBX Magic Number: "Kaydara FBX Binary  \x00"
		var fbx_magic = PackedByteArray([0x4B, 0x61, 0x79, 0x64, 0x61, 0x72, 0x61, 0x20, 0x46, 0x42, 0x58, 0x20, 0x42, 0x69, 0x6E, 0x61, 0x72, 0x79, 0x20, 0x20, 0x00])
		if magic_bytes.slice(0, 21) == fbx_magic:
			detected_format = "fbx"
	
	if detected_format.is_empty(): # Only check for GLB and ZIP if FBX isn't detected
		if magic_bytes.size() >= 4:
			# 检查GLB魔数 "glTF" (0x676C5446)
			if magic_bytes[0] == 0x67 and magic_bytes[1] == 0x6C and magic_bytes[2] == 0x54 and magic_bytes[3] == 0x46:
				detected_format = "glb"
			# 检查ZIP魔数 "PK" (0x504B) - 只需要前两个字节
			elif magic_bytes[0] == 0x50 and magic_bytes[1] == 0x4B:
				detected_format = "zip"
	return detected_format

# The import functions return "" on success, or a message that is safe to send back to Meshy.
func _import_model(file_path, json_payload):
	print("Preparing to detect and import model")
	
	var file = FileAccess.open(file_path, FileAccess.READ)
	if not file:
		return "cannot open the model file"
		
	# 读取文件头部的魔数 (读取更多字节以检测FBX)
	var magic_bytes = file.get_buffer(21) # FBX magic number is 21 bytes long
	file.close() # 检测后关闭文件
	
	var detected_format = _detect_format(magic_bytes)
	
	if detected_format.is_empty():
		return "unsupported file format"

	print("Detected file format: ", detected_format)
	
	# 使用检测到的格式进行处理
	match detected_format:
		"glb", "gltf": # 仍然处理 gltf 以防万一，尽管魔数是 glb
			return _import_gltf(file_path, json_payload.name)
		"fbx":
			return await _import_fbx(file_path, json_payload.name)
		"zip":
			return _import_zip(file_path, json_payload.name)
	return "unsupported file format"

func _import_gltf(file_path, name):
	print("Starting GLTF/GLB import")
	
	# 检查编辑器接口
	if not editor_interface:
		return "the Godot editor is not available"
		
	# 检查场景根，如果没有打开的场景则创建一个新场景
	var edited_scene_root = editor_interface.get_edited_scene_root()
	if not edited_scene_root:
		print("No open scene, creating a new 3D scene...")
		edited_scene_root = _create_new_3d_scene()
		if not edited_scene_root:
			return "cannot create a scene for the model"
		
	print("Scene root node: ", edited_scene_root.name)
	
	# 创建容器节点
	var container = Node3D.new()
	container.name = "Meshy_" + (name if name else "Model")
	
	# 添加到当前场景
	edited_scene_root.add_child(container)
	container.owner = edited_scene_root
	
	# 使用ResourceLoader加载场景
	print("Loading model")
	var resource = ResourceLoader.load(file_path, "", ResourceLoader.CACHE_MODE_REUSE)
	
	if resource:
		print("Resource loaded successfully: ", resource.get_class())
		
		# 根据资源类型进行处理
		if resource is PackedScene:
			# 实例化场景
			var scene_instance = resource.instantiate()
			print("Scene instantiated successfully: ", scene_instance.get_class())
			
			# 添加到容器
			container.add_child(scene_instance)
			
			# 递归设置所有节点的所有权为场景根
			_recursive_set_owner(scene_instance, edited_scene_root)
			
			# 将实例保存为场景中的本地资源
			print("Converting instance to local resource")
			scene_instance.owner = edited_scene_root
			# Still linked to its file, the saved scene would load the model twice.
			scene_instance.scene_file_path = ""
			
			# 将动画和材质等资源转为本地
			_make_resources_local(scene_instance)
		else:
			container.queue_free()
			return "the file is not a model scene"
	else:
		print("Resource loading failed, attempting with GLTFDocument")
		
		var gltf = GLTFDocument.new()
		var state = GLTFState.new()
		var error = gltf.append_from_file(file_path, state)
		
		if error == OK:
			var scene = gltf.generate_scene(state)
			if scene:
				# 添加到容器
				container.add_child(scene)
				
				# 设置所有权
				_recursive_set_owner(scene, edited_scene_root)
				
				# 将动画和材质等资源转为本地
				_make_resources_local(scene)
				
				print("GLTFDocument import successful")
			else:
				container.queue_free()
				return "Godot could not build a scene from the file"
		else:
			print("GLTF/GLB import failed, error code: ", error)
			container.queue_free()
			return "Godot could not read the glb file"
	
	# 通知编辑器刷新和选择新节点
	editor_interface.get_selection().clear()
	editor_interface.get_selection().add_node(container)
	
	# 标记场景为已修改，以便保存
	edited_scene_root.set_meta("__editor_changed", true)
	
	print("GLTF/GLB import successful")
	return ""

func _import_fbx(file_path, name):
	print("Starting FBX import")
	
	# 检查编辑器接口
	if not editor_interface:
		return "the Godot editor is not available"
		
	# 检查场景根，如果没有打开的场景则创建一个新场景
	var edited_scene_root = editor_interface.get_edited_scene_root()
	if not edited_scene_root:
		print("No open scene, creating a new 3D scene...")
		edited_scene_root = _create_new_3d_scene()
		if not edited_scene_root:
			return "cannot create a scene for the model"
		
	print("Scene root node: ", edited_scene_root.name)
	
	# 创建容器节点
	var container = Node3D.new()
	container.name = "Meshy_" + (name if name else "Model")
	
	# 添加到当前场景
	edited_scene_root.add_child(container)
	container.owner = edited_scene_root
	
	# 使用ResourceLoader加载场景
	print("Loading model")
	# Godot 4.x has native FBX import support
	
	var resource = null
	var retry_count = 0
	var max_retries = 10 # Max retries
	var retry_delay = 0.2 # seconds
	
	# Try loading the resource with retries
	while retry_count < max_retries:
		resource = ResourceLoader.load(file_path, "", ResourceLoader.CACHE_MODE_REUSE)
		if resource:
			print("Resource loaded successfully (attempts: ", retry_count + 1, "): ", resource.get_class())
			break # Successfully loaded, exit loop
		
		print("Resource loading failed, retrying... (attempts: ", retry_count + 1, ")")
		retry_count += 1
		await get_tree().create_timer(retry_delay).timeout # Wait before retrying
		
	if resource:
		# 根据资源类型进行处理
		if resource is PackedScene:
			# 实例化场景
			var scene_instance = resource.instantiate()
			print("Scene instantiated successfully: ", scene_instance.get_class())
			
			# 添加到容器
			container.add_child(scene_instance)
			
			# 递归设置所有节点的所有权为场景根
			_recursive_set_owner(scene_instance, edited_scene_root)
			
			# 将实例保存为场景中的本地资源
			print("Converting instance to local resource")
			scene_instance.owner = edited_scene_root
			# Still linked to its file, the saved scene would load the model twice.
			scene_instance.scene_file_path = ""
			
			# 将动画和材质等资源转为本地
			_make_resources_local(scene_instance)
		else:
			container.queue_free()
			return "the file is not a model scene"
	else:
		container.queue_free()
		return "Godot could not import the FBX file; check that its FBX importer is set up"
	
	# 通知编辑器刷新和选择新节点
	editor_interface.get_selection().clear()
	editor_interface.get_selection().add_node(container)
	
	# 标记场景为已修改，以便保存
	edited_scene_root.set_meta("__editor_changed", true)
	
	print("FBX import successful")
	return ""

# 将节点及其子节点中的所有资源转为本地资源
func _make_resources_local(node):
	# 检查并处理动画播放器
	if node is AnimationPlayer:
		if _requested_animations == []:
			# Whatever a rig without animations holds is a placeholder.
			node.get_parent().remove_child(node)
			node.queue_free()
			return
		_make_animations_local(node)
	
	# 处理网格实例
	if node is MeshInstance3D:
		_make_mesh_local(node)
	
	# 递归处理所有子节点
	for child in node.get_children():
		_make_resources_local(child)

# 将动画播放器中的动画转为本地资源
func _make_animations_local(anim_player: AnimationPlayer):
	# Godot 4.x 使用 AnimationLibrary 管理动画
	var library_names = anim_player.get_animation_library_list()
	
	for lib_name in library_names:
		var library = anim_player.get_animation_library(lib_name)
		if not library:
			continue
			
		# 制作库的副本
		var local_library = AnimationLibrary.new()
		var animation_names = library.get_animation_list()
		var file_names = _file_animation_names(animation_names)
		
		for anim_name in animation_names:
			var animation = library.get_animation(anim_name)
			if animation:
				# 制作动画的副本
				var local_animation = animation.duplicate()
				var file_name = file_names[anim_name]
				var usable = RegEx.create_from_string("[/:,\\[]").search(file_name) == null
				local_library.add_animation(file_name if usable else anim_name, local_animation)
				# Godot can add a RESET pose of its own.
				if anim_name != "RESET" or (_requested_animations != null and "RESET" in _requested_animations):
					_imported_animations.append(file_name)
		
		# 移除旧库并添加新的本地库
		anim_player.remove_animation_library(lib_name)
		anim_player.add_animation_library(lib_name, local_library)
	
	print("Animations converted to local: ", _imported_animations.size())

# Godot replaces characters it reserves and cuts a "_loop" or "_cycle" ending after turning
# looping on. Returns the requested name each imported one stands for. A name keeps Godot's
# form when more than one could match, so that no animation replaces another.
func _file_animation_names(animation_names: Array) -> Dictionary:
	var requested: Array = _requested_animations if _requested_animations != null else []
	var lost = requested.filter(func(n): return n not in animation_names)
	var changed = animation_names.filter(func(n): return n not in requested)
	var file_names := {}
	for anim_name in animation_names:
		file_names[anim_name] = str(anim_name)
		if anim_name in changed:
			var same = func(n): return _plain_animation_name(n) == _plain_animation_name(anim_name)
			var matches = lost.filter(same)
			if matches.size() == 1 and changed.filter(same).size() == 1:
				file_names[anim_name] = matches[0]
	return file_names

# How many of the requested animations arrived. One that kept Godot's form still counts: it came
# from the file, only its original name cannot be told.
func _count_requested(imported: Array, requested: Array) -> int:
	var missing = requested.duplicate()
	var changed = []
	for anim_name in imported:
		if anim_name in missing:
			missing.erase(anim_name)
		else:
			changed.append(anim_name)
	for anim_name in changed:
		var plain = _plain_animation_name(anim_name)
		for original in missing:
			var wanted = _plain_animation_name(original)
			# Godot numbers a name that is taken, starting at 2.
			var numbered = func(taken):
				var number: String = anim_name.trim_prefix(taken)
				return _plain_animation_name(taken) == wanted and taken + number == anim_name and number == str(number.to_int()) and number.to_int() > 1
			if plain == wanted or imported.any(numbered):
				missing.erase(original)
				break
	return requested.size() - missing.size()

func _plain_animation_name(anim_name: String) -> String:
	var plain := RegEx.create_from_string("(?i)[-_$.:@/\"%](loop_mode|loop|cycle)(?=[\\d\\s_]*$)").sub(anim_name, "")
	return RegEx.create_from_string("[.:@/\"%,\\[_]").sub(plain, "", true)

# 将网格实例中的网格和材质转为本地资源
func _make_mesh_local(mesh_instance):
	var mesh = mesh_instance.mesh
	if mesh:
		# 制作网格的副本
		var local_mesh = mesh.duplicate()
		mesh_instance.mesh = local_mesh
		
		# 处理网格中的材质
		var material_count = local_mesh.get_surface_count()
		for i in range(material_count):
			var material = local_mesh.surface_get_material(i)
			if material:
				# 制作材质的副本
				var local_material = material.duplicate()
				local_mesh.surface_set_material(i, local_material)
		
		print("Mesh and materials converted to local")

# 递归设置所有节点的所有权
func _recursive_set_owner(node, owner):
	for child in node.get_children():
		child.owner = owner
		_recursive_set_owner(child, owner)

# 计算子节点数量的辅助函数
func _count_children(node):
	var count = 0
	for child in node.get_children():
		count += 1 + _count_children(child)
	return count

func _import_zip(file_path, name):
	print("Starting ZIP file processing")
	
	var zip_reader = ZIPReader.new()
	var err = zip_reader.open(file_path)
	
	if err != OK:
		return "the zip file cannot be read"

	var files_in_zip = zip_reader.get_files()
	if files_in_zip.is_empty():
		zip_reader.close()
		return "the zip file is empty"

	# Extract into the model's own folder (the directory the downloaded zip was
	# saved into by _on_download_completed), so the FBX and its textures land
	# under imported_models/<model name>/ next to each other — not in a separate
	# extracted_<name>_<timestamp> folder.
	var extract_path = file_path.get_base_dir()

	var dir_access = DirAccess.open("res://")
	if not dir_access:
		zip_reader.close()
		return "cannot access the project folder"

	if not DirAccess.dir_exists_absolute(extract_path):
		err = dir_access.make_dir_recursive(extract_path)
		if err != OK:
			zip_reader.close()
			return "cannot create the model folder"

	var fbx_found = false
	var extracted_fbx_path = ""

	# 提取文件
	for file_in_zip in files_in_zip:
		var file_data = zip_reader.read_file(file_in_zip)
		var target_file_path = extract_path.path_join(file_in_zip)
		
		# 确保目标文件的父目录存在 (处理ZIP内的目录结构)
		var target_dir = target_file_path.get_base_dir()
		if not DirAccess.dir_exists_absolute(target_dir):
			err = dir_access.make_dir_recursive(target_dir)
			if err != OK:
				print("WARNING: Cannot create a subdirectory for a file in the zip")
				continue # 跳过这个文件

		# 写入文件
		var file_access = FileAccess.open(target_file_path, FileAccess.WRITE)
		if file_access:
			file_access.store_buffer(file_data)
			file_access.close()
			
			# 检查是否是FBX文件
			if file_in_zip.get_extension().to_lower() == "fbx":
				fbx_found = true
				extracted_fbx_path = target_file_path
		else:
			print("ERROR: Cannot write a file from the zip")

	zip_reader.close()
	print("ZIP file extraction complete")
	
	# 不手动调用 filesystem.scan()，让 Godot 自动检测新文件
	# 这样可以避免与自动导入冲突产生的 "Task 'reimport' already exists" 错误
	print("ZIP extraction complete, waiting for Godot to recognize files...")

	# 如果在ZIP中找到FBX文件，则导入它
	if fbx_found:
		print("FBX file found in ZIP, starting import")
		# 调用 _wait_for_file_recognition 等待FBX文件被识别
		_wait_for_file_recognition(extracted_fbx_path)
	
	# 删除原始的（可能错误命名的）ZIP文件
	var remove_err = DirAccess.remove_absolute(file_path)
	if remove_err == OK:
		print("Successfully deleted original ZIP file")
	else:
		print("ERROR: Failed to delete original ZIP file, error code: ", remove_err)
	return "" if fbx_found else "the zip has no FBX model"
