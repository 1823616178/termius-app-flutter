# 终端 GPU 字形图集批处理渲染与全链路极速刷新优化报告

- **所属目录**：`doc/rust-flutter-architecture`
- **完成日期**：2026-11-27
- **文档状态**：已落地，已完成自动化回归与本机 Windows SSH Profile 测试。高刷新率显示器验收待测
- **核心目标**：在 `Rust alacritty_terminal + Flutter` 架构之上，消除满屏高速滚动日志与 24-bit TrueColor 高频 TUI（如 `btop`、AI Agent 实时重绘、彩色编译流）下的 CPU 排版抖动、组件重建与逐格绘制瓶颈，支持最高 **240 Hz** 的刷新调度，跟踪实际设备的 UI、栅格耗时与帧间隔。

---

## 1. 背景与优化前根因诊断

尽管 Flutter 底层已默认采用硬件 GPU 后端（Windows 为 Skia + ANGLE D3D11，Android 为 Impeller Vulkan/GLES，macOS 为 Impeller Metal），但在 `200×60`（单屏 `12,000` 个单元格）高密度高频刷新压测中，旧版视口管线暴露出四类显著瓶颈：

1. **逐格 `canvas.drawParagraph` 与颜色耦合导致 GPU 无法合批（最核心瓶颈）**
   - 旧版 `_TerminalCanvasPainter` 对屏幕上每个非空单元格逐一调用 `canvas.drawParagraph`，单帧向渲染线程录制 **5,000～10,000+ 条独立段落绘制指令**（外加超宽字形与连字时的 `save/translate/scale/restore` 状态栈切换）。
   - 字形缓存键为 `(text, styleBits, fgArgb)`，将 **24-bit 前景色** 绑入缓存键：遇到真彩色渐变、语法高亮或 TUI 动态变色时，4,096 槽位 LRU 缓存瞬间被击穿，导致每帧在 UI 线程重复执行数千次 CPU HarfBuzz 文本塑形（`ParagraphBuilder.build()..layout()`），单帧 `paint` 飙升至 **`208.25 ms`**。
2. **每帧 `setState` 重建与缺少 `RepaintBoundary` 图层隔离**
   - 每次拉取快照均调用 `setState(() {})` 且未包裹 `RepaintBoundary`，120Hz 刷屏时每秒触发 120 次 `TerminalViewport` 子树重建并污染外层分屏容器重绘。
3. **每帧无条件触发原生 IME PlatformChannel 同步**
   - 每帧刷新无条件执行 `setEditableSizeAndTransform` + `setCaretRect`，早期基准累计记录 **180 次** 原生输入法通道调用（跨三个测量段），即使光标未移动或用户并未打字。
4. **跨语言桥接分配、JSON 脏帧序列化与极端洪泛锁竞争**
   - 高频 `FrameDirty` 事件走完整 JSON 序列化/反序列化；每次读取快照执行 `sublist(0)` 分配拷贝（`200×60` × 120fps 下产生约 `23 MB/s` Dart 堆垃圾）；
   - 远端极端刷屏（如 `yes`）时 Reader 连续持有互斥锁导致 UI 侧 `try_lock` 饥饿跳帧，且尚未启用 DEC `?2026` 同步输出门控。

---

## 2. 技术路线选型对比

针对上述根因，团队对比了三条 GPU 加速方案，最终选定 **方案 A（Flutter GPU 字形分页图集 + `drawRawAtlas` / `drawVertices` 批处理）**：

