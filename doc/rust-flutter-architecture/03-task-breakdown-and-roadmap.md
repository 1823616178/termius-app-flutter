# 实施路线图与分阶段任务规划（Task Breakdown）

- **所属目录**：`docs/rust-flutter-architecture`
- **范围约束**：Phase 1 聚焦 **SSH 终端 + SFTP 文件管理与传输 + 主机/密钥管理 + 桌面托盘壳**，不包含 3D 剑阵、本地 PTY、FTP/WebDAV/S3、RDP、端口转发与云同步。

---

## 1. 里程碑依赖关系图

```mermaid
flowchart LR
  M0["M0: 工程脚手架与 FFI 贯通"] --> M1["M1: 本地数据库与系统凭据库"]
  M0 --> M2["M2: Rust SSH 连接与无头 VT 引擎"]
  M1 --> M2
  M1 --> M3["M3: Flutter 工作台壳与主机管理 UI"]
  M2 --> M4["M4: Flutter 自绘终端视口与 IME 集成"]
  M3 --> M4
  M2 --> M5["M5: Rust 流水线 SFTP 与 Flutter 抽屉 UI"]
  M4 --> M5
  M5 --> M6["M6: 托盘/睡眠唤醒加固、旧库迁移与验收"]
```

---

## 2. 分阶段任务拆解清单

### M0：混合工程脚手架与构建链路（预计 2–3 天）

**目标**：建立独立子工程或新分支目录结构，打通 Flutter Desktop <-> `flutter_rust_bridge` v2 <-> Tokio Runtime 的编译、热重载与跨平台打包流水线。

- [ ] **T0.1 初始化仓库目录结构**
  - 建立 `app/`（Flutter 桌面工程，启用 Windows / Linux / macOS 平台）与 `rust/`（Cargo Workspace：含 `orbit-core`、`orbit-vt`、`orbit-ssh`、`orbit-sftp`、`orbit-ffi`）。
- [ ] **T0.2 集成 `flutter_rust_bridge` v2 代码生成**
  - 配置 `flutter_rust_bridge.yaml`，验证异步 `Future` 调用、同步 `#[frb(sync)]` 二进制切片读取与 `StreamSink<CoreEvent>` 事件流双向通信。
- [ ] **T0.3 结构化诊断日志模块**
  - 在 `orbit-core` 中实现轮转日志文件（`diagnostics.log`，对齐现有主进程日志能力），自动脱敏密码与密钥字段，捕获 Rust panic hook 防止未预期崩溃。
- [ ] **T0.4 CI 检查脚本**
  - 配置 `cargo clippy -- -D warnings`、`cargo test`、`flutter analyze`、`flutter test` 一键校验命令。

**里程碑交付物**：启动空白暗色窗口，点击测试按钮可调通 Rust Tokio 异步接口并实时接收流式计数事件。

---

### M1：本地数据存储、安全凭据与旧库兼容（预计 3–4 天）

**目标**：完成主机、分组、偏好设置与 `known_hosts` 的持久化，严格保障密码存储安全。

- [ ] **T1.1 SQLite 数据层（`orbit-core::db`）**
  - 使用 `rusqlite`（`bundled`）建立 `hosts`、`host_groups`、`app_preferences` 表与自动 Schema 迁移器。
  - 实现与 `src/shared/contracts.ts` 完全对齐的输入校验（主机名/IP 合法性、禁止包含 `@`/空格/控制字符、端口 `1–65535`、保活 `0–3600s`）。
- [ ] **T1.2 操作系统原生凭据加密适配（`orbit-core::vault`）**
  - Windows 调用 `CryptProtectData` / `CryptUnprotectData`（DPAPI）；macOS/Linux 对接系统 Keychain / Secret Service。
  - 编写无可用加密后端时的安全降级策略（禁止明文落盘，仅允许当次连接输入内存密码）。
- [ ] **T1.3 OpenSSH `known_hosts` 读写与指纹计算（`orbit-core::known_hosts`）**
  - 支持解析、查询、新增与删除 `~/.ssh/known_hosts` 条目（支持标准主机端口格式 `[host]:port` 及 Hash 条目识别，计算 `SHA256` Base64 指纹）。
