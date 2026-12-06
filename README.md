# Godot MCP Link

让 AI（Claude Desktop / Cursor / Cherry Studio / 豆包等）通过 **MCP（Model Context Protocol）** 直接操作你正在运行的 **Godot 编辑器**：建场景、摆节点、写脚本、改属性、运行项目、读报错、看画面。

AI 不再只是"给你一段代码"，而是真的在你的编辑器里把游戏搭出来。

---

## 特性

- **零第三方依赖**：插件是纯 GDScript；桥接服务只用 Python 标准库，不需要 `pip install` 任何东西。
- **双向可控**：既能改编辑器里的场景/节点/脚本，也能用 Godot CLI 无头跑项目、拿到 stdout 和报错。
- **可撤销**：所有场景与节点修改都走编辑器的 `EditorUndoRedoManager`，AI 改错了你按 `Ctrl+Z` 就能退回去。
- **AI 能"看见"画面**：`capture_view` 把编辑器 2D/3D 视口截成 PNG 返回给模型。
- **全量 API 可调**：`godot_call` 等 11 个通用工具覆盖 ClassDB 全部类、全部全局单例、全部方法/属性/信号/静态函数、编辑器接口与任意 GDScript，不再受"精选工具"限制。
- **本地且隔离**：服务只监听 `127.0.0.1`，不对外网开放。
- **与旧插件共存**：插件目录叫 `godot_mcp_link`、默认端口 `9180`，不会覆盖你已有的 `addons/godot_mcp`（那个常用 3000 端口）。

## 架构

```
┌──────────────────┐   stdio JSON-RPC    ┌────────────────────────┐   TCP 127.0.0.1:9180   ┌──────────────────────────┐
│  AI 客户端        │ ──────────────────> │ godot_mcp_bridge.py    │ ─────────────────────> │ Godot 编辑器              │
│ Claude/Cursor/…  │ <────────────────── │ (MCP Server, 零依赖)    │ <───────────────────── │ addons/godot_mcp_link     │
└──────────────────┘    tools/list/call  └────────────────────────┘   NDJSON 请求/响应       └──────────────────────────┘
```

- **MCP 服务**由 `bridge/godot_mcp_bridge.py` 提供（stdio 传输），它把 MCP 工具调用转发到 Godot。
- **Godot 插件**在编辑器内开一个本地 TCP 服务（默认 9180），执行真正的编辑器操作。
- Godot 没开时，`tools/list` 仍能正常返回（AI 能看到有哪些工具），调用工具会得到清晰的中文提示。

## 目录结构

```
godot-mcp-link/
├─ addons/
│  └─ godot_mcp_link/          # 复制到你的 Godot 项目里
│     ├─ plugin.cfg
│     ├─ plugin.gd             # 插件入口 + 右侧状态面板
│     ├─ mcp_server.gd         # 本地 TCP 服务、工具分发、异步 exec
│     ├─ editor_tools.gd       # 场景/节点/脚本/文件等编辑器操作
│     ├─ api_tools.gd          # 通用 API 层：任意类/单例/方法/属性/信号/表达式
│     └─ gd_utils.gd           # 路径、JSON 转换、属性类型转换
├─ bridge/
│  └─ godot_mcp_bridge.py      # MCP stdio 服务（Python 标准库）
├─ install.ps1                 # Windows 一键安装到目标项目
├─ mcp_config_example.json     # MCP 客户端配置示例
├─ demo/                       # 已装好插件的示例小游戏（可直接打开）
├─ docs/                       # 文档配图
└─ README.md
```

## 环境要求

| 项目 | 要求 |
| --- | --- |
| Godot | 4.3 及以上（本包在 **4.7.2 stable** 上完整测试） |
| Python | 3.8+（Windows 上 `python` 或 `py` 均可） |
| 系统 | Windows / macOS / Linux 均可（安装脚本为 PowerShell，其他系统手动复制即可） |

## 界面

插件启用后，编辑器右侧会出现状态面板，能看运行状态、连接数、改端口、一键复制客户端配置：

![Godot MCP Link 面板](docs/dock.png)

## 示例项目（demo/）

`demo/` 是一个**已经装好插件**的 2D 小游戏「点击方块得分」，可以直接用 Godot 4.7.2 打开运行：