| 维度 | 方案 A：GPU 字形图集 + `drawRawAtlas`（已采用） | 方案 B：Rust `wgpu` + Flutter `Texture` 外接纹理 | 方案 C：`ui.FragmentProgram` 自定义片元着色器 |
| --- | --- | --- | --- |
| **核心机制** | 字形按物理像素烘焙至白色 Alpha `ui.Image` 图集，GPU 经 `BlendMode.modulate` 实时着色并单次实例化贴图 | Rust 直接读取 VT 网格经 `wgpu` 渲染至 DXGI / `SurfaceProducer` / `IOSurface` 共享纹理 | 将单元格网格编码为数据纹理传入自定义 GLSL 片元着色器采样 |
| **单帧 DrawCall** | 按背景、图集页、着色方式与装饰线分批；实际 GPU DrawCall 数依后端而定 | 终端独立 GPU Pass（Flutter 侧 1 次外接纹理合成） | 1 次全屏 Quad（但每帧异步上传网格纹理增加 1 帧延迟） |
| **跨平台成本** | **纯 Dart/Flutter 一次实现，Windows / Android / macOS / Linux 全端通用** | 需分别维护 4 端原生 C++/Kotlin/Swift 共享显存桥接与驱动恢复 | Windows Skia 缺乏 SSBO，4K 屏逐像素双纹理间接寻址开销偏高 |
| **字体与输入法一致性** | **100% 复用内置 15 套字体、系统回退链、连字与 IME 网格坐标** | 需引入 `cosmic-text`/`swash` 重写字体栈，易与 Dart 选区/IME 产生像素偏差 | 仍需自行维护外部字形图集与复杂编码 |
| **体积与稳定性** | **0 额外原生体积增量**，无分屏拖拽纹理异步拉伸或睡眠黑屏风险 | 动态库体积增加 `5–10 MB`，需处理 `DXGI_ERROR_DEVICE_REMOVED` 等驱动边界 | 受限于 Flutter `FragmentShader` uniform/sampler 能力边界 |

---

## 3. 全链路优化架构设计

```mermaid
flowchart LR
  subgraph Rust["Rust 内核层 (orbit-ssh / orbit-vt / orbit-ffi)"]
    SSH["SSH Channel 数据流"] --> Slice["16 KiB 分片礼让锁 + DEC ?2026 同步门控"]
    Slice --> Grid["alacritty_terminal 内存网格"]
    Slice --> Dirty["0x00 二进制无 JSON FrameDirty 直通事件"]
    Grid --> Snap["按损伤行编码 / 全屏回退"]
  end

  subgraph Bridge["原生双缓冲桥接层 (OrbitBridge)"]
    PingPong["会话级两个原生缓冲区 + Dart typed view"]
    U32["4 字节对齐 Uint32List 视图直读"]
    Snap --> PingPong --> U32
  end

  subgraph FlutterGPU["Flutter GPU 批处理视口层 (TerminalViewport)"]
    Tick["ValueNotifier 直驱重绘 (0 Widget Rebuild + RepaintBoundary)"]
    IME["IME 几何脏比对 + 非打字态 ~15Hz 节流"]
    Atlas["TerminalGlyphAtlas 显存分页图集 (物理像素 1:1 烘焙 / 颜色解耦)"]
    Verts["Pass 1: _QuadBatch -> Canvas.drawVertices (背景块 & 下划线合批)"]
    RawAtlas["Pass 2: _SpritePageBatch -> Canvas.drawRawAtlas (整屏字形 GPU 着色合批)"]

    Dirty --> Tick
    U32 --> Tick
    Tick --> IME
    Tick --> Verts
    Tick --> Atlas --> RawAtlas
  end
```

### 3.1 底层同步帧门控与零拷贝桥接（`orbit-vt` / `orbit-ssh` / `orbit-ffi`）
- **DEC `?2026` 同步输出门控与超时自愈**：`HeadlessTerminal::advance_stream` 精确识别 `\x1b[?2026h ... \x1b[?2026l` 同步缓冲状态，中间半帧不递增 `generation`、不触发 UI 重绘，消除 AI TUI 刷屏闪烁；同时在 `orbit-ssh` 读取循环挂载同步超时定时器，远端异常中断未闭合 `?2026l` 时自动调用 `flush_expired_sync()` 兜底刷出。
- **读写锁分片礼让**：输入字节流按 `16 KiB` 切片推进，配合 `snapshot_waiting` 原子标志与 `150 µs` 有界等待，降低洪泛流量下的锁竞争，忙时在下一次 VSync 重试。
- **二进制脏帧快路径与双缓冲快照复用**：`CoreEvent::FrameDirty` 采用 `[0x00, generation(u64 LE), session_id]` 二进制包直投 `OrbitBridge.onFrameDirty`，绕过双向 JSON 编解码；每个会话维护 2 槽位 Ping-Pong 对齐缓冲区并通过 `Uint32List` 直接按位读取 `codepoint / fgArgb / bgArgb / flags`。新 ABI 直接写入原生槽位，旧库继续使用复制到 Dart 双缓冲的兼容路径。

