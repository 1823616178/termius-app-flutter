import 'dart:async';
import 'dart:math' as math;

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/monitor_models.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'monitor_alert_dialog.dart';
import 'orbit_ui.dart';

class MonitorDrawer extends StatefulWidget {
  const MonitorDrawer({super.key, required this.controller});

  final WorkbenchController controller;

  @override
  State<MonitorDrawer> createState() => _MonitorDrawerState();
}

class _MonitorDrawerState extends State<MonitorDrawer> {
  final _procSearchCtrl = TextEditingController();
  final _svcSearchCtrl = TextEditingController();
  String _procQuery = '';
  String _procSort = 'cpu'; // 'cpu' | 'mem' | 'pid'
  String _svcQuery = '';
  String _svcFilter = 'all'; // 'all' | 'active' | 'failed'

  @override
  void initState() {
    super.initState();
    _procSearchCtrl.addListener(() {
      final q = _procSearchCtrl.text.trim();
      if (q != _procQuery) setState(() => _procQuery = q);
    });
    _svcSearchCtrl.addListener(() {
      final q = _svcSearchCtrl.text.trim();
      if (q != _svcQuery) setState(() => _svcQuery = q);
    });
  }

  @override
  void dispose() {
    _procSearchCtrl.dispose();
    _svcSearchCtrl.dispose();
    super.dispose();
  }

  Color _usageColor(OrbitColorTokens c, double pct) {
    if (pct >= 88) return c.error;
    if (pct >= 70) return c.warning;
    if (pct >= 45) return c.accentPrimary;
    return c.accentSecondary;
  }