- 场景：`scenes/Main.tscn`（Control + 背景 + 标题 + 分数 + 蓝色圆点 + 重置按钮 + 提示）
- 脚本：`scripts/main.gd`（计分/随机移动）、`scripts/target.gd`（自绘圆点、手型光标）
- 这个 demo 的场景、节点、脚本、属性，全部是**通过本插件的 MCP 工具**创建并保存的，可以当作端到端验证

![demo 运行画面](docs/demo.png)

打开方式：Godot → 导入 → 选择 `demo/project.godot` → 运行（F5）。

> 给**你自己的项目**安装插件请用 `install.ps1` 或手动复制 `addons/godot_mcp_link`，不要直接复制 demo 整个目录。


---

## 快速开始

### 第 1 步：安装插件到你的项目

**方式 A：一键脚本（Windows）**

```powershell
cd "路径\godot-mcp-link"
powershell -ExecutionPolicy Bypass -File .\install.ps1 -ProjectDir "D:\MyGame"
```

脚本会：

1. 复制 `addons/godot_mcp_link` 到项目；
2. 在 `project.godot` 的 `[editor_plugins]` 里启用插件（保留你已有的其他插件）；
3. 把 bridge 的绝对路径写进 `[godot_mcp_link] bridge_path`，方便面板一键复制配置。

**方式 B：手动**

1. 把 `addons/godot_mcp_link` 整个文件夹复制到你的项目 `addons/` 下；
2. 打开 Godot → 项目 → 项目设置 → 插件 → 找到 **Godot MCP Link** → 启用。

### 第 2 步：确认服务已启动

用 Godot 打开项目后，右侧停靠栏会出现 **Godot MCP Link** 面板：

```
● 运行中  127.0.0.1:9180
已连接 AI 客户端：0
端口 [9180]  [停止]
```

也可以命令行自检：

```powershell
python bridge\godot_mcp_bridge.py --test
```

看到 `"pong": {"pong": true}` 和项目信息就说明链路通了。

### 第 3 步：接入 AI 客户端

把下面这段加进客户端的 MCP 配置（**路径换成你机器上的绝对路径**）：

```json
{
  "mcpServers": {
    "godot": {
      "command": "python",
      "args": [
        "C:/Users/你/godot-mcp-link/bridge/godot_mcp_bridge.py",
        "--port",
        "9180"
      ]
    }
  }
}
```

常见的配置文件位置：

| 客户端 | 位置 |
| --- | --- |
| Claude Desktop (Windows) | `%APPDATA%\Claude\claude_desktop_config.json` |
| Cursor | 项目下 `.cursor\mcp.json`，或全局 `~/.cursor/mcp.json` |
| Cherry Studio | 设置 → MCP 服务器 → 添加 → 类型选 `stdio`，命令填 `python`，参数填脚本路径 |
| 其他兼容 MCP 的客户端 | 凡是支持 stdio MCP Server 的，按上面 JSON 填即可 |

**可选：让 bridge 自动拉起 Godot**

不想每次先手动开编辑器，可以加三个参数：

```json
{
  "mcpServers": {
    "godot": {
      "command": "python",
      "args": [
        "C:/Users/你/godot-mcp-link/bridge/godot_mcp_bridge.py",
        "--port", "9180",
        "--auto-launch",
        "--project", "D:/MyGame",
        "--godot", "C:/Godot/Godot_v4.7.2-stable_win64.exe"
      ]
    }
  }
}
```

bridge 首次调用发现连不上时，会用指定 Godot 打开项目，等它就绪后再执行工具。

> 提示：`command` 可以是 `python`、`python3`、`py`，或 Python 的绝对路径（如 `C:/Python313/python.exe`）。如果客户端启动时找不到 Python，建议直接写绝对路径。

---

## 工具清单（40 个）

### 环境与运行

| 工具 | 作用 | 关键参数 |
| --- | --- | --- |
| `godot_status` | 引擎版本、项目路径、当前场景、是否在运行 | — |
| `run_project` | 运行项目（默认主场景，可指定场景） | `scene?` |
| `stop_project` | 停止运行 | — |
| `exec_godot` | 异步跑 Godot CLI，返回 stdout/stderr/退出码；非零退出或 stderr 有 ERROR 时自动标错 | `args[]`, `timeout?` |
| `get_editor_log` | 读编辑器日志最后 N 行（运行输出、脚本报错） | `lines?` |
| `godot_get_errors` | 增量读报错/警告，解析 file/line/message/stack；含运行时 Logger 捕获 | `since?`, `since_seq?`, `severity?`, `grep?`, `max_lines?` |
| `godot_docs_search` | 搜 Godot 4.7 官方文档 / 插件文档，返回标题、id、URL、摘要 | `query?`, `lang?`, `scope?`, `limit?` |
| `godot_docs_read` | 读文档正文；官方正文按需联网并缓存，离线优先读缓存 | `id`, `lang?`, `max_chars?`, `refresh?` |
| `capture_view` | 截取编辑器 2D/3D 视口，返回 PNG | `view?` (`2d`/`3d`) |

