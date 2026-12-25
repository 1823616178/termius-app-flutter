# 监控阈值告警 与 .cast 内置回放器 — 设计方案

- **所属目录**：`doc/`
- **适用版本**：`app/pubspec.yaml` 2.1.5+8 起
- **状态**：设计已定稿，随本方案同批提交实现

---

## 0. 背景与选型依据

对现有代码做过一轮功能盘点后确认，以下能力**均已实现**，本方案不重复建设：

| 已有能力 | 代码位置 |
| --- | --- |
| 多主机广播输入（含 Ctrl+Shift+B、目标选择、扇出） | `workbench_controller.dart:408-423 / 5863-5909`、`terminal_pane.dart:687-698` |
| 会话录制（asciinema v2 / 纯文本） | `orbit-vt/src/recorder.rs`、`orbit-ffi/src/lib.rs:2740-2772` |
| 无 Agent 服务器监控（CPU/内存/网络/磁盘/进程/GPU/端口/Docker/systemd） | `orbit-core/src/monitor.rs`、`monitor_drawer.dart` |
| L/R/D 三向隧道、ProxyJump 跳板机、ed25519 密钥生成、云同步 | `orbit-ssh/`、`orbit-sync/` |

真实缺口只有两处，即本方案的两个模块：

1. **监控只展示、不告警**：`monitor.rs` 采到的指标没有任何阈值判定与通知链路，全仓无 alert/threshold 相关实现。
2. **录制无回放闭环**：`.cast` 只能交给外部 asciinema 播放，应用内无解析器与播放器。

两者都属于「地基已在、只差一层」，投入产出比最高，且互相独立可分别验收。

---

## 1. 模块 A：监控阈值告警

### 1.1 目标

用户为服务器指标设定阈值规则，采样超限时在应用内提示、在监控抽屉高亮，并可选弹出系统托盘通知；带冷却与恢复判定，避免刷屏。

### 1.2 关键设计决策

**决策 1：评估放在 Dart 侧，不新增 Rust 轮询任务。**

现有采样是 `fetchServerMonitor`（`orbit-ffi/src/lib.rs:2560-2596`）单次请求-响应，Rust 侧无后台轮询；Dart 侧已有 `_syncMonitorTimer`（`workbench_controller.dart:5486-5509`）按抽屉/迷你栏状态定时拉取。告警评估紧贴在 `refreshServerMonitor` 合并快照之后即可，无需改动 Rust 网络层，风险最小。

**决策 2：规则与全局开关存入 `AppPreferences`，不新建表。**

`app_preferences` 是通用 KV（`db.rs:129-132`），`AppPreferences` 每个字段都有 `#[serde(default)]`，新增字段天然向后兼容，且自动随现有云同步走，无需改数据库 schema、无需迁移脚本。规则量级为「每主机数条」，JSON 体量可忽略。

**决策 3：新增独立告警轮询，覆盖非焦点主机。**

现有定时器只覆盖**焦点会话**，无法满足「后台主机也要告警」。新增一个低频（默认 15s）轮询，仅遍历「已连接 + 有启用规则 + 非焦点」的远程会话，避免与主定时器重复采样。

### 1.3 数据结构

Rust `orbit-core/src/models.rs`（`AppPreferences` 尾部追加，全部带默认值）：

```rust
pub monitor_alerts_enabled: bool,          // 默认 true
pub monitor_alerts_notify: bool,           // 默认 false，托盘通知
pub monitor_alert_cooldown_secs: u32,      // 默认 300，同规则冷却
pub monitor_alert_poll_secs: u32,          // 默认 15，后台轮询间隔
pub monitor_alert_rules: Vec<MonitorAlertRule>,
```

```rust
pub struct MonitorAlertRule {
    pub id: String,
    pub host_id: String,        // 空串 = 对所有主机生效
    pub metric: String,         // 见下表
    pub op: String,             // "gte" | "lte"
    pub threshold: f64,
    pub enabled: bool,
    pub label: String,
}
```

Dart 侧 `MonitorAlertRule` / `MonitorAlertEvent` 放 `app/lib/models/monitor_models.dart`，字段 camelCase 与 Rust 一一对应。

**支持的指标**（取自现有 `ServerMonitorSnapshot`，不新增探针）：

