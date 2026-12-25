import 'dart:async';

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import 'local_shell_picker.dart';
import 'orbit_ui.dart';

typedef _HostSession = ({WorkspaceTabState tab, TerminalPaneState pane});

class HostSidebar extends StatefulWidget {
  const HostSidebar({
    super.key,
    required this.controller,
    required this.onNewHost,
    required this.onEditHost,
    this.width = 244,
    this.showRightBorder = true,
    this.onHostAction,
  });

  final WorkbenchController controller;
  final VoidCallback onNewHost;
  final ValueChanged<HostModel> onEditHost;
  final double width;
  final bool showRightBorder;
  final VoidCallback? onHostAction;

  @override
  State<HostSidebar> createState() => _HostSidebarState();
}

class _HostSidebarState extends State<HostSidebar> {
  static const Duration _doubleTapThreshold = Duration(milliseconds: 380);

  late final TextEditingController _searchCtrl;
  final OrbitTapSerialTracker _tapTracker = OrbitTapSerialTracker();
  String? _armedHostId;

  void _resetTapTracker() {
    _armedHostId = null;
    _tapTracker.reset();
  }

  void _handleHostRowTap(HostModel host) {
    final controller = widget.controller;
    final current = _hostSessions()[host.id];
    if (current != null) {
      if (current.pane.state == 'running' &&
          _tapTracker.isDoubleTap(host.id, threshold: _doubleTapThreshold)) {
        _armedHostId = null;
        widget.onHostAction?.call();
        unawaited(controller.openHostTab(host));
        return;
      }
      if (current.pane.state != 'running') {
        _resetTapTracker();
      } else {
        _armedHostId = host.id;
      }
      widget.onHostAction?.call();
      controller.activateTab(
        current.tab.tabId,
        paneId: current.pane.paneId,
      );
      return;
    }

    _resetTapTracker();
    widget.onHostAction?.call();
    unawaited(controller.openHostTab(host));
  }

