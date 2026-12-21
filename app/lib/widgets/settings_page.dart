import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/orbit_models.dart';
import '../models/typography_preferences.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_fonts.dart';
import '../theme/orbit_theme.dart';
import '../utils/app_update_service.dart';
import '../utils/platform_file_io.dart';
import 'dialogs.dart';
import 'orbit_ui.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.controller,
    this.onOpenUpdateDialog,
    this.onQuitForUpdate,
  });

  final WorkbenchController controller;
  final VoidCallback? onOpenUpdateDialog;
  final Future<void> Function()? onQuitForUpdate;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final p = controller.preferences;
    final s = controller.strings;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 640;

        return Container(
          color: c.appBg,
          padding: EdgeInsets.all(compact ? 14 : 24),
          child: SingleChildScrollView(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 780),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    s.t('settings.title'),
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 18),
                  _SectionCard(
                    title: s.t('typography.panel'),
                    children: _panelTypography(context),
                  ),
                  const SizedBox(height: 16),
                  _SectionCard(
                    title: s.t('settings.terminal'),
                    children: [
                      _RowSetting(
                        label: '终端配色方案',
                        trailing: OrbitDropdown<String>(
                          value: p.terminalTheme,
                          items: const [
                            DropdownMenuItem(
                              value: 'orbit-vivid',
                              child: Text('Orbit Vivid（默认）'),
                            ),
                            DropdownMenuItem(
                              value: 'obsidian-gold',
                              child: Text('黑曜鎏金 Obsidian Gold'),
                            ),
                            DropdownMenuItem(
                              value: 'jade-ink',
                              child: Text('青玉玄墨 Jade Ink'),
                            ),
                            DropdownMenuItem(
                              value: 'nord-slate',
                              child: Text('北欧石板 Nord Slate'),
                            ),
                          ],
                          onChanged: (v) {
                            if (v != null) {
                              controller.updatePreferences(
                                p.copyWith(terminalTheme: v),
                              );
                            }
                          },
                        ),
                      ),
                      _RowSetting(
                        label: s.t('settings.terminalGpuRendering'),
                        description: s.t('settings.terminalGpuRenderingHint'),
                        trailing: Switch(
                          value: p.terminalGpuRendering,
                          onChanged: (value) => controller.updatePreferences(
                            controller.preferences.copyWith(
                              terminalGpuRendering: value,
                            ),
                          ),
                        ),
                      ),
                      ..._terminalTypography(context),
                      _RowSetting(
                        label: '终端刷新率上限',
                        trailing: OrbitDropdown<int>(
                          value: p.terminalFrameRate,
                          items: const [
                            DropdownMenuItem(value: 30, child: Text('30 FPS')),
                            DropdownMenuItem(value: 60, child: Text('60 FPS')),
                            DropdownMenuItem(value: 90, child: Text('90 FPS')),
                            DropdownMenuItem(
                              value: 120,
                              child: Text('120 FPS'),
                            ),
                            DropdownMenuItem(
                              value: 144,
                              child: Text('144 FPS'),
                            ),
                            DropdownMenuItem(
                              value: 240,
                              child: Text('240 FPS'),
                            ),
                          ],
                          onChanged: (v) {
                            if (v != null) {
                              controller.updatePreferences(
                                p.copyWith(terminalFrameRate: v),
                              );
                            }
                          },
                        ),
                      ),
                      _RowSetting(
                        label: s.t('settings.terminalCopyMode'),
                        description:
                            p.terminalCopyMode == TerminalCopyMode.selectToCopy
                            ? s.t('settings.terminalCopyModeHint.selectToCopy')
                            : s.t('settings.terminalCopyModeHint.manual'),
                        trailing: OrbitDropdown<TerminalCopyMode>(
                          value: p.terminalCopyMode,
                          items: [
                            DropdownMenuItem(
                              value: TerminalCopyMode.manual,
                              child: Text(
                                s.t('settings.terminalCopyMode.manual'),
                              ),
                            ),
                            DropdownMenuItem(
                              value: TerminalCopyMode.selectToCopy,
                              child: Text(
                                s.t('settings.terminalCopyMode.selectToCopy'),
                              ),
                            ),
                          ],
                          onChanged: (mode) {
                            if (mode != null) {
                              controller.updatePreferences(
                                controller.preferences.copyWith(
                                  terminalCopyMode: mode,
                                ),
                              );
                            }
                          },
                        ),
                      ),
                      _RowSetting(
                        label: s.t('settings.confirmMultilinePaste'),
                        description: s.t('settings.confirmMultilinePasteHint'),
                        trailing: Switch(
                          value: p.confirmMultilinePaste,
                          onChanged: (v) => controller.updatePreferences(
                            controller.preferences.copyWith(
                              confirmMultilinePaste: v,
                            ),
                          ),
                        ),
                      ),
                      _RowSetting(
                        label: s.t('settings.terminalLinkSniffing'),
                        description: s.t('settings.terminalLinkSniffingHint'),
                        trailing: Switch(
                          value: p.terminalLinkSniffing,
                          onChanged: (v) => controller.updatePreferences(
                            controller.preferences.copyWith(
                              terminalLinkSniffing: v,
                            ),
                          ),
                        ),
                      ),
                      _RowSetting(
                        label: '高对比度主题',
                        trailing: Switch(
                          value: p.highContrast,
                          onChanged: (v) => controller.updatePreferences(
                            p.copyWith(highContrast: v),
                          ),
                        ),
                      ),
                      _RowSetting(
                        label: '界面语言',
                        trailing: OrbitDropdown<String>(
                          value: p.locale,
                          items: const [
                            DropdownMenuItem(
                              value: 'zh-CN',
                              child: Text('简体中文'),
                            ),
                            DropdownMenuItem(
                              value: 'en-US',
                              child: Text('English'),
                            ),
                          ],
                          onChanged: (v) {
                            if (v != null) {
                              controller.updatePreferences(
                                p.copyWith(locale: v),
                              );
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  _buildSshKeepaliveSection(context),
                  const SizedBox(height: 16),
                  _SectionCard(
                    title: s.t('settings.sftp'),
                    children: [
                      _RowSetting(
                        label: '默认显示隐藏文件（以 . 开头）',
                        trailing: Switch(
                          value: p.sftpShowHidden,
                          onChanged: (v) => controller.updatePreferences(
                            p.copyWith(sftpShowHidden: v),
                          ),
                        ),
                      ),
                      _RowSetting(
                        label: s.t('settings.sftpPreserveMtime'),
                        trailing: Switch(
                          value: p.sftpPreserveMtime,
                          onChanged: (v) => controller.updatePreferences(
                            p.copyWith(sftpPreserveMtime: v),
                          ),
                        ),
                      ),
                      _RowSetting(
                        label: s.t('settings.sftpConcurrency'),
                        trailing: OrbitDropdown<int>(
                          value:
                              const {
                                1,
                                2,
                                4,
                                6,
                                8,
                                12,
                              }.contains(p.sftpConcurrency)
                              ? p.sftpConcurrency
                              : 4,
                          items: const [
                            DropdownMenuItem(value: 1, child: Text('1 路 (串行)')),
                            DropdownMenuItem(value: 2, child: Text('2 路并发')),
                            DropdownMenuItem(
                              value: 4,
                              child: Text('4 路并发（推荐）'),
                            ),
                            DropdownMenuItem(value: 6, child: Text('6 路并发')),
                            DropdownMenuItem(value: 8, child: Text('8 路并发')),
                            DropdownMenuItem(value: 12, child: Text('12 路并发')),
                          ],
                          onChanged: (v) {
                            if (v != null) {
                              controller.updatePreferences(
                                p.copyWith(sftpConcurrency: v),
                              );
                            }
                          },
                        ),
                      ),
                      _RowSetting(
                        label: '全局传输限速（0 = 不限速，支持传输中实时生效）',
                        trailing: OrbitDropdown<int>(
                          value:
                              const {
                                0,
                                1024 * 1024,
                                5 * 1024 * 1024,
                                20 * 1024 * 1024,
                                50 * 1024 * 1024,
                                100 * 1024 * 1024,
                              }.contains(p.sftpSpeedLimitBps)
                              ? p.sftpSpeedLimitBps
                              : 0,
                          items: const [
                            DropdownMenuItem(value: 0, child: Text('不限速')),
                            DropdownMenuItem(
                              value: 1024 * 1024,
                              child: Text('1 MB/s'),
                            ),
                            DropdownMenuItem(
                              value: 5 * 1024 * 1024,
                              child: Text('5 MB/s'),
                            ),
                            DropdownMenuItem(
                              value: 20 * 1024 * 1024,
                              child: Text('20 MB/s'),
                            ),
                            DropdownMenuItem(
                              value: 50 * 1024 * 1024,
                              child: Text('50 MB/s'),
                            ),
                            DropdownMenuItem(
                              value: 100 * 1024 * 1024,
                              child: Text('100 MB/s'),
                            ),
                          ],
                          onChanged: (v) {
                            if (v != null) {
                              controller.updatePreferences(
                                p.copyWith(sftpSpeedLimitBps: v),
                              );
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                  if (isDesktopPlatform) ...[
                    const SizedBox(height: 16),
                    _SectionCard(
                      title: s.t('settings.tray'),
                      children: [
                        _RowSetting(
                          label: '点击标题栏关闭按钮行为',
                          description:
                              '最小化与后台驻留会保留底部任务栏运行状态与系统托盘图标，并自动启用后台零积压静默运行。',
                          trailing: OrbitDropdown<String>(
                            value: p.tray.closeAction == 'quit'
                                ? 'quit'
                                : 'minimize',
                            items: const [
                              DropdownMenuItem(
                                value: 'quit',
                                child: Text('直接退出应用'),
                              ),
                              DropdownMenuItem(
                                value: 'minimize',
                                child: Text('最小化到后台（保留任务栏状态）'),
                              ),
                            ],
                            onChanged: (v) {
                              if (v != null) {
                                controller.updatePreferences(
                                  p.copyWith(
                                    tray: p.tray.copyWith(closeAction: v),
                                  ),
                                );
                              }
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    _SectionCard(
                      title: s.t('settings.migration'),
                      children: [
                        _RowSetting(
                          label: controller.legacyDbDetected
                              ? '检测到旧版 Electron 数据库（orbit.sqlite），可无损导入主机与分组'
                              : '未自动检测到默认路径下的旧版数据库',
                          trailing: ElevatedButton.icon(
                            onPressed: controller.legacyDbDetected
                                ? controller.importLegacyDb
                                : null,
                            icon: const Icon(LucideIcons.download, size: 14),
                            label: Text(s.t('settings.importNow')),
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 16),
                  _buildUpdateSection(context),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  static String _formatKeepaliveSecondsSummary(int secs, bool isEn) {
    if (secs <= 0) return isEn ? 'Off' : '已关闭';
    if (secs < 60) return isEn ? 'Every ${secs}s' : '每 $secs 秒';
    final mins = secs ~/ 60;
    final rem = secs % 60;
    if (rem == 0) return isEn ? 'Every ${mins}m' : '每 $mins 分钟（${secs}s）';
    return isEn ? 'Every ${mins}m ${rem}s' : '每 $mins 分 $rem 秒';
  }

  static String _formatKeepaliveMinutesSummary(int mins, bool isEn) {
    if (mins <= 0) return isEn ? 'Unlimited' : '持续保活（不限时）';
    if (mins < 60) return isEn ? 'Stop after ${mins}m idle' : '空闲 $mins 分钟后停止';
    final hours = mins ~/ 60;
    final rem = mins % 60;
    if (rem == 0) {
      if (hours % 24 == 0) {
        final days = hours ~/ 24;
        return isEn ? 'Stop after ${days}d idle' : '空闲 $days 天后停止';
      }
      return isEn ? 'Stop after ${hours}h idle' : '空闲 $hours 小时后停止';
    }
    return isEn
        ? 'Stop after ${hours}h ${rem}m idle'
        : '空闲 $hours 小时 $rem 分钟后停止';
  }

  Widget _buildSshKeepaliveSection(BuildContext context) {
    final c = context.orbit;
    final p = controller.preferences;
    final s = controller.strings;
    final isEn = p.locale == 'en-US';
    final maxCountChoices = const [0, 1, 3, 5, 10, 20];
    final currentMaxCount = maxCountChoices.contains(p.sshKeepaliveMaxCount)
        ? p.sshKeepaliveMaxCount
        : 3;

    final intervalLabel = _formatKeepaliveSecondsSummary(
      p.sshKeepaliveInterval,
      isEn,
    );
    final retryLabel = p.sshKeepaliveMaxCount == 0
        ? (isEn ? 'Never auto-disconnect' : '仅发心跳不断开')
        : (isEn
              ? '${p.sshKeepaliveMaxCount} missed -> disconnect'
              : '连续 ${p.sshKeepaliveMaxCount} 次无响应断开');
    final durationLabel = _formatKeepaliveMinutesSummary(
      p.sshKeepaliveMaxDurationMinutes,
      isEn,
    );
    final scopeLabel = p.sshKeepaliveOverrideHost
        ? (isEn ? 'Overrides all hosts' : '已统一覆盖全部主机')
        : (isEn ? 'Default for new & quick connect' : '作用于新建主机与快速连接');
    final activeSsh = controller.activeSshSessionCount;
    final summaryText = [
      intervalLabel,
      if (p.sshKeepaliveInterval > 0 || !p.sshKeepaliveOverrideHost) ...[
        retryLabel,
        durationLabel,
        if (p.sshKeepaliveAntiIdleNul)
          (isEn ? 'Anti-TMOUT NUL on' : '防 TMOUT 已开启'),
      ],
      scopeLabel,
      if (activeSsh > 0)
        (isEn
            ? 'Live on $activeSsh SSH session(s)'
            : '已实时同步 $activeSsh 个活动 SSH 会话'),
    ].join(' · ');

    return _SectionCard(
      key: const ValueKey('settings-ssh-keepalive-section'),
      title: s.t('settings.sshKeepalive'),
      children: [
        Container(
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: 6),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: p.sshKeepaliveInterval > 0
                ? c.accentPrimarySoft
                : c.surface2,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: p.sshKeepaliveInterval > 0
                  ? c.accentPrimaryRing
                  : c.borderSubtle,
            ),
          ),
          child: Row(
            children: [
              Icon(
                LucideIcons.activity,
                size: 13.5,
                color: p.sshKeepaliveInterval > 0
                    ? c.accentPrimary
                    : c.textMuted,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  summaryText,
                  key: const ValueKey('ssh-keepalive-summary'),
                  style: TextStyle(
                    color: p.sshKeepaliveInterval > 0
                        ? c.textPrimary
                        : c.textSecondary,
                    fontSize: 11.5,
                  ),
                ),
              ),
            ],
          ),
        ),
        _KeepaliveNumberSetting(
          fieldKey: const ValueKey('ssh-keepalive-interval-input'),
          label: s.t('settings.sshKeepaliveInterval'),
          description: s.t('settings.sshKeepaliveIntervalHint'),
          value: p.sshKeepaliveInterval,
          max: 3600,
          unit: isEn ? 'sec' : '秒',
          presets: [
            (value: 0, label: isEn ? 'Off' : '关闭'),
            const (value: 15, label: '15s'),
            const (value: 30, label: '30s'),
            const (value: 60, label: '60s'),
            const (value: 120, label: '120s'),
            const (value: 300, label: '300s'),
          ],
          onCommit: (next) => controller.updatePreferences(
            controller.preferences.copyWith(sshKeepaliveInterval: next),
          ),
        ),
        _RowSetting(
          label: s.t('settings.sshKeepaliveOverrideHost'),
          description: s.t('settings.sshKeepaliveOverrideHostHint'),
          trailing: Switch(
            key: const ValueKey('ssh-keepalive-override-switch'),
            value: p.sshKeepaliveOverrideHost,
            onChanged: (v) => controller.updatePreferences(
              controller.preferences.copyWith(sshKeepaliveOverrideHost: v),
            ),
          ),
        ),
        _RowSetting(
          label: s.t('settings.sshKeepaliveMaxCount'),
          description: s.t('settings.sshKeepaliveMaxCountHint'),
          trailing: OrbitDropdown<int>(
            key: const ValueKey('ssh-keepalive-max-count-dropdown'),
            value: currentMaxCount,
            items: [
              DropdownMenuItem(
                value: 0,
                child: Text(isEn ? '0 (probe only)' : '0 次（仅发心跳不断开）'),
              ),
              DropdownMenuItem(value: 1, child: Text(isEn ? '1 miss' : '1 次')),
              DropdownMenuItem(
                value: 3,
                child: Text(isEn ? '3 misses (default)' : '3 次（推荐）'),
              ),
              DropdownMenuItem(
                value: 5,
                child: Text(isEn ? '5 misses' : '5 次'),
              ),
              DropdownMenuItem(
                value: 10,
                child: Text(isEn ? '10 misses' : '10 次'),
              ),
              DropdownMenuItem(
                value: 20,
                child: Text(isEn ? '20 misses' : '20 次'),
              ),
            ],
            onChanged: (v) {
              if (v != null) {
                controller.updatePreferences(
                  controller.preferences.copyWith(sshKeepaliveMaxCount: v),
                );
              }
            },
          ),
        ),
        _KeepaliveNumberSetting(
          fieldKey: const ValueKey('ssh-keepalive-duration-input'),
          label: s.t('settings.sshKeepaliveMaxDuration'),
          description: s.t('settings.sshKeepaliveMaxDurationHint'),
          value: p.sshKeepaliveMaxDurationMinutes,
          max: 10080,
          unit: isEn ? 'min' : '分钟',
          presets: [
            (value: 0, label: isEn ? 'Unlimited' : '不限时'),
            (value: 30, label: isEn ? '30m' : '30 分钟'),
            (value: 60, label: isEn ? '1h' : '1 小时'),
            (value: 120, label: isEn ? '2h' : '2 小时'),
            (value: 480, label: isEn ? '8h' : '8 小时'),
            (value: 1440, label: isEn ? '24h' : '24 小时'),
          ],
          onCommit: (next) => controller.updatePreferences(
            controller.preferences.copyWith(
              sshKeepaliveMaxDurationMinutes: next,
            ),
          ),
        ),
        _RowSetting(
          label: s.t('settings.sshKeepaliveAntiIdleNul'),
          description: s.t('settings.sshKeepaliveAntiIdleNulHint'),
          trailing: Switch(
            key: const ValueKey('ssh-keepalive-anti-idle-switch'),
            value: p.sshKeepaliveAntiIdleNul,
            onChanged: (v) => controller.updatePreferences(
              controller.preferences.copyWith(sshKeepaliveAntiIdleNul: v),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildUpdateSection(BuildContext context) {
    final c = context.orbit;
    final p = controller.preferences;
    final s = controller.strings;
    final state = controller.updateState;
    final release = state.latestRelease;
    final asset = release?.installerAsset;
    final isWindowsMsi =
        Platform.isWindows &&
        (asset?.name.toLowerCase().endsWith('.msi') ?? false);
    final isAndroidApk =
        Platform.isAndroid &&
        (asset?.name.toLowerCase().endsWith('.apk') ?? false);

    final statusDescription = switch (state.phase) {
      AppUpdatePhase.checking => s.t('updates.checking'),
      AppUpdatePhase.upToDate => s.t('updates.upToDate'),
      AppUpdatePhase.available =>
        '${s.t('updates.foundTitle')} v${release?.version ?? ''}',
      AppUpdatePhase.downloading =>
        state.totalBytes > 0
            ? '${s.t('updates.downloading')} ${((state.progress ?? 0) * 100).round()}% (${formatBytes(state.downloadedBytes)} / ${formatBytes(state.totalBytes)})'
            : '${s.t('updates.downloading')} ${formatBytes(state.downloadedBytes)}',
      AppUpdatePhase.readyToInstall =>
        'v${release?.version ?? ''} · ${s.t('updates.readyToInstall')}',
      AppUpdatePhase.error => state.errorMessage ?? s.t('updates.upToDate'),
      AppUpdatePhase.idle =>
        'GitHub Releases · ${controller.updateReleasesUrl.replaceFirst('https://github.com/', '')}',
    };

    void openDialog() {
      if (onOpenUpdateDialog != null) {
        onOpenUpdateDialog!();
        return;
      }
      unawaited(
        showDialog<void>(
          context: context,
          animationStyle: OrbitMotion.animationStyleOf(context),
          builder: (_) => AppUpdateDialog(
            controller: controller,
            onInstallAndQuit: onQuitForUpdate,
          ),
        ),
      );
    }

    return _SectionCard(
      title: s.t('settings.updates'),
      children: [
        _RowSetting(
          label: '${s.t('updates.currentVersion')} v${state.currentVersion}',
          description: statusDescription,
          trailing: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (state.phase == AppUpdatePhase.downloading)
                OutlinedButton(
                  onPressed: controller.cancelUpdateDownload,
                  child: Text(s.t('updates.cancelDownload')),
                )
              else if (state.phase == AppUpdatePhase.readyToInstall) ...[
                OutlinedButton(
                  onPressed: () =>
                      unawaited(controller.revealDownloadedUpdateFolder()),
                  child: Text(s.t('updates.openFolder')),
                ),
                ElevatedButton.icon(
                  onPressed: () async {
                    final ok = await controller
                        .launchDownloadedUpdateInstaller();
                    if (ok && isWindowsMsi && onQuitForUpdate != null) {
                      await onQuitForUpdate!();
                    }
                  },
                  icon: const Icon(LucideIcons.rocket, size: 14),
                  label: Text(
                    isWindowsMsi || isAndroidApk
                        ? s.t('updates.installNow')
                        : s.t('updates.openInstaller'),
                  ),
                ),
              ] else if (state.phase == AppUpdatePhase.available &&
                  release != null) ...[
                OutlinedButton(
                  onPressed: openDialog,
                  child: Text(s.t('updates.viewDetails')),
                ),
                ElevatedButton.icon(
                  onPressed: () => unawaited(controller.downloadUpdate()),
                  icon: const Icon(LucideIcons.download, size: 14),
                  label: Text(
                    asset != null
                        ? s.t('updates.download')
                        : s.t('updates.openReleasePage'),
                  ),
                ),
              ] else
                ElevatedButton.icon(
                  onPressed: state.phase == AppUpdatePhase.checking
                      ? null
                      : () async {
                          final res = await controller.checkForUpdates();
                          if (context.mounted &&
                              res.phase == AppUpdatePhase.available) {
                            openDialog();
                          }
                        },
                  icon: const Icon(LucideIcons.refreshCw, size: 14),
                  label: Text(
                    state.phase == AppUpdatePhase.checking
                        ? s.t('updates.checking')
                        : s.t('updates.checkNow'),
                  ),
                ),
              OutlinedButton.icon(
                onPressed: () => unawaited(
                  controller.openExternalLink(
                    release?.htmlUrl.isNotEmpty == true
                        ? release!.htmlUrl
                        : controller.updateReleasesUrl,
                  ),
                ),
                icon: const Icon(LucideIcons.externalLink, size: 13),
                label: Text(s.t('updates.openReleasePage')),
              ),
            ],
          ),
        ),
        if (state.phase == AppUpdatePhase.downloading)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: LinearProgressIndicator(
              value: state.progress,
              minHeight: 5,
              borderRadius: BorderRadius.circular(999),
              backgroundColor: c.surface2,
              color: c.accentPrimary,
            ),
          ),
        _RowSetting(
          label: s.t('settings.autoCheckUpdates'),
          description: s.t('settings.autoCheckUpdatesHint'),
          trailing: Switch(
            value: p.autoCheckUpdates,
            onChanged: (v) => controller.updatePreferences(
              controller.preferences.copyWith(autoCheckUpdates: v),
            ),
          ),
        ),
      ],
    );
  }

  List<Widget> _panelTypography(BuildContext context) {
    final c = context.orbit;
    final p = controller.preferences.panelTypography;
    final t = controller.strings.t;
    void save(PanelTypography value) => controller.updatePreferences(
      controller.preferences.copyWith(panelTypography: value),
    );
    final effectiveHeadingLatin = p.heading.id == 'follow-panel'
        ? p.body
        : p.heading;
    return [
      _fontSetting(
        context,
        t('typography.bodyFont'),
        p.body,
        FontRole.panel,
        (v) => save(p.copyWith(body: v)),
        script: FontScript.latin,
      ),
      _fontSetting(
        context,
        t('typography.bodyCjkFont'),
        p.bodyCjk,
        FontRole.panel,
        (v) => save(p.copyWith(bodyCjk: v)),
        script: FontScript.cjk,
        description: isCjkFontChoice(p.body) && p.bodyCjk.id != autoCjkFontId
            ? t('typography.cjkShadowedHint')
            : null,
      ),
      _fontSetting(
        context,
        t('typography.headingFont'),
        p.heading,
        FontRole.display,
        (v) => save(p.copyWith(heading: v)),
        script: FontScript.latin,
      ),
      _fontSetting(
        context,
        t('typography.headingCjkFont'),
        p.headingCjk,
        FontRole.display,
        (v) => save(p.copyWith(headingCjk: v)),
        script: FontScript.cjk,
        description:
            isCjkFontChoice(effectiveHeadingLatin) &&
                p.headingCjk.id != autoCjkFontId
            ? t('typography.cjkShadowedHint')
            : null,
      ),
      _TypographySlider(
        t('typography.size'),
        p.size,
        11,
        20,
        18,
        (v) => save(p.copyWith(size: v)),
        unit: ' px',
      ),
      _TypographySlider(
        t('typography.lineHeight'),
        p.lineHeight,
        1.15,
        1.9,
        15,
        (v) => save(p.copyWith(lineHeight: v)),
      ),
      _TypographySlider(
        t('typography.spacing'),
        p.letterSpacing,
        -0.5,
        3,
        35,
        (v) => save(p.copyWith(letterSpacing: v)),
        unit: ' px',
      ),
      _choice(
        t('typography.weight'),
        p.weight,
        PanelTypography.weights,
        (v) => save(p.copyWith(weight: v)),
      ),
      _toggle(
        t('typography.panelCopy'),
        p.copyOnSelect,
        (v) => save(p.copyWith(copyOnSelect: v)),
      ),
      _toggle(
        t('typography.customColors'),
        p.colorsEnabled,
        (v) => save(p.copyWith(colorsEnabled: v)),
      ),
      if (p.colorsEnabled)
        ..._colorSettings(
          context,
          p.colors,
          (v) => save(p.copyWith(colors: v)),
        ),
      Container(
        width: double.infinity,
        margin: const EdgeInsets.symmetric(vertical: 8),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: c.appBg,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: c.borderSubtle),
        ),
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: t('typography.headingSample'),
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const TextSpan(text: '\nSSH / SFTP • 0123456789 • 中文排版'),
            ],
          ),
        ),
      ),
      TextButton.icon(
        onPressed: () => save(const PanelTypography()),
        icon: const Icon(LucideIcons.rotateCcw, size: 13),
        label: Text(t('typography.reset')),
      ),
    ];
  }

  List<Widget> _terminalTypography(BuildContext context) {
    final c = context.orbit;
    final p = controller.preferences;
    final term = p.terminalTypography;
    final t = controller.strings.t;
    final families = resolveFontStack(
      term.font,
      FontRole.terminal,
      cjkChoice: term.cjkFont,
    );
    void save(TerminalTypography value) => controller.updatePreferences(
      controller.preferences.copyWith(terminalTypography: value),
    );
    return [
      _fontSetting(
        context,
        t('typography.terminalFont'),
        term.font,
        FontRole.terminal,
        (v) => save(term.copyWith(font: v)),
        script: FontScript.latin,
      ),
      _fontSetting(
        context,
        t('typography.terminalCjkFont'),
        term.cjkFont,
        FontRole.terminal,
        (v) => save(term.copyWith(cjkFont: v)),
        script: FontScript.cjk,
        description:
            isCjkFontChoice(term.font) && term.cjkFont.id != autoCjkFontId
            ? t('typography.cjkShadowedHint')
            : null,
      ),
      _TypographySlider(t('typography.size'), p.terminalFontSize, 10, 28, 18, (
        v,
      ) {
        controller.updatePreferences(
          controller.preferences.copyWith(terminalFontSize: v),
        );
      }, unit: ' px'),
      _TypographySlider(
        t('typography.lineHeight'),
        p.terminalLineHeight,
        1.0,
        1.8,
        40,
        (v) {
          controller.updatePreferences(
            controller.preferences.copyWith(terminalLineHeight: v),
          );
        },
      ),
      _TypographySlider(
        t('typography.spacing'),
        term.letterSpacing,
        -1,
        4,
        10,
        (v) => save(term.copyWith(letterSpacing: v)),
        unit: ' px',
      ),
      _choice(
        t('typography.weight'),
        term.weight,
        PanelTypography.weights,
        (v) => save(term.copyWith(weight: v)),
      ),
      _choice(
        t('typography.boldWeight'),
        term.boldWeight,
        TerminalTypography.boldWeights,
        (v) => save(term.copyWith(boldWeight: v)),
      ),
      _choice(
        t('typography.contrast'),
        term.minimumContrast,
        [1.0, 2.5, 4.5, 7.0],
        (v) => save(term.copyWith(minimumContrast: v)),
      ),
      _toggle(t('typography.ligatures'), p.terminalLigatures, (v) {
        controller.updatePreferences(
          controller.preferences.copyWith(terminalLigatures: v),
        );
      }),
      _toggle(
        t('typography.customColors'),
        term.colorsEnabled,
        (v) => save(term.copyWith(colorsEnabled: v)),
      ),
      if (term.colorsEnabled)
        ..._colorSettings(
          context,
          term.colors,
          (v) => save(term.copyWith(colors: v)),
        ),
      Container(
        width: double.infinity,
        margin: const EdgeInsets.symmetric(vertical: 8),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: term.colorsEnabled
              ? typographyColor(term.colors['background']!)
              : c.terminalBg,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: c.borderControl),
        ),
        child: Text(
          'ssh deploy@server  →  中文\nif (count >= 10 && ok != false) => run();',
          textScaler: TextScaler.noScaling,
          style: TextStyle(
            color: term.colorsEnabled
                ? typographyColor(term.colors['foreground']!)
                : c.textPrimary,
            fontFamily: families.first,
            fontFamilyFallback: families.skip(1).toList(),
            fontSize: p.terminalFontSize,
            height: p.terminalLineHeight,
            letterSpacing: term.letterSpacing,
            fontWeight: typographyWeight(term.weight),
            fontFeatures: [
              FontFeature('liga', p.terminalLigatures ? 1 : 0),
              FontFeature('calt', p.terminalLigatures ? 1 : 0),
            ],
          ),
        ),
      ),
      TextButton.icon(
        onPressed: () => controller.updatePreferences(
          controller.preferences.copyWith(
            terminalTypography: const TerminalTypography(),
            terminalFontSize: 14,
            terminalLineHeight: 1.28,
            terminalLigatures: true,
          ),
        ),
        icon: const Icon(LucideIcons.rotateCcw, size: 13),
        label: Text(t('typography.reset')),
      ),
    ];
  }

  Widget _fontSetting(
    BuildContext context,
    String label,
    FontChoice choice,
    FontRole role,
    ValueChanged<FontChoice> save, {
    FontScript script = FontScript.latin,
    String? description,
  }) {
    final t = controller.strings.t;
    final wantCjk = script == FontScript.cjk;
    final ids = {
      if (wantCjk) autoCjkFontId,
      if (role == FontRole.display) 'follow-panel',
      ...fontPresets.entries
          .where(
            (e) => e.value.roles.contains(role) && e.value.isCjk == wantCjk,
          )
          .map((e) => e.key),
      ...systemFontIds(role, script: script),
      'custom',
      choice.id,
    };
    String display(String id) => switch (id) {
      autoCjkFontId => t('typography.autoCjk'),
      'embedded-lxgw-wenkai' => t('typography.wenkai'),
      'embedded-lxgw-wenkai-mono' => t('typography.wenkaiMono'),
      'embedded-smiley-sans' => t('typography.smileySans'),
      'embedded-noto-sans-sc' => t('typography.notoSansSc'),
      'embedded-noto-serif-sc' => t('typography.notoSerifSc'),
      'embedded-zcool-xiaowei' => t('typography.zcoolXiaoWei'),
      'embedded-ma-shan-zheng' => t('typography.maShanZheng'),
      'system-sarasa-term-sc' => t('typography.sarasaTermSc'),
      'system-microsoft-yahei' => t('typography.microsoftYaHei'),
      'system-stzhongsong' => t('typography.stZhongsong'),
      'system-kaiti' => t('typography.kaiti'),
      'system-fangsong' => t('typography.fangsong'),
      'os:DengXian' => t('typography.dengxian'),
      'os:SimHei' => t('typography.simhei'),
      'os:SimSun' => t('typography.simsun'),
      'system-default-ui' => t('typography.system'),
      'system-default-display' => t('typography.systemHeading'),
      'follow-panel' =>
        wantCjk ? t('typography.followPanelCjk') : t('typography.followPanel'),
      'custom' =>
        choice.custom.isEmpty ? t('typography.customFont') : choice.custom,
      _ =>
        fontPresets[id]?.family ??
            (id.startsWith('os:') ? id.substring(3) : id),
    };
    return _RowSetting(
      label: label,
      description: description,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (choice.id == 'custom') ...[
            OrbitIconAction(
              tooltip: t('typography.customFont'),
              icon: LucideIcons.pencil,
              onTap: () async {
                final value = await _editValue(
                  context,
                  t('typography.customFont'),
                  choice.custom,
                );
                if (context.mounted && value != null) {
                  save((id: 'custom', custom: value));
                }
              },
            ),
            const SizedBox(width: 4),
          ],
          OrbitDropdown<String>(
            width: 218,
            isExpanded: true,
            value: choice.id,
            items: [
              for (final id in ids)
                DropdownMenuItem(
                  value: id,
                  child: Text(display(id), overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (id) async {
              if (id == null) return;
              if (id == 'custom') {
                final value = await _editValue(
                  context,
                  t('typography.customFont'),
                  choice.custom,
                );
                if (context.mounted && value != null) {
                  save((id: id, custom: value));
                }
              } else {
                save((id: id, custom: choice.custom));
              }
            },
          ),
        ],
      ),
    );
  }

  Widget _choice<T>(
    String label,
    T current,
    List<T> values,
    ValueChanged<T> save,
  ) => _RowSetting(
    label: label,
    trailing: OrbitDropdown<T>(
      value: current,
      items: [
        for (final v in {...values, current})
          DropdownMenuItem(value: v, child: Text('$v')),
      ],
      onChanged: (v) {
        if (v != null) save(v);
      },
    ),
  );

  Widget _toggle(String label, bool value, ValueChanged<bool> save) =>
      _RowSetting(
        label: label,
        trailing: Switch(value: value, onChanged: save),
      );

  List<Widget> _colorSettings(
    BuildContext context,
    Map<String, String> colors,
    ValueChanged<Map<String, String>> save,
  ) => [
    for (final entry in colors.entries)
      _RowSetting(
        label: controller.strings.t('typography.color.${entry.key}'),
        trailing: OutlinedButton.icon(
          icon: Container(
            width: 12,
            height: 12,
            decoration: BoxDecoration(
              color: typographyColor(entry.value),
              borderRadius: BorderRadius.circular(2.5),
              border: Border.all(color: context.orbit.borderControl),
            ),
          ),
          label: Text(
            entry.value,
            style: const TextStyle(fontFamily: 'JetBrains Mono', fontSize: 12),
          ),
          onPressed: () async {
            final value = await _editValue(
              context,
              controller.strings.t('typography.color.${entry.key}'),
              entry.value,
              color: true,
            );
            if (context.mounted && value != null) {
              save({...colors, entry.key: value});
            }
          },
        ),
      ),
  ];

  Future<String?> _editValue(
    BuildContext context,
    String title,
    String value, {
    bool color = false,
  }) {
    final t = controller.strings.t;
    return showDialog<String>(
      context: context,
      animationStyle: OrbitMotion.animationStyleOf(context),
      builder: (_) => _CustomValueDialog(
        title: title,
        initialValue: value,
        color: color,
        hintText: color ? '#d4af63' : t('typography.customHint'),
        invalidColorText: t('typography.colorInvalid'),
        cancelText: t('typography.cancel'),
        applyText: t('typography.apply'),
      ),
    );
  }
}

class _CustomValueDialog extends StatefulWidget {
  const _CustomValueDialog({
    required this.title,
    required this.initialValue,
    required this.color,
    required this.hintText,
    required this.invalidColorText,
    required this.cancelText,
    required this.applyText,
  });

  final String title;
  final String initialValue;
  final bool color;
  final String hintText;
  final String invalidColorText;
  final String cancelText;
  final String applyText;

  @override
  State<_CustomValueDialog> createState() => _CustomValueDialogState();
}

class _CustomValueDialogState extends State<_CustomValueDialog> {
  final _form = GlobalKey<FormState>();
  late final TextEditingController _ctrl;
  late String _draft;

  @override
  void initState() {
    super.initState();
    _draft = widget.initialValue;
    _ctrl = TextEditingController(text: widget.initialValue);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    if (_form.currentState!.validate()) Navigator.pop(context, _draft);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final parsedColor =
        widget.color && RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(_draft)
        ? typographyColor(_draft)
        : null;
    return OrbitDialogShell(
      icon: widget.color ? LucideIcons.palette : LucideIcons.type,
      title: widget.title,
      subtitle: widget.color ? '支持 6 位十六进制颜色值（如 #D4AF63）' : '输入系统或内置字体名称',
      maxWidth: 420,
      footerHint: 'Enter 应用 · Esc 取消',
      onClose: () => Navigator.pop(context),
      body: Form(
        key: _form,
        child: OrbitFocusRing(
          child: TextFormField(
            controller: _ctrl,
            autofocus: true,
            textAlignVertical: TextAlignVertical.center,
            style: TextStyle(
              color: c.textPrimary,
              fontSize: 13,
              fontFamily: widget.color ? 'JetBrains Mono' : null,
            ),
            decoration: InputDecoration(
              hintText: widget.hintText,
              prefixIcon: widget.color
                  ? Center(
                      widthFactor: 1.0,
                      child: Container(
                        width: 16,
                        height: 16,
                        decoration: BoxDecoration(
                          color: parsedColor ?? c.surface2,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: c.borderControl),
                        ),
                      ),
                    )
                  : const Icon(LucideIcons.type, size: 14.5),
              prefixIconConstraints: const BoxConstraints(
                minWidth: 36,
                minHeight: 36,
              ),
              suffixIcon: _ctrl.text.isNotEmpty
                  ? Center(
                      widthFactor: 1.0,
                      child: OrbitClearButton(
                        onTap: () {
                          _ctrl.clear();
                          setState(() => _draft = '');
                        },
                      ),
                    )
                  : null,
              suffixIconConstraints: const BoxConstraints(
                minWidth: 32,
                minHeight: 36,
              ),
            ),
            onChanged: (text) => setState(() => _draft = text.trim()),
            onFieldSubmitted: (_) => _submit(),
            validator: (text) {
              if (widget.color &&
                  !RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(_draft)) {
                return widget.invalidColorText;
              }
              return null;
            },
          ),
        ),
      ),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.pop(context),
          child: Text(widget.cancelText),
        ),
        ElevatedButton(onPressed: _submit, child: Text(widget.applyText)),
      ],
    );
  }
}

class _TypographySlider extends StatefulWidget {
  const _TypographySlider(
    this.label,
    this.value,
    this.min,
    this.max,
    this.divisions,
    this.save, {
    this.unit = '',
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final ValueChanged<double> save;
  final String unit;

  @override
  State<_TypographySlider> createState() => _TypographySliderState();
}

class _TypographySliderState extends State<_TypographySlider> {
  double? _dragValue;

  @override
  Widget build(BuildContext context) {
    final value = (_dragValue ?? widget.value).clamp(widget.min, widget.max);
    return _RowSetting(
      label: '${widget.label} (${value.toStringAsFixed(2)}${widget.unit})',
      trailing: SizedBox(
        width: 220,
        child: Slider(
          value: value,
          min: widget.min,
          max: widget.max,
          divisions: widget.divisions,
          onChanged: (v) => setState(() => _dragValue = v),
          onChangeEnd: (v) {
            setState(() => _dragValue = null);
            widget.save(v);
          },
        ),
      ),
    );
  }
}

class _KeepaliveNumberSetting extends StatefulWidget {
  const _KeepaliveNumberSetting({
    required this.fieldKey,
    required this.label,
    required this.description,
    required this.value,
    required this.max,
    required this.unit,
    required this.presets,
    required this.onCommit,
  });

  final Key fieldKey;
  final String label;
  final String description;
  final int value;
  final int max;
  final String unit;
  final List<({int value, String label})> presets;
  final ValueChanged<int> onCommit;

  @override
  State<_KeepaliveNumberSetting> createState() =>
      _KeepaliveNumberSettingState();
}

class _KeepaliveNumberSettingState extends State<_KeepaliveNumberSetting> {
  late final TextEditingController _ctrl = TextEditingController(
    text: '${widget.value}',
  );
  late final FocusNode _focusNode = FocusNode()..addListener(_onFocusChange);

  @override
  void didUpdateWidget(covariant _KeepaliveNumberSetting oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value && !_focusNode.hasFocus) {
      final text = '${widget.value}';
      if (_ctrl.text != text) {
        _ctrl.text = text;
      }
    }
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_onFocusChange)
      ..dispose();
    _ctrl.dispose();
    super.dispose();
  }

  void _onFocusChange() {
    if (!_focusNode.hasFocus) {
      _commitText(_ctrl.text);
    }
  }

  void _commitText(String raw) {
    final trimmed = raw.trim();
    final parsed = trimmed.isEmpty ? 0 : int.tryParse(trimmed);
    final next = (parsed ?? widget.value).clamp(0, widget.max);
    final canonical = '$next';
    if (_ctrl.text != canonical) {
      _ctrl.value = TextEditingValue(
        text: canonical,
        selection: TextSelection.collapsed(offset: canonical.length),
      );
    }
    if (next != widget.value) {
      widget.onCommit(next);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: c.borderSubtle)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.label,
                      style: TextStyle(color: c.textSecondary, fontSize: 13),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      widget.description,
                      style: TextStyle(color: c.textMuted, fontSize: 12),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 124,
                height: 32,
                child: OrbitFocusRing(
                  child: TextField(
                    key: widget.fieldKey,
                    controller: _ctrl,
                    focusNode: _focusNode,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    textAlign: TextAlign.right,
                    textAlignVertical: TextAlignVertical.center,
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 12.5,
                      fontFamily: 'JetBrains Mono',
                    ),
                    decoration: InputDecoration(
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      suffixText: ' ${widget.unit}',
                      suffixStyle: TextStyle(
                        color: c.textMuted,
                        fontSize: 11.5,
                      ),
                    ),
                    onSubmitted: _commitText,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final preset in widget.presets)
                _KeepalivePresetChip(
                  label: preset.label,
                  selected: widget.value == preset.value,
                  onTap: () {
                    final canonical = '${preset.value}';
                    _ctrl.value = TextEditingValue(
                      text: canonical,
                      selection: TextSelection.collapsed(
                        offset: canonical.length,
                      ),
                    );
                    if (preset.value != widget.value) {
                      widget.onCommit(preset.value);
                    }
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _KeepalivePresetChip extends StatelessWidget {
  const _KeepalivePresetChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      onTap: onTap,
      pressScale: 0.96,
      builder: (context, hovered, _) => AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: selected
              ? c.accentPrimarySoft
              : (hovered ? c.surface2 : c.appBg),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: selected
                ? c.accentPrimaryRing
                : (hovered ? c.borderControl : c.borderSubtle),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected
                ? c.accentPrimaryHover
                : (hovered ? c.textPrimary : c.textSecondary),
            fontSize: 11.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            fontFamily: 'JetBrains Mono',
          ),
        ),
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({super.key, required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.surface1,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 3,
                height: 15,
                decoration: BoxDecoration(
                  color: c.accentPrimary,
                  borderRadius: BorderRadius.circular(1.5),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          ...children,
        ],
      ),
    );
  }
}

class _RowSetting extends StatelessWidget {
  const _RowSetting({
    required this.label,
    this.description,
    required this.trailing,
  });

  final String label;
  final String? description;
  final Widget trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final heading = Text(
      label,
      style: TextStyle(color: c.textSecondary, fontSize: 13),
    );
    final hint = description;
    final text = hint == null
        ? heading
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              heading,
              const SizedBox(height: 4),
              Text(hint, style: TextStyle(color: c.textMuted, fontSize: 12)),
            ],
          );
    return LayoutBuilder(
      builder: (context, constraints) {
        final stack = constraints.maxWidth < 460;
        return Container(
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: c.borderSubtle)),
          ),
          child: stack
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    text,
                    const SizedBox(height: 6),
                    Align(alignment: Alignment.centerRight, child: trailing),
                  ],
                )
              : Row(
                  children: [
                    Expanded(child: text),
                    trailing,
                  ],
                ),
        );
      },
    );
  }
}
