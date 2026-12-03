# Compact Context Menu Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 缩小终端和 SFTP 右键菜单，前置常用终端操作，并保持全部功能与触屏点击目标。

**Architecture:** 在 `orbit_ui.dart` 统一菜单密度，通过 `defaultTargetPlatform` 与 `Theme.platform` 使用同一平台高度函数。调用点只调整宽度和终端项目顺序，动作分发代码不变。

**Tech Stack:** Flutter、Dart、flutter_test。

---

## 文件结构

- Modify: `app/lib/widgets/orbit_ui.dart:1920-2136` — 共用尺寸、密度和快捷键样式。
- Modify: `app/lib/widgets/terminal_pane.dart:125-191` — 终端宽度和项目顺序。
- Modify: `app/lib/widgets/sftp_page.dart:373-377`、`app/lib/widgets/sftp_drawer.dart:372-376` — SFTP 最小宽度。
- Modify: `app/lib/widgets/local_shell_picker.dart:92-97` — 显式保留 shell 选择器宽度。
- Create: `app/test/context_menu_compact_test.dart` — 共用组件尺寸与快捷键样式。
- Modify: `app/test/widget_test.dart:3255-3309` — 真实终端右键布局、顺序和动作测试。

本任务在当前工作区内联执行，不调用子代理，不自动提交或推送。

### Task 1: 固定紧凑布局和常用顺序

- [ ] **Step 1: 添加共用组件测试**

`context_menu_compact_test.dart` 先设置 `debugDefaultTargetPlatformOverride = TargetPlatform.windows` 并在 tearDown 恢复 null，再使用 `MaterialApp(theme: buildOrbitTheme(highContrast: false))` 和 `showOrbitContextMenu<String>` 显示 Copy 项目。短文本 Copy/F2 避免测试备用字体干扰宽度。真实渲染后断言：

```dart
final copy = find.text('Copy');
final row = find.ancestor(
  of: copy,
  matching: find.byType(AnimatedContainer),
).first;
expect(tester.getSize(row).height, 26);
final shortcut = find.text('F2');
expect(
  find.ancestor(
    of: shortcut,
    matching: find.byWidgetPredicate(
      (widget) =>
          widget is Container &&
          widget.padding ==
              const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
    ),
  ),
  findsNothing,
);
```

测试结束点击“复制”并断言菜单 Future 返回 `copy`。另设 `debugDefaultTargetPlatformOverride = TargetPlatform.android`，断言 `OrbitPopupMenuItem.height == 34`、`OrbitPopupMenuDivider.height == 9`，并在 tearDown 恢复 null。

- [ ] **Step 2: 添加终端真实右键测试**

在现有 `WorkbenchController reuses last terminal size and terminal reset menu restores focus` 测试打开菜单后、点击重置前加入：

```dart
double topOf(String key) => tester.getTopLeft(
  find.text(ctrl.strings.t(key)),
).dy;
expect(topOf('terminal.copy'), lessThan(topOf('terminal.paste')));
expect(topOf('terminal.paste'), lessThan(topOf('terminal.selectAll')));
expect(topOf('terminal.selectAll'), lessThan(topOf('terminal.sftp')));
expect(topOf('terminal.sftp'), lessThan(topOf('terminal.clear')));
expect(topOf('terminal.clear'), lessThan(topOf('terminal.reset')));
expect(topOf('terminal.reset'), lessThan(topOf('terminal.reconnect')));
final menu = find.byWidgetPredicate(
  (widget) => widget is ConstrainedBox && widget.constraints.maxWidth == 168,
);
expect(menu, findsOneWidget);
expect(tester.getSize(menu).width, 168);
```

- [ ] **Step 3: 确认测试在旧实现下失败**

Run: `cd app && flutter test test/context_menu_compact_test.dart`

Expected: FAIL，旧内部行高为 32，快捷键仍有装饰 Container。

Run: `cd app && flutter test test/widget_test.dart --plain-name 'WorkbenchController reuses last terminal size'`

Expected: FAIL，旧顺序中 SFTP 位于清屏之后，终端最大宽度不是 168。

### Task 2: 实现共用紧凑样式和终端顺序

- [ ] **Step 1: 统一共用菜单尺寸**

`showOrbitContextMenu` 默认参数改为 `minWidth = 168`、`maxWidth = 168`，避免内容取整再次撑宽。本地 shell 选择器显式使用 `minWidth: 242, maxWidth: 286` 保留宽菜单。新增：

```dart
double _contextMenuItemHeight(TargetPlatform platform) =>
    platform == TargetPlatform.android || platform == TargetPlatform.iOS
        ? 34
        : 28;
```

从 `flutter/foundation.dart` 额外导入 `defaultTargetPlatform`。菜单项 `height` 使用 `_contextMenuItemHeight(defaultTargetPlatform)`，build 使用 `_contextMenuItemHeight(Theme.of(context).platform)`；桌面内部高度 26、图标 13、文字 12、水平内边距 8、图标间距 7，触屏保持原值。

桌面分隔线高度为 7、垂直内边距 3，触屏保持 9 和 4。

快捷键分支替换为纯文本，不再创建装饰 Container：

```dart
if (widget.shortcut != null && widget.shortcut!.isNotEmpty) ...[
  const SizedBox(width: 8),
  Flexible(
    flex: 2,
    child: Text(
      widget.shortcut!,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: c.textMuted,
        fontSize: 10,
        fontFamily: 'JetBrains Mono',
      ),
    ),
  ),
],
```

更新组件文档中过时的“shortcut keycap”描述。

- [ ] **Step 2: 调整终端宽度、分组和顺序**

终端调用使用 `minWidth: 168, maxWidth: 168` 固定宽度，避免长标签和快捷键再次撑宽，超长标签沿用单行省略。链接操作保留在最前；其后依次是复制、粘贴、全选、SFTP、一个分隔线、清屏、重置、重连。保留全部 value、icon、label 和 switch 分支；仅移除 SFTP 项重复的 Ctrl+Shift+E 展示，不改变快捷键行为。SFTP 两个调用点的 `minWidth` 均改为 168。Flutter 的菜单宽度按 56px 步进取整，因此常用右键菜单使用固定 168px 约束；本地 shell 选择器显式保留 242–286px。

- [ ] **Step 3: 运行相关测试**

Run: `cd app && flutter test test/context_menu_compact_test.dart`

Run: `cd app && flutter test test/widget_test.dart --plain-name 'WorkbenchController reuses last terminal size'`

Run: `cd app && flutter test test/terminal_link_and_copy_test.dart`

Expected: 全部 PASS，重置和复制链接动作仍正常。

### Task 3: 验证交付

- [ ] **Step 1: 静态检查与完整测试**

Run: `cd app && flutter analyze lib/widgets/orbit_ui.dart lib/widgets/terminal_pane.dart lib/widgets/sftp_page.dart lib/widgets/sftp_drawer.dart test/context_menu_compact_test.dart test/widget_test.dart`

Run: `cd app && flutter test`

Expected: 本次涉及文件无分析问题，完整测试通过；若并行文件导致全量分析警告，单独报告而不修改。

- [ ] **Step 2: 构建 Windows 并检查工作区**

Run: `cd app && flutter build windows --release`

Run: `git status --short && git diff --check`

Expected: Windows 构建成功，无空白错误；保留外部并行修改，不提交。
