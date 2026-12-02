# Linux DEB 构建脚本设计

## 目标与范围

新增 `app/scripts/build_linux_deb.sh`，在原生 x86_64 Linux 或 WSL2 中完成 Rust FFI、Flutter Linux Release 和 amd64 DEB 的一次性构建。脚本自包含，使用系统 `dpkg-deb`，不引入 Dart 打包依赖，也不改动应用功能。

## 方案

采用 Bash 编排现有 Cargo 和 Flutter 构建命令，再直接生成 Debian 包目录。相比 `flutter_to_debian`，此方案无需额外打包工具，并能精确控制 Rust 动态库与托盘图标；相比 CPack，不需要扩展 CMake 安装规则。

## 命令行与输出

- 可从任意工作目录调用，项目路径由脚本位置推导。
- `--version major.minor.patch` 覆盖版本；默认读取 `app/pubspec.yaml` 的 `version` 前三段。
- `--flutter-sdk PATH` 指定原生 Linux Flutter SDK；默认优先使用 `~/.local/opt/flutter`，不存在时再查找 `PATH`。发现包含 `dart.exe` 的 Windows SDK 时提前报错并提示指定 Linux SDK，避免 WSL 继承 Windows PATH 后执行 CRLF shell 脚本。
- `--install-flutter` 允许在 SDK 缺失时安装已验证的 Flutter 3.50.1 stable。默认安装到 `~/.local/opt/flutter`，与 `--flutter-sdk PATH` 同用时安装到指定路径。PATH 仅发现 Windows SDK 且未显式指定 `--flutter-sdk` 时，该选项改为安装到默认 Linux 路径；显式 Windows 路径仍然报错。
- 仅支持 `x86_64`/`amd64`，发现其他架构或缺少必要工具时提前报错。
- 最终文件为 `app/build/installers/Graphite-Orbit-<version>-amd64.deb`。
- 原生 Linux 的临时 staging 目录位于 `app/build`。WSL 中的 Windows 挂载目录（DrvFS/9p）不支持构建所需的 POSIX 权限操作，因此自动复制 `app/`、`rust/`（排除构建缓存）到 WSL 原生临时目录构建，再把 Rust 库和最终 DEB 复制回项目。临时目录在正常结束或失败时均清理；已有最终包仅在新包构建并验证成功后替换。根目录 `.gitattributes` 将 `app/scripts/*.sh` 固定为 LF，避免 Windows 检出后 WSL 执行失败。

## Flutter 环境检查与安装

1. 解析 SDK 路径中的符号链接，检查 `bin/flutter` 和原生 `bin/cache/dart-sdk/bin/dart`；包含 Windows `dart.exe`、缺少原生 Dart 或脚本无法执行时，在 Cargo 构建前报错。
2. 实际执行 `flutter --version` 和 `dart --version`，解析并显示 Flutter、Dart 版本和 SDK 路径。已有原生 Linux SDK 不要求重新下载；项目 Dart 约束由后续依赖解析保证。
3. 将所选 SDK 的 `bin` 放到脚本进程 PATH 前端，避免 `flutter doctor` 误用 Windows Flutter。执行 `flutter doctor -v` 输出诊断；Android、Chrome 等无关缺项不阻止 Linux DEB 构建，Linux 编译仍由现有 clang、CMake、Ninja、pkg-config 和 GTK/Ayatana 检查严格保证。
4. 只有指定 `--install-flutter` 且找不到可用 SDK 时才下载安装。安装前检查 curl、tar 和 xz，从 Flutter 官方地址下载 `flutter_linux_3.50.1-stable.tar.xz` 到临时目录，解压并验证后再移动到目标路径。
5. 默认构建和检查不安装 Flutter，不使用 sudo，不自动运行 apt，不修改 Windows SDK。安装目标已经存在但无效时直接报错，不自动删除或覆盖；有效安装直接复用。下载和解压临时目录在成功或失败后均清理。

验证包括：现有 Linux SDK 无需安装即可通过；默认 PATH 和显式 Windows SDK 均在编译前拒绝；未安装且未指定安装选项时给出安装提示；在空临时路径实际执行一次下载安装并运行版本与 doctor 检查；最后使用现有 SDK 完整构建 DEB。安装测试结束后删除临时 SDK，不卸载用户已有的 Flutter。

## 构建流程

1. 检查 Linux、amd64、Flutter、Cargo、`dpkg-deb` 及版本参数。
2. 执行 `cargo build -p orbit-ffi --release --target x86_64-unknown-linux-gnu`，记录 `liborbit_ffi.so` 的 SHA-256。
3. 执行 `flutter build linux --release --build-name <version>`。
4. 将本次 Flutter bundle 复制到独立的 DEB staging 目录，并显式加入本次 Cargo 构建的 `liborbit_ffi.so`，确保与 Dart FFI 首先搜索的可执行文件目录一致。
5. 复用项目现有 macOS PNG 图标，同时作为 Linux 托盘图标和系统应用图标，不新增重复图片资源。
6. 生成 Debian control 元数据和桌面入口，规范文件权限，构建 DEB。
7. 验证成功后移动到 `app/build/installers`。

## 包内布局

- `/opt/graphite-orbit/`：Flutter 可执行文件、`data/`、`lib/`、Rust 动态库和 `app_icon.png`。
- `/usr/bin/graphite-orbit`：指向实际可执行文件的启动入口。
- `/usr/share/applications/com.graphite.orbit.graphite_orbit.desktop`：使用 Graphite Orbit 名称、应用图标及与 runner 一致的 `StartupWMClass`。
- `/usr/share/icons/hicolor/256x256/apps/com.graphite.orbit.graphite_orbit.png`：桌面环境应用图标。

DEB control 至少包含包名、版本、架构、维护者、安装大小和简介。共享库依赖根据构建机上的二进制依赖生成，避免硬编码仅适用于某一代 Ubuntu 的库包名称。普通文件和目录使用标准权限，可执行入口保留执行权限，包内所有者统一为 root。

## 错误处理

启用严格 Bash 错误处理和管道失败传播。外部命令失败时保留其原始输出并以非零状态退出。构建前检查输入和工具，构建后检查 bundle、Rust 动态库和图标是否存在；不静默跳过缺失的 FFI 动态库。临时目录通过 trap 清理。

## 验证

脚本自身执行以下检查：

- `dpkg-deb --info` 和包内容可读取，control 字段及架构正确。
- 包内存在可执行入口、桌面文件、应用图标、Flutter 资源和 Rust 动态库。
- 解包后的 `liborbit_ffi.so` 与 Cargo Release 产物哈希一致。
- 桌面文件的 Exec、Icon 和 `StartupWMClass` 与包内布局一致。

在可用 WSL2 Ubuntu 中补充执行：

1. `bash -n app/scripts/build_linux_deb.sh`。
2. 安装缺失的 Rust/Linux 构建依赖后，实际运行脚本生成 DEB。
3. 独立解包最终 DEB，重复检查元数据、文件布局和 Rust 动态库。
4. 若图形显示和系统依赖可用，执行安装后启动冒烟测试；若环境不支持 GUI，明确区分“包构建与结构验证通过”和“GUI 启动未验证”。

## 非目标

- 不生成 arm64 包，不做跨架构编译。
- 不添加 apt 仓库、签名、自动发布或升级服务。
- 不修改 Rust/Flutter 业务代码，不重构现有 Windows 或 Android 脚本。
