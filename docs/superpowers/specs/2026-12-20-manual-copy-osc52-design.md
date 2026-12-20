# 手动复制模式 OSC 52 修复设计

## 目标与范围

手动复制模式下，tmux 等远端程序通过 OSC 52 发起的自动剪贴板写入不得生效；划词复制模式继续接受 OSC 52。显式复制按钮、右键菜单和快捷键保持现有行为。

本次发布 Windows x64 MSI，版本从 `2.1.2+5` 升为 `2.1.3+6`。

## 方案比较

采用 Flutter 控制器入口过滤：在 `WorkbenchController` 处理 `terminalClipboard` 时检查当前 `terminalCopyMode`。该位置已经持有最新偏好，改动最小，并同时覆盖 SSH 与本地终端事件。

在 Rust VT 层过滤需要把复制偏好同步到每个会话，增加跨层状态与生命周期处理；在各手势入口过滤则无法覆盖远端程序主动发送的 OSC 52，因此均不采用。

## 事件行为

`terminalClipboard` 事件仍按现有逻辑校验会话和文本。仅当偏好为 `TerminalCopyMode.selectToCopy` 时写入系统剪贴板、记录历史并显示提示；手动模式直接忽略事件，不写剪贴板、不记录历史、不显示复制提示。

本地选区及显式 `_handleCopy()` 不经过该事件过滤，维持原有行为。未知会话和空文本的现有忽略规则保持不变。

## 测试与验收

先调整 OSC 52 回归测试：默认手动模式下收到事件时断言没有剪贴板写入，确认测试在修复前失败；随后补上手动的忽略断言和划词模式的接受断言，再实施单行模式判断。

验证步骤：

1. OSC 52 目标测试及复制、剪贴板相关 Flutter 测试通过。
2. 完整 `flutter test` 与 `flutter analyze` 通过。
3. Rust 工作区测试通过，确认无跨层回归。
4. 更新 `pubspec.yaml` 和应用内默认版本；pubspec 版本行须完整匹配 `major.minor.patch` 或 `major.minor.patch+纯数字`，构建号范围为 `0..65535`；Windows Release EXE 数值四段版本应为 `2.1.3.6`，与 `2.1.3+6` 对应。
5. 使用 `scripts/build_windows_msi.ps1` 构建并核验 `Graphite-Orbit-2.1.3-x64.msi` 及 SHA-256 文件；MSI ProductVersion 保持三段版本 `2.1.3`。
6. 提交修复与发布版本变更，保留构建产物为本地交付文件。
