# Console Input Injector Layer (`scripts/injector/`)

底层控制台输入注入层，封装 Windows Kernel32 控制台 API，实现不抢占窗口焦点、不依赖剪贴板的定向终端输入注入。

## 文件说明

| 文件 | 作用 |
| :--- | :--- |
| `send-console-input.ps1` | 调用 `FreeConsole`、`AttachConsole(pid)`、`CreateFileW("CONIN$")` 与 `WriteConsoleInputW` 向目标进程控制台写入 `KEY_EVENT_RECORD` 序列并附加回车。支持 `-TextBase64` 传递 UTF-8 Base64 文本，彻底规避 PowerShell 5.1 参数空格拆词与多语言字符转义问题；支持 `-AltKey` 发送原生 `LeftAlt+<Key>` 硬件键序列，兼容 `ReadConsoleInputW` 与 VT 输入模式，用于向处于队列状态的 `agy` 立即发送 `Alt+M`；支持 `-Escape` 发送 `Esc` 键关闭查询浮层。每次注入结果追加记录到 `logs/send_console_input.log`，失败时返回非零退出码。 |
| `read-console-screen.ps1` | 调用 `FreeConsole`、`AttachConsole(pid)`、`CreateFileW("CONOUT$")` 与 `ReadConsoleOutputCharacterW` 直接从目标进程控制台文本缓冲区读取 Unicode 文本内容，全程纯文本零视觉方案，不抢占窗口焦点，供看门狗在 `/usage` 或 `/context` 探测后提取配额重置时间。 |

## 常用参数

- `-ProcessId <int>`：目标控制台进程 PID，必填
- `-TextBase64 <string>` 或 `-Text <string>`：待注入文本，含空格或中文时推荐使用 `-TextBase64`
- `-EnterCount <int>`：尾部回车次数，默认 `1`
- `-CharDelayMs <int>`：字符间延迟毫秒数，默认 `0` 批量写入
- `-AltKey <char>`：可选的 `Alt+<Key>` 组合键，例如 `-AltKey m -EnterCount 0` 可单独触发 `Alt+M`
- `-AltDelayMs <int>`：前置文本或回车完成后等待发送组合键的毫秒数，默认 `150`

## 上下游关系

- 上游调用方：`../compact/auto-compact-worker.ps1`、`../watchdog/agy-watchdog.ps1`
- 无下游脚本依赖，属于纯 Win32 P/Invoke 原语层，可独立测试和复用
