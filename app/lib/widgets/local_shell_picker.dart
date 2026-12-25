import 'dart:async';

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import 'orbit_ui.dart';
import 'ssh_connecting_3d.dart';

/// Semantic icon matching each auto-detected local shell environment kind.
IconData localShellIcon(String kind) => switch (kind) {
  'wsl' => LucideIcons.layers,
  'git-bash' || 'git-cmd' => LucideIcons.gitBranch,
  'cmd' => LucideIcons.squareTerminal,
  'powershell' => LucideIcons.terminal,
  'msys2' => LucideIcons.box,
  'nushell' => LucideIcons.sparkles,
  _ => LucideIcons.terminal,
};

/// Theme-harmonized accent color for a local shell badge.
Color localShellAccent(OrbitColorTokens c, String kind) => switch (kind) {
  'wsl' => c.accentSecondary,
  'git-bash' || 'git-cmd' => c.seal,
  'powershell' => c.accentPrimaryHover,
  'msys2' || 'nushell' => c.accentSecondary,
  'agent' || 'multiplexer' => c.seal,
  _ => c.accentPrimary,
};

/// Human-readable OS / device platform name.
String platformDisplayName(String platform) => switch (platform.toLowerCase()) {
  'windows' => 'Windows',
  'macos' => 'macOS',
  'linux' => 'Linux',
  'android' => 'Android',
  'ios' => 'iOS',
  _ => platform.isEmpty ? 'Local' : platform,
};

/// Compact local terminal quick-launch split button placed in the desktop title
/// bar and mobile top bar. Left side opens the default auto-detected shell;
/// chevron/menu lists every sniffed environment (WSL, PowerShell, CMD, Git
/// Bash, Git CMD, Zsh, Bash, etc.) plus a live rescan action.
class LocalShellQuickButton extends StatelessWidget {
  const LocalShellQuickButton({
    super.key,
    required this.controller,
    this.compact = false,
  });

  final WorkbenchController controller;
  final bool compact;

