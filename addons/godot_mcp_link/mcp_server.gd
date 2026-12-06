@tool
extends Node
## Godot MCP Link —— 本地服务端。
##
## 在 127.0.0.1 上监听 TCP，使用「一行一个 JSON」的协议与 bridge 通信：
##   请求: {"jsonrpc":"2.0","id":1,"tool":"add_node","args":{...}}
##   响应: {"jsonrpc":"2.0","id":1,"ok":true,"data":{...},"summary":"...","elapsed_ms":3}
##
## 工具分发：
##   - 运行类工具（godot_status / run_project / stop_project / exec_godot / get_editor_log）在本脚本实现
##   - 编辑器类工具（场景 / 节点 / 脚本 / 文件）委托给 editor_tools.gd

signal status_changed

const Utils = preload("gd_utils.gd")
const EditorTools = preload("editor_tools.gd")
const ApiTools = preload("api_tools.gd")

const PLUGIN_VERSION := "1.2.0"
const PROTOCOL_VERSION := 1
const MAX_BUFFER_BYTES := 16 * 1024 * 1024
const MAX_CAPTURE_OUTPUT := 512 * 1024
const MAX_LOG_BYTES := 4 * 1024 * 1024

const RUNTIME_TOOLS := [
	"godot_status",
	"run_project",
	"stop_project",
	"exec_godot",
	"get_editor_log",
	"godot_get_errors",
]

const FORBIDDEN_EXEC_ARGS := [
	"--editor", "-e", "--path", "--project-manager", "--doctool", "--install-android-build-template"
]

const LOG_CAPTURE_SOURCE := """extends Logger

var _entries: Array = []
var _next_seq: int = 1
var _mutex := Mutex.new()
const MAX_ENTRIES := 500

func _log_error(function: String, file: String, line: int, code: String, rationale: String, editor_notify: bool, error_type: int, script_backtraces: Array) -> void:
	var severity := "warning" if error_type == 1 else "error"
	var message := code
	if message.is_empty():
		message = rationale
	if message.is_empty():
		message = "未知错误"
	var stack: Array = []
	for bt in script_backtraces:
		var text := str(bt)
		if not text.is_empty():
			stack.append(text)
	_mutex.lock()
	_entries.append({
		"seq": _next_seq,
		"severity": severity,
		"message": message,
		"file": file,
		"line": line,
		"function": function,
		"code": code,
		"rationale": rationale,
		"error_type": error_type,
		"stack": stack,
		"raw": "%s: %s (%s:%d)" % [function, message, file, line],
		"source": "logger"
	})
	_next_seq += 1
	while _entries.size() > MAX_ENTRIES:
		_entries.pop_front()
	_mutex.unlock()

func _log_message(message: String, error: bool) -> void:
	if not error:
		return
	_mutex.lock()
	_entries.append({
		"seq": _next_seq,
		"severity": "error",
		"message": message,
		"file": "",
		"line": -1,
		"function": "",
		"code": message,
		"rationale": "",
		"error_type": 0,
		"stack": [],
		"raw": message,
		"source": "logger"
	})
	_next_seq += 1
	while _entries.size() > MAX_ENTRIES:
		_entries.pop_front()
	_mutex.unlock()

func entries_since(seq: int, max_entries: int = 20) -> Array:
	var out: Array = []
	_mutex.lock()
	for item in _entries:
		if int(item.get("seq", 0)) > seq:
			out.append(item.duplicate(true))
			if out.size() >= max_entries:
				break
	_mutex.unlock()
	return out

func entries_recent(max_entries: int = 20) -> Array:
	var out: Array = []
	_mutex.lock()
	var start := maxi(0, _entries.size() - max_entries)
	for i in range(start, _entries.size()):
		out.append(_entries[i].duplicate(true))
	_mutex.unlock()
	return out

func latest_seq() -> int:
	_mutex.lock()
	var value := _next_seq - 1
	_mutex.unlock()
	return value
"""


class Client:
	var peer: StreamPeerTCP
	var buffer := PackedByteArray()


