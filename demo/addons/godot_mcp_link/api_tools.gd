@tool
extends RefCounted
## Godot MCP Link —— 通用 API 层。
##
## 目标：Godot 里能调用的东西都能通过这一层调用，而不是为 1000+ 个类各生成一个工具。
##
##   - 任意类：ClassDB 静态方法、继承链、全部方法/属性/信号/常量
##   - 任意对象：场景节点、编辑器单例、资源、脚本、Autoload
##   - 任意方法：实例方法 / 静态方法，参数按方法签名自动转换
##   - 任意属性：读取 / 写入（场景节点走撤销栈）
##   - 任意信号：emit / connect / disconnect / list
##   - 任意代码：表达式求值、GDScript 语句块（在编辑器上下文执行）

const Utils = preload("gd_utils.gd")

const TOOL_NAMES := [
	"godot_call",
	"godot_get_property",
	"godot_set_property",
	"godot_describe",
	"godot_list_classes",
	"godot_list_singletons",
	"godot_instantiate",
	"godot_signal",
	"godot_eval",
	"godot_run_script",
	"godot_api_audit",
]

const MAX_CODE_CHARS := 20000
const MAX_METHODS := 400
const MAX_PROPERTIES := 300
const MAX_SIGNALS := 200
const MAX_CONSTANTS := 300

var server = null
var editor_tools = null


func _init(p_server = null, p_editor_tools = null) -> void:
	server = p_server
	editor_tools = p_editor_tools


func has_tool(tool_name: String) -> bool:
	return TOOL_NAMES.has(tool_name)


func call_tool(tool_name: String, args: Dictionary) -> Dictionary:
	match tool_name:
		"godot_call": return _tool_call(args)
		"godot_get_property": return _tool_get_property(args)
		"godot_set_property": return _tool_set_property(args)
		"godot_describe": return _tool_describe(args)
		"godot_list_classes": return _tool_list_classes(args)
		"godot_list_singletons": return _tool_list_singletons(args)
		"godot_instantiate": return _tool_instantiate(args)
		"godot_signal": return _tool_signal(args)
		"godot_eval": return _tool_eval(args)
		"godot_run_script": return _tool_run_script(args)
		"godot_api_audit": return _tool_api_audit(args)
	return _err("未知工具: %s" % tool_name)


# ------------------------------------------------------------------ 基础 --

func _ok(data: Variant, summary: String = "") -> Dictionary:
	var result := {"ok": true, "data": data}
	if not summary.is_empty():
		result["summary"] = summary
	return result


func _err(message: String) -> Dictionary:
	return {"ok": false, "error": message}


func _root() -> Node:
	return EditorInterface.get_edited_scene_root()


func _resolve_node(path_text: String) -> Node:
	var root := _root()
	if root == null:
		return null
	var p := path_text.strip_edges()
	if p.is_empty() or p == "." or p == "/" or p == "/root":
		return root
	if p.begins_with("/root/"):
		p = p.substr(6)
	return root.get_node_or_null(NodePath(p))


func _dict_ok(result: Dictionary) -> bool:
	return bool(result.get("ok", false))


func _log_seq() -> int:
	if server != null and server.has_method("logger_seq"):
		return int(server.call("logger_seq"))
	return -1


func _errors_since(log_start: int, logger_start: int) -> Array:
	var errors := Utils.collect_errors_since(log_start, 20)
	if server != null and server.has_method("logger_entries_since"):
		for item in server.call("logger_entries_since", logger_start, 20):
			var duplicate := false
			for existing in errors:
				if str(existing.get("raw", "")) == str(item.get("raw", "")):
					duplicate = true
					break
			if not duplicate:
				errors.append(item)
	return errors


func _obj_result(obj: Object, kind: String) -> Dictionary:
	return {"ok": true, "object": obj, "kind": kind}


## 解析 target 语法，返回 {ok, object, kind}
func _resolve_target(target_text: String) -> Dictionary:
	var t := target_text.strip_edges()
	if t.is_empty() or t == "." or t == "node" or t == "root" or t == "scene":
		var root := _root()
		if root == null:
			return {"ok": false, "error": "当前没有打开的场景，请先用 open_scene 或 create_scene"}
		return _obj_result(root, "node")
	match t:
		"editor", "EditorInterface":
			return _obj_result(EditorInterface, "editor")
		"editor_settings", "EditorSettings":
			return _obj_result(EditorInterface.get_editor_settings(), "editor")
		"undo_redo", "EditorUndoRedoManager":
			return _obj_result(EditorInterface.get_editor_undo_redo(), "editor")
		"selection", "EditorSelection":
			return _obj_result(EditorInterface.get_selection(), "editor")
		"resource_filesystem", "EditorFileSystem":
			return _obj_result(EditorInterface.get_resource_filesystem(), "editor")
		"script_editor", "ScriptEditor":
			return _obj_result(EditorInterface.get_script_editor(), "editor")
		"inspector", "EditorInspector":
			return _obj_result(EditorInterface.get_inspector(), "editor")
		"editor_paths", "EditorPaths":
			return _obj_result(EditorInterface.get_editor_paths(), "editor")
		"editor_toaster", "EditorToaster":
			return _obj_result(EditorInterface.get_editor_toaster(), "editor")
	if t.begins_with("singleton:"):
		var singleton_name := t.substr(10)
		var singleton = Engine.get_singleton(singleton_name)
		if singleton == null:
			return {"ok": false, "error": "找不到全局单例: %s（可用 godot_list_singletons 查看）" % singleton_name}
		return _obj_result(singleton, "singleton")
	if t.begins_with("resource:"):
		var res_path := t.substr(9)
		var res = load(res_path)
		if res == null:
			return {"ok": false, "error": "无法加载资源: %s" % res_path}
		return _obj_result(res, "resource")
	if t.begins_with("script:"):
		var script_path := t.substr(7)
		var script = load(script_path)
		if script == null or not (script is Script):
			return {"ok": false, "error": "无法加载脚本: %s" % script_path}
		return _obj_result(script, "script")
	if t.begins_with("autoload:"):
		var autoload_name := t.substr(9)
		var root_node := _root()
		if root_node == null:
			return {"ok": false, "error": "当前没有打开的场景"}
		var autoload_node := root_node.get_node_or_null(NodePath("/root/" + autoload_name))
		if autoload_node == null:
			return {"ok": false, "error": "编辑器里找不到 Autoload 节点 /root/%s（只有 @tool 脚本或运行中才会实例化）" % autoload_name}
		return _obj_result(autoload_node, "node")
	if t.begins_with("node:"):
		var node := _resolve_node(t.substr(5))
		if node == null:
			return {"ok": false, "error": "找不到节点: %s" % t.substr(5)}
		return _obj_result(node, "node")
	if t.begins_with("res://"):
		var resource = load(t)
		if resource == null:
			return {"ok": false, "error": "无法加载资源: %s" % t}
		return _obj_result(resource, "resource")
	if t.begins_with("class:"):
		return {"ok": false, "error": "class: 目标只支持 godot_call（静态方法）和 godot_describe（类描述）"}
	var direct := _resolve_node(t)
	if direct != null:
		return _obj_result(direct, "node")
	return {
		"ok": false,
		"error": "无法解析目标 '%s'。支持：. / node:路径 / singleton:名称 / resource:路径 / script:路径 / autoload:名称 / editor / editor_settings / undo_redo / selection / class:类名" % t
	}


