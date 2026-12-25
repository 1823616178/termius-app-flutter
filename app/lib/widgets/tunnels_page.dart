import 'dart:async';

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/clipboard_entry.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';
import 'tunnel_drawer.dart';
import 'tunnel_editor_dialog.dart';

class TunnelsPage extends StatefulWidget {
  const TunnelsPage({
    super.key,
    required this.controller,
    required this.onNewHost,
  });

  final WorkbenchController controller;
  final VoidCallback onNewHost;

  @override
  State<TunnelsPage> createState() => _TunnelsPageState();
}

class _TunnelsPageState extends State<TunnelsPage> {
  final _searchCtrl = TextEditingController();
  String _query = '';
  String _filter = 'all'; // 'all' | 'L' | 'R' | 'D' | 'running'

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(_onSearchChanged);
  }

  @override
  void dispose() {
    _searchCtrl.removeListener(_onSearchChanged);
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    final next = _searchCtrl.text.trim();
    if (next == _query) return;
    setState(() => _query = next);
  }

  void _resetFilters() {
    _searchCtrl.clear();
    setState(() {
      _query = '';
      _filter = 'all';
    });
  }

  Future<void> _openEditor({TunnelRuleModel? initial, bool duplicate = false}) async {
    final ctrl = widget.controller;
    final editInitial = duplicate && initial != null
        ? TunnelRuleModel(
            id: '',
            name: '${initial.name} (副本)',
            hostId: initial.hostId,
            groupId: initial.groupId,
            type: initial.type,
            listenHost: initial.listenHost,
            listenPort: initial.listenPort > 0 && initial.listenPort < 65535
                ? initial.listenPort + 1
                : initial.listenPort,
            destHost: initial.destHost,
            destPort: initial.destPort,
            destServerId: initial.destServerId,
            autoReconnect: initial.autoReconnect,
            enabled: false,
            notes: initial.notes,
          )
        : initial;
    final res = await openTunnelEditorDialog(
      context,
      strings: ctrl.strings,
      hosts: ctrl.hosts,
      initial: editInitial,
    );
    if (res == null) return;
    try {
      await ctrl.saveTunnel(res.input);
    } catch (e) {
      ctrl.showNotice(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  List<TunnelRuleModel> _filteredRules() {
    final ctrl = widget.controller;
    final q = _query.toLowerCase();
    return ctrl.tunnels.where((rule) {
      final status = ctrl.tunnelStatusFor(rule.id);
      if (_filter == 'running') {
        if (!(status?.isActive ?? false)) return false;
      } else if (_filter != 'all' && rule.type != _filter) {
        return false;
      }
      if (q.isEmpty) return true;
      final host = ctrl.hostById(rule.hostId);
      return rule.name.toLowerCase().contains(q) ||
          rule.listenHost.toLowerCase().contains(q) ||
          '${rule.listenPort}'.contains(q) ||
          rule.destHost.toLowerCase().contains(q) ||
          '${rule.destPort}'.contains(q) ||
          rule.notes.toLowerCase().contains(q) ||
          (host?.name.toLowerCase().contains(q) ?? false) ||
          (host?.address.toLowerCase().contains(q) ?? false);
    }).toList();
  }

  List<TunnelStatusModel> _filteredEphemerals() {
    final ctrl = widget.controller;
    final q = _query.toLowerCase();
    return ctrl.ephemeralTunnelStatuses.where((st) {
      if (_filter != 'all' && _filter != 'running' && st.type != _filter) {
        return false;
      }
      if (q.isEmpty) return true;
      return st.name.toLowerCase().contains(q) ||
          st.listenEndpoint.toLowerCase().contains(q) ||
          st.destEndpoint.toLowerCase().contains(q);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ctrl = widget.controller;
    final s = ctrl.strings;
    final rules = _filteredRules();
    final ephemerals = _filteredEphemerals();
    final activeCount = ctrl.activeTunnelCount;
    final summary = ListenableBuilder(
      listenable: ctrl.tunnelTotals,
      builder: (context, _) => Text(
        activeCount > 0
            ? '共 ${ctrl.tunnels.length} 条规则 · $activeCount 条运行中 · ${ctrl.aggregateTunnelConnections} 活动连接 · ↑${formatBytes(ctrl.aggregateTunnelBytesUp)} ↓${formatBytes(ctrl.aggregateTunnelBytesDown)}'
            : s.t('tunnels.subtitle'),
        style: TextStyle(color: c.textMuted, fontSize: 12.5),
      ),
    );
    final listSignature = '$_filter|${_query.isNotEmpty}';

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 680;
        final pad = compact ? 14.0 : 24.0;

        return Container(
          color: c.appBg,
          padding: EdgeInsets.all(pad),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Page Header
              if (compact)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          s.t('tunnels.title'),
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                        if (activeCount > 0)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2.5,
                            ),
                            decoration: BoxDecoration(
                              color: c.accentSecondarySoft,
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: c.accentSecondary.withValues(alpha: 0.45),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: BoxDecoration(
                                    color: c.accentSecondary,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  '$activeCount ${s.t('tunnels.filterRunning')}',
                                  style: TextStyle(
                                    color: c.accentSecondary,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    summary,
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (activeCount > 0)
                          OutlinedButton.icon(
                            onPressed: () => unawaited(ctrl.stopAllTunnels()),
                            icon: Icon(LucideIcons.square, size: 13.5, color: c.error),
                            label: Text(
                              s.t('tunnels.stopAll'),
                              style: TextStyle(color: c.error),
                            ),
                          ),
                        ElevatedButton.icon(
                          onPressed: () => unawaited(_openEditor()),
                          icon: const Icon(LucideIcons.plus, size: 15),
                          label: Text(s.t('tunnels.new')),
                        ),
                      ],
                    ),
                  ],
                )
              else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  s.t('tunnels.title'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.titleLarge,
                                ),
                              ),
                              if (activeCount > 0) ...[
                                const SizedBox(width: 10),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: c.accentSecondarySoft,
                                    borderRadius: BorderRadius.circular(999),
                                    border: Border.all(
                                      color: c.accentSecondary.withValues(alpha: 0.45),
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        width: 6,
                                        height: 6,
                                        decoration: BoxDecoration(
                                          color: c.accentSecondary,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 5),
                                      Text(
                                        '$activeCount ${s.t('tunnels.filterRunning')}',
                                        style: TextStyle(
                                          color: c.accentSecondary,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 3),
                          summary,
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    if (activeCount > 0) ...[
                      OutlinedButton.icon(
                        onPressed: () => unawaited(ctrl.stopAllTunnels()),
                        icon: Icon(LucideIcons.square, size: 13.5, color: c.error),
                        label: Text(
                          s.t('tunnels.stopAll'),
                          style: TextStyle(color: c.error),
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    ElevatedButton.icon(
                      onPressed: () => unawaited(_openEditor()),
                      icon: const Icon(LucideIcons.plus, size: 15),
                      label: Text(s.t('tunnels.new')),
                    ),
                  ],
                ),
              const SizedBox(height: 14),

              // Search & Filter Bar
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SizedBox(
                    width: compact ? double.infinity : 300,
                    height: 34,
                    child: OrbitFocusRing(
                      child: TextField(
                        controller: _searchCtrl,
                        textAlignVertical: TextAlignVertical.center,
                        style: TextStyle(color: c.textPrimary, fontSize: 12.5),
                        decoration: InputDecoration(
                          hintText: s.t('tunnels.searchHint'),
                          prefixIcon: const Icon(LucideIcons.search, size: 14),
                          prefixIconConstraints: const BoxConstraints(
                            minWidth: 32,
                            minHeight: 34,
                          ),
                          suffixIcon: _query.isNotEmpty
                              ? Center(
                                  widthFactor: 1.0,
                                  child: OrbitClearButton(
                                    onTap: () => _searchCtrl.clear(),
                                  ),
                                )
                              : null,
                          suffixIconConstraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 34,
                          ),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 0,
                          ),
                        ),
                      ),
                    ),
                  ),
                  _FilterChip(
                    label: s.t('tunnels.filterAll'),
                    active: _filter == 'all',
                    onTap: () => setState(() => _filter = 'all'),
                  ),
                  _FilterChip(
                    label: '-L ${s.t('tunnels.type.L')}',
                    active: _filter == 'L',
                    accent: c.accentPrimary,
                    onTap: () => setState(() => _filter = 'L'),
                  ),
                  _FilterChip(
                    label: '-R ${s.t('tunnels.type.R')}',
                    active: _filter == 'R',
                    accent: c.accentSecondary,
                    onTap: () => setState(() => _filter = 'R'),
                  ),
                  _FilterChip(
                    label: '-D ${s.t('tunnels.type.D')}',
                    active: _filter == 'D',
                    accent: tunnelTypeAccent(c, 'D'),
                    onTap: () => setState(() => _filter = 'D'),
                  ),
                  _FilterChip(
                    label: '${s.t('tunnels.filterRunning')}${activeCount > 0 ? ' ($activeCount)' : ''}',
                    active: _filter == 'running',
                    accent: c.accentSecondary,
                    onTap: () => setState(() => _filter = 'running'),
                  ),
                ],
              ),
              const SizedBox(height: 16),

              // Content Area
              Expanded(
                child: (ctrl.tunnels.isEmpty && ctrl.ephemeralTunnelStatuses.isEmpty)
                    ? _buildEmptyState(context)
                    : (rules.isEmpty && ephemerals.isEmpty)
                        ? _buildNoMatchState(context)
                        : SingleChildScrollView(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (ephemerals.isNotEmpty) ...[
                                  _PageSectionHeader(
                                    icon: LucideIcons.terminal,
                                    title: s.t('tunnels.ephemeralSection'),
                                    count: ephemerals.length,
                                  ),
                                  const SizedBox(height: 8),
                                  for (final st in ephemerals) ...[
                                    ListenableBuilder(
                                      listenable: ctrl.tunnelStats(st.tunnelId),
                                      builder: (context, _) => _EphemeralTunnelRow(
                                        controller: ctrl,
                                        status: ctrl.tunnelStatusFor(st.tunnelId) ?? st,
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                  ],
                                  if (rules.isNotEmpty) const SizedBox(height: 8),
                                ],
                                if (rules.isNotEmpty) ...[
                                  if (ephemerals.isNotEmpty) ...[
                                    _PageSectionHeader(
                                      icon: LucideIcons.waypoints,
                                      title: s.t('tunnels.savedSection'),
                                      count: rules.length,
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                  RepaintBoundary(
                                    child: OrbitAnimatedReorderList(
                                      animationResetKey: listSignature,
                                      spacing: 10,
                                      movingBackdropColor: c.appBg,
                                      movingBackdropRadius: 6,
                                      children: [
                                        for (final (index, rule) in rules.indexed)
                                          OrbitStaggeredItem(
                                            key: ValueKey('tunnel-rule-${rule.id}'),
                                            index: index,
                                            staggerKey: listSignature,
                                            maxIndex: 12,
                                            offset: const Offset(0, 8),
                                            child: ListenableBuilder(
                                              listenable: ctrl.tunnelStats(rule.id),
                                              builder: (context, _) => _TunnelRuleCard(
                                                controller: ctrl,
                                                rule: rule,
                                                host: ctrl.hostById(rule.hostId),
                                                status: ctrl.tunnelStatusFor(rule.id),
                                                compact: compact,
                                                onEdit: () => unawaited(_openEditor(initial: rule)),
                                                onDuplicate: () => unawaited(
                                                  _openEditor(initial: rule, duplicate: true),
                                                ),
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final c = context.orbit;
    final ctrl = widget.controller;
    final s = ctrl.strings;
    final hasHosts = ctrl.hosts.isNotEmpty;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Container(
          padding: const EdgeInsets.all(28),
          decoration: BoxDecoration(
            color: c.surface1,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: c.borderSubtle),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  color: c.accentPrimarySoft,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: c.accentPrimaryRing),
                ),
                child: Icon(LucideIcons.waypoints, size: 24, color: c.accentPrimary),
              ),
              const SizedBox(height: 14),
              Text(
                s.t('tunnels.emptyTitle'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: c.textPrimary,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                s.t('tunnels.emptyDesc'),
                textAlign: TextAlign.center,
                style: TextStyle(color: c.textSecondary, fontSize: 12.5, height: 1.5),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  _EmptyModeBadge(code: '-L', label: s.t('tunnels.type.L'), accent: c.accentPrimary),
                  _EmptyModeBadge(code: '-R', label: s.t('tunnels.type.R'), accent: c.accentSecondary),
                  _EmptyModeBadge(
                    code: '-D',
                    label: s.t('tunnels.type.D'),
                    accent: tunnelTypeAccent(c, 'D'),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              if (hasHosts)
                ElevatedButton.icon(
                  onPressed: () => unawaited(_openEditor()),
                  icon: const Icon(LucideIcons.plus, size: 15),
                  label: Text(s.t('tunnels.new')),
                )
              else ...[
                Text(
                  s.t('tunnels.noHostHint'),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: c.textMuted, fontSize: 12),
                ),
                const SizedBox(height: 12),
                ElevatedButton.icon(
                  onPressed: widget.onNewHost,
                  icon: const Icon(LucideIcons.server, size: 14),
                  label: Text(s.t('hosts.new')),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNoMatchState(BuildContext context) {
    final c = context.orbit;
    final s = widget.controller.strings;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(LucideIcons.search, size: 28, color: c.textMuted),
          const SizedBox(height: 10),
          Text(
            s.t('tunnels.noMatch'),
            style: TextStyle(color: c.textSecondary, fontSize: 13),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: _resetFilters,
            child: Text(s.t('tunnels.resetFilter')),
          ),
        ],
      ),
    );
  }
}

class _EmptyModeBadge extends StatelessWidget {
  const _EmptyModeBadge({
    required this.code,
    required this.label,
    required this.accent,
  });

  final String code;
  final String label;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: accent.withValues(alpha: 0.35)),
      ),
      child: Text(
        '$code $label',
        style: TextStyle(
          color: accent,
          fontSize: 11.5,
          fontFamily: 'JetBrains Mono',
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _PageSectionHeader extends StatelessWidget {
  const _PageSectionHeader({
    required this.icon,
    required this.title,
    required this.count,
  });

  final IconData icon;
  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Row(
      children: [
        Icon(icon, size: 13.5, color: c.textMuted),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: c.textSecondary,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          '($count)',
          style: TextStyle(
            color: c.textMuted,
            fontSize: 11.5,
            fontFamily: 'JetBrains Mono',
          ),
        ),
      ],
    );
  }
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({
    required this.label,
    required this.active,
    required this.onTap,
    this.accent,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final tint = accent ?? c.accentPrimary;
    return OrbitPressable(
      pressScale: 0.95,
      onTap: onTap,
      builder: (context, hovered, _) => AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: active
              ? tint.withValues(alpha: 0.16)
              : (hovered ? c.surface2 : c.surface1),
          borderRadius: BorderRadius.circular(5),
          border: Border.all(
            color: active
                ? tint.withValues(alpha: 0.6)
                : (hovered ? c.borderControl : c.borderSubtle),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? tint : (hovered ? c.textPrimary : c.textSecondary),
            fontSize: 12,
            fontWeight: active ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

class _TunnelRuleCard extends StatelessWidget {
  const _TunnelRuleCard({
    required this.controller,
    required this.rule,
    required this.host,
    required this.status,
    required this.compact,
    required this.onEdit,
    required this.onDuplicate,
  });

  final WorkbenchController controller;
  final TunnelRuleModel rule;
  final HostModel? host;
  final TunnelStatusModel? status;
  final bool compact;
  final VoidCallback onEdit;
  final VoidCallback onDuplicate;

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
    final runningPane = host != null ? controller.runningSshPaneForHost(host!.id) : null;

    final routeStrip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: c.appBg,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(
          color: isRunning ? accent.withValues(alpha: 0.35) : c.borderSubtle,
        ),
      ),
      child: Row(
        children: [
          Icon(LucideIcons.route, size: 13, color: accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              rule.isDynamic
                  ? 'SOCKS5 ${rule.listenEndpoint(boundPort: boundPort)}  ──SSH──▶  动态转发'
                  : (rule.isRemote
                      ? '远端 ${rule.listenEndpoint(boundPort: boundPort)}  ──SSH──▶  本机 ${rule.destEndpoint}'
                      : '本机 ${rule.listenEndpoint(boundPort: boundPort)}  ──SSH──▶  远端 ${rule.destEndpoint}'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: c.textPrimary,
                fontSize: 12,
                fontFamily: 'JetBrains Mono',
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );

    final actions = Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (!isActive && runningPane != null)
          OrbitToolbarButton(
            icon: LucideIcons.zap,
            label: s.t('tunnels.startMultiplex'),
            tooltip: '直接复用活动终端「${runningPane.title}」的 SSH 连接，零二次握手',
            height: 28,
            onTap: () => unawaited(
              controller.startTunnel(rule, sshSessionId: runningPane.sessionId),
            ),
          ),
        if (!isActive && host != null && (host!.auth == 'agent' || host!.hasPassword))
          OrbitIconAction(
            icon: LucideIcons.network,
            tooltip: "${s.t('tunnels.sharedStart')} · ${s.t('tunnels.sharedHint')}",
            onTap: () => unawaited(controller.startTunnel(rule, shareConnection: true)),
          ),
        OrbitToolbarButton(
          icon: isActive ? LucideIcons.square : LucideIcons.play,
          label: isActive ? s.t('tunnels.stop') : s.t('tunnels.start'),
          active: !isActive,
          danger: isActive,
          enabled: state != 'stopping' && (isActive || host != null),
          height: 28,
          onTap: () {
            if (isActive) {
              unawaited(controller.stopTunnel(rule.id));
            } else {
              unawaited(controller.startTunnel(rule));
            }
          },
        ),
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
          icon: LucideIcons.terminal,
          tooltip: s.t('tunnels.copySshCmd'),
          onTap: () => unawaited(
            controller.copyText(
              rule.openSshCommand(host: host, boundPort: boundPort),
              source: ClipboardEntrySource.app,
              notice: s.t('tunnels.sshCmdCopied'),
            ),
          ),
        ),
        OrbitIconAction(
          icon: LucideIcons.pencil,
          tooltip: s.t('tunnels.edit'),
          onTap: onEdit,
        ),
        OrbitIconAction(
          icon: LucideIcons.files,
          tooltip: s.t('tunnels.duplicate'),
          onTap: onDuplicate,
        ),
        OrbitIconAction(
          icon: LucideIcons.trash2,
          tooltip: s.t('common.delete'),
          danger: true,
          onTap: () => unawaited(controller.deleteTunnel(rule.id)),
        ),
      ],
    );

    return OrbitInteractiveCard(
      selected: isRunning,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: statusColor,
                  shape: BoxShape.circle,
                  boxShadow: isRunning
                      ? [BoxShadow(color: statusColor.withValues(alpha: 0.55), blurRadius: 6)]
                      : const [],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: accent.withValues(alpha: 0.45)),
                ),
                child: Text(
                  '${rule.typeFlag} ${s.t('tunnels.type.${rule.type}')}',
                  style: TextStyle(
                    color: accent,
                    fontSize: 10.5,
                    fontFamily: 'JetBrains Mono',
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  rule.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                s.t('tunnels.status.$state'),
                style: TextStyle(
                  color: statusColor,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),

          // Host & mode metadata badges
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    LucideIcons.server,
                    size: 12,
                    color: host != null ? c.textMuted : c.error,
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      host != null
                          ? '${host!.name} (${formatUserHostPort(host!.username, host!.address, host!.port)})'
                          : s.t('tunnels.missingHost'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: host != null ? c.textSecondary : c.error,
                        fontSize: 11.5,
                        fontFamily: host != null ? 'JetBrains Mono' : null,
                      ),
                    ),
                  ),
                ],
              ),
              if (status?.isMultiplexed == true)
                _MetaBadge(
                  label: s.t('tunnels.multiplexTag'),
                  color: c.accentSecondary,
                )
              else if (isActive)
                _MetaBadge(
                  label: s.t(status?.shared == true ? 'tunnels.sharedTag' : 'tunnels.standaloneTag'),
                  color: c.accentPrimary,
                ),
              if (rule.autoReconnect && status?.isMultiplexed != true)
                _MetaBadge(
                  label: s.t('tunnels.autoReconnectTag'),
                  color: c.textMuted,
                ),
            ],
          ),
          const SizedBox(height: 10),

          if (compact) ...[
            routeStrip,
            const SizedBox(height: 10),
            actions,
          ] else
            Row(
              children: [
                Expanded(child: routeStrip),
                const SizedBox(width: 12),
                actions,
              ],
            ),

          if (rule.notes.isNotEmpty) ...[
            const SizedBox(height: 7),
            Text(
              rule.notes,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: c.textMuted, fontSize: 11.5),
            ),
          ],

          if (status != null && (isActive || state == 'error')) ...[
            const SizedBox(height: 8),
            if (state == 'error' && (status!.message?.isNotEmpty ?? false))
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                decoration: BoxDecoration(
                  color: c.error.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: c.error.withValues(alpha: 0.35)),
                ),
                child: Row(
                  children: [
                    Icon(LucideIcons.alertCircle, size: 13, color: c.error),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        status!.message!,
                        style: TextStyle(color: c.error, fontSize: 11.5),
                      ),
                    ),
                  ],
                ),
              )
            else
              Row(
                children: [
                  Icon(LucideIcons.activity, size: 12, color: c.accentSecondary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      status!.message?.isNotEmpty == true && state != 'running'
                          ? status!.message!
                          : '${s.t('tunnels.connections')}: ${status!.activeConnections} · ${s.t('tunnels.totalConnections')}: ${status!.totalConnections} · ↑ ${formatBytes(status!.bytesUp)}  ↓ ${formatBytes(status!.bytesDown)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.textMuted,
                        fontSize: 11,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  ),
                ],
              ),
          ],
        ],
      ),
    );
  }
}

class _EphemeralTunnelRow extends StatelessWidget {
  const _EphemeralTunnelRow({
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
      padding: const EdgeInsets.all(12),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: statusColor,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: accent.withValues(alpha: 0.45)),
            ),
            child: Text(
              '-${status.type}',
              style: TextStyle(
                color: accent,
                fontSize: 10.5,
                fontFamily: 'JetBrains Mono',
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        status.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: c.textPrimary,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _MetaBadge(
                      label: s.t('tunnels.ephemeralTag'),
                      color: c.accentPrimary,
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  status.isDynamic
                      ? 'SOCKS5 ${status.listenEndpoint} · ${status.activeConnections} 连接 · ↑${formatBytes(status.bytesUp)} ↓${formatBytes(status.bytesDown)}'
                      : '${status.listenEndpoint} → ${status.destEndpoint} · ${status.activeConnections} 连接 · ↑${formatBytes(status.bytesUp)} ↓${formatBytes(status.bytesDown)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.textMuted,
                    fontSize: 11.5,
                    fontFamily: 'JetBrains Mono',
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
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
          const SizedBox(width: 4),
          OrbitToolbarButton(
            icon: LucideIcons.square,
            label: s.t('tunnels.stop'),
            danger: true,
            height: 28,
            onTap: () => unawaited(controller.stopTunnel(status.tunnelId)),
          ),
        ],
      ),
    );
  }
}

class _MetaBadge extends StatelessWidget {
  const _MetaBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 10,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
