@tool
extends RefCounted
## Godot MCP Link —— 编辑器工具实现。
##
## 所有函数都返回 {ok: bool, data: Variant, summary: String} 或 {ok: false, error: String}，
## 由 mcp_server.gd 负责打包成 JSON 发给 bridge。
## 场景/节点改动全部通过 EditorUndoRedoManager 提交，编辑器里可以 Ctrl+Z 撤销。

const Utils = preload("gd_utils.gd")

const SELF_ADDON := "res://addons/godot_mcp_link"
const MAX_NODE_DEPTH := 32
const MAX_PROPERTIES := 150

const TOOL_NAMES := [
	"list_files",
	"read_file",
	"write_file",
	"search_in_files",
	"delete_path",
	"create_scene",
	"open_scene",
	"save_scene",
	"get_scene_tree",
	"add_node",
	"set_node_properties",
	"get_node_properties",
	"delete_node",
	"reparent_node",
	"attach_script",
	"create_script",
	"set_project_setting",
	"add_autoload",
	"rescan_filesystem",
	"get_class_info",
	"capture_view",
]

var server = null


func _init(p_server = null) -> void:
	server = p_server


func has_tool(tool_name: String) -> bool:
	return TOOL_NAMES.has(tool_name)


func call_tool(tool_name: String, args: Dictionary) -> Dictionary:
	match tool_name:
		"list_files": return _list_files(args)
		"read_file": return _read_file(args)
		"write_file": return _write_file(args)
		"search_in_files": return _search_in_files(args)
		"delete_path": return _delete_path(args)
		"create_scene": return _create_scene(args)
		"open_scene": return _open_scene(args)
		"save_scene": return _save_scene(args)
		"get_scene_tree": return _get_scene_tree(args)
		"add_node": return _add_node(args)
		"set_node_properties": return _set_node_properties(args)
		"get_node_properties": return _get_node_properties(args)
		"delete_node": return _delete_node(args)
		"reparent_node": return _reparent_node(args)
		"attach_script": return _attach_script(args)
		"create_script": return _create_script(args)
		"set_project_setting": return _set_project_setting(args)
		"add_autoload": return _add_autoload(args)
		"rescan_filesystem": return _rescan_filesystem(args)
		"get_class_info": return _get_class_info(args)
		"capture_view": return _capture_view(args)
	return _err("未知工具: %s" % tool_name)


# ------------------------------------------------------------------ 返回值 --

func _ok(data: Variant, summary: String = "") -> Dictionary:
	var result := {"ok": true, "data": data}
	if not summary.is_empty():
		result["summary"] = summary
	return result


func _err(message: String) -> Dictionary:
	return {"ok": false, "error": message}


# -------------------------------------------------------------- 通用小工具 --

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
	var node := root.get_node_or_null(NodePath(p))
	return node


func _node_path(node: Node) -> String:
	var root := _root()
	if root == null or node == null:
		return ""
	if node == root:
		return "."
	return str(root.get_path_to(node))


func _join(base: String, name: String) -> String:
	if base.ends_with("/"):
		return base + name
	return base + "/" + name


func _prop_info(obj: Object, prop: String) -> Dictionary:
	for info in obj.get_property_list():
		if str(info.get("name", "")) == prop:
			return info
	return {}


func _apply_props(node: Node, props: Dictionary, warnings: Array) -> Array:
	var applied: Array = []
	for key in props.keys():
		var prop := str(key)
		if prop.contains(":"):
			node.set_indexed(NodePath(prop), props[key])
			applied.append(prop)
			continue
		var info := _prop_info(node, prop)
		if info.is_empty():
			if prop.contains("/"):
				var guessed = _coerce_dynamic(node, prop, props[key])
				node.set(prop, guessed)
				if node.get(prop) != null:
					applied.append(prop)
					continue
			warnings.append("属性不存在，已跳过: " + prop)
			continue
		var value = Utils.coerce(
			props[key],
			int(info.get("type", TYPE_NIL)),
			int(info.get("hint", 0)),
			str(info.get("hint_string", ""))
		)
		node.set(prop, value)
		applied.append(prop)
	return applied


## 主题覆盖属性（theme_override_*）等不在常规属性表里，按命名猜类型后直接 set。
func _coerce_dynamic(node: Node, prop: String, value: Variant) -> Variant:
	var current = node.get(prop)
	if current != null:
		return Utils.coerce(value, typeof(current))
	if prop.contains("color"):
		return Utils._to_color(value)
	if prop.contains("font_size") or prop.contains("margin") or prop.contains("separation") \
			or prop.contains("padding") or prop.contains("width"):
		return int(value)
	return value