### 3.2 视口重绘隔离与 IME 通道止血（`TerminalViewport`）
- **零 Widget 重建**：使用 `RepaintBoundary` 隔离终端画布图层，由 `_paintTick`（`ValueNotifier<int>`）直接驱动 `_TerminalCanvasPainter` 重绘，常规输出刷屏期间 `TerminalViewport` 重建次数恒为 **0**。
- **IME 智能节流**：缓存上次同步的窗口尺寸、变换矩阵与光标矩形；当光标未移动时 **0 通道调用**，远端高速刷屏且用户未处于打字/预编辑状态时自动限频至 `~15Hz`，而在用户按键或中文预编辑（Composing）期间跳过 66 ms 的节流间隔。

### 3.3 `TerminalGlyphAtlas` 物理像素图集与 GPU 批处理绘制
- **颜色彻底解耦**：所有单色字形仅以不透明纯白（`0xFFFFFFFF`）按物理像素尺寸（`fontSize * devicePixelRatio`）光栅化一次，**1,600 万种 24-bit 前景色共享同一份显存字形槽位**，彻底根治真彩色 TUI 排版抖动。
- **字形索引和着色通道**：
  1. **常驻 ASCII 表（第 0 页预热）**：`4 × 128` 定长数组 O(1) 索引，查找零分配；
  2. **CJK 宽字符与扩展符号表**：`(codepoint << 3) | wideBit | styleBits` 无装箱整型键映射；
  3. **编程连字表**：8 字符以内运算符序列（如 `=>`、`!==`、`->`、`::`、`<=>`）按 7-bit 紧凑打包为单个 64-bit 整型键，连字命中同样 **零字符串分配**；
  4. **彩色 Emoji 独立通道**：自动识别 Emoji 码位区间并分流至无着色 `drawRawAtlas` 批次，保留原生彩色图层。
- **同帧合批烘焙与有界显存管理**：每次提交时，每个含新字形的页调用一次 `Picture.toImageSync()` 增量合并上屏（稳态滚动帧为 **0 次**）；最多维护 6 张可写图集页。回收之前先提交引用旧页的字形批次；已经录制的 Picture 随其生命周期持有原图像。
- **物理像素对齐与按页批处理**：
  - 背景色块与下划线/删除线写入预分配 `_QuadBatch`，经 `Canvas.drawVertices(BlendMode.src)` 单批次绘制；
  - 整屏字形坐标对齐至物理像素整数边界，经 `Canvas.drawRawAtlas(..., BlendMode.modulate)` 配合 `FilterQuality.none` 1:1 纹素采样一次性提交 GPU，兼顾像素级锐利度与最低纹理带宽。

---

## 4. 分阶段压测演进与最终提速成果

测试环境与统一口径：**`200 列 × 60 行`（单帧 `12,000` 个单元格，高密度中英文混排 + 编程连字 + 光标移动）连续 60 帧独立压测**：

| 优化阶段 | 组件帧管线 (`µs/帧`) | 视口重建次数 (`/60帧`) | IME 通道调用（旧脚本累计） | 常规彩色日志+CJK+连字 `paint` (`µs/帧`) | 24-bit TrueColor 变色 TUI `paint` (`µs/帧`) |
| --- | ---: | ---: | ---: | ---: | ---: |
| **节点 1：优化前基线** | `9,487.1` | `60` | `180` | `6,552.6` | `208,248.0` |
| **节点 2：同步帧与桥接缓冲复用** | `8,602.8` | `60` | `180` | `6,460.1` | `217,204.3` |
| **节点 3：图层隔离与通道止血** | `6,718.8` | **`0`** | `180` | `4,921.9` | `199,929.4` |
| **节点 4+5：GPU 字形图集批处理** | **`1,482.1`** | **`0`** | **`32`** | **`903.1`** | **`966.9`** |
| **最终累计收益** | **提速 6.4 倍 (-84.4%)** | **100% 消除** | 见下方口径说明 | **提速 7.3 倍 (-86.2%)** | **提速 215.4 倍 (-99.54%)** |