| metric | 取值来源 | 单位 |
| --- | --- | --- |
| `cpuPercent` | `overview.cpuPercent` | % |
| `memPercent` | `overview.memPercent` | % |
| `swapPercent` | `overview.swapPercent` | % |
| `load1` | `overview.load1` | 负载值 |
| `diskPercent` | `disks[].usedPercent` 最大值 | % |
| `inodePercent` | `disks[].inodesPercent` 最大值 | % |
| `netRxMbps` / `netTxMbps` | `overview.netRx/TxBytesPerSec ÷ 125000` | Mbps |
| `gpuPercent` | `gpus[].utilPercent` 最大值 | % |
| `failedServices` | `services` 中 `isFailed` 计数 | 个 |
| `stoppedContainers` | `containers` 中非 running 计数 | 个 |

> 注：`diskPercent` 等聚合型指标取「最严重的那一项」，告警文案附带具体挂载点/设备名，便于定位。

### 1.4 评估引擎

新增 `app/lib/state/monitor_alert_engine.dart`，纯 Dart、无 Flutter 依赖，便于单测：

```dart
class MonitorAlertEngine {
  MonitorAlertEngine({required this.cooldown});
  List<MonitorAlertEvent> evaluate({
    required String hostId, required String hostName,
    required String sessionId, required ServerMonitorSnapshotModel snapshot,
    required List<MonitorAlertRule> rules, required DateTime now,
  });
}
```

状态机（每 `ruleId + hostId` 一份）：

- **未触发 → 触发**：越过阈值且距上次告警 ≥ 冷却时间 → 产出 `fired` 事件，记录时间戳。
- **持续超限**：冷却期内静默，不重复通知。
- **恢复正常**：产出 `resolved` 事件一次，清除状态。
- 规则被删除/禁用 → 清理对应状态，防止悬挂。

### 1.5 UI 接入

| 位置 | 改动 |
| --- | --- |
| `monitor_drawer.dart` | 概览页顶部插入告警横幅（当前主机的活跃告警），`_usageColor` 扩展为「命中规则时强制 error 色」 |
| `monitor_drawer.dart` | 新增「告警」分区入口，打开规则编辑对话框（增删改、指标下拉、阈值输入、启停） |
| `workbench_controller.dart` | 新增 `monitorAlerts` 列表、`alertEngine`、`_alertTimer`；`refreshServerMonitor` 末尾接评估；`showNotice` 提示 |
| `main.dart` | 告警且 `monitorAlertsNotify` 为真时，经 `tray_manager` 更新托盘 tooltip 并弹出提示 |
| `strings.dart` | 新增 `monitor.alert.*` 系列中英文案 |

托盘部分不引入新插件：`tray_manager` 已在依赖中，用 `setToolTip` + 应用内通知条实现，避免新增原生依赖带来的三平台打包风险。

### 1.6 验收标准

- 单测覆盖：阈值上/下边界、冷却期内不重复、恢复事件、规则禁用后清理、聚合指标取最严重项。
- `flutter analyze` 无新增告警；`cargo test --workspace` 全绿。
- 手工：给某主机设 CPU ≥ 1%，跑 `yes > /dev/null` 应在一个轮询周期内出现告警条。

---

## 2. 模块 B：.cast 内置回放器

### 2.1 目标

在应用内打开 `.cast` 文件，按原始时间轴还原终端画面，支持播放/暂停、变速、拖动进度、逐帧步进。

### 2.2 关键设计决策

**决策 1：回放走「原始字节重演」，不是文本逐行打印。**

已确认录制点在 VT 解析**之前**（`orbit-vt/src/lib.rs:546-548`），录的是含 ANSI 的原始 SSH 字节流。因此回放必须把字节重新喂进一个 headless VT，才能完整还原颜色、光标、备用屏（vim/htop 场景）。纯文本回放会丢失全部排版。

**决策 2：复用 `HeadlessTerminal` + 现有快照二进制 ABI，不自造渲染格式。**

`HeadlessTerminal::new(cols, rows, appearance, None)` 可脱离 SSH 独立构造；`encode_viewport_snapshot_into` 产出的二进制正是 Dart `ViewportSnapshot` 能直接解码的格式。回放实例存在独立的 `replays: Mutex<HashMap<String, ReplaySession>>`，**不混入 `sessions` 注册表**，避免污染会话生命周期、托盘会话计数与退出确认逻辑。

