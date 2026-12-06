@tool
extends RefCounted
## Godot MCP Link —— 通用工具函数（路径、JSON 安全转换、属性类型转换）。
##
## 这个脚本不持有任何状态，所有方法都是 static，供 mcp_server.gd / editor_tools.gd 调用。

# 允许在 read_file / search_in_files 中按文本读取的扩展名
const TEXT_EXTENSIONS := [
	"gd", "gdshader", "shader", "tscn", "tres", "res", "cfg", "godot", "import",
	"json", "md", "txt", "csv", "tsv", "xml", "yaml", "yml", "toml", "ini",
	"svg", "html", "css", "js", "po", "pot", "log", "gitignore", "gitattributes",
	"theme", "translation", "escn", "gdextension", "uid"
]


# ---------------------------------------------------------------- 路径处理 --

## 项目根目录绝对路径（不带结尾斜杠），形如 C:/Users/name/MyGame
static func project_root() -> String:
	var p := ProjectSettings.globalize_path("res://").replace("\\", "/")
	while p.ends_with("/"):
		p = p.substr(0, p.length() - 1)
	return p


## 把各种写法统一成 res:// 路径；不在项目内则返回空字符串
static func normalize_path(path: String) -> String:
	var p := path.replace("\\", "/").strip_edges()
	if p.is_empty():
		return ""
	if p == "res://":
		return p
	if p.begins_with("res://"):
		return "res://" + _collapse_slashes(p.substr(6))
	if p.begins_with("user://"):
		return p
	var root := project_root()
	var lower := p.to_lower()
	var lower_root := root.to_lower()
	if lower.begins_with(lower_root + "/"):
		return "res://" + _collapse_slashes(p.substr(root.length() + 1))
	if p.begins_with("/"):
		return "res://" + _collapse_slashes(p.substr(1))
	# Windows 盘符但不是本项目
	if p.length() >= 2 and p[1] == ":":
		return ""
	return "res://" + _collapse_slashes(p)


static func _collapse_slashes(p: String) -> String:
	var parts := p.split("/", false)
	return "/".join(parts)


static func is_inside_project(res_path: String) -> bool:
	return res_path.begins_with("res://") and not res_path.contains("..")


static func absolute_path(res_path: String) -> String:
	return ProjectSettings.globalize_path(res_path)


static func ensure_parent_dir(res_path: String) -> void:
	var dir := absolute_path(res_path).get_base_dir()
	if not DirAccess.dir_exists_absolute(dir):
		DirAccess.make_dir_recursive_absolute(dir)


# ------------------------------------------------------------ 读取/写入文件 --

static func read_text(res_path: String, max_bytes: int = 200000) -> Dictionary:
	var abs := absolute_path(res_path)
	if not FileAccess.file_exists(abs):
		return {"ok": false, "error": "文件不存在: %s" % res_path}
	var f := FileAccess.open(abs, FileAccess.READ)
	if f == null:
		return {"ok": false, "error": "无法打开文件: %s (error %d)" % [res_path, FileAccess.get_open_error()]}
	var size := f.get_length()
	var take := int(min(size, max_bytes))
	var bytes := f.get_buffer(take)
	f.close()
	return {
		"ok": true,
		"text": bytes.get_string_from_utf8(),
		"size": size,
		"truncated": size > max_bytes
	}


static func write_text(res_path: String, content: String) -> Dictionary:
	if not is_inside_project(res_path):
		return {"ok": false, "error": "路径必须位于项目 res:// 内: %s" % res_path}
	ensure_parent_dir(res_path)
	var abs := absolute_path(res_path)
	var f := FileAccess.open(abs, FileAccess.WRITE)
	if f == null:
		return {"ok": false, "error": "写入失败: %s (error %d)" % [res_path, FileAccess.get_open_error()]}
	f.store_string(content)
	f.close()
	return {"ok": true, "path": res_path, "bytes": content.to_utf8_buffer().size()}


