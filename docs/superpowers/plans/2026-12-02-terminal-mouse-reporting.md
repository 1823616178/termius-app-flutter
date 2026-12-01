# Terminal Mouse Reporting Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 修复 tmux 鼠标滚轮，并完整支持标准鼠标点击、释放、拖动、移动与本地交互回退。

**Architecture:** Rust 在现有快照标志位中暴露鼠标协议状态，FFI 的 `sendTerminalInput` 增加可选原始字节载荷。Dart 独立编码器生成鼠标字节，控制器复用同一输入队列，`TerminalViewport` 在远端鼠标上报和本地手势之间分派事件。

**Tech Stack:** Rust、alacritty_terminal 0.26、serde_json、Flutter/Dart、flutter_test。

---

## 文件结构

- Modify: `rust/crates/orbit-vt/src/lib.rs` — 快照模式位和 Rust 协议状态测试。
- Modify: `rust/crates/orbit-ffi/src/lib.rs` — 原始终端输入字节解析与测试。
- Modify: `app/lib/models/orbit_models.dart` — Dart 快照模式访问器。
- Modify: `app/lib/state/workbench_controller.dart` — 原始字节与字符串共用的顺序输入队列。
- Create: `app/lib/utils/terminal_mouse.dart` — 无 UI 依赖的标准鼠标编码器。
- Create: `app/test/terminal_mouse_encoder_test.dart` — 编码器边界和兼容性测试。
- Modify: `app/lib/widgets/terminal_viewport.dart` — 鼠标事件分派、手势旁路和备用屏幕滚轮。
- Modify: `app/test/terminal_spacebar_input_test.dart` — 真实 PointerEvent 的 Widget 回归测试。

本任务不自动执行 Git 提交，保留工作区已有修改。

### Task 1: Rust 模式与原始输入载荷

**Files:**
- Modify: `rust/crates/orbit-vt/src/lib.rs:22-25,1046-1058`
- Modify: `rust/crates/orbit-ffi/src/lib.rs:1129-1152,1662-1667,1698-1749`

- [ ] **Step 1: 写入失败测试**

在 `orbit-vt` 测试中新增：

```rust
#[test]
fn snapshot_exposes_mouse_protocol_and_alternate_scroll_modes() {
    let vt = HeadlessTerminal::new(80, 24, TerminalAppearance::from_theme("orbit-vivid"), None);
    vt.advance(b"\x1b[?1002h\x1b[?1006h\x1b[?1007h\x1b[?1049h");
    let snap = vt.encode_viewport_snapshot(0).unwrap();
    let flags = u16::from_le_bytes(snap[26..28].try_into().unwrap());
    assert_ne!(flags & MODE_MOUSE_REPORT, 0);
    assert_ne!(flags & MODE_MOUSE_DRAG, 0);
    assert_ne!(flags & MODE_MOUSE_SGR, 0);
    assert_ne!(flags & MODE_ALTERNATE_SCROLL, 0);
    assert_ne!(flags & MODE_ALT_SCREEN, 0);

    vt.advance(b"\x1b[?1002l\x1b[?1003h\x1b[?1006l\x1b[?1005h\x1b[?1007l");
    let snap = vt.encode_viewport_snapshot(0).unwrap();
    let flags = u16::from_le_bytes(snap[26..28].try_into().unwrap());
    assert_eq!(flags & MODE_MOUSE_DRAG, 0);
    assert_ne!(flags & MODE_MOUSE_MOTION, 0);
    assert_eq!(flags & MODE_MOUSE_SGR, 0);
    assert_ne!(flags & MODE_MOUSE_UTF8, 0);
    assert_eq!(flags & MODE_ALTERNATE_SCROLL, 0);
}
```

在 `orbit-ffi` 测试中新增：

```rust
#[test]
fn terminal_input_payload_preserves_utf8_and_raw_mouse_bytes() {
    assert_eq!(
        terminal_input_bytes(&json!({"data": "中文"})).unwrap(),
        "中文".as_bytes()
    );
    assert_eq!(
        terminal_input_bytes(&json!({"dataBytes": [27, 91, 77, 128, 255]})).unwrap(),
        vec![27, 91, 77, 128, 255]
    );
    assert!(terminal_input_bytes(&json!({"dataBytes": [256]})).is_err());
    assert!(terminal_input_bytes(&json!({"dataBytes": [-1]})).is_err());
}
```

