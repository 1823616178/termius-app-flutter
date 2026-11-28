# Graphite Orbit 界面切换与交互动效优化报告

主机侧栏和 SFTP 文件行在单击手势确认时立即发起连接或更新选中状态。工作区在切换终端标签时保留视口状态，导航、抽屉和目录动效响应系统的“减弱动态效果”设置。

## 一、原有交互瓶颈

| 体验问题 | 根因 |
| :--- | :--- |
| 主机或文件行单击慢半拍 | 同时注册 Flutter 的单击和双击识别器后，单击回调会等待约 300 ms 的双击判定。 |
| 服务器切换硬跳 | 工作区原先只有一个终端槽位，切换标签时重新挂载视口。 |
| 一级导航缺少方向 | 页面原先只在原位交叉淡入淡出。 |
| 快速轻点的下压反馈很弱 | 按下与抬起可能相隔不到一帧，缩放还未展开就回弹。 |
| 列表刷新生硬 | 列表和网格缺少入场编排，目录之间也缺少方向提示。 |

## 二、动效结构

```mermaid
flowchart TD
    Motion["OrbitMotion<br/>有界缓出、弹簧曲线、减弱动效"]
    Press["OrbitPressable<br/>快速轻点补压 50 ms，回弹 175 ms"]
    Stage["工作区导航<br/>保留终端视口，按标签顺序滑入"]
    Drawer["SFTP 抽屉<br/>裁剪可见宽度，拖拽实时调宽"]
    Tap["OrbitTapSerialTracker<br/>立即点选，320 ms 内识别同目标第二击"]
    Lists["OrbitStaggeredItem<br/>6、10 或 12 项，每项错开 16 ms"]

    Motion --> Press
    Motion --> Stage
    Motion --> Drawer
    Motion --> Lists
    Tap --> Lists
```

## 三、分模块实现

### 1. 曲线、触感与减弱动效

- `OrbitMotion.out` 使用 `Cubic(0.18, 1.0, 0.32, 1.0)`，用于透明度、圆角、阴影和尺寸等需要有界插值的属性。`OrbitMotion.spring` 使用 `Cubic(0.22, 1.14, 0.36, 1.0)`，用于缩放和位移。 [动效组件](../app/lib/widgets/orbit_ui.dart)
- `OrbitPressable` 在快速抬手且下压进度低于 `0.68` 时，用 50 ms 补至 `0.90` 的动画进度，再用 175 ms 回弹。缩放包装保留在组件树中，终端扩展键的满按比例为 `0.90`，并调用移动端 `HapticFeedback.lightImpact()`。 [按压实现](../app/lib/widgets/orbit_ui.dart) · [终端扩展键](../app/lib/widgets/terminal_pane.dart)
- 工具栏和按钮保留琥珀色高光。移动端默认使用快速减速的弹性滚动，桌面使用钳制滚动。启用减弱动效后，页面、列表、标签、抽屉及应用配置的菜单和弹窗直接显示目标状态，静态按压高光继续提供反馈，移动端滚动停在边界。 [应用主题](../app/lib/theme/orbit_theme.dart) · [全局滚动](../app/lib/widgets/orbit_ui.dart)

### 2. 终端标签、主机侧栏与导航

- 工作区用带稳定键的 `Offstage` 保留终端子树，并通过 `TickerMode` 和 `ExcludeFocus` 停用后台标签的动画和焦点。切换时按标签顺序从左侧或右侧滑入 11 px，时长 180 ms。拖拽期间立即对齐位移和命中区域。 [终端工作区](../app/lib/widgets/split_workspace.dart)
- 桌面 SFTP 抽屉用 `TweenAnimationBuilder` 插值可见宽度，并裁剪抽屉内容。开合时长为 200 ms，关闭期间内容随宽度一起收起。手动拖拽直接使用目标宽度。 [SFTP 抽屉布局](../app/lib/widgets/split_workspace.dart)
- 侧栏布局中的一级导航沿纵轴切换，底栏布局沿横轴切换，并配合轻微缩放和淡入淡出。顶部标签用 `Listener` 跟踪按压，实现 `0.97` 缩放，保留拖拽排序和边缘滚动。 [页面切换](../app/lib/main.dart) · [终端标签](../app/lib/widgets/workspace_tabs.dart)
- 侧栏单击命中已有会话时定位到具体终端窗格，优先选择运行中的会话。运行状态显示绿点，角标出现时短暂发光，当前窗格对应的主机显示金色指示条。独立的加号用于新建 SSH 连接。 [主机侧栏](../app/lib/widgets/host_sidebar.dart) · [标签激活](../app/lib/state/workbench_controller.dart)