static func file_size(res_path: String) -> int:
	var abs := absolute_path(res_path)
	if not FileAccess.file_exists(abs):
		return -1
	var f := FileAccess.open(abs, FileAccess.READ)
	if f == null:
		return -1
	var size := f.get_length()
	f.close()
	return size


# ----------------------------------------------------------- JSON 安全转换 --

## 把 Godot 的 Variant 转成可以 JSON.stringify 的结构
static func json_value(value: Variant) -> Variant:
	match typeof(value):
		TYPE_NIL:
			return null
		TYPE_BOOL:
			return bool(value)
		TYPE_INT:
			return int(value)
		TYPE_FLOAT:
			var f := float(value)
			return f if is_finite(f) else str(f)
		TYPE_STRING:
			return String(value)
		TYPE_STRING_NAME:
			return String(value)
		TYPE_NODE_PATH:
			return str(value)
		TYPE_VECTOR2:
			return {"x": value.x, "y": value.y}
		TYPE_VECTOR2I:
			return {"x": int(value.x), "y": int(value.y)}
		TYPE_VECTOR3:
			return {"x": value.x, "y": value.y, "z": value.z}
		TYPE_VECTOR3I:
			return {"x": int(value.x), "y": int(value.y), "z": int(value.z)}
		TYPE_VECTOR4:
			return {"x": value.x, "y": value.y, "z": value.z, "w": value.w}
		TYPE_VECTOR4I:
			return {"x": int(value.x), "y": int(value.y), "z": int(value.z), "w": int(value.w)}
		TYPE_COLOR:
			return "#" + (value as Color).to_html(true)
		TYPE_RECT2:
			return {
				"position": {"x": value.position.x, "y": value.position.y},
				"size": {"x": value.size.x, "y": value.size.y}
			}
		TYPE_RECT2I:
			return {
				"position": {"x": int(value.position.x), "y": int(value.position.y)},
				"size": {"x": int(value.size.x), "y": int(value.size.y)}
			}
		TYPE_QUATERNION:
			return {"x": value.x, "y": value.y, "z": value.z, "w": value.w}
		TYPE_ARRAY:
			var arr: Array = []
			for item in value:
				arr.append(json_value(item))
			return arr
		TYPE_DICTIONARY:
			var dict := {}
			for key in value:
				dict[str(key)] = json_value(value[key])
			return dict
		TYPE_PACKED_STRING_ARRAY, TYPE_PACKED_INT32_ARRAY, TYPE_PACKED_INT64_ARRAY, \
		TYPE_PACKED_FLOAT32_ARRAY, TYPE_PACKED_FLOAT64_ARRAY, TYPE_PACKED_BYTE_ARRAY, \
		TYPE_PACKED_VECTOR2_ARRAY, TYPE_PACKED_VECTOR3_ARRAY, TYPE_PACKED_COLOR_ARRAY:
			var packed: Array = []
			for item in value:
				packed.append(json_value(item))
			return packed
		TYPE_OBJECT:
			var obj: Object = value
			if obj == null:
				return null
			if obj is Resource:
				var res := obj as Resource
				if not res.resource_path.is_empty():
					return res.resource_path
			return "<%s>" % obj.get_class()
		TYPE_CALLABLE, TYPE_SIGNAL:
			return "<%s>" % str(typeof(value))
		_:
			var text := str(value)
			return text


