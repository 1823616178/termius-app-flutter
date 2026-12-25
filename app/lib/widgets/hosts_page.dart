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
    this.compactShell = false,
  });

  final WorkbenchController controller;
  final VoidCallback onNewHost;
  final ValueChanged<HostModel> onEditHost;
  final bool compactShell;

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

    if (compactShell) {
      final filtered =
          controller.hostSearch.isNotEmpty ||
          controller.selectedGroup.isNotEmpty;
      return ListView.builder(
        padding: const EdgeInsets.all(14),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        itemCount: 1 + (list.isEmpty ? 1 : list.length),
        itemBuilder: (context, index) {
          if (index == 0) return _MobileHostFilters(controller: controller);
          if (list.isEmpty) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 32),
              child: Column(
                children: [
                  Icon(
                    filtered ? LucideIcons.searchX : LucideIcons.server,
                    size: 36,
                    color: c.accentPrimary,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    s.t(filtered ? 'mobile.noMatch' : 'mobile.empty'),
                    textAlign: TextAlign.center,
                    style: TextStyle(color: c.textSecondary),
                  ),
                  const SizedBox(height: 14),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      minimumSize: const Size(120, 48),
                    ),
                    onPressed: filtered
                        ? () {
                            controller.setHostSearch('');
                            controller.setSelectedGroup('');
                          }
                        : onNewHost,
                    child: Text(s.t(filtered ? 'mobile.reset' : 'hosts.new')),
                  ),
                ],
              ),
            );
          }
          final host = list[index - 1];
          return _MobileHostCard(
            key: ValueKey(host.id),
            controller: controller,
            host: host,
            running: runningHostIds.contains(host.id),
            onEdit: () => onEditHost(host),
          );
        },
      );
    }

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
                    _ImportConfigButton(controller: controller),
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

class _ImportConfigButton extends StatelessWidget {
  const _ImportConfigButton({required this.controller});

  final WorkbenchController controller;

  @override
  Widget build(BuildContext context) {
    return OutlinedButton.icon(
      onPressed: () => showDialog<void>(
        context: context,
        builder: (_) => SshConfigImportDialog(controller: controller),
      ),
      icon: const Icon(LucideIcons.fileCode2, size: 14),
      label: Text(controller.strings.t('hosts.importConfig')),
    );
  }
}

class _MobileHostFilters extends StatefulWidget {
  const _MobileHostFilters({required this.controller});

  final WorkbenchController controller;

  @override
  State<_MobileHostFilters> createState() => _MobileHostFiltersState();
}

class _MobileHostFiltersState extends State<_MobileHostFilters> {
  late final _search = TextEditingController(
    text: widget.controller.hostSearch,
  );

  @override
  void didUpdateWidget(_MobileHostFilters oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The drawer shares this filter and can edit it while this page is open.
    if (_search.text != widget.controller.hostSearch) {
      _search.text = widget.controller.hostSearch;
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final groups = controller.hostGroupNames;
    final s = controller.strings;
    final c = context.orbit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _search,
                onChanged: controller.setHostSearch,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  fillColor: c.surface1,
                  hintText: s.t('sidebar.search'),
                  hintMaxLines: 1,
                  constraints: const BoxConstraints(minHeight: 48),
                  prefixIcon: const Icon(LucideIcons.search, size: 19),
                  suffixIcon: controller.hostSearch.isEmpty
                      ? null
                      : IconButton(
                          tooltip: s.t('mobile.clear'),
                          icon: const Icon(LucideIcons.x, size: 18),
                          onPressed: () => controller.setHostSearch(''),
                        ),
                ),
              ),
            ),
            if (MediaQuery.sizeOf(context).width >= 640) ...[
              const SizedBox(width: 12),
              _ImportConfigButton(controller: controller),
            ],
          ],
        ),
        if (groups.isNotEmpty || controller.selectedGroup.isNotEmpty)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              children: [
                for (final name in ['', ...groups])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      selected: controller.selectedGroup == name,
                      selectedColor: c.accentPrimarySoft,
                      checkmarkColor: c.accentPrimary,
                      label: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 180),
                        child: Text(
                          name.isEmpty ? s.t('sidebar.allGroups') : name,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: controller.selectedGroup == name
                                ? c.accentPrimary
                                : c.textSecondary,
                          ),
                        ),
                      ),
                      onSelected: (selected) =>
                          controller.setSelectedGroup(selected ? name : ''),
                    ),
                  ),
              ],
            ),
          ),
        const SizedBox(height: 12),
      ],
    );
  }
}

