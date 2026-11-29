# Watchdog Layer (`scripts/watchdog/`)

宿主机守护进程层，作为独立于 Antigravity hook Job Object 之外的常驻进程运行，负责非阻塞轮询压缩握手信号与日志侧 EOF 断流监控。

## 文件说明

| 文件 | 作用 |
| :--- | :--- |
| `agy-watchdog.ps1` | 400ms 非阻塞 `FileStream` 轮询循环。支持多标签页并发隔离：通过 `-ParentPid` 遍历进程快照自动绑定本标签页的 `agy.exe` 子进程 PID，并在 `logs/watchdogs/wd_<pid>.json` 发布独立心跳；通过认领感知过滤避免多个新标签页抢占同一份 `cli-*.log`；仅认领属于本会话的 `tmp/compact_requests/<conversation_id>.json` 或匹配的旧版 `tmp/compact_request.json`，并显式透传 `-TargetProcessId` 给压缩 worker。同时内置非运行时日志降噪过滤，跳过 `runner.go` 安全监控摘要、`input_loop.go` 用户输入文本、`cli_setting_manager.go` 权限配置以及普通信息级说明文本，仅对真实的流式 EOF 与执行层致命失败触发恢复。 |

## 核心状态与文件

- 多实例心跳注册表：`logs/watchdogs/wd_<pid>.json`，退出时自动清理
- 兼容心跳文件：`logs/watchdog.pid`
- 按会话压缩请求目录：`tmp/compact_requests/<conversation_id>.json`
- 按会话 EOF 信号目录：`tmp/eof_signals/<conversation_id>.json`
- 运行日志：`logs/agy_watchdog.log`
- Python 解释器解析：优先 `-PythonExe`，其次 `$env:AGY_HARNESS_PYTHON`，最后回退至 `PATH` 中的 `python` 或 `python3`

## 上下游关系

- 上游启动方：`../launcher/agy.ps1` 或手动后台启动
- 下游调用方：`../hooks/check-context.py`、`../compact/auto-compact-worker.ps1`、`../injector/send-console-input.ps1`
- 多标签页回归测试：`powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/test-multitab-watchdog.ps1`