# ------------------------------------------------------------ 方法调用 --

func _tool_call(args: Dictionary) -> Dictionary:
	var target := str(args.get("target", ".")).strip_edges()
	var method := str(args.get("method", "")).strip_edges()
	if method.is_empty():
		return _err("缺少 method 参数")
	var raw_args: Array = []
	if args.has("args"):
		if typeof(args["args"]) != TYPE_ARRAY:
			return _err("args 必须是数组")
		raw_args = args["args"]
	if target.begins_with("class:"):
		return _call_static(target.substr(6), method, raw_args)
	var resolved := _resolve_target(target)
	if not _dict_ok(resolved):
		return _err(str(resolved.get("error", "目标解析失败")))
	var obj: Object = resolved["object"]
	if obj == null:
		return _err("目标对象为空: %s" % target)
	if not obj.has_method(method):
		return _err("对象 %s（%s）没有方法 %s。相近方法：%s" % [
			target, obj.get_class(), method, ", ".join(_similar_methods(obj, method))])
	var info := _find_method_info(obj, method)
	var converted := _coerce_args(info, raw_args)
	var defs: Array = info.get("args", []) if not info.is_empty() else []
	var vararg := (int(info.get("flags", 0)) & METHOD_FLAG_VARARG) != 0
	if not vararg and converted.size() > defs.size():
		return _err("参数过多：%s 需要 %d 个参数，收到 %d 个" % [method, defs.size(), converted.size()])
	var result = obj.callv(method, converted)
	return _ok({
		"target": target,
		"class": obj.get_class(),
		"method": method,
		"args": Utils.json_value(raw_args),
		"result": Utils.json_value(result),
		"result_type": Utils.type_name(typeof(result))
	}, "已调用 %s.%s" % [obj.get_class(), method])


func _call_static(type_name: String, method: String, raw_args: Array) -> Dictionary:
	if not ClassDB.class_exists(type_name):
		return _err("未知类: %s（可用 godot_list_classes 搜索）" % type_name)
	if not ClassDB.class_has_method(type_name, method):
		return _err("类 %s 没有方法 %s" % [type_name, method])
	var info := {}
	for m in ClassDB.class_get_method_list(type_name, false):
		if str(m.get("name", "")) != method:
			continue
		if (int(m.get("flags", 0)) & METHOD_FLAG_STATIC) != 0:
			info = m
			break
	if info.is_empty():
		return _err("%s.%s 不是静态方法。实例方法请用 node:/singleton:/resource: 作为 target。" % [type_name, method])
	var converted := _coerce_args(info, raw_args)
	var call_args: Array = [type_name, method]
	call_args.append_array(converted)
	var result = ClassDB.callv("class_call_static", call_args)
	return _ok({
		"class": type_name,
		"method": method,
		"static": true,
		"args": Utils.json_value(raw_args),
		"result": Utils.json_value(result),
		"result_type": Utils.type_name(typeof(result))
	}, "已静态调用 %s.%s" % [type_name, method])


func _find_method_info(obj: Object, method: String) -> Dictionary:
	for info in obj.get_method_list():
		if str(info.get("name", "")) == method:
			return info
	return {}


func _similar_methods(obj: Object, method: String) -> Array:
	var needle := method.to_lower()
	var exact_prefix: Array = []
	var contains: Array = []
	for info in obj.get_method_list():
		var name := str(info.get("name", ""))
		if name.begins_with("_"):
			continue
		var lower := name.to_lower()
		if lower.begins_with(needle) and exact_prefix.size() < 8:
			exact_prefix.append(name)
		elif lower.contains(needle) and contains.size() < 8:
			contains.append(name)
	var out := exact_prefix + contains
	if out.is_empty():
		for info in obj.get_method_list():
			var name := str(info.get("name", ""))
			if name.begins_with("_"):
				continue
			out.append(name)
			if out.size() >= 12:
				break
	return out