func _validate_node_name(name_text: String) -> String:
	var n := name_text.strip_edges()
	if n.is_empty():
		return "Node"
	return n.validate_node_name()


func _compose_script(content: String, extends_type: String, script_class: String) -> String:
	var body := content.replace("\r\n", "\n")
	var lines := body.split("\n")
	var insert_at := 0
	while insert_at < lines.size() and lines[insert_at].strip_edges().begins_with("@"):
		insert_at += 1
	var existing := "\n".join(lines)
	var header: Array[String] = []
	if not script_class.is_empty() and not existing.contains("class_name "):
		header.append("class_name " + script_class)
	if not extends_type.is_empty() and not _contains_extends(lines):
		header.append("extends " + extends_type)
	if header.is_empty():
		return body
	var before := "\n".join(lines.slice(0, insert_at)).strip_edges(true, true)
	var after := "\n".join(lines.slice(insert_at)).strip_edges(true, true)
	var prefix := "\n".join(header)
	var parts: Array[String] = []
	if not before.is_empty():
		parts.append(before)
	parts.append(prefix)
	if not after.is_empty():
		parts.append(after)
	return "\n\n".join(parts) + "\n"


func _contains_extends(lines: PackedStringArray) -> bool:
	for line in lines:
		var t := line.strip_edges()
		if t.begins_with("extends ") or t.begins_with("extends\t"):
			return true
	return false


# ------------------------------------------------------------ 文件与搜索 --

func _list_files(args: Dictionary) -> Dictionary:
	var base := Utils.normalize_path(str(args.get("path", "res://")))
	if base.is_empty() or not Utils.is_inside_project(base):
		return _err("路径必须位于项目内: %s" % str(args.get("path", "")))
	var recursive := bool(args.get("recursive", false))
	var limit: int = maxi(1, int(args.get("max_results", 500)))
	var exts := PackedStringArray()
	if args.has("extensions") and typeof(args["extensions"]) == TYPE_ARRAY:
		for e in args["extensions"]:
			exts.append(str(e).to_lower().trim_prefix("."))
	var files: Array = []
	_walk_files(base, recursive, exts, files, limit, 0)
	files.sort()
	return _ok(
		{"path": base, "count": files.size(), "truncated": files.size() >= limit, "files": files},
		"列出 %d 个文件" % files.size()
	)


func _walk_files(
	dir_path: String,
	recursive: bool,
	exts: PackedStringArray,
	out: Array,
	limit: int,
	depth: int
) -> void:
	if out.size() >= limit or depth > 16:
		return
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		if out.size() >= limit:
			break
		if entry.begins_with("."):
			entry = dir.get_next()
			continue
		var full := _join(dir_path, entry)
		if dir.current_is_dir():
			if recursive:
				_walk_files(full, recursive, exts, out, limit, depth + 1)
		elif _ext_match(entry, exts):
			out.append(full)
		entry = dir.get_next()
	dir.list_dir_end()


func _ext_match(file_name: String, exts: PackedStringArray) -> bool:
	if exts.is_empty():
		return true
	return exts.has(file_name.get_extension().to_lower())


func _read_file(args: Dictionary) -> Dictionary:
	var path := Utils.normalize_path(str(args.get("path", "")))
	if path.is_empty() or not Utils.is_inside_project(path):
		return _err("路径必须位于项目内: %s" % str(args.get("path", "")))
	var max_bytes: int = maxi(1, int(args.get("max_bytes", 200000)))
	var res := Utils.read_text(path, max_bytes)
	if not bool(res["ok"]):
		return _err(str(res["error"]))
	var text := str(res["text"])
	var line_count := text.split("\n").size() if not text.is_empty() else 0
	return _ok({
		"path": path,
		"text": text,
		"size": int(res["size"]),
		"lines": line_count,
		"truncated": bool(res["truncated"])
	}, "读取 %s（%d 字节）" % [path, int(res["size"])])


func _write_file(args: Dictionary) -> Dictionary:
	var path := Utils.normalize_path(str(args.get("path", "")))
	if path.is_empty() or not Utils.is_inside_project(path):
		return _err("路径必须位于项目内: %s" % str(args.get("path", "")))
	if not args.has("content"):
		return _err("缺少 content 参数")
	var overwrite := bool(args.get("overwrite", true))
	var abs := Utils.absolute_path(path)
	var existed := FileAccess.file_exists(abs)
	if existed and not overwrite:
		return _err("文件已存在且 overwrite=false: %s" % path)
	var res := Utils.write_text(path, str(args["content"]))
	if not bool(res["ok"]):
		return _err(str(res["error"]))
	_touch_resource(path)
	return _ok({
		"path": path,
		"bytes": int(res["bytes"]),
		"created": not existed,
		"overwritten": existed
	}, "写入 %s（%d 字节）" % [path, int(res["bytes"])])


