#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Godot MCP Link —— MCP stdio 桥接服务（零依赖，仅用 Python 标准库）

作用：
    AI 客户端 (Claude Desktop / Cursor / Cherry Studio / 豆包等)
        ──stdio JSON-RPC──>  本脚本  ──TCP 127.0.0.1:9180──>  Godot 编辑器内的插件

用法：
    python godot_mcp_bridge.py --port 9180
    python godot_mcp_bridge.py --port 9180 --project "D:/MyGame" --godot "D:/Godot/Godot_v4.7.2-stable_win64.exe" --auto-launch
    python godot_mcp_bridge.py --test        # 自检：连接 Godot 并打印状态

除 MCP 协议消息外，绝不向 stdout 写任何内容；日志一律走 stderr。
"""

import argparse
import base64
import gzip
import json
import os
import queue
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from html.parser import HTMLParser
from pathlib import Path

SERVER_NAME = "godot-mcp-link"
SERVER_VERSION = "1.2.0"
DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 9180
PROTOCOL_VERSIONS = ("2024-11-05", "2025-03-26", "2025-06-18")
DOCS_ROOT = Path(os.environ.get("GODOT_MCP_DOCS_DIR", "")) if os.environ.get("GODOT_MCP_DOCS_DIR") else (Path(__file__).resolve().parent.parent / "docs")
GODOT_DOCS_BASE = "https://docs.godotengine.org"
GODOT_DOCS_LANG = {"en": "en", "zh": "zh-cn", "zh-cn": "zh-cn", "cn": "zh-cn"}
DOC_SYNONYMS = {
    "场景树": "scene_tree", "信号": "signals", "节点": "node", "场景": "scene",
    "脚本": "script", "资源": "resources", "输入": "input", "物理": "physics",
    "动画": "animation", "相机": "camera", "界面": "ui", "导出": "export",
    "音频": "audio", "着色器": "shader", "光照": "light", "材质": "material",
    "网格": "mesh", "存档": "saving", "调试": "debug", "性能": "performance",
}
OFFLINE_HINT = (
    "无法连接 Godot 编辑器（{host}:{port}）。请确认：\n"
    "1. 已用 Godot 4.x 打开你的项目；\n"
    "2. 项目里已安装并启用插件 Godot MCP Link（项目设置 → 插件）；\n"
    "3. 右侧 “Godot MCP Link” 面板显示“运行中”，端口与这里一致（默认 9180）；\n"
    "4. 若端口被占用，可在面板里改端口，并用 --port 同步给本脚本。"
)

VERBOSE = False


def log(message):
    print("[godot-mcp-link] " + message, file=sys.stderr, flush=True)


def vlog(message):
    if VERBOSE:
        log(message)


# --------------------------------------------------------------------------
# MCP 工具清单（面向 AI 的 schema，单一事实来源）
# --------------------------------------------------------------------------

def tool(name, description, properties=None, required=None):
    schema = {
        "type": "object",
        "properties": properties or {},
        "additionalProperties": False,
    }
    if required:
        schema["required"] = required
    return {"name": name, "description": description, "inputSchema": schema}


S = {"type": "string"}
B = {"type": "boolean"}
I = {"type": "integer"}
N = {"type": "number"}

TOOLS = [
    tool(
        "godot_status",
        "查看 Godot 编辑器当前状态：引擎版本、项目名与路径、当前打开的场景、是否正在运行游戏、MCP 连接信息。开始任何任务前先调用它确认环境。",
    ),
    tool(
        "list_files",
        "列出项目内文件（res:// 路径）。用于了解项目结构，找场景/脚本/资源。默认只列当前目录，recursive=true 递归。",
        {
            "path": {"type": "string", "description": "起始目录，默认 res://", "default": "res://"},
            "recursive": {"type": "boolean", "description": "是否递归子目录", "default": False},
            "extensions": {"type": "array", "items": S, "description": "只保留这些扩展名，如 [\"gd\",\"tscn\"]；不传则全部"},
            "max_results": {"type": "integer", "description": "最多返回条数，默认 500", "default": 500},
        },
    ),
    tool(
        "read_file",
        "读取项目内文本文件（.gd/.tscn/.tres/.json/.md 等）的内容。超过 max_bytes 会截断并标记 truncated。",
        {
            "path": {"type": "string", "description": "res:// 路径，如 res://scripts/player.gd"},
            "max_bytes": {"type": "integer", "description": "最多读取字节数，默认 200000", "default": 200000},
        },
        ["path"],
    ),
    tool(
        "write_file",
        "写入/覆盖项目内文本文件，自动创建父目录。用于写脚本、场景文本、配置、数据文件。写完会通知编辑器刷新资源。",
        {
            "path": {"type": "string", "description": "res:// 路径"},
            "content": {"type": "string", "description": "完整文件内容"},
            "overwrite": {"type": "boolean", "description": "文件已存在时是否覆盖，默认 true", "default": True},
        },
        ["path", "content"],
    ),
    tool(
        "search_in_files",
        "在项目文本文件中搜索字符串（类似 grep），返回文件、行号和该行内容。用于定位变量、信号、节点名出现在哪些脚本里。",
        {
            "query": {"type": "string", "description": "要搜索的文本"},
            "path": {"type": "string", "description": "搜索根目录，默认 res://", "default": "res://"},
            "extensions": {"type": "array", "items": S, "description": "限定扩展名，默认常见文本类型"},
            "case_sensitive": {"type": "boolean", "description": "是否区分大小写", "default": False},
            "max_results": {"type": "integer", "description": "最多匹配数，默认 100", "default": 100},
        },
        ["query"],
    ),
    tool(
        "delete_path",
        "删除项目内文件或目录（优先移入系统回收站）。必须显式传 confirm=true，用于清理临时文件或重做资源。",
        {
            "path": {"type": "string", "description": "要删除的 res:// 路径"},
            "confirm": {"type": "boolean", "description": "确认删除，必须为 true"},
        },
        ["path", "confirm"],
    ),
    tool(
        "create_scene",
        "新建场景文件（.tscn）并立即在编辑器中打开。可指定根节点类型，如 Node2D / Node3D / Control / CharacterBody2D。",
        {
            "path": {"type": "string", "description": "场景路径，如 res://scenes/Level.tscn；省略扩展名自动补 .tscn"},
            "root_type": {"type": "string", "description": "根节点类型，默认 Node2D", "default": "Node2D"},
            "root_name": {"type": "string", "description": "根节点名称，默认取文件名"},
            "overwrite": {"type": "boolean", "description": "已存在时是否覆盖", "default": False},
        },
        ["path"],
    ),
    tool(
        "open_scene",
        "在编辑器中打开已有场景（切换当前编辑场景）。",
        {"path": {"type": "string", "description": "场景 res:// 路径"}},
        ["path"],
    ),
    tool(
        "save_scene",
        "保存当前编辑中的场景；传 path 则另存为指定路径。搭完节点后务必调用，否则改动只在内存里。",
        {"path": {"type": "string", "description": "可选，另存为的 res:// 路径"}},
    ),
    tool(
        "get_scene_tree",
        "读取当前场景的节点树（名称、类型、相对路径、挂载的脚本、子节点数量）。修改节点前先用它确认节点路径。",
        {
            "max_depth": {"type": "integer", "description": "最大深度，-1 表示不限", "default": -1},
            "from": {"type": "string", "description": "起始节点路径，默认场景根节点 .", "default": "."},
        },
    ),
    tool(
        "add_node",
        "向当前场景添加节点：可直接新建某类型节点，也可实例化已有场景（scene_path）。properties 会按属性类型自动转换 Vector2/Color/NodePath 等。走编辑器撤销栈，Ctrl+Z 可撤销。",
        {
            "parent": {"type": "string", "description": "父节点路径，默认 . （场景根）", "default": "."},
            "type": {"type": "string", "description": "节点类型，如 Sprite2D、CharacterBody2D、Label"},
            "scene_path": {"type": "string", "description": "要实例化的场景 res:// 路径（与 type 二选一）"},
            "name": {"type": "string", "description": "节点名称"},
            "properties": {"type": "object", "description": "初始属性字典，如 {\"position\": {\"x\":100,\"y\":50}, \"modulate\": \"#ff0000\"}"},
            "index": {"type": "integer", "description": "插入到父节点的第几个位置，默认末尾"},
        },
    ),
    tool(
        "set_node_properties",
        "批量设置节点属性（位置、颜色、尺寸、text、visible 等）。值会按属性真实类型转换；走撤销栈。先用 get_node_properties 看可用属性名。",
        {
            "node_path": {"type": "string", "description": "节点路径，如 Player 或 Player/Camera", "default": "."},
            "properties": {"type": "object", "description": "属性名到值的字典"},
        },
        ["properties"],
    ),
    tool(
        "get_node_properties",
        "读取节点当前属性值（含类型），可只查指定属性名。用于确认修改是否生效、查看当前布局/颜色。",
        {
            "node_path": {"type": "string", "description": "节点路径", "default": "."},
            "names": {"type": "array", "items": S, "description": "只返回这些属性名；不传则返回全部可编辑属性"},
        },
    ),
    tool(
        "delete_node",
        "从当前场景删除节点（走撤销栈）。",
        {"node_path": {"type": "string", "description": "要删除的节点路径"}},
        ["node_path"],
    ),
    tool(
        "reparent_node",
        "把节点移动到另一个父节点下，默认保持全局变换。用于调整场景层级。",
        {
            "node_path": {"type": "string", "description": "要移动的节点路径"},
            "new_parent": {"type": "string", "description": "新父节点路径"},
            "keep_transform": {"type": "boolean", "description": "是否保持全局变换，默认 true", "default": True},
        },
        ["node_path", "new_parent"],
    ),
    tool(
        "attach_script",
        "给节点挂载已存在的脚本文件。",
        {
            "node_path": {"type": "string", "description": "节点路径", "default": "."},
            "script_path": {"type": "string", "description": "脚本 res:// 路径"},
        },
        ["script_path"],
    ),
    tool(
        "create_script",
        "创建 GDScript 脚本文件（可自动补 extends / class_name），可选直接挂到指定节点。写入前做语法预检：失败时不落盘，返回具体行号和编译错误。",
        {
            "path": {"type": "string", "description": "脚本路径，如 res://scripts/player.gd"},
            "content": {"type": "string", "description": "脚本正文；若没写 extends 会用 extends 参数补上"},
            "extends": {"type": "string", "description": "基类，如 Node2D / CharacterBody2D / Control"},
            "class_name": {"type": "string", "description": "可选全局类名"},
            "attach_to": {"type": "string", "description": "可选，创建后挂载到的节点路径"},
            "overwrite": {"type": "boolean", "description": "已存在时是否覆盖，默认 true", "default": True},
        },
        ["path", "content"],
    ),
    tool(
        "set_project_setting",
        "修改 project.godot 中的项目设置并保存，如 application/config/name、display/window/size/viewport_width、application/run/main_scene。",
        {
            "name": {"type": "string", "description": "设置项名称，如 application/run/main_scene"},
            "value": {"description": "新值；会按原值类型自动转换"},
        },
        ["name", "value"],
    ),
    tool(
        "add_autoload",
        "注册全局 Autoload（单例脚本），写入 project.godot。重启编辑器后生效。",
        {
            "name": {"type": "string", "description": "Autoload 名称（合法标识符）"},
            "path": {"type": "string", "description": "脚本 res:// 路径"},
            "enabled": {"type": "boolean", "description": "是否启用，默认 true", "default": True},
        },
        ["name", "path"],
    ),
    tool(
        "rescan_filesystem",
        "让编辑器重新扫描项目文件系统（外部新增/修改资源后调用，触发导入）。",
    ),
    tool(
        "get_class_info",
        "查询 Godot 类信息：可实例化性、继承链、属性（名称/类型）、方法、信号、枚举。写脚本或设属性前不确定 API 时用它。",
        {
            "type": {"type": "string", "description": "类名，如 CharacterBody2D、Sprite2D、Label"},
            "section": {"type": "string", "enum": ["all", "properties", "methods", "signals", "enums"], "description": "要查询的部分，默认 all", "default": "all"},
        },
        ["type"],
    ),
    tool(
        "run_project",
        "在编辑器中运行项目：默认运行主场景，也可指定场景。运行后可用 godot_get_errors 读取 Logger 捕获的运行时报错，或 get_editor_log 查看编辑器日志。",
        {"scene": {"type": "string", "description": "可选，要运行的场景 res:// 路径"}},
    ),
    tool(
        "stop_project",
        "停止正在运行的游戏。",
    ),
    tool(
        "exec_godot",
        "用当前 Godot 可执行文件在项目目录下异步执行 CLI 命令并返回 stdout/stderr/退出码，不阻塞编辑器。非零退出码或 stderr 含 ERROR 时自动标记失败（仍保留完整输出）。常用于无头验证：args=[\"--headless\",\"--quit-after\",\"60\"] 跑主场景看报错；args=[\"--headless\",\"--check-only\",\"--script\",\"res://x.gd\"] 检查脚本语法。",
        {
            "args": {"type": "array", "items": S, "description": "传给 Godot 的参数数组（自动附加 --path 项目目录）"},
            "timeout": {"type": "number", "description": "超时秒数，默认 30，最大 600", "default": 30},
        },
        ["args"],
    ),
    tool(
        "get_editor_log",
        "读取 Godot 编辑器日志文件的最后 N 行。用于查看运行输出、脚本报错、警告。运行游戏后调用它定位问题。",
        {"lines": {"type": "integer", "description": "读取最后多少行，默认 200", "default": 200}},
    ),
    tool(
        "godot_get_errors",
        "增量读取 Godot 编辑器日志中的报错/警告，按 ERROR / SCRIPT ERROR / USER ERROR / Parse Error 等块解析，返回 file、line、message、stack、raw；"
        "同时读取 Logger 捕获的 GDScript 运行时错误（这类错误不写入 godot.log）。不传 since 时读日志尾部；传上次返回的 next_offset 可只取新增文件日志，"
        "传 since_seq 可只取新增运行时错误（不再重复文件日志）。所有工具响应也会自动附带 diagnostics（本次调用期间新增的报错）。",
        {
            "since": {"type": "integer", "description": "从哪个字节偏移开始读；不传则读日志尾部。用上次返回的 next_offset 续读"},
            "since_seq": {"type": "integer", "description": "从哪个日志捕获序号开始读；用上次返回的 next_seq 续读运行时错误"},
            "severity": {"type": "string", "enum": ["error", "warning", "all"], "description": "过滤级别，默认 error", "default": "error"},
            "grep": {"type": "string", "description": "只保留包含该文本的错误块（不区分大小写）"},
            "max_lines": {"type": "integer", "description": "最多返回多少条，默认 200", "default": 200},
            "max_bytes": {"type": "integer", "description": "最多读取字节数，默认 524288，上限 4MB", "default": 524288},
        },
    ),
    tool(
        "capture_view",
        "截取编辑器 2D/3D 视口画面并返回 PNG 图片，让 AI 看到当前场景长什么样。仅在带界面的编辑器中可用（无头模式不支持）。",
        {"view": {"type": "string", "enum": ["2d", "3d"], "description": "截哪个视口，默认 2d", "default": "2d"}},
    ),
    tool(
        "godot_call",
        "调用 Godot 任意对象/任意类的任意方法（实例方法或静态方法）。这是通用调用入口，覆盖全部 1500+ 类、全部单例、全部编辑器 API。\n"
        "target 语法：. 或 node:路径（场景节点）；singleton:OS 等（39+ 全局单例）；resource:res://x.tres；script:res://x.gd；autoload:Name；"
        "editor（EditorInterface）；editor_settings；undo_redo；selection；resource_filesystem；script_editor；inspector；editor_paths；"
        "class:Node（静态方法，如 class:FileAccess + file_exists）。\n"
        "args 会按目标方法的参数类型自动转换（Vector2/Color/NodePath/枚举等）。需要传对象参数时用特殊写法："
        "{\"$node\":\"Player\"}、{\"$resource\":\"res://x.tres\"}、{\"$singleton\":\"OS\"}、{\"$class\":\"Timer\"}、{\"$script\":\"res://x.gd\"}、"
        "{\"$callable\":{\"target\":\"node:.\",\"method\":\"reset\"}}。",
        {
            "target": {"type": "string", "description": "目标，默认 .（场景根节点）；支持 node:/singleton:/resource:/script:/autoload:/editor/class: 等", "default": "."},
            "method": {"type": "string", "description": "方法名，如 get_name、add_child、file_exists"},
            "args": {"type": "array", "description": "参数数组，按方法签名顺序；无参数可省略", "items": {}},
        },
        ["method"],
    ),
    tool(
        "godot_get_property",
        "读取任意对象的任意属性（含子属性路径，如 position:x、theme_override_fonts/font）。对象可以是节点、单例、资源、编辑器对象。",
        {
            "target": {"type": "string", "description": "目标，如 node:Player、singleton:ProjectSettings、resource:res://x.tres、editor", "default": "."},
            "property": {"type": "string", "description": "属性名或索引路径，如 position、modulate、position:x"},
        },
        ["property"],
    ),
    tool(
        "godot_set_property",
        "写入任意对象的任意属性；场景节点走编辑器撤销栈（Ctrl+Z 可撤销），值按属性真实类型转换。等价于在检查器里改值。",
        {
            "target": {"type": "string", "description": "目标，默认 .（场景根节点）", "default": "."},
            "property": {"type": "string", "description": "属性名或索引路径"},
            "value": {"description": "新值；支持数字/字符串/数组/字典，Vector2 {\"x\":..,\"y\":..}，Color \"#ff0000\" 等"},
        },
        ["property", "value"],
    ),
    tool(
        "godot_describe",
        "反射任意类或任意对象的完整 API：继承链、方法（参数/返回/静态）、属性（类型/提示/当前值）、信号、常量、枚举。"
        "写代码前查 API 用它，比 get_class_info 更全（支持类与活对象、含继承成员）。",
        {
            "target": {"type": "string", "description": "class:CharacterBody2D 或 node:Player、singleton:OS、resource:res://x.tres、editor"},
            "include_inherited": {"type": "boolean", "description": "是否包含继承成员（类查询用），默认 true", "default": True},
            "include_private": {"type": "boolean", "description": "是否包含 _ 开头的私有/虚方法，默认 false", "default": False},
            "max_items": {"type": "integer", "description": "每类成员最多返回多少条，默认 400", "default": 400},
        },
        ["target"],
    ),
    tool(
        "godot_list_classes",
        "列出/搜索 Godot 全部 ClassDB 类（约 1500 个），可按名称子串、基类过滤，分页返回。用于发现可用的节点/资源/服务器类型。",
        {
            "filter": {"type": "string", "description": "类名子串，不区分大小写，如 Sprite、Audio、Physics"},
            "inherits": {"type": "string", "description": "只保留该类的子类，如 Node2D、Resource、Control"},
            "instantiable_only": {"type": "boolean", "description": "只保留可实例化的类", "default": False},
            "offset": {"type": "integer", "description": "分页偏移，默认 0", "default": 0},
            "limit": {"type": "integer", "description": "每页数量，默认 200，最大 2000", "default": 200},
        },
    ),
    tool(
        "godot_list_singletons",
        "列出全部全局单例（OS、Engine、ProjectSettings、Input、RenderingServer、PhysicsServer2D/3D、ResourceLoader 等）"
        "以及编辑器对象（EditorInterface、EditorSettings、UndoRedo、Selection、EditorFileSystem、ScriptEditor、Inspector 等）及其 target 写法。",
    ),
    tool(
        "godot_instantiate",
        "实例化任意可实例化类。Node 子类会加入当前场景（可带 parent/name/properties，走撤销栈）；Resource 子类可设置属性并保存为 .tres；"
        "其他对象返回内存实例。用于批量造节点、造 Environment/Theme/Curve 等资源。",
        {
            "type": {"type": "string", "description": "类名，如 Timer、Area2D、Environment、Gradient、StyleBoxFlat"},
            "parent": {"type": "string", "description": "Node 的父节点路径，默认 .", "default": "."},
            "name": {"type": "string", "description": "节点名称（Node 类型时）"},
            "properties": {"type": "object", "description": "初始属性字典"},
            "path": {"type": "string", "description": "Resource 保存路径，如 res://resources/env.tres；不传则只在内存"},
        },
        ["type"],
    ),
    tool(
        "godot_signal",
        "操作任意对象的信号：list 列出、emit 发出、connect 连接、disconnect 断开。信号参数会按签名转换；连接目标可用 node:/singleton:/editor 等。",
        {
            "action": {"type": "string", "enum": ["list", "emit", "connect", "disconnect"], "description": "操作类型，默认 list", "default": "list"},
            "target": {"type": "string", "description": "信号所属对象，默认 .（场景根节点）", "default": "."},
            "signal": {"type": "string", "description": "信号名，如 pressed、timeout、body_entered"},
            "args": {"type": "array", "description": "emit 时传给信号的参数", "items": {}},
            "to_target": {"type": "string", "description": "connect/disconnect 的目标对象，如 node:Player"},
            "method": {"type": "string", "description": "connect/disconnect 的目标方法名"},
            "flags": {"type": "integer", "description": "连接标志位（CONNECT_DEFERRED=1、CONNECT_PERSIST=2、CONNECT_ONE_SHOT=4），默认 0", "default": 0},
        },
        ["action", "signal"],
    ),
    tool(
        "godot_eval",
        "在 Godot 编辑器上下文求值任意 GDScript 表达式并返回结果。可访问全部全局函数、单例、静态类、场景 root。"
        "例：OS.get_name()、ClassDB.get_class_list().size()、Color.html(\"#ff0000\")、root.get_child_count()。",
        {"expression": {"type": "string", "description": "GDScript 表达式，如 ProjectSettings.get_setting(\"application/config/name\")"}},
        ["expression"],
    ),
    tool(
        "godot_run_script",
        "在 Godot 编辑器上下文执行任意 GDScript 语句块（可多行、可 return）。预置变量 root/scene 指向当前场景根节点。"
        "用于批量改节点、读服务器状态、调用没有专用工具的 API。表达式求值请用 godot_eval。",
        {"code": {"type": "string", "description": "GDScript 语句，如：\nvar n = 0\nfor c in root.get_children():\n\tn += 1\nreturn n"}},
        ["code"],
    ),
    tool(
        "godot_api_audit",
        "自检插件对 Godot API 的覆盖：统计 ClassDB 类总数、可实例化类、自有方法、静态方法、全局单例、EditorInterface 方法，"
        "并实测单例 get_class、静态调用、编辑器对象解析。deep=true 还会逐个校验类的方法索引并试实例化 24 个常用类型。",
        {"deep": {"type": "boolean", "description": "是否做深度校验（稍慢，约 5 秒）", "default": False}},
    ),
    tool(
        "godot_docs_search",
        "搜索开发文档。默认搜 Godot 4.7 官方文档（内置英文/中文 Sphinx 索引，1591/1636 篇，离线可搜标题和术语），"
        "也可搜 Godot MCP Link 插件自身文档（README + 40 个工具）。写脚本、选节点、查 API 用法前先用它定位文档，再用 godot_docs_read 读正文。",
        {
            "query": {"type": "string", "description": "关键词，如 CharacterBody2D、scene tree、信号、viewport；留空则返回索引统计和推荐条目"},
            "lang": {"type": "string", "enum": ["auto", "en", "zh-cn"], "description": "文档语言，默认 auto（中文查询用中文索引，英文查询用英文索引）", "default": "auto"},
            "scope": {"type": "string", "enum": ["all", "godot", "plugin"], "description": "搜索范围：Godot 官方文档 / 插件文档 / 两者，默认 all", "default": "all"},
            "limit": {"type": "integer", "description": "最多返回多少条，默认 8，最大 20", "default": 8},
        },
    ),
    tool(
        "godot_docs_read",
        "读取文档正文。id 来自 godot_docs_search 的返回（Godot 文档用 docname，如 tutorials/scripting/gdscript/gdscript_basics；"
        "插件文档用 plugin:README 或 plugin:tools）。Godot 官方正文按需联网获取并缓存到 docs/cache；离线时优先读缓存。",
        {
            "id": {"type": "string", "description": "文档 id：Godot docname 或 plugin:README / plugin:tools"},
            "lang": {"type": "string", "enum": ["auto", "en", "zh-cn"], "description": "文档语言，默认 auto", "default": "auto"},
            "max_chars": {"type": "integer", "description": "最多返回字符数，默认 12000，最大 50000", "default": 12000},
            "refresh": {"type": "boolean", "description": "忽略缓存，重新从官方文档站抓取最新正文", "default": False},
        },
        ["id"],
    ),
]

TOOL_TIMEOUTS = {
    "exec_godot": None,  # 由参数决定
    "run_project": 30,
    "capture_view": 30,
    "get_editor_log": 30,
    "godot_get_errors": 30,
    "godot_docs_search": 20,
    "godot_docs_read": 45,
    "get_class_info": 30,
    "search_in_files": 60,
    "list_files": 60,
    "rescan_filesystem": 30,
    "write_file": 30,
    "create_script": 60,
    "godot_call": 60,
    "godot_get_property": 30,
    "godot_set_property": 30,
    "godot_describe": 60,
    "godot_list_classes": 60,
    "godot_list_singletons": 30,
    "godot_instantiate": 60,
    "godot_signal": 30,
    "godot_eval": 60,
    "godot_run_script": 60,
    "godot_api_audit": 180,
}

DEFAULT_TIMEOUT = 45


class _ArticleExtractor(HTMLParser):
    """从 Sphinx 文档页的 articleBody 里抽纯文本，保留标题/列表/代码块结构。"""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.active = False
        self.depth = 0
        self.parts = []
        self.skip = 0
        self.pre = 0

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs or [])
        if not self.active:
            if tag == "div" and attrs.get("itemprop") == "articleBody":
                self.active = True
                self.depth = 1
            return
        if tag == "div":
            self.depth += 1
        elif tag in ("script", "style", "nav"):
            self.skip += 1
        elif tag in ("h1", "h2", "h3", "h4", "h5", "h6"):
            self.parts.append("\n\n" + ("#" * int(tag[1])) + " ")
        elif tag == "p":
            self.parts.append("\n\n")
        elif tag == "br":
            self.parts.append("\n")
        elif tag == "li":
            self.parts.append("\n- ")
        elif tag in ("ul", "ol"):
            self.parts.append("\n")
        elif tag == "pre":
            self.parts.append("\n```\n")
            self.pre += 1
        elif tag == "code" and self.pre == 0:
            self.parts.append("`")
        elif tag in ("td", "th"):
            self.parts.append(" | ")
        elif tag == "tr":
            self.parts.append("\n")
        elif tag == "img":
            alt = str(attrs.get("alt", "")).strip()
            if alt:
                self.parts.append("[图片: %s]" % alt)

    def handle_startendtag(self, tag, attrs):
        self.handle_starttag(tag, attrs)
        self.handle_endtag(tag)

    def handle_endtag(self, tag):
        if not self.active:
            return
        if tag == "div":
            self.depth -= 1
            if self.depth <= 0:
                self.active = False
            return
        if tag in ("script", "style", "nav") and self.skip:
            self.skip -= 1
        elif tag in ("h1", "h2", "h3", "h4", "h5", "h6"):
            self.parts.append("\n")
        elif tag == "p":
            self.parts.append("\n")
        elif tag == "pre":
            self.pre = max(0, self.pre - 1)
            self.parts.append("\n```\n")
        elif tag == "code" and self.pre == 0:
            self.parts.append("`")

    def handle_data(self, data):
        if not self.active or self.skip:
            return
        if self.pre:
            self.parts.append(data)
        else:
            self.parts.append(re.sub(r"[ \t\r\f\v]+", " ", data))

    def text(self):
        value = "".join(self.parts)
        value = re.sub(r"[ \t]+\n", "\n", value)
        value = re.sub(r"\n{3,}", "\n\n", value)
        return value.strip()


def _as_doc_indexes(value):
    if isinstance(value, int):
        return [value]
    if isinstance(value, list):
        return [int(item) for item in value if isinstance(item, int)]
    return []


class DocsStore:
    """离线索引 + 在线正文缓存的开发文档库。"""

    def __init__(self, root):
        self.root = Path(root)
        self.godot_dir = self.root / "godot"
        self.cache_dir = self.root / "cache"
        self._indexes = {}
        self._meta = None
        self._plugin_entries = None

    # ---------------------------------------------------------------- 索引 --
    def meta(self):
        if self._meta is not None:
            return self._meta
        meta_path = self.godot_dir / "meta.json"
        try:
            with open(meta_path, "r", encoding="utf-8") as handle:
                self._meta = json.load(handle)
        except (OSError, ValueError):
            self._meta = {"source": GODOT_DOCS_BASE, "branch": "stable", "languages": {}}
        return self._meta

    def _load_index(self, lang):
        lang = self._normalize_lang(lang)
        if lang in self._indexes:
            return self._indexes[lang]
        data = {}
        for suffix in (".json.gz", ".json"):
            path = self.godot_dir / (lang + suffix)
            if not path.is_file():
                continue
            try:
                opener = gzip.open if suffix.endswith(".gz") else open
                with opener(path, "rt", encoding="utf-8") as handle:
                    data = json.load(handle)
                break
            except (OSError, ValueError, EOFError):
                data = {}
        self._indexes[lang] = data
        return data

    def _normalize_lang(self, lang, query=""):
        value = str(lang or "auto").strip().lower()
        if value in ("zh", "zh-cn", "cn", "chinese"):
            return "zh-cn"
        if value in ("en", "english"):
            return "en"
        return "zh-cn" if re.search(r"[\u4e00-\u9fff]", query or "") else "en"

    # ---------------------------------------------------------------- 搜索 --
    def search(self, query="", lang="auto", scope="all", limit=8):
        query = str(query or "").strip()
        scope = str(scope or "all").strip().lower()
        if scope not in ("all", "godot", "plugin"):
            return {"ok": False, "error": "scope 只能是 all / godot / plugin"}
        try:
            limit = max(1, min(20, int(limit)))
        except (TypeError, ValueError):
            limit = 8
        selected_lang = self._normalize_lang(lang, query)
        results = []
        if scope in ("all", "plugin"):
            results.extend(self._search_plugin(query, limit))
        if scope in ("all", "godot"):
            results.extend(self._search_godot(query, selected_lang, limit))
        results.sort(key=lambda item: (item.get("score", 0), item.get("kind") == "plugin"), reverse=True)
        seen = set()
        unique = []
        for item in results:
            key = (item.get("kind"), item.get("lang"), item.get("id"))
            if key in seen:
                continue
            seen.add(key)
            unique.append(item)
        unique = unique[:limit]
        data = {
            "query": query,
            "scope": scope,
            "lang": selected_lang,
            "count": len(unique),
            "results": unique,
        }
        if not query:
            data["stats"] = self.index_summary()
        return {"ok": True, "data": data, "summary": "找到 %d 条文档" % len(unique)}

    def _search_plugin(self, query, limit):
        needle = query.lower()
        out = []
        for entry in self._plugin_docs():
            title = entry["title"]
            body = entry["text"]
            score = 0.0
            if needle:
                if needle in title.lower():
                    score += 12
                count = body.lower().count(needle)
                if count:
                    score += min(8.0, 1.0 + count * 0.4)
            else:
                score = 1.0
            if score <= 0:
                continue
            snippet = ""
            if needle:
                pos = body.lower().find(needle)
                if pos >= 0:
                    start = max(0, pos - 100)
                    end = min(len(body), pos + 240)
                    snippet = body[start:end].replace("\n", " ").strip()
            out.append({
                "id": entry["id"],
                "title": title,
                "lang": "zh-cn",
                "kind": "plugin",
                "score": round(score, 2),
                "snippet": snippet,
                "url": "",
            })
        out.sort(key=lambda item: item["score"], reverse=True)
        return out[:limit]

    def _search_godot(self, query, lang, limit):
        data = self._load_index(lang)
        if not data:
            return []
        docnames = data.get("docnames") or []
        titles = data.get("titles") or []
        terms = data.get("terms") or {}
        titleterms = data.get("titleterms") or {}
        alltitles = data.get("alltitles") or {}
        if not docnames:
            return []
        q = query.lower()
        scores = {}
        anchors = {}

        def add(index, value):
            try:
                index = int(index)
            except (TypeError, ValueError):
                return
            if 0 <= index < len(docnames):
                scores[index] = scores.get(index, 0.0) + value

        if q:
            tokens = [q]
            if re.search(r"[\u4e00-\u9fff]", q) and len(q) > 2:
                tokens.extend(q[i:i + 2] for i in range(len(q) - 1))
            tokens = list(dict.fromkeys(tokens))
            for token in tokens:
                weight = 1.0 if token == q else 0.25
                for source, base in ((titleterms, 9.0), (terms, 2.0)):
                    posting = _as_doc_indexes(source.get(token))
                    if posting:
                        factor = 1.0 / max(1.0, len(posting) ** 0.5)
                        for index in posting:
                            add(index, base * weight * factor)
                if len(token) >= 2:
                    for index, title in enumerate(titles):
                        low = str(title).lower()
                        if token in low:
                            add(index, 24.0 * weight if low == token else 12.0 * weight)
                if len(token) >= 3:
                    for index, name in enumerate(docnames):
                        if token in str(name).lower():
                            add(index, 1.5 * weight)
            # 常见中文术语补一把英文 docname 匹配
            for zh, en in DOC_SYNONYMS.items():
                if zh in q:
                    for index, name in enumerate(docnames):
                        if en in str(name).lower():
                            add(index, 3.0)
            section_hits = {}
            for section, refs in alltitles.items():
                low = str(section).lower()
                if q and q in low:
                    for ref in refs or []:
                        if isinstance(ref, list) and ref:
                            try:
                                index = int(ref[0])
                            except (TypeError, ValueError):
                                continue
                            section_score = 10.0 if low == q else 4.0
                            old = section_hits.get(index)
                            if old is None or section_score > old[0]:
                                anchor = str(ref[1]) if len(ref) > 1 and ref[1] else ""
                                section_hits[index] = (section_score, anchor)
            for index, (section_score, anchor) in section_hits.items():
                add(index, section_score)
                if anchor:
                    anchors[index] = anchor
        else:
            for index, name in enumerate(docnames):
                low = str(name).lower()
                if low.startswith(("tutorials/", "getting_started/")):
                    add(index, 1.0)

        ranked = sorted(scores.items(), key=lambda pair: pair[1], reverse=True)[:limit]
        out = []
        for index, score in ranked:
            docname = str(docnames[index])
            title = str(titles[index]) if index < len(titles) and titles[index] else docname
            anchor = anchors.get(index, "")
            url = "%s/%s/stable/%s.html" % (GODOT_DOCS_BASE, lang, docname)
            if anchor:
                url += "#" + anchor
            out.append({
                "id": docname,
                "title": title,
                "lang": lang,
                "kind": "godot",
                "score": round(score, 2),
                "snippet": ("匹配章节：%s" % anchor) if anchor else "",
                "url": url,
            })
        return out

    def index_summary(self, lang=None):
        if lang:
            normalized = self._normalize_lang(lang)
            data = self._load_index(normalized)
            return {
                "lang": normalized,
                "docs": len(data.get("docnames") or []),
                "terms": len(data.get("terms") or {}),
                "source": GODOT_DOCS_BASE,
            }
        meta = self.meta()
        return {
            "source": meta.get("source", GODOT_DOCS_BASE),
            "branch": meta.get("branch", "stable"),
            "godot_version": meta.get("godot_version", ""),
            "built_at": meta.get("built_at", ""),
            "languages": meta.get("languages", {}),
            "documents": self.root.as_posix(),
        }

    # ------------------------------------------------------------ 插件文档 --
    def _plugin_docs(self):
        if self._plugin_entries is not None:
            return self._plugin_entries
        entries = []
        for path in (self.root.parent / "README.md", self.root / "README.md"):
            if path.is_file():
                try:
                    text = path.read_text(encoding="utf-8")
                    entries.append({"id": "plugin:README", "title": "Godot MCP Link README（安装、配置、工具清单）", "text": text})
                except OSError:
                    pass
                break
        tool_lines = [
            "# Godot MCP Link 工具参考",
            "",
            "本文件由 bridge 自动生成，列出当前 MCP 暴露的全部工具。",
            "",
        ]
        for item in TOOLS:
            tool_lines.append("## `%s`" % item["name"])
            tool_lines.append("")
            tool_lines.append(str(item.get("description", "")).strip())
            tool_lines.append("")
            schema = item.get("inputSchema") or {}
            props = schema.get("properties") or {}
            if props:
                tool_lines.append("参数：")
                for key, spec in props.items():
                    desc = str((spec or {}).get("description", "")).strip()
                    tool_lines.append("- `%s`：%s" % (key, desc))
                tool_lines.append("")
        entries.append({"id": "plugin:tools", "title": "Godot MCP Link 工具参考（%d 个）" % len(TOOLS), "text": "\n".join(tool_lines)})
        self._plugin_entries = entries
        return entries

    # ------------------------------------------------------------ 读取正文 --
    def read(self, doc_id, lang="auto", max_chars=12000, refresh=False):
        doc_id = str(doc_id or "").strip()
        if not doc_id:
            return {"ok": False, "error": "id 不能为空"}
        try:
            max_chars = max(1000, min(50000, int(max_chars)))
        except (TypeError, ValueError):
            max_chars = 12000
        if doc_id.startswith("plugin:"):
            for entry in self._plugin_docs():
                if entry["id"] == doc_id:
                    text = entry["text"]
                    body = text[:max_chars]
                    return {
                        "ok": True,
                        "data": {
                            "id": doc_id,
                            "title": entry["title"],
                            "lang": "zh-cn",
                            "url": "",
                            "text": body,
                            "chars": len(body),
                            "total_chars": len(text),
                            "truncated": len(text) > max_chars,
                            "cached": True,
                        },
                        "summary": "读取插件文档：%s" % entry["title"],
                    }
            return {"ok": False, "error": "找不到插件文档：%s（可用 plugin:README / plugin:tools）" % doc_id}

        if "docs.godotengine.org/" in doc_id:
            match = re.search(r"docs\.godotengine\.org/([^/]+)/stable/(.+?)(?:\.html)?(?:#.*)?$", doc_id)
            if match:
                if not lang or lang == "auto":
                    lang = match.group(1)
                doc_id = match.group(2)
        if ":" in doc_id and doc_id.split(":", 1)[0] in ("en", "zh-cn", "zh", "cn"):
            prefix, doc_id = doc_id.split(":", 1)
            lang = prefix
        doc_id = doc_id.split("#", 1)[0].strip().lstrip("/")
        if doc_id.endswith(".html"):
            doc_id = doc_id[:-5]
        selected_lang = self._normalize_lang(lang, doc_id)
        cache_path = self._cache_path(selected_lang, doc_id)
        cached = self._read_cache(cache_path)
        if cached and not refresh:
            return self._read_response(cached, max_chars, used_cache=True)
        try:
            page = self._fetch_page(selected_lang, doc_id)
            self._write_cache(cache_path, page)
            return self._read_response(page, max_chars, used_cache=False)
        except Exception as exc:  # noqa: BLE001
            if cached:
                response = self._read_response(cached, max_chars, used_cache=True)
                response["data"]["warning"] = "在线获取失败，返回缓存：%s" % exc
                return response
            return {
                "ok": False,
                "error": "读取 Godot 文档失败：%s。可稍后重试，或确认网络能访问 %s/%s/stable/%s.html"
                % (exc, GODOT_DOCS_BASE, selected_lang, doc_id),
                "data": {"id": doc_id, "lang": selected_lang, "url": "%s/%s/stable/%s.html" % (GODOT_DOCS_BASE, selected_lang, doc_id)},
            }

    def _read_response(self, page, max_chars, used_cache):
        text = str(page.get("text", ""))
        body = text[:max_chars]
        return {
            "ok": True,
            "data": {
                "id": page.get("id", ""),
                "title": page.get("title", ""),
                "lang": page.get("lang", ""),
                "url": page.get("url", ""),
                "text": body,
                "chars": len(body),
                "total_chars": len(text),
                "truncated": len(text) > max_chars,
                "cached": used_cache,
                "fetched_at": page.get("fetched_at", ""),
            },
            "summary": "读取文档：%s" % page.get("title", page.get("id", "")),
        }

    def _cache_path(self, lang, doc_id):
        safe = re.sub(r"[^A-Za-z0-9_.-]+", "__", doc_id.replace("/", "__"))
        return self.cache_dir / lang / (safe + ".json")

    def _read_cache(self, path):
        try:
            with open(path, "r", encoding="utf-8") as handle:
                data = json.load(handle)
            if time.time() - float(data.get("_mtime", 0)) > 7 * 86400:
                return None
            return data
        except (OSError, ValueError, TypeError):
            return None

    def _write_cache(self, path, page):
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            data = dict(page)
            data["_mtime"] = time.time()
            with open(path, "w", encoding="utf-8") as handle:
                json.dump(data, handle, ensure_ascii=False)
        except OSError:
            pass

    def _fetch_page(self, lang, doc_id):
        url = "%s/%s/stable/%s.html" % (GODOT_DOCS_BASE, lang, doc_id)
        request = urllib.request.Request(
            url,
            headers={
                "User-Agent": "Mozilla/5.0 (Godot MCP Link docs reader)",
                "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
            },
        )
        with urllib.request.urlopen(request, timeout=25) as response:
            html = response.read().decode("utf-8", "replace")
        parser = _ArticleExtractor()
        parser.feed(html)
        text = parser.text()
        if not text:
            raise ValueError("页面里没有找到 articleBody 正文（可能文档结构变了）")
        return {
            "id": doc_id,
            "title": self._doc_title(lang, doc_id) or doc_id,
            "lang": lang,
            "url": url,
            "text": text,
            "fetched_at": time.strftime("%Y-%m-%d %H:%M:%S"),
        }

    def _doc_title(self, lang, doc_id):
        data = self._load_index(lang)
        names = data.get("docnames") or []
        titles = data.get("titles") or []
        try:
            return str(titles[names.index(doc_id)])
        except (ValueError, IndexError):
            return ""

    def call(self, name, args):
        if name == "godot_docs_search":
            return self.search(
                args.get("query", ""),
                args.get("lang", "auto"),
                args.get("scope", "all"),
                args.get("limit", 8),
            )
        if name == "godot_docs_read":
            return self.read(
                args.get("id", ""),
                args.get("lang", "auto"),
                args.get("max_chars", 12000),
                bool(args.get("refresh", False)),
            )
        return {"ok": False, "error": "未知文档工具：%s" % name}


DOCS = DocsStore(DOCS_ROOT)


# --------------------------------------------------------------------------
# 与 Godot 的 TCP 连接
# --------------------------------------------------------------------------

class GodotLink:
    def __init__(self, host, port, project=None, godot_bin=None,
                 auto_launch=False, launch_wait=120.0):
        self.host = host
        self.port = port
        self.project = project
        self.godot_bin = godot_bin
        self.auto_launch = auto_launch
        self.launch_wait = launch_wait
        self.sock = None
        self._sock_lock = threading.Lock()
        self._write_lock = threading.Lock()
        self._pending = {}
        self._pending_lock = threading.Lock()
        self._next_id = 0
        self._launch_attempted = False
        self._reader = None

    # ---------------------------------------------------------------- 连接 --
    def _connect(self):
        sock = socket.create_connection((self.host, self.port), timeout=2.0)
        sock.settimeout(None)
        try:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass
        with self._sock_lock:
            self.sock = sock
        self._reader = threading.Thread(target=self._read_loop, args=(sock,), daemon=True)
        self._reader.start()
        vlog("已连接 Godot: %s:%d" % (self.host, self.port))

    def ensure_connected(self):
        with self._sock_lock:
            if self.sock is not None:
                return True
        try:
            self._connect()
            return True
        except OSError:
            pass
        if self.auto_launch and self.project and not self._launch_attempted:
            self._launch_attempted = True
            try:
                self._launch_editor()
            except Exception as exc:  # noqa: BLE001
                log("自动启动 Godot 失败：%s" % exc)
                return False
            deadline = time.time() + self.launch_wait
            while time.time() < deadline:
                try:
                    self._connect()
                    return True
                except OSError:
                    time.sleep(0.5)
        return False

    def _launch_editor(self):
        binary = self.godot_bin or os.environ.get("GODOT_BIN") or shutil.which("godot") or shutil.which("godot4")
        if not binary:
            raise RuntimeError("找不到 Godot 可执行文件，请用 --godot 指定完整路径")
        if not os.path.exists(binary) and not shutil.which(binary):
            raise RuntimeError("Godot 路径不存在：%s" % binary)
        cmd = [binary, "--editor", "--path", self.project]
        flags = 0
        if os.name == "nt":
            flags = 0x00000008 | subprocess.CREATE_NEW_PROCESS_GROUP  # DETACHED_PROCESS
        log("正在启动 Godot 编辑器：%s" % " ".join(cmd))
        subprocess.Popen(
            cmd,
            cwd=self.project,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            creationflags=flags,
            close_fds=True,
        )

    def _read_loop(self, sock):
        buffer = b""
        try:
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                buffer += chunk
                while b"\n" in buffer:
                    line, buffer = buffer.split(b"\n", 1)
                    if not line.strip():
                        continue
                    try:
                        message = json.loads(line.decode("utf-8"))
                    except (ValueError, UnicodeDecodeError):
                        continue
                    request_id = message.get("id")
                    with self._pending_lock:
                        slot = self._pending.get(request_id)
                    if slot is not None:
                        slot.put(message)
        except OSError:
            pass
        finally:
            with self._sock_lock:
                if self.sock is sock:
                    self.sock = None
            with self._pending_lock:
                pending = list(self._pending.values())
                self._pending.clear()
            for slot in pending:
                slot.put({"ok": False, "error": "与 Godot 的连接已断开"})
            vlog("与 Godot 的连接已关闭")

    # ---------------------------------------------------------------- 调用 --
    def call(self, name, args, timeout):
        if not self.ensure_connected():
            return {
                "ok": False,
                "error": OFFLINE_HINT.format(host=self.host, port=self.port),
            }
        self._next_id += 1
        request_id = self._next_id
        slot = queue.Queue(maxsize=1)
        with self._pending_lock:
            self._pending[request_id] = slot
        payload = {"jsonrpc": "2.0", "id": request_id, "tool": name, "args": args or {}}
        try:
            data = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
            with self._write_lock:
                self.sock.sendall(data)
            return slot.get(timeout=timeout)
        except queue.Empty:
            return {
                "ok": False,
                "error": "Godot 在 %.0f 秒内没有响应工具 %s。可能是编辑器忙碌或该操作卡住。" % (timeout, name),
            }
        except OSError as exc:
            with self._sock_lock:
                self.sock = None
            return {"ok": False, "error": "调用 Godot 失败：%s" % exc}
        finally:
            with self._pending_lock:
                self._pending.pop(request_id, None)


# --------------------------------------------------------------------------
# MCP stdio 协议
# --------------------------------------------------------------------------

def read_message(stream):
    """支持按行分隔的 JSON，也兼容 Content-Length 头（LSP 风格）。"""
    while True:
        line = stream.readline()
        if not line:
            return None
        if not line.strip():
            continue
        if line.lower().startswith(b"content-length:"):
            try:
                length = int(line.split(b":", 1)[1].strip())
            except (IndexError, ValueError):
                return None
            while True:
                header = stream.readline()
                if header in (b"\r\n", b"\n", b""):
                    break
            body = stream.read(length)
            if not body:
                return None
            return json.loads(body.decode("utf-8"))
        try:
            return json.loads(line.decode("utf-8"))
        except (ValueError, UnicodeDecodeError) as exc:
            log("忽略无法解析的输入行：%s" % exc)


def write_message(message):
    data = json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    sys.stdout.buffer.write(data + b"\n")
    sys.stdout.buffer.flush()


def text_result(text, is_error=False):
    return {"content": [{"type": "text", "text": text}], "isError": is_error}


def format_diagnostics(diagnostics):
    if not isinstance(diagnostics, dict):
        return ""
    errors = diagnostics.get("errors") or []
    if not errors:
        return ""
    return "\n\n⚠️ 诊断（本次调用新增 %d 条报错）：\n%s" % (
        len(errors),
        json.dumps(diagnostics, ensure_ascii=False, indent=2),
    )


def format_tool_result(name, response):
    ok = bool(response.get("ok"))
    summary = str(response.get("summary") or "")
    data = response.get("data")
    diagnostics_text = format_diagnostics(response.get("diagnostics"))
    if not ok:
        error = str(response.get("error") or "未知错误")
        text = "❌ " + (summary or error)
        if data is not None:
            text += "\n\n" + json.dumps(data, ensure_ascii=False, indent=2)
        return text_result(text + diagnostics_text, True)
    parts = []
    if summary:
        parts.append("✅ " + summary)
    if data is not None:
        parts.append(json.dumps(data, ensure_ascii=False, indent=2))
    text = "\n\n".join(parts) if parts else "✅ 完成"
    text += diagnostics_text
    content = [{"type": "text", "text": text}]

    if name == "capture_view" and isinstance(data, dict):
        image_path = data.get("path")
        if image_path and os.path.isfile(image_path):
            try:
                with open(image_path, "rb") as handle:
                    encoded = base64.b64encode(handle.read()).decode("ascii")
                content.append({"type": "image", "data": encoded, "mimeType": "image/png"})
            except OSError as exc:
                content[0]["text"] += "\n\n（读取截图失败：%s）" % exc
    return {"content": content, "isError": False}


def tool_timeout(name, args):
    per_tool = TOOL_TIMEOUTS.get(name, DEFAULT_TIMEOUT)
    if name == "exec_godot":
        try:
            seconds = float(args.get("timeout", 30))
        except (TypeError, ValueError):
            seconds = 30.0
        return max(10.0, min(600.0, seconds) + 20.0)
    return float(per_tool or DEFAULT_TIMEOUT)


def validate_arguments(schema, args):
    if not isinstance(args, dict):
        return "arguments 必须是对象"
    missing = [key for key in schema.get("required", []) if key not in args]
    if missing:
        return "缺少必填参数：%s" % ", ".join(missing)
    return None


def handle_message(message, link):
    """返回响应 dict；通知类消息返回 None。"""
    method = message.get("method")
    request_id = message.get("id")
    is_notification = "id" not in message

    if method == "initialize":
        params = message.get("params") or {}
        requested = params.get("protocolVersion")
        version = requested if requested in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[-1]
        return {
            "jsonrpc": "2.0",
            "id": request_id,
            "result": {
                "protocolVersion": version,
                "capabilities": {
                    "tools": {"listChanged": False},
                    "resources": {"subscribe": False, "listChanged": False},
                },
                "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
                "instructions": (
                    "本服务把 AI 接到本机正在运行的 Godot 编辑器。开始任务先调用 godot_status；"
                    "搭建内容用 create_scene / add_node / set_node_properties / create_script；"
                    "每次改完场景用 save_scene；用 exec_godot 做无头运行验证，用 get_editor_log 看报错。"
                    "写脚本、查 API、选节点类型前，先用 godot_docs_search 搜 Godot 4.7 官方文档或插件文档，"
                    "再用 godot_docs_read 读正文；文档正文按需联网并缓存。"
                    "所有工具响应可能带 diagnostics（本次调用期间新增的报错）；也可以用 godot_get_errors "
                    "按 since/next_offset 或 since_seq/next_seq 增量读取，传 severity=warning/all 可看警告。"
                    "需要调用没有专用工具的 API 时，用 godot_call / godot_get_property / godot_set_property / "
                    "godot_describe / godot_list_classes / godot_list_singletons / godot_instantiate / "
                    "godot_signal / godot_eval / godot_run_script；不确定可用 API 时先 godot_describe。"
                ),
            },
        }
    if method == "notifications/initialized":
        return None
    if method == "ping":
        return {"jsonrpc": "2.0", "id": request_id, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": request_id, "result": {"tools": TOOLS}}
    if method == "tools/call":
        params = message.get("params") or {}
        name = params.get("name")
        args = params.get("arguments") or {}
        spec = next((item for item in TOOLS if item["name"] == name), None)
        if spec is None:
            return {
                "jsonrpc": "2.0",
                "id": request_id,
                "result": text_result("未知工具：%s" % name, True),
            }
        problem = validate_arguments(spec["inputSchema"], args)
        if problem:
            return {
                "jsonrpc": "2.0",
                "id": request_id,
                "result": text_result("参数错误（%s）：%s" % (name, problem), True),
            }
        response = DOCS.call(name, args) if name.startswith("godot_docs_") else link.call(name, args, tool_timeout(name, args))
        return {
            "jsonrpc": "2.0",
            "id": request_id,
            "result": format_tool_result(name, response),
        }
    if method in ("resources/list",):
        return {
            "jsonrpc": "2.0",
            "id": request_id,
            "result": {
                "resources": [
                    {
                        "uri": "godot-docs://plugin/README",
                        "name": "Godot MCP Link README",
                        "description": "插件安装、配置、40 个工具与诊断说明",
                        "mimeType": "text/markdown",
                    },
                    {
                        "uri": "godot-docs://plugin/tools",
                        "name": "Godot MCP Link 工具参考",
                        "description": "当前 MCP 暴露的全部工具与参数，自动生成",
                        "mimeType": "text/markdown",
                    },
                    {
                        "uri": "godot-docs://godot/en/index",
                        "name": "Godot 4.7 官方文档索引（English）",
                        "description": "1591 篇 Godot 官方文档的离线标题/术语索引",
                        "mimeType": "application/json",
                    },
                    {
                        "uri": "godot-docs://godot/zh-cn/index",
                        "name": "Godot 4.7 官方文档索引（中文）",
                        "description": "1636 篇 Godot 官方文档的离线标题/术语索引",
                        "mimeType": "application/json",
                    },
                ]
            },
        }
    if method in ("resources/templates/list",):
        return {
            "jsonrpc": "2.0",
            "id": request_id,
            "result": {
                "resourceTemplates": [
                    {
                        "uriTemplate": "godot-docs://godot/{lang}/{+doc_id}",
                        "name": "Godot 官方文档正文",
                        "description": "lang 为 en 或 zh-cn，doc_id 为 godot_docs_search 返回的 id",
                        "mimeType": "text/markdown",
                    }
                ]
            },
        }
    if method == "resources/read":
        params = message.get("params") or {}
        uri = str(params.get("uri") or "").strip()
        if not uri.startswith("godot-docs://"):
            return {
                "jsonrpc": "2.0",
                "id": request_id,
                "error": {"code": -32602, "message": "不支持的 resource uri：%s" % uri},
            }
        rest = uri[len("godot-docs://"):]
        if rest == "plugin/README":
            result = DOCS.read("plugin:README", max_chars=50000)
            mime = "text/markdown"
        elif rest == "plugin/tools":
            result = DOCS.read("plugin:tools", max_chars=50000)
            mime = "text/markdown"
        elif rest.startswith("godot/") and rest.endswith("/index"):
            parts = rest.split("/")
            lang = parts[1] if len(parts) > 1 else "en"
            text = json.dumps(DOCS.index_summary(lang), ensure_ascii=False, indent=2)
            return {
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {"contents": [{"uri": uri, "mimeType": "application/json", "text": text}]},
            }
        elif rest.startswith("godot/"):
            parts = rest.split("/", 2)
            lang = parts[1] if len(parts) > 1 else "auto"
            doc_id = parts[2] if len(parts) > 2 else ""
            result = DOCS.read(doc_id, lang=lang, max_chars=50000)
            mime = "text/markdown"
        else:
            result = {"ok": False, "error": "不支持的 resource uri：%s" % uri}
            mime = "text/plain"
        if not result.get("ok"):
            return {
                "jsonrpc": "2.0",
                "id": request_id,
                "error": {"code": -32602, "message": str(result.get("error") or "读取文档失败")},
            }
        return {
            "jsonrpc": "2.0",
            "id": request_id,
            "result": {
                "contents": [{"uri": uri, "mimeType": mime, "text": result["data"].get("text", "")}]
            },
        }
    if method in ("prompts/list",):
        return {"jsonrpc": "2.0", "id": request_id, "result": {"prompts": []}}
    if method == "logging/setLevel":
        return {"jsonrpc": "2.0", "id": request_id, "result": {}}
    if method == "shutdown":
        return {"jsonrpc": "2.0", "id": request_id, "result": None}

    if is_notification:
        return None
    return {
        "jsonrpc": "2.0",
        "id": request_id,
        "error": {"code": -32601, "message": "未知方法：%s" % method},
    }


def serve(link):
    log("MCP bridge 已启动，等待 AI 客户端（Godot: %s:%d）" % (link.host, link.port))
    stdin = sys.stdin.buffer
    while True:
        try:
            message = read_message(stdin)
        except (ValueError, UnicodeDecodeError) as exc:
            log("输入解析失败：%s" % exc)
            continue
        if message is None:
            vlog("stdin 关闭，退出")
            return
        if not isinstance(message, dict):
            continue
        try:
            response = handle_message(message, link)
        except Exception as exc:  # noqa: BLE001
            log("处理消息异常：%s" % exc)
            if "id" in message:
                response = {
                    "jsonrpc": "2.0",
                    "id": message.get("id"),
                    "error": {"code": -32603, "message": "内部错误：%s" % exc},
                }
            else:
                response = None
        if response is not None:
            write_message(response)


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def main():
    global VERBOSE
    parser = argparse.ArgumentParser(
        description="Godot MCP Link bridge：把 MCP stdio 请求转发到 Godot 编辑器内的插件。",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--host", default=os.environ.get("GODOT_MCP_HOST", DEFAULT_HOST))
    parser.add_argument("--port", type=int, default=int(os.environ.get("GODOT_MCP_PORT", DEFAULT_PORT)))
    parser.add_argument("--project", default=os.environ.get("GODOT_MCP_PROJECT"),
                        help="Godot 项目目录（配合 --auto-launch 使用）")
    parser.add_argument("--godot", default=os.environ.get("GODOT_BIN"),
                        help="Godot 可执行文件完整路径（配合 --auto-launch 使用）")
    parser.add_argument("--auto-launch", action="store_true",
                        help="连接失败时自动用 --godot 启动编辑器打开 --project")
    parser.add_argument("--launch-wait", type=float, default=120.0,
                        help="自动启动后等待连接的最长秒数，默认 120")
    parser.add_argument("--verbose", action="store_true", help="输出调试日志到 stderr")
    parser.add_argument("--docs-dir", default="",
                        help="文档库目录（默认使用 bridge 同级的 docs 目录，也可用 GODOT_MCP_DOCS_DIR 环境变量）")
    parser.add_argument("--test", action="store_true",
                        help="自检：连接 Godot，调用 ping / godot_status 后退出")
    args = parser.parse_args()

    global DOCS
    if args.docs_dir:
        DOCS = DocsStore(Path(args.docs_dir))
    VERBOSE = args.verbose
    link = GodotLink(
        host=args.host,
        port=args.port,
        project=args.project,
        godot_bin=args.godot,
        auto_launch=args.auto_launch,
        launch_wait=args.launch_wait,
    )

    if args.test:
        if not link.ensure_connected():
            log(OFFLINE_HINT.format(host=args.host, port=args.port))
            return 2
        pong = link.call("ping", {}, 10)
        status = link.call("godot_status", {}, 20)
        print(json.dumps({"ping": pong, "status": status}, ensure_ascii=False, indent=2))
        return 0 if pong.get("ok") else 3

    serve(link)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(0)