func _coerce_args(info: Dictionary, raw_args: Array) -> Array:
	var defs: Array = info.get("args", []) if not info.is_empty() else []
	var out: Array = []
	for i in raw_args.size():
		var value = _decode_special(raw_args[i])
		if i < defs.size():
			var def: Dictionary = defs[i]
			value = Utils.coerce(
				value,
				int(def.get("type", TYPE_NIL)),
				int(def.get("hint", 0)),
				str(def.get("hint_string", ""))
			)
		out.append(value)
	return out


## 支持用特殊字典传对象：
##   {"$node": "Player/Camera"} / {"$resource": "res://x.tres"} / {"$singleton": "OS"}
##   {"$script": "res://x.gd"} / {"$class": "Timer"} / {"$editor": true}
##   {"$callable": {"target": "node:.", "method": "reset"}}
func _decode_special(value: Variant) -> Variant:
	if typeof(value) == TYPE_ARRAY:
		var out: Array = []
		for item in value:
			out.append(_decode_special(item))
		return out
	if typeof(value) != TYPE_DICTIONARY:
		return value
	var dict: Dictionary = value
	if dict.size() == 1:
		if dict.has("$node"):
			return _resolve_node(str(dict["$node"]))
		if dict.has("$resource"):
			var path := str(dict["$resource"])
			return load(path) if ResourceLoader.exists(path) else null
		if dict.has("$singleton"):
			return Engine.get_singleton(str(dict["$singleton"]))
		if dict.has("$script"):
			return load(str(dict["$script"]))
		if dict.has("$class"):
			var type_name := str(dict["$class"])
			return ClassDB.instantiate(type_name) if ClassDB.can_instantiate(type_name) else null
		if dict.has("$editor"):
			return EditorInterface
		if dict.has("$callable"):
			var spec = dict["$callable"]
			if typeof(spec) == TYPE_DICTIONARY:
				var resolved := _resolve_target(str(spec.get("target", ".")))
				var method := str(spec.get("method", ""))
				if _dict_ok(resolved) and not method.is_empty():
					var target_obj: Object = resolved["object"]
					if target_obj != null and target_obj.has_method(method):
						return Callable(target_obj, method)
			return null
	return dict


# ------------------------------------------------------------ 属性读写 --

func _tool_get_property(args: Dictionary) -> Dictionary:
	var target := str(args.get("target", "."))
	var prop := str(args.get("property", "")).strip_edges()
	if prop.is_empty():
		return _err("缺少 property 参数")
	var resolved := _resolve_target(target)
	if not _dict_ok(resolved):
		return _err(str(resolved.get("error", "目标解析失败")))
	var obj: Object = resolved["object"]
	if obj == null:
		return _err("目标对象为空: %s" % target)
	var value
	if prop.contains(":") or prop.contains("/"):
		var node_path := NodePath(prop)
		value = obj.get_indexed(node_path)
	else:
		var info := _prop_info(obj, prop)
		if info.is_empty():
			return _err("对象 %s（%s）没有属性 %s。相近属性：%s" % [
				target, obj.get_class(), prop, ", ".join(_similar_properties(obj, prop))])
		value = obj.get(prop)
	return _ok({
		"target": target,
		"class": obj.get_class(),
		"property": prop,
		"value": Utils.json_value(value),
		"type": Utils.type_name(typeof(value))
	}, "读取 %s.%s" % [obj.get_class(), prop])


func _tool_set_property(args: Dictionary) -> Dictionary:
	var target := str(args.get("target", "."))
	var prop := str(args.get("property", "")).strip_edges()
	if prop.is_empty():
		return _err("缺少 property 参数")
	if not args.has("value"):
		return _err("缺少 value 参数")
	var resolved := _resolve_target(target)
	if not _dict_ok(resolved):
		return _err(str(resolved.get("error", "目标解析失败")))
	var obj: Object = resolved["object"]
	if obj == null:
		return _err("目标对象为空: %s" % target)
	var raw_value = args["value"]
	var old_value
	var new_value
	var is_scene_node := obj is Node and _root() != null and (obj == _root() or _root().is_ancestor_of(obj))
	if prop.contains(":") or prop.contains("/"):
		var node_path := NodePath(prop)
		old_value = obj.get_indexed(node_path)
		new_value = _decode_special(raw_value)
		obj.set_indexed(node_path, new_value)
	else:
		var info := _prop_info(obj, prop)
		if info.is_empty():
			return _err("对象 %s（%s）没有属性 %s。相近属性：%s" % [
				target, obj.get_class(), prop, ", ".join(_similar_properties(obj, prop))])
		old_value = obj.get(prop)
		new_value = Utils.coerce(
			_decode_special(raw_value),
			int(info.get("type", TYPE_NIL)),
			int(info.get("hint", 0)),
			str(info.get("hint_string", ""))
		)
		if is_scene_node:
			var undo := EditorInterface.get_editor_undo_redo()
			undo.create_action("MCP 设置属性: %s.%s" % [obj.get_class(), prop])
			undo.add_do_property(obj, prop, new_value)
			undo.add_undo_property(obj, prop, old_value)
			undo.commit_action()
		else:
			obj.set(prop, new_value)
	if is_scene_node:
		EditorInterface.mark_scene_as_unsaved()
	return _ok({
		"target": target,
		"class": obj.get_class(),
		"property": prop,
		"old": Utils.json_value(old_value),
		"value": Utils.json_value(new_value),
		"undo": is_scene_node
	}, "设置 %s.%s" % [obj.get_class(), prop])


func _prop_info(obj: Object, prop: String) -> Dictionary:
	for info in obj.get_property_list():
		if str(info.get("name", "")) == prop:
			return info
	return {}