### 项目与文件

| 工具 | 作用 | 关键参数 |
| --- | --- | --- |
| `list_files` | 列项目文件 | `path?`, `recursive?`, `extensions?` |
| `read_file` | 读文本文件（带大小上限） | `path`, `max_bytes?` |
| `write_file` | 写/覆盖文件，自动建目录 | `path`, `content`, `overwrite?` |
| `search_in_files` | 全项目文本搜索（grep） | `query`, `extensions?` |
| `delete_path` | 删除文件/目录（优先进回收站） | `path`, `confirm: true` |
| `set_project_setting` | 改 `project.godot` 设置 | `name`, `value` |
| `add_autoload` | 注册 Autoload 单例 | `name`, `path` |
| `rescan_filesystem` | 重新扫描资源（触发导入） | — |
| `get_class_info` | 查类的属性/方法/信号/枚举 | `type`, `section?` |

### 场景与节点

| 工具 | 作用 | 关键参数 |
| --- | --- | --- |
| `create_scene` | 新建 `.tscn` 并打开 | `path`, `root_type?` |
| `open_scene` | 打开已有场景 | `path` |
| `save_scene` | 保存 / 另存当前场景 | `path?` |
| `get_scene_tree` | 读节点树（名称/类型/路径/脚本） | `max_depth?`, `from?` |
| `add_node` | 新建节点或实例化场景 | `type` / `scene_path`, `parent?`, `properties?` |
| `set_node_properties` | 批量设属性（自动类型转换） | `node_path`, `properties` |
| `get_node_properties` | 读节点属性（含类型） | `node_path`, `names?` |
| `delete_node` | 删除节点 | `node_path` |
| `reparent_node` | 移动节点到新父级 | `node_path`, `new_parent` |

### 脚本

| 工具 | 作用 | 关键参数 |
| --- | --- | --- |
| `create_script` | 建 GDScript；写入前做语法预检，失败不落盘并返回具体行号 | `path`, `content`, `extends?`, `attach_to?` |
| `attach_script` | 给节点挂已有脚本 | `node_path`, `script_path` |

### 通用 API 层（11 个）

这一层不再"一个功能一个工具"，而是把 Godot 的全部可调用面暴露成 11 个入口。**ClassDB 里有多少类、多少方法，就能调多少**。

| 工具 | 作用 | 关键参数 |
| --- | --- | --- |
| `godot_call` | 调任意对象/任意类的任意方法（实例 + 静态） | `target`, `method`, `args?` |
| `godot_get_property` | 读任意属性（支持 `position:x` 这类子路径） | `target`, `property` |
| `godot_set_property` | 写任意属性（场景节点走撤销栈） | `target`, `property`, `value` |
| `godot_describe` | 反射类/对象的继承链、方法、属性、信号、常量、枚举 | `target`, `include_inherited?`, `include_private?`, `max_items?` |
| `godot_list_classes` | 搜索全部 ClassDB 类，按基类/可实例化过滤，分页 | `filter?`, `inherits?`, `offset?`, `limit?` |
| `godot_list_singletons` | 列出全部全局单例与编辑器对象 | — |
| `godot_instantiate` | 实例化任意类（节点入场景 / 资源可存 `.tres`） | `type`, `parent?`, `properties?`, `path?` |
| `godot_signal` | 信号 list / emit / connect / disconnect | `action`, `target`, `signal`, `args?`, `to_target?`, `method?` |
| `godot_eval` | 求值任意 GDScript 表达式 | `expression` |
| `godot_run_script` | 执行任意 GDScript 语句块（预置 `root`/`scene`）；编译/运行时报错自动返回行号 | `code` |
| `godot_api_audit` | 自检 API 覆盖率：类/方法/静态/单例/编辑器接口 | `deep?` |

**target 写法**（`godot_call` / `godot_get_property` / `godot_set_property` / `godot_describe` / `godot_signal` 通用）：