class ExecJob:
	var client: Client
	var request_id = null
	var pid: int = -1
	var stdio: FileAccess = null
	var stderr_pipe: FileAccess = null
	var out_bytes := PackedByteArray()
	var err_bytes := PackedByteArray()
	var deadline_ms: int = 0
	var started_ms: int = 0
	var log_start: int = 0
	var logger_start: int = -1
	var killed := false
	var args := PackedStringArray()


var port: int = 9180
var running := false

var _server: TCPServer = null
var _clients: Array = []
var _impl = null
var _api = null
var _jobs := {}
var _next_job_id := 1
var _log_capture = null


func _ready() -> void:
	_impl = EditorTools.new(self)
	_api = ApiTools.new(self, _impl)
	_install_log_capture()
	port = int(ProjectSettings.get_setting("godot_mcp_link/port", 9180))
	set_process(true)
	if bool(ProjectSettings.get_setting("godot_mcp_link/autostart", true)):
		start_server()


func _exit_tree() -> void:
	_uninstall_log_capture()
	stop_server()


func _install_log_capture() -> void:
	# Logger 是 Godot 4.5+ 的 API；运行时编译，避免在 4.3/4.4 上产生解析错误。
	if not ClassDB.class_exists("Logger") or not OS.has_method("add_logger"):
		return
	var script := GDScript.new()
	script.source_code = LOG_CAPTURE_SOURCE
	if script.reload() != OK:
		push_warning("[Godot MCP Link] 自定义日志捕获器编译失败，运行时错误将回退到 godot.log")
		return
	_log_capture = script.new()
	if _log_capture == null:
		return
	OS.add_logger(_log_capture)


func _uninstall_log_capture() -> void:
	if _log_capture != null and OS.has_method("remove_logger"):
		OS.remove_logger(_log_capture)
	_log_capture = null


func _logger_seq() -> int:
	if _log_capture == null or not _log_capture.has_method("latest_seq"):
		return -1
	return int(_log_capture.call("latest_seq"))


func logger_seq() -> int:
	return _logger_seq()


func logger_entries_since(seq: int, max_entries: int = 20) -> Array:
	if _log_capture == null or not _log_capture.has_method("entries_since"):
		return []
	return _log_capture.call("entries_since", seq, max_entries)


func logger_entries_recent(max_entries: int = 20) -> Array:
	if _log_capture == null or not _log_capture.has_method("entries_recent"):
		return []
	return _log_capture.call("entries_recent", max_entries)


func _collect_diagnostics(log_start: int, logger_start: int = -1) -> Dictionary:
	var diagnostics: Dictionary = {}
	if log_start >= 0:
		diagnostics = Utils.collect_diagnostics(log_start)
	if _log_capture != null and logger_start >= 0 and _log_capture.has_method("entries_since"):
		var entries: Array = _log_capture.call("entries_since", logger_start, 20)
		if not entries.is_empty():
			var logger_diag := {
				"count": entries.size(),
				"errors": entries,
				"source": "logger"
			}
			diagnostics = logger_diag if diagnostics.is_empty() else _merge_diagnostics(diagnostics, logger_diag)
	return diagnostics


# ------------------------------------------------------------ 服务生命周期 --

func start_server(custom_port: int = -1) -> Dictionary:
	if custom_port > 0:
		port = custom_port
	if running:
		return {"ok": true, "port": port, "already_running": true}
	_server = TCPServer.new()
	var err := _server.listen(port, "127.0.0.1")
	if err != OK:
		_server = null
		var message := "端口 %d 监听失败: %s" % [port, error_string(err)]
		push_error("[Godot MCP Link] " + message)
		return {"ok": false, "error": message}
	running = true
	set_process(true)
	print("[Godot MCP Link] 服务已启动 -> 127.0.0.1:%d (协议 v%d)" % [port, PROTOCOL_VERSION])
	status_changed.emit()
	return {"ok": true, "port": port}


func stop_server() -> void:
	for job_id in _jobs.keys():
		var job: ExecJob = _jobs[job_id]
		if job.pid > 0 and OS.is_process_running(job.pid):
			OS.kill(job.pid)
	_jobs.clear()
	for client in _clients:
		if client.peer != null:
			client.peer.disconnect_from_host()
	_clients.clear()
	if _server != null:
		_server.stop()
		_server = null
	if running:
		print("[Godot MCP Link] 服务已停止")
	running = false
	set_process(false)
	status_changed.emit()


