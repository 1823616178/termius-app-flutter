#!/usr/bin/env bash
# 在 CNB 容器内交叉编译 orbit-ffi（Android）并拷贝到 app/android/app/src/main/jniLibs。
# 直接复用仓库已有脚本 build_android_rust.sh，这里只补齐 NDK 环境变量。
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$script_dir/../.." && pwd -P)"

source "$script_dir/env.sh"

exec bash "$repo_root/app/scripts/build_android_rust.sh" \
  --abis arm64-v8a,x86_64 \
  --profile release \
  --clean-jni \
  "$@"