| target | 指向 |
| --- | --- |
| `.`、`node:路径` | 当前场景根节点 / 指定节点，如 `node:Player/Camera2D` |
| `singleton:OS` | 全局单例（`OS`、`Engine`、`ProjectSettings`、`Input`、`RenderingServer`、`PhysicsServer2D/3D`、`ResourceLoader`…） |
| `resource:res://x.tres` | 资源对象 |
| `script:res://x.gd` | 脚本资源 |
| `autoload:Name` | @tool Autoload 节点（编辑器里已实例化时） |
| `editor` | `EditorInterface` |
| `editor_settings` / `undo_redo` / `selection` / `resource_filesystem` / `script_editor` / `inspector` / `editor_paths` / `editor_toaster` | 对应编辑器对象 |
| `class:FileAccess` | 类本身（只能用于静态方法调用与类描述） |

**几个直接例子**：

```json
{"target":"singleton:OS","method":"get_name"}
{"target":"class:FileAccess","method":"file_exists","args":["res://project.godot"]}
{"target":"editor","method":"get_editor_settings"}
{"target":"node:Player","method":"is_ancestor_of","args":[{"$node":"Player/Sprite2D"}]}
{"target":"node:Player","property":"position","value":{"x":120,"y":80}}
```

需要给方法传对象时，用特殊字典：`$node`、`$resource`、`$singleton`、`$script`、`$class`、`$editor`、`$callable`。

**覆盖审计（`godot_api_audit {"deep": true}` 本机实测）**：

| 指标 | 实测 |
| --- | --- |
| ClassDB 类总数 | 1500 |
| 可实例化类 | 912 |
| 类自有方法总数 | 17,211 |
| 静态方法 | 117 |
| 全局单例 | 41（含 EditorInterface / EditorFileSystem） |
| EditorInterface 方法 | 133 |
| 方法索引逐项校验 | 15,761，缺失 0 |
| 常用类实例化探针 | 24，失败 0 |

> 类数量会随编辑器加载的全局类/扩展略有浮动（1500–1521），审计以运行时为准；`deep` 不执行有副作用的 API，只校验索引与构造。

> 所有场景/节点改动都进编辑器撤销栈；AI 改乱了直接 `Ctrl+Z`。

### 开发文档库（v1.2.0）

- **离线搜索索引**：内置 Godot 官方文档 Sphinx 索引，英文 **1591 篇**、中文 **1636 篇**，覆盖类参考与教程；`godot_docs_search` 不联网也能搜标题和术语。
- **在线正文 + 本地缓存**：`godot_docs_read` 按需从 `docs.godotengine.org` 读取最新正文，缓存到 `docs/cache/<lang>/`；同一篇 7 天内直接读缓存，传 `refresh=true` 强制更新。离线时优先返回已有缓存。
- **插件文档**：`godot_docs_search {"scope":"plugin"}` 可搜本 README；`godot_docs_read {"id":"plugin:tools"}` 直接读自动生成的 40 个工具参考。
- **MCP Resources**：客户端支持 `resources/list` / `resources/read` 时，会看到 `godot-docs://plugin/README`、`godot-docs://plugin/tools`、`godot-docs://godot/en/index`、`godot-docs://godot/zh-cn/index`；正文页可用 `godot-docs://godot/{lang}/{doc_id}` 模板。
- **版权**：Godot 文档为 CC BY 3.0，索引来源与版本记录在 `docs/godot/SOURCE.md`。

### 自动诊断（v1.1.1）

- **每个工具响应都可能带 `diagnostics`**：服务端记录调用开始时的日志偏移和 Logger 序号，调用结束后把这段时间新增的报错/警告合并进响应；没有新增报错时不出现该字段。
- **`godot_get_errors`**：按 `since`（文件日志字节偏移）或 `since_seq`（Logger 序号）增量读取，返回 `next_offset` / `next_seq` 供下一次续读；支持 `severity=error|warning|all`、`grep`、`max_lines`。
- **运行时错误捕获**：Godot 4.5+ 用 `Logger` + `OS.add_logger()` 捕获 GDScript 运行时错误（数组越界、空对象调用等），这些错误不会写进 `godot.log`，只能通过 `godot_get_errors` 或响应里的 `diagnostics` 看到；4.3/4.4 自动回退到文件日志。
- **`exec_godot` 自动标错**：`killed || exit_code != 0 || stderr 含 ERROR` 时返回 `ok:false`，但仍保留 `exit_code`、`stdout`、`stderr`、`stderr_errors`、`command_line`，AI 不会只看到一句“失败”。
- **脚本预检**：`create_script` 先内存编译，再必要时用 `--check-only` 补行号；失败直接返回 `ok:false` 且不写入目标文件。`godot_run_script` / `godot_eval` 的编译错误会映射回用户代码行号（生成脚本固定 6 行头部），运行时错误会被 Logger 捕获并标成 `isError:true`。