**决策 3：渲染复用现有 painter，不重写一套。**

`_TerminalCanvasPainter`（`terminal_viewport.dart:2448`）本身只依赖 `getSnapshot` 回调 + 字形布局/图集，与会话无关。将其及配套私有辅助类提升为库内公开（`TerminalCanvasPainter` 等），回放视图直接复用，保证回放画面与真实终端**像素级一致**，也避免两套渲染逻辑长期漂移。

**决策 4：seek 用「重置 + 快进重演」。**

`.cast` 是增量字节流，任意时刻画面依赖此前全部输出。seek 时 `reset_terminal()` 后从头喂入到目标时间点。为控制大文件开销，按事件数建立稀疏检查点（每 N 个事件存一次 VT 快照状态代价高，改为记录字节偏移 + 定期 reset 重演），首版采用直接重演并对单次 seek 喂入量设上限。

### 2.3 Rust 侧

新增 `rust/crates/orbit-vt/src/replay.rs`：

```rust
pub struct CastEvent { pub at: f64, pub bytes: Vec<u8> }
pub struct CastRecording { pub cols: u16, pub rows: u16, pub title: String,
                           pub duration: f64, pub events: Vec<CastEvent> }
pub fn parse_cast(text: &str) -> Result<CastRecording, String>;
```

解析规则：首行 header JSON 取 `version/width/height/title`；后续每行 `[elapsed, "o", text]`，仅接受 `"o"` 事件，非法行跳过而非整体失败（录制中断产生的半行要能容错）。

`orbit-ffi` 新增 method（沿用现有 `dispatch` 范式）：

| method | 入参 | 返回 |
| --- | --- | --- |
| `openCastReplay` | `path`, `themeId` | `{replayId, cols, rows, title, duration, eventCount}` |
| `seekCastReplay` | `replayId`, `positionSec` | `{positionSec, generation}` |
| `castReplaySnapshot` | `replayId`, `lastGeneration` | 二进制快照（复用 `viewport_snapshot` 编码） |
| `closeCastReplay` | `replayId` | `{ok:true}` |

快照读取沿用现有 FFI 二进制通道：回放 VT 以 `replayId` 为键，Dart 侧复用 `getViewportSnapshot`，仅在桥接层区分来源。

### 2.4 Dart 侧

- `app/lib/widgets/cast_replay_page.dart`：独立页面，注册 `OrbitPage.replay`（`workbench_controller.dart:22-32` 枚举 + `main.dart:648-700` switch + `nav_rail.dart` 导航项）。
- 播放驱动：`Timer.periodic(16ms)` 推进虚拟时钟 → 计算目标位置 → 若跨事件则 `seekCastReplay` → 拉快照 → `ValueNotifier` 触发重绘（不触发全局 `notifyListeners`，与现有 `frameTick` 策略一致）。
- 控件：播放/暂停、0.5×/1×/2×/4×/8× 变速、进度条拖动、时间显示、文件选择（`file_selector` 已在依赖中）。
- 入口：导航栏新增「回放」页；终端右键菜单「回放录制文件」直达。

### 2.5 验收标准

- Rust 单测：header 解析、相对时间戳、非 `o` 事件忽略、截断末行容错、UTF-8 跨界。
- Dart 单测：变速时钟推进、seek 边界（0 / duration / 超出）、关闭后释放。
- 手工：录制一段 `vim` 操作后回放，颜色与光标位置应与录制时一致。

---

## 3. 实施顺序与风险

1. 模块 A Rust 偏好字段 → Dart 模型 → 评估引擎 + 单测 → UI 接入。
2. 模块 B Rust 解析器 + 回放 VT + 单测 → FFI method → 渲染类公开化 → 回放页。
3. 统一 `cargo test --workspace` + `flutter analyze` + `flutter test`。

**风险点**

- 渲染类公开化会触及终端主路径文件，必须保证真实终端渲染行为零变化（仅改可见性与命名，不动绘制逻辑）。
- 告警轮询叠加可能在多会话时增加 SSH 负载，故默认 15s 且只覆盖非焦点会话，并复用现有防重入标记。
- 回放 seek 对超长录制（数十 MB）有性能上限，首版明确设喂入上限并在 UI 提示，不做无界重演。

