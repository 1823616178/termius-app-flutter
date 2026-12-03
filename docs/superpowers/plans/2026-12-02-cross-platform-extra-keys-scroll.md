# Cross-platform Extra Keys Scroll Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 让 Ubuntu 和 Android 的终端底部快捷键栏支持鼠标横向滚动，同时保留 Android 触摸滑动。

**Architecture:** 把现有桌面滚动组件提取为独立、无操作系统分支的 Flutter 组件，按指针类型统一处理输入。Android 使用 Material 触摸行为加鼠标支持；Ubuntu 保留现有 Windows 行为。

**Tech Stack:** Flutter、Dart、flutter_test、现有 Rust/Flutter Linux 与 Android 打包脚本。

---

## 文件结构

- Create: `app/lib/widgets/terminal_extra_keys_scroll.dart` — 共用横向滚动、滚轮转换及事件消费。
- Modify: `app/lib/widgets/terminal_pane.dart:886,941-1003` — 删除旧组件并引用共用组件。
- Create: `app/test/terminal_extra_keys_scroll_test.dart` — Android/Linux 鼠标及 Android 触摸指针事件测试。

本任务采用当前会话内联执行，不调用子代理，不自动提交或推送 Git。

### Task 1: 用平台输入测试固定预期行为

**Files:**
- Create: `app/test/terminal_extra_keys_scroll_test.dart`
- Test: `app/test/terminal_extra_keys_scroll_test.dart`

- [ ] **Step 1: 写入失败测试**

创建使用 `TerminalExtraKeysScrollView` 的测试。测试壳通过 `MaterialApp(theme: ThemeData(platform: platform))` 构造 Android/Linux 环境，宽度限制为 220，按钮使用固定宽度以便产生横向溢出。通过 `find.byType(Scrollable)` 读取偏移。

Android 鼠标测试包含：

```dart
final mouse = TestPointer(1, PointerDeviceKind.mouse);
await tester.sendEventToBinding(mouse.addPointer(location: tester.getCenter(list)));
await tester.sendEventToBinding(mouse.scroll(const Offset(0, 90)));
await tester.pump();
expect(scrollable.position.pixels, 90);
await tester.drag(list, const Offset(-80, 0), kind: PointerDeviceKind.mouse);
await tester.pump();
expect(scrollable.position.pixels, greaterThan(90));
```

Linux 使用相同事件验证滚轮与拖拽。Android 触摸测试执行 `tester.drag(list, const Offset(-100, 0))` 并断言偏移大于零；原生横向事件使用 `mouse.scroll(const Offset(60, 0))` 并断言横向偏移增加。

- [ ] **Step 2: 运行测试并确认失败**

Run: `cd app && flutter test test/terminal_extra_keys_scroll_test.dart`

Expected: FAIL，共用组件文件尚不存在，测试无法编译。

### Task 2: 提取组件并开放跨平台鼠标输入

**Files:**
- Create: `app/lib/widgets/terminal_extra_keys_scroll.dart`
- Modify: `app/lib/widgets/terminal_pane.dart:3,886,941-1003`
- Test: `app/test/terminal_extra_keys_scroll_test.dart`
- Test: `app/test/widget_test.dart:1584-1619`

- [ ] **Step 1: 提取现有滚动实现并移除桌面判断**

新组件使用如下接口和实现，完整保留现有边界与事件消费逻辑：

```dart
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

class TerminalExtraKeysScrollView extends StatefulWidget {
  const TerminalExtraKeysScrollView({super.key, required this.children});

  final List<Widget> children;

  @override
  State<TerminalExtraKeysScrollView> createState() =>
      _TerminalExtraKeysScrollViewState();
}

class _TerminalExtraKeysScrollViewState
    extends State<TerminalExtraKeysScrollView> {
  final _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollBy(double delta) {
    final position = _scrollController.position;
    if (!position.hasContentDimensions) return;
    final next = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (next == position.pixels) return;
    _scrollController.jumpTo(next);
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent ||
        event.scrollDelta.dx != 0 ||
        event.scrollDelta.dy == 0 ||
        !_scrollController.hasClients) {
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      _scrollBy(event.scrollDelta.dy);
    });
  }

  @override
  Widget build(BuildContext context) {
    final behavior = ScrollConfiguration.of(context);
    final dragDevices = <PointerDeviceKind>{
      ...behavior.dragDevices,
      PointerDeviceKind.mouse,
    };
    return Listener(
      onPointerSignal: _handlePointerSignal,
      child: ScrollConfiguration(
        behavior: behavior.copyWith(dragDevices: dragDevices),
        child: ListView(
          controller: _scrollController,
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          children: widget.children,
        ),
      ),
    );
  }
}
```

在 `terminal_pane.dart` 引入新组件，删除旧 `_DesktopExtraKeysScrollView` 与对应 State，调用改为：

```dart
child: TerminalExtraKeysScrollView(children: [/* 保持原有按钮不变 */]),
```

仅在 `terminal_pane.dart` 不再使用 `flutter/gestures.dart` 时删除该 import。

- [ ] **Step 2: 运行新旧滚动测试**

Run: `cd app && flutter test test/terminal_extra_keys_scroll_test.dart --plain-name 'Terminal extra keys'`

Run: `cd app && flutter test test/widget_test.dart --plain-name 'Desktop terminal extra keys'`

Expected: 所有测试 PASS，Windows 原有行为未回归。

### Task 3: 完整验证与平台构建

**Files:**
- Verify: `app/lib/widgets/terminal_extra_keys_scroll.dart`
- Verify: `app/lib/widgets/terminal_pane.dart`
- Verify: `app/test/terminal_extra_keys_scroll_test.dart`
- Verify: `app/test/widget_test.dart`

- [ ] **Step 1: 静态检查与完整 Flutter 测试**

Run: `cd app && flutter analyze`

Run: `cd app && flutter test`

Expected: 静态检查无问题，全部测试 PASS。

- [ ] **Step 2: 构建并校验 Ubuntu DEB**

Run: `cd app && WSL_UTF8=1 wsl.exe -d Ubuntu-26.04 -- bash -lc 'cd /mnt/g/code/termius-app-flutter/app && bash scripts/build_linux_deb.sh'`

Expected: 退出码 0，生成 `app/build/installers/Graphite-Orbit-1.0.0-amd64.deb`，脚本内 DEB 内容与 Rust 动态库校验通过。

- [ ] **Step 3: 构建 Android arm64 release APK**

Run: `cd app && powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/build_android_rust.ps1 -Abis arm64-v8a -Profile release`

Run: `cd app && flutter build apk --release --target-platform android-arm64`

Expected: 退出码 0，生成 `app/build/app/outputs/flutter-apk/app-release.apk`。若没有连接的 Android 设备，只报告构建验证，不宣称已在设备上人工测试。

- [ ] **Step 4: 检查最终工作区**

Run: `git status --short`

Expected: 仅列出本次组件、调用、测试、设计和计划文档以及预先存在的外部修改；不删除构建产物目录中已有文件，不提交或推送。
