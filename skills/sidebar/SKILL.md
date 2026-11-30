---
name: sidebar
description: >-
  Launch, focus, restart, or stop the Antigravity CLI LaTeX, Mermaid, and image preview
  sidebar (<REPO_PATH>/scripts/sidebar/) directly from agy via /sidebar. Use whenever the
  user invokes /sidebar or asks to open, refresh, dock, or close the formula preview sidebar.
---

# Sidebar（`/sidebar` 快捷唤醒公式与图片侧边栏）

> **Setup note**: Replace `<REPO_PATH>` with your local AntigravityCLI-Harness path before copying this folder to `~/.gemini/config/skills/sidebar/`.

本 Skill 将仓库中的 `scripts/sidebar/` 侧边栏能力注册为 Antigravity CLI 原生斜杠命令 `/sidebar`，支持在任意对话中随时唤醒、重启或关闭右侧公式、Mermaid 与图片预览栏。

## 1. 支持的触发指令

- `/sidebar` 或 `/sidebar open`：唤醒并贴靠侧边栏到当前 Windows Terminal 右侧，自动切换到当前会话。若该终端已存在共享侧边栏，则直接复用并切换会话，不重复弹窗。
- `/sidebar restart`：先优雅关闭当前终端绑定的旧侧边栏，再以最新配置重新拉起。
- `/sidebar stop`：优雅关闭当前侧边栏与后台本地服务。

## 2. 执行步骤

`agy` 工具进程运行在非交互桌面会话中，直接在其子进程拉起 Edge 窗口会导致桌面句柄不可见或无法停靠。因此 `/sidebar` 通过交互桌面中的 `agy-watchdog.ps1` 代理执行，统一由 `<REPO_PATH>\scripts\sidebar\request-sidebar.ps1` 投递请求并等待回执。

### A. 打开或复用侧边栏（默认 `/sidebar`）

将 `<conversation_id>` 替换为当前会话 ID，运行：

```powershell
& '<REPO_PATH>\scripts\sidebar\request-sidebar.ps1' -Action open -ConversationId '<conversation_id>'
```

### B. 重启侧边栏（`/sidebar restart`）

将 `<conversation_id>` 替换为当前会话 ID，运行：

```powershell
& '<REPO_PATH>\scripts\sidebar\request-sidebar.ps1' -Action restart -ConversationId '<conversation_id>'
```

- 交互桌面中的 watchdog 会先通过 `/api/shutdown` 与 `WM_CLOSE` 彻底关闭旧侧边栏窗口与本地服务，保留原终端窗口句柄并重新拉起贴靠。
- 若返回 `watchdog_timeout_or_outdated`，提示用户重新进入一次 `agy` 或在 PowerShell 中直接执行 `agy-sidebar -Restart`。

### C. 关闭侧边栏（`/sidebar stop`）

```powershell
& '<REPO_PATH>\scripts\sidebar\request-sidebar.ps1' -Action stop -ConversationId '<conversation_id>'
```

## 3. 进一步细节

- 配置路径与默认宽度比例由 `<REPO_PATH>\Config\harness.config`（模板为 `harness.config.example`）统一管理。
- 架构与模块说明见 `<REPO_PATH>\scripts\sidebar\README.md`。