---

## 4. 实现进度与代码落点

### 4.1 模块 A 已完成部分

| 文件 | 改动 |
| --- | --- |
| `rust/crates/orbit-core/src/models.rs` | `AppPreferences` 追加 5 个告警字段（全部 `#[serde(default)]`）；新增 `MonitorAlertRule` 结构体与 `Default`；`Default for AppPreferences` 同步补齐 |
| `rust/crates/orbit-core/src/validation.rs` | 新增 `clamp_monitor_alert_preferences` 与 4 个上下限常量（冷却 ≤86400s、轮询 5–3600s、规则 ≤200 条、阈值非有限值归零、op 非法回落 gte） |
| `rust/crates/orbit-ffi/src/lib.rs` | 导入上述校验函数；`savePreferences` 分支在 keepalive 夹取后调用 |
| `app/lib/state/monitor_alert_engine.dart`（新建） | `MonitorAlertMetric` / `MonitorAlertRule` / `MonitorAlertSample` / `MonitorAlertEvent` / `MonitorActiveAlert` / `MonitorAlertEngine`，纯 Dart 无 Flutter 依赖 |
| `app/lib/models/orbit_models.dart` | 导入并再导出 `MonitorAlertRule`；`AppPreferencesModel` 五处同步（构造/字段/fromJson+`_parseAlertRules`/toJson/copyWith） |
| `app/lib/state/workbench_controller.dart` | 新增 `_alertEngine`/`_monitorAlertTimer`/`_alertHistory`/`_alertPollingSessions`/`onMonitorAlert`；`refreshServerMonitor` 合并后调 `_evaluateMonitorAlerts`；新增 `syncMonitorAlertTimer`/`_pollMonitorAlerts`/`_alertSectionsFor`/`saveMonitorAlertRule`/`deleteMonitorAlertRule`；`updatePreferences` 同步冷却与规则剪枝；`dispose` 取消定时器 |

### 4.1b 模块 A 收尾（已完成，`flutter analyze` 零问题）

- `app/lib/widgets/monitor_alert_dialog.dart`（新建）：`showMonitorAlertDialog` + 规则列表 + `_RuleEditorDialog`；导出 `monitorAlertMetricLabel` / `monitorAlertValueText` 供横幅复用。导入用 `../theme/flutter_material.dart`（项目内 `package:flutter/material.dart` 已弃用）。
- `l10n/strings.dart`：中英两表各新增 43 个 `monitorAlert.*` 键，插在 `terminal.monitor` 之后。
- `monitor_drawer.dart`：头部新增 bellRing/bellDot 入口；标签栏与内容区之间插 `_buildAlertBanner`。
- `main.dart`：新增 `_trayTooltip` / `_trayAlertResetTimer` / `_trayMenuAlertCount` / `_alertCount`；`onMonitorAlert = _onMonitorAlert`；`_refreshTrayMenu` 判定加入告警数；`_writeTrayMenu` 状态行追加告警数；`_applyTrayTooltip` 走 `tray_manager.setToolTip`（该插件无系统气泡通知 API，故用 tooltip + 应用内通知条）；dispose 取消定时器并解绑回调。
- `workbench_controller.dart`：新增 `_forgetMonitorAlertsFor(hostId)`，在 `closePane` / `closeTab` 中调用，主机无存活会话时清理告警高亮。

### 4.1c 模块 B 已完成部分

- `rust/crates/orbit-vt/src/replay.rs`（新建）：`CastEvent{at,bytes}`、`CastRecording{cols,rows,title,timestamp,duration,events,skipped_lines}`、`parse_cast`；方法 `total_bytes()`、`event_index_at(pos)`（partition_point，0.000 事件在 pos=0 时计入）。含 7 个单测，`cargo test -p orbit-vt` 全绿。
- `orbit-vt/src/lib.rs`：`pub mod replay;` + `pub use replay::{parse_cast, CastEvent, CastRecording};`
- `orbit-ffi/src/lib.rs` 导入已加 `parse_cast, CastRecording`。

