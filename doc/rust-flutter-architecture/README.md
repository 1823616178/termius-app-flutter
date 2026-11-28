# Graphite Orbit 下一代架构设计（Rust 内核 + Flutter 桌面 UI）

- **创建日期**：2026-11-24
- **文档状态**：架构设计与任务规划（Phase 1：聚焦 SSH + SFTP）
- **定位**：以 **Rust 异步网络与无头终端状态机 + Flutter 桌面原生渲染** 替代当前 Electron 多进程架构，从根源消除「长时间最小化唤醒卡死」与「后台终端输出积压刷屏」两类核心痛点，同时延续 Graphite Orbit 的黑金青玉视觉风格与交互布局。

---

## 1. 背景与核心重构动机

在现有 Electron（Chromium + Node.js + Vue 3 + Three.js + xterm.js）架构下，桌面端长期运行暴露出两类结构性瓶颈：

1. **Chromium 多进程生命周期与合成器耦合过重**
   - 浏览器引擎针对网页标签页设计的后台节流（Page Freeze / EcoQoS）、遮挡检测（`CalculateNativeWinOcclusion`）以及 `DelegatedFrameHost` 帧表面驱逐，在 Windows 无边框窗口长时间隐藏至托盘或经历系统现代待机（Modern Standby / S0ix）后，极易引发合成器停摆、`requestAnimationFrame` 死锁与命中测试失效。
2. **终端状态机（VT 解析）与前端视图绘制紧耦合**
   - `xterm.js` 运行在渲染进程主线程，若后台停止推送会导致输出积压在缓冲区、满高水位后反压憋停远端构建或 AI Agent 进程，并在唤醒瞬间集中回放刷屏；若在渲染进程持续解析，又仍受制于浏览器主线程与 DOM/Canvas 生命周期。
3. **重度 3D WebGL 舞台带来额外显存与驱动恢复负担**
   - 欢迎页剑阵与多目标后处理长期占用 WebGL2 上下文与显存，双显卡机型在睡眠唤醒后上下文重建链条复杂。

切换到 **Rust + Flutter** 单进程原生架构后：
- **终端状态机下沉至 Rust 后台任务**：SSH 字节流在 Rust 侧实时喂入无头 VT 终端网格（`alacritty_terminal`），窗口最小化或切走标签页时**只更新内存字符网格、零 UI 绘制、零字节积压、零反压憋停**；窗口唤起时 Flutter 仅拉取当前一屏快照绘制一帧（`< 2ms`）。
- **单进程原生渲染**：无浏览器多进程 IPC 与页面冻结机制，配合精简的 Win32 托盘与电源唤醒重绘守护，常驻内存可从数百 MB 降至约 `60–110 MB`。

---

## 2. 现阶段功能范围界定（Phase 1 MVP）

按当前规划，第一阶段**只保留核心高频的 SSH 与 SFTP 能力**，砍掉所有 3D WebGL 视觉舞台与低频重资产模块，保持代码库极度精炼。

### 2.1 保留并完整对标的功能（In Scope）

| 模块 | 具体保留能力 |
| --- | --- |
| **主机与分组管理** | 主机增删改查、分组与配色、收藏置顶、最近连接排序、搜索过滤、备注、保活间隔配置 |
| **认证与主机信任** | 密码认证（支持保存至系统安全凭据库或每次询问）、OpenSSH Agent（Windows 命名管道与 Unix Socket）、私钥文件导入预留、TOFU 首次连接指纹确认与主机密钥变更拦截、`known_hosts` 查看与移除 |
| **SSH 终端工作台** | 多标签页、单标签双分屏（水平/垂直可拖拽比例）、24-bit TrueColor / 256 色、同步输出（DEC `?2026`）、CJK 宽字符与编程连字、10,000 行回滚缓冲、终端内搜索（大小写/正则/全词）、选区自动复制、多行粘贴安全确认弹窗、右键快捷菜单、终端配色切换 |
| **SFTP 文件管理与传输** | **随终端侧边抽屉**（复用当前 SSH 连接多路通道）+ **独立 SFTP 会话连接**；面包屑与路径直达、大目录虚拟滚动列表、显示隐藏文件、按名称/大小/修改时间排序与过滤；新建目录、重命名、递归删除、`chmod` 九宫格/八进制权限修改；拖拽上传、目录递归扫描展开（安全跳过符号链接、Windows 非法文件名清洗）、流水线分块并发上传/下载、限速（Token Bucket）、同名冲突策略（覆盖/跳过/自动重命名/全部应用）、底部传输队列抽屉（实时速率/进度/取消） |
| **桌面壳与基础设置** | 无边框自定义标题栏、左侧导航栏（NavRail）、可折叠主机侧栏、底部状态栏、Windows/Linux/macOS 系统托盘（最小化到托盘/关闭行为配置）、中英双语（`zh-CN` / `en-US`）、暗色黑金青玉主题与高对比度模式 |

### 2.2 现阶段明确移除/暂缓的功能（Out of Scope）

