@tool
extends EditorPlugin
## Godot MCP Link —— 编辑器插件入口。
##
## 启用后会在编辑器内启动本地 MCP 服务（默认 127.0.0.1:9180），
## 并在右侧停靠栏显示运行状态。AI 客户端通过 bridge/godot_mcp_bridge.py 接入。

const ServerScript = preload("mcp_server.gd")

var _server = null
var _dock: VBoxContainer = null
var _status_label: Label = null
var _clients_label: Label = null
var _port_spin: SpinBox = null
var _toggle_button: Button = null


func _enter_tree() -> void:
	_server = ServerScript.new()
	_server.name = "McpLinkServer"
	add_child(_server)
	_server.status_changed.connect(_refresh_status)
	_build_dock()
	_refresh_status()


func _exit_tree() -> void:
	if _dock != null:
		remove_control_from_docks(_dock)
		_dock.queue_free()
		_dock = null
	if _server != null:
		_server.stop_server()
		_server.queue_free()
		_server = null


# -------------------------------------------------------------------- 面板 --

func _build_dock() -> void:
	_dock = VBoxContainer.new()
	_dock.name = "Godot MCP Link"
	_dock.add_theme_constant_override("separation", 8)

	var title := Label.new()
	title.text = "Godot MCP Link"
	title.add_theme_font_size_override("font_size", 15)
	_dock.add_child(title)

	_status_label = Label.new()
	_status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_dock.add_child(_status_label)

	_clients_label = Label.new()
	_clients_label.modulate = Color(1, 1, 1, 0.65)
	_dock.add_child(_clients_label)

	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 6)
	var port_label := Label.new()
	port_label.text = "端口"
	row.add_child(port_label)
	_port_spin = SpinBox.new()
	_port_spin.min_value = 1024
	_port_spin.max_value = 65535
	_port_spin.step = 1
	_port_spin.custom_minimum_size.x = 92
	_port_spin.value = int(ProjectSettings.get_setting("godot_mcp_link/port", 9180))
	row.add_child(_port_spin)
	_toggle_button = Button.new()
	_toggle_button.text = "启动"
	_toggle_button.pressed.connect(_on_toggle_pressed)
	row.add_child(_toggle_button)
	_dock.add_child(row)

	var copy_button := Button.new()
	copy_button.text = "复制 MCP 客户端配置"
	copy_button.tooltip_text = "把当前端口对应的 MCP 配置复制到剪贴板"
	copy_button.pressed.connect(_on_copy_config)
	_dock.add_child(copy_button)

	var hint := Label.new()
	hint.text = "在 Claude Desktop / Cursor 等客户端的 MCP 配置里指向 bridge/godot_mcp_bridge.py 即可让 AI 直接操作本编辑器。"
	hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	hint.modulate = Color(1, 1, 1, 0.55)
	_dock.add_child(hint)

	add_control_to_dock(EditorPlugin.DOCK_SLOT_RIGHT_UL, _dock)


func _refresh_status() -> void:
	if _server == null or _status_label == null:
		return
	if _server.running:
		_status_label.text = "● 运行中  127.0.0.1:%d" % _server.port
		_status_label.add_theme_color_override("font_color", Color(0.44, 0.9, 0.55))
		_clients_label.text = "已连接 AI 客户端：%d" % _server.get_client_count()
		_toggle_button.text = "停止"
	else:
		_status_label.text = "○ 未启动"
		_status_label.add_theme_color_override("font_color", Color(0.85, 0.55, 0.55))
		_clients_label.text = "服务未运行，AI 客户端无法连接"
		_toggle_button.text = "启动"
	if _port_spin != null:
		_port_spin.editable = not _server.running


func _on_toggle_pressed() -> void:
	if _server == null:
		return
	if _server.running:
		_server.stop_server()
	else:
		var new_port := int(_port_spin.value)
		ProjectSettings.set_setting("godot_mcp_link/port", new_port)
		ProjectSettings.save()
		var result: Dictionary = _server.start_server(new_port)
		if not bool(result.get("ok", false)):
			_status_label.text = "启动失败：%s" % str(result.get("error", "未知错误"))
			_status_label.add_theme_color_override("font_color", Color(0.95, 0.4, 0.4))
			_clients_label.text = "请检查端口是否被占用"
			return
	_refresh_status()


func _on_copy_config() -> void:
	var bridge_path := str(ProjectSettings.get_setting("godot_mcp_link/bridge_path", ""))
	if bridge_path.is_empty():
		bridge_path = "<godot-mcp-link>/bridge/godot_mcp_bridge.py"
	var config := {
		"mcpServers": {
			"godot": {
				"command": "python",
				"args": [bridge_path, "--port", str(_server.port if _server != null else 9180)]
			}
		}
	}
	DisplayServer.clipboard_set(JSON.stringify(config, "  "))
	print("[Godot MCP Link] MCP 客户端配置已复制到剪贴板")
