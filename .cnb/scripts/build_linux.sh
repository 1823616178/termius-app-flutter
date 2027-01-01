#!/usr/bin/env bash
# CNB 容器内构建 Linux amd64 DEB：直接复用 app/scripts/build_linux_deb.sh。
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$script_dir/../.." && pwd -P)"

source "$script_dir/env.sh"

args=(--flutter-sdk "$FLUTTER_ROOT")
if [[ -n "${BUILD_VERSION:-}" ]]; then
  args+=(--version "$BUILD_VERSION")
fi
if [[ -n "${ORBIT_UPDATE_REPO:-}" ]]; then
  args+=(--update-repo "$ORBIT_UPDATE_REPO")
fi

bash "$repo_root/app/scripts/build_linux_deb.sh" "${args[@]}"