- [ ] **T1.4 旧版 `orbit.sqlite` 导入器**
  - 编写一键检测与无损导入逻辑，读取现有 Electron 版用户目录下的主机与分组记录。

**里程碑验收标准**：单元测试覆盖全部 CRUD、非法输入拒绝、`known_hosts` 增删与加密加解密往返测试。

---

### M2：Rust 异步 SSH 网络层与无头 VT 终端状态机（预计 5–7 天）

**目标**：在纯 Rust 单元测试与集成测试下跑通完整 SSH 会话、连接复用以及「零积压无头终端」。

- [ ] **T2.1 `orbit-vt` 无头终端封装**
  - 封装 `alacritty_terminal::Term` + `vte::ansi::Processor`（默认 `10,000` 行回滚、`xterm-256color` + `COLORTERM=truecolor`）。
  - 实现终端主题色表映射、最小对比度自动提亮（`minimumContrastRatio`）与 `ViewportSnapshot` 定长二进制编码器。
  - 实现终端内搜索（大小写敏感/正则/全词匹配，输出匹配总数、当前索引与高亮范围）及选区文本提取（自动裁剪行尾多余空白、处理自动换行拼接）。
- [ ] **T2.2 `orbit-ssh` 客户端与多认证实现**
  - 基于 `russh` 实现连接超时（`15s`）、`TCP_NODELAY`、自定义间隔 Keepalive。
  - 实现 TOFU 主机密钥异步挂起校验机制（未知指纹询问、篡改指纹强拦截）。
  - 实现密码认证、`keyboard-interactive` 单提示自动应答，以及 OpenSSH Agent 认证（Windows `\\.\pipe\openssh-ssh-agent` 与 Unix `SSH_AUTH_SOCK`）。
- [ ] **T2.3 后台实时消化、DEC `?2026` 同步输出与脏帧节流器**
  - 实现 `SessionManager`：无论会话 `visible` 为 `true` 还是 `false`，SSH Reader 任务持续读取并推进 `Term` 状态；
  - 当 `visible == false` 时完全抑制 `FrameDirty` 事件通知（零 UI 唤醒），遇到 `> 4 MiB/s` 极端死循环输出时自动按自适应步进触发 SSH 窗口流控；
  - 当 `visible == true` 时按用户设定帧率上限（30 / 60 / 90 / 120 / 144 Hz）及 `?2026` 同步输出帧边界合并推送 `FrameDirty`。
- [ ] **T2.4 输入流控与分片写入**
  - 实现 `1 MiB/s` UTF-8 输入速率保护与大段粘贴 `16 KiB` 异步分片写入。

**里程碑验收标准**：启动本地内嵌测试 SSH Server（`russh::server`），在 `visible = false` 状态下连续灌入 `10 MiB` 随机 ANSI/CJK 文本流，验证远端流不被憋死、内存稳定在回滚上限内，切换 `visible = true` 后单次 `get_viewport_snapshot` 耗时 `< 0.5ms` 且内容精确等于末尾屏幕。

---

### M3：Flutter 桌面壳、Graphite Orbit 主题与主机管理页（预计 4–5 天）

**目标**：完成去除 3D 后的完整桌面应用骨架与主机/密钥/设置页面。

- [ ] **T3.1 主题系统与国际化（`OrbitTheme` & `i18n`）**
  - 落地黑金青玉标准暗色与高对比度双套 `ThemeExtension`、自定义滚动条、按钮、输入框与统一复选框/下拉选择器组件；接入 `zh-CN` / `en-US` 文案表。
- [ ] **T3.2 无边框窗口壳与布局容器**
  - 实现 36px 自定义 `TitleBar`（集成多标签页栏、新建标签按钮、最小化/最大化/关闭按钮）、左侧 `NavRail`（工作台 / 主机 / 密钥与分组 / 设置）、可折叠 `HostSidebar` 与底部 `StatusBar`。
- [ ] **T3.3 2D 轻量工作台欢迎页**
  - 实现 `user@host:port` 快速连接栏、最近连接列表、收藏主机网格与快捷键提示。