补充核心指标：
- **Rust `orbit-vt` 快照编码（`200×60`）**：由 `138.8 µs/帧` 降至 **`116.7 µs/帧`**（耗时减少约 16%，计时包含追加一行日志及写入调用方缓冲区）。
- **GPU 图集稳态查找吞吐（`200×60 × 60 帧 = 720,000 格`）**：仅 **`128.7 ~ 157.7 µs/帧`**，稳态帧 `Paragraph` 排版次数为 **0**。
- 上表是历史 widget 基准。输入来自预生成快照，组件计时只覆盖常规日志；单独的 paint 计时只覆盖绘制指令录制。旧 IME 计数累计三个 60 帧循环，现已在第一个循环结束时采样。旧表中的 32 与 180 不能作为每 60 帧的计数。设备结果见第 6 节。


---

## 5. 涉及核心文件与回归验证命令

### 5.1 核心改动与新增文件清单
- **Rust 内核与 FFI 桥接**：
  - `rust/crates/orbit-vt/src/lib.rs`：分片推进、DEC `?2026` 同步输出门控与超时刷出、快照锁礼让与单元测试
  - `rust/crates/orbit-ssh/src/lib.rs`：SSH Reader 接入 `advance_stream` 与同步输出超时分支
  - `rust/crates/orbit-ffi/src/lib.rs`：`FrameDirty` 二进制无 JSON 快速事件编码
- **Flutter 桥接、图集与渲染视口**：
  - `app/lib/models/orbit_models.dart`：`ViewportSnapshot` 原地 `rebind` 与 4 字节对齐 `Uint32List` 直读视图
  - `app/lib/bridge/orbit_bridge.dart`：二进制脏帧解码快路径、会话级 Ping-Pong 双缓冲快照池
  - `app/lib/state/workbench_controller.dart`：绑定 `onFrameDirty` 直通回调
  - `app/lib/widgets/terminal_glyph_atlas.dart`：GPU 物理像素字形分页图集与色彩解耦缓存
  - `app/lib/widgets/terminal_viewport.dart`：`RepaintBoundary` 隔离、`_QuadBatch`（`drawVertices`）+ `_SpritePageBatch`（`drawRawAtlas`）批处理管线与 IME 节流
- **基准压测与像素精度校验测试**：
  - `app/test/terminal_glyph_atlas_test.dart`：原始 RGBA 像素着色校验、CJK/连字烘焙与 72 万格查找微基准测试
  - `app/test/terminal_render_benchmark_test.dart`：`200×60` 满屏常规日志、TrueColor TUI 与组件管线端到端压测

### 5.2 复现压测与全量校验命令

```powershell
# 1. 运行 Rust 终端核心 Release 测试与编码基准，并构建 orbit_ffi.dll
$env:PATH = "$env:USERPROFILE\.cargo\bin;$env:PATH"
cd G:\code\termius-app-flutter\rust
cargo test -p orbit-vt -p orbit-ssh -p orbit-ffi --release -- --nocapture
cargo build -p orbit-ffi --release

# 2. 运行 Flutter 静态检查、GPU 图集像素精度测试、200x60 渲染压测与全量回归测试
cd G:\code\termius-app-flutter\app
flutter analyze
flutter test test/terminal_glyph_atlas_test.dart
flutter test test/terminal_render_benchmark_test.dart
flutter test
```

## 6. 局部更新与高刷调度复测

- **局部更新**。Rust 读取 alacritty 的受损行，仅重新编码候选行，并与上一个已发布槽位比对。每个会话轮换两个原生缓冲区，Flutter 直接读取其视图。局部更新附带基准版本与行范围。更换布局、选区、配色、搜索结果或丢失基准时恢复完整快照；旧 ABI 继续提供完整快照。
- **Flutter 绘制**。纯光标移动只刷新覆盖层。小范围文本变化复用按 8 行录制的 Picture；整屏滚动和满屏变色继续走整屏批处理。像素回归覆盖 3× DPR、4,000 个不同宽字符和跨页回收，以及增量行与完整重画的一致性。
- **真彩色**。通道亮度使用 256 项 sRGB 查找表，连续相同背景复用亮度。Rust 基准使用真正的 24-bit SGR 字节流，同时记录 VT 解析、增量编码与完整编码。
- **调度**。设置增加 240 FPS。SSH 读取任务以纳秒表示目标间隔，沿上一帧截止时间推进；落后一个周期后重置截止时间，避免集中补发。Flutter 继续按 VSync 合并通知。