- [ ] **Step 2: 运行测试并确认失败**

Run: `/c/Users/lx182/.cargo/bin/cargo.exe test -p orbit-vt snapshot_exposes_mouse_protocol_and_alternate_scroll_modes`
Expected: FAIL，缺少新增模式常量。

Run: `/c/Users/lx182/.cargo/bin/cargo.exe test -p orbit-ffi terminal_input_payload_preserves_utf8_and_raw_mouse_bytes`
Expected: FAIL，`terminal_input_bytes` 未定义。

- [ ] **Step 3: 实现模式位和字节解析**

在 `orbit-vt` 增加常量并映射 `TermMode`：

```rust
pub const MODE_MOUSE_SGR: u16 = 1 << 4;
pub const MODE_MOUSE_UTF8: u16 = 1 << 5;
pub const MODE_MOUSE_DRAG: u16 = 1 << 6;
pub const MODE_MOUSE_MOTION: u16 = 1 << 7;
pub const MODE_ALTERNATE_SCROLL: u16 = 1 << 8;
```

```rust
if mode.contains(TermMode::SGR_MOUSE) {
    mode_flags |= MODE_MOUSE_SGR;
}
if mode.contains(TermMode::UTF8_MOUSE) {
    mode_flags |= MODE_MOUSE_UTF8;
}
if mode.contains(TermMode::MOUSE_DRAG) {
    mode_flags |= MODE_MOUSE_DRAG;
}
if mode.contains(TermMode::MOUSE_MOTION) {
    mode_flags |= MODE_MOUSE_MOTION;
}
if mode.contains(TermMode::ALTERNATE_SCROLL) {
    mode_flags |= MODE_ALTERNATE_SCROLL;
}
```

在 `orbit-ffi` 的 `req_str` 附近增加：

```rust
fn terminal_input_bytes(payload: &Value) -> Result<Vec<u8>> {
    if let Some(value) = payload.get("dataBytes") {
        let values = value
            .as_array()
            .ok_or_else(|| anyhow!("dataBytes 必须是字节数组"))?;
        return values
            .iter()
            .map(|value| {
                let byte = value
                    .as_u64()
                    .ok_or_else(|| anyhow!("dataBytes 必须只包含 0–255 的整数"))?;
                u8::try_from(byte).map_err(|_| anyhow!("dataBytes 必须只包含 0–255 的整数"))
            })
            .collect();
    }
    Ok(req_str(payload, "data")?.into_bytes())
}
```

`sendTerminalInput` 使用 `let data = terminal_input_bytes(&payload)?;`，并调用 `sess.send_input(data).await?`。重置终端序列同时关闭 `?1005`，避免中断应用遗留 UTF-8 鼠标模式。

- [ ] **Step 4: 运行 Rust 目标测试并确认通过**

Run: `/c/Users/lx182/.cargo/bin/cargo.exe test -p orbit-vt -p orbit-ffi`
Expected: 所有目标 crate 测试 PASS。

### Task 2: Dart 快照、输入队列与鼠标编码器

**Files:**
- Modify: `app/lib/models/orbit_models.dart:625-629,718-720`
- Modify: `app/lib/state/workbench_controller.dart:1458-1494`
- Create: `app/lib/utils/terminal_mouse.dart`
- Create: `app/test/terminal_mouse_encoder_test.dart`

- [ ] **Step 1: 写入编码器失败测试**

```dart
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/utils/terminal_mouse.dart';

void main() {
  test('encodes SGR press, release, wheel, modifiers and coordinates', () {
    String encoded(int button, {bool release = false}) => ascii.decode(
          encodeTerminalMouse(
            button: button,
            column: 300,
            row: 120,
            encoding: TerminalMouseEncoding.sgr,
            release: release,
          )!,
        );
    expect(encoded(0), '\x1b[<0;300;120M');
    expect(encoded(2, release: true), '\x1b[<2;300;120m');
    expect(encoded(64), '\x1b[<64;300;120M');
    expect(encoded(65 + 16 + 8), '\x1b[<89;300;120M');
  });

  test('encodes legacy raw bytes and UTF8 extended coordinates', () {
    expect(
      encodeTerminalMouse(
        button: 2,
        column: 100,
        row: 90,
        encoding: TerminalMouseEncoding.normal,
        release: true,
      ),
      [27, 91, 77, 35, 132, 122],
    );
    expect(
      encodeTerminalMouse(
        button: 0,
        column: 300,
        row: 120,
        encoding: TerminalMouseEncoding.utf8,
      ),
      [27, 91, 77, 32, ...utf8.encode(String.fromCharCode(332)), ...utf8.encode(String.fromCharCode(152))],
    );
    expect(
      encodeTerminalMouse(
        button: 0,
        column: 300,
        row: 120,
        encoding: TerminalMouseEncoding.normal,
      ),
      isNull,
    );
  });
}
```