### 4.1d 模块 B Rust FFI（已完成，`cargo test -p orbit-vt -p orbit-ffi` 全绿，orbit-vt 40 项）

`rust/crates/orbit-ffi/src/lib.rs`：
- `ReplaySession{vt: Arc<HeadlessTerminal>, recording: Arc<CastRecording>, appearance: TerminalAppearance, position: f64, applied: usize}` + `blank_terminal()`；常量 `MAX_OPEN_REPLAYS=8`、`MAX_CAST_FILE_BYTES=64MiB`（定义在 `CoreState` 之前）。
- `CoreState.replays: Mutex<HashMap<String, ReplaySession>>` 字段 + 构造处 `replays: Mutex::new(HashMap::new())`（`monitor_deltas` 之后）。
- 辅助函数插在 `get_sftp` 之前：`replay_vt(&HashMap, id)`、`get_replay_vt(core, id)`、`apply_replay_position(&mut ReplaySession, target) -> u64`（前进只喂增量事件；后退用 `blank_terminal()` 重建；未喂字节时调 `vt.scroll_to_bottom()` 强制新代际，避免首帧永远 Unchanged）。
- `dispatch` 兜底 `other =>` 之前新增 `openCastReplay`（`spawn_blocking` 读文件+`parse_cast`，返回 `replayId/cols/rows/title/timestamp/duration/eventCount/totalBytes/skippedLines/positionSec/generation`）、`seekCastReplay`（返回 `positionSec/appliedEvents/generation`）、`closeCastReplay`（返回 `ok/closed`）。
- `viewport_snapshot`：会话表未命中时回落 `core.replays`（nonblocking 用 `try_lock`，忙返回 -2）。**因此不需要 `castReplaySnapshot` method**，Dart 直接 `bridge.getViewportSnapshot(replayId, lastGen)`。
- `orbit_shutdown` 内 `state.replays.lock().clear();`（`drain_all` 之前）。

### 4.2 待完成落点（探查已确认）

Dart 渲染类公开化（`app/lib/widgets/terminal_viewport.dart`，2946 行，四个类仅本文件内共 20 处引用）：
- `_TerminalPaintBuffers`(L2373)、`_TerminalParagraphs`(L2397)、`_RowPictures`(L2429)、`_TerminalCanvasPainter`(L2448) → 去下划线，`replace_all` 全文替换（该文件已全量读过）。
- `TerminalCanvasPainter._padX=8.0` / `_padY=6.0`（L2483-2484）被 `_TerminalOverlayPainter`(L2741-2742) 引用，同库私有可访问，无需改。
- painter 构造参数：`repaint`(Listenable)、`getSnapshot`(`ViewportSnapshot? Function()`)、`layout`(TerminalGlyphLayout)、`atlas`(TerminalGlyphAtlas?)、`paragraphs`、`batches`、`cellWidth`、`cellHeight`、`rowPictures`、`defaultBg`(Color)。
- 回放页自建渲染上下文：`TerminalGlyphLayout(spec)`，spec 是 `TerminalAtlasFontSpec` 记录类型 `(font,cjkFont,size,height,spacing,weight,boldWeight,ligatures,devicePixelRatio)`，取自 `prefs.terminalTypography` + `terminalFontSize/terminalLineHeight/terminalLigatures`；`prefs.terminalGpuRendering` 决定 `TerminalGlyphAtlas.withLayout(layout)` 或 `TerminalParagraphs(layout)`；尺寸取 `layout.cellWidth/cellHeight`；dispose 需 `rowPictures.clear()` + `atlas?.dispose()` + `paragraphs?.dispose()`。参考 `terminal_viewport.dart:156-182`（dpr/spec）与 `:297-314`（`_configureRendering`）。

导航接入点：
- `workbench_controller.dart` L23-33 `enum OrbitPage` → 加 `replay`；`setPage`(L867) 无需特殊分支。
- `main.dart` L702-753 `switch (ctrl.page)` 与 L1680-1690 `_pageTitle` 均为穷尽匹配，**两处都必须加分支**。
- `nav_rail.dart` L62-73（handbook/clipboard 之后）加 `_NavItem(icon: LucideIcons.film, label: s.t('nav.replay'), active/onTap)`。
- `terminal_pane.dart` 菜单 `record` 项（L359-367）之后加 `replay` 项；`switch (choice)`（L393-444）加 `case 'replay'`。
- `app/test/widget_test.dart` L2018、L2074 遍历 `OrbitPage.values` 并 `pumpAndSettle`：新页面空态必须能 settle（不得有常驻定时器/无限动画）。

