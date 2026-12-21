#!/usr/bin/env bash
set -Eeuo pipefail

# Build the Rust FFI for Android with the LLVM toolchain shipped in the NDK.
# This is the Linux/macOS counterpart to build_android_rust.ps1.

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
app_dir="$(cd "$script_dir/.." && pwd -P)"
repo_root="$(cd "$app_dir/.." && pwd -P)"
rust_dir="$repo_root/rust"
jni_libs_root="$app_dir/android/app/src/main/jniLibs"
profile="release"
api_level=24
ndk_dir=""
abis=("arm64-v8a")
clean_jni=false

usage() {
  cat <<'EOF'
Usage: bash scripts/build_android_rust.sh [options]

Build orbit-ffi for Android and copy the shared libraries into jniLibs.

Options:
  --abis LIST       Comma-separated ABIs (arm64-v8a,x86_64,armeabi-v7a)
  --profile NAME    Cargo profile, either release (default) or debug
  --api-level N     Android API level used by the NDK clang wrappers (24)
  --ndk PATH        Android NDK directory; otherwise resolve from the SDK
  --clean-jni       Remove existing jniLibs ABI directories before copying
  -h, --help        Show this help
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "required command '$1' was not found"
}

while (($# > 0)); do
  case "$1" in
    --abis)
      (($# >= 2)) || die "--abis requires a comma-separated value"
      IFS=',' read -r -a abis <<< "$2"
      shift 2
      ;;
    --profile)
      (($# >= 2)) || die "--profile requires release or debug"
      profile="$2"
      shift 2
      ;;
    --api-level)
      (($# >= 2)) || die "--api-level requires a number"
      api_level="$2"
      shift 2
      ;;
    --ndk)
      (($# >= 2)) || die "--ndk requires a path"
      ndk_dir="$2"
      shift 2
      ;;
    --clean-jni)
      clean_jni=true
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

[[ "$profile" == "release" || "$profile" == "debug" ]] || \
  die "profile must be release or debug"
[[ "$api_level" =~ ^[0-9]+$ ]] || die "api level must be numeric"
((${#abis[@]} > 0)) || die "at least one Android ABI is required"

require_command cargo
require_command cp
require_command mkdir

resolve_ndk() {
  local candidate sdk parent
  for candidate in "${ANDROID_NDK_HOME:-}" "${ANDROID_NDK_ROOT:-}" "${NDK_HOME:-}"; do
    if [[ -n "$candidate" && -d "$candidate" ]]; then
      printf '%s\n' "$(cd "$candidate" && pwd -P)"
      return 0
    fi
  done

  for sdk in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$HOME/Android/Sdk"; do
    [[ -d "$sdk" ]] || continue
    parent="$sdk/ndk"
    [[ -d "$parent" ]] || continue
    candidate="$(
      for entry in "$parent"/*; do
        [[ -d "$entry" ]] && basename "$entry"
      done | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tail -n 1
    )"
    if [[ -n "$candidate" ]]; then
      printf '%s\n' "$parent/$candidate"
      return 0
    fi
  done
  return 1
}

if [[ -z "$ndk_dir" ]]; then
  ndk_dir="$(resolve_ndk)" || die "Android NDK not found; set ANDROID_NDK_HOME or install an NDK through sdkmanager"
fi
[[ -d "$ndk_dir" ]] || die "Android NDK directory does not exist: $ndk_dir"
ndk_dir="$(cd "$ndk_dir" && pwd -P)"

case "$(uname -s)" in
  Linux) host_tag="linux-x86_64" ;;
  Darwin)
    if [[ "$(uname -m)" == "arm64" && -d "$ndk_dir/toolchains/llvm/prebuilt/darwin-arm64" ]]; then
      host_tag="darwin-arm64"
    else
      host_tag="darwin-x86_64"
    fi
    ;;
  *) die "unsupported Android NDK host: $(uname -s)" ;;
esac
toolchain_bin="$ndk_dir/toolchains/llvm/prebuilt/$host_tag/bin"
[[ -d "$toolchain_bin" ]] || die "NDK LLVM toolchain not found: $toolchain_bin"

for abi in "${abis[@]}"; do
  case "$abi" in
    arm64-v8a)
      triple="aarch64-linux-android"
      prefix="aarch64-linux-android"
      ;;
    x86_64)
      triple="x86_64-linux-android"
      prefix="x86_64-linux-android"
      ;;
    armeabi-v7a)
      triple="armv7-linux-androideabi"
      prefix="armv7a-linux-androideabi"
      ;;
    *)
      die "unsupported ABI '$abi'; supported values are arm64-v8a, x86_64, armeabi-v7a"
      ;;
  esac
  if [[ "$clean_jni" == true ]]; then
    rm -rf "$jni_libs_root/$abi"
  fi
  triple_under="${triple//-/_}"
  triple_upper="$(printf '%s' "$triple_under" | tr '[:lower:]' '[:upper:]')"
  clang="$toolchain_bin/${prefix}${api_level}-clang"
  clangxx="$toolchain_bin/${prefix}${api_level}-clang++"
  ar="$toolchain_bin/llvm-ar"
  ranlib="$toolchain_bin/llvm-ranlib"
  [[ -x "$clang" ]] || die "NDK clang wrapper not found: $clang"
  [[ -x "$clangxx" ]] || die "NDK clang++ wrapper not found: $clangxx"
  [[ -x "$ar" && -x "$ranlib" ]] || die "NDK LLVM archiver tools not found in $toolchain_bin"

  export "CARGO_TARGET_${triple_upper}_LINKER=$clang"
  export "CC_${triple_under}=$clang"
  export "CXX_${triple_under}=$clangxx"
  export "AR_${triple_under}=$ar"
  export "RANLIB_${triple_under}=$ranlib"
  if [[ "$abi" == "arm64-v8a" || "$abi" == "x86_64" ]]; then
    # Android 15 and newer devices may use 16 KiB memory pages.
    export "CARGO_TARGET_${triple_upper}_RUSTFLAGS=-C link-arg=-Wl,-z,max-page-size=16384"
  fi

  printf 'Building orbit-ffi for %s (%s, %s)\n' "$abi" "$triple" "$profile"
  cargo_args=(build -p orbit-ffi --target "$triple")
  [[ "$profile" == "release" ]] && cargo_args+=(--release)
  (
    cd "$rust_dir"
    cargo "${cargo_args[@]}"
  )

  built_so="$rust_dir/target/$triple/$profile/liborbit_ffi.so"
  [[ -f "$built_so" ]] || die "expected Rust library was not produced: $built_so"
  destination="$jni_libs_root/$abi"
  mkdir -p "$destination"
  cp "$built_so" "$destination/liborbit_ffi.so"
  size_mb="$(du -m "$destination/liborbit_ffi.so" | awk '{print $1}')"
  printf 'Copied %s (%s MiB)\n' "$destination/liborbit_ffi.so" "$size_mb"
done