func _touch_resource(path: String) -> void:
	var ext := path.get_extension().to_lower()
	if ext in ["gd", "cs", "tscn", "scn", "tres", "res", "gdshader", "shader", "theme", "cfg"]:
		EditorInterface.get_resource_filesystem().update_file(path)


func _search_in_files(args: Dictionary) -> Dictionary:
	var query := str(args.get("query", ""))
	if query.is_empty():
		return _err("缺少 query 参数")
	var base := Utils.normalize_path(str(args.get("path", "res://")))
	if base.is_empty() or not Utils.is_inside_project(base):
		return _err("路径必须位于项目内")
	var case_sensitive := bool(args.get("case_sensitive", false))
	var limit: int = maxi(1, int(args.get("max_results", 100)))
	var exts := PackedStringArray()
	if args.has("extensions") and typeof(args["extensions"]) == TYPE_ARRAY:
		for e in args["extensions"]:
			exts.append(str(e).to_lower().trim_prefix("."))
	else:
		exts = PackedStringArray(Utils.TEXT_EXTENSIONS)
	var files: Array = []
	_walk_files(base, true, exts, files, 2000, 0)
	files.sort()
	var needle := query if case_sensitive else query.to_lower()
	var matches: Array = []
	for file_path in files:
		if matches.size() >= limit:
			break
		var res := Utils.read_text(file_path, 1024 * 1024)
		if not bool(res["ok"]):
			continue
		var lines := str(res["text"]).split("\n")
		for i in lines.size():
			var line: String = lines[i]
			var haystack := line if case_sensitive else line.to_lower()
			if haystack.contains(needle):
				matches.append({
					"path": file_path,
					"line": i + 1,
					"text": line.strip_edges().substr(0, 300)
				})
				if matches.size() >= limit:
					break
	return _ok(
		{"query": query, "count": matches.size(), "truncated": matches.size() >= limit, "matches": matches},
		"找到 %d 处匹配" % matches.size()
	)


func _delete_path(args: Dictionary) -> Dictionary:
	if not bool(args.get("confirm", false)):
		return _err("删除操作需要显式传入 confirm=true")
	var path := Utils.normalize_path(str(args.get("path", "")))
	if path.is_empty() or path == "res://" or not Utils.is_inside_project(path):
		return _err("不能删除项目根目录")
	if path == SELF_ADDON or path.begins_with(SELF_ADDON + "/"):
		return _err("不能删除 MCP 插件自身")
	var abs := Utils.absolute_path(path)
	var is_dir := DirAccess.dir_exists_absolute(abs)
	if not is_dir and not FileAccess.file_exists(abs):
		return _err("路径不存在: %s" % path)
	var err := OS.move_to_trash(abs)
	if err != OK:
		if is_dir:
			return _err("无法移入回收站（目录），已拒绝直接删除: %s" % path)
		err = DirAccess.remove_absolute(abs)
		if err != OK:
			return _err("删除失败: %s (error %d)" % [path, err])
	EditorInterface.get_resource_filesystem().scan()
	return _ok({"path": path, "trashed": true}, "已删除 %s" % path)


# ------------------------------------------------------------------ 场景 --

func _create_scene(args: Dictionary) -> Dictionary:
	var path := Utils.normalize_path(str(args.get("path", "")))
	if path.is_empty() or not Utils.is_inside_project(path):
		return _err("路径必须位于项目内")
	if path.get_extension().is_empty():
		path += ".tscn"
	if path.get_extension().to_lower() not in ["tscn", "scn"]:
		return _err("场景文件扩展名必须是 .tscn 或 .scn")
	var overwrite := bool(args.get("overwrite", false))
	if FileAccess.file_exists(Utils.absolute_path(path)) and not overwrite:
		return _err("场景已存在: %s（如需覆盖请传 overwrite=true）" % path)
	var root_type := str(args.get("root_type", "Node2D"))
	if not ClassDB.class_exists(root_type):
		return _err("未知节点类型: %s" % root_type)
	var root = ClassDB.instantiate(root_type)
	if root == null or not (root is Node):
		return _err("无法实例化节点类型: %s" % root_type)
	var root_name := str(args.get("root_name", path.get_file().get_basename()))
	root.name = _validate_node_name(root_name)
	var packed := PackedScene.new()
	var pack_err: int = packed.pack(root)
	root.free()
	if pack_err != OK:
		return _err("打包场景失败: error %d" % pack_err)
	Utils.ensure_parent_dir(path)
	var save_err: int = ResourceSaver.save(packed, path)
	if save_err != OK:
		return _err("保存场景失败: error %d" % save_err)
	EditorInterface.get_resource_filesystem().update_file(path)
	EditorInterface.open_scene_from_path(path)
	return _ok({
		"path": path,
		"root_type": root_type,
		"root_name": str(root_name),
		"opened": true
	}, "已创建并打开场景 %s" % path)