func get_client_count() -> int:
	return _clients.size()


# ------------------------------------------------------------------ 主循环 --

func _process(_delta: float) -> void:
	if not running:
		return
	while _server != null and _server.is_connection_available():
		var peer := _server.take_connection()
		if peer == null:
			break
		peer.set_no_delay(true)
		var client := Client.new()
		client.peer = peer
		_clients.append(client)
		print("[Godot MCP Link] 客户端已连接，当前 %d 个" % _clients.size())
		status_changed.emit()
	for client in _clients.duplicate():
		_poll_client(client)
	_tick_jobs()


func _poll_client(client: Client) -> void:
	client.peer.poll()
	if client.peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		_clients.erase(client)
		print("[Godot MCP Link] 客户端断开，当前 %d 个" % _clients.size())
		status_changed.emit()
		return
	var available := client.peer.get_available_bytes()
	if available <= 0:
		return
	var chunk_result = client.peer.get_data(available)
	if typeof(chunk_result) != TYPE_ARRAY or chunk_result.size() < 2:
		return
	var chunk: PackedByteArray = chunk_result[1]
	if chunk.is_empty():
		return
	client.buffer.append_array(chunk)
	if client.buffer.size() > MAX_BUFFER_BYTES:
		client.buffer.clear()
		_send(client, {
			"jsonrpc": "2.0",
			"id": null,
			"ok": false,
			"error": "请求超出缓冲区上限（%d 字节），已丢弃" % MAX_BUFFER_BYTES
		})
		return
	_drain_lines(client)


func _drain_lines(client: Client) -> void:
	while true:
		var index := client.buffer.find(10)
		if index < 0:
			break
		var line := client.buffer.slice(0, index)
		client.buffer = client.buffer.slice(index + 1)
		var text := line.get_string_from_utf8().strip_edges()
		if text.is_empty():
			continue
		_handle_message(client, text)


# -------------------------------------------------------------- 消息处理 --

func _handle_message(client: Client, text: String) -> void:
	var json := JSON.new()
	var parse_err := json.parse(text)
	if parse_err != OK:
		_send(client, {
			"jsonrpc": "2.0",
			"id": null,
			"ok": false,
			"error": "JSON 解析失败: %s" % json.get_error_message()
		})
		return
	var message = json.data
	if typeof(message) != TYPE_DICTIONARY:
		_send(client, {"jsonrpc": "2.0", "id": null, "ok": false, "error": "消息必须是 JSON 对象"})
		return
	var request_id = message.get("id", null)
	if typeof(request_id) == TYPE_FLOAT and request_id == floor(request_id):
		request_id = int(request_id)
	var tool := str(message.get("tool", message.get("method", "")))
	var args: Dictionary = {}
	var raw_args = message.get("args", message.get("params", {}))
	if typeof(raw_args) == TYPE_DICTIONARY:
		args = raw_args
	var started := Time.get_ticks_msec()
	var log_start := Utils.log_size()
	var logger_start := _logger_seq()

	if tool == "ping":
		_send(client, {
			"jsonrpc": "2.0", "id": request_id, "ok": true,
			"data": {"pong": true, "time": Time.get_unix_time_from_system()},
			"elapsed_ms": Time.get_ticks_msec() - started
		})
		return
	if tool == "server_info":
		_send(client, {
			"jsonrpc": "2.0", "id": request_id, "ok": true,
			"data": _server_info(),
			"elapsed_ms": Time.get_ticks_msec() - started
		})
		return
	if tool == "list_tools":
		var names: Array = RUNTIME_TOOLS.duplicate()
		for n in EditorTools.TOOL_NAMES:
			names.append(n)
		for n in ApiTools.TOOL_NAMES:
			names.append(n)
		_send(client, {
			"jsonrpc": "2.0", "id": request_id, "ok": true,
			"data": {"tools": names, "count": names.size()},
			"elapsed_ms": Time.get_ticks_msec() - started
		})
		return

	if tool == "exec_godot":
		_begin_exec(client, request_id, args, started, log_start, logger_start)
		return

	var result: Dictionary
	if tool in RUNTIME_TOOLS:
		result = _call_runtime(tool, args)
	elif _impl.has_tool(tool):
		result = _impl.call_tool(tool, args)
	elif _api.has_tool(tool):
		result = _api.call_tool(tool, args)
	else:
		result = {"ok": false, "error": "未知工具: %s（可用工具见 list_tools）" % tool}
	_respond(client, request_id, result, started, log_start, logger_start)