  Future<void> _openRemoteAdapterMenu(BuildContext context, HostModel host) async {
    final adapters = widget.controller.terminalAdapters.where((a) => a.remote).toList();
    if (adapters.isEmpty) return;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null) return;
    final position = box.localToGlobal(Offset(0, box.size.height + 4));
    final choice = await showOrbitContextMenu<String>(
      context: context,
      position: position,
      items: [
        OrbitPopupMenuHeader('远程终端适配器'),
        for (final adapter in adapters)
          OrbitPopupMenuItem<String>(
            value: adapter.id,
            icon: adapter.kind == 'multiplexer'
                ? LucideIcons.layers
                : LucideIcons.sparkles,
            label: adapter.name,
            badge: adapter.badge,
          ),
      ],
      minWidth: 220,
      maxWidth: 280,
    );
    if (choice == null || !context.mounted) return;
    final adapter = adapters.where((item) => item.id == choice).firstOrNull;
    if (adapter != null) {
      widget.onHostAction?.call();
      unawaited(widget.controller.openRemoteTerminalAdapterTab(host, adapter));
    }
  }

  @override
  void initState() {
    super.initState();
    _searchCtrl = TextEditingController(text: widget.controller.hostSearch);
  }

  @override
  void didUpdateWidget(covariant HostSidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_searchCtrl.text != widget.controller.hostSearch) {
      _searchCtrl.value = TextEditingValue(
        text: widget.controller.hostSearch,
        selection: TextSelection.collapsed(offset: widget.controller.hostSearch.length),
      );
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Map<String, _HostSession> _hostSessions() {
    final controller = widget.controller;
    final active = controller.activeTab;
    final targets = <String, _HostSession>{};
    for (final tab in [?active, ...controller.tabs.where((tab) => tab != active)]) {
      if (tab.panes.isEmpty) continue;
      final focused = tab.focusedPane;
      for (final pane in [focused, ...tab.panes.where((pane) => pane != focused)]) {
        final hostId = pane.hostId;
        if (hostId == null) continue;
        switch (pane.state) {
          case 'running':
            if (targets[hostId]?.pane.state != 'running') {
              targets[hostId] = (tab: tab, pane: pane);
            }
          case 'connecting':
          case 'authenticating':
            targets.putIfAbsent(hostId, () => (tab: tab, pane: pane));
        }
      }
    }
    return targets;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final controller = widget.controller;
    final s = controller.strings;
    final groupNames = <String>{
      for (final g in controller.groups) g.name,
      for (final h in controller.hosts)
        if (h.group.isNotEmpty) h.group,
    }.toList()
      ..sort();
    final filtered = controller.filteredHosts;
    final sessions = _hostSessions();
    final focusedHostId =
        controller.page == OrbitPage.workspace ? controller.focusedPane?.hostId : null;
    if (_armedHostId != null && focusedHostId != _armedHostId) {
      _resetTapTracker();
    }
    final listSignature = '${controller.selectedGroup}|${controller.hostSearch.isNotEmpty}';

    return Container(
      width: widget.width,
      decoration: BoxDecoration(
        color: c.surface1,
        border: widget.showRightBorder ? Border(right: BorderSide(color: c.border)) : null,
      ),
      child: Column(
        children: [
          SidebarLocalShellsSection(
            controller: controller,
            onLaunched: widget.onHostAction,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
            child: OrbitFocusRing(
              child: TextField(
                controller: _searchCtrl,
                onChanged: controller.setHostSearch,
                textAlignVertical: TextAlignVertical.center,
                style: TextStyle(color: c.textPrimary, fontSize: 12.5),
                decoration: InputDecoration(
                  hintText: s.t('sidebar.search'),
                  prefixIcon: const Icon(LucideIcons.search, size: 14),
                  prefixIconConstraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  suffixIcon: controller.hostSearch.isNotEmpty
                      ? Center(
                          widthFactor: 1.0,
                          child: OrbitClearButton(
                            onTap: () {
                              _searchCtrl.clear();
                              controller.setHostSearch('');
                            },
                          ),
                        )
                      : null,
                  suffixIconConstraints: const BoxConstraints(minWidth: 30, minHeight: 34),
                ),
              ),
            ),
          ),
          if (groupNames.isNotEmpty)
            SizedBox(
              height: 30,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                children: [
                  _GroupChip(
                    label: s.t('sidebar.allGroups'),
                    active: controller.selectedGroup.isEmpty,
                    onTap: () => controller.setSelectedGroup(''),
                  ),
                  for (final g in groupNames)
                    _GroupChip(
                      label: g,
                      active: controller.selectedGroup == g,
                      onTap: () => controller.setSelectedGroup(g),
                    ),
                ],
              ),
            ),
          const SizedBox(height: 4),
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Text(
                        s.t('sidebar.empty'),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: c.textMuted, fontSize: 12),
                      ),
                    ),
                  )
                : SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                    child: RepaintBoundary(
                      child: OrbitAnimatedReorderList(
                        animationResetKey: listSignature,
                        spacing: 4,
                        movingBackdropColor: c.surface1,
                        movingBackdropRadius: 5,
                        children: [
                          for (final (index, host) in filtered.indexed)
                            OrbitStaggeredItem(
                              key: ValueKey('sidebar-host-${host.id}'),
                              index: index,
                              staggerKey: listSignature,
                              maxIndex: 10,
                              offset: const Offset(0, 7),
                              child: _HostRow(
                                host: host,
                                isFocused: focusedHostId == host.id,
                                onlineStatus: sessions[host.id]?.pane.state == 'running'
                                    ? s.t('terminal.status.running')
                                    : null,
                                alwaysShowActions: isMobilePlatform || widget.onHostAction != null,
                                onTapRow: () => _handleHostRowTap(host),
                                onOpenNewSsh: () {
                                  _resetTapTracker();
                                  widget.onHostAction?.call();
                                  unawaited(controller.openHostTab(host));
                                },
                                onOpenAdapter: (ctx) {
                                  _resetTapTracker();
                                  unawaited(_openRemoteAdapterMenu(ctx, host));
                                },
                                onConnectSftp: () {
                                  _resetTapTracker();
                                  widget.onHostAction?.call();
                                  unawaited(controller.openSftpHostTab(host));
                                },
                                copySshTooltip: s.t('hosts.copySshCommand'),
                                onCopySshCommand: () {
                                  _resetTapTracker();
                                  widget.onHostAction?.call();
                                  unawaited(controller.copyHostSshCommand(host));
                                },
                                onEdit: () {
                                  _resetTapTracker();
                                  widget.onEditHost(host);
                                },
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
          ),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(border: Border(top: BorderSide(color: c.borderSubtle))),
            child: SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: widget.onNewHost,
                icon: const Icon(LucideIcons.plus, size: 15),
                label: Text(s.t('sidebar.newHost')),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _GroupChip extends StatelessWidget {
  const _GroupChip({required this.label, required this.active, required this.onTap});

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      pressScale: 0.93,
      haptic: OrbitHaptic.selection,
      onTap: onTap,
      builder: (context, hovered, press) {
        final lit = hovered || press > 0.12;
        return AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          margin: const EdgeInsets.only(right: 6),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
          decoration: BoxDecoration(
            color: active
                ? c.accentPrimarySoft
                : (lit ? c.surface2 : c.appBg.withValues(alpha: 0.7)),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: active
                  ? c.accentPrimaryRing
                  : (lit ? c.borderControl : c.borderSubtle),
            ),
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            style: TextStyle(
              color: active
                  ? c.accentPrimaryHover
                  : (lit ? c.textPrimary : c.textSecondary),
              fontSize: 11.5,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        );
      },
    );
  }
}

class _HostRow extends StatelessWidget {
  const _HostRow({
    required this.host,
    required this.onTapRow,
    required this.onOpenNewSsh,
    required this.onOpenAdapter,
    required this.onConnectSftp,
    required this.onCopySshCommand,
    required this.copySshTooltip,
    required this.onEdit,
    this.isFocused = false,
    this.onlineStatus,
    this.alwaysShowActions = false,
  });

  final HostModel host;
  final VoidCallback onTapRow;
  final VoidCallback onOpenNewSsh;
  final ValueChanged<BuildContext> onOpenAdapter;
  final VoidCallback onConnectSftp;
  final VoidCallback onCopySshCommand;
  final String copySshTooltip;
  final VoidCallback onEdit;
  final bool isFocused;
  final String? onlineStatus;
  final bool alwaysShowActions;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    // A single recognizer lets the row act as soon as the tap is accepted.
    return OrbitPressable(
      pressScale: 0.98,
      haptic: OrbitHaptic.light,
      onTap: onTapRow,
      builder: (context, hovered, press) {
        final lit = hovered || press > 0.12;
        final showActions = hovered || alwaysShowActions;
        return AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
          decoration: BoxDecoration(
            color: isFocused
                ? c.accentPrimarySoft
                : (lit
                    ? Color.lerp(c.surface2, c.accentPrimarySoft, press * 0.55)!
                    : Colors.transparent),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: isFocused
                  ? c.accentPrimaryRing
                  : (lit ? c.accentPrimary.withValues(alpha: 0.35) : Colors.transparent),
            ),
          ),
          child: Row(
            children: [
              AnimatedContainer(
                duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                curve: OrbitMotion.out,
                width: isFocused ? 2.5 : 0.0,
                height: isFocused ? 18.0 : 0.0,
                margin: EdgeInsets.only(right: isFocused ? 6 : 0),
                decoration: BoxDecoration(
                  color: c.accentPrimary,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Stack(
                clipBehavior: Clip.none,
                children: [
                  Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: host.favorite ? c.accentPrimarySoft : c.accentSecondarySoft,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      host.favorite ? LucideIcons.star : LucideIcons.server,
                      size: 13,
                      color: host.favorite ? c.accentPrimary : c.accentSecondary,
                    ),
                  ),
                  if (onlineStatus case final status?)
                    Positioned(
                      right: -2,
                      bottom: -2,
                      child: Semantics(
                        label: status,
                        child: TweenAnimationBuilder<double>(
                          tween: Tween(begin: 0.0, end: 1.0),
                          duration: OrbitMotion.durationOf(
                            context,
                            const Duration(milliseconds: 640),
                          ),
                          builder: (context, progress, _) {
                            final glow = OrbitMotion.reduced(context)
                                ? 0.0
                                : Curves.easeInOut.transform(
                                    1.0 - (2.0 * progress - 1.0).abs(),
                                  );
                            return Container(
                              width: 7.5,
                              height: 7.5,
                              decoration: BoxDecoration(
                                color: c.success,
                                shape: BoxShape.circle,
                                border: Border.all(color: c.surface1, width: 1.3),
                                boxShadow: glow == 0.0
                                    ? null
                                    : [
                                        BoxShadow(
                                          color: c.success.withValues(alpha: 0.5 * glow),
                                          blurRadius: 6,
                                          spreadRadius: glow,
                                        ),
                                      ],
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      host.name,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: (lit || isFocused) ? c.accentPrimaryHover : c.textPrimary,
                        fontSize: 12.5,
                        fontWeight: isFocused ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                    Text(
                      formatUserHostPort(host.username, host.address, host.port),
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: c.textMuted, fontSize: 11),
                    ),
                  ],
                ),
              ),
              ClipRect(
                child: AnimatedSize(
                  duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                  curve: OrbitMotion.out,
                  alignment: Alignment.centerRight,
                  child: showActions
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            OrbitIconAction(
                              icon: LucideIcons.sparkles,
                              tooltip: '打开远程终端适配器',
                              size: 13.5,
                              padding: 4,
                              onTap: () => onOpenAdapter(context),
                            ),
                            if (onlineStatus != null)
                              OrbitIconAction(
                                icon: LucideIcons.plus,
                                tooltip: '新建 SSH 连接',
                                size: 13.5,
                                padding: 4,
                                onTap: onOpenNewSsh,
                              ),
                            OrbitIconAction(
                              icon: LucideIcons.folderOpen,
                              tooltip: '独立 SFTP 连接',
                              size: 13.5,
                              padding: 4,
                              onTap: onConnectSftp,
                            ),
                            OrbitIconAction(
                              icon: LucideIcons.copy,
                              tooltip: copySshTooltip,
                              size: 13.5,
                              padding: 4,
                              onTap: onCopySshCommand,
                            ),
                            OrbitIconAction(
                              icon: LucideIcons.pencil,
                              tooltip: '编辑主机',
                              size: 13.5,
                              padding: 4,
                              onTap: onEdit,
                            ),
                          ],
                        )
                      : const SizedBox.shrink(),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
