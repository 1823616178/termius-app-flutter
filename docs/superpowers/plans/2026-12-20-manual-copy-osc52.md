# 手动复制模式 OSC 52 修复实施计划

**Goal:** 手动复制模式忽略远端程序通过 OSC 52 发出的自动剪贴板写入，划词复制模式继续接受这些事件。

**Architecture:** 在 `WorkbenchController._handleCoreEvent` 的 `terminalClipboard` 入口复用当前 `terminalCopyMode` 偏好进行过滤，保留现有会话、文本校验以及显式复制入口行为。

**Tech Stack:** Flutter、Dart、flutter_test。

## 范围

本次仅实施并提交 Task 1。版本升级、完整发布验证和 Windows 打包留待后续任务。

### Task 1: 按复制偏好过滤 OSC 52

**Files:**
- Test: `app/test/widget_test.dart`
- Test: `app/test/clipboard_history_test.dart`
- Modify: `app/lib/state/workbench_controller.dart`
- Plan: `docs/superpowers/plans/2026-12-20-manual-copy-osc52.md`

#### Step 1: 先修改回归测试

将 OSC 52 用例改名为 `manual mode ignores OSC 52 and select-to-copy accepts it`，保留未知会话断言，并覆盖：

1. 默认手动模式下，活动会话的 `manual-mode-must-ignore` 事件不得写系统剪贴板或记录历史。
2. 切换到 `TerminalCopyMode.selectToCopy` 后，现有 `tmux osc52 你好` 事件仍写一次系统剪贴板并显示提示。
3. 剪贴板历史 UI 用例在发出 OSC 52 事件前显式启用划词复制模式。

#### Step 2: 运行 RED 验证

Run: `flutter test test/widget_test.dart --plain-name 'manual mode ignores OSC 52 and select-to-copy accepts it'`

修复前实际结果：退出码 1；`Expected: empty`，`Actual: ['manual-mode-must-ignore']`。失败来自新增的手动模式剪贴板断言，证明测试能够复现缺陷。

#### Step 3: 最小实现

仅在 `terminalClipboard` 现有条件末尾追加：

```dart
preferences.terminalCopyMode == TerminalCopyMode.selectToCopy
```

完整条件：

```dart
if (sid != null &&
    text != null &&
    text.isNotEmpty &&
    _findPaneBySessionId(sid) != null &&
    preferences.terminalCopyMode == TerminalCopyMode.selectToCopy) {
```

不修改 `_handleCopy()`、Rust OSC 52 解析或其他复制入口。

#### Step 4: 运行 GREEN 与相关回归验证

Run: `flutter test test/widget_test.dart --plain-name 'manual mode ignores OSC 52 and select-to-copy accepts it'`

实际结果：`+1`，全部通过。

Run: `flutter test test/terminal_link_and_copy_test.dart test/clipboard_history_test.dart`

实际结果：`+9`，全部通过。

#### Step 5: 检查并提交

检查目标 diff 与 `git diff --check`，仅暂存上述四个文件，提交信息为 `fix: respect manual copy mode for OSC 52`。保留工作区已有生成插件文件修改，不纳入提交。