  Future<void> _confirmKillProcess(
    TerminalPaneState pane,
    ProcessModel proc,
    bool force,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => OrbitDialogShell(
        icon: LucideIcons.skull,
        title: force ? '强制终止进程 (SIGKILL)？' : '终止进程 (SIGTERM)？',
        subtitle: 'PID ${proc.pid} · ${proc.user}',
        maxWidth: 420,
        onClose: () => Navigator.of(ctx).pop(false),
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              force
                  ? '将向该进程发送 SIGKILL (-9)，进程会立即退出且无法清理现场。'
                  : '将向该进程发送 SIGTERM (-15)，请求进程优雅退出。',
              style: TextStyle(color: ctx.orbit.textSecondary, fontSize: 12.5),
            ),
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: ctx.orbit.surface2,
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: ctx.orbit.borderSubtle),
              ),
              child: Text(
                proc.command,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: ctx.orbit.textPrimary,
                  fontSize: 11,
                  fontFamily: 'JetBrains Mono',
                ),
              ),
            ),
          ],
        ),
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: ctx.orbit.error,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(force ? '强制终止' : '发送 SIGTERM'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      await widget.controller.killRemoteProcess(
        pane.sessionId,
        proc.pid,
        force: force,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ctrl = widget.controller;
    final pane = ctrl.focusedPane;
    final ready = pane != null && !pane.isLocal && pane.state == 'running';
    final snap = pane == null ? null : ctrl.monitorSnapshotFor(pane.sessionId);
    final history = pane == null ? null : ctrl.monitorHistoryFor(pane.sessionId);
    final loading = pane != null && ctrl.isMonitorLoading(pane.sessionId);
    final error = pane == null ? null : ctrl.monitorErrorFor(pane.sessionId);
    final tabIdx = ctrl.monitorDrawerTab;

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
                Icon(LucideIcons.activity, size: 15, color: c.accentSecondary),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '服务器监控',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: c.textPrimary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (pane != null && !pane.isLocal)
                        Text(
                          snap != null && snap.overview.hostname.isNotEmpty
                              ? '${snap.overview.hostname} · ${pane.address}'
                              : '${pane.title} · ${pane.username}@${pane.address}',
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
                OrbitIconAction(
                  icon: ctrl.activeMonitorAlerts.isEmpty
                      ? LucideIcons.bellRing
                      : LucideIcons.bellDot,
                  tooltip: ctrl.strings.t('monitorAlert.manage'),
                  active: ctrl.activeMonitorAlerts.isNotEmpty,
                  danger: ctrl.activeMonitorAlerts.isNotEmpty,
                  onTap: () => unawaited(showMonitorAlertDialog(context, ctrl)),
                ),
                if (ready)
                  OrbitIconAction(
                    icon: ctrl.monitorAutoRefresh
                        ? LucideIcons.pause
                        : LucideIcons.play,
                    tooltip: ctrl.monitorAutoRefresh ? '暂停自动刷新' : '恢复自动刷新',
                    active: ctrl.monitorAutoRefresh,
                    onTap: ctrl.toggleMonitorAutoRefresh,
                  ),
                if (ready)
                  OrbitIconAction(
                    icon: LucideIcons.refreshCw,
                    tooltip: '立即刷新',
                    onTap: () => unawaited(
                      ctrl.refreshServerMonitor(
                        pane.sessionId,
                        sections: ctrl.sectionsForMonitorTab(tabIdx),
                      ),
                    ),
                  ),
                OrbitIconAction(
                  icon: LucideIcons.x,
                  tooltip: '关闭',
                  onTap: () => ctrl.toggleMonitorDrawer(),
                ),
              ],
            ),
          ),

          // Section Tabs
          if (ready)
            Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              decoration: BoxDecoration(
                color: c.surface1,
                border: Border(bottom: BorderSide(color: c.borderSubtle)),
              ),
              child: Row(
                children: [
                  _TabChip(
                    label: '概览',
                    icon: LucideIcons.gauge,
                    active: tabIdx == 0,
                    onTap: () => ctrl.setMonitorDrawerTab(0),
                  ),
                  _TabChip(
                    label: '硬盘',
                    icon: LucideIcons.hardDrive,
                    active: tabIdx == 1,
                    onTap: () => ctrl.setMonitorDrawerTab(1),
                  ),
                  _TabChip(
                    label: '进程',
                    icon: LucideIcons.cpu,
                    active: tabIdx == 2,
                    onTap: () => ctrl.setMonitorDrawerTab(2),
                  ),
                  _TabChip(
                    label: '端口',
                    icon: LucideIcons.radio,
                    active: tabIdx == 3,
                    onTap: () => ctrl.setMonitorDrawerTab(3),
                  ),
                  _TabChip(
                    label: '服务',
                    icon: LucideIcons.box,
                    active: tabIdx == 4,
                    onTap: () => ctrl.setMonitorDrawerTab(4),
                  ),
                ],
              ),
            ),

          // Active threshold breaches across every connected host.
          if (ctrl.activeMonitorAlerts.isNotEmpty)
            _buildAlertBanner(context, ctrl),

          Expanded(
            child: !ready
                ? _MonitorPlaceholder(
                    icon: pane != null && pane.isLocal
                        ? LucideIcons.monitor
                        : LucideIcons.activity,
                    title: pane != null && pane.isLocal
                        ? '仅支持远程 SSH 主机监控'
                        : '等待 SSH 连接就绪',
                    subtitle: pane != null && pane.isLocal
                        ? '请切换到远程 SSH 终端标签页，通过复用通道零侵入查看实时性能、磁盘、进程与服务状态。'
                        : '连接建立后将自动通过单条 SSH 复用通道采集 CPU、内存、硬盘与进程数据。',
                  )
                : snap == null && loading
                    ? const Center(
                        child: SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    : snap == null && error != null
                        ? _MonitorPlaceholder(
                            icon: LucideIcons.alertTriangle,
                            title: '采集监控指标失败',
                            subtitle: error,
                            actionLabel: '重试采集',
                            onAction: () => unawaited(
                              ctrl.refreshServerMonitor(
                                pane.sessionId,
                                sections: ctrl.sectionsForMonitorTab(tabIdx),
                              ),
                            ),
                          )
                        : snap == null
                            ? const SizedBox.shrink()
                            : switch (tabIdx) {
                                1 => _buildDisksTab(context, snap),
                                2 => _buildProcessesTab(context, pane, snap),
                                3 => _buildPortsTab(context, pane, snap),
                                4 => _buildServicesTab(context, pane, snap),
                                _ => _buildOverviewTab(context, snap, history),
                              },
          ),
        ],
      ),
    );
  }

  /// Compact banner listing breached rules so a background host is visible
  /// even while the drawer shows a different session.
  Widget _buildAlertBanner(BuildContext context, WorkbenchController ctrl) {
    final c = context.orbit;
    final s = ctrl.strings;
    final alerts = ctrl.activeMonitorAlerts;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: c.error.withValues(alpha: 0.10),
        border: Border(bottom: BorderSide(color: c.error.withValues(alpha: 0.35))),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(LucideIcons.alertTriangle, size: 13, color: c.error),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${s.t('monitorAlert.bannerTitle')} · ${alerts.length}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.error,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              OrbitIconAction(
                icon: LucideIcons.settings2,
                tooltip: s.t('monitorAlert.manage'),
                onTap: () => unawaited(showMonitorAlertDialog(context, ctrl)),
              ),
            ],
          ),
          const SizedBox(height: 4),
          for (final a in alerts.take(4))
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Text(
                '${a.hostName} · ${monitorAlertMetricLabel(ctrl, a.rule.metric)}'
                '${a.detail.isEmpty ? '' : ' (${a.detail})'} '
                '${s.t('monitorAlert.currentValue')} '
                '${monitorAlertValueText(ctrl, a.rule.metric, a.value)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: c.textSecondary,
                  fontSize: 10.5,
                  fontFamily: 'JetBrains Mono',
                ),
              ),
            ),
          if (alerts.length > 4)
            Text(
              '+${alerts.length - 4}',
              style: TextStyle(color: c.textMuted, fontSize: 10.5),
            ),
        ],
      ),
    );
  }

  Widget _buildOverviewTab(
    BuildContext context,
    ServerMonitorSnapshotModel snap,
    MonitorHistoryBuffer? history,
  ) {
    final c = context.orbit;
    final o = snap.overview;
    final cpuColor = _usageColor(c, o.cpuPercent);
    final memColor = _usageColor(c, o.memPercent);

    return ListView(
      padding: const EdgeInsets.all(10),
      children: [
        // CPU Card with Sparkline
        _MetricCard(
          title: 'CPU 性能',
          trailing: Text(
            '${o.cpuPercent.toStringAsFixed(1)}%',
            style: TextStyle(
              color: cpuColor,
              fontSize: 15,
              fontWeight: FontWeight.w700,
              fontFamily: 'JetBrains Mono',
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                height: 44,
                width: double.infinity,
                child: CustomPaint(
                  painter: _SparklinePainter(
                    values: history?.cpu ?? [o.cpuPercent],
                    maxValue: 100,
                    strokeColor: cpuColor,
                    fillColor: cpuColor.withValues(alpha: 0.16),
                    gridColor: c.borderSubtle,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 10,
                runSpacing: 4,
                children: [
                  _KvPill('用户', '${o.cpuUserPercent.toStringAsFixed(1)}%'),
                  _KvPill('内核', '${o.cpuSystemPercent.toStringAsFixed(1)}%'),
                  _KvPill('I/O', '${o.cpuIowaitPercent.toStringAsFixed(1)}%'),
                  _KvPill(
                    'Load',
                    '${o.load1.toStringAsFixed(2)} / ${o.load5.toStringAsFixed(2)} / ${o.load15.toStringAsFixed(2)}',
                  ),
                ],
              ),
              if (o.perCorePercent.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    for (var i = 0; i < math.min(o.perCorePercent.length, 16); i++)
                      Container(
                        width: 44,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: c.surface1,
                          borderRadius: BorderRadius.circular(3),
                          border: Border.all(color: c.borderSubtle),
                        ),
                        child: Text(
                          'C$i ${o.perCorePercent[i].toStringAsFixed(0)}%',
                          maxLines: 1,
                          overflow: TextOverflow.clip,
                          style: TextStyle(
                            color: _usageColor(c, o.perCorePercent[i]),
                            fontSize: 9.5,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 8),

        // Memory & Swap Card
        _MetricCard(
          title: '内存 & Swap',
          trailing: Text(
            '${o.memPercent.toStringAsFixed(1)}%',
            style: TextStyle(
              color: memColor,
              fontSize: 15,
              fontWeight: FontWeight.w700,
              fontFamily: 'JetBrains Mono',
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _UsageBar(percent: o.memPercent, color: memColor),
              const SizedBox(height: 6),
              Wrap(
                spacing: 10,
                runSpacing: 4,
                children: [
                  _KvPill(
                    '已用',
                    '${formatCompactBytes(o.memUsedBytes)} / ${formatCompactBytes(o.memTotalBytes)}',
                  ),
                  _KvPill('可用', formatCompactBytes(o.memAvailableBytes)),
                  _KvPill('缓存', formatCompactBytes(o.memCachedBytes)),
                  _KvPill('缓冲', formatCompactBytes(o.memBuffersBytes)),
                ],
              ),
              if (o.swapTotalBytes > 0) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Text(
                      'Swap',
                      style: TextStyle(color: c.textMuted, fontSize: 10.5),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _UsageBar(
                        percent: o.swapPercent,
                        color: _usageColor(c, o.swapPercent),
                        height: 5,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${formatCompactBytes(o.swapUsedBytes)}/${formatCompactBytes(o.swapTotalBytes)}',
                      style: TextStyle(
                        color: c.textSecondary,
                        fontSize: 10.5,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 8),

        // Network & Disk I/O Card
        _MetricCard(
          title: '网络与磁盘吞吐',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: _IoTile(
                      icon: LucideIcons.arrowDown,
                      label: '网络下行',
                      value: formatCompactRate(o.netRxBytesPerSec),
                      color: c.accentSecondary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _IoTile(
                      icon: LucideIcons.arrowUp,
                      label: '网络上行',
                      value: formatCompactRate(o.netTxBytesPerSec),
                      color: c.accentPrimary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: _IoTile(
                      icon: LucideIcons.hardDriveDownload,
                      label: '磁盘读取',
                      value: formatCompactRate(o.diskReadBytesPerSec),
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _IoTile(
                      icon: LucideIcons.hardDriveUpload,
                      label: '磁盘写入',
                      value: formatCompactRate(o.diskWriteBytesPerSec),
                      color: c.warning,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),

        // GPU Card (only shown when nvidia-smi reports GPUs)
        if (snap.gpus.isNotEmpty) ...[
          const SizedBox(height: 8),
          _MetricCard(
            title: 'GPU 显卡 (${snap.gpus.length})',
            child: Column(
              children: [
                for (final gpu in snap.gpus) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '#${gpu.index} ${gpu.name}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: c.textPrimary,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (gpu.tempC != null)
                        Text(
                          '${gpu.tempC!.toStringAsFixed(0)}°C',
                          style: TextStyle(
                            color: c.warning,
                            fontSize: 10.5,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      if (gpu.powerW != null) ...[
                        const SizedBox(width: 6),
                        Text(
                          '${gpu.powerW!.toStringAsFixed(0)}W',
                          style: TextStyle(
                            color: c.textMuted,
                            fontSize: 10.5,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Text(
                        '核心 ${gpu.utilPercent.toStringAsFixed(0)}%',
                        style: TextStyle(
                          color: _usageColor(c, gpu.utilPercent),
                          fontSize: 10.5,
                          fontFamily: 'JetBrains Mono',
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _UsageBar(
                          percent: gpu.memPercent,
                          color: _usageColor(c, gpu.memPercent),
                          height: 5,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${gpu.memUsedMb}/${gpu.memTotalMb} MB',
                        style: TextStyle(
                          color: c.textSecondary,
                          fontSize: 10.5,
                          fontFamily: 'JetBrains Mono',
                        ),
                      ),
                    ],
                  ),
                  if (gpu != snap.gpus.last) const SizedBox(height: 8),
                ],
              ],
            ),
          ),
        ],

        // System info summary
        const SizedBox(height: 8),
        _MetricCard(
          title: '主机概览',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _InfoLine('系统', o.osName.isNotEmpty ? o.osName : snap.platform),
              _InfoLine('内核', '${o.kernel} ${o.arch}'.trim()),
              _InfoLine(
                '处理器',
                o.cpuModel.isNotEmpty
                    ? '${o.cpuModel} (${o.cpuCores} vCPU)'
                    : '${o.cpuCores} vCPU',
              ),
              _InfoLine('运行时间', formatUptime(o.uptimeSecs)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDisksTab(
    BuildContext context,
    ServerMonitorSnapshotModel snap,
  ) {
    final c = context.orbit;
    if (snap.disks.isEmpty) {
      return const _MonitorPlaceholder(
        icon: LucideIcons.hardDrive,
        title: '暂无挂载点信息',
        subtitle: '点击右上角刷新按钮重新获取磁盘与 Inode 占用。',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(10),
      itemCount: snap.disks.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, idx) {
        final d = snap.disks[idx];
        final col = _usageColor(c, d.usedPercent);
        final inodeCol = _usageColor(c, d.inodesPercent);
        return _MetricCard(
          title: d.mountPoint,
          trailing: Text(
            '${d.usedPercent.toStringAsFixed(0)}%',
            style: TextStyle(
              color: col,
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              fontFamily: 'JetBrains Mono',
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${d.filesystem}${d.fsType.isNotEmpty ? ' · ${d.fsType}' : ''}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: c.textMuted,
                  fontSize: 10.5,
                  fontFamily: 'JetBrains Mono',
                ),
              ),
              const SizedBox(height: 6),
              _UsageBar(percent: d.usedPercent, color: col),
              const SizedBox(height: 5),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '已用 ${formatCompactBytes(d.usedBytes)} / ${formatCompactBytes(d.totalBytes)}',
                    style: TextStyle(
                      color: c.textSecondary,
                      fontSize: 11,
                      fontFamily: 'JetBrains Mono',
                    ),
                  ),
                  Text(
                    '剩余 ${formatCompactBytes(d.availableBytes)}',
                    style: TextStyle(
                      color: c.textMuted,
                      fontSize: 11,
                      fontFamily: 'JetBrains Mono',
                    ),
                  ),
                ],
              ),
              if (d.inodesTotal > 0) ...[
                const SizedBox(height: 7),
                Row(
                  children: [
                    Text(
                      'Inodes',
                      style: TextStyle(color: c.textMuted, fontSize: 10),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _UsageBar(
                        percent: d.inodesPercent,
                        color: inodeCol,
                        height: 4,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${d.inodesPercent.toStringAsFixed(0)}%',
                      style: TextStyle(
                        color: inodeCol,
                        fontSize: 10.5,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildProcessesTab(
    BuildContext context,
    TerminalPaneState pane,
    ServerMonitorSnapshotModel snap,
  ) {
    final c = context.orbit;
    final list = snap.processes.where((p) {
      if (_procQuery.isEmpty) return true;
      final q = _procQuery.toLowerCase();
      return p.command.toLowerCase().contains(q) ||
          p.user.toLowerCase().contains(q) ||
          p.pid.toString().contains(q);
    }).toList();

    list.sort((a, b) => switch (_procSort) {
          'mem' => b.memPercent.compareTo(a.memPercent),
          'pid' => a.pid.compareTo(b.pid),
          _ => b.cpuPercent.compareTo(a.cpuPercent),
        });

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 28,
                  child: OrbitFocusRing(
                    child: TextField(
                      controller: _procSearchCtrl,
                      style: TextStyle(color: c.textPrimary, fontSize: 11.5),
                      decoration: InputDecoration(
                        hintText: '搜索 PID / 用户 / 命令...',
                        prefixIcon: const Icon(LucideIcons.search, size: 12),
                        prefixIconConstraints: const BoxConstraints(
                          minWidth: 26,
                          minHeight: 28,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 0,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _SortPill(
                label: 'CPU',
                active: _procSort == 'cpu',
                onTap: () => setState(() => _procSort = 'cpu'),
              ),
              _SortPill(
                label: 'MEM',
                active: _procSort == 'mem',
                onTap: () => setState(() => _procSort = 'mem'),
              ),
              _SortPill(
                label: 'PID',
                active: _procSort == 'pid',
                onTap: () => setState(() => _procSort = 'pid'),
              ),
            ],
          ),
        ),
        Expanded(
          child: list.isEmpty
              ? const _MonitorPlaceholder(
                  icon: LucideIcons.cpu,
                  title: '暂无匹配进程',
                  subtitle: '切换筛选关键词或等待下一次采集。',
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(10, 2, 10, 10),
                  itemCount: list.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 5),
                  itemBuilder: (context, idx) {
                    final proc = list[idx];
                    return Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: c.surface2.withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(color: c.borderSubtle),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                '#${proc.pid}',
                                style: TextStyle(
                                  color: c.accentPrimary,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  fontFamily: 'JetBrains Mono',
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                proc.user,
                                style: TextStyle(
                                  color: c.textMuted,
                                  fontSize: 10.5,
                                ),
                              ),
                              const Spacer(),
                              Text(
                                'CPU ${proc.cpuPercent.toStringAsFixed(1)}%',
                                style: TextStyle(
                                  color: _usageColor(c, proc.cpuPercent),
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  fontFamily: 'JetBrains Mono',
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                formatCompactBytes(proc.rssBytes),
                                style: TextStyle(
                                  color: c.textSecondary,
                                  fontSize: 10.5,
                                  fontFamily: 'JetBrains Mono',
                                ),
                              ),
                              const SizedBox(width: 6),
                              Tooltip(
                                message: '发送 SIGTERM 终止',
                                child: InkWell(
                                  onTap: () => unawaited(
                                    _confirmKillProcess(pane, proc, false),
                                  ),
                                  child: Icon(
                                    LucideIcons.circleStop,
                                    size: 13,
                                    color: c.warning,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Tooltip(
                                message: '发送 SIGKILL 强制结束',
                                child: InkWell(
                                  onTap: () => unawaited(
                                    _confirmKillProcess(pane, proc, true),
                                  ),
                                  child: Icon(
                                    LucideIcons.skull,
                                    size: 13,
                                    color: c.error,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(
                            proc.command,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: c.textPrimary,
                              fontSize: 11,
                              fontFamily: 'JetBrains Mono',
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
  }

  Widget _buildPortsTab(
    BuildContext context,
    TerminalPaneState pane,
    ServerMonitorSnapshotModel snap,
  ) {
    final c = context.orbit;
    if (snap.ports.isEmpty) {
      return const _MonitorPlaceholder(
        icon: LucideIcons.radio,
        title: '未检测到监听端口',
        subtitle: '远端可能缺少 ss / netstat 工具或当前没有正在监听的端口。',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(10),
      itemCount: snap.ports.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, idx) {
        final item = snap.ports[idx];
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: c.surface2.withValues(alpha: 0.65),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(color: c.borderSubtle),
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                decoration: BoxDecoration(
                  color: item.isTcp ? c.accentSecondarySoft : c.accentPrimarySoft,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  item.protocol.toUpperCase(),
                  style: TextStyle(
                    color: item.isTcp ? c.accentSecondary : c.accentPrimary,
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'JetBrains Mono',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      formatHostPort(item.address, item.port),
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                    if (item.process.isNotEmpty || item.pid != null)
                      Text(
                        '${item.process}${item.pid != null ? ' (PID ${item.pid})' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: c.textMuted, fontSize: 10.5),
                      ),
                  ],
                ),
              ),
              if (item.isTcp)
                Tooltip(
                  message: '复用当前 SSH 连接一键建立 -L 本地转发',
                  child: OutlinedButton.icon(
                    onPressed: () => unawaited(
                      widget.controller.forwardListeningPort(pane, item),
                    ),
                    icon: const Icon(LucideIcons.waypoints, size: 12),
                    label: const Text('转发', style: TextStyle(fontSize: 11)),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: const Size(0, 26),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildServicesTab(
    BuildContext context,
    TerminalPaneState pane,
    ServerMonitorSnapshotModel snap,
  ) {
    final c = context.orbit;
    final ctrl = widget.controller;

    final filteredServices = snap.services.where((s) {
      if (_svcFilter == 'active' && !s.isActive) return false;
      if (_svcFilter == 'failed' && !s.isFailed) return false;
      if (_svcQuery.isEmpty) return true;
      final q = _svcQuery.toLowerCase();
      return s.unit.toLowerCase().contains(q) ||
          s.description.toLowerCase().contains(q);
    }).toList();

    final filteredContainers = snap.containers.where((d) {
      if (_svcQuery.isEmpty) return true;
      final q = _svcQuery.toLowerCase();
      return d.name.toLowerCase().contains(q) ||
          d.image.toLowerCase().contains(q) ||
          d.id.toLowerCase().contains(q);
    }).toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 28,
                  child: OrbitFocusRing(
                    child: TextField(
                      controller: _svcSearchCtrl,
                      style: TextStyle(color: c.textPrimary, fontSize: 11.5),
                      decoration: InputDecoration(
                        hintText: '搜索容器或 systemd 服务...',
                        prefixIcon: const Icon(LucideIcons.search, size: 12),
                        prefixIconConstraints: const BoxConstraints(
                          minWidth: 26,
                          minHeight: 28,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 0,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _SortPill(
                label: '全部',
                active: _svcFilter == 'all',
                onTap: () => setState(() => _svcFilter = 'all'),
              ),
              _SortPill(
                label: '运行',
                active: _svcFilter == 'active',
                onTap: () => setState(() => _svcFilter = 'active'),
              ),
              _SortPill(
                label: '异常',
                active: _svcFilter == 'failed',
                onTap: () => setState(() => _svcFilter = 'failed'),
              ),
            ],
          ),
        ),
        Expanded(
          child: (!snap.dockerAvailable && !snap.systemdAvailable)
              ? const _MonitorPlaceholder(
                  icon: LucideIcons.box,
                  title: '未检测到 Docker 或 systemd',
                  subtitle: '目标主机未安装 Docker CLI 且不可用 systemctl。',
                )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(10, 2, 10, 10),
                  children: [
                    if (snap.dockerAvailable) ...[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Text(
                          'Docker 容器 (${filteredContainers.length})',
                          style: TextStyle(
                            color: c.accentPrimary,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (filteredContainers.isEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Text(
                            '暂无匹配容器',
                            style: TextStyle(color: c.textMuted, fontSize: 11),
                          ),
                        ),
                      for (final ct in filteredContainers)
                        Container(
                          margin: const EdgeInsets.only(bottom: 6),
                          padding: const EdgeInsets.all(9),
                          decoration: BoxDecoration(
                            color: c.surface2.withValues(alpha: 0.65),
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(
                              color: ct.isRunning
                                  ? c.accentSecondary.withValues(alpha: 0.4)
                                  : c.borderSubtle,
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Container(
                                    width: 7,
                                    height: 7,
                                    decoration: BoxDecoration(
                                      color: ct.isRunning
                                          ? c.accentSecondary
                                          : c.textMuted,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      ct.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        fontFamily: 'JetBrains Mono',
                                      ),
                                    ),
                                  ),
                                  Text(
                                    ct.state,
                                    style: TextStyle(
                                      color: ct.isRunning
                                          ? c.accentSecondary
                                          : c.textMuted,
                                      fontSize: 10.5,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 3),
                              Text(
                                '${ct.image} · ${ct.status}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: c.textMuted,
                                  fontSize: 10.5,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 4,
                                runSpacing: 4,
                                children: [
                                  if (!ct.isRunning)
                                    _ActionChip(
                                      icon: LucideIcons.play,
                                      label: '启动',
                                      onTap: () => unawaited(
                                        ctrl.controlDockerContainer(
                                          pane.sessionId,
                                          ct.id,
                                          'start',
                                        ),
                                      ),
                                    ),
                                  if (ct.isRunning)
                                    _ActionChip(
                                      icon: LucideIcons.square,
                                      label: '停止',
                                      onTap: () => unawaited(
                                        ctrl.controlDockerContainer(
                                          pane.sessionId,
                                          ct.id,
                                          'stop',
                                        ),
                                      ),
                                    ),
                                  _ActionChip(
                                    icon: LucideIcons.rotateCw,
                                    label: '重启',
                                    onTap: () => unawaited(
                                      ctrl.controlDockerContainer(
                                        pane.sessionId,
                                        ct.id,
                                        'restart',
                                      ),
                                    ),
                                  ),
                                  _ActionChip(
                                    icon: LucideIcons.scrollText,
                                    label: '日志',
                                    accent: true,
                                    onTap: () => unawaited(
                                      ctrl.openDockerLogs(pane, ct.id, ct.name),
                                    ),
                                  ),
                                  if (ct.isRunning)
                                    _ActionChip(
                                      icon: LucideIcons.terminal,
                                      label: '进入终端',
                                      accent: true,
                                      onTap: () => unawaited(
                                        ctrl.openDockerShell(
                                          pane,
                                          ct.id,
                                          ct.name,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      const SizedBox(height: 8),
                    ],
                    if (snap.systemdAvailable) ...[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Text(
                          'systemd 服务 (${filteredServices.length})',
                          style: TextStyle(
                            color: c.accentSecondary,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      for (final svc in filteredServices.take(60))
                        Container(
                          margin: const EdgeInsets.only(bottom: 5),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: c.surface2.withValues(alpha: 0.6),
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(
                              color: svc.isFailed
                                  ? c.error.withValues(alpha: 0.5)
                                  : c.borderSubtle,
                            ),
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  color: svc.isFailed
                                      ? c.error
                                      : svc.isActive
                                          ? c.accentSecondary
                                          : c.textMuted,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      svc.unit,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        fontFamily: 'JetBrains Mono',
                                      ),
                                    ),
                                    if (svc.description.isNotEmpty)
                                      Text(
                                        svc.description,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: c.textMuted,
                                          fontSize: 10,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              Tooltip(
                                message: '查看实时日志 (journalctl -f)',
                                child: InkWell(
                                  onTap: () => unawaited(
                                    ctrl.openSystemdLogs(pane, svc.unit),
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.all(4),
                                    child: Icon(
                                      LucideIcons.scrollText,
                                      size: 13,
                                      color: c.accentPrimary,
                                    ),
                                  ),
                                ),
                              ),
                              Tooltip(
                                message: '重启服务',
                                child: InkWell(
                                  onTap: () => unawaited(
                                    ctrl.controlSystemdService(
                                      pane.sessionId,
                                      svc.unit,
                                      'restart',
                                    ),
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.all(4),
                                    child: Icon(
                                      LucideIcons.rotateCw,
                                      size: 13,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                ),
                              ),
                              Tooltip(
                                message: svc.isActive ? '停止服务' : '启动服务',
                                child: InkWell(
                                  onTap: () => unawaited(
                                    ctrl.controlSystemdService(
                                      pane.sessionId,
                                      svc.unit,
                                      svc.isActive ? 'stop' : 'start',
                                    ),
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.all(4),
                                    child: Icon(
                                      svc.isActive
                                          ? LucideIcons.square
                                          : LucideIcons.play,
                                      size: 13,
                                      color: svc.isActive
                                          ? c.warning
                                          : c.accentSecondary,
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
      ],
    );
  }
}

class _TabChip extends StatelessWidget {
  const _TabChip({
    required this.label,
    required this.icon,
    required this.active,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: Container(
          height: 26,
          margin: const EdgeInsets.symmetric(horizontal: 2),
          decoration: BoxDecoration(
            color: active ? c.accentPrimarySoft : Colors.transparent,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(
              color: active ? c.accentPrimaryRing : Colors.transparent,
            ),
          ),
          alignment: Alignment.center,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 11.5,
                color: active ? c.accentPrimary : c.textMuted,
              ),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: active ? c.accentPrimaryHover : c.textSecondary,
                    fontSize: 11,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MetricCard extends StatelessWidget {
  const _MetricCard({
    required this.title,
    required this.child,
    this.trailing,
  });

  final String title;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.surface2.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.textSecondary,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              ?trailing,
            ],
          ),
          const SizedBox(height: 7),
          child,
        ],
      ),
    );
  }
}

class _UsageBar extends StatelessWidget {
  const _UsageBar({
    required this.percent,
    required this.color,
    this.height = 6,
  });

  final double percent;
  final Color color;
  final double height;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ratio = (percent / 100.0).clamp(0.0, 1.0);
    return ClipRRect(
      borderRadius: BorderRadius.circular(height / 2),
      child: Container(
        height: height,
        color: c.surface1,
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: ratio,
          child: Container(color: color),
        ),
      ),
    );
  }
}

class _KvPill extends StatelessWidget {
  const _KvPill(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return RichText(
      text: TextSpan(
        children: [
          TextSpan(
            text: '$label ',
            style: TextStyle(color: c.textMuted, fontSize: 10.5),
          ),
          TextSpan(
            text: value,
            style: TextStyle(
              color: c.textPrimary,
              fontSize: 10.5,
              fontFamily: 'JetBrains Mono',
            ),
          ),
        ],
      ),
    );
  }
}

class _IoTile extends StatelessWidget {
  const _IoTile({
    required this.icon,
    required this.label,
    required this.value,
    required this.color,
  });

  final IconData icon;
  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: c.surface1,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: TextStyle(color: c.textMuted, fontSize: 9.5)),
                Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: color,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'JetBrains Mono',
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _InfoLine extends StatelessWidget {
  const _InfoLine(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          SizedBox(
            width: 56,
            child: Text(
              label,
              style: TextStyle(color: c.textMuted, fontSize: 11),
            ),
          ),
          Expanded(
            child: Text(
              value.isEmpty ? '—' : value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: c.textPrimary,
                fontSize: 11,
                fontFamily: 'JetBrains Mono',
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SortPill extends StatelessWidget {
  const _SortPill({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(4),
      child: Container(
        margin: const EdgeInsets.only(left: 3),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
        decoration: BoxDecoration(
          color: active ? c.accentPrimarySoft : c.surface2,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: active ? c.accentPrimaryRing : c.borderSubtle,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? c.accentPrimary : c.textSecondary,
            fontSize: 10.5,
            fontWeight: active ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}

class _ActionChip extends StatelessWidget {
  const _ActionChip({
    required this.icon,
    required this.label,
    required this.onTap,
    this.accent = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
          color: accent ? c.accentPrimarySoft : c.surface1,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: accent ? c.accentPrimaryRing : c.borderSubtle,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 11,
              color: accent ? c.accentPrimary : c.textSecondary,
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                color: accent ? c.accentPrimaryHover : c.textSecondary,
                fontSize: 10.5,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SparklinePainter extends CustomPainter {
  const _SparklinePainter({
    required this.values,
    required this.maxValue,
    required this.strokeColor,
    required this.fillColor,
    required this.gridColor,
  });

  final List<double> values;
  final double maxValue;
  final Color strokeColor;
  final Color fillColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.7;
    canvas.drawLine(
      Offset(0, size.height * 0.5),
      Offset(size.width, size.height * 0.5),
      gridPaint,
    );
    canvas.drawLine(
      Offset(0, size.height - 0.5),
      Offset(size.width, size.height - 0.5),
      gridPaint,
    );

    if (values.isEmpty) return;
    final pts = values.length == 1 ? [values.first, values.first] : values;
    final path = Path();
    final fill = Path();
    final step = size.width / math.max(1, pts.length - 1);

    for (var i = 0; i < pts.length; i++) {
      final x = i * step;
      final norm = (pts[i] / maxValue).clamp(0.0, 1.0);
      final y = size.height - norm * (size.height - 4) - 2;
      if (i == 0) {
        path.moveTo(x, y);
        fill.moveTo(x, size.height);
        fill.lineTo(x, y);
      } else {
        path.lineTo(x, y);
        fill.lineTo(x, y);
      }
    }
    fill.lineTo(size.width, size.height);
    fill.close();

    canvas.drawPath(fill, Paint()..color = fillColor);
    canvas.drawPath(
      path,
      Paint()
        ..color = strokeColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(covariant _SparklinePainter oldDelegate) => true;
}

class _MonitorPlaceholder extends StatelessWidget {
  const _MonitorPlaceholder({
    required this.icon,
    required this.title,
    required this.subtitle,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 30, color: c.textMuted),
            const SizedBox(height: 10),
            Text(
              title,
              style: TextStyle(
                color: c.textPrimary,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: TextStyle(color: c.textMuted, fontSize: 12),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 14),
              ElevatedButton(onPressed: onAction, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}