## 属性类型名称，用于 get_node_properties / get_class_info
static func type_name(type: int) -> String:
	match type:
		TYPE_NIL: return "nil"
		TYPE_BOOL: return "bool"
		TYPE_INT: return "int"
		TYPE_FLOAT: return "float"
		TYPE_STRING: return "String"
		TYPE_STRING_NAME: return "StringName"
		TYPE_NODE_PATH: return "NodePath"
		TYPE_VECTOR2: return "Vector2"
		TYPE_VECTOR2I: return "Vector2i"
		TYPE_VECTOR3: return "Vector3"
		TYPE_VECTOR3I: return "Vector3i"
		TYPE_VECTOR4: return "Vector4"
		TYPE_VECTOR4I: return "Vector4i"
		TYPE_COLOR: return "Color"
		TYPE_RECT2: return "Rect2"
		TYPE_RECT2I: return "Rect2i"
		TYPE_OBJECT: return "Object"
		TYPE_ARRAY: return "Array"
		TYPE_DICTIONARY: return "Dictionary"
		TYPE_PACKED_STRING_ARRAY: return "PackedStringArray"
		TYPE_PACKED_INT32_ARRAY: return "PackedInt32Array"
		TYPE_PACKED_INT64_ARRAY: return "PackedInt64Array"
		TYPE_PACKED_FLOAT32_ARRAY: return "PackedFloat32Array"
		TYPE_PACKED_FLOAT64_ARRAY: return "PackedFloat64Array"
		TYPE_PACKED_BYTE_ARRAY: return "PackedByteArray"
		TYPE_PACKED_VECTOR2_ARRAY: return "PackedVector2Array"
		TYPE_PACKED_VECTOR3_ARRAY: return "PackedVector3Array"
		TYPE_PACKED_COLOR_ARRAY: return "PackedColorArray"
		TYPE_TRANSFORM2D: return "Transform2D"
		TYPE_TRANSFORM3D: return "Transform3D"
		TYPE_BASIS: return "Basis"
		TYPE_QUATERNION: return "Quaternion"
		TYPE_PLANE: return "Plane"
		TYPE_AABB: return "AABB"
		TYPE_PROJECTION: return "Projection"
		TYPE_CALLABLE: return "Callable"
		TYPE_SIGNAL: return "Signal"
		_: return "Variant(%d)" % type


# ------------------------------------------------------ 从 JSON 值转回 Variant --

## 按目标属性类型把 JSON 传入的值转换成 Godot 值。
## hint / hint_string 用于枚举（字符串 -> 序号）。
static func coerce(value: Variant, type: int, hint: int = 0, hint_string: String = "") -> Variant:
	if value == null:
		return null
	match type:
		TYPE_BOOL:
			if typeof(value) == TYPE_STRING:
				return String(value).to_lower() in ["true", "1", "yes", "on"]
			return bool(value)
		TYPE_INT:
			if typeof(value) == TYPE_STRING and hint == PROPERTY_HINT_ENUM:
				var idx := _enum_index(hint_string, String(value))
				if idx >= 0:
					return idx
			if typeof(value) == TYPE_BOOL:
				return 1 if value else 0
			return int(value)
		TYPE_FLOAT:
			return float(value)
		TYPE_STRING:
			return str(value)
		TYPE_STRING_NAME:
			return StringName(str(value))
		TYPE_NODE_PATH:
			return NodePath(str(value))
		TYPE_VECTOR2:
			return _to_vec2(value)
		TYPE_VECTOR2I:
			return Vector2i(_to_vec2(value))
		TYPE_VECTOR3:
			return _to_vec3(value)
		TYPE_VECTOR3I:
			return Vector3i(_to_vec3(value))
		TYPE_VECTOR4:
			return _to_vec4(value)
		TYPE_VECTOR4I:
			return Vector4i(_to_vec4(value))
		TYPE_COLOR:
			return _to_color(value)
		TYPE_RECT2:
			return _to_rect2(value)
		TYPE_RECT2I:
			return Rect2i(_to_rect2(value))
		TYPE_OBJECT:
			return _to_object(value)
		TYPE_PACKED_STRING_ARRAY, TYPE_PACKED_INT32_ARRAY, TYPE_PACKED_INT64_ARRAY, \
		TYPE_PACKED_FLOAT32_ARRAY, TYPE_PACKED_FLOAT64_ARRAY, TYPE_PACKED_BYTE_ARRAY, \
		TYPE_PACKED_VECTOR2_ARRAY, TYPE_PACKED_VECTOR3_ARRAY, TYPE_PACKED_COLOR_ARRAY:
			return _to_packed(value, type)
		TYPE_ARRAY, TYPE_DICTIONARY:
			return value
		TYPE_TRANSFORM2D, TYPE_TRANSFORM3D, TYPE_BASIS, TYPE_QUATERNION, \
		TYPE_PLANE, TYPE_AABB, TYPE_PROJECTION:
			if typeof(value) == TYPE_STRING:
				var parsed = str_to_var(String(value))
				if parsed != null:
					return parsed
			return value
	if typeof(value) == TYPE_STRING:
		var fallback = str_to_var(String(value))
		if fallback != null:
			return fallback
	return value