- [ ] **Step 2: 运行测试并确认失败**

Run: `flutter test test/terminal_mouse_encoder_test.dart`
Expected: FAIL，目标工具文件不存在。

- [ ] **Step 3: 创建完整编码器**

```dart
import 'dart:convert';

enum TerminalMouseEncoding { normal, utf8, sgr }

List<int>? encodeTerminalMouse({
  required int button,
  required int column,
  required int row,
  required TerminalMouseEncoding encoding,
  bool release = false,
}) {
  if (button < 0 || column < 1 || row < 1) return null;
  if (encoding == TerminalMouseEncoding.sgr) {
    return ascii.encode('\x1b[<${button};${column};${row}${release ? 'm' : 'M'}');
  }

  final wireButton = release ? (button & ~3) | 3 : button;
  final values = [wireButton + 32, column + 32, row + 32];
  final limit = encoding == TerminalMouseEncoding.utf8 ? 2047 : 255;
  if (values.any((value) => value > limit)) return null;

  final bytes = <int>[27, 91, 77];
  for (final value in values) {
    if (encoding == TerminalMouseEncoding.utf8 && value > 127) {
      bytes.addAll(utf8.encode(String.fromCharCode(value)));
    } else {
      bytes.add(value);
    }
  }
  return bytes;
}
```

- [ ] **Step 4: 扩展 Dart 快照和共用输入队列**

为 `ViewportSnapshot` 添加与 Rust 相同的位常量及访问器：

```dart
static const int modeMouseSgr = 1 << 4;
static const int modeMouseUtf8 = 1 << 5;
static const int modeMouseDrag = 1 << 6;
static const int modeMouseMotion = 1 << 7;
static const int modeAlternateScroll = 1 << 8;

bool get mouseReport => (modeFlags & modeMouseReport) != 0;
bool get mouseSgr => (modeFlags & modeMouseSgr) != 0;
bool get mouseUtf8 => (modeFlags & modeMouseUtf8) != 0;
bool get mouseDrag => (modeFlags & modeMouseDrag) != 0;
bool get mouseMotion => (modeFlags & modeMouseMotion) != 0;
bool get alternateScroll => (modeFlags & modeAlternateScroll) != 0;
```

将 `WorkbenchController.sendInput` 的队列主体提取为 `_enqueueTerminalInput(String sessionId, int byteCount, Map<String, dynamic> payload)`。字符串路径传入 UTF-8 长度和原 `data` 字段；新增：

```dart
Future<void> sendInputBytes(String sessionId, List<int> data) {
  if (data.isEmpty || data.any((byte) => byte < 0 || byte > 255)) {
    return Future.value();
  }
  return _enqueueTerminalInput(sessionId, data.length, {
    'sessionId': sessionId,
    'dataBytes': List<int>.from(data),
    'scrollToBottom': false,
  });
}
```

共用队列保持原会话状态检查、2 MiB 上限、`_inputTail` 顺序、错误状态和 pending 字节扣减逻辑。

- [ ] **Step 5: 运行编码器与现有输入测试**

Run: `flutter test test/terminal_mouse_encoder_test.dart test/terminal_spacebar_input_test.dart`
Expected: 编码器测试和既有输入测试全部 PASS。

### Task 3: Widget 回归测试先行

**Files:**
- Modify: `app/test/terminal_spacebar_input_test.dart:14-94` 及文件末尾测试组

- [ ] **Step 1: 扩展测试桥和快照参数**

在测试文件添加 `import 'dart:convert';`，让 `_InputTestBridge` 记录 `dataBytes`：

```dart
final List<List<int>> sentByteInputs = [];
final List<String> methods = [];
```