func _open_scene(args: Dictionary) -> Dictionary:
	var path := Utils.normalize_path(str(args.get("path", "")))
	if path.is_empty():
		return _err("缺少 path 参数")
	if not FileAccess.file_exists(Utils.absolute_path(path)):
		return _err("场景不存在: %s" % path)
	EditorInterface.open_scene_from_path(path)
	var root := _root()
	return _ok({
		"path": path,
		"current_scene": root.scene_file_path if root != null else ""
	}, "已打开场景 %s" % path)


func _save_scene(args: Dictionary) -> Dictionary:
	var root := _root()
	if root == null:
		return _err("当前没有打开的场景")
	if args.has("path") and not str(args["path"]).is_empty():
		var path := Utils.normalize_path(str(args["path"]))
		if path.is_empty() or not Utils.is_inside_project(path):
			return _err("路径必须位于项目内")
		Utils.ensure_parent_dir(path)
		EditorInterface.save_scene_as(path)
		EditorInterface.get_resource_filesystem().update_file(path)
		return _ok({"path": path, "saved_as": true}, "场景已另存为 %s" % path)
	EditorInterface.save_scene()
	return _ok({"path": root.scene_file_path, "saved_as": false}, "场景已保存: %s" % root.scene_file_path)


func _get_scene_tree(args: Dictionary) -> Dictionary:
	var root := _root()
	if root == null:
		return _err("当前没有打开的场景")
	var max_depth: int = int(args.get("max_depth", -1))
	var start := _resolve_node(str(args.get("from", ".")))
	if start == null:
		return _err("找不到起始节点: %s" % str(args.get("from", ".")))
	var tree := _walk_node(start, root, 0, max_depth)
	return _ok({
		"scene": root.scene_file_path,
		"root": tree
	}, "读取场景树：%s" % root.scene_file_path)


func _walk_node(node: Node, root: Node, depth: int, max_depth: int) -> Dictionary:
	var script_path := ""
	var scr = node.get_script()
	if scr != null and scr is Script:
		script_path = (scr as Script).resource_path
	var item := {
		"name": String(node.name),
		"type": node.get_class(),
		"path": "." if node == root else str(root.get_path_to(node)),
		"script": script_path,
		"child_count": node.get_child_count()
	}
	if node.get_child_count() > 0 and depth < MAX_NODE_DEPTH and (max_depth < 0 or depth < max_depth):
		var children: Array = []
		for child in node.get_children():
			children.append(_walk_node(child, root, depth + 1, max_depth))
		item["children"] = children
	return item


func _add_node(args: Dictionary) -> Dictionary:
	var root := _root()
	if root == null:
		return _err("当前没有打开的场景")
	var parent := _resolve_node(str(args.get("parent", ".")))
	if parent == null:
		return _err("找不到父节点: %s" % str(args.get("parent", ".")))
	var scene_path := str(args.get("scene_path", ""))
	var type_name := str(args.get("type", ""))
	var node: Node = null
	if not scene_path.is_empty():
		var packed = load(scene_path)
		if packed == null or not (packed is PackedScene):
			return _err("无法加载场景: %s" % scene_path)
		node = (packed as PackedScene).instantiate()
	elif not type_name.is_empty():
		if not ClassDB.class_exists(type_name):
			return _err("未知节点类型: %s" % type_name)
		var created = ClassDB.instantiate(type_name)
		if created == null or not (created is Node):
			return _err("无法实例化节点类型: %s" % type_name)
		node = created
	else:
		return _err("必须提供 type 或 scene_path")
	if node == null:
		return _err("节点创建失败")
	var wanted_name := str(args.get("name", ""))
	if wanted_name.is_empty():
		wanted_name = type_name if not type_name.is_empty() else path_text_from_scene(scene_path)
	node.name = _validate_node_name(wanted_name)
	var warnings: Array = []
	var applied: Array = []
	if args.has("properties") and typeof(args["properties"]) == TYPE_DICTIONARY:
		applied = _apply_props(node, args["properties"], warnings)
	var index: int = int(args.get("index", -1))
	var undo := EditorInterface.get_editor_undo_redo()
	undo.create_action("MCP 添加节点: " + String(node.name))
	undo.add_do_method(parent, "add_child", node, true)
	if index >= 0:
		undo.add_do_method(parent, "move_child", node, index)
	undo.add_do_method(node, "set_owner", root)
	undo.add_do_reference(node)
	undo.add_undo_method(parent, "remove_child", node)
	undo.commit_action()
	EditorInterface.get_selection().clear()
	EditorInterface.get_selection().add_node(node)
	EditorInterface.edit_node(node)
	return _ok({
		"path": _node_path(node),
		"type": node.get_class(),
		"name": String(node.name),
		"parent": _node_path(parent),
		"properties_set": applied,
		"warnings": warnings
	}, "已添加节点 %s (%s)" % [_node_path(node), node.get_class()])