static func _enum_index(hint_string: String, needle: String) -> int:
	var options := hint_string.split(",")
	for i in options.size():
		var label := options[i].strip_edges()
		var colon := label.find(":")
		if colon >= 0:
			label = label.substr(colon + 1).strip_edges()
		if label.to_lower() == needle.to_lower():
			return i
	return -1


static func _to_vec2(value: Variant) -> Vector2:
	match typeof(value):
		TYPE_VECTOR2:
			return value
		TYPE_VECTOR2I:
			return Vector2(value)
		TYPE_ARRAY:
			if value.size() >= 2:
				return Vector2(float(value[0]), float(value[1]))
		TYPE_DICTIONARY:
			return Vector2(float(value.get("x", 0.0)), float(value.get("y", 0.0)))
		TYPE_INT, TYPE_FLOAT:
			return Vector2(float(value), float(value))
		TYPE_STRING:
			var parsed = str_to_var(String(value))
			if typeof(parsed) == TYPE_VECTOR2:
				return parsed
	return Vector2.ZERO


static func _to_vec3(value: Variant) -> Vector3:
	match typeof(value):
		TYPE_VECTOR3:
			return value
		TYPE_VECTOR3I:
			return Vector3(value)
		TYPE_ARRAY:
			if value.size() >= 3:
				return Vector3(float(value[0]), float(value[1]), float(value[2]))
		TYPE_DICTIONARY:
			return Vector3(float(value.get("x", 0.0)), float(value.get("y", 0.0)), float(value.get("z", 0.0)))
		TYPE_STRING:
			var parsed = str_to_var(String(value))
			if typeof(parsed) == TYPE_VECTOR3:
				return parsed
	return Vector3.ZERO


static func _to_vec4(value: Variant) -> Vector4:
	match typeof(value):
		TYPE_VECTOR4:
			return value
		TYPE_ARRAY:
			if value.size() >= 4:
				return Vector4(float(value[0]), float(value[1]), float(value[2]), float(value[3]))
		TYPE_DICTIONARY:
			return Vector4(
				float(value.get("x", 0.0)), float(value.get("y", 0.0)),
				float(value.get("z", 0.0)), float(value.get("w", 0.0))
			)
		TYPE_STRING:
			var parsed = str_to_var(String(value))
			if typeof(parsed) == TYPE_VECTOR4:
				return parsed
	return Vector4.ZERO


static func _to_color(value: Variant) -> Color:
	match typeof(value):
		TYPE_COLOR:
			return value
		TYPE_ARRAY:
			if value.size() >= 3:
				var a := float(value[3]) if value.size() >= 4 else 1.0
				return Color(float(value[0]), float(value[1]), float(value[2]), a)
		TYPE_DICTIONARY:
			return Color(
				float(value.get("r", 0.0)), float(value.get("g", 0.0)),
				float(value.get("b", 0.0)), float(value.get("a", 1.0))
			)
		TYPE_INT:
			return Color.hex(value)
		TYPE_STRING:
			var s := String(value).strip_edges()
			if s.is_valid_html_color():
				return Color.from_string(s, Color.MAGENTA)
			var parsed = str_to_var(s)
			if typeof(parsed) == TYPE_COLOR:
				return parsed
	return Color.MAGENTA


