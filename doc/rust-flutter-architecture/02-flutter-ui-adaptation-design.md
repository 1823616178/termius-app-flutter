# Flutter 桌面端 UI 适配与自绘终端方案

- **所属目录**：`docs/rust-flutter-architecture`
- **设计原则**：保留 Graphite Orbit 标志性的「黑曜石底 + 鎏金主色 + 青玉辅色 + 朱砂印章告警」视觉语言与工作台操作流；彻底移除 3D 剑阵舞台，打造高帧率、低内存、零唤醒卡顿的专业 SSH/SFTP 客户端。

---

## 1. 整体布局结构（去 3D 精简版）

界面延续当前用户熟悉的五区桌面骨架，但导航项收敛至最核心的 4 个入口：

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ [●] Graphite Orbit          [标签1: prod-db ×] [标签2: hk-gw ×] [+]   [_][□][×] │ ← 无边框 TitleBar (36px)
├───┬──────────────────┬──────────────────────────────────┬────────────────────┤
│   │ 🔍 搜索主机/IP   │ [SSH] prod-db · 运行中  120×38   │ 📂 SFTP · prod-db  │
│ ⌘ │ [全部] [生产]    │                         [📂][🔍] │ /var/www/app  [↑]  │
│ 工│ ★ prod-db        ├──────────────────────────────────┤ ────────────────── │
│ 作│   10.0.1.12:22   │ root@prod-db:~# htop             │ 📁 config/         │
│ 台│ ● hk-gateway     │                                  │ 📁 releases/       │
│   │   47.92.x.x:22   │   (自绘高性能终端视口)            │ 📄 .env      1.2KB │
│ 🖥│                  │   支持横向/纵向双分屏拖拽         │ 📄 app.tar  48.6MB │
│ 主│                  │                                  │                    │
│ 机│                  │                                  ├────────────────────┤
│   │                  │                                  │ ⇅ 传输队列 (1 活动)│
│ 🔑│                  │                                  │ ↑ app.tar  64%     │
│ 密│ [+ 新建主机]     │                                  │   14.2 MB/s   [取消]│
│ 钥│                  │                                  │                    │
│ ⚙ │                  │                                  │                    │
│ 设│                  │                                  │                    │
├───┴──────────────────┴──────────────────────────────────┴────────────────────┤
│ ● 已连接 2 个会话  │  UTF-8 · xterm-256color  │  ⇅ SFTP 14.2 MB/s  │  120×38 │ ← StatusBar (26px)
└──────────────────────────────────────────────────────────────────────────────┘
```

### 1.1 导航栏（`NavRail`）收敛对比

| 原版入口 | 新版处理 | 说明 |
| --- | --- | --- |
| 工作台（Workspace） | **保留** | 多标签终端、双分屏、SFTP 侧边抽屉，无活动标签时显示「2D 轻量快速连接欢迎页」 |
| 主机（Hosts） | **保留** | 卡片/表格双视图管理 SSH 主机、分组过滤、收藏、一键连接 SSH 或直连独立 SFTP |
| 本地终端 / 文件网盘 / 远程桌面 / 端口转发 / 云同步 | **移除** | Phase 1 不展示，界面更清爽 |
| 密钥与分组（Identities） | **保留** | 管理主机分组配色、`known_hosts` 指纹列表搜索与移除、OpenSSH Agent 状态检测 |
| 设置（Settings） | **保留（精简）** | 终端字体/字号/行高/连字/配色/帧率上限、SFTP 默认限速与隐藏文件偏好、托盘关闭行为、中英语言、高对比度主题 |

### 1.2 无 3D 轻量欢迎页（替代原首页剑阵）

当工作台没有打开任何终端标签时，不再加载任何 WebGL/GPU Shader，改为纯 Flutter 2D 绘制的快速启动视图：
- **顶部**：静态矢量 SVG 徽标 + 快速连接地址栏（支持直接输入 `user@host:port` 回车即连）；
- **中部左列**：「最近连接主机」（按 `last_used_at` 排序，单击直接开 SSH，右侧小图标一键直开 SFTP）；
- **中部右列**：「收藏主机」与「快速新建主机」卡片；
- **底部**：快捷键速查提示条（如 `Ctrl+Shift+F` 搜索、`Ctrl+Shift+E` 开关 SFTP 抽屉、`Ctrl+Tab` 切换标签）。

---

## 2. Graphite Orbit 视觉 Token 精确映射

直接将现有 `src/renderer/src/styles/_tokens.scss` 映射为 Flutter 的 `OrbitColorTokens`（`ThemeExtension`），保证视觉质感一脉相承：

| 语义角色 | 标准暗色值（Obsidian Gold） | 高对比度模式（High Contrast） | 用途 |
| --- | --- | --- | --- |
| `appBg` / `terminalBg` | `#080B0A` | `#050706` | 全局底色、终端默认画布底色 |
| `surface1` / `surfaceChrome` | `#101514` / `#0D1211` | `#0C100F` / `#0A0D0C` | 侧边栏、标题栏、状态栏、抽屉底色 |
| `surface2` | `#171E1C` | `#151C1A` | 按钮悬停、卡片底色、表头背景 |
| `border` / `borderControl` | `#272D27` / `#353B31` | `#605845` / `#8B7B59` | 分割线、输入框与弹窗描边 |
| `textPrimary` | `#EFE9DA` | `#FBF7ED` | 主正文、标题文字 |
| `textSecondary` / `textMuted` | `#BFB7A4` / `#827B6D` | `#E7DEC8` / `#C2B69C` | 次要信息、路径辅助说明、占位符 |
| `accentPrimary`（鎏金） | `#D4AF63`（Hover `#E5C683`） | `#EAC87A` | 主按钮、激活态高亮、焦点光环 |
| `accentSecondary`（青玉） | `#5EC4A6` | `#7FE0C3` | 运行中状态点、SSH 徽章、传输进度条 |
| `sealDanger`（朱砂） | `#C94C38` / `#E06A64` | `#E26450` | 危险操作、指纹变更警告、错误提示 |

