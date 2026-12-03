# Ubuntu 与 Android 终端快捷键横向滚动适配设计

## 目标与范围

延续 Windows 终端底部快捷键栏的交互：按钮超出可视区域后，Ubuntu 支持鼠标垂直滚轮转横向滚动、原生横向滚动及鼠标拖拽；Android 保留触摸滑动，并支持外接鼠标的上述操作。滚动事件不得传递给终端内容区。

本次仅修改共用快捷键栏及其测试，不移植整套桌面布局，不增加隐藏/唤出功能，不改变按钮发送的终端字节。

## 方案

采用按输入设备适配的共用 Flutter 组件，不复制 Ubuntu 或 Android 专用视图。相比按操作系统增加分支，该方式可同时覆盖外接鼠标设备，并保持已有触摸行为；相比三端原生实现，改动和维护成本更低。

将 `_DesktopExtraKeysScrollView` 提取为 `widgets/terminal_extra_keys_scroll.dart` 中的 `TerminalExtraKeysScrollView`，保留独立 `ScrollController`，让输入测试可以直接构造该组件。移除鼠标事件的桌面平台限制，并在现有滚动行为的设备集合中补充鼠标。触摸、触控板和手写笔继续使用 Flutter 原有配置。

垂直鼠标滚轮只在没有原生横向位移时转换为横向位移；位移限制在内容边界内。事件通过现有 `pointerSignalResolver` 消费，避免触发终端回滚。原生横向位移继续交给 `ListView`。未连接滚动控制器或无需滚动时保持安全，无额外平台通道或运行时错误分支。

## 测试与验收

先补充共用快捷键栏的鼠标和触摸回归测试，验证 Android 所需的鼠标操作在当前实现下失败。随后实现共用交互并验证：

1. 垂直滚轮改变横向偏移，边界不溢出，且不调用 `scrollTerminal`。
2. 鼠标拖拽、触摸拖拽和原生横向滚动可用。
3. `flutter analyze` 与完整 `flutter test` 通过。
4. 使用现有打包脚本生成并校验 Ubuntu DEB，使用 Android Rust 构建脚本和 Flutter 生成 arm64 release APK。

不提交或推送 Git，不触发 GitHub 云端工作流，保留工作区其他修改。