func path_text_from_scene(scene_path: String) -> String:
	return scene_path.get_file().get_basename()


func _set_node_properties(args: Dictionary) -> Dictionary:
	var node := _resolve_node(str(args.get("node_path", ".")))
	if node == null:
		return _err("找不到节点: %s" % str(args.get("node_path", ".")))
	if not args.has("properties") or typeof(args["properties"]) != TYPE_DICTIONARY:
		return _err("缺少 properties 字典")
	var props: Dictionary = args["properties"]
	if props.is_empty():
		return _err("properties 为空")
	var undo := EditorInterface.get_editor_undo_redo()
	undo.create_action("MCP 修改属性: " + String(node.name))
	var applied: Array = []
	var warnings: Array = []
	var direct: Array = []
	for key in props.keys():
		var prop := str(key)
		if prop.contains(":"):
			node.set_indexed(NodePath(prop), props[key])
			applied.append(prop)
			direct.append(prop)
			continue
		var info := _prop_info(node, prop)
		if info.is_empty():
			if prop.contains("/"):
				var dyn_new = _coerce_dynamic(node, prop, props[key])
				var dyn_old = node.get(prop)
				undo.add_do_property(node, prop, dyn_new)
				undo.add_undo_property(node, prop, dyn_old)
				applied.append(prop)
				continue
			warnings.append("属性不存在，已跳过: " + prop)
			continue
		var value = Utils.coerce(
			props[key],
			int(info.get("type", TYPE_NIL)),
			int(info.get("hint", 0)),
			str(info.get("hint_string", ""))
		)
		var old_value = node.get(prop)
		undo.add_do_property(node, prop, value)
		undo.add_undo_property(node, prop, old_value)
		applied.append(prop)
	undo.commit_action()
	if not applied.is_empty():
		EditorInterface.mark_scene_as_unsaved()
	return _ok({
		"node": _node_path(node),
		"applied": applied,
		"direct_without_undo": direct,
		"warnings": warnings
	}, "已修改 %d 个属性" % applied.size())


func _get_node_properties(args: Dictionary) -> Dictionary:
	var node := _resolve_node(str(args.get("node_path", ".")))
	if node == null:
		return _err("找不到节点: %s" % str(args.get("node_path", ".")))
	var wanted: Array = []
	if args.has("names") and typeof(args["names"]) == TYPE_ARRAY:
		wanted = args["names"]
	var result := {}
	var count := 0
	for info in node.get_property_list():
		var prop := str(info.get("name", ""))
		if prop.is_empty() or prop.begins_with("_") or prop == "owner":
			continue
		var usage := int(info.get("usage", 0))
		if (usage & (PROPERTY_USAGE_EDITOR | PROPERTY_USAGE_STORAGE)) == 0:
			continue
		if not wanted.is_empty() and not wanted.has(prop):
			continue
		if count >= MAX_PROPERTIES:
			break
		var value = node.get(prop)
		result[prop] = {
			"type": Utils.type_name(int(info.get("type", TYPE_NIL))),
			"value": Utils.json_value(value)
		}
		count += 1
	var script_path := ""
	var scr = node.get_script()
	if scr != null and scr is Script:
		script_path = (scr as Script).resource_path
	return _ok({
		"node": _node_path(node),
		"type": node.get_class(),
		"script": script_path,
		"count": count,
		"truncated": count >= MAX_PROPERTIES,
		"properties": result
	}, "读取 %s 的 %d 个属性" % [_node_path(node), count])


