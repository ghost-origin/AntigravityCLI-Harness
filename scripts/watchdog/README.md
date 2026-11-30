# Watchdog Layer (`scripts/watchdog/`)

宿主机守护进程层，作为独立于 Antigravity hook Job Object 之外的常驻进程运行，负责非阻塞轮询压缩握手信号与日志侧 EOF 断流监控。

## 文件说明

| 文件 | 作用 |
| :--- | :--- |
| `agy-watchdog.ps1` | 400ms 非阻塞 `FileStream` 轮询循环。支持多标签页并发隔离：通过 `-ParentPid` 遍历进程快照自动绑定本标签页的 `agy.exe` 子进程 PID，并在 `logs/watchdogs/wd_<pid>.json` 发布独立心跳；通过认领感知过滤避免多个新标签页抢占同一份 `cli-*.log`；仅认领属于本会话的 `tmp/compact_requests/<conversation_id>.json` 或匹配的旧版 `tmp/compact_request.json`，并显式透传 `-TargetProcessId` 给压缩 worker。内置非运行时日志降噪过滤，跳过 `runner.go` 安全监控摘要、`input_loop.go` 用户输入文本、`cli_setting_manager.go` 权限配置以及普通信息级说明文本。支持 5 小时配额暂停自动续跑：检测到未完成任务触发限额暂停或收到 `Stop` 钩子写入的 `tmp/quota_timers/<conversation_id>.json` 后，按错误文本、`logs/watchdogs/quota_status.json` 与 `/usage`、`/context` 纯文本控制台缓冲区探测三层链路获取重置时间，按重置时间加 2 分钟非阻塞定时，到期后自动注入 `continue the current work` 并在入队时自动触发 `Alt+M` 立即发送；期间若出现手动用户输入或 `TASK_DONE` 则自动取消定时。 |
| `quota-resume-helpers.ps1` | 配额暂停续跑模块，提供限额错误判定、多格式纯文本重置时间解析、`/statusline` JSON 缓存读取、`CONIN$`/`CONOUT$` 文本缓冲区探测以及带 `Alt+M` 队列冲刷的续跑投递能力。 |

## 核心状态与文件

- 多实例心跳注册表：`logs/watchdogs/wd_<pid>.json`，退出时自动清理
- 兼容心跳文件：`logs/watchdog.pid`
- 按会话压缩请求目录：`tmp/compact_requests/<conversation_id>.json`
- 按会话 EOF 信号目录：`tmp/eof_signals/<conversation_id>.json`
- 按会话 5 小时配额续跑定时器目录：`tmp/quota_timers/<conversation_id>.json`
- 运行日志：`logs/agy_watchdog.log`
- Python 解释器解析：优先 `-PythonExe`，其次 `$env:AGY_HARNESS_PYTHON`，最后回退至 `PATH` 中的 `python` 或 `python3`

## 上下游关系

- 上游启动方：`../launcher/agy.ps1` 或手动后台启动
- 下游调用方：`../hooks/check-context.py`、`../compact/auto-compact-worker.ps1`、`../injector/send-console-input.ps1`、`../injector/read-console-screen.ps1`
- 回归测试：`powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/test-multitab-watchdog.ps1` 与 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/test-quota-resume-e2e.ps1`