func _respond(client: Client, request_id, result: Dictionary, started: int, log_start: int = -1, logger_start: int = -1) -> void:
	var payload := {
		"jsonrpc": "2.0",
		"id": request_id,
		"ok": bool(result.get("ok", false)),
		"elapsed_ms": Time.get_ticks_msec() - started
	}
	if payload["ok"]:
		payload["data"] = Utils.json_value(result.get("data", null))
		payload["summary"] = str(result.get("summary", ""))
	else:
		payload["error"] = str(result.get("error", "未知错误"))
		if result.has("data"):
			payload["data"] = Utils.json_value(result.get("data"))
	var diagnostics: Dictionary = _collect_diagnostics(log_start, logger_start)
	if result.has("diagnostics") and typeof(result["diagnostics"]) == TYPE_DICTIONARY:
		# 工具自己抓到的解析错误优先，和日志增量合并。
		var own: Dictionary = result["diagnostics"]
		if not own.is_empty():
			diagnostics = own if diagnostics.is_empty() else _merge_diagnostics(diagnostics, own)
	if not diagnostics.is_empty():
		payload["diagnostics"] = Utils.json_value(diagnostics)
	_send(client, payload)


func _merge_diagnostics(a: Dictionary, b: Dictionary) -> Dictionary:
	var merged := a.duplicate(true)
	var errors: Array = []
	for item in a.get("errors", []):
		errors.append(item)
	for item in b.get("errors", []):
		var duplicate := false
		for existing in errors:
			if str(existing.get("raw", "")) == str(item.get("raw", "")):
				duplicate = true
				break
		if not duplicate:
			errors.append(item)
	merged["errors"] = errors
	merged["count"] = errors.size()
	for key in ["log_path", "from_offset", "to_offset", "truncated"]:
		if not merged.has(key) and b.has(key):
			merged[key] = b[key]
	return merged


func _send(client: Client, payload: Dictionary) -> void:
	if client == null or client.peer == null:
		return
	if client.peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		return
	var text := JSON.stringify(payload)
	if text.is_empty():
		text = JSON.stringify({"jsonrpc": "2.0", "id": payload.get("id", null), "ok": false, "error": "响应序列化失败"})
	client.peer.put_data((text + "\n").to_utf8_buffer())


# ------------------------------------------------------------ 运行类工具 --

func _server_info() -> Dictionary:
	return {
		"name": "godot-mcp-link",
		"version": PLUGIN_VERSION,
		"protocol": PROTOCOL_VERSION,
		"port": port,
		"clients": _clients.size(),
		"project_path": Utils.project_root(),
		"project_name": str(ProjectSettings.get_setting("application/config/name", "")),
		"godot_version": str(Engine.get_version_info().get("string", ""))
	}


func _call_runtime(tool: String, args: Dictionary) -> Dictionary:
	match tool:
		"godot_status": return _tool_status()
		"run_project": return _tool_run(args)
		"stop_project": return _tool_stop()
		"get_editor_log": return _tool_editor_log(args)
		"godot_get_errors": return _tool_get_errors(args)
	return {"ok": false, "error": "未实现的运行类工具: " + tool}


func _tool_status() -> Dictionary:
	var root := EditorInterface.get_edited_scene_root()
	var open_scenes: Array = []
	for scene in EditorInterface.get_open_scenes():
		open_scenes.append(str(scene))
	return {
		"ok": true,
		"data": {
			"editor": true,
			"godot_version": str(Engine.get_version_info().get("string", "")),
			"project_name": str(ProjectSettings.get_setting("application/config/name", "")),
			"project_path": Utils.project_root(),
			"main_scene": str(ProjectSettings.get_setting("application/run/main_scene", "")),
			"current_scene": root.scene_file_path if root != null else "",
			"open_scenes": open_scenes,
			"playing": EditorInterface.is_playing_scene(),
			"playing_scene": str(EditorInterface.get_playing_scene()),
			"platform": OS.get_name(),
			"user_data_dir": OS.get_user_data_dir(),
			"server": _server_info()
		},
		"summary": "Godot %s | 项目 %s | 场景 %s" % [
			str(Engine.get_version_info().get("string", "")),
			str(ProjectSettings.get_setting("application/config/name", "")),
			root.scene_file_path if root != null else "（未打开）"
		]
	}