func _delete_node(args: Dictionary) -> Dictionary:
	var root := _root()
	var requested := str(args.get("node_path", args.get("path", "")))
	var node := _resolve_node(requested)
	if node == null:
		return _err("找不到节点: %s" % requested)
	if node == root:
		return _err("不能删除场景根节点")
	var parent := node.get_parent()
	if parent == null:
		return _err("节点没有父节点")
	var node_path := _node_path(node)
	var undo := EditorInterface.get_editor_undo_redo()
	undo.create_action("MCP 删除节点: " + String(node.name))
	undo.add_do_method(parent, "remove_child", node)
	undo.add_do_reference(node)
	undo.add_undo_method(parent, "add_child", node, true)
	undo.add_undo_method(node, "set_owner", root)
	undo.commit_action()
	EditorInterface.get_selection().clear()
	return _ok({"deleted": node_path}, "已删除节点 %s" % node_path)


func _reparent_node(args: Dictionary) -> Dictionary:
	var root := _root()
	var requested := str(args.get("node_path", args.get("path", "")))
	var node := _resolve_node(requested)
	var new_parent := _resolve_node(str(args.get("new_parent", ".")))
	if node == null:
		return _err("找不到节点: %s" % requested)
	if new_parent == null:
		return _err("找不到新父节点: %s" % str(args.get("new_parent", ".")))
	if node == root:
		return _err("不能移动场景根节点")
	if new_parent == node or node.is_ancestor_of(new_parent):
		return _err("不能把节点移动到自己或自己的子节点下")
	var old_parent := node.get_parent()
	if old_parent == null:
		return _err("节点没有父节点")
	var old_index := node.get_index()
	var keep := bool(args.get("keep_transform", true))
	var undo := EditorInterface.get_editor_undo_redo()
	undo.create_action("MCP 移动节点: " + String(node.name))
	undo.add_do_method(node, "reparent", new_parent, keep)
	undo.add_do_method(node, "set_owner", root)
	undo.add_undo_method(node, "reparent", old_parent, keep)
	undo.add_undo_method(node, "set_owner", root)
	undo.add_undo_method(old_parent, "move_child", node, old_index)
	undo.commit_action()
	return _ok({
		"path": _node_path(node),
		"new_parent": _node_path(new_parent)
	}, "已移动节点到 %s" % _node_path(new_parent))


# ------------------------------------------------------------------ 脚本 --

func _attach_script(args: Dictionary) -> Dictionary:
	var node := _resolve_node(str(args.get("node_path", ".")))
	if node == null:
		return _err("找不到节点: %s" % str(args.get("node_path", ".")))
	var path := Utils.normalize_path(str(args.get("script_path", "")))
	if path.is_empty() or not FileAccess.file_exists(Utils.absolute_path(path)):
		return _err("脚本不存在: %s" % path)
	var script = load(path)
	if script == null or not (script is Script):
		return _err("无法加载脚本: %s" % path)
	var old_script = node.get_script()
	var undo := EditorInterface.get_editor_undo_redo()
	undo.create_action("MCP 附加脚本: " + path.get_file())
	undo.add_do_property(node, "script", script)
	undo.add_undo_property(node, "script", old_script)
	undo.commit_action()
	var ok: bool = node.get_script() == script
	return _ok({
		"node": _node_path(node),
		"script": path,
		"attached": ok
	}, ("已附加脚本 %s" % path) if ok else ("脚本已设置但校验不一致，请检查: " + path))