static func _to_rect2(value: Variant) -> Rect2:
	match typeof(value):
		TYPE_RECT2:
			return value
		TYPE_DICTIONARY:
			var pos = value.get("position", value.get("pos", {"x": 0, "y": 0}))
			var size = value.get("size", {"x": 0, "y": 0})
			return Rect2(_to_vec2(pos), _to_vec2(size))
		TYPE_ARRAY:
			if value.size() >= 4:
				return Rect2(float(value[0]), float(value[1]), float(value[2]), float(value[3]))
		TYPE_STRING:
			var parsed = str_to_var(String(value))
			if typeof(parsed) == TYPE_RECT2:
				return parsed
	return Rect2()


static func _to_object(value: Variant) -> Object:
	var path := ""
	if typeof(value) == TYPE_STRING:
		path = String(value)
	elif typeof(value) == TYPE_DICTIONARY:
		path = str(value.get("path", ""))
	if not path.is_empty() and ResourceLoader.exists(path):
		return load(path)
	if value is Object:
		return value
	return null


static func _to_packed(value: Variant, type: int) -> Variant:
	if typeof(value) == TYPE_STRING:
		var parsed = str_to_var(String(value))
		if parsed != null and typeof(parsed) == type:
			return parsed
	if typeof(value) != TYPE_ARRAY and typeof(value) != TYPE_PACKED_STRING_ARRAY:
		return value
	var arr: Array = []
	for item in value:
		arr.append(item)
	match type:
		TYPE_PACKED_STRING_ARRAY:
			var out := PackedStringArray()
			for item in arr:
				out.append(str(item))
			return out
		TYPE_PACKED_INT32_ARRAY:
			var out32 := PackedInt32Array()
			for item in arr:
				out32.append(int(item))
			return out32
		TYPE_PACKED_INT64_ARRAY:
			var out64 := PackedInt64Array()
			for item in arr:
				out64.append(int(item))
			return out64
		TYPE_PACKED_FLOAT32_ARRAY:
			var outf32 := PackedFloat32Array()
			for item in arr:
				outf32.append(float(item))
			return outf32
		TYPE_PACKED_FLOAT64_ARRAY:
			var outf64 := PackedFloat64Array()
			for item in arr:
				outf64.append(float(item))
			return outf64
		TYPE_PACKED_BYTE_ARRAY:
			var outb := PackedByteArray()
			for item in arr:
				outb.append(int(item))
			return outb
		TYPE_PACKED_VECTOR2_ARRAY:
			var outv2 := PackedVector2Array()
			for item in arr:
				outv2.append(_to_vec2(item))
			return outv2
		TYPE_PACKED_VECTOR3_ARRAY:
			var outv3 := PackedVector3Array()
			for item in arr:
				outv3.append(_to_vec3(item))
			return outv3
		TYPE_PACKED_COLOR_ARRAY:
			var outc := PackedColorArray()
			for item in arr:
				outc.append(_to_color(item))
			return outc
	return value


# ------------------------------------------------------------ 日志与诊断 --

const LOG_READ_BYTES := 512 * 1024
const LOG_TAIL_BYTES := 2 * 1024 * 1024
const LOG_MAX_ERRORS := 2000


## Godot 编辑器日志路径。运行项目时，项目输出通常也会汇总到这里。
static func log_path() -> String:
	return OS.get_user_data_dir().path_join("logs").path_join("godot.log")


static func log_size() -> int:
	var path := log_path()
	if not FileAccess.file_exists(path):
		return 0
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return 0
	var size := int(file.get_length())
	file.close()
	return size


