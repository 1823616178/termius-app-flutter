# 剑来（Graphite Orbit）— Rust + Flutter 桌面版（SSH / SFTP）

基于 **Rust 异步核心（`russh` + `russh-sftp` + `alacritty_terminal` + `rusqlite`）** 与 **Flutter Windows/Linux/macOS 原生桌面 UI** 构建的轻量级 SSH / SFTP 终端工作台。

## 核心架构优势

- **无头终端状态机（Zero-Backlog）**：VT/ANSI 解析运行在 Rust 后台任务，窗口最小化或切走标签页时仅在内存中更新字符网格、零 UI 绘制且绝不因积压憋停远端命令；唤醒时通过同步 FFI 一次性拉取扁平 `ViewportSnapshot` 单帧直出。
- **单 TCP 连接多路复用**：在终端内打开 SFTP 抽屉直接复用当前 SSH 连接通道，无需二次握手与重复认证。
- **单进程原生窗口**：无 Chromium 多进程冻结与表面驱逐问题，Windows Runner 内置 `WM_POWERBROADCAST` / `WM_WTSSESSION_CHANGE` 唤醒重绘守护。

## 目录结构

```text
G:\code\termius-app-flutter
├── rust/                    # Rust Workspace（orbit-core / orbit-vt / orbit-ssh / orbit-sftp / orbit-ffi）
├── app/                     # Flutter 桌面端（dart:ffi 零拷贝桥接 + 自绘终端视口 + SFTP 抽屉）
└── doc/                     # 架构设计与路线图文档
```

## 快速构建与运行

```powershell
# 1. 运行 Rust 单元测试并编译 Release 动态库 (orbit_ffi.dll)
$env:PATH = "$env:USERPROFILE\.cargo\bin;$env:PATH"
cd G:\code\termius-app-flutter\rust
cargo test --workspace
cargo build -p orbit-ffi --release

# 2. 运行 Flutter 静态分析、FFI 集成测试并构建 Windows 桌面版
cd G:\code\termius-app-flutter\app
flutter analyze
flutter test
flutter build windows --release

# 3. 直接启动可执行文件
.\build\windows\x64\runner\Release\graphite_orbit.exe
```

## 打包 Windows x64 MSI

在 Android Studio 的 PowerShell Terminal 中进入 Flutter 项目根目录 `app`，执行：

```powershell
.\scripts\build_windows_msi.ps1 -FlutterSdk 'C:\tools\flutter'
```

需要 Flutter、Rust MSVC 工具链、带 C++ 和 CMake 的 Visual Studio，以及 .NET SDK。首次运行时，脚本会把 WiX 5.0.2 装到项目的 `app/build/msi-tools`。如果 Flutter 已在 PATH 中，可以省略 `-FlutterSdk`。

脚本先用 Cargo 编译 x64 Release 版 `orbit_ffi.dll`，再编译 Flutter Windows Release，并从本次构建生成独立的安装文件目录。WiX 将程序、Flutter 资源、插件、Rust DLL 和 Visual C++ 运行库打进一个 MSI。脚本会从 MSI 中解出 Rust DLL，确认 SHA-256 与 Cargo 产物一致，再把安装包放到 `app/build/installers`。

版本默认取自 `app/pubspec.yaml` 的前三段，例如 `1.0.0+1` 打成 `Graphite-Orbit-1.0.0-x64.msi`（安装包产品名、开始菜单与桌面快捷方式及桌面窗口标题统一显示为 **剑来**）。发布更新时递增三段版本号，或显式传入 `-Version 1.0.1`。安装包支持覆盖安装同版本或升级较早版本，安装到 `Program Files\Graphite Orbit` 并兼容保留现有本地配置，自动创建桌面与开始菜单非通告快捷方式，且配置一致的 `AppUserModelID` 以支持固定到 Windows 任务栏。

## Android 构建与运行

```powershell
# 1. 交叉编译 Rust FFI 动态库（liborbit_ffi.so）到 android/app/src/main/jniLibs/arm64-v8a/
cd G:\code\termius-app-flutter\app
.\scripts\build_android_rust.ps1 -Abis arm64-v8a -Profile release

# 2. 构建 Android APK 或直接部署到已连接的 arm64 设备
flutter build apk --debug --target-platform android-arm64
flutter run -d android
```
