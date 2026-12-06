# Godot MCP Link —— 一键安装脚本（Windows PowerShell 5.1+ / 7+）
#
# 用法：
#   .\install.ps1 -ProjectDir "D:\MyGame"
#   .\install.ps1 -ProjectDir "D:\MyGame" -Port 9180
#   .\install.ps1 -ProjectDir "D:\MyGame" -NoEnable      # 只复制文件，不自动启用
#
# 做的事情：
#   1. 把 addons\godot_mcp_link 复制到项目的 addons 目录
#   2. 在 project.godot 的 [editor_plugins] 里启用插件（保留原有插件）
#   3. 把 bridge 的绝对路径写进 project.godot，方便面板一键复制 MCP 配置

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectDir,

    [string]$AddonSource = "",

    [string]$BridgePath = "",

    [int]$Port = 9180,

    [switch]$NoEnable
)

$ErrorActionPreference = "Stop"

function Write-Step([string]$Text) { Write-Host "==> $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host "[OK] $Text" -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host "[!] $Text" -ForegroundColor Yellow }

# ---------------------------------------------------------------- 参数校验 --
$ProjectDir = (Resolve-Path -LiteralPath $ProjectDir).Path.TrimEnd('\', '/')
$projectFile = Join-Path $ProjectDir "project.godot"
if (-not (Test-Path -LiteralPath $projectFile)) {
    throw "目标目录不是 Godot 项目（找不到 project.godot）：$ProjectDir"
}
if ([string]::IsNullOrWhiteSpace($AddonSource)) {
    $AddonSource = Join-Path $PSScriptRoot "addons\godot_mcp_link"
}
if (-not (Test-Path -LiteralPath $AddonSource)) {
    throw "找不到插件源目录：$AddonSource"
}
if ([string]::IsNullOrWhiteSpace($BridgePath)) {
    $BridgePath = Join-Path $PSScriptRoot "bridge\godot_mcp_bridge.py"
}
$BridgePath = [System.IO.Path]::GetFullPath($BridgePath)
if (-not (Test-Path -LiteralPath $BridgePath)) {
    Write-Warn2 "找不到 bridge 脚本：$BridgePath（仍会继续安装插件）"
}

# ------------------------------------------------------------------ 复制 --
Write-Step "复制插件到 $ProjectDir\addons\godot_mcp_link"
$addonsDir = Join-Path $ProjectDir "addons"
if (-not (Test-Path -LiteralPath $addonsDir)) {
    New-Item -ItemType Directory -Path $addonsDir | Out-Null
}
$targetAddon = Join-Path $addonsDir "godot_mcp_link"
if (Test-Path -LiteralPath $targetAddon) {
    Write-Warn2 "目标已存在，将覆盖旧文件（不会动其他插件）"
    Copy-Item -Path (Join-Path $AddonSource "*") -Destination $targetAddon -Recurse -Force
} else {
    Copy-Item -LiteralPath $AddonSource -Destination $targetAddon -Recurse -Force
}
Write-Ok "插件文件已就位"

# ------------------------------------------------------- 修改 project.godot --
$lines = New-Object System.Collections.Generic.List[string]
$lines.AddRange([System.IO.File]::ReadAllLines($projectFile))

function Find-SectionStart([System.Collections.Generic.List[string]]$Lines, [string]$Name) {
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i].Trim() -eq $Name) { return $i }
    }
    return -1
}

function Find-SectionEnd([System.Collections.Generic.List[string]]$Lines, [int]$Start) {
    for ($i = $Start + 1; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i].TrimStart().StartsWith("[")) { return $i }
    }
    return $Lines.Count
}

$entry = "res://addons/godot_mcp_link/plugin.cfg"