在 `invoke` 首行记录 `methods.add(method)`，并在 `sendTerminalInput` 分支中区分：

```dart
final bytes = payload['dataBytes'];
if (bytes is List) {
  sentByteInputs.add(List<int>.from(bytes));
} else {
  sentInputs.add(payload['data'] as String? ?? '');
}
sentInputPayloads.add(Map<String, dynamic>.from(payload));
```

为 `_emptySnapshot` 和 `_createSession` 添加可选 `int modeFlags = 0`，在头部偏移 26 写入 `modeFlags`。新增 `_pumpMouseViewport`，用现有 `MaterialApp`、`buildOrbitTheme`、500×260 `SizedBox` 和 `TerminalViewport` 完成挂载。

- [ ] **Step 2: 写入 tmux 滚轮和本地回退失败测试**

新增测试并使用 `tester.sendEventToBinding` 发送真实 `PointerScrollEvent`：

```dart
testWidgets('tmux SGR wheel is sent to SSH instead of local scrollback', (tester) async {
  final env = await _createSession(
    modeFlags: ViewportSnapshot.modeMouseReport | ViewportSnapshot.modeMouseSgr,
  );
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    env.ctrl.dispose();
  });
  await _pumpMouseViewport(tester, env);
  final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);

  await tester.sendEventToBinding(PointerScrollEvent(position: origin, scrollDelta: const Offset(0, -20)));
  await tester.sendEventToBinding(PointerScrollEvent(position: origin, scrollDelta: const Offset(0, 20)));
  await tester.pump();

  expect(env.bridge.sentByteInputs.map(ascii.decode), ['\x1b[<64;1;1M', '\x1b[<65;1;1M']);
  expect(env.bridge.scrollPayloads, isEmpty);
  expect(env.bridge.sentInputPayloads.every((p) => p['scrollToBottom'] == false), isTrue);
});
```

另写普通模式测试，依次发送 `dy=-20`、`dy=20`、`dy=0`、`dx=20`，断言本地 delta 为 `[3, -3]` 且没有远端输入。备用屏幕测试设置 `modeAltScreen | modeAlternateScroll | modeAppCursor`，断言上/下滚分别发送三次 `\x1bOA` / `\x1bOB`。

- [ ] **Step 3: 写入点击、移动、释放和 Shift 旁路失败测试**

用 `TestPointer(1, PointerDeviceKind.mouse)` 发送按下、移动和抬起。SGR+1002 模式下断言：

- 按下首字节序列是 `\x1b[<0;1;1M`。
- 跨单元格移动包含 `\x1b[<32;`，同一单元格重复移动不新增输入。
- 释放以 `m` 结束，按钮码仍为 0。
- `methods` 不含 `setTerminalSelection` 或本地清除选区调用。

SGR+1003 模式下发送无按钮 hover，断言按钮码为 `3 + 32`；SGR+1000 模式下 hover 不发送。按住 Ctrl 或 Alt 时滚轮分别增加 16 或 8。鼠标上报模式按住 Shift 滚动必须回到 `scrollTerminal`，不发送鼠标字节。

- [ ] **Step 4: 运行测试并确认行为断言失败**

Run: `flutter test test/terminal_spacebar_input_test.dart`
Expected: 新增鼠标测试 FAIL，当前实现只调用本地 `scrollTerminal`，没有鼠标字节和移动上报。

### Task 4: 实现 Flutter 鼠标事件分派

**Files:**
- Modify: `app/lib/widgets/terminal_viewport.dart:96-125,178-200,834-849,1184-1443,1688-1693`
- Import: `app/lib/utils/terminal_mouse.dart`

- [ ] **Step 1: 添加鼠标状态和编码方法**

维护活动指针按钮、最后上报单元格和已上报手势状态。实现：

