# Linux DEB Build Script Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 新增一个可在 x86_64 Linux/WSL2 中构建、打包并校验 Graphite Orbit amd64 DEB 的 Bash 脚本。

**Architecture:** 单个 Bash 脚本依次调用 Cargo、Flutter 和 Debian 工具。Flutter bundle、Rust FFI、桌面入口和图标进入独立 staging 目录，验证成功后才替换最终安装包。

**Tech Stack:** Bash、Cargo、Flutter Linux、CMake/Ninja/Clang、GTK3、Ayatana AppIndicator、dpkg-deb、dpkg-shlibdeps。

---

## 文件结构

- Create: `app/scripts/build_linux_deb.sh` — 参数解析、预检、Rust/Flutter 构建、DEB staging、依赖生成和包校验。
- 不修改应用业务代码、Linux CMake、pubspec 或现有 Windows/Android 脚本。
- 测试使用命令行黑盒断言、真实 WSL 构建和独立解包，不新增测试脚手架文件。

### Task 1: 构建与打包脚本

**Files:**
- Create: `app/scripts/build_linux_deb.sh`
- Read: `app/pubspec.yaml`
- Read: `rust/Cargo.toml`

- [ ] **Step 1: 运行 CLI 黑盒测试，确认实现前失败**

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
script=/mnt/g/code/termius-app-flutter/app/scripts/build_linux_deb.sh
bash "$script" --help | grep -F -- "--flutter-sdk"
if bash "$script" --version invalid; then
  echo "invalid version unexpectedly succeeded" >&2
  exit 1
fi
'
```

Expected: FAIL，错误包含 `No such file or directory`，因为脚本尚不存在。

- [ ] **Step 2: 创建完整脚本**

写入 `app/scripts/build_linux_deb.sh`：

```bash
#!/usr/bin/env bash
set -Eeuo pipefail

readonly PACKAGE_NAME="graphite-orbit"
readonly APP_ID="com.graphite.orbit.graphite_orbit"
readonly RUST_TARGET="x86_64-unknown-linux-gnu"
readonly DEB_ARCH="amd64"
readonly INSTALL_DIR="/opt/graphite-orbit"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
app_dir="$(cd -- "$script_dir/.." && pwd -P)"
repo_root="$(cd -- "$app_dir/.." && pwd -P)"
rust_dir="$repo_root/rust"
build_dir="$app_dir/build"
output_dir="$build_dir/installers"
version=""
flutter_sdk=""
work_dir=""

usage() {
  cat <<'EOF'
Usage: bash scripts/build_linux_deb.sh [options]

Build Graphite Orbit for Linux x86_64 and package it as an amd64 DEB.

Options:
  --version major.minor.patch  Override the version from pubspec.yaml
  --flutter-sdk PATH          Use PATH/bin/flutter instead of PATH lookup
  -h, --help                  Show this help
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [[ -n "$work_dir" && -d "$work_dir" ]]; then
    rm -rf -- "$work_dir"
  fi
}
trap cleanup EXIT

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "required command '$1' was not found"
}

assert_file() {
  [[ -f "$1" ]] || die "required file was not found: $1"
}

assert_control_line() {
  grep -Fqx -- "$2" "$1" || die "DEB control is missing: $2"
}