func _similar_properties(obj: Object, prop: String) -> Array:
	var needle := prop.to_lower()
	var out: Array = []
	for info in obj.get_property_list():
		var name := str(info.get("name", ""))
		if name.is_empty() or name.begins_with("_"):
			continue
		if name.to_lower().contains(needle):
			out.append(name)
		if out.size() >= 10:
			break
	return out


# ------------------------------------------------------------ 反射描述 --

func _tool_describe(args: Dictionary) -> Dictionary:
	var target := str(args.get("target", "."))
	var include_inherited := bool(args.get("include_inherited", true))
	var include_private := bool(args.get("include_private", false))
	var max_items: int = clampi(int(args.get("max_items", MAX_METHODS)), 10, 2000)
	if target.begins_with("class:"):
		return _describe_class(target.substr(6), include_inherited, max_items, include_private)
	var resolved := _resolve_target(target)
	if not _dict_ok(resolved):
		return _err(str(resolved.get("error", "目标解析失败")))
	var obj: Object = resolved["object"]
	if obj == null:
		return _err("目标对象为空: %s" % target)
	var cls_name := obj.get_class()
	var data := {
		"target": target,
		"kind": resolved["kind"],
		"class": cls_name,
		"inherits": _inheritance_chain(cls_name),
		"script": _object_script(obj)
	}
	var methods: Array = []
	var method_list: Array = obj.get_method_list()
	for info in method_list:
		var name := str(info.get("name", ""))
		if name.begins_with("_") and not include_private:
			continue
		var flags := int(info.get("flags", 0))
		methods.append({
			"name": name,
			"args": _format_args(info.get("args", [])),
			"returns": Utils.type_name(int(info.get("return", {}).get("type", TYPE_NIL))),
			"static": (flags & METHOD_FLAG_STATIC) != 0
		})
		if methods.size() >= max_items:
			break
	data["methods"] = methods
	data["methods_truncated"] = methods.size() >= max_items

	var properties: Array = []
	for info in obj.get_property_list():
		var pname := str(info.get("name", ""))
		var usage := int(info.get("usage", 0))
		if pname.is_empty() or (pname.begins_with("_") and not include_private):
			continue
		if (usage & (PROPERTY_USAGE_GROUP | PROPERTY_USAGE_CATEGORY | PROPERTY_USAGE_SUBGROUP)) != 0:
			continue
		properties.append({
			"name": pname,
			"type": Utils.type_name(int(info.get("type", TYPE_NIL))),
			"hint_string": str(info.get("hint_string", "")),
			"usage": usage,
			"value": Utils.json_value(obj.get(pname))
		})
		if properties.size() >= max_items:
			break
	data["properties"] = properties
	data["properties_truncated"] = properties.size() >= max_items

	var signals: Array = []
	for info in obj.get_signal_list():
		signals.append({
			"name": str(info.get("name", "")),
			"args": _format_args(info.get("args", []))
		})
		if signals.size() >= MAX_SIGNALS:
			break
	data["signals"] = signals
	data["signals_truncated"] = signals.size() >= MAX_SIGNALS

	return _ok(data, "描述 %s（%s）" % [target, cls_name])


func _describe_class(type_name: String, include_inherited: bool, max_items: int, include_private: bool = false) -> Dictionary:
	if not ClassDB.class_exists(type_name):
		return _err("未知类型: %s（可用 godot_list_classes 搜索）" % type_name)
	var no_inheritance := not include_inherited
	var data := {
		"target": "class:" + type_name,
		"kind": "class",
		"class": type_name,
		"inherits": _inheritance_chain(type_name),
		"instantiable": ClassDB.can_instantiate(type_name),
		"script": ""
	}
	var methods: Array = []
	for info in ClassDB.class_get_method_list(type_name, no_inheritance):
		var name := str(info.get("name", ""))
		if name.begins_with("_") and not include_private:
			continue
		var flags := int(info.get("flags", 0))
		methods.append({
			"name": name,
			"args": _format_args(info.get("args", [])),
			"returns": Utils.type_name(int(info.get("return", {}).get("type", TYPE_NIL))),
			"static": (flags & METHOD_FLAG_STATIC) != 0,
			"const": (flags & METHOD_FLAG_CONST) != 0,
			"vararg": (flags & METHOD_FLAG_VARARG) != 0
		})
		if methods.size() >= max_items:
			break
	data["methods"] = methods
	data["methods_truncated"] = methods.size() >= max_items

	var properties: Array = []
	for info in ClassDB.class_get_property_list(type_name, no_inheritance):
		var pname := str(info.get("name", ""))
		if pname.is_empty() or (pname.begins_with("_") and not include_private):
			continue
		var usage := int(info.get("usage", 0))
		if (usage & (PROPERTY_USAGE_EDITOR | PROPERTY_USAGE_STORAGE)) == 0:
			continue
		if (usage & (PROPERTY_USAGE_GROUP | PROPERTY_USAGE_CATEGORY | PROPERTY_USAGE_SUBGROUP)) != 0:
			continue
		if pname.contains("/"):
			continue
		properties.append({
			"name": pname,
			"type": Utils.type_name(int(info.get("type", TYPE_NIL))),
			"hint_string": str(info.get("hint_string", ""))
		})
		if properties.size() >= max_items:
			break
	data["properties"] = properties
	data["properties_truncated"] = properties.size() >= max_items

	var signals: Array = []
	for info in ClassDB.class_get_signal_list(type_name, no_inheritance):
		signals.append({
			"name": str(info.get("name", "")),
			"args": _format_args(info.get("args", []))
		})
		if signals.size() >= MAX_SIGNALS:
			break
	data["signals"] = signals
	data["signals_truncated"] = signals.size() >= MAX_SIGNALS

	var constants: Array = []
	for constant in ClassDB.class_get_integer_constant_list(type_name, no_inheritance):
		constants.append({
			"name": constant,
			"value": ClassDB.class_get_integer_constant(type_name, constant),
			"enum": ClassDB.class_get_integer_constant_enum(type_name, constant)
		})
		if constants.size() >= MAX_CONSTANTS:
			break
	data["constants"] = constants
	data["constants_truncated"] = constants.size() >= MAX_CONSTANTS

	var enums := {}
	for enum_name in ClassDB.class_get_enum_list(type_name, no_inheritance):
		var values := {}
		for constant in ClassDB.class_get_integer_constant_list(type_name, no_inheritance):
			if ClassDB.class_get_integer_constant_enum(type_name, constant) == enum_name:
				values[constant] = ClassDB.class_get_integer_constant(type_name, constant)
		enums[enum_name] = values
	data["enums"] = enums
	return _ok(data, "描述类 %s" % type_name)


