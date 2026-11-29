# Statusline Telemetry Bridge (`scripts/statusline/`)

Antigravity CLI 官方 `/statusline` 遥测桥接层，通过标准输入接收 CLI 推送的结构化 JSON 状态，不依赖任何视觉截图或 OCR，将配额与重置时间以纯文本 JSON 方式持久化供看门狗与生命周期钩子读取。

## 文件说明

| 文件 | 作用 |
| :--- | :--- |
| `quota-statusline.py` | 解析标准输入中的 `quota`、`context_window` 与 `model` 字段，原子落盘至 `logs/watchdogs/quota_status.json` 以及按会话隔离的 `logs/watchdogs/quota_<conversation_id>.json`，同时向标准输出打印精简状态栏文本。 |
| `quota-statusline.cmd` | Windows 入口包装脚本，按 `AGY_HARNESS_PYTHON`、`Config/harness.config` 与系统 `PATH` 自动解析 Python 解释器。 |

## 启用方式

在 `agy` 终端中执行一次官方命令即可启用：

```text
/statusline <仓库路径>/scripts/statusline/quota-statusline.cmd
```

即使不启用 `/statusline`，看门狗在触发 5 小时配额暂停后仍会自动回退至错误日志解析以及纯文本控制台缓冲区探测。