- [ ] **T3.4 主机编辑抽屉/弹窗、主机页与密钥分组页**
  - 实现主机新增/编辑表单（含密码保存/清除切换、Agent 模式切换、分组选择、保活配置）、TOFU 指纹确认弹窗、认证失败重试密码弹窗、分组配色管理与 `known_hosts` 列表管理页。

**里程碑交付物**：可完整管理主机、分组与 `known_hosts`，点击主机可发起真实 SSH 握手并弹出指纹确认框。

---

### M4：Flutter 高性能自绘终端视口与分屏工作台（预计 5–6 天）

**目标**：交付媲美原生终端的流畅输入、渲染、搜索与双分屏体验。

- [ ] **T4.1 `TerminalViewport` 自绘渲染器**
  - 实现 `ViewportSnapshot` 二进制解码与三遍 Canvas 绘制（合并背景色块、LRU 字形/连字缓存绘制、光标与装饰线绘制）。
  - 处理 DPI 缩放切换、`80ms` 防抖 Resize 与平滑/即时滚轮回滚浏览。
- [ ] **T4.2 键盘快捷键与中文 IME 精准定位**
  - 实现完整键盘映射（方向键、功能键 F1–F12、Alt 组合键、App Cursor 模式序列转换）。
  - 接入 `TextInputClient`，实现中英文输入法候选窗实时跟随终端光标坐标与内联预编辑展示。
- [ ] **T4.3 选区、安全粘贴、搜索栏与右键菜单**
  - 实现鼠标拖拽选区、双击选词、三击选行、选中即复制；
  - 实现多行粘贴预览确认弹窗与 Bracketed Paste 自动包裹；
  - 实现终端右上角浮动搜索条（上一个/下一个/大小写/正则/全词，实时显示 `m / n` 计数）与右键菜单（复制、粘贴、全选、清屏、重连、切换配色、打开 SFTP）。
- [ ] **T4.4 多标签页与双分屏容器**
  - 支持标签切换、拖拽排序、单标签水平/垂直双分屏、拖拽分隔条调整比例、一键取消分屏或拆分为独立标签页；非激活标签页自动调用 `set_terminal_visibility(id, false)`。

**里程碑验收标准**：运行 `vim`、`htop`、`tmux` 及高频刷新的 AI CLI 工具，文字无撕裂、CJK 双宽对齐无错位、中文输入候选框精确跟随光标，60/120fps 稳定满帧。

---

### M5：Rust 流水线 SFTP 引擎与 Flutter SFTP 抽屉（预计 5–6 天）

**目标**：在单条 SSH 连接上复用通道秒开 SFTP，提供高吞吐、可限速、可取消的文件管理能力。

- [ ] **T5.1 `orbit-sftp` 核心协议与目录操作**
  - 实现在已有 `SshSession` 上多路复用打开 SFTP 子系统，以及独立主机 SFTP 会话连接。
  - 实现 `home`、`list`（含并发符号链接目标类型解析）、`stat`、`mkdir`、`rename`、`chmod`、安全后序递归 `delete`。
- [ ] **T5.2 16 路流水线并发传输器与限速/冲突状态机**
  - 实现分块并发上传与下载（`32 KiB × 16`）、`AsyncRateLimiter` 令牌桶限速、目录递归扫描展开（跳过符号链接防环、Windows 下载文件名清洗）、同名冲突挂起与批量决策、`CancellationToken` 原子取消与残余半截文件自动清理、`80ms` 节流进度上报。
- [ ] **T5.3 Flutter `SftpDrawer` 与 `SftpTransferQueue` 组件**
  - 实现可调节宽度的右侧 SFTP 抽屉：会话选择器、面包屑/可编辑路径栏、搜索过滤、隐藏文件开关、列头排序、`SliverFixedExtentList`（46px 行高）虚拟滚动列表。
  - 接入 `desktop_drop` 支持从系统资源管理器直接拖入文件/文件夹上传，支持右键菜单与 `chmod` 九宫格/八进制联动弹窗，以及「将远端路径插入当前终端」快捷动作。
  - 实现底部传输队列抽屉与导航栏/工具栏活动传输角标。

**里程碑验收标准**：自动化测试覆盖多块二进制文件与 `0` 字节文件无损上传下载、限速精度校验、中途取消后无残留半截文件、符号链接安全跳过与 `10,000` 文件大目录流畅滚动。