func _format_args(args_list: Array) -> Array:
	var out: Array = []
	for arg in args_list:
		out.append({
			"name": str(arg.get("name", "")),
			"type": Utils.type_name(int(arg.get("type", TYPE_NIL)))
		})
	return out


func _object_script(obj: Object) -> String:
	var scr = obj.get_script()
	if scr != null and scr is Script:
		return (scr as Script).resource_path
	return ""


func _inheritance_chain(type_name: String) -> Array:
	var chain: Array = []
	var current := type_name
	var guard := 0
	while not current.is_empty() and guard < 32:
		chain.append(current)
		current = ClassDB.get_parent_class(current)
		guard += 1
	return chain


# ------------------------------------------------------------ 类与单例 --

func _tool_list_classes(args: Dictionary) -> Dictionary:
	var filter := str(args.get("filter", "")).to_lower()
	var inherits := str(args.get("inherits", ""))
	var instantiable_only := bool(args.get("instantiable_only", false))
	var offset: int = maxi(0, int(args.get("offset", 0)))
	var limit: int = clampi(int(args.get("limit", 200)), 1, 2000)
	var matched: Array = []
	for name in ClassDB.get_class_list():
		var cls_name := str(name)
		if not filter.is_empty() and not cls_name.to_lower().contains(filter):
			continue
		if not inherits.is_empty() and not _is_subclass_of(cls_name, inherits):
			continue
		if instantiable_only and not ClassDB.can_instantiate(cls_name):
			continue
		matched.append(cls_name)
	var page: Array = []
	var end_index: int = mini(matched.size(), offset + limit)
	for i in range(offset, end_index):
		var cls_name: String = matched[i]
		page.append({
			"name": cls_name,
			"inherits": ClassDB.get_parent_class(cls_name),
			"instantiable": ClassDB.can_instantiate(cls_name)
		})
	return _ok({
		"filter": filter,
		"inherits": inherits,
		"total": matched.size(),
		"offset": offset,
		"count": page.size(),
		"has_more": end_index < matched.size(),
		"classes": page
	}, "共 %d 个匹配类，返回 %d 个" % [matched.size(), page.size()])


func _is_subclass_of(child: String, base: String) -> bool:
	if child == base:
		return true
	var current := child
	var guard := 0
	while not current.is_empty() and guard < 32:
		current = ClassDB.get_parent_class(current)
		if current == base:
			return true
		guard += 1
	return false


func _tool_list_singletons(_args: Dictionary) -> Dictionary:
	var engine_list: Array = []
	for name in Engine.get_singleton_list():
		var singleton = Engine.get_singleton(name)
		engine_list.append({
			"name": str(name),
			"class": singleton.get_class() if singleton != null else "",
			"target": "singleton:" + str(name)
		})
	engine_list.sort_custom(func(a, b): return str(a["name"]) < str(b["name"]))
	var editor_list: Array = []
	_add_editor_target(editor_list, "EditorInterface", "editor", EditorInterface)
	_add_editor_target(editor_list, "EditorSettings", "editor_settings", EditorInterface.get_editor_settings())
	_add_editor_target(editor_list, "EditorUndoRedoManager", "undo_redo", EditorInterface.get_editor_undo_redo())
	_add_editor_target(editor_list, "EditorSelection", "selection", EditorInterface.get_selection())
	_add_editor_target(editor_list, "EditorFileSystem", "resource_filesystem", EditorInterface.get_resource_filesystem())
	_add_editor_target(editor_list, "ScriptEditor", "script_editor", EditorInterface.get_script_editor())
	_add_editor_target(editor_list, "EditorInspector", "inspector", EditorInterface.get_inspector())
	_add_editor_target(editor_list, "EditorPaths", "editor_paths", EditorInterface.get_editor_paths())
	_add_editor_target(editor_list, "EditorToaster", "editor_toaster", EditorInterface.get_editor_toaster())
	return _ok({
		"engine_singletons": engine_list,
		"engine_count": engine_list.size(),
		"editor_objects": editor_list,
		"editor_count": editor_list.size()
	}, "%d 个引擎单例（编辑器内含 EditorInterface / EditorFileSystem）+ %d 个编辑器对象" % [
		engine_list.size(), editor_list.size()])


func _add_editor_target(list: Array, name: String, target: String, obj: Object) -> void:
	list.append({
		"name": name,
		"target": target,
		"class": obj.get_class() if obj != null else ""
	})


# ------------------------------------------------------------ 实例化 --