## 从字节偏移读取日志。offset 超过文件长度时视为日志被截断，从 0 重新读。
static func read_log_from(offset: int, max_bytes: int = LOG_READ_BYTES) -> Dictionary:
	var path := log_path()
	if not FileAccess.file_exists(path):
		return {
			"ok": false,
			"error": "找不到编辑器日志（是否还未运行过项目？）: %s" % path,
			"path": path, "start": 0, "end": 0, "size": 0,
			"text": "", "truncated": false
		}
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return {
			"ok": false,
			"error": "无法打开编辑器日志: %s (error %d)" % [path, FileAccess.get_open_error()],
			"path": path, "start": 0, "end": 0, "size": 0,
			"text": "", "truncated": false
		}
	var size := int(file.get_length())
	var start := clampi(offset, 0, size)
	if offset > size:
		start = 0
	var take := int(min(size - start, maxi(1, max_bytes)))
	file.seek(start)
	var bytes := file.get_buffer(take)
	file.close()
	var end := start + bytes.size()
	return {
		"ok": true,
		"path": path,
		"start": start,
		"end": end,
		"size": size,
		"text": bytes.get_string_from_utf8(),
		"truncated": end < size
	}


## 读取日志尾部，用于首次调用 godot_get_errors 时不用传 since。
static func read_log_tail(max_bytes: int = LOG_TAIL_BYTES) -> Dictionary:
	var size := log_size()
	var start := maxi(0, size - maxi(1, max_bytes))
	return read_log_from(start, max_bytes)


## 解析日志里的 ERROR / SCRIPT ERROR / WARNING 块。
## severity: error | warning | all；grep 对完整错误块做不区分大小写过滤。
static func parse_log_errors(text: String, severity: String = "error", grep: String = "", max_lines: int = 200) -> Array:
	var out: Array = []
	var lines := text.replace("\r\n", "\n").split("\n")
	var current: Dictionary = {}
	var needle := grep.strip_edges().to_lower()
	var limit := clampi(max_lines, 1, LOG_MAX_ERRORS)
	for raw_line in lines:
		var line := str(raw_line)
		var sev := _log_line_severity(line)
		if not sev.is_empty():
			if not current.is_empty():
				_finish_log_record(current, out, severity, needle)
			current = {
				"severity": sev,
				"message": line.strip_edges(),
				"file": "",
				"line": -1,
				"raw": line,
				"stack": []
			}
			continue
		if current.is_empty():
			continue
		var trimmed := line.strip_edges()
		if trimmed.is_empty():
			_finish_log_record(current, out, severity, needle)
			current = {}
			continue
		if trimmed.begins_with("at:") or trimmed.begins_with("at "):
			current["stack"].append(trimmed)
			current["raw"] = str(current["raw"]) + "\n" + line
			_extract_log_location(current, trimmed)
			continue
		if trimmed.begins_with("GDScript") or trimmed.begins_with("C++") or trimmed.begins_with("Object"):
			current["raw"] = str(current["raw"]) + "\n" + line
			continue
		# 遇到无关行就结束当前块，避免把后面的普通日志算进报错。
		_finish_log_record(current, out, severity, needle)
		current = {}
	if not current.is_empty():
		_finish_log_record(current, out, severity, needle)
	if out.size() > limit:
		out = out.slice(0, limit)
	return out


static func _finish_log_record(record: Dictionary, out: Array, severity_filter: String, grep: String) -> void:
	var sev := str(record.get("severity", ""))
	if severity_filter == "error" and sev != "error":
		return
	if severity_filter == "warning" and sev != "warning":
		return
	var raw := str(record.get("raw", ""))
	if not grep.is_empty() and not raw.to_lower().contains(grep):
		return
	out.append(record)


static func _log_line_severity(line: String) -> String:
	var t := line.strip_edges()
	if t.is_empty():
		return ""
	var lower := t.to_lower()
	if (lower.begins_with("script error:") or lower.begins_with("error:")
		or lower.begins_with("user error:") or lower.begins_with("fatal:")
		or lower.begins_with("parse error:") or lower.begins_with("parser error:")):
		return "error"
	if (lower.begins_with("script warning:") or lower.begins_with("warning:")
		or lower.begins_with("user warning:")):
		return "warning"
	return ""