---

## 给 AI 的典型工作流

1. `godot_status` —— 确认项目、当前场景。
2. `godot_docs_search` / `godot_docs_read` —— 不确定 API、节点类型或写法时，先查官方文档；再 `list_files` / `read_file` / `search_in_files` 摸清现有结构。
3. `create_scene` 或 `open_scene` —— 确定要改哪个场景。
4. `add_node` + `set_node_properties` —— 搭节点、摆位置、配颜色尺寸。
5. `create_script`（带 `attach_to`）—— 写玩法逻辑并挂上。
6. `save_scene` —— **一定要存盘**。
7. `exec_godot` 跑 `["--headless", "--quit-after", "60"]` —— 非零退出会直接标错，并带回 stderr。
8. `godot_get_errors` / `get_editor_log` / `capture_view` —— 增量看运行时报错、定位问题、确认画面。

可以直接把这段话丢给 AI：

> 用 godot MCP 工具在这个项目里做一个「点击小球得分」的 2D 小游戏：
> 新建 `res://scenes/BallGame.tscn`，一个 Sprite2D 当球、一个 Label 显示分数、一个 Button 用来点；
> 写脚本让点击后球随机移动并加分；保存场景，用 `exec_godot` 无头跑 3 秒确认没有报错，最后截图给我看。

---

## 配置项

写在 `project.godot`：

```ini
[godot_mcp_link]

port=9180
autostart=true
bridge_path="C:/path/to/godot_mcp_bridge.py"
```

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `port` | `9180` | 本地服务端口；改完需重启编辑器或点面板“停止/启动” |
| `autostart` | `true` | 编辑器启动时自动开启服务 |
| `bridge_path` | 空 | 仅供面板“复制 MCP 客户端配置”使用，不影响运行 |

> 为什么默认不是 9080？部分游戏/音频软件（例如 Nahimic）会占用 9080，9180 更干净。

> 文档库默认从 bridge 同级的 `docs/` 读取；如果把 bridge 单独复制到别处，用 `--docs-dir "路径"` 或环境变量 `GODOT_MCP_DOCS_DIR` 指过去。

---

## 常见问题

**1. 面板显示“启动失败：端口被占用”**
换一个端口（面板里改 → 停止 → 启动），并在 MCP 配置里用 `--port` 同步。

**2. AI 客户端里能看到工具，但调用都失败**
说明 bridge 正常、Godot 没连上。检查：Godot 是否开着、插件是否启用、面板是否“运行中”、端口是否一致。可先运行 `python godot_mcp_bridge.py --test` 定位。

**3. AI 客户端里根本看不到工具**
- 检查配置 JSON 的路径是否正确、是否重启了客户端；
- 用 `python -c "import sys; print(sys.executable)"` 确认命令能跑；
- 某些客户端要求 `command` 写绝对路径。

**4. `capture_view` 报“视口图像为空”**
无头模式（`--headless`）没有渲染，无法截图；用正常带界面的编辑器即可。

**5. `exec_godot` 超时**
给 `timeout` 调大；跑游戏时建议必须带 `--quit-after N`，否则进程会一直跑直到超时被杀。

**6. 中文路径 / 中文项目名**
支持。bridge 与插件都按 UTF-8 处理路径与输出。

**7. 我项目里已经有 `addons/godot_mcp`（另一个 MCP 插件）**
可以共存：它默认 3000 端口，本插件用 9180、目录也不同。如果两个都启用，注意别在 AI 客户端里配错 bridge。

**8. 想关掉/卸载**
删除 `addons/godot_mcp_link`，并从 `project.godot` 的 `[editor_plugins]` 里去掉 `res://addons/godot_mcp_link/plugin.cfg`。

---

## 安全说明

- 服务只绑定 `127.0.0.1`，外网无法访问；但**本机任何程序**都能连。
- 工具具备写文件、删文件、启动子进程的能力，等价于给 AI 本机开发权限。请只在受信任的项目/环境中开启。
- 删除操作优先走系统回收站；`exec_godot` 禁止 `--editor`、`--path` 等会破坏当前会话的参数，并对超时进程强制结束。
- 建议给项目用 Git，AI 改完可以随时回滚。