其他既有事实：`file_selector` 用法见 `terminal_pane.dart:200` `getSaveLocation` 与 `identities_page.dart:75` `openFile()`；页面壳范本 `clipboard_history_page.dart:109-131`（`ColoredBox(c.appBg)` + `LayoutBuilder` compact<680 + `ConstrainedBox(maxWidth:1080)`）；提示用 `ctrl.showNotice(text)`；主题色 `context.orbit`；文案需在 `strings.dart` 中英两表同加 `nav.replay` 与 `replay.*`。

### 4.2c 渲染类公开化（已完成）

`terminal_viewport.dart` 内四次 `replace_all` 重命名已执行完毕，绘制逻辑零改动：
`_TerminalPaintBuffers`→`TerminalPaintBuffers`、`_TerminalParagraphs`→`TerminalParagraphs`、
`_RowPictures`→`RowPictures`、`_TerminalCanvasPainter`→`TerminalCanvasPainter`。
`_TerminalOverlayPainter` 保持私有，其对 `TerminalCanvasPainter._padX/_padY` 的引用同库可访问。

### 4.2d 剩余执行清单（按序）

1. 新建 `app/lib/widgets/cast_replay_page.dart`：`CastReplayPage extends StatefulWidget {controller}`。
   - 空态：`file_selector` 的 `openFile(acceptedTypeGroups:[XTypeGroup(label:'Asciinema Cast', extensions:['cast'])])` → `ctrl.bridge.invoke('openCastReplay', {'path': file.path})`。
   - 播放：`Timer.periodic(16ms)` 推进虚拟时钟，跨事件才 `invoke('seekCastReplay', {'replayId','positionSec'})`；变速 0.5/1/2/4/8×；进度条拖动；到末尾自动暂停。
   - 渲染：`ValueNotifier<int> paintTick` + `bridge.getViewportSnapshot(replayId, lastGen, onBusy: ...)`，用 `TerminalCanvasPainter` 绘制；空态不得启动定时器（widget_test 遍历所有页 `pumpAndSettle`）。
   - dispose：取消 timer、`invoke('closeCastReplay', {'replayId'})`、`rowPictures.clear()`、`atlas?.dispose()`、`paragraphs?.dispose()`、`paintTick.dispose()`。
2. `workbench_controller.dart` `enum OrbitPage` 加 `replay`。
3. `main.dart`：`_buildActivePage` switch 与 `_pageTitle` switch 各加 `OrbitPage.replay` 分支 + import。
4. `nav_rail.dart`：clipboard 项后加 `_NavItem(icon: LucideIcons.film, ...)`。
5. `terminal_pane.dart`：`record` 菜单项后加 `replay` 项 + `case 'replay'` → `ctrl.setPage(OrbitPage.replay)`。
6. `strings.dart`：中英两表加 `nav.replay` 与 `replay.*`（锚点 `terminal.monitor` 之后）。
7. 验证：`cargo test --workspace`、`flutter analyze --no-pub`、`flutter test`。

### 4.3 本机构建环境

- Cargo 不在 PATH，需 `export PATH="/c/Users/lx182/.cargo/bin:$PATH"` 后使用；在 `G:\code\termius-app-flutter\rust` 下执行 `cargo test --workspace` / `cargo build -p orbit-ffi --release`。
- Flutter 3.50.1 位于 `/c/tools/flutter/bin/flutter`；Dart 3.11.0 位于 `/c/tools/dart-sdk/bin/dart`。在 `G:\code\termius-app-flutter\app` 下执行 `/c/tools/flutter/bin/flutter analyze --no-pub` / `flutter test`。
- 桥接 API：`ctrl.bridge.invoke(String method, Map payload) -> Future<dynamic>`；`ctrl.bridge.getViewportSnapshot(String sessionId, int lastGeneration, {void Function()? onBusy}) -> ViewportSnapshot?`（同步、代际未变返回 null）。