- **圆角规范**：面板 `5px`、卡片 `6px`、输入框与按钮 `4px`（保持硬朗利落的桌面工具感，不使用移动端大圆角）。
- **字体栈**：
  - UI 字体：Windows 优先 `Segoe UI Variable` + `Microsoft YaHei UI`；
  - 终端等宽字体：内置打包 `JetBrains Mono`（支持编程连字 `calt`/`liga`），Fallback 回退 `Cascadia Mono` -> `Sarasa Term SC` / `Microsoft YaHei UI`，保证中英文严格对齐 2:1 单元格宽度。

---

## 3. 自绘高性能终端组件设计（`TerminalViewport`）

为什么不直接套现成的 `xterm.dart` 全套逻辑，而是采用 **Rust `alacritty_terminal` + Flutter 轻量自绘层**？
- `xterm.dart` 在 Dart 单线程同时跑 VT 解析与渲染，遇到 AI Agent 高频 2026 同步重绘、复杂宽字符边界时容易掉帧或解析不一致；
- 由 Rust 负责 100% 终端协议解析并输出扁平 `ViewportSnapshot`，Flutter 端的 `TerminalViewport` 只需专注做好**四件事**：**网格绘制、中文 IME 输入法定位、鼠标选区/滚轮、快捷键拦截**，代码量仅约 `800–1,200` 行且性能极高。

### 3.1 渲染流水线与字形缓存（Glyph Run Caching）

1. **按需拉取快照**：
   - 当收到 Rust 的 `FrameDirty(sessionId, gen)` 事件时，调用 `SchedulerBinding.instance.scheduleFrameCallback`（绑定显示器原生 VSync，支持 60Hz / 120Hz / 144Hz）；
   - 在 `paint(Canvas canvas, Size size)` 中通过同步 FFI `get_viewport_snapshot(sessionId, lastGen)` 读取扁平 `Uint8List`。