func _tool_instantiate(args: Dictionary) -> Dictionary:
	var type_name := str(args.get("type", "")).strip_edges()
	if type_name.is_empty():
		return _err("缺少 type 参数")
	if not ClassDB.class_exists(type_name):
		return _err("未知类型: %s" % type_name)
	if not ClassDB.can_instantiate(type_name):
		return _err("%s 不能实例化（抽象类或单例）。可用 godot_list_singletons 查看单例。" % type_name)
	var instance = ClassDB.instantiate(type_name)
	if instance == null:
		return _err("实例化 %s 失败" % type_name)
	if instance is Node:
		var node_args := {
			"parent": str(args.get("parent", ".")),
			"type": type_name,
			"name": str(args.get("name", "")),
			"properties": args.get("properties", {})
		}
		if editor_tools != null:
			return editor_tools.call_tool("add_node", node_args)
		return _err("编辑器工具未初始化，无法添加节点")
	if instance is Resource:
		var warnings: Array = []
		var applied: Array = []
		if args.has("properties") and typeof(args["properties"]) == TYPE_DICTIONARY:
			applied = _apply_object_props(instance, args["properties"], warnings)
		var save_path := str(args.get("path", "")).strip_edges()
		if not save_path.is_empty():
			var res_path := Utils.normalize_path(save_path)
			if res_path.is_empty() or not Utils.is_inside_project(res_path):
				return _err("保存路径必须位于项目内")
			Utils.ensure_parent_dir(res_path)
			var err: int = ResourceSaver.save(instance, res_path)
			if err != OK:
				return _err("保存资源失败: error %d" % err)
			EditorInterface.get_resource_filesystem().update_file(res_path)
			return _ok({
				"type": type_name,
				"saved_to": res_path,
				"properties_set": applied,
				"warnings": warnings
			}, "已创建资源并保存到 %s" % res_path)
		return _ok({
			"type": type_name,
			"resource_path": instance.resource_path,
			"note": "未指定 path，资源仅存在于内存中（返回后可能被释放）",
			"properties_set": applied,
			"warnings": warnings
		}, "已实例化资源 %s" % type_name)
	var prop_warnings: Array = []
	var prop_applied: Array = []
	if args.has("properties") and typeof(args["properties"]) == TYPE_DICTIONARY:
		prop_applied = _apply_object_props(instance, args["properties"], prop_warnings)
	return _ok({
		"type": type_name,
		"class": instance.get_class(),
		"note": "该对象不会持久化；如需保留请用 godot_call / godot_run_script 自行处理",
		"properties_set": prop_applied,
		"warnings": prop_warnings
	}, "已实例化对象 %s" % type_name)


func _apply_object_props(obj: Object, props: Dictionary, warnings: Array) -> Array:
	var applied: Array = []
	for key in props.keys():
		var prop := str(key)
		var info := _prop_info(obj, prop)
		if info.is_empty():
			warnings.append("属性不存在，已跳过: " + prop)
			continue
		obj.set(prop, Utils.coerce(props[key], int(info.get("type", TYPE_NIL)), int(info.get("hint", 0)), str(info.get("hint_string", ""))))
		applied.append(prop)
	return applied


# ------------------------------------------------------------ 信号 --

func _tool_signal(args: Dictionary) -> Dictionary:
	var action := str(args.get("action", "list")).to_lower()
	var target := str(args.get("target", "."))
	var resolved := _resolve_target(target)
	if not _dict_ok(resolved):
		return _err(str(resolved.get("error", "目标解析失败")))
	var obj: Object = resolved["object"]
	if obj == null:
		return _err("目标对象为空: %s" % target)
	if action == "list":
		var signals: Array = []
		for info in obj.get_signal_list():
			signals.append({"name": str(info.get("name", "")), "args": _format_args(info.get("args", []))})
		return _ok({"target": target, "signals": signals}, "列出 %d 个信号" % signals.size())
	var signal_name := str(args.get("signal", "")).strip_edges()
	if signal_name.is_empty():
		return _err("缺少 signal 参数")
	if not obj.has_signal(signal_name):
		var names: Array = []
		for info in obj.get_signal_list():
			names.append(str(info.get("name", "")))
		return _err("对象 %s（%s）没有信号 %s。现有信号：%s" % [target, obj.get_class(), signal_name, ", ".join(names)])
	if action == "emit":
		var raw: Array = args.get("args", []) if typeof(args.get("args", [])) == TYPE_ARRAY else []
		var converted := _coerce_signal_args(obj, signal_name, raw)
		var call_args: Array = [signal_name]
		call_args.append_array(converted)
		obj.callv("emit_signal", call_args)
		return _ok({"target": target, "signal": signal_name, "args": Utils.json_value(raw)}, "已发出信号 %s" % signal_name)
	var dest_target := str(args.get("to_target", ""))
	if dest_target.is_empty():
		return _err("connect/disconnect 需要 to_target")
	var dest_resolved := _resolve_target(dest_target)
	if not _dict_ok(dest_resolved):
		return _err(str(dest_resolved.get("error", "目标解析失败")))
	var dest: Object = dest_resolved["object"]
	var dest_method := str(args.get("method", "")).strip_edges()
	if dest_method.is_empty():
		return _err("connect/disconnect 需要 method")
	if not dest.has_method(dest_method):
		return _err("目标对象 %s（%s）没有方法 %s" % [dest_target, dest.get_class(), dest_method])
	var callable := Callable(dest, dest_method)
	if action == "connect":
		if obj.is_connected(signal_name, callable):
			return _ok({"target": target, "signal": signal_name, "to": dest_target, "method": dest_method, "already": true}, "信号已连接")
		var flags := int(args.get("flags", 0))
		obj.connect(signal_name, callable, flags)
		return _ok({"target": target, "signal": signal_name, "to": dest_target, "method": dest_method, "flags": flags}, "已连接信号")
	if action == "disconnect":
		if not obj.is_connected(signal_name, callable):
			return _ok({"target": target, "signal": signal_name, "to": dest_target, "method": dest_method, "connected": false}, "本来就没有连接")
		obj.disconnect(signal_name, callable)
		return _ok({"target": target, "signal": signal_name, "to": dest_target, "method": dest_method, "connected": false}, "已断开信号")
	return _err("未知 action: %s（支持 list / emit / connect / disconnect）" % action)