### 200×60 Rust Release 对照

每个场景连续 60 帧。对每一帧先计时增量接口，再计时同一版本的完整编码，并逐字节验证两个缓冲区的网格和头部。光标和单行测试在一屏已有 24-bit 真彩色内容的网格上执行。

| 每帧平均耗时 | 仅移动光标 | 修改一行 | 整屏逐格变色 |
| --- | ---: | ---: | ---: |
| VT 接收并解析输入 | 0.1 µs | 0.2 µs | 955.9 µs |
| 新的显示快照接口 | 4.2 µs | 4.0 µs | 192.5 µs |
| 当前版本强制完整编码 | 182.6 µs | 184.2 µs | 189.5 µs |

相同网格上，局部更新的编码耗时下降约 98%。满屏变色走完整编码，两种写法相差约 3 µs。此处的对照隔离了局部更新的收益，两条路径均已使用新的亮度查找表。

Flutter 的 200×60 合成快照复测使用单进程串行运行。60 帧常规日志的组件管线均值为 1.400 ms，视口重建 0 次，该计数窗口内 IME 通道调用 1 次。常规日志和满屏真彩色的绘制录制分别为 0.859 ms 和 0.904 ms；离屏 1720×1120 的 toImageSync 调用分别为 14.58 ms 和 15.11 ms。真实窗口的栅格线程由下方 Profile 程序单独测量。

### 本机 Windows Profile 实测

Windows 远程桌面，Flutter 报告显示刷新率 32 Hz，实际终端网格 148×37。每组通过回环 SSH 连续输出 10 秒，服务端预生成样本并按目标频率发送。

| 设置 FPS | 场景 | SSH 发送帧 | 脏帧通知 | 引擎帧 | UI P99（ms） | 栅格 P99（ms） | 估算错过的 VSync |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 120 | 单行更新 | 1200 | 1200 | 320 | 0.372 | 0.702 | 0 |
| 120 | 中文滚屏 | 1200 | 1200 | 319 | 0.692 | 1.119 | 0 |
| 120 | 整屏真彩色 | 1200 | 1199 | 320 | 1.103 | 1.707 | 0 |
| 144 | 单行更新 | 1440 | 1440 | 320 | 0.384 | 1.463 | 0 |
| 144 | 中文滚屏 | 1440 | 1440 | 320 | 0.595 | 1.050 | 0 |
| 144 | 整屏真彩色 | 1440 | 1437 | 320 | 1.063 | 1.623 | 0 |
| 240 | 单行更新 | 2400 | 2400 | 320 | 0.327 | 1.465 | 0 |
| 240 | 中文滚屏 | 2400 | 2400 | 320 | 0.560 | 1.017 | 0 |
| 240 | 整屏真彩色 | 2400 | 2393 | 320 | 1.126 | 1.607 | 0 |

九组测试的引擎帧间隔 P99 均为 31.25 ms。240 档下三种负载平均收到 239.3～240 次更新通知/秒，窗口引擎帧率约 32 FPS。在支持 120、144 或 240 Hz 的设备上重复同一测试，才能验收对应刷新率下的实际帧节奏。

### Windows 设备复测方法

在 Python 环境安装 Paramiko，先构建 Release 版 orbit-ffi，再从 app 目录启动 Profile 程序。它自动创建临时数据库、临时 SSH 主机密钥与仅绑定 127.0.0.1 的测试服务，依次发送单行更新、中文滚屏和逐格真彩色。默认测试 120、144、240 三档，每项持续 10 秒。

```powershell
cd rust
cargo build -p orbit-ffi --release
cd ../app
$env:ORBIT_PROFILE_FIXTURE = (Resolve-Path tool/terminal_profile_server.py).Path
flutter run --profile -d windows --no-pub -t tool/terminal_frame_profile.dart
```

输出包含服务端发送次数、Rust 脏帧通知次数、Flutter 引擎帧数、UI/栅格 P99 和相邻 VSync 间隔。估算漏帧基于持续输出时相邻引擎帧的间隔，设备合成器实际呈现仍需在目标显示器验证。可用 `ORBIT_PROFILE_FPS` 和 `ORBIT_PROFILE_SECONDS` 指定测试档位与每项时长。
