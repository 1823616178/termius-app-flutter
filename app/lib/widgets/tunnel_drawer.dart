import 'dart:async';

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/clipboard_entry.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';
import 'tunnel_editor_dialog.dart';

class TunnelDrawer extends StatelessWidget {
  const TunnelDrawer({super.key, required this.controller});

  final WorkbenchController controller;

  Future<void> _createTunnelForPane(
    BuildContext context,
    TerminalPaneState pane,
  ) async {
    final isSavedHost = pane.hostId != null &&
        pane.hostId!.isNotEmpty &&
        controller.hostById(pane.hostId) != null;
    final res = await openTunnelEditorDialog(
      context,
      strings: controller.strings,
      hosts: controller.hosts,
      initialHostId: isSavedHost ? pane.hostId : null,
      sessionTitle: pane.title,
      sessionEndpoint: formatUserHostPort(pane.username, pane.address, pane.port),
      sessionOnly: !isSavedHost,
      defaultStartImmediately: true,
    );
    if (res == null) return;
    if (res.saveToRules) {
      try {
        final saved = await controller.saveTunnel(res.input);
        if (res.startImmediately && pane.state == 'running') {
          await controller.startTunnel(
            saved,
            sshSessionId: saved.hostId == pane.hostId ? pane.sessionId : null,
          );
        }
      } catch (e) {
        controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    } else if (res.startImmediately && pane.state == 'running') {
      await controller.startEphemeralTunnel(
        sshSessionId: pane.sessionId,
        ruleInput: res.input,
      );
    }
  }

  Future<void> _editRule(
    BuildContext context,
    TunnelRuleModel rule,
  ) async {
    final res = await openTunnelEditorDialog(
      context,
      strings: controller.strings,
      hosts: controller.hosts,
      initial: rule,
    );
    if (res == null) return;
    try {
      await controller.saveTunnel(res.input);
    } catch (e) {
      controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    final pane = controller.focusedPane;
    final canMultiplex = pane != null && !pane.isLocal && pane.state == 'running';
    final hostId = pane?.hostId;

    final sessionEphemerals = pane == null
        ? const <TunnelStatusModel>[]
        : controller.ephemeralTunnelStatuses
            .where((st) => st.sshSessionId == pane.sessionId)
            .toList(growable: false);

    final hostRules = (hostId == null || hostId.isEmpty)
        ? const <TunnelRuleModel>[]
        : controller.tunnels
            .where((t) => t.hostId == hostId)
            .toList(growable: false);

    final sessionActiveCount = pane == null ? 0 : controller.activeTunnelCountForPane(pane);

    return Container(
      decoration: BoxDecoration(
        color: c.surface1,
        border: Border(left: BorderSide(color: c.border)),
      ),
      child: Column(
        children: [
          // Header
          Container(
            height: 44,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: c.surfaceChrome,
              border: Border(bottom: BorderSide(color: c.border)),
            ),
            child: Row(
              children: [
                Icon(LucideIcons.waypoints, size: 15, color: c.accentPrimary),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              s.t('tunnels.title'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: c.textPrimary,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (sessionActiveCount > 0) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                              decoration: BoxDecoration(
                                color: c.accentSecondarySoft,
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: c.accentSecondary.withValues(alpha: 0.4),
                                ),
                              ),
                              child: Text(
                                '$sessionActiveCount',
                                style: TextStyle(
                                  color: c.accentSecondary,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (pane != null && !pane.isLocal)
                        Text(
                          '${pane.title} · ${formatUserHostPort(pane.username, pane.address, pane.port)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: c.textMuted,
                            fontSize: 10.5,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                    ],
                  ),
                ),
                if (canMultiplex)
                  OrbitIconAction(
                    icon: LucideIcons.plus,
                    tooltip: s.t('tunnels.new'),
                    active: true,
                    onTap: () => unawaited(_createTunnelForPane(context, pane)),
                  ),
                OrbitIconAction(
                  icon: LucideIcons.externalLink,
                  tooltip: s.t('tunnels.manageAll'),
                  onTap: () => controller.setPage(OrbitPage.tunnels),
                ),
                OrbitIconAction(
                  icon: LucideIcons.x,
                  tooltip: s.t('common.close'),
                  onTap: () => controller.toggleTunnelDrawer(),
                ),
              ],
            ),
          ),

          // Body
          Expanded(
            child: !canMultiplex
                ? _buildEmptyOrWaiting(context, pane)
                : (sessionEphemerals.isEmpty && hostRules.isEmpty)
                    ? _buildNoRulesState(context, pane)
                    : ListView(
                        padding: const EdgeInsets.all(12),
                        children: [
                          if (sessionEphemerals.isNotEmpty) ...[
                            _SectionLabel(
                              title: s.t('tunnels.ephemeralSection'),
                              count: sessionEphemerals.length,
                            ),
                            const SizedBox(height: 6),
                            for (final st in sessionEphemerals) ...[
                              ListenableBuilder(
                                listenable: controller.tunnelStats(st.tunnelId),
                                builder: (context, _) => _DrawerEphemeralCard(
                                  controller: controller,
                                  status: controller.tunnelStatusFor(st.tunnelId) ?? st,
                                ),
                              ),
                              const SizedBox(height: 8),
                            ],
                            if (hostRules.isNotEmpty) const SizedBox(height: 6),
                          ],
                          if (hostRules.isNotEmpty) ...[
                            _SectionLabel(
                              title: s.t('tunnels.savedSection'),
                              count: hostRules.length,
                            ),
                            const SizedBox(height: 6),
                            for (final rule in hostRules) ...[
                              ListenableBuilder(
                                listenable: controller.tunnelStats(rule.id),
                                builder: (context, _) => _DrawerRuleCard(
                                  controller: controller,
                                  pane: pane,
                                  rule: rule,
                                  status: controller.tunnelStatusFor(rule.id),
                                  onEdit: () => unawaited(_editRule(context, rule)),
                                ),
                              ),
                              const SizedBox(height: 8),
                            ],
                          ],
                        ],
                      ),
          ),

          // Footer quick bar
          if (canMultiplex)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: c.surfaceChrome,
                border: Border(top: BorderSide(color: c.border)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: OrbitToolbarButton(
                      icon: LucideIcons.plus,
                      label: (hostId != null && hostId.isNotEmpty)
                          ? s.t('tunnels.new')
                          : s.t('tunnels.newQuick'),
                      active: true,
                      onTap: () => unawaited(_createTunnelForPane(context, pane)),
                    ),
                  ),
                  if (controller.activeTunnelsForSession(pane.sessionId).isNotEmpty) ...[
                    const SizedBox(width: 8),
                    OrbitToolbarButton(
                      icon: LucideIcons.square,
                      label: s.t('tunnels.stopAll'),
                      danger: true,
                      onTap: () => unawaited(
                        controller.stopAllTunnels(sshSessionId: pane.sessionId),
                      ),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildEmptyOrWaiting(BuildContext context, TerminalPaneState? pane) {
    final c = context.orbit;
    final s = controller.strings;
    final message = pane == null
        ? s.t('tunnels.drawerEmpty')
        : (pane.isLocal
            ? s.t('tunnels.drawerLocalHint')
            : s.t('tunnels.drawerWaitingHint'));
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: c.surface2,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.borderSubtle),
              ),
              child: Icon(LucideIcons.waypoints, size: 20, color: c.textMuted),
            ),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(color: c.textSecondary, fontSize: 12.5, height: 1.45),
            ),
            const SizedBox(height: 14),
            OutlinedButton.icon(
              onPressed: () => controller.setPage(OrbitPage.tunnels),
              icon: const Icon(LucideIcons.externalLink, size: 13.5),
              label: Text(s.t('tunnels.manageAll')),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNoRulesState(BuildContext context, TerminalPaneState pane) {
    final c = context.orbit;
    final s = controller.strings;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: c.accentPrimarySoft,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.accentPrimaryRing),
              ),
              child: Icon(LucideIcons.waypoints, size: 20, color: c.accentPrimary),
            ),
            const SizedBox(height: 12),
            Text(
              s.t('tunnels.drawerNoRules'),
              textAlign: TextAlign.center,
              style: TextStyle(color: c.textSecondary, fontSize: 12.5, height: 1.45),
            ),
            const SizedBox(height: 14),
            ElevatedButton.icon(
              onPressed: () => unawaited(_createTunnelForPane(context, pane)),
              icon: const Icon(LucideIcons.plus, size: 14),
              label: Text(s.t('tunnels.new')),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel({required this.title, required this.count});

  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Row(
      children: [
        Text(
          title,
          style: TextStyle(
            color: c.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.3,
          ),
        ),
        const SizedBox(width: 6),
        Text(
          '($count)',
          style: TextStyle(
            color: c.textMuted,
            fontSize: 11,
            fontFamily: 'JetBrains Mono',
          ),
        ),
      ],
    );
  }
}

class _DrawerRuleCard extends StatelessWidget {
  const _DrawerRuleCard({
    required this.controller,
    required this.pane,
    required this.rule,
    required this.status,
    required this.onEdit,
  });

  final WorkbenchController controller;
  final TerminalPaneState pane;
  final TunnelRuleModel rule;
  final TunnelStatusModel? status;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    final state = status?.state ?? 'stopped';
    final isActive = status?.isActive ?? false;
    final isRunning = status?.isRunning ?? false;
    final boundPort = status?.boundPort;
    final accent = tunnelTypeAccent(c, rule.type);
    final statusColor = tunnelStateColor(c, state);

    return OrbitInteractiveCard(
      selected: isRunning,
      padding: const EdgeInsets.all(11),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: statusColor,
                  shape: BoxShape.circle,
                  boxShadow: isRunning
                      ? [BoxShadow(color: statusColor.withValues(alpha: 0.55), blurRadius: 5)]
                      : const [],
                ),
              ),
              const SizedBox(width: 7),
              _TunnelTypePill(type: rule.type, accent: accent),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  rule.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (status?.isMultiplexed == true)
                _MiniTag(
                  label: s.t('tunnels.multiplexTag'),
                  color: c.accentSecondary,
                ),
            ],
          ),
          const SizedBox(height: 7),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: c.appBg,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: c.borderSubtle),
            ),
            child: Text(
              rule.isDynamic
                  ? 'SOCKS5 ${rule.listenEndpoint(boundPort: boundPort)}'
                  : (rule.isRemote
                      ? '远端 ${rule.listenEndpoint(boundPort: boundPort)} → ${rule.destEndpoint}'
                      : '${rule.listenEndpoint(boundPort: boundPort)} → ${rule.destEndpoint}'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: c.textSecondary,
                fontSize: 11.5,
                fontFamily: 'JetBrains Mono',
              ),
            ),
          ),
          if (status != null && (isActive || state == 'error')) ...[
            const SizedBox(height: 6),
            if (state == 'error' && (status!.message?.isNotEmpty ?? false))
              Text(
                status!.message!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: c.error, fontSize: 11),
              )
            else
              Row(
                children: [
                  Text(
                    s.t('tunnels.status.$state'),
                    style: TextStyle(
                      color: statusColor,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${status!.activeConnections} 连接 · ↑${formatBytes(status!.bytesUp)} ↓${formatBytes(status!.bytesDown)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.textMuted,
                        fontSize: 10.5,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  ),
                ],
              ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              OrbitToolbarButton(
                icon: isActive ? LucideIcons.square : LucideIcons.play,
                label: isActive ? s.t('tunnels.stop') : s.t('tunnels.start'),
                active: !isActive,
                danger: isActive,
                enabled: state != 'stopping',
                height: 26,
                onTap: () {
                  if (isActive) {
                    unawaited(controller.stopTunnel(rule.id));
                  } else {
                    unawaited(
                      controller.startTunnel(rule, sshSessionId: pane.sessionId),
                    );
                  }
                },
              ),
              const SizedBox(width: 6),
              OrbitIconAction(
                icon: LucideIcons.copy,
                tooltip: s.t('tunnels.copyAddr'),
                onTap: () => unawaited(
                  controller.copyText(
                    rule.copyableAddress(boundPort: boundPort),
                    source: ClipboardEntrySource.app,
                    notice: s.t('tunnels.addrCopied'),
                  ),
                ),
              ),
              OrbitIconAction(
                icon: LucideIcons.pencil,
                tooltip: s.t('tunnels.edit'),
                onTap: onEdit,
              ),
              const Spacer(),
              OrbitIconAction(
                icon: LucideIcons.trash2,
                tooltip: s.t('common.delete'),
                danger: true,
                onTap: () => unawaited(controller.deleteTunnel(rule.id)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _DrawerEphemeralCard extends StatelessWidget {
  const _DrawerEphemeralCard({
    required this.controller,
    required this.status,
  });

  final WorkbenchController controller;
  final TunnelStatusModel status;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    final accent = tunnelTypeAccent(c, status.type);
    final statusColor = tunnelStateColor(c, status.state);

    return OrbitInteractiveCard(
      selected: status.isRunning,
      padding: const EdgeInsets.all(11),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: statusColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 7),
              _TunnelTypePill(type: status.type, accent: accent),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  status.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              _MiniTag(
                label: s.t('tunnels.ephemeralTag'),
                color: c.accentPrimary,
              ),
            ],
          ),
          const SizedBox(height: 7),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: c.appBg,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: c.borderSubtle),
            ),
            child: Text(
              status.isDynamic
                  ? 'SOCKS5 ${status.listenEndpoint}'
                  : (status.isRemote
                      ? '远端 ${status.listenEndpoint} → ${status.destEndpoint}'
                      : '${status.listenEndpoint} → ${status.destEndpoint}'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: c.textSecondary,
                fontSize: 11.5,
                fontFamily: 'JetBrains Mono',
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '${status.activeConnections} 连接 · ↑${formatBytes(status.bytesUp)} ↓${formatBytes(status.bytesDown)}',
            style: TextStyle(
              color: c.textMuted,
              fontSize: 10.5,
              fontFamily: 'JetBrains Mono',
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              OrbitToolbarButton(
                icon: LucideIcons.square,
                label: s.t('tunnels.stop'),
                danger: true,
                height: 26,
                onTap: () => unawaited(controller.stopTunnel(status.tunnelId)),
              ),
              const SizedBox(width: 6),
              OrbitIconAction(
                icon: LucideIcons.copy,
                tooltip: s.t('tunnels.copyAddr'),
                onTap: () => unawaited(
                  controller.copyText(
                    status.copyableAddress,
                    source: ClipboardEntrySource.app,
                    notice: s.t('tunnels.addrCopied'),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _TunnelTypePill extends StatelessWidget {
  const _TunnelTypePill({required this.type, required this.accent});

  final String type;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(3),
        border: Border.all(color: accent.withValues(alpha: 0.42)),
      ),
      child: Text(
        '-$type',
        style: TextStyle(
          color: accent,
          fontSize: 10,
          fontFamily: 'JetBrains Mono',
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _MiniTag extends StatelessWidget {
  const _MiniTag({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 9.5,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

Color tunnelTypeAccent(OrbitColorTokens c, String type) => switch (type) {
      'R' => c.accentSecondary,
      'D' => Color.lerp(c.accentSecondary, c.textPrimary, 0.28)!,
      _ => c.accentPrimary,
    };

Color tunnelStateColor(OrbitColorTokens c, String state) => switch (state) {
      'running' => c.accentSecondary,
      'starting' || 'reconnecting' || 'stopping' => c.warning,
      'error' => c.error,
      _ => c.textMuted,
    };