func _coerce_signal_args(obj: Object, signal_name: String, raw: Array) -> Array:
	var defs: Array = []
	for info in obj.get_signal_list():
		if str(info.get("name", "")) == signal_name:
			defs = info.get("args", [])
			break
	var out: Array = []
	for i in raw.size():
		var value = _decode_special(raw[i])
		if i < defs.size():
			var def: Dictionary = defs[i]
			value = Utils.coerce(
				value,
				int(def.get("type", TYPE_NIL)),
				int(def.get("hint", 0)),
				str(def.get("hint_string", ""))
			)
		out.append(value)
	return out


# ------------------------------------------------------ 任意代码执行 --

func _tool_eval(args: Dictionary) -> Dictionary:
	var expression := str(args.get("expression", "")).strip_edges()
	if expression.is_empty():
		return _err("缺少 expression 参数")
	if expression.length() > MAX_CODE_CHARS:
		return _err("表达式过长（上限 %d 字符）" % MAX_CODE_CHARS)
	return _execute_gdscript("return (" + expression + ")", "表达式")


func _tool_run_script(args: Dictionary) -> Dictionary:
	var code := str(args.get("code", ""))
	if code.strip_edges().is_empty():
		return _err("缺少 code 参数")
	if code.length() > MAX_CODE_CHARS:
		return _err("代码过长（上限 %d 字符）" % MAX_CODE_CHARS)
	return _execute_gdscript(code, "脚本")


func _execute_gdscript(body: String, kind: String) -> Dictionary:
	var lines := body.replace("\r\n", "\n").split("\n")
	var source := "extends RefCounted\n\n\nfunc run(__server, __impl):\n"
	source += "\tvar root: Node = EditorInterface.get_edited_scene_root()\n"
	source += "\tvar scene: Node = root\n"
	for line in lines:
		source += "\t" + line + "\n"
	var script := GDScript.new()
	script.source_code = source
	var compile_start := Utils.log_size()
	var reload_error := script.reload()
	if reload_error != OK:
		var compile_errors := Utils.collect_errors_since(compile_start, 20)
		var check_output := ""
		var check_exit := -1
		if compile_errors.is_empty():
			# 内存编译只给错误码；用 CLI --check-only 拿到具体行号。
			var checked := Utils.check_script_source(source, false)
			compile_errors = checked.get("errors", [])
			check_output = str(checked.get("output", ""))
			check_exit = int(checked.get("exit_code", -1))
			for item in compile_errors:
				var generated_line := int(item.get("line", -1))
				var original_file := str(item.get("file", ""))
				item["generated_file"] = original_file
				if original_file.begins_with("res://mcp_precheck_"):
					item["source_line"] = generated_line - 6 if generated_line > 6 else -1
					item["file"] = "<godot_run_script>"
		if compile_errors.is_empty() and not check_output.strip_edges().is_empty():
			compile_errors = [{
				"severity": "error",
				"message": check_output.strip_edges().substr(0, 2000),
				"file": "",
				"line": -1,
				"raw": check_output.strip_edges().substr(0, 2000),
				"stack": []
			}]
		var detail := "GDScript 编译失败（error %d）" % reload_error
		if not compile_errors.is_empty():
			var first: Dictionary = compile_errors[0]
			var src_line := int(first.get("source_line", -1))
			if src_line > 0:
				detail += "：脚本第 %d 行 %s" % [src_line, str(first.get("message", ""))]
			else:
				detail += "：" + Utils.format_error(first)
		elif not check_output.strip_edges().is_empty():
			detail += "：" + check_output.strip_edges().substr(0, 2000)
		return {
			"ok": false,
			"error": detail,
			"data": {
				"kind": kind,
				"compiled": false,
				"exit_code": check_exit,
				"errors": Utils.json_value(compile_errors)
			},
			"diagnostics": {
				"count": compile_errors.size(),
				"errors": compile_errors,
				"source": "godot_run_script.compile"
			}
		}
	var instance = script.new()
	if instance == null:
		return _err("临时脚本实例化失败")
	var run_start := Utils.log_size()
	var run_logger_start := _log_seq()
	var result = instance.call("run", self, editor_tools)
	var run_errors := _errors_since(run_start, run_logger_start)
	for item in run_errors:
		var run_file := str(item.get("file", ""))
		if run_file.begins_with("gdscript://") or (run_file.is_empty() and str(item.get("function", "")) == "run"):
			var generated_line := int(item.get("line", -1))
			item["generated_file"] = run_file
			item["source_line"] = generated_line - 6 if generated_line > 6 else -1
			item["file"] = "<godot_run_script>"
	var data := {
		"kind": kind,
		"compiled": true,
		"result": Utils.json_value(result),
		"result_type": Utils.type_name(typeof(result)),
		"errors": Utils.json_value(run_errors)
	}
	if not run_errors.is_empty():
		return {
			"ok": false,
			"error": "执行%s时产生报错：%s" % [kind, _format_run_error(run_errors[0])],
			"data": data,
			"diagnostics": {
				"count": run_errors.size(),
				"errors": run_errors,
				"source": "godot_run_script.runtime"
			}
		}
	return _ok(data, "执行%s成功" % kind)


func _format_run_error(record: Dictionary) -> String:
	var src_line := int(record.get("source_line", -1))
	if src_line > 0:
		return "脚本第 %d 行 %s" % [src_line, str(record.get("message", ""))]
	return Utils.format_error(record)


