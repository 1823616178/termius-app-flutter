# Rust 终端状态机与 SSH/SFTP 网络内核设计

- **所属目录**：`docs/rust-flutter-architecture`
- **核心目标**：在 Rust 独立异步运行时内完成全部 SSH2 协议栈、SFTP 高吞吐流水线传输、无头 VT 终端状态解析与本地安全存储，使 UI 层退化为纯视图投影器（View Projector）。

---

## 1. 技术选型与 Crate 划分

### 1.1 关键依赖选型对比

| 领域 | 选定方案 | 放弃方案及原因 |
| --- | --- | --- |
| **异步运行时** | `tokio`（multi-thread） | 生态最完善，天然契合多路 SSH Socket、定时器保活与并发文件 I/O |
| **SSH2 协议栈** | `russh` + `russh-keys` | 放弃 `ssh2-rs`（底层绑定 C `libssh2` + OpenSSL，跨平台静态编译繁琐，且阻塞式/半异步包装在多通道并发 SFTP + Shell 时锁竞争严重）。`russh` 为纯 Rust 原生异步实现，原生支持在**同一条 SSH 连接上并发打开多个独立 Channel（Shell + SFTP）**且互不阻塞 |
| **SFTP 协议层** | `russh-sftp` | 直接运行在 `russh::ChannelStream` 之上，支持异步 Request ID 流水线（Pipelining）并发读写，轻松跑满高延迟大带宽链路 |
| **终端状态机（VT）** | `alacritty_terminal` + `vte` | Alacritty 官方提取的无头终端核心库，完整支持 xterm-256color、TrueColor、DEC `?2026` 同步输出、备用屏幕（Alt Screen）、鼠标上报协议、10,000 行环形回滚缓冲、正则搜索与选区提取，生产级成熟度最高 |
| **FFI 桥接** | `flutter_rust_bridge` (v2) | 自动生成零样板 Dart <-> Rust 异步绑定与 `StreamSink`，同进程内存直接交互，无本地 WebSocket/gRPC 端口暴露风险 |
| **本地数据库** | `rusqlite`（`bundled` SQLite） | 单文件零外部依赖，可直接兼容并迁移现有 `orbit.sqlite` 的主机与分组表结构 |
| **凭据安全存储** | Windows `windows-sys` (`CryptProtectData` DPAPI) / macOS Keychain / Linux `secret-service`（或统一封装 `keyring`） | 保持与现有项目一致的安全红线：密码密文仅在系统凭据保护可用时落盘，Linux 无 Keyring 时仅允许单次内存会话输入 |

### 1.2 Rust Workspace 目录结构

```text
rust/
├── Cargo.toml                  # Workspace 根配置
└── crates/
    ├── orbit-core/             # 领域模型、输入校验、SQLite 仓储、DPAPI/Keyring 凭据加密、OpenSSH known_hosts 解析
    ├── orbit-vt/               # 基于 alacritty_terminal 的无头终端封装、快照生成、搜索、选区文本提取
    ├── orbit-ssh/              # 基于 russh 的连接器、OpenSSH Agent 客户端、TOFU 验证器、Keepalive、通道多路复用
    ├── orbit-sftp/             # 基于 russh-sftp 的目录操作、流水线传输器、令牌桶限速、目录树展开与冲突处理
    └── orbit-ffi/              # flutter_rust_bridge 导出接口、会话注册表、脏帧通知节流器
```

---

## 2. 无头终端引擎设计（彻底解决后台积压与唤醒刷屏）

### 2.1 为什么不会再积压或刷屏？

在旧架构中，当窗口隐藏时停止向 `xterm.js` 喂数据，导致字节积压在队列中；唤醒时必须把中间产生的所有历史进度条、清屏指令重新跑一遍。

在新架构中，**每个 SSH Shell 会话对应 Rust 内部常驻的一个 `HeadlessTerminal` 实例**：

```mermaid
sequenceDiagram
  participant Remote as 远端 SSH Server
  participant Task as Rust SSH Reader Task
  participant Term as alacritty_terminal::Term (内存网格)
  participant Notifier as FrameDirtyNotifier
  participant UI as Flutter TerminalViewport

  Remote->>Task: SSH Channel Data (持续输出日志 / AI TUI 重绘)
  Task->>Term: processor.advance(&mut term, bytes)
  Note over Term: 无论窗口前台或最小化，实时更新内存字符网格与回滚缓冲

  alt 窗口在前台 且 当前标签页可见
    Term->>Notifier: 标记 dirty (generation++)
    Notifier-->>UI: 合并推送 FrameDirty(session_id, gen) [最高按帧率节流]
    UI->>Term: FFI 拉取 ViewportSnapshot (仅当前可见 40x120 单元格)
    UI->>UI: CustomPainter 绘制最新一帧
  else 窗口最小化到托盘 或 标签页未激活
    Term->>Notifier: 仅递增 generation，不向 Flutter 发送重绘通知
    Note over UI: 0 FFI 调用、0 Dart GC、0 GPU 绘制
  end

  UI->>Notifier: 用户点击托盘唤起窗口 (set_visible = true)
  UI->>Term: 立即拉取一次最新 ViewportSnapshot
  UI->>UI: 首帧直接画出最终结果（0 积压、0 历史刷屏）
```

