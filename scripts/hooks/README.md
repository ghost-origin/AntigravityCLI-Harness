# Lifecycle Hooks & Context Layer (`scripts/hooks/`)

原生生命周期钩子与上下文度量层，直接挂接 Antigravity 的 `~/.gemini/config/hooks.json`，不依赖控制台注入，同时适用于 CLI、Antigravity Desktop 与 ACP 运行时。

## 文件说明

| 文件 | 作用 |
| :--- | :--- |
| `check-context.py` | 只读解析 `transcript.jsonl` 与按会话隔离的 `tmp/eof_signals/<conversation_id>.json`，统计 API prompt token 并在遇到 `CHECKPOINT` 时重置。通过 Win32 进程快照定位当前祖先 `agy.exe` PID，并结合 `logs/watchdogs/` 注册表精准校验当前会话的 watchdog 存活状态与按会话冷却时间。 |
| `auto-compact-hook.py` | `PreInvocation` 与 `Stop` 钩子入口。每次触发时持久化 `logs/watchdogs/conv_<conversation_id>.json` 建立会话到 `agy_pid` 的内核级绑定。上下文低于 `400k` 时静默，处于 `400k` 至 `450k` 区间时执行里程碑提醒，达到或超过 `450k` 时强提醒并在 `Stop` 单次拉回。EOF 发生时按 `150k` 分界执行仅拆分规划或先压缩再拆分规划。当长程任务因 5 小时配额耗尽在 `Stop` 触发 `ERROR` 暂停时，自动解析错误文本或读取 `/statusline` 缓存的配额重置时间，按重置时间加 2 分钟写入按会话隔离的 `tmp/quota_timers/<conversation_id>.json`，若暂缺重置时间则标记为 `pending_probe` 交由看门狗通过纯文本控制台探测补齐。所有请求清理、EOF 信号消费、配额定时与 `dispatch_ready` 盖章均严格按 `conversation_id` 隔离，禁止跨标签页干扰。 |

## 关键环境变量

- `AUTO_COMPACT_WARN_TOKENS`：默认 `400000`，可在 `Config/harness.config` 的 `[thresholds]` 覆盖
- `AUTO_COMPACT_TRIGGER_TOKENS`：默认 `450000`
- `AUTO_COMPACT_EOF_TOKENS`：默认 `150000`
- `AUTO_COMPACT_COOLDOWN_SECONDS`：默认 `180`
- `GEMINI_HARNESS_ROOT`：默认自动推导为仓库根目录

## 上下游关系

- 上游调用方：Antigravity 原生 `hooks.json`、`../watchdog/agy-watchdog.ps1`
- 下游握手：通过 `tmp/compact_requests/<conversation_id>.json` 盖章 `dispatch_ready: true` 与 `target_pid` 交由 `../watchdog/` 派发压缩，同时向后兼容带 `conversation_id` 的旧版 `tmp/compact_request.json`
- 多标签页回归测试：`python -B tests/test-multitab-hooks.py`