if (-not $NoEnable) {
    Write-Step "在 project.godot 中启用插件"
    $sectionStart = Find-SectionStart $lines "[editor_plugins]"
    if ($sectionStart -lt 0) {
        if ($lines.Count -gt 0 -and $lines[$lines.Count - 1].Trim() -ne "") { $lines.Add("") }
        $lines.Add("[editor_plugins]")
        $lines.Add("")
        $lines.Add("enabled=PackedStringArray(`"$entry`")")
        Write-Ok "已新增 [editor_plugins] 并启用"
    } else {
        $sectionEnd = Find-SectionEnd $lines $sectionStart
        $enabledIndex = -1
        for ($i = $sectionStart + 1; $i -lt $sectionEnd; $i++) {
            if ($lines[$i] -match '^\s*enabled\s*=\s*PackedStringArray\((.*)\)\s*$') {
                $enabledIndex = $i
                break
            }
        }
        if ($enabledIndex -ge 0) {
            $inner = $Matches[1]
            if ($inner.IndexOf($entry, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                $items = @()
                foreach ($piece in ($inner -split ",")) {
                    $clean = $piece.Trim().Trim('"').Trim()
                    if ($clean -ne "") { $items += "`"$clean`"" }
                }
                $items += "`"$entry`""
                $lines[$enabledIndex] = "enabled=PackedStringArray(" + ($items -join ", ") + ")"
                Write-Ok "已把插件加入现有 [editor_plugins] 列表"
            } else {
                Write-Ok "插件已在启用列表中"
            }
        } else {
            $lines.Insert($sectionStart + 1, "enabled=PackedStringArray(`"$entry`")")
            Write-Ok "已在 [editor_plugins] 中写入 enabled"
        }
    }
} else {
    Write-Warn2 "按 -NoEnable 要求跳过启用步骤，请在 项目设置 → 插件 中手动启用"
}

# --------------------------------------------- 写入 bridge 路径（便于复制配置） --
if (Test-Path -LiteralPath $BridgePath) {
    Write-Step "记录 bridge 路径到 project.godot"
    $slashBridge = $BridgePath.Replace('\', '/')
    $sectionStart = Find-SectionStart $lines "[godot_mcp_link]"
    if ($sectionStart -lt 0) {
        if ($lines.Count -gt 0 -and $lines[$lines.Count - 1].Trim() -ne "") { $lines.Add("") }
        $lines.Add("[godot_mcp_link]")
        $lines.Add("")
        $lines.Add("bridge_path=`"$slashBridge`"")
        $lines.Add("port=$Port")
        Write-Ok "已写入 [godot_mcp_link] 配置"
    } else {
        $sectionEnd = Find-SectionEnd $lines $sectionStart
        $hasBridge = $false
        for ($i = $sectionStart + 1; $i -lt $sectionEnd; $i++) {
            if ($lines[$i] -match '^\s*bridge_path\s*=') {
                $lines[$i] = "bridge_path=`"$slashBridge`""
                $hasBridge = $true
            }
        }
        if (-not $hasBridge) { $lines.Insert($sectionStart + 1, "bridge_path=`"$slashBridge`"") }
        Write-Ok "已更新 bridge 路径"
    }
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllLines($projectFile, $lines, $utf8NoBom)
Write-Ok "project.godot 已保存"

# ------------------------------------------------------------------ 总结 --
Write-Host ""
Write-Host "安装完成。" -ForegroundColor Green
Write-Host "下一步：" -ForegroundColor Cyan
Write-Host "  1. 用 Godot 4.x 打开项目：$ProjectDir"
Write-Host "  2. 右上角（默认右侧停靠栏）应出现 “Godot MCP Link”，显示 ● 运行中 127.0.0.1:$Port"
Write-Host "  3. 在 AI 客户端里配置 MCP 服务（stdio）："
Write-Host ""
$config = [ordered]@{
    mcpServers = [ordered]@{
        godot = [ordered]@{
            command = "python"
            args    = @($BridgePath.Replace('\', '/'), "--port", "$Port")
        }
    }
}
Write-Host ($config | ConvertTo-Json -Depth 5)
Write-Host ""
Write-Host "提示：如果 AI 客户端里 Godot 没开，可给 args 追加 `"--auto-launch`"、`"--project`"、`"--godot`" 三个参数实现自动拉起编辑器。" -ForegroundColor DarkGray