### 2.2 极端洪泛流量下的 CPU 保护与自然反压

如果远端执行 `yes` 或 `cat /dev/urandom`（每秒数百 MB 输出）：
1. **分片让出调度**：`SSH Reader Task` 单次从 `russh` Channel 读取最多 `64 KiB` 数据送入 `vte::Processor::advance`，每处理满 `4ms` 调用一次 `tokio::task::yield_now().await`，确保同进程的 SFTP 传输或用户输入发送绝不饥饿。
2. **后台自适应步进**：当会话处于 `visible == false` 且连续每秒输入超过 `4 MiB`（极端无意义刷屏）时，Reader Task 自动在每处理 `128 KiB` 后休眠 `8ms`（限制后台单会话最高约 `16 MiB/s` 解析吞吐，CPU 占用封顶在单核 `< 3%`），超出的流量由 `russh` 的 **SSH2 Channel Window 窗口机制**自然通知远端 `sshd` 减速，既不撑爆本机内存，也不会像旧架构 1 MiB 静态缓冲那样把正常编译/AI Agent 任务憋死。
3. **DEC `?2026` 同步输出支持**：`alacritty_terminal` 原生识别 `\x1b[?2026h ... \x1b[?2026l` 同步帧边界。当远端 AI Agent（如 Claude Code / Codex）正在重绘半屏时，`Notifier` 会等待同步块结束（或超时 `100ms`）再触发 `FrameDirty`，彻底消除 TUI 撕裂闪烁。

### 2.3 零拷贝/扁平化视口快照结构（`ViewportSnapshot`）

Flutter **不保存完整 10,000 行历史文本**，每次只通过 FFI 读取当前视口（如 `120 列 × 40 行 = 4,800 个单元格`）的紧凑二进制缓冲区（约 `40–80 KB`），避免在 Dart 侧创建数千个小对象引发 GC 卡顿：

- **Header（固定 32 字节）**：
  - `generation: u64`（网格版本号，未变化时直接跳过绘制）
  - `cols: u16`, `rows: u16`
  - `display_offset: u32`（当前回滚偏移行数，用于渲染滚动条位置）
  - `total_lines: u32`（含历史回滚总行数）
  - `cursor_row: i16`, `cursor_col: i16`, `cursor_shape: u8`, `cursor_visible: u8`
  - `mode_flags: u16`（是否处于 Alt Screen、Bracketed Paste、App Cursor、Mouse Mode 等）
- **Cells 数组（紧凑定长记录 `16 Bytes × rows × cols`）**：
  - `codepoint: u32`（主字符 Unicode 码位；若含组合字符/Zero-Width Joiner 则指向附加短表索引）
  - `fg_rgba: u32`（已在 Rust 侧按当前终端配色方案和最小对比度计算完毕的最终前景色 RGBA）
  - `bg_rgba: u32`（最终背景色 RGBA，含选区反色/搜索高亮叠加态，UI 层无需重复算色！）
  - `flags: u16`（`BOLD | ITALIC | UNDERLINE | STRIKEOUT | WIDE_CHAR | WIDE_CHAR_SPACER | INVERSE | HYPERLINK`）
  - `reserved: u16`

> **优势**：将配色解析、最小对比度提亮（`minimumContrastRatio`）、选区范围判定、搜索匹配高亮全部在 Rust 生成快照时一次性算完，Flutter 端 `CustomPainter` 拿到快照后只需纯粹循环画背景色块与文字，极度轻量。

---

## 3. SSH 连接与多路复用网络层（`orbit-ssh`）

### 3.1 单 TCP 连接多路复用（Shell + SFTP 共享会话）

当用户在某个 SSH 终端标签页点击工具栏「打开 SFTP 抽屉」时：
- **不再重新建立第二条 TCP 连接或重复认证密码/Agent**；
- `SessionManager` 直接在当前已认证的 `russh::client::Handle` 上调用 `channel_open_session().await`，请求 `"sftp"` 子系统，秒开 SFTP 面板（耗时 `< 30ms`）。
- 若用户未打开终端、直接从 SFTP 抽屉选择某台主机建立「独立 SFTP 会话」，则创建仅运行 SFTP Channel 的 `SshConnection` 实例，复用完全相同的认证与 TOFU 流程。

### 3.2 认证链路与交互式回退