static func _extract_log_location(record: Dictionary, line: String) -> void:
	if int(record.get("line", -1)) >= 0:
		return
	var re := RegEx.new()
	if re.compile("(res://[^\\s:()]+\\.(?:gd|cs|shader|gdshader|tscn|tres))(?::(\\d+))?") == OK:
		var m := re.search(line)
		if m != null:
			record["file"] = m.get_string(1)
			var line_text := m.get_string(2)
			if not line_text.is_empty():
				record["line"] = int(line_text)
			return
	var re_cpp := RegEx.new()
	if re_cpp.compile("([A-Za-z0-9_./\\\\-]+\\.(?:cpp|h|hpp|gd|cs))(?::(\\d+))") == OK:
		var m_cpp := re_cpp.search(line)
		if m_cpp != null:
			record["file"] = m_cpp.get_string(1)
			record["line"] = int(m_cpp.get_string(2))


## 收集一次操作期间新增的报错。没有新增报错时返回空字典。
static func collect_diagnostics(start_offset: int, max_errors: int = 20) -> Dictionary:
	var end := log_size()
	if end <= start_offset:
		return {}
	var read := read_log_from(start_offset, LOG_READ_BYTES)
	if not bool(read.get("ok", false)):
		return {}
	var errors := parse_log_errors(str(read.get("text", "")), "error", "", max_errors)
	if errors.is_empty():
		return {}
	return {
		"count": errors.size(),
		"errors": errors,
		"log_path": str(read.get("path", "")),
		"from_offset": int(read.get("start", start_offset)),
		"to_offset": int(read.get("end", end)),
		"truncated": bool(read.get("truncated", false))
	}


static func collect_errors_since(start_offset: int, max_errors: int = 20) -> Array:
	var diagnostics := collect_diagnostics(start_offset, max_errors)
	return diagnostics.get("errors", []) if not diagnostics.is_empty() else []


static func text_has_error(text: String) -> bool:
	return not parse_log_errors(text, "error", "", 1).is_empty()


static func format_error(record: Dictionary) -> String:
	var file := str(record.get("file", ""))
	var line := int(record.get("line", -1))
	var message := str(record.get("message", "未知报错"))
	if file.is_empty():
		return message
	if line > 0:
		return "%s:%d %s" % [file, line, message]
	return "%s %s" % [file, message]


## 用 Godot CLI 的 --check-only 检查一段脚本源码，返回带行号的解析错误。
## 这是同步调用，只应在内存编译已经失败时用来补全诊断信息。
static func check_script_source(source: String, strip_class_name: bool = false) -> Dictionary:
	var checked := source
	if strip_class_name:
		var lines := checked.replace("\r\n", "\n").split("\n")
		for i in range(lines.size()):
			if lines[i].strip_edges().begins_with("class_name "):
				lines[i] = "# " + lines[i]
		checked = "\n".join(lines)
	var temp_res := "res://mcp_precheck_%d.gd" % Time.get_ticks_usec()
	ensure_parent_dir(temp_res)
	var abs := absolute_path(temp_res)
	var file := FileAccess.open(abs, FileAccess.WRITE)
	if file == null:
		return {"ok": false, "error": "无法创建临时检查脚本: %s" % temp_res, "errors": [], "output": ""}
	file.store_string(checked)
	file.close()
	var args := PackedStringArray()
	args.append("--headless")
	args.append("--path")
	args.append(project_root())
	args.append("--check-only")
	args.append("--script")
	args.append(temp_res)
	var output: Array = []
	var exit_code := OS.execute(OS.get_executable_path(), args, output, true)
	var text := "\n".join(output)
	DirAccess.remove_absolute(abs)
	var errors := parse_log_errors(text, "error", "", 20)
	return {
		"ok": exit_code == 0 and errors.is_empty(),
		"exit_code": exit_code,
		"output": text,
		"errors": errors,
		"temp_path": temp_res
	}
