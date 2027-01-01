# CNB 打包环境镜像：Flutter + Android SDK/NDK + Rust + Linux 桌面构建依赖。
# 版本与 .github/workflows 中 GitHub Actions 使用的版本保持一致。
FROM debian:trixie-slim

ARG FLUTTER_VERSION=3.50.4
ARG ANDROID_CMD_TOOLS=commandlinetools-linux-17093898_latest.zip
ARG ANDROID_PLATFORM=android-36
ARG ANDROID_BUILD_TOOLS=36.0.0
ARG ANDROID_NDK_VERSION=28.2.13676358

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    FLUTTER_VERSION=${FLUTTER_VERSION} \
    FLUTTER_ROOT=/opt/flutter \
    ANDROID_HOME=/opt/android-sdk \
    ANDROID_SDK_ROOT=/opt/android-sdk \
    ANDROID_NDK_VERSION=${ANDROID_NDK_VERSION} \
    ANDROID_NDK_HOME=/opt/android-sdk/ndk/${ANDROID_NDK_VERSION} \
    ANDROID_NDK_ROOT=/opt/android-sdk/ndk/${ANDROID_NDK_VERSION} \
    JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 \
    PUB_CACHE=/root/.pub-cache \
    PUB_HOSTED_URL=https://mirrors.cloud.tencent.com/dart-pub \
    FLUTTER_STORAGE_BASE_URL=https://mirrors.cloud.tencent.com/flutter \
    PATH=/opt/flutter/bin:/opt/flutter/bin/cache/dart-sdk/bin:/opt/android-sdk/cmdline-tools/latest/bin:/opt/android-sdk/platform-tools:/root/.cargo/bin:/usr/lib/jvm/java-21-openjdk-amd64/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git unzip xz-utils zip \
      clang cmake ninja-build pkg-config g++ make \
      libgtk-3-dev liblzma-dev libssl-dev libayatana-appindicator3-dev \
      dpkg-dev openjdk-21-jdk-headless \
 && rm -rf /var/lib/apt/lists/*

# Flutter SDK（腾讯云镜像），并预缓存 Android 与 Linux 桌面引擎产物
RUN curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o /tmp/flutter.tar.xz \
      "${FLUTTER_STORAGE_BASE_URL}/flutter_infra_release/releases/stable/linux/flutter_linux_${FLUTTER_VERSION}-stable.tar.xz" \
 && tar -xJf /tmp/flutter.tar.xz -C /opt \
 && rm /tmp/flutter.tar.xz \
 && git config --global --add safe.directory /opt/flutter \
 && flutter config --no-analytics --enable-linux-desktop \
 && flutter precache --android --linux

# Android SDK：cmdline-tools + platform / build-tools / NDK
RUN mkdir -p /opt/android-sdk/cmdline-tools \
 && curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o /tmp/cmdline-tools.zip \
      "https://dl.google.com/android/repository/${ANDROID_CMD_TOOLS}" \
 && unzip -q /tmp/cmdline-tools.zip -d /opt/android-sdk/cmdline-tools \
 && mv /opt/android-sdk/cmdline-tools/cmdline-tools /opt/android-sdk/cmdline-tools/latest \
 && rm /tmp/cmdline-tools.zip \
 && yes | sdkmanager --licenses > /dev/null \
 && sdkmanager --install "platform-tools" "platforms;${ANDROID_PLATFORM}" "build-tools;${ANDROID_BUILD_TOOLS}" "ndk;${ANDROID_NDK_VERSION}" > /dev/null

# Rust 工具链：Linux 桌面为宿主目标，Android 需额外交叉编译目标
RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable \
 && rustup target add aarch64-linux-android x86_64-linux-android