enum _HostAction { edit, copy, delete }

class _MobileHostCard extends StatelessWidget {
  const _MobileHostCard({
    super.key,
    required this.controller,
    required this.host,
    required this.running,
    required this.onEdit,
  });

  final WorkbenchController controller;
  final HostModel host;
  final bool running;
  final VoidCallback onEdit;

  Future<void> _handleAction(BuildContext context, _HostAction action) async {
    switch (action) {
      case _HostAction.edit:
        onEdit();
      case _HostAction.copy:
        await controller.copyHostSshCommand(host);
      case _HostAction.delete:
        final s = controller.strings;
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            scrollable: true,
            title: Text(s.t('mobile.delete')),
            content: Text(host.name),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(s.t('common.cancel')),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(
                  s.t('common.delete'),
                  style: TextStyle(color: context.orbit.error),
                ),
              ),
            ],
          ),
        );
        if (confirmed == true) await controller.deleteHost(host.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    final auth = switch (host.auth) {
      'agent' => 'OpenSSH Agent',
      'key' => s.t('mobile.key'),
      _ => s.t(host.hasPassword ? 'mobile.savedPassword' : 'mobile.password'),
    };
    final actionText = Theme.of(context).textTheme.bodyMedium?.copyWith(
      fontSize: 14,
      fontWeight: FontWeight.w600,
    );
    final details = [
      if (host.group.isNotEmpty) host.group,
      auth,
      if (host.hasJumpHost)
        s.t('mobile.jump')
      else if (host.hasProxy)
        host.proxyType.toUpperCase(),
    ];
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
    );
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: c.surface1,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: running ? c.accentSecondary : c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                host.favorite ? LucideIcons.star : LucideIcons.server,
                semanticLabel: host.favorite ? s.t('mobile.favorite') : null,
                color: host.favorite ? c.accentPrimary : c.accentSecondary,
                size: 19,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  host.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (running)
                Icon(
                  Icons.circle,
                  color: c.success,
                  size: 9,
                  semanticLabel: s.t('terminal.status.running'),
                ),
              PopupMenuButton<_HostAction>(
                tooltip: s.t('mobile.more'),
                icon: const Icon(LucideIcons.ellipsis, size: 22),
                onSelected: (action) => _handleAction(context, action),
                itemBuilder: (context) => [
                  PopupMenuItem(
                    value: _HostAction.edit,
                    child: Text(s.t('hosts.edit')),
                  ),
                  PopupMenuItem(
                    value: _HostAction.copy,
                    child: Text(s.t('hosts.copySshCommand')),
                  ),
                  PopupMenuItem(
                    value: _HostAction.delete,
                    child: Text(
                      s.t('common.delete'),
                      style: TextStyle(color: c.error),
                    ),
                  ),
                ],
              ),
            ],
          ),
          Text(
            formatUserHostPort(host.username, host.address, host.port),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: c.textSecondary,
              fontFamily: 'JetBrains Mono',
              fontSize: 13,
            ),
          ),
          const SizedBox(height: 4),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                details.join('  ·  '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: c.textSecondary, fontSize: 12),
              ),
              if (running)
                _HostLiveMetricsPill(
                  snapshot: controller.monitorSnapshotForHost(host.id),
                ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: () => controller.openHostTab(host),
                  style: FilledButton.styleFrom(
                    textStyle: actionText,
                    backgroundColor: c.accentPrimarySoft,
                    foregroundColor: c.accentPrimaryHover,
                    minimumSize: const Size(0, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    shape: shape,
                  ),
                  icon: const Icon(LucideIcons.terminal, size: 18),
                  label: const Text('SSH'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => controller.openSftpHostTab(host),
                  style: OutlinedButton.styleFrom(
                    textStyle: actionText,
                    foregroundColor: c.accentSecondary,
                    minimumSize: const Size(0, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    shape: shape,
                  ),
                  icon: const Icon(LucideIcons.folderOpen, size: 18),
                  label: const Text('SFTP'),
                ),
              ),
            ],
          ),
        ],
      ),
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
