# 剑来（Graphite Orbit）— Rust + Flutter 桌面版（SSH / SFTP）

基于 **Rust 异步核心（`russh` + `russh-sftp` + `alacritty_terminal` + `rusqlite`）** 与 **Flutter Windows/Linux 原生桌面 UI** 构建的轻量级 SSH / SFTP 终端工作台（Android 端同样可用）。

> macOS 目录仅保留 Flutter 工程骨架，缺少 Rust FFI 动态库构建与系统密钥环集成，尚未作为发布目标。

## 核心架构优势

- **无头终端状态机（Zero-Backlog）**：VT/ANSI 解析运行在 Rust 后台任务，窗口最小化或切走标签页时仅在内存中更新字符网格、零 UI 绘制且绝不因积压憋停远端命令；唤醒时通过同步 FFI 一次性拉取扁平 `ViewportSnapshot` 单帧直出。
- **单 TCP 连接多路复用**：在终端内打开 SFTP 抽屉直接复用当前 SSH 连接通道，无需二次握手与重复认证。
- **单进程原生窗口**：无 Chromium 多进程冻结与表面驱逐问题，Windows Runner 内置 `WM_POWERBROADCAST` / `WM_WTSSESSION_CHANGE` 唤醒重绘守护。

## 目录结构

```text
G:\code\termius-app-flutter
├── rust/                    # Rust Workspace（orbit-core / orbit-vt / orbit-ssh / orbit-local / orbit-sftp / orbit-sync / orbit-ffi）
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

版本默认取自 `app/pubspec.yaml` 的前三段，例如 `1.0.0+1` 打成 `Graphite-Orbit-1.0.0-x64.msi`（安装包产品名、开始菜单与桌面快捷方式及桌面窗口标题统一显示为 **剑来**）。正式发布请使用 GitHub Actions 的 **Release Linux, Android & Windows** 工作流，它会自动递增版本、创建标签并统一发布三个平台的包。安装包支持覆盖安装同版本或升级较早版本，安装到 `Program Files\Graphite Orbit` 并兼容保留现有本地配置，自动创建桌面与开始菜单非通告快捷方式，且配置一致的 `AppUserModelID` 以支持固定到 Windows 任务栏。

## Linux 构建、运行与打包（amd64 DEB）

在 Ubuntu / Debian（或 Windows 下的 WSL2 Ubuntu）中先安装原生构建依赖：

```bash
sudo apt-get update
sudo apt-get install -y \
  clang cmake dpkg-dev libayatana-appindicator3-dev \
  libgtk-3-dev liblzma-dev libssl-dev ninja-build pkg-config
```

本地开发调试与运行（CMake 会自动将 `liborbit_ffi.so` 与 `app_icon.png` 打包到 bundle 目录）：

```bash
# 1. 运行 Rust 单元测试并编译动态库 (liborbit_ffi.so)
cd rust
cargo test --workspace
cargo build -p orbit-ffi --release

# 2. 运行 Flutter 静态分析、测试并启动 Linux 桌面版
cd ../app
flutter analyze
flutter test
flutter build linux --release
./build/linux/x64/release/bundle/graphite_orbit
```

一键打包 Linux amd64 `.deb`（同时生成 `.deb.sha256` 校验文件；在 WSL2 挂载盘上会自动复制到原生临时目录构建；若尚未安装原生 Linux Flutter SDK，可追加 `--install-flutter`）：

```bash
cd app
bash scripts/build_linux_deb.sh
```

> 提示：Linux 桌面端通过 D-Bus `org.freedesktop.secrets`（GNOME Keyring / KWallet / KeePassXC）保护本机加密主密钥；在无密钥环守护进程的环境（如精简 WSL）下会安全降级为“凭据加密不可用”，不会明文保存密码。

## Android 构建与运行

```bash
# Linux/macOS 主机交叉编译 Rust FFI 动态库到 arm64-v8a 和 x86_64
cd /path/to/termius-app-flutter/app
bash scripts/build_android_rust.sh --abis arm64-v8a,x86_64 --profile release

# 构建包含两个 ABI 的 Android APK 或 App Bundle
flutter build apk --debug --target-platform android-arm64,android-x64
flutter build appbundle --debug
flutter run -d android
```

Windows 主机仍可使用 `scripts/build_android_rust.ps1`。完整的版本规则、发版流程和 Android 签名 Secret 说明见 [`docs/release-versioning.md`](docs/release-versioning.md)。

## CNB 云原生构建（Windows / Android / Linux）

仓库内的 `.cnb.yml` 提供与 GitHub Actions 等价的三端打包：`main` push 走 `verify` + Android + Linux；
`v*` tag 出三端安装包并挂到 CNB Release；PR 只跑 `verify`；分支页「三端打包」按钮可手动触发。
Android / Linux 用 `.cnb/Dockerfile` 构建的镜像（Flutter 3.50.4、Android SDK 36 / NDK 28.2.13676358、
Rust、GTK 依赖），Windows 需要根组织接入一台在线的自托管 Windows 构建节点（标签含 `windows`）。
细节见 [`docs/release-versioning.md`](docs/release-versioning.md)。
