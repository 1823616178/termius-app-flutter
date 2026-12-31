#!/usr/bin/env bash
set -Eeuo pipefail

readonly PACKAGE_NAME="graphite-orbit"
readonly APP_ID="com.graphite.orbit.graphite_orbit"
readonly RUST_TARGET="x86_64-unknown-linux-gnu"
readonly DEB_ARCH="amd64"
readonly INSTALL_DIR="/opt/graphite-orbit"
readonly FLUTTER_INSTALL_VERSION="3.50.4"
readonly FLUTTER_INSTALL_CHANNEL="stable"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source_app_dir="$(cd -- "$script_dir/.." && pwd -P)"
source_repo_root="$(cd -- "$source_app_dir/.." && pwd -P)"
source_rust_dir="$source_repo_root/rust"
app_dir="$source_app_dir"
rust_dir="$source_rust_dir"
build_dir="$app_dir/build"
output_dir="$source_app_dir/build/installers"
version=""
flutter_sdk=""
update_repo="${GITHUB_REPOSITORY:-}"
install_flutter_requested=false
work_dir=""
install_work_dir=""
output_tmp=""
sha_tmp=""

usage() {
  cat <<'EOF'
Usage: bash scripts/build_linux_deb.sh [options]

Build 剑来 (graphite-orbit) for Linux x86_64 and package it as an amd64 DEB.

Options:
  --version major.minor.patch  Override the version from pubspec.yaml
  --flutter-sdk PATH          Use or install a native Linux Flutter SDK at PATH
  --update-repo OWNER/REPO    Override ORBIT_UPDATE_REPO for in-app updates
  --install-flutter           Install Flutter 3.50.4 stable if the SDK is missing
  -h, --help                  Show this help
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [[ -n "$install_work_dir" && -d "$install_work_dir" ]]; then
    rm -rf -- "$install_work_dir"
  fi
  if [[ -n "$work_dir" && -d "$work_dir" ]]; then
    rm -rf -- "$work_dir"
  fi
  if [[ -n "$output_tmp" && -f "$output_tmp" ]]; then
    rm -f -- "$output_tmp"
  fi
  if [[ -n "$sha_tmp" && -f "$sha_tmp" ]]; then
    rm -f -- "$sha_tmp"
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
    --update-repo)
      (($# >= 2)) || die "--update-repo requires a value (owner/repo)"
      update_repo="$2"
      shift 2
      ;;
    --install-flutter)
      install_flutter_requested=true
      shift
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

require_command readlink
require_command dpkg

if [[ -z "$flutter_sdk" && -x "$HOME/.local/opt/flutter/bin/flutter" ]]; then
  flutter_sdk="$HOME/.local/opt/flutter"
fi
if [[ -z "$flutter_sdk" ]]; then
  flutter="$(command -v flutter || true)"
  if [[ -n "$flutter" ]]; then
    flutter="$(readlink -f -- "$flutter")"
    flutter_sdk="$(cd -- "$(dirname -- "$flutter")/.." && pwd -P)"
    if [[ "$install_flutter_requested" == true && -f "$flutter_sdk/bin/cache/dart-sdk/bin/dart.exe" ]]; then
      flutter_sdk="$HOME/.local/opt/flutter"
    fi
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
if ! dpkg --compare-versions "$flutter_version" ge "$FLUTTER_INSTALL_VERSION"; then
  die "Flutter $FLUTTER_INSTALL_VERSION or newer is required for Linux Wayland rendering fixes (found $flutter_version)"
fi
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

for tool in cargo cmake ninja clang clang++ pkg-config dpkg-deb dpkg-shlibdeps sha256sum grep tar; do
  require_command "$tool"
done
pkg-config --exists gtk+-3.0 || die "GTK3 development files are required (libgtk-3-dev)"
pkg-config --exists openssl || die "OpenSSL development files are required (libssl-dev)"
if ! pkg-config --exists ayatana-appindicator3-0.1 && ! pkg-config --exists appindicator3-0.1; then
  die "Ayatana AppIndicator development files are required (libayatana-appindicator3-dev)"
fi

assert_file "$app_dir/pubspec.yaml"
assert_file "$rust_dir/Cargo.toml"
icon_source="$app_dir/macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png"
assert_file "$icon_source"

mkdir -p -- "$output_dir"
repo_fs="$(stat -f -c %T "$source_repo_root")"
if grep -qi microsoft /proc/sys/kernel/osrelease && [[ "$repo_fs" == "v9fs" || "$repo_fs" == "9p" || "$repo_fs" == "drvfs" ]]; then
  printf 'WSL Windows-mounted source detected; using a native temporary build workspace\n'
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/graphite-orbit-deb-XXXXXXXX")"
  native_source_dir="$work_dir/source"
  mkdir -p -- "$native_source_dir"
  tar -C "$source_repo_root" \
    --exclude='app/build' \
    --exclude='app/.dart_tool' \
    --exclude='app/linux/flutter/ephemeral' \
    --exclude='app/windows/flutter/ephemeral' \
    --exclude='app/macos/Flutter/ephemeral' \
    --exclude='rust/target' \
    -cf - app rust | tar -C "$native_source_dir" -xf -
  app_dir="$native_source_dir/app"
  rust_dir="$native_source_dir/rust"
  build_dir="$app_dir/build"
else
  work_dir="$(mktemp -d "$build_dir/.deb-XXXXXXXX")"
fi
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
if [[ "$rust_dir" != "$source_rust_dir" ]]; then
  source_rust_so="$source_rust_dir/target/$RUST_TARGET/release/liborbit_ffi.so"
  mkdir -p -- "$(dirname -- "$source_rust_so")"
  cp -- "$rust_so" "$source_rust_so"
fi

printf '[2/4] Building Flutter Linux Release\n'
flutter_args=(
  build linux --release
  --build-name "$version"
  "--dart-define=ORBIT_APP_VERSION=$version"
)
if [[ -n "$update_repo" ]]; then
  flutter_args+=("--dart-define=ORBIT_UPDATE_REPO=$update_repo")
fi
(
  cd -- "$app_dir"
  ORBIT_LINUX_FFI_SO="$rust_so" "$flutter" "${flutter_args[@]}"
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
Name=剑来
Comment=剑来 SSH and SFTP terminal workbench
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

mkdir -p -- "$work_dir/debian"
cat > "$work_dir/debian/control" <<EOF
Source: $PACKAGE_NAME
Maintainer: 剑来

Package: $PACKAGE_NAME
Architecture: $DEB_ARCH
Description: Temporary package metadata for shared-library dependency analysis
EOF

shlib_args=()
while IFS= read -r -d '' binary; do
  shlib_args+=("-e" "$binary")
done < <(find "$app_install_dir" -type f \( -name graphite_orbit -o -name '*.so' -o -name '*.so.*' \) -print0)
dependencies="$(
  cd -- "$work_dir"
  dpkg-shlibdeps -O --ignore-missing-info "-l$app_install_dir" "-l$app_install_dir/lib" "${shlib_args[@]}"
)"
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
Maintainer: 剑来
Installed-Size: $installed_size
Depends: $dependencies
Recommends: xdg-utils
Description: 剑来 SSH and SFTP terminal
 剑来 is a lightweight desktop SSH and SFTP terminal workbench.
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

output_tmp="$(mktemp "$output_dir/.deb-copy-XXXXXXXX")"
cp -- "$stage_deb" "$output_tmp"
mv -f -- "$output_tmp" "$output_dir/$deb_name"
output_tmp=""
deb_sha256="$(sha256sum "$output_dir/$deb_name")"
deb_sha256="${deb_sha256%% *}"
sha_tmp="$(mktemp "$output_dir/.deb-sha-XXXXXXXX")"
printf '%s  %s\n' "$deb_sha256" "$deb_name" > "$sha_tmp"
mv -f -- "$sha_tmp" "$output_dir/$deb_name.sha256"
sha_tmp=""
printf 'DEB: %s\n' "$output_dir/$deb_name"
printf 'DEB SHA-256: %s\n' "$deb_sha256"
printf 'Checksum file: %s\n' "$output_dir/$deb_name.sha256"
printf 'Verified Rust library SHA-256: %s\n' "$rust_hash"