---

### M6：系统托盘、睡眠唤醒防卡死加固与整体验收（预计 3–4 天）

**目标**：重点验证「最小化很久再唤起」及高负载后台场景的绝对稳定性，完成打包交付。

- [ ] **T6.1 系统托盘与关闭拦截策略**
  - 集成系统托盘图标、动态状态菜单（显示当前活动 SSH 会话数与 SFTP 传输状态、快速打开主机页/设置页/退出）。
  - 实现最小化到托盘、关闭按钮动作（退出 / 最小化到托盘 / 最小化到任务栏）及存在活动 SSH 会话或活动 SFTP 传输时的退出二次确认弹窗。
- [ ] **T6.2 Windows 睡眠唤醒与原生重绘守护**
  - 在 `windows/runner/flutter_window.cpp` 中挂载 `WM_POWERBROADCAST`、`WM_WTSSESSION_CHANGE` 与托盘恢复钩子，执行 `FlutterDesktopViewControllerForceRedraw` + `InvalidateRect` 强制唤醒 D3D11 交换链，并联动 Rust 侧连接存活即时探测。
- [ ] **T6.3 端到端压力验收与安装包构建**
  - 配置 Windows（MSIX / Inno Setup 或 NSIS 便携安装器）、Linux（AppImage / deb）构建脚本，输出最终体积、冷启动耗时与长时待机压测报告。

---

## 3. 核心验收指标（Definition of Done）

| 维度 | 目标指标 |
| --- | --- |
| **冷启动到可交互耗时** | `< 400 ms`（SSD 常规桌面环境） |
| **常驻内存占用** | 空载工作台 `< 70 MB`；开启 5 个活动 SSH 会话（各 10,000 行回滚）+ SFTP 面板 `< 130 MB` |
| **后台最小化 CPU / GPU 占用** | 空闲连接后台 CPU `0%`、GPU `0%`；后台跑满速编译日志时单会话 CPU `< 3%`、GPU `0%` |
| **长时间后台唤醒体验** | 后台持续输出 `50 MiB` 日志或经历系统睡眠/锁屏数小时后点击托盘唤起：**首帧恢复 `< 16 ms`，无界面冻帧、无历史文字集中补刷、标题栏与按钮 100% 立即可点** |
| **SFTP 传输性能** | 局域网/低延迟环境跑满千兆链路；`50ms` RTT 跨地域环境单文件流水线吞吐显著优于传统串行 SFTP |

---

## 4. 关键技术风险与预案

1. **Flutter 桌面端复杂字体回退与等宽对齐偏差**
   - **风险**：不同系统的中文字体字宽并非严格等于西文等宽字体的 2 倍，直接整行混排会导致表格框线（如 `tmux` / `htop` / `btop`）错位。
   - **预案**：`TerminalViewport` 严格采用**基于单元格网格定位（Cell-Grid Positioning）**而非整行自由排版——每个字符（西文 1 格、CJK 宽字符 2 格）严格锚定在 `col * cellWidth` 像素起点绘制，从原理上杜绝任何字体宽度误差累积导致的框线错位。
2. **Windows 原生无边框窗口与输入法/多显示器 DPI 缩放冲突**
   - **风险**：多显示器不同缩放比（如主屏 150%、副屏 100%）拖动窗口时可能出现模糊或边缘命中区偏移。
   - **预案**：启用 Per-Monitor DPI Awareness v2，在 `WM_DPICHANGED` 与 Flutter `didChangeMetrics` 中同步重算终端 `cellWidth`/`cellHeight` 并刷新字形缓存。
3. **部分老旧服务器 SSH 算法兼容性**
   - **风险**：极少数内网老旧设备仍仅开启旧版 `ssh-rsa`（SHA-1）或特定 KEX 算法。
   - **预案**：默认启用现代安全加密套件（`chacha20-poly1305`、`aes256-gcm`、`curve25519-sha256`、`ssh-ed25519`、`rsa-sha2-256/512`），在主机高级选项中预留「兼容旧版算法」开关按需为单台老设备放宽 `russh::client::Config`。