2. **三遍极速绘制（3-Pass Canvas Paint）**：
   - **Pass 1（背景合并填充）**：遍历每一行，将相邻同背景色（`bg_rgba`）的单元格合并为一个水平矩形 `canvas.drawRect`，大幅减少 DrawCall；
   - **Pass 2（字形缓存贴图 / 段落绘制）**：
     - 对 ASCII 与常用汉字，使用 LRU 缓存的 `ui.Paragraph`（或离屏 `Picture` / 字形纹理图集 `Canvas.drawAtlas`），按 `(codepoint, style_bits, fg_rgba)` 索引直接定位到 `(col * cellWidth, row * cellHeight)` 绘制；
     - 若开启编程连字（Ligatures），对连续运算符序列（如 `=>`, `!==`, `->`, `::`）按短 Run 构建缓存 `Paragraph`；
   - **Pass 3（光标、下划线与超链接虚线）**：绘制块状/竖线/下划线光标（失焦自动切换为空心框 `outline`），以及悬停 URL 时的下划线。
3. **像素对齐与 Resize 防抖**：
   - 监听 `LayoutBuilder` 与 `MediaQuery.devicePixelRatioOf(context)`，按 `floor(width / cellWidth)` 与 `floor(height / cellHeight)` 计算精确 `cols × rows`；
   - 分屏拖拽或侧栏展开动画期间，采用与当前项目相同的 **`80ms` 防抖**后再调用 `resize_terminal(cols, rows)`，避免高频向远端发送 `SIGWINCH` 导致排版错乱。

### 3.2 中文输入法（IME）精准跟随

桌面终端最容易出体验瑕疵的是中文输入法候选框跑到窗口左上角。适配方案：
- 使用 Flutter 原生 `TextInputClient` 混合混入（Mixin）到 `TerminalFocusNode`；
- 每次光标坐标 `(cursor_col, cursor_row)` 更新时，通过 `TextInputConnection.setEditableSizeAndTransform` 与 `setCaretRect` 将当前光标像素矩形实时同步给操作系统 IME；
- 处于预编辑状态（Composing，如正在打拼音未上屏）时，在光标原位叠加一层与终端同字号同配色的内联预编辑浮层，确认上屏（Commit）瞬间将 UTF-8 字节直接发往 `send_terminal_input`。

### 3.3 剪贴板安全与交互细节

保留现有 `TerminalPane.vue` 打磨好的全部人性化细节：
- **选中即复制（Copy on Select）**：鼠标左键拖拽释放（`onPointerUp`）时，若存在非空选区且开启了该偏好，调用 Rust `extract_selection_text` 写入系统剪贴板并弹出底部轻提示；
- **多行粘贴防误触护栏**：拦截 `Ctrl+V` / `Ctrl+Shift+V` / 右键粘贴，若剪贴板超过 `1 MiB` 拒绝并提示；若包含换行符 `\r` 或 `\n`，弹出**多行粘贴预览确认框**（防止误粘贴直接回车执行危险命令），若远端已开启 Bracketed Paste Mode（`\x1b[?2004h`），自动包裹 `\x1b[200~ ... \x1b[201~` 发送。

---

## 4. SFTP 侧边抽屉与传输队列 UI 设计

### 4.1 面板结构与交互体验
- **挂载位置**：位于工作台右侧可拖拽宽度的停靠抽屉（默认宽 `420px`，支持 `320px–680px` 调节），快捷键或终端顶栏文件夹按钮一键开关，且工具栏角标实时展示当前活动传输任务数。
- **会话源切换器**：
  - 顶部下拉框默认绑定当前焦点 SSH 终端（复用连接零等待）；
  - 也可随时切换为任一已保存主机开启「独立 SFTP 连接」。