### 3. SFTP 点选、目录过渡与列表入场

- SFTP 远端页面、终端抽屉和本地面板统一为单击选中。同一行在 320 ms 内接受第二次点击时执行打开动作，时间由单调时钟计算。`Ctrl`、`Shift` 和 `Meta` 参与多选时会重置双击判定。 [点击判定](../app/lib/widgets/orbit_ui.dart)
- 远端目录双击进入，可预览文件打开内置预览，其他远端文件进入下载流程。窄屏行保留下载按钮，并在操作菜单提供“打开目录”或“预览 / 编辑”。本地目录双击进入，本地文件双击由系统默认应用打开。上传使用独立的上传按钮、批量操作或拖放。 [远端页面](../app/lib/widgets/sftp_page.dart) · [抽屉](../app/lib/widgets/sftp_drawer.dart) · [本地面板](../app/lib/widgets/sftp_local_pane.dart)
- 目录层级按归一化后的路径组件计算，POSIX 根目录、Windows 盘符根目录和 UNC 共享根目录的深度均为零。进入更深目录时向上滑入，返回更浅目录时向下滑入。加载和空目录共用同一个过渡组件，本地目录加载只提交最新请求的结果。 [路径方向](../app/lib/utils/sftp_paths.dart)
- 交错入场按索引每项错开 16 ms。欢迎页最近和常用主机各最多 6 项，侧栏、已知主机指纹和 SFTP 列表最多 10 项，主机网格最多 12 项。列表项越过上限后立即显示，回到范围内时复用该行已有的 ticker。 [交错动画](../app/lib/widgets/orbit_ui.dart) · [欢迎页](../app/lib/widgets/welcome_view.dart) · [主机网格](../app/lib/widgets/hosts_page.dart)

## 四、验证结果

SFTP 复查修复了三处问题。Windows 本地面板通过系统盘符位图列出驱动器，打开面板时无需逐个访问卷。双栏依据服务器侧栏占用后的实际宽度布局，空间不足时显示单栏，恢复双栏后回到原本地目录。本地目录读取期间收到的刷新请求会合并，当前读取结束后再读取一次，使刚下载的文件出现在列表中。 [盘符枚举](../app/lib/utils/platform_file_io.dart) · [双栏布局](../app/lib/widgets/sftp_page.dart) · [目录刷新](../app/lib/widgets/sftp_local_pane.dart)

在 Windows 和 Flutter 3.50.1 下，修改前后分别顺序独立运行三次终端基准。每次测量 200×60 终端视口连续更新的 60 帧 Widget Pipeline。

| 指标 | 修改前 | 修改后 |
| :--- | :--- | :--- |
| 200×60 终端 Widget Pipeline 中位数 | 1.483 ms/frame | **1.438 ms/frame** |
| 三次基准范围 | 1.422–1.983 ms/frame | 1.409–1.800 ms/frame |
| 稳态 `viewportRebuilds` | 三次均为 0 | **三次均为 0** |
| Flutter 全量测试 | 39/39 通过 | **45/45 通过** |
| Flutter 静态分析 | 0 错误、0 警告、25 条 Material 弃用提示 | **无问题** |
| Windows Release 构建 | — | **通过** |

- 组件测试在单击后执行一次不推进模拟时间的 `pump()`，即可观察到 SSH 请求或 SFTP 选中状态。回归覆盖终端视口实例复用、分屏聚焦、会话退出后绿点消失、窄屏修饰键点选与菜单打开、根目录方向、列表项跨上限和减弱动效下的抽屉开合。 [回归测试](../app/test/widget_test.dart)
- 终端结果来自 Flutter 测试中的 60 帧计时，样本区间重叠。移动设备的物理触觉反馈和输入至屏幕的端到端延迟未实测。 [终端基准](../app/test/terminal_render_benchmark_test.dart)
- SDK 内置 Material 通过项目内的兼容入口集中导入，保留现有 Flutter 版本支持范围。独立 `material_ui` 包需要 Flutter 3.47 或以上。 [项目兼容入口](../app/lib/theme/flutter_material.dart) · [Flutter 迁移说明](https://docs.flutter.dev/release/breaking-changes/material-ui-and-cupertino-ui)

```powershell
cd app
flutter analyze --no-pub
flutter test --no-pub
flutter test --no-pub test/terminal_render_benchmark_test.dart
flutter build windows --release --no-pub
```