按顺序支持以下认证方式，与现有项目行为对齐：

1. **主机密钥校验（TOFU / `known_hosts`）**
   - 读写用户 `~/.ssh/known_hosts`（兼容标准 OpenSSH 格式及 Hash Hostname 格式）与本地数据库记录。
   - 状态分支：
     - 已匹配：直接放行；
     - 首次未知主机（Unknown）：挂起握手 `oneshot::channel`，向 Flutter 推送 `HostTrustChallenge`（展示地址、端口、算法如 `ssh-ed25519`、`SHA256:...` 指纹），用户点击「信任并继续」后落盘并恢复握手；
     - 密钥不匹配（Mismatch）：推送高危告警弹窗（展示旧指纹与新指纹对比），默认拒绝连接，防止中间人攻击。
2. **OpenSSH Agent 认证（`auth == 'agent'`）**
   - Windows：连接命名管道 `\\.\pipe\openssh-ssh-agent`；
   - Linux / macOS：读取环境变量 `SSH_AUTH_SOCK` 连接 Unix Domain Socket；
   - 若 Agent 不可用或服务器拒绝所有公钥，向 UI 返回 `reason: AuthFailed`，允许用户在弹窗中临时输入密码回退登录。
3. **密码与 `keyboard-interactive` 认证（`auth == 'password'`）**
   - 先尝试 `authenticate_password`；若服务端禁用 `password` 而启用 PAM `keyboard-interactive`（单条非回显密码提示），自动使用该密码完成一次 `authenticate_keyboard_interactive`（与现有 Electron 版逻辑一致）。
4. **连接保活（Keepalive）与超时保护**
   - 握手与认证总超时 `15s`；
   - 连接建立后开启 `TCP_NODELAY`，并根据主机配置的 `keepalive`（默认 `30s`，`0` 为关闭）发送 SSH keepalive 包，连续无响应时及时向 UI 报告断连状态，不假死。
5. **输入速率保护**
   - 保留 `MAX_INPUT_BYTES_PER_SEC = 1 MiB/s`（按 UTF-8 字节计数）及大文本粘贴 `16 KiB` 分片发送，防止异常粘贴撑爆远端 Shell。

---

## 4. SFTP 引擎设计（`orbit-sftp`）

完整保留并优化当前 `sftp-handler.ts` 的全部能力：

### 4.1 目录与元数据操作
- **路径规范化**：复用与 `src/shared/sftp.ts` 完全一致的 POSIX 路径归一化规则（支持 `~`、`~/`、`.`、`..` 折叠，拒绝空字符 `\0`）。
- **目录列表（`list_dir`）**：
  - 获取目录项名称、大小、`mtime`、`uid`、`gid`、`mode`、格式化权限串（如 `-rwxr-xr-x`）；
  - 对符号链接（`symlink`）并发限制批量执行 `stat` 解析 `target_kind`（指向目录还是文件）与 `readlink` 目标路径，使符号链接目录支持双击进入且排序归入目录组。
- **变更操作**：`mkdir`、`rename`、`chmod`（支持八进制与位掩码）、`delete`（文件 `remove_file` / 目录安全后序递归删除，**绝不跟随符号链接误删目标目录内容**，上限保护防无限环路）。

### 4.2 16 路流水线并发传输与精确限速
- **流水线吞吐优化**：
  - SFTP 协议若一问一答（Stop-and-Wait），在 `50ms` RTT 的跨国云服务器上单块 `32 KiB` 最高只能跑到 `640 KB/s`。
  - `orbit-sftp` 采用 `CHUNK_SIZE = 32 KiB`（或 `64 KiB`）× **`PIPELINE_CONCURRENCY = 16` 并发在途请求窗口**，在 `50ms` RTT 下单文件理论吞吐可达 `10–20 MB/s` 以上。
- **令牌桶限速器（`AsyncRateLimiter`）**：
  - 支持用户动态设置全局/任务级 `speed_limit_bps`；每次发送/接收分块前向异步令牌桶申请额度，取消信号（`CancellationToken`）可立即中断等待。
- **原子取消与残余清理**：
  - 每个传输任务绑定 `tokio_util::sync::CancellationToken`；
  - 下载任务先写入本地 `.orbit-part` 临时文件（或取消时自动 `remove_file` 未完成文件），杜绝留下半截损坏文件；
  - 上传任务取消时关闭远端句柄并尝试清理未完成的新建远端文件；
  - 文件名清洗（`sanitize_download_filename`）：自动过滤 Windows 保留名（`CON`, `PRN`, `NUL`, `COM1` 等）与非法字符（`<>:"/\|?*`）。