func _tool_run(args: Dictionary) -> Dictionary:
	if args.has("scene") and not str(args["scene"]).is_empty():
		var scene_path := Utils.normalize_path(str(args["scene"]))
		if not Utils.is_inside_project(scene_path):
			return {"ok": false, "error": "场景路径必须位于项目内"}
		if not FileAccess.file_exists(Utils.absolute_path(scene_path)):
			return {"ok": false, "error": "场景不存在: %s" % scene_path}
		EditorInterface.play_custom_scene(scene_path)
		return {"ok": true, "data": {"playing": scene_path}, "summary": "开始运行场景 %s" % scene_path}
	var main_scene := str(ProjectSettings.get_setting("application/run/main_scene", ""))
	if main_scene.is_empty():
		return {"ok": false, "error": "项目未设置主场景（application/run/main_scene），请先设置或改用 scene 参数"}
	EditorInterface.play_main_scene()
	return {"ok": true, "data": {"playing": main_scene}, "summary": "开始运行主场景 %s" % main_scene}


func _tool_stop() -> Dictionary:
	EditorInterface.stop_playing_scene()
	return {"ok": true, "data": {"playing": false}, "summary": "已停止运行"}


func _tool_editor_log(args: Dictionary) -> Dictionary:
	var wanted: int = clampi(int(args.get("lines", 200)), 10, 5000)
	var log_path := Utils.log_path()
	if not FileAccess.file_exists(log_path):
		return {"ok": false, "error": "找不到编辑器日志（是否还未运行过项目？）: %s" % log_path}
	var file := FileAccess.open(log_path, FileAccess.READ)
	if file == null:
		return {"ok": false, "error": "无法打开编辑器日志: %s" % log_path}
	var size := file.get_length()
	var start := int(max(0, size - MAX_LOG_BYTES))
	file.seek(start)
	var text := file.get_buffer(size - start).get_string_from_utf8()
	file.close()
	var all_lines := text.replace("\r\n", "\n").split("\n")
	while all_lines.size() > 0 and str(all_lines[all_lines.size() - 1]).strip_edges().is_empty():
		all_lines.remove_at(all_lines.size() - 1)
	var tail: Array = []
	var from := int(max(0, all_lines.size() - wanted))
	for i in range(from, all_lines.size()):
		tail.append(str(all_lines[i]))
	return {
		"ok": true,
		"data": {
			"path": log_path.replace("\\", "/"),
			"total_lines": all_lines.size(),
			"lines": tail,
			"text": "\n".join(tail)
		},
		"summary": "编辑器日志最后 %d 行" % tail.size()
	}


