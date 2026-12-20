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

### Task 3 追加：Windows EXE 构建号与 MSI 交付

**RED（实际）：** 对现有 `build/windows/x64/runner/Release/graphite_orbit.exe` 读取 `VersionInfo` 的 `FileMajorPart`、`FileMinorPart`、`FileBuildPart`、`FilePrivatePart`，并断言四段为 `2.1.3.6`。实际版本为 `2.1.3.0`，断言以退出码 1 失败：`Expected EXE numeric version 2.1.3.6, got 2.1.3.0`。`pubspec.yaml` 为 `2.1.3+6`，构建脚本仅传 `--build-name`，未传构建号。

**最小修复：** 构建脚本从 pubspec 版本行解析可选 `+build`，缺失时使用 `0`；保留 `-Version` 和 MSI 三段版本逻辑，向 Flutter 增加 `--build-number`。Flutter 构建成功后立即读取 Release EXE 的数值四段版本，与 `$Version.$buildNumber` 不一致时终止脚本。

**重新验证（实际）：** 提交脚本和文档后，使用 PowerShell 7 原样运行 `pwsh.exe -NoProfile -ExecutionPolicy Bypass -File scripts/build_windows_msi.ps1 -FlutterSdk 'C:\tools\flutter'`，标准构建及脚本内 EXE 版本断言通过。独立读取 Release EXE 数值版本为 `2.1.3.6`，MSI 数据库 ProductVersion 为 `2.1.3`。新 MSI 大小为 `54,366,208 bytes`，SHA-256 为 `0a13e3dc43eb25c158dde78e17915d6490a41206d05362f084184035f75916e1`，独立 `Get-FileHash` 与 `.sha256` 完整校验行一致。`app/build` 下无 `.msi-*` 临时目录残留，生成物未进入提交。

#### 质量复审：构建号完整性与范围

**RED（实际）：** 使用内存版本行执行修复前解析逻辑，`version: 2.1.3+6-beta` 和 `version: 2.1.3+6.7` 均被静默解析为 `BuildNumber=6`，断言拒绝时以退出码 1 失败。`version: 2.1.3+65536` 被解析为 `65536` 并继续进入构建流程，未在预检阶段拒绝，范围断言同样以退出码 1 失败。未创建或修改真实 pubspec。

**最小修复：** pubspec 版本正则增加行尾约束，完整接受 `major.minor.patch` 或 `major.minor.patch+纯数字`。版本行存在但不完整匹配时显式 throw，即使传入 `-Version` 也不跳过该校验。构建号转换为整数后，在 Rust/Flutter 构建前验证范围为 `0..65535`；`-Version` 继续覆盖 MSI 三段版本，pubspec 构建号继续作为 EXE 第四段。

**预检 GREEN（实际）：** PowerShell 7 与 Windows PowerShell 5.1 的内存用例均通过：`2.1.3` 和 `2.1.3+6` 分别得到构建号 0 和 6；`2.1.3+6-beta`、`2.1.3+6.7` 因完整行校验被拒绝，`2.1.3+65536` 因范围校验被拒绝。额外验证 `-Version 2.2.0` 与 pubspec `2.1.3+6` 组合得到 MSI 三段版本 `2.2.0`、EXE 构建号 6。

**MSI 重新验证（实际）：** 提交后再次原样运行 PowerShell 7 标准构建命令并成功完成。独立核验 Release EXE 和 MSI File 表 `OrbitExecutable` 均为 `2.1.3.6`，ProductVersion 为 `2.1.3`。新 MSI 大小为 `54,366,208 bytes`，SHA-256 为 `617e2d66b43c1a897a639a79829e3996ec25799de27d45f60a2bf816f451c43d`，独立 `Get-FileHash` 与 sidecar 完整校验行一致。`app/build` 下无 `.msi-*` 临时目录残留，生成物未进入提交。
