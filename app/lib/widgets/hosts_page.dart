import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/monitor_models.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';
import 'ssh_config_import_dialog.dart';

class HostsPage extends StatelessWidget {
  const HostsPage({
    super.key,
    required this.controller,
    required this.onNewHost,
    required this.onEditHost,
  });

  final WorkbenchController controller;
  final VoidCallback onNewHost;
  final ValueChanged<HostModel> onEditHost;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    final list = controller.filteredHosts;
    final listSignature = '${controller.selectedGroup}|${controller.hostSearch.isNotEmpty}';
    final runningHostIds = <String>{
      for (final tab in controller.tabs)
        for (final pane in tab.panes)
          if (pane.state == 'running' && pane.hostId != null) pane.hostId!,
    };

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 640;

        return Container(
          color: c.appBg,
          padding: EdgeInsets.all(compact ? 14 : 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          s.t('hosts.title'),
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '共 ${controller.hosts.length} 台 SSH 主机 · 支持密码与 OpenSSH Agent 认证',
                          style: TextStyle(color: c.textMuted, fontSize: 12.5),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  if (!compact) ...[
                    OutlinedButton.icon(
                      onPressed: () {
                        showDialog<void>(
                          context: context,
                          builder: (_) => SshConfigImportDialog(
                            controller: controller,
                          ),
                        );
                      },
                      icon: const Icon(LucideIcons.fileCode2, size: 14),
                      label: const Text('导入 SSH Config'),
                    ),
                    const SizedBox(width: 8),
                  ],
                  ElevatedButton.icon(
                    onPressed: onNewHost,
                    icon: const Icon(LucideIcons.plus, size: 15),
                    label: Text(s.t('hosts.new')),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              Expanded(
                child: list.isEmpty
                    ? Center(
                        child: Text(
                          s.t('sidebar.empty'),
                          style: TextStyle(color: c.textMuted),
                        ),
                      )
                    : SingleChildScrollView(
                        child: RepaintBoundary(
                          child: OrbitAnimatedReorderGrid(
                            animationResetKey: listSignature,
                            maxCrossAxisExtent: 340,
                            mainAxisExtent: 148,
                            crossAxisSpacing: 12,
                            mainAxisSpacing: 12,
                            movingBackdropColor: c.appBg,
                            movingBackdropRadius: 6,
                            children: [
                              for (final (index, h) in list.indexed)
                                OrbitStaggeredItem(
                                  key: ValueKey('host-grid-${h.id}'),
                                  index: index,
                                  staggerKey: listSignature,
                                  maxIndex: 12,
                                  offset: const Offset(0, 10),
                                  child: OrbitInteractiveCard(
                                    selected: runningHostIds.contains(h.id),
                                    padding: const EdgeInsets.all(14),
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Container(
                                              width: 24,
                                              height: 24,
                                              decoration: BoxDecoration(
                                                color: h.favorite
                                                    ? c.accentPrimarySoft
                                                    : c.accentSecondarySoft,
                                                borderRadius: BorderRadius.circular(5),
                                                border: Border.all(
                                                  color: h.favorite
                                                      ? c.accentPrimaryRing
                                                      : c.accentSecondary.withValues(alpha: 0.35),
                                                ),
                                              ),
                                              child: Icon(
                                                h.favorite ? LucideIcons.star : LucideIcons.server,
                                                size: 13,
                                                color: h.favorite ? c.accentPrimary : c.accentSecondary,
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              child: Text(
                                                h.name,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  color: c.textPrimary,
                                                  fontSize: 14,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ),
                                            if (runningHostIds.contains(h.id)) ...[
                                              Container(
                                                width: 7,
                                                height: 7,
                                                margin: const EdgeInsets.only(right: 6),
                                                decoration: BoxDecoration(
                                                  color: c.success,
                                                  shape: BoxShape.circle,
                                                  boxShadow: [
                                                    BoxShadow(
                                                      color: c.success.withValues(alpha: 0.5),
                                                      blurRadius: 5,
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ],
                                            if (h.group.isNotEmpty)
                                              Container(
                                                padding: const EdgeInsets.symmetric(
                                                  horizontal: 6,
                                                  vertical: 2,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: c.accentPrimarySoft,
                                                  borderRadius: BorderRadius.circular(4),
                                                  border: Border.all(color: c.accentPrimaryRing),
                                                ),
                                                child: Text(
                                                  h.group,
                                                  style: TextStyle(
                                                    color: c.accentPrimary,
                                                    fontSize: 10.5,
                                                    fontWeight: FontWeight.w500,
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                        const SizedBox(height: 8),
                                        Text(
                                          formatUserHostPort(h.username, h.address, h.port),
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: c.textSecondary,
                                            fontSize: 12,
                                            fontFamily: 'JetBrains Mono',
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Row(
                                          children: [
                                            Expanded(
                                              child: Text(
                                                '认证：${h.auth == 'agent' ? 'OpenSSH Agent' : (h.auth == 'key' ? '私钥库' : (h.hasPassword ? '已加密保存密码' : '连接时输入密码'))}'
                                                '${h.hasJumpHost ? ' · 跳板机' : (h.hasProxy ? ' · ${h.proxyType.toUpperCase()}' : '')}',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(color: c.textMuted, fontSize: 11),
                                              ),
                                            ),
                                            if (runningHostIds.contains(h.id))
                                              _HostLiveMetricsPill(
                                                snapshot: controller.monitorSnapshotForHost(h.id),
                                              ),
                                          ],
                                        ),
                                        const Spacer(),
                                        _HostActions(
                                          controller: controller,
                                          host: h,
                                          onEdit: () => onEditHost(h),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _HostActions extends StatelessWidget {
  const _HostActions({
    required this.controller,
    required this.host,
    required this.onEdit,
  });

  final WorkbenchController controller;
  final HostModel host;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    final sshLabel = s.t('hosts.openSsh');
    final sftpLabel = s.t('hosts.openSftp');

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 270;
        final padding = EdgeInsets.symmetric(horizontal: compact ? 4 : 10, vertical: 6);

        return Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Tooltip(
                      message: sshLabel,
                      child: ElevatedButton.icon(
                        onPressed: () => controller.openHostTab(host),
                        icon: compact ? null : const Icon(LucideIcons.terminal, size: 13),
                        label: Text(
                          compact ? 'SSH' : sshLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        style: ElevatedButton.styleFrom(
                          padding: padding,
                          minimumSize: const Size(0, 28),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Tooltip(
                      message: sftpLabel,
                      child: OutlinedButton.icon(
                        onPressed: () => controller.openSftpHostTab(host),
                        icon: compact ? null : Icon(LucideIcons.folderOpen, size: 13, color: c.accentSecondary),
                        label: Text(
                          compact ? 'SFTP' : sftpLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: c.accentSecondary),
                        ),
                        style: OutlinedButton.styleFrom(
                          padding: padding,
                          minimumSize: const Size(0, 28),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 4),
            OrbitIconAction(
              icon: LucideIcons.copy,
              tooltip: s.t('hosts.copySshCommand'),
              onTap: () => controller.copyHostSshCommand(host),
            ),
            OrbitIconAction(icon: LucideIcons.pencil, tooltip: '编辑主机', onTap: onEdit),
            OrbitIconAction(
              icon: LucideIcons.trash2,
              tooltip: '删除主机',
              danger: true,
              onTap: () => controller.deleteHost(host.id),
            ),
          ],
        );
      },
    );
  }
}

class _HostLiveMetricsPill extends StatelessWidget {
  const _HostLiveMetricsPill({required this.snapshot});

  final ServerMonitorSnapshotModel? snapshot;

  @override
  Widget build(BuildContext context) {
    final snap = snapshot;
    if (snap == null) return const SizedBox.shrink();
    final c = context.orbit;
    final cpu = snap.overview.cpuPercent;
    final mem = snap.overview.memPercent;
    return Container(
      margin: const EdgeInsets.only(left: 6),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Text(
        'CPU ${cpu.toStringAsFixed(0)}% · MEM ${mem.toStringAsFixed(0)}%',
        style: TextStyle(
          color: cpu >= 85 || mem >= 85 ? c.warning : c.accentSecondary,
          fontSize: 9.5,
          fontWeight: FontWeight.w600,
          fontFamily: 'JetBrains Mono',
        ),
      ),
    );
  }
}