# ------------------------------------------------------------ 覆盖审计 --

func _tool_api_audit(args: Dictionary) -> Dictionary:
	var started := Time.get_ticks_msec()
	var deep := bool(args.get("deep", false))
	var classes := ClassDB.get_class_list()
	var instantiable_count := 0
	var static_method_count := 0
	var no_method_classes := 0
	var described := 0
	var total_methods := 0
	for name in classes:
		var cls_name := str(name)
		if ClassDB.can_instantiate(cls_name):
			instantiable_count += 1
		var methods := ClassDB.class_get_method_list(cls_name, true)
		if methods.is_empty():
			no_method_classes += 1
		total_methods += methods.size()
		for info in methods:
			if (int(info.get("flags", 0)) & METHOD_FLAG_STATIC) != 0:
				static_method_count += 1
		described += 1

	var singleton_failures: Array = []
	var singleton_count := 0
	for name in Engine.get_singleton_list():
		singleton_count += 1
		var singleton = Engine.get_singleton(name)
		if singleton == null:
			singleton_failures.append({"name": str(name), "error": "get_singleton 返回 null"})
			continue
		if not singleton.has_method("get_class"):
			singleton_failures.append({"name": str(name), "error": "没有 get_class 方法"})
			continue
		var cls := str(singleton.call("get_class"))
		if cls.is_empty():
			singleton_failures.append({"name": str(name), "error": "get_class 返回空"})

	var editor_objects: Array = []
	var editor_failures: Array = []
	var editor_targets := {
		"EditorInterface": EditorInterface,
		"EditorSettings": EditorInterface.get_editor_settings(),
		"EditorUndoRedoManager": EditorInterface.get_editor_undo_redo(),
		"EditorSelection": EditorInterface.get_selection(),
		"EditorFileSystem": EditorInterface.get_resource_filesystem(),
		"ScriptEditor": EditorInterface.get_script_editor(),
		"EditorInspector": EditorInterface.get_inspector(),
		"EditorPaths": EditorInterface.get_editor_paths(),
		"EditorToaster": EditorInterface.get_editor_toaster()
	}
	for key in editor_targets.keys():
		var obj = editor_targets[key]
		if obj == null:
			editor_failures.append(key)
			continue
		editor_objects.append({"name": key, "class": obj.get_class(), "method_count": obj.get_method_list().size()})

	var static_probe_ok := false
	var static_probe_value = ClassDB.callv("class_call_static", ["FileAccess", "file_exists", "res://project.godot"])
	static_probe_ok = typeof(static_probe_value) == TYPE_BOOL

	var editor_method_count := EditorInterface.get_method_list().size()
	var verdict := "all_reachable"
	if not singleton_failures.is_empty() or not editor_failures.is_empty() or not static_probe_ok:
		verdict = "issues_found"
	var deep_checks := {}
	if deep:
		deep_checks = _run_deep_checks(classes)
		if not bool(deep_checks.get("ok", true)):
			verdict = "issues_found"

	return _ok({
		"godot_version": str(Engine.get_version_info().get("string", "")),
		"classes": classes.size(),
		"classes_described": described,
		"classes_without_own_methods": no_method_classes,
		"total_own_methods": total_methods,
		"instantiable_classes": instantiable_count,
		"static_methods": static_method_count,
		"engine_singletons": singleton_count,
		"singleton_failures": singleton_failures,
		"editor_objects": editor_objects,
		"editor_failures": editor_failures,
		"editor_interface_methods": editor_method_count,
		"static_call_probe": static_probe_ok,
		"deep_checks": deep_checks,
		"verdict": verdict,
		"elapsed_ms": Time.get_ticks_msec() - started
	}, "审计完成：%d 个类 / %d 个可实例化 / %d 个静态方法 / %d 个单例" % [
		classes.size(), instantiable_count, static_method_count, singleton_count])


func _run_deep_checks(classes: PackedStringArray) -> Dictionary:
	var missing_methods: Array = []
	var checked_methods := 0
	for cls_name in classes:
		for info in ClassDB.class_get_method_list(cls_name, true):
			var method_name := str(info.get("name", ""))
			var flags := int(info.get("flags", 0))
			# 虚拟方法（_process 等）由脚本重写；Object 核心方法（free 等）不在 ClassDB 索引里
			if method_name.begins_with("_") and (flags & METHOD_FLAG_VIRTUAL) != 0:
				continue
			if (flags & METHOD_FLAG_OBJECT_CORE) != 0:
				continue
			if cls_name == "Object" and method_name == "free":
				continue
			checked_methods += 1
			if not ClassDB.class_has_method(cls_name, method_name, true):
				missing_methods.append("%s.%s" % [cls_name, method_name])
	var probe_types := [
		"Node", "Node2D", "Control", "Resource", "Image", "Gradient", "Environment",
		"Timer", "Button", "Label", "Sprite2D", "Camera2D", "CharacterBody2D",
		"Area2D", "RigidBody2D", "AudioStreamPlayer", "AnimationPlayer", "Shader",
		"Curve", "NoiseTexture2D", "PackedScene", "StyleBoxFlat", "Theme", "FontFile"
	]
	var probe_failures: Array = []
	for type_name in probe_types:
		var instance = ClassDB.instantiate(type_name)
		if instance == null:
			probe_failures.append(type_name)
			continue
		if instance is Node:
			(instance as Node).free()
	return {
		"ok": missing_methods.is_empty() and probe_failures.is_empty(),
		"methods_index_checked": checked_methods,
		"missing_methods": missing_methods.slice(0, 50),
		"missing_method_count": missing_methods.size(),
		"instantiate_probe_count": probe_types.size(),
		"instantiate_probe_failures": probe_failures
	}