- **大目录虚拟滚动列表**：
  - 采用 Flutter `CustomScrollView` + `SliverFixedExtentList(itemExtent: 46.0)`，即使远端 `/var/log` 或数据集目录有 **50,000 个文件**，也只构建视口内约 15 个 Widget，滚动保持满帧 120fps。
  - 支持单击选中、`Ctrl` 多选、`Shift` 区间连选、双击进入目录（或双击文件触发下载）、拖拽本机文件/文件夹直接松手上传（使用 `desktop_drop` 插件）。
- **内联弹窗工具集**：
  - 新建文件夹、重命名、删除确认（多选批量删除）、`chmod` 权限编辑器（所有者/用户组/其他三行复选框与四位八进制输入框双向实时联动，例如勾选自动算出 `0755`）、同名冲突决策弹窗。
- **底部可折叠传输队列（`SftpTransferQueue`）**：
  - 展示排队中、传输中、已完成、已失败/已取消列表；
  - 实时进度条、格式化速率（如 `18.4 MB/s`）、单任务取消、一键清除已完成记录、顶栏限速快捷设置。

---

## 5. Windows 无边框窗口、系统托盘与休眠防冻帧加固

吸取本次 Electron 版排查出的 Windows 底层经验，Flutter 桌面端在初始化阶段直接内建以下**原生级防护**：

1. **无边框窗口与原生边缘缩放/贴靠**
   - 在 `windows/runner/flutter_window.cpp`（或配合 `window_manager` + 轻量自定义 C++ 插件）保留 `WS_THICKFRAME | WS_CAPTION | WS_MINIMIZEBOX | WS_MAXIMIZEBOX` 并处理 `WM_NCCALCSIZE` 与 `WM_NCHITTEST`，从而在拥有全自定义黑金标题栏的同时，**完整保留 Windows 11 原生边缘拖拽缩放、Win+方向键分屏贴靠（Snap Layouts）与任务栏最小化动画**。
2. **托盘隐藏与后台零渲染**
   - 最小化到托盘或关闭到托盘时：向 Rust 广播所有会话 `set_terminal_visibility(_, false)`，Rust 立即停止推送 `FrameDirty` 事件（终端在后台纯内存零开销静默消化），同时暂停一切 UI 侧动画 Ticker。
3. **跨睡眠（Modern Standby / S0ix）与长时托盘恢复自愈**
   - 在 `flutter_window.cpp` 的 `MessageHandler` 中监听：
     - `WM_POWERBROADCAST`（`PBT_APMRESUMEAUTOMATIC` / `PBT_APMRESUMESUSPEND`）
     - `WM_WTSSESSION_CHANGE`（`WTS_SESSION_UNLOCK` 锁屏解锁）
     - 托盘图标点击恢复（`SW_RESTORE` / `ShowWindow(hwnd, SW_SHOW)` + `SetForegroundWindow`）
   - 窗口重新显示时：
     1. 主动调用 `FlutterDesktopViewControllerForceRedraw(flutter_controller_)` + `InvalidateRect(hwnd, nullptr, FALSE)` 强制唤醒 ANGLE D3D11 SwapChain，杜绝 Flutter Windows 社区常见的锁屏/托盘恢复后画面冻住不重绘问题；
     2. 通知 Dart 层将当前激活标签页置为 `visible = true`，拉取最新一帧 `ViewportSnapshot`；
     3. 若某条 SSH 连接在笔记本合盖睡眠数小时后底层 TCP 已断开，Rust 的保活检测会立即更新状态为「连接已断开」并在面板顶栏提供一键重连按钮（`RotateCw`），绝不卡死任何 UI 点击；同时若窗口关闭时无活动传输可直接响应，存在活动 SSH 会话或 SFTP 传输时弹出清晰的原生/应用内确认框（「取消 / 最小化到托盘 / 结束并退出」）。
