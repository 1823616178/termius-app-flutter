import 'dart:async';

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/clipboard_entry.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

class TmuxDrawer extends StatefulWidget {
  const TmuxDrawer({super.key, required this.controller});

  final WorkbenchController controller;

  @override
  State<TmuxDrawer> createState() => _TmuxDrawerState();
}

class _TmuxDrawerState extends State<TmuxDrawer> {
  final _searchCtrl = TextEditingController();
  final Set<String> _expandedIds = {};
  String _query = '';
  String? _lastLoadedSessionId;

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() {
      final next = _searchCtrl.text.trim();
      if (next != _query) setState(() => _query = next);
    });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _ensureLoaded(TerminalPaneState? pane) {
    if (pane == null || pane.state != 'running') return;
    if (_lastLoadedSessionId == pane.sessionId) return;
    _lastLoadedSessionId = pane.sessionId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(widget.controller.refreshTmuxSessions(pane.sessionId));
      }
    });
  }

  Future<void> _promptCreateSession(TerminalPaneState pane) async {
    final nameCtrl = TextEditingController();
    final cwdCtrl = TextEditingController();
    String? err;
    try {
      final created = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.orbit;
            return OrbitDialogShell(
              icon: LucideIcons.layers,
              title: widget.controller.strings.t('tmux.newSession'),
              subtitle: pane.isLocal
                  ? pane.title
                  : formatUserHostPort(pane.username, pane.address, pane.port),
              maxWidth: 420,
              onClose: () => Navigator.of(ctx).pop(false),
              body: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OrbitDialogField(
                    label: '会话名称',
                    controller: nameCtrl,
                    hint: '例如：deploy、api-logs、train',
                    prefixIcon: LucideIcons.terminal,
                    autofocus: true,
                    required: true,
                  ),
                  const SizedBox(height: 12),
                  OrbitDialogField(
                    label: '初始工作目录（可选）',
                    controller: cwdCtrl,
                    hint: '留空使用默认家目录，例如 /srv/app',
                    prefixIcon: LucideIcons.folder,
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                OutlinedButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: Text(widget.controller.strings.t('common.cancel')),
                ),
                ElevatedButton(
                  onPressed: () async {
                    final name = nameCtrl.text.trim();
                    if (name.isEmpty) {
                      setDialogState(() => err = '会话名称不能为空');
                      return;
                    }
                    try {
                      await widget.controller.createTmuxSession(
                        pane.sessionId,
                        name,
                        cwd: cwdCtrl.text.trim().isEmpty
                            ? null
                            : cwdCtrl.text.trim(),
                      );
                      if (ctx.mounted) Navigator.of(ctx).pop(true);
                    } catch (e) {
                      setDialogState(
                        () => err = e.toString().replaceFirst('Exception: ', ''),
                      );
                    }
                  },
                  child: Text(widget.controller.strings.t('common.confirm')),
                ),
              ],
            );
          },
        ),
      );
      if (created == true && mounted) {
        await widget.controller.refreshTmuxSessions(pane.sessionId);
      }
    } finally {
      nameCtrl.dispose();
      cwdCtrl.dispose();
    }
  }

  Future<void> _promptRenameSession(
    TerminalPaneState pane,
    TmuxSessionModel session,
  ) async {
    final nameCtrl = TextEditingController(text: session.name);
    String? err;
    try {
      final renamed = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.orbit;
            return OrbitDialogShell(
              icon: LucideIcons.pencil,
              title: widget.controller.strings.t('tmux.rename'),
              subtitle: '${session.name} (${session.id})',
              maxWidth: 400,
              onClose: () => Navigator.of(ctx).pop(false),
              body: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OrbitDialogField(
                    label: '新会话名称',
                    controller: nameCtrl,
                    prefixIcon: LucideIcons.layers,
                    autofocus: true,
                    required: true,
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                OutlinedButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: Text(widget.controller.strings.t('common.cancel')),
                ),
                ElevatedButton(
                  onPressed: () async {
                    final nextName = nameCtrl.text.trim();
                    if (nextName.isEmpty) {
                      setDialogState(() => err = '会话名称不能为空');
                      return;
                    }
                    try {
                      await widget.controller.renameTmuxSession(
                        pane.sessionId,
                        session.id.isNotEmpty ? session.id : session.name,
                        nextName,
                      );
                      if (ctx.mounted) Navigator.of(ctx).pop(true);
                    } catch (e) {
                      setDialogState(
                        () => err = e.toString().replaceFirst('Exception: ', ''),
                      );
                    }
                  },
                  child: Text(widget.controller.strings.t('common.save')),
                ),
              ],
            );
          },
        ),
      );
      if (renamed == true && mounted) {
        await widget.controller.refreshTmuxSessions(pane.sessionId);
      }
    } finally {
      nameCtrl.dispose();
    }
  }

  Future<void> _confirmKillSession(
    TerminalPaneState pane,
    TmuxSessionModel session,
  ) async {
    final s = widget.controller.strings;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => OrbitDialogShell(
        icon: LucideIcons.triangleAlert,
        title: s.t('tmux.killConfirmTitle'),
        subtitle: '${session.name} (${session.id})',
        maxWidth: 400,
        onClose: () => Navigator.of(ctx).pop(false),
        body: Text(
          s.t('tmux.killConfirmDesc'),
          style: TextStyle(color: ctx.orbit.textSecondary, fontSize: 12.5),
        ),
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.t('common.cancel')),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: ctx.orbit.error,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.t('tmux.kill')),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      await widget.controller.killTmuxSession(
        pane.sessionId,
        session.id.isNotEmpty ? session.id : session.name,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ctrl = widget.controller;
    final s = ctrl.strings;
    final pane = ctrl.focusedPane;
    final ready = pane != null && pane.state == 'running';
    _ensureLoaded(pane);

    final result = pane == null ? null : ctrl.tmuxResultFor(pane.sessionId);
    final loading = pane != null && ctrl.isTmuxLoading(pane.sessionId);
    final error = pane == null ? null : ctrl.tmuxErrorFor(pane.sessionId);

    final filteredSessions = (result?.sessions ?? const <TmuxSessionModel>[])
        .where((sess) {
          if (_query.isEmpty) return true;
          final q = _query.toLowerCase();
          if (sess.name.toLowerCase().contains(q) ||
              sess.id.toLowerCase().contains(q)) {
            return true;
          }
          return sess.windows.any(
            (w) =>
                w.name.toLowerCase().contains(q) ||
                w.currentCommand.toLowerCase().contains(q) ||
                w.currentPath.toLowerCase().contains(q),
          );
        })
        .toList();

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
                Icon(LucideIcons.layers, size: 15, color: c.accentPrimary),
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
                              s.t('tmux.title'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: c.textPrimary,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (result?.version != null) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: c.accentPrimarySoft,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                result!.version!,
                                style: TextStyle(
                                  color: c.accentPrimary,
                                  fontSize: 9.5,
                                  fontFamily: 'JetBrains Mono',
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (pane != null)
                        Text(
                          pane.isLocal
                              ? pane.title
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
                if (ready && (result == null || result.installed))
                  OrbitIconAction(
                    icon: LucideIcons.plus,
                    tooltip: s.t('tmux.newSession'),
                    active: true,
                    onTap: () => unawaited(_promptCreateSession(pane)),
                  ),
                if (ready)
                  OrbitIconAction(
                    icon: LucideIcons.refreshCw,
                    tooltip: s.t('tmux.refresh'),
                    onTap: () =>
                        unawaited(ctrl.refreshTmuxSessions(pane.sessionId)),
                  ),
                OrbitIconAction(
                  icon: LucideIcons.x,
                  tooltip: s.t('common.close'),
                  onTap: () => ctrl.toggleTmuxDrawer(),
                ),
              ],
            ),
          ),

          if (ready && result != null && result.installed && result.sessions.isNotEmpty)
            Container(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
              decoration: BoxDecoration(
                color: c.surface1,
                border: Border(bottom: BorderSide(color: c.borderSubtle)),
              ),
              child: SizedBox(
                height: 30,
                child: OrbitFocusRing(
                  child: TextField(
                    controller: _searchCtrl,
                    style: TextStyle(color: c.textPrimary, fontSize: 12),
                    decoration: InputDecoration(
                      hintText: s.t('tmux.searchHint'),
                      prefixIcon: const Icon(LucideIcons.search, size: 13),
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 30,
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
                        minWidth: 26,
                        minHeight: 30,
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 0,
                      ),
                    ),
                  ),
                ),
              ),
            ),

          Expanded(
            child: !ready
                ? _EmptyHint(
                    icon: LucideIcons.terminal,
                    title: s.t('tmux.title'),
                    subtitle: s.t('tmux.waitingHint'),
                  )
                : loading && result == null
                    ? const Center(
                        child: SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    : error != null && result == null
                        ? _EmptyHint(
                            icon: LucideIcons.alertCircle,
                            title: '获取 tmux 会话失败',
                            subtitle: error,
                            actionLabel: s.t('tmux.refresh'),
                            onAction: () => unawaited(
                              ctrl.refreshTmuxSessions(pane.sessionId),
                            ),
                          )
                        : result != null && !result.installed
                            ? _NotInstalledView(
                                onCopyInstall: (cmd) => unawaited(
                                  ctrl.copyText(
                                    cmd,
                                    source: ClipboardEntrySource.app,
                                    notice: '已复制安装命令',
                                  ),
                                ),
                                onRunInTerminal: () {
                                  unawaited(
                                    ctrl.sendInput(
                                      pane.sessionId,
                                      'sudo apt update && sudo apt install -y tmux',
                                    ),
                                  );
                                  ctrl.showNotice('已填入当前终端，请核对后回车执行');
                                },
                              )
                            : filteredSessions.isEmpty
                                ? _EmptyHint(
                                    icon: LucideIcons.layers,
                                    title: _query.isEmpty
                                        ? s.t('tmux.noServer')
                                        : '没有匹配的 tmux 会话',
                                    subtitle: _query.isEmpty
                                        ? s.t('tmux.noServerHint')
                                        : '尝试更换关键词或清空搜索框',
                                    actionLabel: _query.isEmpty
                                        ? s.t('tmux.createFirst')
                                        : '清空搜索',
                                    onAction: _query.isEmpty
                                        ? () => unawaited(
                                              _promptCreateSession(pane),
                                            )
                                        : () => _searchCtrl.clear(),
                                  )
                                : ListView.separated(
                                    padding: const EdgeInsets.all(10),
                                    itemCount: filteredSessions.length,
                                    separatorBuilder: (_, _) =>
                                        const SizedBox(height: 8),
                                    itemBuilder: (context, idx) {
                                      final sess = filteredSessions[idx];
                                      final keyId =
                                          sess.id.isNotEmpty ? sess.id : sess.name;
                                      final expanded = _expandedIds.contains(keyId) ||
                                          _query.isNotEmpty;
                                      return _TmuxSessionCard(
                                        pane: pane,
                                        session: sess,
                                        expanded: expanded,
                                        canSplit: ctrl.activeTab?.canAddPane == true,
                                        onToggleExpand: () => setState(() {
                                          if (_expandedIds.contains(keyId)) {
                                            _expandedIds.remove(keyId);
                                          } else {
                                            _expandedIds.add(keyId);
                                          }
                                        }),
                                        onAttach: (mode, {TmuxWindowModel? window}) =>
                                            unawaited(
                                          ctrl.attachTmuxSession(
                                            pane,
                                            sess,
                                            window: window,
                                            mode: mode,
                                          ),
                                        ),
                                        onRename: () => unawaited(
                                          _promptRenameSession(pane, sess),
                                        ),
                                        onDetach: () => unawaited(
                                          ctrl.detachTmuxSession(
                                            pane.sessionId,
                                            keyId,
                                          ),
                                        ),
                                        onKill: () => unawaited(
                                          _confirmKillSession(pane, sess),
                                        ),
                                      );
                                    },
                                  ),
          ),

          if (ready && result != null && result.installed && result.sessions.isNotEmpty)
            Container(
              height: 28,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: c.surfaceChrome,
                border: Border(top: BorderSide(color: c.borderSubtle)),
              ),
              child: Row(
                children: [
                  Icon(LucideIcons.mousePointerClick, size: 12, color: c.textMuted),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '${result.sessions.length} 个会话 · ${s.t('tmux.clickHint')}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: c.textMuted, fontSize: 10.5),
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

class _TmuxSessionCard extends StatelessWidget {
  const _TmuxSessionCard({
    required this.pane,
    required this.session,
    required this.expanded,
    required this.canSplit,
    required this.onToggleExpand,
    required this.onAttach,
    required this.onRename,
    required this.onDetach,
    required this.onKill,
  });

  final TerminalPaneState pane;
  final TmuxSessionModel session;
  final bool expanded;
  final bool canSplit;
  final VoidCallback onToggleExpand;
  final void Function(TmuxAttachMode mode, {TmuxWindowModel? window}) onAttach;
  final VoidCallback onRename;
  final VoidCallback onDetach;
  final VoidCallback onKill;

  String _relativeActivity(int epochSec) {
    if (epochSec <= 0) return '';
    final diff = DateTime.now()
        .difference(DateTime.fromMillisecondsSinceEpoch(epochSec * 1000));
    if (diff.inSeconds < 60) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
    if (diff.inHours < 24) return '${diff.inHours} 小时前';
    return '${diff.inDays} 天前';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final activity = _relativeActivity(session.activityEpoch);

    return Container(
      decoration: BoxDecoration(
        color: c.surface2.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: session.isAttached
              ? c.accentSecondary.withValues(alpha: 0.45)
              : c.border,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          OrbitPressable(
            onTap: () => onAttach(
              pane.isLocal ? TmuxAttachMode.currentPane : TmuxAttachMode.newTab,
            ),
            builder: (context, hovered, press) => Container(
              padding: const EdgeInsets.fromLTRB(10, 9, 8, 8),
              decoration: BoxDecoration(
                color: hovered
                    ? c.accentPrimarySoft.withValues(alpha: 0.45)
                    : Colors.transparent,
                borderRadius: BorderRadius.vertical(
                  top: const Radius.circular(5),
                  bottom: Radius.circular(expanded ? 0 : 5),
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
                          color: session.isAttached
                              ? c.accentSecondary
                              : c.textMuted,
                          shape: BoxShape.circle,
                          boxShadow: session.isAttached
                              ? [
                                  BoxShadow(
                                    color: c.accentSecondary.withValues(
                                      alpha: 0.5,
                                    ),
                                    blurRadius: 5,
                                  ),
                                ]
                              : const [],
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          session.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: c.textPrimary,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ),
                      if (session.id.isNotEmpty) ...[
                        const SizedBox(width: 4),
                        Text(
                          session.id,
                          style: TextStyle(
                            color: c.textMuted,
                            fontSize: 10.5,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ],
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: session.isAttached
                              ? c.accentSecondarySoft
                              : c.surface1,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: session.isAttached
                                ? c.accentSecondary.withValues(alpha: 0.35)
                                : c.borderSubtle,
                          ),
                        ),
                        child: Text(
                          session.isAttached
                              ? '已连接(${session.attached})'
                              : '后台',
                          style: TextStyle(
                            color: session.isAttached
                                ? c.accentSecondary
                                : c.textMuted,
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      InkWell(
                        onTap: session.windows.isEmpty ? null : onToggleExpand,
                        borderRadius: BorderRadius.circular(4),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 2,
                            vertical: 2,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (session.windows.isNotEmpty)
                                Icon(
                                  expanded
                                      ? LucideIcons.chevronDown
                                      : LucideIcons.chevronRight,
                                  size: 13,
                                  color: c.textSecondary,
                                ),
                              Text(
                                '${session.windowsCount} 窗口',
                                style: TextStyle(
                                  color: c.textSecondary,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (activity.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Text(
                          '活跃于 $activity',
                          style: TextStyle(color: c.textMuted, fontSize: 10.5),
                        ),
                      ],
                      const Spacer(),
                      _MiniBtn(
                        icon: LucideIcons.squareTerminal,
                        tooltip: '在当前终端进入',
                        onTap: () => onAttach(TmuxAttachMode.currentPane),
                      ),
                      if (!pane.isLocal) ...[
                        _MiniBtn(
                          icon: LucideIcons.externalLink,
                          tooltip: '新标签直连进入（复用通道）',
                          accent: true,
                          onTap: () => onAttach(TmuxAttachMode.newTab),
                        ),
                        if (canSplit)
                          _MiniBtn(
                            icon: LucideIcons.columns2,
                            tooltip: '右侧分屏进入（复用通道）',
                            onTap: () =>
                                onAttach(TmuxAttachMode.splitHorizontal),
                          ),
                      ],
                      _MiniBtn(
                        icon: LucideIcons.pencil,
                        tooltip: '重命名',
                        onTap: onRename,
                      ),
                      if (session.isAttached)
                        _MiniBtn(
                          icon: LucideIcons.unlink,
                          tooltip: '分离所有客户端',
                          onTap: onDetach,
                        ),
                      _MiniBtn(
                        icon: LucideIcons.trash2,
                        tooltip: '销毁会话',
                        danger: true,
                        onTap: onKill,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (expanded && session.windows.isNotEmpty)
            Container(
              decoration: BoxDecoration(
                color: c.surface1.withValues(alpha: 0.8),
                border: Border(top: BorderSide(color: c.borderSubtle)),
                borderRadius: const BorderRadius.vertical(
                  bottom: Radius.circular(5),
                ),
              ),
              child: Column(
                children: [
                  for (final win in session.windows)
                    OrbitPressable(
                      onTap: () => onAttach(
                        pane.isLocal
                            ? TmuxAttachMode.currentPane
                            : TmuxAttachMode.newTab,
                        window: win,
                      ),
                      builder: (context, hovered, _) => Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        color: hovered
                            ? c.accentPrimarySoft.withValues(alpha: 0.35)
                            : Colors.transparent,
                        child: Row(
                          children: [
                            Text(
                              '${win.index}:',
                              style: TextStyle(
                                color: win.active
                                    ? c.accentPrimary
                                    : c.textMuted,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                fontFamily: 'JetBrains Mono',
                              ),
                            ),
                            const SizedBox(width: 5),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          win.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: win.active
                                                ? c.textPrimary
                                                : c.textSecondary,
                                            fontSize: 11.5,
                                            fontWeight: win.active
                                                ? FontWeight.w600
                                                : FontWeight.w400,
                                          ),
                                        ),
                                      ),
                                      if (win.currentCommand.isNotEmpty) ...[
                                        const SizedBox(width: 6),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 4,
                                            vertical: 0.5,
                                          ),
                                          decoration: BoxDecoration(
                                            color: c.surface2,
                                            borderRadius:
                                                BorderRadius.circular(3),
                                          ),
                                          child: Text(
                                            win.currentCommand,
                                            style: TextStyle(
                                              color: c.accentSecondary,
                                              fontSize: 10,
                                              fontFamily: 'JetBrains Mono',
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                  if (win.currentPath.isNotEmpty)
                                    Text(
                                      win.currentPath,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: c.textMuted,
                                        fontSize: 10,
                                        fontFamily: 'JetBrains Mono',
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            Text(
                              '${win.panes}P',
                              style: TextStyle(
                                color: c.textMuted,
                                fontSize: 10,
                                fontFamily: 'JetBrains Mono',
                              ),
                            ),
                          ],
                        ),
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

class _MiniBtn extends StatelessWidget {
  const _MiniBtn({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.accent = false,
    this.danger = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool accent;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Tooltip(
      message: tooltip,
      child: OrbitPressable(
        onTap: onTap,
        pressScale: 0.9,
        builder: (context, hovered, _) => Container(
          width: 22,
          height: 22,
          margin: const EdgeInsets.only(left: 2),
          decoration: BoxDecoration(
            color: hovered
                ? (danger
                    ? c.error.withValues(alpha: 0.16)
                    : accent
                        ? c.accentPrimarySoft
                        : c.surface1)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(4),
          ),
          alignment: Alignment.center,
          child: Icon(
            icon,
            size: 13,
            color: danger
                ? (hovered ? c.error : c.textMuted)
                : accent
                    ? c.accentPrimary
                    : (hovered ? c.textPrimary : c.textSecondary),
          ),
        ),
      ),
    );
  }
}

class _NotInstalledView extends StatelessWidget {
  const _NotInstalledView({
    required this.onCopyInstall,
    required this.onRunInTerminal,
  });

  final ValueChanged<String> onCopyInstall;
  final VoidCallback onRunInTerminal;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(LucideIcons.packageX, size: 32, color: c.warning),
            const SizedBox(height: 10),
            Text(
              '目标主机未检测到 tmux',
              style: TextStyle(
                color: c.textPrimary,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '安装 tmux 后即可查看持久会话列表并一键进入：',
              textAlign: TextAlign.center,
              style: TextStyle(color: c.textMuted, fontSize: 12),
            ),
            const SizedBox(height: 12),
            _InstallCmdRow(
              label: 'Debian / Ubuntu',
              cmd: 'sudo apt update && sudo apt install -y tmux',
              onCopy: onCopyInstall,
            ),
            const SizedBox(height: 6),
            _InstallCmdRow(
              label: 'RHEL / CentOS / Rocky',
              cmd: 'sudo dnf install -y tmux',
              onCopy: onCopyInstall,
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: onRunInTerminal,
              icon: const Icon(LucideIcons.terminal, size: 13),
              label: const Text('填入 apt 安装命令到当前终端'),
            ),
          ],
        ),
      ),
    );
  }
}

class _InstallCmdRow extends StatelessWidget {
  const _InstallCmdRow({
    required this.label,
    required this.cmd,
    required this.onCopy,
  });

  final String label;
  final String cmd;
  final ValueChanged<String> onCopy;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: TextStyle(color: c.textMuted, fontSize: 10)),
                const SizedBox(height: 2),
                Text(
                  cmd,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 11,
                    fontFamily: 'JetBrains Mono',
                  ),
                ),
              ],
            ),
          ),
          OrbitIconAction(
            icon: LucideIcons.copy,
            tooltip: '复制命令',
            onTap: () => onCopy(cmd),
          ),
        ],
      ),
    );
  }
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint({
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
              ElevatedButton(
                onPressed: onAction,
                child: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