func _create_script(args: Dictionary) -> Dictionary:
	var path := Utils.normalize_path(str(args.get("path", "")))
	if path.is_empty() or not Utils.is_inside_project(path):
		return _err("路径必须位于项目内")
	if path.get_extension().is_empty():
		path += ".gd"
	elif path.get_extension().to_lower() != "gd":
		return _err("脚本扩展名必须是 .gd")
	var overwrite := bool(args.get("overwrite", true))
	if FileAccess.file_exists(Utils.absolute_path(path)) and not overwrite:
		return _err("脚本已存在: %s" % path)
	var content := str(args.get("content", ""))
	var composed := _compose_script(
		content,
		str(args.get("extends", "")),
		str(args.get("class_name", ""))
	)
	# 先编译检查，不通过就不落盘，避免把语法错误写进项目。
	var probe := GDScript.new()
	probe.source_code = composed
	var precheck_start := Utils.log_size()
	var precheck_error := probe.reload()
	if precheck_error != OK:
		var precheck_errors := Utils.collect_errors_since(precheck_start, 20)
		var check_output := ""
		var check_exit := -1
		if precheck_errors.is_empty():
			# 内存编译只给错误码，不给行号；用 --check-only 补全具体位置。
			var checked := Utils.check_script_source(composed, true)
			precheck_errors = checked.get("errors", [])
			check_output = str(checked.get("output", ""))
			check_exit = int(checked.get("exit_code", -1))
		for item in precheck_errors:
			# 临时检查文件与目标脚本行号一致，展示时换回目标路径。
			var original_file := str(item.get("file", ""))
			if original_file.begins_with("res://mcp_precheck_"):
				item["file"] = path
		if precheck_errors.is_empty() and not check_output.strip_edges().is_empty():
			precheck_errors = [{
				"severity": "error",
				"message": check_output.strip_edges().substr(0, 2000),
				"file": "",
				"line": -1,
				"raw": check_output.strip_edges().substr(0, 2000),
				"stack": []
			}]
		var detail := "脚本语法检查失败（error %d）" % precheck_error
		if not precheck_errors.is_empty():
			detail += "：" + Utils.format_error(precheck_errors[0])
		elif not check_output.strip_edges().is_empty():
			detail += "：" + check_output.strip_edges().substr(0, 2000)
		return {
			"ok": false,
			"error": detail,
			"data": {
				"path": path,
				"compiled": false,
				"exit_code": check_exit,
				"errors": Utils.json_value(precheck_errors)
			},
			"diagnostics": {
				"count": precheck_errors.size(),
				"errors": precheck_errors,
				"source": "create_script.precheck"
			}
		}
	var res := Utils.write_text(path, composed)
	if not bool(res["ok"]):
		return _err(str(res["error"]))
	EditorInterface.get_resource_filesystem().update_file(path)
	var script = null
	var load_start := Utils.log_size()
	for i in 40:
		script = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REPLACE)
		if script is Script:
			break
		OS.delay_msec(50)
	if not (script is Script):
		var load_errors := Utils.collect_errors_since(load_start, 20)
		var detail := "脚本写入后加载失败"
		if not load_errors.is_empty():
			detail += "：" + Utils.format_error(load_errors[0])
		return {
			"ok": false,
			"error": detail,
			"data": {
				"path": path,
				"compiled": false,
				"errors": Utils.json_value(load_errors)
			},
			"diagnostics": {
				"count": load_errors.size(),
				"errors": load_errors,
				"source": "create_script.load"
			}
		}
	var attached := false
	var attach_to := str(args.get("attach_to", ""))
	if not attach_to.is_empty():
		var node := _resolve_node(attach_to)
		if node != null and script is Script:
			node.set_script(script)
			EditorInterface.mark_scene_as_unsaved()
			attached = node.get_script() == script
	return _ok({
		"path": path,
		"bytes": int(res["bytes"]),
		"compiled": true,
		"loaded": script is Script,
		"attached_to": attach_to,
		"attached": attached
	}, "已创建脚本 %s" % path)


# ------------------------------------------------------------ 项目设置 --

func _set_project_setting(args: Dictionary) -> Dictionary:
	var name := str(args.get("name", ""))
	if name.is_empty():
		return _err("缺少 name 参数")
	if not args.has("value"):
		return _err("缺少 value 参数")
	var old_value = ProjectSettings.get_setting(name, null)
	var new_value = args["value"]
	if old_value != null:
		new_value = Utils.coerce(new_value, typeof(old_value))
	ProjectSettings.set_setting(name, new_value)
	ProjectSettings.save()
	return _ok({
		"name": name,
		"old": Utils.json_value(old_value),
		"value": Utils.json_value(ProjectSettings.get_setting(name, null))
	}, "已设置 %s" % name)


func _add_autoload(args: Dictionary) -> Dictionary:
	var name := str(args.get("name", ""))
	var path := Utils.normalize_path(str(args.get("path", "")))
	if not name.is_valid_identifier():
		return _err("Autoload 名称必须是合法标识符: %s" % name)
	if path.is_empty() or not FileAccess.file_exists(Utils.absolute_path(path)):
		return _err("Autoload 脚本不存在: %s" % path)
	var enabled := bool(args.get("enabled", true))
	ProjectSettings.set_setting("autoload/" + name, ("*" if enabled else "") + path)
	ProjectSettings.save()
	return _ok({
		"name": name,
		"path": path,
		"signature": ProjectSettings.get_setting("autoload/" + name, "")
	}, "已注册 Autoload %s（重启编辑器后生效）" % name)


func _rescan_filesystem(_args: Dictionary) -> Dictionary:
	EditorInterface.get_resource_filesystem().scan()
	return _ok({"scanning": true}, "已触发文件系统重新扫描")


# ------------------------------------------------------------ 类型信息 --

