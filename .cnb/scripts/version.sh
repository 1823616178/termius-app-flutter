#!/usr/bin/env bash
# 解析本次构建的版本号 / 构建号，并以 ##[set-output] 导出给后续 stage。
# 优先级：INPUT_VERSION（页面手动触发）> tag 名（vX.Y.Z 的 tag 构建）> app/pubspec.yaml。
set -Eeuo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
pubspec="$repo_root/app/pubspec.yaml"

line="$(grep -m1 -E '^version:' "$pubspec")"
value="$(printf '%s' "${line#version:}" | tr -d '[:space:]')"
version="${value%%+*}"
build="${value##*+}"

if [[ "${CNB_IS_TAG:-false}" == "true" ]]; then
  tag="${CNB_BRANCH#v}"
  if [[ "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    version="$tag"
  fi
fi

if [[ -n "${INPUT_VERSION:-}" ]]; then
  input="${INPUT_VERSION#v}"
  if [[ ! "$input" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "invalid INPUT_VERSION: $INPUT_VERSION" >&2
    exit 1
  fi
  version="$input"
fi

[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "invalid version: $version" >&2; exit 1; }
[[ "$build" =~ ^[0-9]+$ ]] || build=0

printf 'version=%s build_number=%s\n' "$version" "$build"
printf '##[set-output version=%s]\n' "$version"
printf '##[set-output build_number=%s]\n' "$build"