func _tool_get_errors(args: Dictionary) -> Dictionary:
	var severity := str(args.get("severity", "error")).strip_edges().to_lower()
	if severity not in ["error", "warning", "all"]:
		return {"ok": false, "error": "severity 只能是 error / warning / all"}
	var max_lines := clampi(int(args.get("max_lines", 200)), 1, 2000)
	var max_bytes := clampi(int(args.get("max_bytes", 512 * 1024)), 1024, 4 * 1024 * 1024)
	var grep := str(args.get("grep", ""))
	var has_since := args.has("since") and str(args.get("since", "")).strip_edges() != ""
	var has_since_seq := args.has("since_seq") and str(args.get("since_seq", "")).strip_edges() != ""
	var read: Dictionary
	if has_since:
		var since := int(args.get("since", 0))
		read = Utils.read_log_from(since, max_bytes)
	elif has_since_seq:
		# 只按 Logger 序号续读时不重复吐文件日志里的旧报错。
		var size := Utils.log_size()
		read = {"ok": true, "text": "", "path": Utils.log_path(), "start": size, "end": size, "size": size, "truncated": false}
	else:
		read = Utils.read_log_tail(max_bytes)
	var file_ok := bool(read.get("ok", false))
	if not file_ok and _log_capture == null:
		return {"ok": false, "error": str(read.get("error", "读取日志失败"))}
	var file_errors: Array = []
	if file_ok:
		file_errors = Utils.parse_log_errors(str(read.get("text", "")), severity, grep, max_lines)
	var logger_errors: Array = []
	if _log_capture != null:
		if has_since_seq:
			logger_errors = logger_entries_since(int(args.get("since_seq", 0)), max_lines)
		else:
			logger_errors = logger_entries_recent(max_lines)
		logger_errors = _filter_logger_entries(logger_errors, severity, grep, max_lines)
	var errors: Array = file_errors.duplicate(true)
	for item in logger_errors:
		var duplicate := false
		for existing in errors:
			if str(existing.get("raw", "")) == str(item.get("raw", "")):
				duplicate = true
				break
		if not duplicate:
			errors.append(item)
	if errors.size() > max_lines:
		errors = errors.slice(0, max_lines)
	return {
		"ok": true,
		"data": {
			"path": str(read.get("path", "")).replace("\\", "/"),
			"since": int(read.get("start", 0)),
			"next_offset": int(read.get("end", 0)),
			"log_size": int(read.get("size", 0)),
			"truncated": bool(read.get("truncated", false)),
			"severity": severity,
			"grep": grep,
			"count": errors.size(),
			"file_count": file_errors.size(),
			"logger_count": logger_errors.size(),
			"next_seq": _logger_seq(),
			"errors": Utils.json_value(errors)
		},
		"summary": "读取到 %d 条日志%s" % [errors.size(), "警告" if severity == "warning" else "报错"]
	}


func _filter_logger_entries(entries: Array, severity: String, grep: String, max_lines: int) -> Array:
	var out: Array = []
	var needle := grep.strip_edges().to_lower()
	for item in entries:
		var sev := str(item.get("severity", "error"))
		if severity == "error" and sev != "error":
			continue
		if severity == "warning" and sev != "warning":
			continue
		var raw := str(item.get("raw", ""))
		if not needle.is_empty() and not raw.to_lower().contains(needle):
			continue
		out.append(item)
		if out.size() >= max_lines:
			break
	return out


# ------------------------------------------------------------ 异步 exec --

func _begin_exec(client: Client, request_id, args: Dictionary, started: int, log_start: int = -1, logger_start: int = -1) -> void:
	var user_args: Array = []
	if args.has("args"):
		if typeof(args["args"]) == TYPE_ARRAY:
			user_args = args["args"]
		elif typeof(args["args"]) == TYPE_STRING:
			user_args = _split_args(str(args["args"]))
	var timeout: float = clampf(float(args.get("timeout", 30.0)), 1.0, 600.0)
	for raw in user_args:
		var arg := str(raw)
		if arg in FORBIDDEN_EXEC_ARGS:
			_respond(client, request_id, {"ok": false, "error": "exec_godot 禁止使用参数: %s" % arg}, started, log_start, logger_start)
			return
	var executable := OS.get_executable_path()
	var full_args := PackedStringArray()
	full_args.append("--path")
	full_args.append(Utils.project_root())
	for raw in user_args:
		full_args.append(str(raw))
	var pipe_info = OS.execute_with_pipe(executable, full_args, false)
	if typeof(pipe_info) != TYPE_DICTIONARY or not pipe_info.has("stdio") or pipe_info.get("stdio") == null:
		_respond(client, request_id, {
			"ok": false,
			"error": "无法启动 Godot 子进程: %s" % str(pipe_info)
		}, started, log_start, logger_start)
		return
	var job := ExecJob.new()
	job.client = client
	job.request_id = request_id
	job.pid = int(pipe_info.get("pid", -1))
	job.stdio = pipe_info.get("stdio")
	if pipe_info.has("stderr") and pipe_info["stderr"] != null:
		job.stderr_pipe = pipe_info["stderr"]
	job.deadline_ms = Time.get_ticks_msec() + int(timeout * 1000.0)
	job.started_ms = started
	job.log_start = log_start
	job.logger_start = logger_start
	job.args = full_args
	_jobs[_next_job_id] = job
	_next_job_id += 1


