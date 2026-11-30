# Auto-Compact Orchestration Layer (`scripts/compact/`)

自动压缩调度与执行层，负责压缩请求的生成、原子认领、按会话冷却、精确目标进程解析、空闲态注入 `/compact`，以及 `CHECKPOINT` 落盘后的自动续跑。

## 文件说明

| 文件 | 作用 |
| :--- | :--- |
| `request-compact.ps1` | 压缩请求下发入口。传入 `-ConversationId` 时默认写入按会话隔离的 `tmp/compact_requests/<conversation_id>.json`，从 `logs/watchdogs/` 自动解析归属 watchdog、目标 `target_pid` 与 `watched_log` 偏移；watchdog 在线时采用 `queue` 模式入队，离线时采用 `direct` 模式直接拉起 worker。 |
| `auto-compact-worker.ps1` | 压缩执行器。通过 `Move-Item` 原子认领请求文件防止双触发，按会话维度校验 `logs/auto_compact_state.json` 硬冷却，默认冷却时间为 120 秒。目标进程按 `-TargetProcessId`、请求 `target_pid`、`logs/watchdogs/` 注册表与进程命令行逐级解析；存在多个未映射 `agy` 进程时直接 fail-closed 中止，拒绝盲猜最新进程。注入 `/compact` 后会结合 `cli-*.log` 确认 CLI 是否接收输入，若因终端打开着 `/usage` 或 `/context` 等交互浮层导致按键被吞，自动发送 `Esc` 关闭浮层并重试注入。压缩完成后检查 `CHECKPOINT` 之后的会话活跃态：若后台任务唤醒等事件已使会话自动恢复，自动 EOF 续跑会主动跳过，避免向繁忙会话注入冗余提示词并滞留在输入框队列中；若需注入续跑提示词，则会结合 `cli-*.log` 与 `transcript.jsonl` 校验消息是否立即转发，检测到被 CLI 放入队列等待 `alt+m` 时自动发送原生 `Alt+M` 完成立即发送。 |

## 上下游关系

- 上游调用方：Agent `auto-compact` skill、`../watchdog/agy-watchdog.ps1`
- 下游调用方：`../injector/send-console-input.ps1`，统一经 `-TextBase64` 传递文本并支持 `-AltKey m` 立即冲刷队列消息
- 续跑与 `Alt+M` 回归测试：`powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/test-resume-altm.ps1`
