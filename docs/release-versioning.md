# Release and packaging

## Version policy

The release workflow advances `app/pubspec.yaml` automatically. The patch
slot is limited to `0..9`, so the next release after `2.1.9` is `2.2.0`. The
Flutter build number after `+` is incremented on every release. For example,
`2.1.3+6` becomes `2.1.4+7`.

Start a release either from the **Release Linux, Android & Windows** workflow
(`workflow_dispatch`) on a branch, or by pushing a commit to `main` whose
commit message contains `[release]`. The workflow commits the new
`pubspec.yaml`, creates the matching `v<major>.<minor>.<patch>` tag, builds all
three packages, and publishes one GitHub Release with SHA-256 files.

If a build fails after the tag is created, rerunning the same workflow reuses
that tag while its GitHub Release is incomplete instead of consuming another
version number.

The workflow requires `contents: write` for the repository's Actions token.
The release job requires these repository secrets so the Android package can
be updated by later releases:

- `ANDROID_KEYSTORE_BASE64`
- `ANDROID_KEYSTORE_PASSWORD`
- `ANDROID_KEY_ALIAS`
- `ANDROID_KEY_PASSWORD`

## Platform build scripts

- `app/scripts/build_linux_deb.sh` builds and verifies an x86_64 Linux DEB.
- `app/scripts/build_android_rust.sh` cross-compiles `orbit-ffi` with the
  Android NDK on Linux or macOS and installs the selected ABI libraries under
  `app/android/app/src/main/jniLibs`.
- `app/scripts/build_android_rust.ps1` remains available for Windows Android
  development hosts.

Both Android CI workflows use arm64-v8a and x86_64, and apply 16 KiB ELF page
alignment for Android 15 and newer devices. They produce split per-ABI APKs
(`arm64-v8a` and `x86_64`) and an arm64/x86_64 AAB for Play Console submission.

## CNB 云原生构建（Windows / Android / Linux）

`.cnb.yml` 提供与 GitHub Actions 等价的 CNB 打包流水线，环境镜像由仓库内的
`.cnb/Dockerfile` 构建（Flutter 3.50.1、Android SDK 36 / build-tools 36.0.0 /
NDK 28.2.13676358、Rust stable、JDK 21 与 GTK 桌面依赖），版本与
`.github/workflows` 保持一致。

触发方式：

- `pull_request`：`verify`（`cargo test --workspace --lib` + `cargo build -p orbit-ffi --release`
  + `flutter pub get` / `flutter analyze` / `flutter test`）。
- `main` push：`verify` + `android`（分 ABI APK + AAB）+ `linux`（amd64 DEB），
  产物作为 commit 附件上传，保留 14 天。
- `v*` tag_push：`android-release` / `linux-release` / `windows-release`，
  由 `git:release`（`overlying: true`，带 `lock` 防并发覆盖）确保 Release 存在后，
  用 `cnbcool/attachments` 上传安装包与 `.sha256` 到该 tag 的 Release。
- 分支详情页按钮「三端打包」（`.cnb/web_trigger.yml`，事件 `web_trigger_package`）：
  与 main push 相同的三端产物，走 commit 附件（14 天）。

平台要求：

- **Android / Linux** 使用 CNB 官方 amd64 构建节点，工具链由 `.cnb/Dockerfile` 提供，
  首次使用或 Dockerfile 变更时会构建镜像（约 8 分钟），之后命中镜像缓存直接复用。
- **Windows / MSI** 需要根组织自托管 Windows 构建节点（`runner.namespace: group`，
  `tags: [windows]`），节点需预装 Flutter 3.50.1、Rust（MSVC）、
  带 C++/CMake 的 Visual Studio 与 .NET SDK。节点离线时 `windows-*` 流水线在
  Prepare 阶段失败（这是预期行为，不影响 Android / Linux 两条流水线）。
- Android release 签名通过 `ANDROID_KEYSTORE_BASE64`、`ANDROID_KEYSTORE_PASSWORD`、
  `ANDROID_KEY_ALIAS`、`ANDROID_KEY_PASSWORD` 四个环境变量（`imports` 密钥仓库或
  Pipeline `env`）注入；未提供时与本地构建一致回退 debug 签名。
