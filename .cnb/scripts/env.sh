#!/usr/bin/env bash
# CNB 构建容器内共用的工具链环境变量（版本与 .github/workflows 保持一致）。

export FLUTTER_VERSION="${FLUTTER_VERSION:-3.50.1}"
export ANDROID_NDK_VERSION="${ANDROID_NDK_VERSION:-28.2.13676358}"
export FLUTTER_ROOT="${FLUTTER_ROOT:-/opt/flutter}"
export ANDROID_HOME="${ANDROID_HOME:-/opt/android-sdk}"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/$ANDROID_NDK_VERSION"
export ANDROID_NDK_ROOT="$ANDROID_NDK_HOME"
export CARGO_HOME="${CARGO_HOME:-/root/.cargo}"
export RUSTUP_HOME="${RUSTUP_HOME:-/root/.rustup}"
export PUB_CACHE="${PUB_CACHE:-/root/.pub-cache}"
export PUB_HOSTED_URL="${PUB_HOSTED_URL:-https://mirrors.cloud.tencent.com/dart-pub}"
export FLUTTER_STORAGE_BASE_URL="${FLUTTER_STORAGE_BASE_URL:-https://mirrors.cloud.tencent.com/flutter}"

if [[ -z "${JAVA_HOME:-}" && -d /usr/lib/jvm/java-21-openjdk-amd64 ]]; then
  export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64
fi

export PATH="$FLUTTER_ROOT/bin:$FLUTTER_ROOT/bin/cache/dart-sdk/bin:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$CARGO_HOME/bin:${JAVA_HOME:+$JAVA_HOME/bin:}$PATH"