while (($# > 0)); do
  case "$1" in
    --version)
      (($# >= 2)) || die "--version requires a value"
      version="$2"
      shift 2
      ;;
    --flutter-sdk)
      (($# >= 2)) || die "--flutter-sdk requires a path"
      flutter_sdk="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

if [[ -z "$version" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^version:[[:space:]]*([0-9]+\.[0-9]+\.[0-9]+) ]]; then
      version="${BASH_REMATCH[1]}"
      break
    fi
  done < "$app_dir/pubspec.yaml"
fi
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || \
  die "version must use three numeric parts, such as 1.2.3"

[[ "$(uname -s)" == "Linux" ]] || die "the DEB build must run on Linux"
[[ "$(uname -m)" == "x86_64" ]] || die "the DEB build requires x86_64 Linux"

if [[ -x "$HOME/.cargo/bin/cargo" ]]; then
  export PATH="$HOME/.cargo/bin:$PATH"
fi

if [[ -n "$flutter_sdk" ]]; then
  [[ -d "$flutter_sdk" ]] || die "Flutter SDK directory was not found: $flutter_sdk"
  flutter_sdk="$(cd -- "$flutter_sdk" && pwd -P)"
  flutter="$flutter_sdk/bin/flutter"
  [[ -f "$flutter" && -x "$flutter" ]] || die "Flutter executable was not found: $flutter"
else
  flutter="$(command -v flutter || true)"
  [[ -n "$flutter" ]] || die "Flutter was not found; use --flutter-sdk PATH"
fi

for tool in cargo cmake ninja clang clang++ pkg-config dpkg-deb dpkg-shlibdeps sha256sum grep readlink; do
  require_command "$tool"
done
pkg-config --exists gtk+-3.0 || die "GTK3 development files are required (libgtk-3-dev)"
if ! pkg-config --exists ayatana-appindicator3-0.1 && ! pkg-config --exists appindicator3-0.1; then
  die "Ayatana AppIndicator development files are required (libayatana-appindicator3-dev)"
fi

assert_file "$app_dir/pubspec.yaml"
assert_file "$rust_dir/Cargo.toml"
icon_source="$app_dir/macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png"
assert_file "$icon_source"

mkdir -p -- "$output_dir"
work_dir="$(mktemp -d "$build_dir/.deb-XXXXXXXX")"
payload_dir="$work_dir/payload"
app_install_dir="$payload_dir$INSTALL_DIR"
mkdir -p -- "$app_install_dir"

printf '[1/4] Building Rust %s Release\n' "$RUST_TARGET"
cargo build \
  -p orbit-ffi \
  --release \
  --target "$RUST_TARGET" \
  --manifest-path "$rust_dir/Cargo.toml" \
  --target-dir "$rust_dir/target"
rust_so="$rust_dir/target/$RUST_TARGET/release/liborbit_ffi.so"
assert_file "$rust_so"
rust_hash="$(sha256sum "$rust_so")"
rust_hash="${rust_hash%% *}"

printf '[2/4] Building Flutter Linux Release\n'
(
  cd -- "$app_dir"
  "$flutter" build linux --release --build-name "$version"
)
bundle_dir="$build_dir/linux/x64/release/bundle"
assert_file "$bundle_dir/graphite_orbit"
assert_file "$bundle_dir/lib/libflutter_linux_gtk.so"
assert_file "$bundle_dir/data/icudtl.dat"
[[ -d "$bundle_dir/data/flutter_assets" ]] || die "Flutter assets were not found in $bundle_dir"

printf '[3/4] Staging DEB payload\n'
cp -a -- "$bundle_dir/." "$app_install_dir/"
cp -- "$rust_so" "$app_install_dir/liborbit_ffi.so"
cp -- "$icon_source" "$app_install_dir/app_icon.png"

icon_dir="$payload_dir/usr/share/icons/hicolor/256x256/apps"
desktop_dir="$payload_dir/usr/share/applications"
bin_dir="$payload_dir/usr/bin"
mkdir -p -- "$icon_dir" "$desktop_dir" "$bin_dir"
cp -- "$icon_source" "$icon_dir/$APP_ID.png"
ln -s "$INSTALL_DIR/graphite_orbit" "$bin_dir/graphite-orbit"

cat > "$desktop_dir/$APP_ID.desktop" <<EOF
[Desktop Entry]
Type=Application
Version=1.0
Name=Graphite Orbit
Comment=SSH and SFTP terminal workbench
Exec=$INSTALL_DIR/graphite_orbit
Icon=$APP_ID
Terminal=false
Categories=System;TerminalEmulator;
Keywords=SSH;SFTP;Terminal;
StartupNotify=true
StartupWMClass=$APP_ID
EOF

find "$payload_dir" -type d -exec chmod 0755 {} +
find "$payload_dir" -type f -exec chmod 0644 {} +
chmod 0755 "$app_install_dir/graphite_orbit"

shlib_args=()
while IFS= read -r -d '' binary; do
  shlib_args+=("-e" "$binary")
done < <(find "$app_install_dir" -type f \( -name graphite_orbit -o -name '*.so' -o -name '*.so.*' \) -print0)
dependencies="$(dpkg-shlibdeps -O --ignore-missing-info "-l$app_install_dir" "-l$app_install_dir/lib" "${shlib_args[@]}")"
dependencies="${dependencies#shlibs:Depends=}"
[[ -n "$dependencies" && "$dependencies" != *$'\n'* ]] || die "could not generate valid shared-library dependencies"
read -r installed_size _ < <(du -sk "$payload_dir")

mkdir -p -- "$payload_dir/DEBIAN"
cat > "$payload_dir/DEBIAN/control" <<EOF
Package: $PACKAGE_NAME
Version: $version
Section: utils
Priority: optional
Architecture: $DEB_ARCH
Maintainer: Graphite Orbit
Installed-Size: $installed_size
Depends: $dependencies
Description: Graphite Orbit SSH and SFTP terminal
 Graphite Orbit is a lightweight desktop SSH and SFTP terminal workbench.
EOF

printf '[4/4] Building and checking the DEB\n'
deb_name="Graphite-Orbit-$version-$DEB_ARCH.deb"
stage_deb="$work_dir/$deb_name"
dpkg-deb --root-owner-group --build "$payload_dir" "$stage_deb"
dpkg-deb --info "$stage_deb" >/dev/null
dpkg-deb --contents "$stage_deb" >/dev/null

verify_dir="$work_dir/verify"
verify_control="$work_dir/verify-control"
mkdir -p -- "$verify_dir" "$verify_control"
dpkg-deb -x "$stage_deb" "$verify_dir"
dpkg-deb -e "$stage_deb" "$verify_control"
assert_control_line "$verify_control/control" "Package: $PACKAGE_NAME"
assert_control_line "$verify_control/control" "Version: $version"
assert_control_line "$verify_control/control" "Architecture: $DEB_ARCH"
assert_file "$verify_dir$INSTALL_DIR/graphite_orbit"
[[ -x "$verify_dir$INSTALL_DIR/graphite_orbit" ]] || die "the packaged application is not executable"
assert_file "$verify_dir$INSTALL_DIR/lib/libflutter_linux_gtk.so"
assert_file "$verify_dir$INSTALL_DIR/data/icudtl.dat"
[[ -d "$verify_dir$INSTALL_DIR/data/flutter_assets" ]] || die "the DEB is missing Flutter assets"
assert_file "$verify_dir$INSTALL_DIR/liborbit_ffi.so"
assert_file "$verify_dir$INSTALL_DIR/app_icon.png"
assert_file "$verify_dir/usr/share/icons/hicolor/256x256/apps/$APP_ID.png"
assert_file "$verify_dir/usr/share/applications/$APP_ID.desktop"
[[ -L "$verify_dir/usr/bin/graphite-orbit" ]] || die "the DEB is missing the /usr/bin launcher"
[[ "$(readlink "$verify_dir/usr/bin/graphite-orbit")" == "$INSTALL_DIR/graphite_orbit" ]] || \
  die "the /usr/bin launcher has an unexpected target"
grep -Fqx -- "Exec=$INSTALL_DIR/graphite_orbit" "$verify_dir/usr/share/applications/$APP_ID.desktop" || \
  die "the desktop entry has an unexpected Exec value"
grep -Fqx -- "Icon=$APP_ID" "$verify_dir/usr/share/applications/$APP_ID.desktop" || \
  die "the desktop entry has an unexpected Icon value"
grep -Fqx -- "StartupWMClass=$APP_ID" "$verify_dir/usr/share/applications/$APP_ID.desktop" || \
  die "the desktop entry has an unexpected StartupWMClass value"
packaged_hash="$(sha256sum "$verify_dir$INSTALL_DIR/liborbit_ffi.so")"
packaged_hash="${packaged_hash%% *}"
[[ "$packaged_hash" == "$rust_hash" ]] || die "the packaged Rust library does not match the Cargo Release build"

mv -f -- "$stage_deb" "$output_dir/$deb_name"
printf 'DEB: %s\n' "$output_dir/$deb_name"
printf 'Verified Rust library SHA-256: %s\n' "$rust_hash"
```

- [ ] **Step 3: 运行语法和 CLI 黑盒测试**

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
cd /mnt/g/code/termius-app-flutter/app
bash -n scripts/build_linux_deb.sh
bash scripts/build_linux_deb.sh --help | grep -F -- "--flutter-sdk"
if bash scripts/build_linux_deb.sh --version invalid; then
  echo "invalid version unexpectedly succeeded" >&2
  exit 1
fi
if bash scripts/build_linux_deb.sh --unknown; then
  echo "unknown option unexpectedly succeeded" >&2
  exit 1
fi
'
```

Expected: PASS；帮助包含 `--flutter-sdk`，非法版本和未知参数均非零退出。

### Task 2: WSL 真实构建

**Files:**
- Test: `app/scripts/build_linux_deb.sh`
- Output: `app/build/installers/Graphite-Orbit-1.0.0-amd64.deb`

- [ ] **Step 1: 安装 WSL 编译依赖**

```bash
wsl.exe -d Ubuntu-26.04 -u root -- apt-get update
wsl.exe -d Ubuntu-26.04 -u root -- apt-get install -y \
  build-essential cargo cmake ninja-build clang pkg-config git curl ca-certificates xz-utils \
  libgtk-3-dev libayatana-appindicator3-dev libssl-dev dpkg-dev desktop-file-utils
```

Expected: 安装成功；`cargo`、`cmake`、`ninja`、`clang`、`pkg-config` 和 `dpkg-shlibdeps` 均可执行。

- [ ] **Step 2: 准备独立 Linux Flutter SDK**

不得复用 `/mnt/c/tools/flutter` 的 Windows 缓存。使用与 Windows SDK `flutter.version.json` 相同的 3.50.1：

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
version=3.50.1
sdk_root="$HOME/.local/opt"
archive=/tmp/flutter_linux_3.50.1-stable.tar.xz
if [ ! -x "$sdk_root/flutter/bin/flutter" ]; then
  curl -fL "https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_${version}-stable.tar.xz" -o "$archive"
  mkdir -p "$sdk_root"
  tar -xJf "$archive" -C "$sdk_root"
  rm -f "$archive"
fi
"$sdk_root/flutter/bin/flutter" --version
'
```

Expected: 输出 Flutter 3.50.1 和 Linux Dart SDK，不改动 Windows Flutter SDK。

- [ ] **Step 3: 执行真实构建**

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
cd /mnt/g/code/termius-app-flutter/app
bash scripts/build_linux_deb.sh --flutter-sdk "$HOME/.local/opt/flutter"
'
```

WSL 实测补充：Windows 挂载目录中的 Rust `fs::copy`、`chmod` 和 CMake `configure_file` 均返回 `EPERM`。实现增加 WSL + DrvFS/9p 检测，将 `app/`、`rust/` 复制到原生临时工作区，排除 `app/build`、`.dart_tool`、插件 ephemeral 和 `rust/target`；Rust 库复制回源项目的 target 目录，最终 DEB 通过项目输出目录中的临时文件复制并重命名。原生 Linux 不使用该兼容路径。

WSL 的默认 PATH 可能优先命中 Windows Flutter SDK，其 CRLF `shared.sh` 会报 `$'\r': command not found`。脚本通过 `dart.exe` 识别 Windows SDK，在 Cargo 构建前提示用 `--flutter-sdk PATH` 指定原生 Linux SDK。默认 PATH 和显式 Windows SDK 两种调用均已验证会在编译前失败；使用 Linux SDK 的完整构建通过。

构建实测补充：Rust 需要 `libssl-dev`。`tray_manager` 使用的 `app_indicator_new` 在新版 Ayatana 中已弃用，Flutter 构建环境仅追加 `-Wno-error=deprecated-declarations`，保留警告但不提升为错误。`dpkg-shlibdeps` 需要在包含 Source 和 Package 两个 stanza 的临时 `debian/control` 所在目录运行；该分析 control 与最终 DEBIAN control 分离。

Expected: Cargo、Flutter 和 DEB 构建成功，最终输出 `DEB: /mnt/g/code/termius-app-flutter/app/build/installers/Graphite-Orbit-1.0.0-amd64.deb` 和 Rust SHA-256。若失败，保留原始错误，定位并修复本次流程问题后重新运行；不得跳过 FFI 或包校验。

### Task 3: 独立验证与清理

**Files:**
- Test: `app/build/installers/Graphite-Orbit-1.0.0-amd64.deb`
- Test: `app/scripts/build_linux_deb.sh`

- [ ] **Step 1: 独立解包并验证元数据、布局、权限和 FFI**

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
repo=/mnt/g/code/termius-app-flutter
deb="$repo/app/build/installers/Graphite-Orbit-1.0.0-amd64.deb"
check_dir="$(mktemp -d /tmp/graphite-orbit-deb-XXXXXXXX)"
trap '\''rm -rf "$check_dir"'\'' EXIT
dpkg-deb --info "$deb"
dpkg-deb --contents "$deb" >/dev/null
dpkg-deb -x "$deb" "$check_dir/root"
dpkg-deb -e "$deb" "$check_dir/control"
desktop-file-validate "$check_dir/root/usr/share/applications/com.graphite.orbit.graphite_orbit.desktop"
test -x "$check_dir/root/opt/graphite-orbit/graphite_orbit"
test -f "$check_dir/root/opt/graphite-orbit/data/icudtl.dat"
test -d "$check_dir/root/opt/graphite-orbit/data/flutter_assets"
test -f "$check_dir/root/opt/graphite-orbit/lib/libflutter_linux_gtk.so"
test -L "$check_dir/root/usr/bin/graphite-orbit"
cmp "$repo/rust/target/x86_64-unknown-linux-gnu/release/liborbit_ffi.so" \
  "$check_dir/root/opt/graphite-orbit/liborbit_ffi.so"
stat -c "%U:%G %a %n" \
  "$check_dir/root/opt/graphite-orbit/graphite_orbit" \
  "$check_dir/root/usr/share/applications/com.graphite.orbit.graphite_orbit.desktop"
'
```

Expected: control 显示 `Architecture: amd64`、`Version: 1.0.0`；桌面校验无错误；`cmp` 成功；可执行文件权限为 `755`，桌面文件为 `644`。

- [ ] **Step 2: 安装 DEB，并在 WSLg 可用时运行安装后的 GUI 冒烟测试**

已确认 WSL 中未预装 `graphite-orbit`，因此测试结束后可以移除测试安装：

```bash
wsl.exe -d Ubuntu-26.04 -u root -- apt-get install -y \
  /mnt/g/code/termius-app-flutter/app/build/installers/Graphite-Orbit-1.0.0-amd64.deb
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
check_dir="$(mktemp -d /tmp/graphite-orbit-run-XXXXXXXX)"
trap '\''rm -rf "$check_dir"'\'' EXIT
mkdir -p "$check_dir/home"
set +e
HOME="$check_dir/home" XDG_CONFIG_HOME="$check_dir/home/.config" \
  timeout 15s /usr/bin/graphite-orbit >"$check_dir/gui.log" 2>&1
status=$?
set -e
cat "$check_dir/gui.log"
if [ "$status" -ne 124 ]; then
  echo "GUI exited before the timeout with status $status" >&2
  exit 1
fi
'
```

Expected: apt 成功安装 DEB 及其运行依赖；若 WSLg 的 `DISPLAY=:0` 和 `WAYLAND_DISPLAY=wayland-0` 仍可用，安装后的 `/usr/bin/graphite-orbit` 进程保持运行至 15 秒超时，状态为 `124`，且日志无 Rust FFI 加载错误。若显示环境或运行库阻止测试，明确记录 GUI 未验证，不把该项描述为通过。

- [ ] **Step 3: 检查工作区并清理测试残留**

```bash
wsl.exe -d Ubuntu-26.04 -u root -- apt-get remove -y graphite-orbit
git status --short
wsl.exe -d Ubuntu-26.04 -- bash -lc '
find /mnt/g/code/termius-app-flutter/app/build -maxdepth 1 -name ".deb-*" -print
'
```

Expected: 测试安装被移除，没有遗留 `.deb-*` staging 目录；不触碰用户已有的源代码修改。保留最终 DEB 和被 `.gitignore` 排除的构建产物，删除本次测试产生的临时日志和解包目录。

---

## Flutter 环境检查与安装补充计划

以下任务在现有脚本上迭代。保持当前 main 工作区，不创建 worktree，不派生子代理，不执行 git commit。

### Task 4: 原生 Linux Flutter 环境检查

**Files:**
- Modify: `app/scripts/build_linux_deb.sh`
- Test: 命令行黑盒测试，不新增测试脚手架

- [ ] **Step 1: 先运行默认 SDK 选择的失败测试**

在 WSL 中用 Cargo 桩截断后续构建，只验证 Flutter 环境阶段：

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
cd /mnt/g/code/termius-app-flutter/app
cargo() { return 97; }
export -f cargo
set +e
output="$(bash scripts/build_linux_deb.sh 2>&1)"
status=$?
set -e
printf "%s\n" "$output"
[[ "$status" -eq 97 ]]
[[ "$output" == *"Flutter SDK: $HOME/.local/opt/flutter"* ]]
[[ "$output" == *"Flutter version: 3.50.1"* ]]
[[ "$output" == *"Dart version: 3.14.0"* ]]
[[ "$output" != *"not inside your current Flutter SDK"* ]]
'
```

Expected: FAIL；旧脚本默认选择 `/mnt/c/tools/flutter`，尚未选择并验证原生 SDK。随后验证显式 Windows SDK 仍在 Cargo 前失败：

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
cd /mnt/g/code/termius-app-flutter/app
cargo() { return 97; }
export -f cargo
set +e
output="$(bash scripts/build_linux_deb.sh --flutter-sdk /mnt/c/tools/flutter 2>&1)"
status=$?
set -e
printf "%s\n" "$output"
[[ "$status" -eq 1 ]]
[[ "$output" == *"Windows Flutter SDK detected"* ]]
[[ "$output" != *"Building Rust"* ]]
'
```

- [ ] **Step 2: 实现参数、SDK 选择和实际版本检查**

在脚本顶部增加：

```bash
readonly FLUTTER_INSTALL_VERSION="3.50.1"
readonly FLUTTER_INSTALL_CHANNEL="stable"
```

在 `work_dir=""` 附近增加：

```bash
install_flutter_requested=false
install_work_dir=""
```

帮助中增加：

```text
  --flutter-sdk PATH          Use or install a native Linux Flutter SDK at PATH
  --install-flutter           Install Flutter 3.50.1 stable if the SDK is missing
```

参数解析增加：

```bash
    --install-flutter)
      install_flutter_requested=true
      shift
      ;;
```

cleanup 开头增加：

```bash
  if [[ -n "$install_work_dir" && -d "$install_work_dir" ]]; then
    rm -rf -- "$install_work_dir"
  fi
```

将原来的 Flutter 选择块替换为以下逻辑。`install_flutter` 函数由 Task 5 定义；本任务测试不请求安装，因此不会提前调用它。

```bash
require_command readlink

if [[ -z "$flutter_sdk" && -x "$HOME/.local/opt/flutter/bin/flutter" ]]; then
  flutter_sdk="$HOME/.local/opt/flutter"
fi
if [[ -z "$flutter_sdk" ]]; then
  flutter="$(command -v flutter || true)"
  if [[ -n "$flutter" ]]; then
    flutter="$(readlink -f -- "$flutter")"
    flutter_sdk="$(cd -- "$(dirname -- "$flutter")/.." && pwd -P)"
  fi
fi
if [[ -n "$flutter_sdk" ]]; then
  flutter_sdk="$(readlink -m -- "$flutter_sdk")"
  if [[ ! -d "$flutter_sdk" ]]; then
    if [[ "$install_flutter_requested" == true ]]; then
      install_flutter "$flutter_sdk"
    else
      die "Flutter SDK not found: $flutter_sdk; rerun with --install-flutter to install it"
    fi
  fi
else
  if [[ "$install_flutter_requested" == true ]]; then
    flutter_sdk="$HOME/.local/opt/flutter"
    install_flutter "$flutter_sdk"
  else
    die "Flutter was not found; use --flutter-sdk PATH or --install-flutter"
  fi
fi

flutter="$flutter_sdk/bin/flutter"
[[ -f "$flutter" && -x "$flutter" ]] || die "Flutter executable was not found: $flutter"
flutter="$(readlink -f -- "$flutter")"
flutter_sdk="$(cd -- "$(dirname -- "$flutter")/.." && pwd -P)"
dart_executable="$flutter_sdk/bin/cache/dart-sdk/bin/dart"
if [[ -f "$flutter_sdk/bin/cache/dart-sdk/bin/dart.exe" ]]; then
  die "Windows Flutter SDK detected: $flutter_sdk; use a native Linux Flutter SDK with --flutter-sdk PATH"
fi
[[ -f "$dart_executable" && -x "$dart_executable" ]] || \
  die "native Linux Dart executable was not found: $dart_executable"

if ! flutter_version_output="$("$flutter" --version 2>&1)"; then
  printf '%s\n' "$flutter_version_output" >&2
  die "Flutter SDK could not run on this Linux host: $flutter_sdk"
fi
[[ "$flutter_version_output" =~ Flutter[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+) ]] || \
  die "could not determine the Flutter version for: $flutter_sdk"
flutter_version="${BASH_REMATCH[1]}"
if ! dart_version_output="$("$dart_executable" --version 2>&1)"; then
  printf '%s\n' "$dart_version_output" >&2
  die "Dart SDK could not run on this Linux host: $dart_executable"
fi
[[ "$dart_version_output" =~ Dart[[:space:]]SDK[[:space:]]version:[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+) ]] || \
  die "could not determine the Dart version for: $flutter_sdk"
dart_version="${BASH_REMATCH[1]}"
export PATH="$flutter_sdk/bin:$PATH"
printf 'Flutter SDK: %s\nFlutter version: %s\nDart version: %s\n' \
  "$flutter_sdk" "$flutter_version" "$dart_version"
"$flutter" doctor -v || \
  printf 'warning: flutter doctor did not complete; continuing with direct Linux toolchain checks\n' >&2
```

在后面的工具检查列表中移除重复的 `readlink`，保留 `tar`。不要调用 `flutter config`，也不要要求 Android SDK 或 Chrome。

- [ ] **Step 3: 重跑默认与 Windows SDK 测试并检查语法**

运行 Step 1 的两段命令，再运行：

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
cd /mnt/g/code/termius-app-flutter/app
bash -n scripts/build_linux_deb.sh
bash scripts/build_linux_deb.sh --help
'
```

Expected: 默认调用选中 `$HOME/.local/opt/flutter`、打印 Flutter/Dart 版本、doctor 不再报告 PATH 指向其他 SDK，并到达 Cargo 桩状态 97；Windows SDK 在 Cargo 前退出 1；帮助包含 `--install-flutter`。

### Task 5: 显式 Flutter 下载安装

**Files:**
- Modify: `app/scripts/build_linux_deb.sh`
- Test: WSL 独立临时 SDK，不改动现有 `$HOME/.local/opt/flutter`

- [ ] **Step 1: 验证缺失 SDK 且未授权安装时失败**

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
cd /mnt/g/code/termius-app-flutter/app
test_root="$(mktemp -d "$HOME/.cache/graphite-orbit-flutter-missing-XXXXXXXX")"
trap '\''rm -rf -- "$test_root"'\'' EXIT
cargo() { return 97; }
export -f cargo
set +e
output="$(bash scripts/build_linux_deb.sh --flutter-sdk "$test_root/flutter" 2>&1)"
status=$?
set -e
printf "%s\n" "$output"
[[ "$status" -eq 1 ]]
[[ "$output" == *"--install-flutter"* ]]
[[ "$output" != *"Building Rust"* ]]
'
```

Expected: PASS；明确提示 `--install-flutter`，没有下载、安装或 Cargo 构建。

- [ ] **Step 2: 在真实安装前确认当前实现失败**

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
cd /mnt/g/code/termius-app-flutter/app
test_root="$(mktemp -d "$HOME/.cache/graphite-orbit-flutter-install-XXXXXXXX")"
trap '\''rm -rf -- "$test_root"'\'' EXIT
cargo() { return 97; }
export -f cargo
set +e
output="$(TMPDIR="$test_root" bash scripts/build_linux_deb.sh --flutter-sdk "$test_root/flutter" --install-flutter 2>&1)"
status=$?
set -e
printf "%s\n" "$output"
[[ "$status" -eq 97 ]]
[[ -x "$test_root/flutter/bin/flutter" ]]
[[ "$output" == *"Installed Flutter SDK: $test_root/flutter"* ]]
'
```

Expected: FAIL；安装函数尚未实现。若意外进入下载，停止该测试并检查函数定义顺序，不保留临时 SDK。

- [ ] **Step 3: 实现不覆盖现有目录的安装函数**

在参数解析前定义：

```bash
install_flutter() {
  local destination="$1"
  local archive_url="https://storage.googleapis.com/flutter_infra_release/releases/$FLUTTER_INSTALL_CHANNEL/linux/flutter_linux_${FLUTTER_INSTALL_VERSION}-${FLUTTER_INSTALL_CHANNEL}.tar.xz"
  local archive

  [[ ! -e "$destination" ]] || \
    die "Flutter SDK destination already exists and is not a valid SDK; refusing to overwrite: $destination"
  for tool in curl tar xz; do
    require_command "$tool"
  done
  mkdir -p -- "$(dirname -- "$destination")"
  install_work_dir="$(mktemp -d "${TMPDIR:-/tmp}/graphite-orbit-flutter-XXXXXXXX")"
  archive="$install_work_dir/flutter.tar.xz"
  printf 'Downloading Flutter %s %s\n' "$FLUTTER_INSTALL_VERSION" "$FLUTTER_INSTALL_CHANNEL"
  curl -fL --retry 3 --output "$archive" "$archive_url"
  tar -xJf "$archive" -C "$install_work_dir"
  [[ -x "$install_work_dir/flutter/bin/flutter" ]] || \
    die "the Flutter archive does not contain an executable bin/flutter"
  [[ -x "$install_work_dir/flutter/bin/cache/dart-sdk/bin/dart" ]] || \
    die "the Flutter archive does not contain a native Linux Dart SDK"
  [[ ! -e "$install_work_dir/flutter/bin/cache/dart-sdk/bin/dart.exe" ]] || \
    die "the downloaded archive contains a Windows Dart SDK"
  mv -T -- "$install_work_dir/flutter" "$destination"
  printf 'Installed Flutter SDK: %s\n' "$destination"
  rm -rf -- "$install_work_dir"
  install_work_dir=""
}
```

安装目录由调用者通过 `readlink -m` 规范化。成功或失败由 `cleanup` 清理下载和解压目录；目标目录无效时不删除用户文件。

- [ ] **Step 4: 实际下载安装并验证**

运行 Step 2 的相同命令。这次允许完整下载约 1.52 GB 的官方压缩包，安装在 `$HOME/.cache/graphite-orbit-flutter-install-*` 下的独立目录。

Expected: 下载、解压、版本和 doctor 检查成功，到达 Cargo 桩状态 97，输出 `Installed Flutter SDK:`；trap 删除临时 SDK。另用空现有目录验证不覆盖：

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
cd /mnt/g/code/termius-app-flutter/app
test_root="$(mktemp -d "$HOME/.cache/graphite-orbit-flutter-existing-XXXXXXXX")"
trap '\''rm -rf -- "$test_root"'\'' EXIT
mkdir "$test_root/flutter"
set +e
output="$(bash scripts/build_linux_deb.sh --flutter-sdk "$test_root/flutter" --install-flutter 2>&1)"
status=$?
set -e
printf "%s\n" "$output"
[[ "$status" -eq 1 ]]
[[ "$output" == *"refusing to overwrite"* || "$output" == *"Flutter executable was not found"* ]]
[[ -d "$test_root/flutter" ]]
test -x "$HOME/.local/opt/flutter/bin/flutter"
'
```

### Task 6: 最终构建与清理

**Files:**
- Create: `.gitattributes`，将 `app/scripts/*.sh` 固定为 LF
- Test: `app/scripts/build_linux_deb.sh`
- Output: `app/build/installers/Graphite-Orbit-1.0.0-amd64.deb`

- [ ] **Step 1: 使用默认原生 SDK 完整构建**

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
cd /mnt/g/code/termius-app-flutter/app
bash scripts/build_linux_deb.sh
'
```

Expected: 不传 `--flutter-sdk` 也选择 `$HOME/.local/opt/flutter`，完整 Cargo、Flutter、DEB 构建和内置解包校验通过。安装函数不运行，现有 SDK 不被重新安装或下载。

- [ ] **Step 2: 检查最终产物和测试残留**

```bash
wsl.exe -d Ubuntu-26.04 -- bash -lc '
set -e
test -f /mnt/g/code/termius-app-flutter/app/build/installers/Graphite-Orbit-1.0.0-amd64.deb
test -x "$HOME/.local/opt/flutter/bin/flutter"
shopt -s nullglob
leftovers=(
  /mnt/g/code/termius-app-flutter/app/build/.deb-*
  /mnt/g/code/termius-app-flutter/app/build/installers/.deb-copy-*
  /tmp/graphite-orbit-deb-*
  /tmp/graphite-orbit-flutter-*
  "$HOME"/.cache/graphite-orbit-flutter-install-*
  "$HOME"/.cache/graphite-orbit-flutter-missing-*
  "$HOME"/.cache/graphite-orbit-flutter-existing-*
  "$HOME"/.cache/graphite-orbit-flutter-failure-*
)
((${#leftovers[@]} == 0))
'
git check-attr text eol -- app/scripts/build_linux_deb.sh
git status --short
```

Expected: 最终 DEB 和原有 Linux Flutter 保留；没有本次测试的 SDK、下载、解包或 staging 残留；不修改或提交无关业务代码。