func _get_class_info(args: Dictionary) -> Dictionary:
	var type_name := str(args.get("type", ""))
	if not ClassDB.class_exists(type_name):
		return _err("未知类型: %s" % type_name)
	var section := str(args.get("section", "all"))
	var data := {
		"type": type_name,
		"instantiable": ClassDB.can_instantiate(type_name),
		"inherits": _inheritance_chain(type_name)
	}
	if section == "all" or section == "properties":
		var props: Array = []
		for info in ClassDB.class_get_property_list(type_name, true):
			var pname := str(info.get("name", ""))
			if pname.is_empty() or pname.begins_with("_"):
				continue
			var pusage := int(info.get("usage", 0))
			if (pusage & (PROPERTY_USAGE_EDITOR | PROPERTY_USAGE_STORAGE)) == 0:
				continue
			if (pusage & (PROPERTY_USAGE_GROUP | PROPERTY_USAGE_CATEGORY | PROPERTY_USAGE_SUBGROUP)) != 0:
				continue
			if pname.contains("/"):
				continue
			props.append({
				"name": pname,
				"type": Utils.type_name(int(info.get("type", TYPE_NIL))),
				"hint_string": str(info.get("hint_string", ""))
			})
			if props.size() >= 150:
				break
		data["properties"] = props
		data["properties_truncated"] = props.size() >= 150
	if section == "all" or section == "methods":
		var methods: Array = []
		for info in ClassDB.class_get_method_list(type_name, true):
			var mname := str(info.get("name", ""))
			if mname.begins_with("_"):
				continue
			var args_list: Array = []
			for arg in info.get("args", []):
				args_list.append("%s: %s" % [str(arg.get("name", "")), Utils.type_name(int(arg.get("type", TYPE_NIL)))])
			methods.append({
				"name": mname,
				"args": args_list,
				"returns": Utils.type_name(int(info.get("return", {}).get("type", TYPE_NIL)))
			})
			if methods.size() >= 200:
				break
		data["methods"] = methods
		data["methods_truncated"] = methods.size() >= 200
	if section == "all" or section == "signals":
		var signals: Array = []
		for info in ClassDB.class_get_signal_list(type_name, true):
			var arg_names: Array = []
			for arg in info.get("args", []):
				arg_names.append("%s: %s" % [str(arg.get("name", "")), Utils.type_name(int(arg.get("type", TYPE_NIL)))])
			signals.append({"name": str(info.get("name", "")), "args": arg_names})
		data["signals"] = signals
	if section == "all" or section == "enums":
		var enums := {}
		for enum_name in ClassDB.class_get_enum_list(type_name, true):
			var values := {}
			for constant in ClassDB.class_get_integer_constant_list(type_name, true):
				if ClassDB.class_get_integer_constant_enum(type_name, constant, true) == enum_name:
					values[constant] = ClassDB.class_get_integer_constant(type_name, constant)
			enums[enum_name] = values
		data["enums"] = enums
	return _ok(data, "类型信息 %s" % type_name)


func _inheritance_chain(type_name: String) -> Array:
	var chain: Array = []
	var current := type_name
	var guard := 0
	while not current.is_empty() and guard < 32:
		chain.append(current)
		current = ClassDB.get_parent_class(current)
		guard += 1
	return chain


# ------------------------------------------------------------ 视图截图 --

func _capture_view(args: Dictionary) -> Dictionary:
	var mode := str(args.get("view", "2d")).to_lower()
	var viewport: SubViewport = null
	if mode == "3d":
		viewport = EditorInterface.get_editor_viewport_3d()
	else:
		viewport = EditorInterface.get_editor_viewport_2d()
	if viewport == null:
		return _err("无法获取编辑器视口")
	var texture := viewport.get_texture()
	if texture == null:
		return _err("编辑器视口没有纹理（无头模式不支持截图）")
	var image := texture.get_image()
	if image == null or image.is_empty():
		return _err("截图失败：视口图像为空（无头模式不支持截图）")
	var dir := OS.get_user_data_dir().path_join("mcp_captures")
	if not DirAccess.dir_exists_absolute(dir):
		DirAccess.make_dir_recursive_absolute(dir)
	var file_name := "%s_%d.png" % [mode, Time.get_ticks_msec()]
	var abs_path := dir.path_join(file_name)
	var err := image.save_png(abs_path)
	if err != OK:
		return _err("保存截图失败: error %d" % err)
	return _ok({
		"path": abs_path.replace("\\", "/"),
		"width": image.get_width(),
		"height": image.get_height(),
		"view": mode
	}, "已截取编辑器 %s 视图" % mode)