func _tick_jobs() -> void:
	if _jobs.is_empty():
		return
	for job_id in _jobs.keys():
		var job: ExecJob = _jobs[job_id]
		_drain_job(job)
		var alive := job.pid > 0 and OS.is_process_running(job.pid)
		if not alive:
			_drain_job(job)
			_jobs.erase(job_id)
			_finish_job(job, false)
		elif Time.get_ticks_msec() >= job.deadline_ms:
			OS.kill(job.pid)
			job.killed = true
			_drain_job(job)
			_jobs.erase(job_id)
			_finish_job(job, true)


func _drain_job(job: ExecJob) -> void:
	if job.stdio != null:
		for i in 64:
			if job.out_bytes.size() >= MAX_CAPTURE_OUTPUT:
				break
			var chunk: PackedByteArray = job.stdio.get_buffer(65536)
			if chunk.is_empty():
				break
			job.out_bytes.append_array(chunk)
	if job.stderr_pipe != null:
		for i in 64:
			if job.err_bytes.size() >= MAX_CAPTURE_OUTPUT:
				break
			var chunk: PackedByteArray = job.stderr_pipe.get_buffer(65536)
			if chunk.is_empty():
				break
			job.err_bytes.append_array(chunk)


func _finish_job(job: ExecJob, killed: bool) -> void:
	var exit_code := -1
	if job.pid > 0:
		exit_code = OS.get_process_exit_code(job.pid)
	var stdout := job.out_bytes.get_string_from_utf8()
	var stderr_text := job.err_bytes.get_string_from_utf8()
	if job.stdio != null:
		job.stdio.close()
	if job.stderr_pipe != null:
		job.stderr_pipe.close()
	var stderr_errors := Utils.parse_log_errors(stderr_text, "error", "", 20)
	var failed := killed or exit_code != 0 or not stderr_errors.is_empty()
	var diagnostics := _collect_diagnostics(job.log_start, job.logger_start)
	if not stderr_errors.is_empty():
		var stderr_diag := {
			"count": stderr_errors.size(),
			"errors": stderr_errors,
			"source": "exec_godot.stderr"
		}
		diagnostics = stderr_diag if diagnostics.is_empty() else _merge_diagnostics(diagnostics, stderr_diag)
	var data := {
		"exit_code": exit_code,
		"killed": killed,
		"timed_out": killed,
		"stdout": stdout,
		"stderr": stderr_text,
		"stderr_errors": Utils.json_value(stderr_errors),
		"command_line": " ".join(job.args),
		"stdout_truncated": job.out_bytes.size() >= MAX_CAPTURE_OUTPUT,
		"stderr_truncated": job.err_bytes.size() >= MAX_CAPTURE_OUTPUT
	}
	var summary := "Godot 进程结束，退出码 %d" % exit_code
	if killed:
		summary = "Godot 进程超时被杀掉（退出码 %d）" % exit_code
	var payload := {
		"jsonrpc": "2.0",
		"id": job.request_id,
		"ok": not failed,
		"data": data,
		"summary": summary,
		"elapsed_ms": Time.get_ticks_msec() - job.started_ms
	}
	if failed:
		var message := summary
		if not stderr_errors.is_empty():
			message += "\n" + str(stderr_errors[0].get("message", "stderr 中有报错"))
		elif not stderr_text.strip_edges().is_empty():
			message += "\n" + stderr_text.strip_edges().substr(0, 2000)
		payload["error"] = message
	if not diagnostics.is_empty():
		payload["diagnostics"] = Utils.json_value(diagnostics)
	_send(job.client, payload)


func _split_args(text: String) -> Array:
	var out: Array = []
	var current := ""
	var quote := ""
	for i in text.length():
		var ch := text[i]
		if not quote.is_empty():
			if ch == quote:
				quote = ""
			else:
				current += ch
		elif ch == "\"" or ch == "'":
			quote = ch
		elif ch == " " or ch == "\t":
			if not current.is_empty():
				out.append(current)
				current = ""
		else:
			current += ch
	if not current.is_empty():
		out.append(current)
	return out