  Future<void> _openMenu(BuildContext context) async {
    final s = controller.strings;
    final renderBox = context.findRenderObject() as RenderBox?;
    if (renderBox == null) return;
    final bottomLeft = renderBox.localToGlobal(
      Offset(0, renderBox.size.height + 4),
    );
    final shells = controller.localShells;
    final adapters = controller.terminalAdapters;
    final osName = platformDisplayName(controller.hostPlatform);

    final items = <PopupMenuEntry<String>>[
      OrbitPopupMenuHeader('${s.t('local.title')} · $osName'),
      for (final shell in shells)
        OrbitPopupMenuItem<String>(
          value: 'shell:${shell.id}',
          icon: localShellIcon(shell.kind),
          label: shell.isDefault
              ? '${shell.name} (${s.t('local.defaultTag')})'
              : shell.name,
          badge: shell.badge,
          accent: shell.isDefault,
        ),
      if (shells.isEmpty)
        OrbitPopupMenuItem<String>(
          value: 'empty',
          icon: LucideIcons.search,
          label: s.t('local.empty'),
          enabled: false,
        ),
      if (adapters.isNotEmpty) ...[
        const OrbitPopupMenuDivider(),
        OrbitPopupMenuHeader('终端适配器'),
        for (final adapter in adapters)
          OrbitPopupMenuItem<String>(
            value: 'adapter:${adapter.id}',
            icon: adapter.kind == 'multiplexer'
                ? LucideIcons.layers
                : LucideIcons.sparkles,
            label: adapter.name,
            badge: adapter.available ? adapter.badge : '未安装',
            enabled: adapter.available,
            accent: adapter.available,
          ),
      ],
      const OrbitPopupMenuDivider(),
      OrbitPopupMenuItem<String>(
        value: 'rescan',
        icon: LucideIcons.refreshCw,
        label: s.t('local.rescan'),
        shortcut: osName,
      ),
    ];

    final choice = await showOrbitContextMenu<String>(
      context: context,
      position: bottomLeft,
      items: items,
      minWidth: 242,
      maxWidth: 286,
    );
    if (choice == null) return;
    if (choice == 'rescan') {
      unawaited(controller.refreshLocalShells(showNoticeOnComplete: true));
      return;
    }
    if (choice.startsWith('shell:')) {
      final id = choice.substring('shell:'.length);
      final target = controller.localShells
          .where((e) => e.id == id)
          .firstOrNull;
      if (target != null) {
        unawaited(controller.openLocalShellTab(target));
      }
    } else if (choice.startsWith('adapter:')) {
      final id = choice.substring('adapter:'.length);
      final target = controller.terminalAdapters
          .where((e) => e.id == id)
          .firstOrNull;
      if (target != null && target.available) {
        unawaited(controller.openTerminalAdapterTab(target));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    final def = controller.defaultLocalShell;

    if (compact) {
      return IconButton(
        key: const ValueKey('mobile-local-shell-btn'),
        constraints: const BoxConstraints.tightFor(width: 48, height: 48),
        icon: controller.localShellsLoading
            ? OrbitMini3dIndicator(size: 18, color: c.accentSecondary)
            : Icon(LucideIcons.squareTerminal, size: 21, color: c.accentSecondary),
        tooltip: s.t('local.chooseEnv'),
        onPressed: () => unawaited(_openMenu(context)),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
      child: Container(
        height: 26,
        decoration: BoxDecoration(
          color: c.surface1,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: c.borderControl),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Tooltip(
              message: def != null
                  ? '${s.t('local.newTab')} (${def.name}) · Ctrl+Shift+T'
                  : '${s.t('local.newTab')} · Ctrl+Shift+T',
              child: OrbitPressable(
                key: const ValueKey('titlebar-local-quick-btn'),
                pressScale: 0.94,
                onTap: () => unawaited(controller.openDefaultLocalTerminal()),
                builder: (context, hovered, press) => Container(
                  height: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: hovered ? c.surface2 : Colors.transparent,
                    borderRadius: const BorderRadius.horizontal(
                      left: Radius.circular(4),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (controller.localShellsLoading)
                        OrbitMini3dIndicator(size: 12, color: c.accentPrimary)
                      else
                        Icon(
                          LucideIcons.terminal,
                          size: 13,
                          color: hovered
                              ? c.accentPrimaryHover
                              : c.accentPrimary,
                        ),
                      const SizedBox(width: 5),
                      Text(
                        def?.badge ?? s.t('local.title'),
                        style: TextStyle(
                          color: hovered ? c.textPrimary : c.textSecondary,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          fontFamily: 'JetBrains Mono',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Container(width: 1, height: 14, color: c.borderSubtle),
            Tooltip(
              message: s.t('local.chooseEnv'),
              child: Builder(
                builder: (btnCtx) => OrbitPressable(
                  key: const ValueKey('titlebar-local-menu-btn'),
                  pressScale: 0.92,
                  onTap: () => unawaited(_openMenu(btnCtx)),
                  builder: (context, hovered, press) => Container(
                    height: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    decoration: BoxDecoration(
                      color: hovered ? c.surface2 : Colors.transparent,
                      borderRadius: const BorderRadius.horizontal(
                        right: Radius.circular(4),
                      ),
                    ),
                    child: Icon(
                      LucideIcons.chevronDown,
                      size: 12.5,
                      color: hovered ? c.textPrimary : c.textMuted,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Welcome view card showcasing all auto-sniffed local terminal environments
/// with one-click launch and on-demand environment rescanning.
class LocalShellEnvironmentsCard extends StatelessWidget {
  const LocalShellEnvironmentsCard({
    super.key,
    required this.controller,
    this.compact = false,
  });

  final WorkbenchController controller;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    final shells = controller.localShells;
    final loading = controller.localShellsLoading;
    final osName = platformDisplayName(controller.hostPlatform);
    final mobile = compact || isMobilePlatform;

    return Container(
      key: const ValueKey('welcome-local-shells-card'),
      width: double.infinity,
      padding: EdgeInsets.fromLTRB(14, compact ? 4 : 14, 14, 14),
      decoration: BoxDecoration(
        gradient: mobile
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [c.surface1, c.surfaceChrome],
              )
            : null,
        color: mobile ? null : c.surface1,
        borderRadius: BorderRadius.circular(mobile ? 14 : 6),
        border: Border.all(color: mobile ? c.borderControl : c.border),
        boxShadow: mobile
            ? [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.14),
                  blurRadius: 14,
                  offset: const Offset(0, 5),
                ),
              ]
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  color: c.accentSecondarySoft,
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(
                    color: c.accentSecondary.withValues(alpha: 0.45),
                  ),
                ),
                child: Icon(
                  LucideIcons.squareTerminal,
                  size: 13,
                  color: c.accentSecondary,
                ),
              ),
              const SizedBox(width: 8),
              if (compact)
                Expanded(
                  child: Text(
                    s.t('local.title'),
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                )
              else
                Flexible(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        s.t('local.title'),
                        style: TextStyle(
                          color: c.textPrimary,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: c.surface2,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(color: c.borderSubtle),
                          ),
                          child: Text(
                            shells.isNotEmpty
                                ? '$osName · ${shells.length}'
                                : osName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: c.textMuted,
                              fontSize: 10.5,
                              fontFamily: 'JetBrains Mono',
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(width: 8),
              if (compact)
                IconButton(
                  key: const ValueKey('welcome-local-rescan-btn'),
                  tooltip: loading
                      ? s.t('local.scanning')
                      : s.t('local.rescan'),
                  icon: const Icon(LucideIcons.refreshCw, size: 18),
                  onPressed: loading
                      ? null
                      : () => controller.refreshLocalShells(
                          showNoticeOnComplete: true,
                        ),
                )
              else
                OrbitToolbarButton(
                  key: const ValueKey('welcome-local-rescan-btn'),
                  icon: LucideIcons.refreshCw,
                  label: loading ? s.t('local.scanning') : s.t('local.rescan'),
                  height: 27,
                  enabled: !loading,
                  onTap: () => unawaited(
                    controller.refreshLocalShells(showNoticeOnComplete: true),
                  ),
                ),
            ],
          ),
          SizedBox(height: compact ? 4 : 11),
          if (loading && shells.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Center(child: Orbit3dLoadingIndicator(size: 84)),
            )
          else if (shells.isEmpty)
            Text(
              s.t('local.empty'),
              style: TextStyle(color: c.textMuted, fontSize: 12),
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final shell in shells)
                  _LocalShellChipCard(
                    shell: shell,
                    compact: compact,
                    defaultLabel: s.t('local.defaultTag'),
                    onTap: () => unawaited(controller.openLocalShellTab(shell)),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _LocalShellChipCard extends StatelessWidget {
  const _LocalShellChipCard({
    required this.shell,
    required this.compact,
    required this.defaultLabel,
    required this.onTap,
  });

  final LocalShellProfileModel shell;
  final bool compact;
  final String defaultLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final accent = localShellAccent(c, shell.kind);
    return Tooltip(
      message: shell.description.isNotEmpty
          ? shell.description
          : shell.executable,
      waitDuration: const Duration(milliseconds: 420),
      child: OrbitPressable(
        key: ValueKey('welcome-local-shell-${shell.id}'),
        pressScale: 0.97,
        haptic: OrbitHaptic.light,
        onTap: onTap,
        builder: (context, hovered, press) {
          final lit = hovered || press > 0.12;
          return AnimatedContainer(
            duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
            curve: OrbitMotion.out,
            constraints: compact ? const BoxConstraints(minHeight: 48) : null,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7.5),
            decoration: BoxDecoration(
              color: lit ? accent.withValues(alpha: 0.13) : c.surface2,
              borderRadius: BorderRadius.circular(
                compact || isMobilePlatform ? 10 : 5,
              ),
              border: Border.all(
                color: lit
                    ? accent.withValues(alpha: 0.55)
                    : (shell.isDefault ? c.accentPrimaryRing : c.borderSubtle),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  localShellIcon(shell.kind),
                  size: 13.5,
                  color: lit ? accent : accent.withValues(alpha: 0.85),
                ),
                const SizedBox(width: 7),
                if (!compact) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4.5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(3),
                    ),
                    child: Text(
                      shell.badge,
                      style: TextStyle(
                        color: accent,
                        fontSize: 9.5,
                        fontWeight: FontWeight.w700,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  ),
                  const SizedBox(width: 7),
                ],
                Flexible(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 168),
                    child: Text(
                      shell.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: compact ? 14 : 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
                if (shell.isDefault) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4.5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: c.accentPrimarySoft,
                      borderRadius: BorderRadius.circular(3),
                    ),
                    child: Text(
                      defaultLabel,
                      style: TextStyle(
                        color: c.accentPrimary,
                        fontSize: 9.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Compact collapsible local terminal switcher embedded at the top of
/// [HostSidebar] (shared by desktop sidebar and mobile navigation drawer).
class SidebarLocalShellsSection extends StatefulWidget {
  const SidebarLocalShellsSection({
    super.key,
    required this.controller,
    this.onLaunched,
  });

  final WorkbenchController controller;
  final VoidCallback? onLaunched;

  @override
  State<SidebarLocalShellsSection> createState() =>
      _SidebarLocalShellsSectionState();
}

class _SidebarLocalShellsSectionState extends State<SidebarLocalShellsSection> {
  bool _expanded = true;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ctrl = widget.controller;
    final s = ctrl.strings;
    final shells = ctrl.localShells;
    if (shells.isEmpty && !ctrl.localShellsLoading) {
      return const SizedBox.shrink();
    }

    return Container(
      key: const ValueKey('sidebar-local-shells'),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: OrbitPressable(
                  pressScale: 0.98,
                  onTap: () => setState(() => _expanded = !_expanded),
                  builder: (context, hovered, press) => Row(
                    children: [
                      Icon(
                        _expanded
                            ? LucideIcons.chevronDown
                            : LucideIcons.chevronRight,
                        size: 12.5,
                        color: hovered ? c.textPrimary : c.textMuted,
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        LucideIcons.squareTerminal,
                        size: 12.5,
                        color: c.accentSecondary,
                      ),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          '${s.t('local.title')} (${shells.length})',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: hovered ? c.textPrimary : c.textSecondary,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (ctrl.localShellsLoading)
                const Padding(
                  padding: EdgeInsets.all(3),
                  child: OrbitMini3dIndicator(size: 12),
                )
              else
                OrbitIconAction(
                  icon: LucideIcons.refreshCw,
                  tooltip: s.t('local.rescan'),
                  size: 12,
                  padding: 3,
                  onTap: () => unawaited(
                    ctrl.refreshLocalShells(showNoticeOnComplete: true),
                  ),
                ),
            ],
          ),
          if (_expanded && shells.isNotEmpty) ...[
            const SizedBox(height: 6),
            LayoutBuilder(
              builder: (context, constraints) {
                final chipTextMaxWidth = (constraints.maxWidth - 62).clamp(
                  64.0,
                  260.0,
                );
                return Wrap(
                  spacing: 5,
                  runSpacing: 5,
                  children: [
                    for (final shell in shells)
                      Tooltip(
                        message: shell.description.isNotEmpty
                            ? shell.description
                            : shell.executable,
                        waitDuration: const Duration(milliseconds: 450),
                        child: OrbitPressable(
                          key: ValueKey('sidebar-local-shell-${shell.id}'),
                          pressScale: 0.95,
                          onTap: () {
                            widget.onLaunched?.call();
                            unawaited(ctrl.openLocalShellTab(shell));
                          },
                          builder: (context, hovered, press) {
                            final accent = localShellAccent(c, shell.kind);
                            final lit = hovered || press > 0.12;
                            return AnimatedContainer(
                              duration: OrbitMotion.durationOf(
                                context,
                                OrbitMotion.fast,
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: lit
                                    ? accent.withValues(alpha: 0.16)
                                    : c.surface2,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(
                                  color: lit
                                      ? accent.withValues(alpha: 0.55)
                                      : c.borderSubtle,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    shell.badge,
                                    style: TextStyle(
                                      color: accent,
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      fontFamily: 'JetBrains Mono',
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxWidth: chipTextMaxWidth,
                                    ),
                                    child: Text(
                                      shell.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: lit
                                            ? c.textPrimary
                                            : c.textSecondary,
                                        fontSize: 11,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}