---

## 本地链路协议（调试用）

想不用 MCP 直接调 Godot（比如写自动化脚本），可以走 TCP，一行一个 JSON：

请求：

```json
{"jsonrpc":"2.0","id":1,"tool":"godot_status","args":{}}
```

响应：

```json
{"jsonrpc":"2.0","id":1,"ok":true,"data":{...},"summary":"...","elapsed_ms":3}
```

内置控制工具：`ping`、`server_info`、`list_tools`。

---

## 已知限制

- 不提供 TileMap 笔刷、动画编辑器时间轴等"可视化编辑"级操作；这类需求建议用 `godot_call` / `godot_run_script` 调对应 API，或用 `write_file` 改资源文本。
- `run_project` 启动游戏后立即返回，游戏进程的实时 stdout 不在 MCP 通道里；运行中产生的报错可由 Logger 捕获，稍后用 `godot_get_errors` 读取，或改用 `exec_godot --headless`。
- `godot_run_script` 不支持 `await`（协程会被提前释放）；需要异步请拆成多次调用或写进项目脚本用 `run_project` 跑。
- `godot_run_script` / `godot_eval` 在编辑器主线程同步执行，死循环会卡住编辑器；代码请保持短小。
- `godot_api_audit` 校验"可发现、可解析、可调用入口存在"，不会逐个执行有副作用的 API（例如删除文件、退出编辑器）。
- 文档搜索索引离线可用；但未预缓存的官方文档正文需要联网，离线时 `godot_docs_read` 会返回 URL 和缓存提示。`docs/cache/` 已预缓存 20+ 个核心页面（GDScript、场景树、信号、输入、2D、物理、UI、导出等）。
- `create_script` 预检会临时注释 `class_name` 以避免和已有全局类冲突；行号保持不变，但脚本如果依赖自身 `class_name` 做类型引用，预检可能偏严。
- Godot 4.3 以下的 4.x 版本未逐一测试；如遇 API 差异欢迎反馈。

---

## 版本

- **v1.2.0**
- 新增开发文档库：`godot_docs_search` / `godot_docs_read`，内置 Godot 4.7 官方文档英文/中文搜索索引，正文按需联网并缓存。
- 新增 MCP Resources：插件 README、工具参考、中英文文档索引、正文 URI 模板。
- 工具总数 38 → 40。
- **v1.1.1**
- 新增 `godot_get_errors`，支持按字节偏移/Logger 序号增量读报错与警告。
- 所有工具响应自动附带本次调用新增的 `diagnostics`。
- `exec_godot` 非零退出码或 stderr 报错自动返回 `ok:false`，同时保留完整 stdout/stderr。
- `create_script` / `godot_run_script` / `godot_eval` 增加语法预检和运行时错误捕获，错误带具体行号。
- `Logger` 捕获 Godot 4.5+ 的 GDScript 运行时错误；4.3/4.4 自动回退文件日志。
- 工具总数 37 → 38。
- **v1.1.0**
- 新增通用 API 层 11 个工具：任意类/单例/方法/属性/信号/静态函数/编辑器接口/表达式/语句块，全部通过 MCP 暴露。
- 本机实测（Godot 4.7.2）：1500+ 个 ClassDB 类、912 个可实例化类、1.7 万+ 个自有方法、117 个静态方法、41 个全局单例（含 EditorInterface / EditorFileSystem），全部可达；`godot_api_audit` 深度校验通过。
- **v1.0.0**
- 首个版本：26 个场景/节点/脚本/运行工具，MCP 协议握手、离线提示、自动拉起编辑器、安装脚本幂等性。

---

## 开源协议

- 本项目代码采用 **MIT License**，见 [LICENSE](LICENSE)。
- `docs/godot/` 下的 Godot 官方文档搜索索引来自 [Godot Engine documentation](https://docs.godotengine.org/)，按 **CC BY 3.0** 使用，详见 [docs/godot/SOURCE.md](docs/godot/SOURCE.md)。
- `docs/cache/` 为按需缓存的官方文档正文，同样遵循 CC BY 3.0；再分发时请保留来源与署名。

欢迎提交 Issue 和 Pull Request，参与方式见 [CONTRIBUTING.md](CONTRIBUTING.md)。
