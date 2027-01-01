#!/usr/bin/env bash
# CNB 容器内构建 Android 产物：Rust FFI -> split per-ABI APK + AAB。
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$script_dir/../.." && pwd -P)"
app_dir="$repo_root/app"

source "$script_dir/env.sh"

version="${BUILD_VERSION:?BUILD_VERSION is required}"
build_number="${BUILD_NUMBER:-0}"
update_repo="${ORBIT_UPDATE_REPO:-}"

if [[ "${CNB_IS_TAG:-false}" == "true" && -z "${ANDROID_KEYSTORE_BASE64:-}" ]]; then
  cat >&2 <<'MSG'
error: release builds need an Android signing key.
Set ANDROID_KEYSTORE_BASE64 / ANDROID_KEYSTORE_PASSWORD / ANDROID_KEY_ALIAS /
ANDROID_KEY_PASSWORD (imports a secret repo file like .cnb/secrets.example.yml).
MSG
  exit 1
fi

bash "$script_dir/install_android_rust.sh"

# Android release 签名（密钥由环境变量/密钥仓库注入；未配置时与本地构建一致回退 debug 签名）
if [[ -n "${ANDROID_KEYSTORE_BASE64:-}" ]]; then
  printf '%s' "$ANDROID_KEYSTORE_BASE64" | base64 --decode > "$app_dir/android/app/release.keystore"
  cat > "$app_dir/android/key.properties" <<EOF
storeFile=release.keystore
storePassword=${ANDROID_KEYSTORE_PASSWORD:-}
keyAlias=${ANDROID_KEY_ALIAS:-}
keyPassword=${ANDROID_KEY_PASSWORD:-}
EOF
fi

cd "$app_dir"
dart_define=(--dart-define="ORBIT_APP_VERSION=$version")
if [[ -n "$update_repo" ]]; then
  dart_define+=("--dart-define=ORBIT_UPDATE_REPO=$update_repo")
fi

common=(--release --target-platform android-arm64,android-x64
  --build-name "$version" --build-number "$build_number")
flutter build apk --split-per-abi "${common[@]}" "${dart_define[@]}"
flutter build appbundle "${common[@]}" "${dart_define[@]}"

mkdir -p build/release-packages
arm64_apk="Graphite-Orbit-$version-android-arm64-v8a.apk"
x64_apk="Graphite-Orbit-$version-android-x86_64.apk"
aab="Graphite-Orbit-$version-android-arm64-x86_64.aab"
cp build/app/outputs/flutter-apk/app-arm64-v8a-release.apk "build/release-packages/$arm64_apk"
cp build/app/outputs/flutter-apk/app-x86_64-release.apk "build/release-packages/$x64_apk"
cp build/app/outputs/bundle/release/app-release.aab "build/release-packages/$aab"
(
  cd build/release-packages
  sha256sum "$arm64_apk" > "$arm64_apk.sha256"
  sha256sum "$x64_apk" > "$x64_apk.sha256"
  sha256sum "$aab" > "$aab.sha256"
)
