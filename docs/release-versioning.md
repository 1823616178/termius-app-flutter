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