- **目录上传/下载预扫描与同名冲突决策**：
  - 上传本地文件夹时预先扫描生成 `UploadManifest`（目录列表 + 文件相对路径与大小 + 跳过的符号链接计数）；
  - 遇到目标已存在时，挂起当前项并请求 UI 决策（`Overwrite` / `Skip` / `AutoRename` 如 `file (1).tar.gz`），支持勾选「对后续冲突全部应用」。
- **进度事件节流**：
  - Rust 侧以滑动窗口计算实时 `speed_bps`，每个活动任务最多每 `80ms`（约 `12.5 Hz`）向 Flutter 推送一次 `SftpProgressEvent`，即使百兆高速传输也不会淹没 UI 线程。

---

## 5. 本地存储与旧库无损兼容（`orbit-core`）

为了方便你直接复用现有配置，SQLite 表结构针对 Phase 1 精简但兼容 `orbit.sqlite` 核心表：

```sql
CREATE TABLE IF NOT EXISTS hosts (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  address TEXT NOT NULL,
  port INTEGER NOT NULL DEFAULT 22,
  username TEXT NOT NULL,
  auth TEXT NOT NULL CHECK (auth IN ('password', 'agent')),
  keepalive INTEGER NOT NULL DEFAULT 30,
  group_name TEXT NOT NULL DEFAULT '',
  notes TEXT NOT NULL DEFAULT '',
  favorite INTEGER NOT NULL DEFAULT 0,
  secret_cipher BLOB,                 -- 系统 DPAPI / Keychain 加密后的密文
  last_used_at TEXT,
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS host_groups (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  color TEXT NOT NULL DEFAULT '#d4af63',
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS app_preferences (
  key TEXT PRIMARY KEY,
  value_json TEXT NOT NULL
);
```

- 提供一键导入工具：可直接读取旧版 `%APPDATA%\graphite-orbit\orbit.sqlite` 的主机、分组配置（Windows 同机下甚至可通过 DPAPI 直接解密迁移已保存的 SSH 密码）。

---

## 6. FFI 接口契约概览（`orbit-ffi`）

通过 `flutter_rust_bridge` 暴露给 Dart 的核心接口保持强类型与最小表面积：

```rust
// 1. 初始化与全局事件流订阅
pub async fn init_core(app_data_dir: String) -> Result<BootstrapSnapshot>;
pub fn subscribe_events(sink: StreamSink<CoreEvent>) -> Result<()>;

// 2. 主机、分组与 KnownHosts
pub async fn list_hosts() -> Result<Vec<HostDto>>;
pub async fn save_host(input: HostInputDto) -> Result<HostDto>;
pub async fn delete_host(id: String) -> Result<()>;
pub async fn list_known_hosts() -> Result<Vec<KnownHostEntryDto>>;
pub async fn remove_known_host(host_key: String) -> Result<()>;
pub async fn resolve_host_trust(session_id: String, accept: bool) -> Result<()>;

// 3. SSH 终端会话与无头视口快照
pub async fn open_ssh_session(req: OpenSshRequest) -> Result<SessionInfoDto>;
pub async fn send_terminal_input(session_id: String, data: Vec<u8>) -> Result<()>;
pub async fn resize_terminal(session_id: String, cols: u16, rows: u16) -> Result<()>;
pub fn set_terminal_visibility(session_id: String, visible: bool);
pub fn scroll_terminal(session_id: String, delta_lines: i32);
// 同步 FFI 调用（微秒级无异步调度开销），直接返回扁平字节快照供 CustomPainter 绘制
#[frb(sync)]
pub fn get_viewport_snapshot(session_id: String, last_generation: u64) -> Option<Vec<u8>>;
pub fn search_terminal(session_id: String, query: SearchQueryDto) -> SearchResultDto;
pub fn extract_selection_text(session_id: String, sel: SelectionRangeDto) -> String;
pub async fn close_session(session_id: String) -> Result<()>;

// 4. SFTP 会话（支持附着已有 SSH session_id 或独立新建）与传输控制
pub async fn open_sftp(source: SftpSourceDto) -> Result<String>; // 返回 sftp_session_id
pub async fn sftp_list(sftp_id: String, path: String) -> Result<SftpListResultDto>;
pub async fn sftp_mkdir(sftp_id: String, path: String) -> Result<()>;
pub async fn sftp_rename(sftp_id: String, old_path: String, new_path: String) -> Result<()>;
pub async fn sftp_chmod(sftp_id: String, path: String, mode: u32) -> Result<()>;
pub async fn sftp_delete(sftp_id: String, path: String, recursive: bool) -> Result<()>;
pub async fn sftp_enqueue_transfers(req: SftpBatchTransferRequest) -> Result<Vec<String>>;
pub async fn sftp_resolve_conflict(prompt_id: String, decision: ConflictDecisionDto) -> Result<()>;
pub fn sftp_cancel_transfer(transfer_id: String);
```