```dart
bool _shouldReportMouse(PointerDeviceKind? kind) {
  return kind == PointerDeviceKind.mouse &&
      widget.pane.state == 'running' &&
      (_snapshot?.mouseReport ?? false) &&
      !HardwareKeyboard.instance.isShiftPressed;
}

int _mouseModifiers(int button) {
  final hw = HardwareKeyboard.instance;
  if (hw.isAltPressed || widget.virtualAlt) button |= 8;
  if (hw.isControlPressed || widget.virtualCtrl) button |= 16;
  return button;
}

void _sendMouseEvent(int button, int row, int col, {bool release = false}) {
  final snap = _snapshot;
  if (snap == null || !snap.mouseReport) return;
  final encoding = snap.mouseSgr
      ? TerminalMouseEncoding.sgr
      : snap.mouseUtf8
          ? TerminalMouseEncoding.utf8
          : TerminalMouseEncoding.normal;
  final bytes = encodeTerminalMouse(
    button: _mouseModifiers(button),
    column: col + 1,
    row: row + 1,
    encoding: encoding,
    release: release,
  );
  if (bytes == null) return;
  unawaited(widget.controller.sendInputBytes(widget.pane.sessionId, bytes));
}
```

按钮映射只处理左键 0、中键 1、右键 2；移动增加 32，无按钮 1003 移动使用 3。记录按下按钮供释放和取消使用，最后单元格用于去重，窗格切换时清空。

- [ ] **Step 2: 接入原始 Listener**

在现有 `Listener` 增加 `onPointerMove`、`onPointerUp`、`onPointerCancel`。按下时上报并请求终端焦点；移动按 1002/1003 模式过滤；释放和取消使用记录按钮。滚轮处理使用：

```dart
final delta = signal.scrollDelta;
final button = delta.dy < 0
    ? 64
    : delta.dy > 0
        ? 65
        : delta.dx < 0
            ? 66
            : delta.dx > 0
                ? 67
                : null;
```

鼠标上报时发送对应事件；否则仅处理非零垂直位移。备用屏幕+1007 使用应用光标对应的三个方向键序列，其他情况保留 `deltaLines = dy > 0 ? -3 : 3`。

- [ ] **Step 3: 阻止本地手势重复消费**

已上报鼠标的 `onTapDown/onTapUp/onPanStart/onPanEnd/onPanCancel/onTapCancel` 不执行本地选区、链接或复制逻辑。右键上报时不调用 `onSecondaryTapDown`；Shift 按下时恢复本地选区、滚轮和菜单。手势结束后再清理“已上报手势”状态，避免原始 `onPointerUp` 先执行而导致 `onTapUp` 重复清除选区。触摸分支保持原逻辑。

鼠标上报且无 Shift 旁路时使用基础鼠标光标，避免显示文本选择光标；Shift 状态变化时刷新该光标。

- [ ] **Step 4: 运行相关 Widget 和编码器测试**

Run: `flutter test test/terminal_mouse_encoder_test.dart test/terminal_spacebar_input_test.dart test/terminal_link_and_copy_test.dart`
Expected: 全部 PASS，包括原有触摸滚动、链接、选区和复制测试。

### Task 5: 完整验证与交付检查

**Files:**
- Verify all modified files above.

- [ ] **Step 1: 格式化和静态分析**

Run: `dart format lib/utils/terminal_mouse.dart lib/models/orbit_models.dart lib/state/workbench_controller.dart lib/widgets/terminal_viewport.dart test/terminal_mouse_encoder_test.dart test/terminal_spacebar_input_test.dart`
Run: `flutter analyze`
Expected: 无新增分析错误；若工作区已有错误，记录并区分。

Run: `/c/Users/lx182/.cargo/bin/cargo.exe fmt --check`
Expected: PASS；若仅目标文件需要格式化，运行 `cargo fmt` 后重新检查差异。

- [ ] **Step 2: 完整测试**

Run: `flutter test`
Expected: 全部 Flutter 测试 PASS。

Run: `/c/Users/lx182/.cargo/bin/cargo.exe test --workspace`
Expected: 全部 Rust 工作区测试 PASS。

- [ ] **Step 3: 构建与工作区检查**

Run: `flutter build windows --debug`
Expected: Windows 调试构建成功，验证真实 FFI 与 Dart 交付组合可构建。

Run: `git status --short` 和 `git diff --check`
Expected: 无空白错误；仅保留用户原有修改和本任务文件，没有测试日志或临时产物。

- [ ] **Step 4: 真实 tmux 场景**

如果已有可用 SSH 主机，执行 `tmux new -A -s orbit-mouse` 和 `tmux set -g mouse on`，验证滚轮进入并滚动 copy-mode、点击切换 pane、拖动选择。没有可用主机时明确标记真实远端场景未验证，不用单元测试冒充实机结果。