| 移除/暂缓模块 | 处理方式 |
| --- | --- |
| **3D 剑阵与动效系统** | **彻底移除** `Three.js`、首页轩辕剑/仙灵 24 剑阵（`OrbitStage3D` / `XianlingStage3D`）、边框飞剑与 GPU 帧率跑分降级逻辑；首页改用轻量纯 2D 矢量快速连接面板 |
| **本地终端（Local PTY）** | 现阶段不接入 `ConPTY` / 本地 PowerShell / WSL，专注远端 SSH 体验（Rust 侧保留 `SessionBackend` trait 以便后续按需扩展） |
| **多协议网盘（FTP / WebDAV / S3）** | 移除独立多协议文件页，文件能力聚焦于 SSH 原生 SFTP |
| **远程桌面（RDP）** | 移除 `@devolutions/iron-remote-desktop` 相关逻辑 |
| **端口转发（Tunnels）** | 暂不实现图形化端口转发管理（`russh` 底层天然支持 `direct-tcpip`，留作 Phase 2 扩展点） |
| **云端端到端同步（Cloud Sync）与自动更新** | Phase 1 纯本地 SQLite + 系统凭据库存储，暂缓 Argon2id 云同步与内置安装器更新 |

---

## 3. 总体架构全景图

```mermaid
flowchart TB
  subgraph Flutter["Flutter Desktop UI 层 (Dart / Impeller & Skia)"]
    Shell["无边框窗口壳 + TitleBar + NavRail + 系统托盘"]
    HostUI["主机侧栏 / 主机管理页 / KnownHosts 页 / 设置页"]
    Workspace["多标签 & 双分屏工作台"]
    TermView["自绘终端视口 (CustomPainter + 字形缓存 + IME 浮层)"]
    SftpUI["SFTP 侧边抽屉 (虚拟列表 + 权限弹窗 + 拖拽上传 + 传输队列)"]
  end

  subgraph Bridge["FFI 桥接层 (flutter_rust_bridge v2 · 同进程零 IPC 序列化损耗)"]
    CmdAPI["异步控制调用 (connect / input / resize / sftp ops)"]
    SnapFFI["只读视口快照拉取 (ViewportSnapshot: 可见行网格 + 光标 + 选区)"]
    EventStream["节流事件流 (会话状态 / TOFU 指纹确认 / 帧脏标记 / SFTP 进度)"]
  end

  subgraph RustCore["Rust 核心引擎层 (Tokio Async Runtime)"]
    SessionMgr["SessionManager (会话生命周期 / SSH 连接复用池)"]
    SshEngine["orbit-ssh (russh: SSH2 握手 / Keepalive / OpenSSH Agent / 多通道复用)"]
    VtEngine["orbit-vt (alacritty_terminal + vte: 无头后台实时消化 / 搜索 / 选区)"]
    SftpEngine["orbit-sftp (russh-sftp: 16 路流水线读写 / 令牌桶限速 / 冲突处理)"]
    Storage["orbit-core (rusqlite 本地库 + 系统 DPAPI/Keychain/libsecret 凭据库)"]
  end

  Shell --> CmdAPI
  HostUI --> CmdAPI
  Workspace --> CmdAPI
  TermView <-->|"VSync 驱动按需拉取当前屏"| SnapFFI
  EventStream -->|"仅可见时触发重绘通知"| TermView
  EventStream -->|"10~15Hz 节流进度"| SftpUI
  SftpUI --> CmdAPI

  CmdAPI --> SessionMgr
  SnapFFI --> VtEngine
  SessionMgr --> SshEngine
  SessionMgr --> Storage
  SshEngine -->|"Channel 1: PTY Shell 字节流"| VtEngine
  SshEngine -->|"Channel 2: SFTP 子系统"| SftpEngine
  VtEngine --> EventStream
  SftpEngine --> EventStream
```

---

## 4. 文档目录导航

本目录下的文档按「内核设计 → UI 适配 → 实施计划 → 性能优化验收」拆分为四份专项文档：

1. **[01-rust-terminal-and-network-design.md](./01-rust-terminal-and-network-design.md)**
   - Rust Crate 模块划分、无头 VT 状态机（彻底解决后台积压与唤醒刷屏）、`russh` SSH/SFTP 单连接多路复用、流水线 SFTP 传输引擎、SQLite 与系统凭据库迁移兼容方案、FFI 接口契约。
2. **[02-flutter-ui-adaptation-design.md](./02-flutter-ui-adaptation-design.md)**
   - Graphite Orbit 视觉 Token 精确映射、去 3D 化的工作台与欢迎页布局、Flutter 高帧率自绘终端组件（CJK 宽字符、连字、IME 中文输入法光标跟随、选区与搜索）、SFTP 抽屉交互、Windows 无边框窗口托盘与休眠唤醒防卡死原生适配。
3. **[03-task-breakdown-and-roadmap.md](./03-task-breakdown-and-roadmap.md)**
   - 从 M0 脚手架到 M5 稳定性验收的分阶段任务清单、模块依赖关系、关键性能与稳定性验收指标、风险预案。
4. **[04-terminal-gpu-rendering-optimization.md](./04-terminal-gpu-rendering-optimization.md)**
   - 终端高速刷新瓶颈诊断、GPU 物理像素字形分页图集（`TerminalGlyphAtlas`）与 `drawRawAtlas` / `drawVertices` 批处理管线设计、DEC `?2026` 同步帧与零分配桥接优化，以及 `200×60` 满屏压测 **6.4x～215.4x** 提速验收数据。
