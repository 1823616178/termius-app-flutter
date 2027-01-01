# 终端内核审查与适配说明

## 审查范围

本次检查覆盖 Rust workspace 的终端链路和 Flutter 端调用链。

- `orbit-vt` 负责 Alacritty VT 解析、快照、选择、搜索、OSC 52/OSC 7、同步更新和帧调度。
- `orbit-local` 负责 Windows ConPTY、Unix PTY、本地 shell 探测和读写线程。
- `orbit-ssh` 负责 SSH 握手、主机密钥、认证、交互式 PTY、保活和窗口调整。
- `orbit-ffi` 负责会话注册、异步命令分发、二进制终端输入和 Dart 回调。
- Flutter `WorkbenchController`、`TerminalViewport`、本地 shell picker 和 HostSidebar 负责状态、渲染和入口。

## 已完成的修复和优化

### 统一终端适配器

新增 `orbit-core::terminal` 作为唯一适配器目录。当前内置适配器如下。

| ID | 类型 | 本地启动 | SSH 远程启动 |
| --- | --- | --- | --- |
| `tmux` | 多路复用器 | 支持 | 支持 |
| `codex` | Agent | 支持 | 支持 |
| `claude` | Agent | 支持 | 支持 |
| `aider` | Agent | 支持 | 支持 |
| `cursor-agent` | Agent | 支持 | 支持 |
| `gemini` | Agent | 支持 | 支持 |
| `opencode` | Agent | 支持 | 支持 |

本地 PTY 直接以 argv 启动，避免 shell 拼接。SSH 端先申请标准 `xterm-256color` PTY，再将白名单适配器命令写入 shell。tmux 会话名只允许字母、数字、点、下划线和短横线，并由会话 ID 生成稳定的默认名称。远程命令的每个参数都经过 POSIX 单引号转义。

FFI 新增了 `listTerminalAdapters`，`bootstrap` 也返回 `terminalAdapters`。本地适配器会进行 PATH 探测，未安装项显示为禁用状态。HostSidebar 的闪光图标可以直接打开远程适配器菜单，本地 shell 菜单可以打开本地 tmux/Agent。

### 输入边界

JSON `sendTerminalInput` 和二进制 `orbit_send_terminal_input` 现在共用 `MAX_INPUT_BYTES_PER_REQUEST`，单次最大 2 MiB。写入 PTY/SSH 的过程仍由每会话 1 MiB/s 预算控制，避免 Dart JSON 通道绕过二进制接口限制。

### PTY 稳定性

Unix PTY 读取遇到 `EINTR` 会重试，不再因宿主进程信号把健康会话误判成 EOF。

## 终端内核当前结构评价

- `HeadlessTerminal` 与 UI 解耦，隐藏页面仍持续解析输出，适合 tmux 和 Agent 长任务。
- `StreamPacer` 将 VT 回复与用户输入分离，DSR、DA1 等协议回复不会被大输入队列阻塞。
- `?2026` synchronized update、OSC 52、OSC 7、宽字符、组合字符、搜索快照和滚屏已有单元测试。
- 本地 PTY 和 SSH shell 都使用同一 VT 状态机、同一帧调度和同一剪贴板事件。
- 会话注册表有连接尝试编号和关闭墓碑，能抑制旧连接覆盖新连接。

## 仍需真实环境验证的项目

1. 当前开发机未安装所有 Agent CLI 和 tmux，因此只验证了适配器构造、白名单、转义、FFI 和编译路径。需要在 Linux/macOS、Windows、安装 tmux 的远端主机上分别验证创建、重连、断线恢复和窗口调整。
2. 不同 Agent CLI 的交互参数和登录提示会随版本变化。目录故意只启动其默认交互模式，没有自动添加跳过权限或危险执行参数。需要产品侧决定是否为每个 Agent 增加可配置参数。
3. 当前适配器选择属于一次会话启动参数，还没有写入 Host 配置。若需要“某主机默认使用 tmux/某 Agent”，应在 Host 模型增加可选的 `terminalAdapter` 和 `adapterSession` 字段，并加入同步协议迁移。
4. SSH Agent 认证和 AI Agent 终端是两个独立概念。前者继续使用系统 OpenSSH Agent/Pageant，后者是 PTY 内运行的 CLI，不应合并为同一认证状态。

## 推荐的后续优化

- 增加真实 tmux/Agent 的集成测试容器，覆盖输出、退出码、重连、`window-change` 和 UTF-8 输入。
- 将适配器启动失败原因映射为结构化事件，UI 可区分“命令未找到”“权限拒绝”和“Agent 自身退出”。
- 若要支持自定义 Agent，增加受限的参数数组字段，不接受任意 shell 脚本字符串。
- 对远程适配器增加版本探测的显式操作，不要在普通连接流程里执行带副作用的探测命令。
- 继续保持 `orbit-vt` 的快照 ABI 版本化。Flutter 的二进制快照解析不应依赖 Rust 内部结构布局。

## 验证结果

> 下列数字为某次本地验证的记录快照，会随测试增删变化；以 `cargo test --workspace --lib` 与 `flutter test` 的实际输出为准。

- `cargo test --workspace --lib`：全部通过，包含 26 个 `orbit-core`、3 个 `orbit-ffi`、4 个 `orbit-local`、18 个 `orbit-sftp`、18 个 `orbit-ssh`、13 个 `orbit-sync` 和 44 个 `orbit-vt` 测试。
- `flutter analyze`：通过，无问题。
- `flutter test`：通过，`206` 项完成、`1` 项按平台跳过。
