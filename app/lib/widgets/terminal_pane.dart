import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:path_provider/path_provider.dart';

import '../theme/flutter_material.dart';
import '../models/clipboard_entry.dart';
import '../models/monitor_models.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import 'orbit_ui.dart';
import 'ssh_connecting_3d.dart';
import 'terminal_extra_keys_scroll.dart';
import 'terminal_viewport.dart';
import 'workspace_drag.dart';

class TerminalPaneWidget extends StatefulWidget {
  const TerminalPaneWidget({
    super.key,
    required this.controller,
    required this.drag,
    required this.tab,
    required this.pane,
    required this.focused,
    required this.canClosePane,
    this.showExtraKeysBar,
    this.resizeActive = true,
  });

  final WorkbenchController controller;
  final WorkspaceDrag drag;
  final WorkspaceTabState tab;
  final TerminalPaneState pane;
  final bool focused;
  final bool canClosePane;
  final bool? showExtraKeysBar;
  final bool resizeActive;

  @override
  State<TerminalPaneWidget> createState() => _TerminalPaneWidgetState();
}

class _TerminalPaneWidgetState extends State<TerminalPaneWidget> {
  final _viewportKey = GlobalKey<TerminalViewportState>();
  late final _searchCtrl = TextEditingController(
    text: widget.pane.searchPattern,
  );
  bool _virtualCtrl = false;
  bool _virtualAlt = false;
  bool _touchSelectMode = false;
  bool _localSelectMode = false;
  bool _forwardTmuxClicks = false;

  @override
  void initState() {
    super.initState();
    widget.pane.mouseReportActive.addListener(_onMouseReportActiveChanged);
  }

  void _onMouseReportActiveChanged() {
    if (!widget.pane.mouseReportActive.value && (_localSelectMode || _forwardTmuxClicks) && mounted) {
      setState(() {
        _localSelectMode = false;
        _forwardTmuxClicks = false;
      });
    }
  }

  void _toggleLocalSelectMode() {
    setState(() {
      _localSelectMode = !_localSelectMode;
      _forwardTmuxClicks = false;
    });
    _restoreTerminalFocus();
  }

  void _consumeVirtualModifiers() {
    if (!_virtualCtrl && !_virtualAlt) return;
    setState(() {
      _virtualCtrl = false;
      _virtualAlt = false;
    });
  }

  void _sendExtraKey(String raw) {
    final vp = _viewportKey.currentState;
    if (vp == null) return;
    if (_virtualCtrl || _virtualAlt) {
      if (_virtualCtrl && raw.length == 1) {
        final unit = raw.toUpperCase().codeUnitAt(0);
        if (unit >= 65 && unit <= 90) {
          final byte = String.fromCharCode(unit - 64);
          vp.sendDirectInput(_virtualAlt ? '\x1b$byte' : byte);
          _consumeVirtualModifiers();
          return;
        }
      }
      vp.sendDirectInput(_virtualAlt ? '\x1b$raw' : raw);
      _consumeVirtualModifiers();
      return;
    }
    vp.sendDirectInput(raw);
  }

  @override
  void dispose() {
    widget.pane.mouseReportActive.removeListener(_onMouseReportActiveChanged);
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant TerminalPaneWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pane != widget.pane) {
      oldWidget.pane.mouseReportActive.removeListener(
        _onMouseReportActiveChanged,
      );
      widget.pane.mouseReportActive.addListener(_onMouseReportActiveChanged);
      _localSelectMode = false;
      _forwardTmuxClicks = false;
    }
    if (_searchCtrl.text != widget.pane.searchPattern) {
      _searchCtrl.text = widget.pane.searchPattern;
    }
  }

  void _restoreTerminalFocus() {
    if (mounted &&
        !isMobilePlatform &&
        (widget.focused || widget.tab.focusedPaneId == widget.pane.paneId)) {
      _viewportKey.currentState?.focusTerminal();
    }
  }

  void _closeSearch() {
    widget.controller.setPaneSearchOpen(widget.pane, false);
    _restoreTerminalFocus();
  }

  KeyEventResult _onSearchKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || !_searchCtrl.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    final toggle =
        keyboard.isControlPressed &&
        keyboard.isShiftPressed &&
        event.logicalKey == LogicalKeyboardKey.keyF;
    if (!toggle && event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    _closeSearch();
    return KeyEventResult.handled;
  }

  void _runSearch({int delta = 0, bool debounce = false}) {
    final pane = widget.pane;
    pane.searchStep = delta == 0 ? 0 : pane.searchStep + delta;
    widget.controller.searchPane(
      pane,
      pattern: _searchCtrl.text,
      caseSensitive: pane.searchCaseSensitive,
      regex: pane.searchRegex,
      wholeWord: pane.searchWholeWord,
      step: pane.searchStep,
      debounce: debounce,
    );
  }

  Future<void> _toggleRecording() async {
    final pane = widget.pane;
    final ctrl = widget.controller;
    final active = ctrl.recordingFor(pane.sessionId);
    if (active != null && active.active) {
      await ctrl.stopSessionRecording(pane.sessionId);
      _restoreTerminalFocus();
      return;
    }

    final format = await showDialog<String>(
      context: context,
      builder: (ctx) => OrbitDialogShell(
        icon: LucideIcons.circleDot,
        title: '开始录制终端会话',
        subtitle: pane.title,
        maxWidth: 420,
        onClose: () => Navigator.of(ctx).pop(),
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '选择录制输出格式：',
              style: TextStyle(color: ctx.orbit.textSecondary, fontSize: 12.5),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: () => Navigator.of(ctx).pop('cast'),
              icon: const Icon(LucideIcons.film, size: 14),
              label: const Text('asciinema v2 回放格式 (.cast) — 支持完整回放'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () => Navigator.of(ctx).pop('txt'),
              icon: const Icon(LucideIcons.fileText, size: 14),
              label: const Text('纯文本日志 (.txt) — 自动去除 ANSI 控制符'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (format == null || !mounted) return;

    final safeName = pane.title.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_');
    final ts = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '-')
        .split('.')
        .first;
    final suggested = '${safeName}_$ts.$format';
    String? targetPath;
    if (isDesktopPlatform) {
      final loc = await getSaveLocation(
        suggestedName: suggested,
        acceptedTypeGroups: [
          XTypeGroup(
            label: format == 'cast' ? 'Asciinema Cast' : 'Plain Text Log',
            extensions: [format],
          ),
        ],
      );
      targetPath = loc?.path;
    } else {
      final dir = await getApplicationDocumentsDirectory();
      targetPath = '${dir.path}${Platform.pathSeparator}$suggested';
    }
    if (targetPath == null || targetPath.isEmpty || !mounted) return;
    await ctrl.startSessionRecording(
      pane.sessionId,
      path: targetPath,
      format: format,
      title: pane.title,
    );
    _restoreTerminalFocus();
  }

  Future<void> _openBroadcastTargetDialog() async {
    final ctrl = widget.controller;
    await showDialog<void>(
      context: context,
      builder: (ctx) => ListenableBuilder(
        listenable: ctrl,
        builder: (ctx, _) {
          final c = ctx.orbit;
          final running = ctrl.allRunningPanes;
          return OrbitDialogShell(
            icon: LucideIcons.radio,
            title: '广播输入目标终端',
            subtitle: '勾选后，在任一已选终端中的按键与粘贴将同步发送至所有已选终端',
            maxWidth: 440,
            onClose: () => Navigator.of(ctx).pop(),
            body: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final p in running)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: ctrl.broadcastSessionIds.contains(p.sessionId),
                    onChanged: (_) => ctrl.toggleBroadcastSession(p.sessionId),
                    title: Text(
                      p.title,
                      style: TextStyle(color: c.textPrimary, fontSize: 12.5),
                    ),
                    subtitle: Text(
                      p.isLocal
                          ? '本地终端'
                          : formatUserHostPort(p.username, p.address, p.port),
                      style: TextStyle(
                        color: c.textMuted,
                        fontSize: 11,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () {
                  ctrl.disableBroadcastMode();
                  Navigator.of(ctx).pop();
                },
                child: const Text('关闭广播'),
              ),
              ElevatedButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('完成'),
              ),
            ],
          );
        },
      ),
    );
    _restoreTerminalFocus();
  }

  Future<void> _openContextMenu(TapDownDetails details) async {
    widget.controller.focusPane(widget.tab, widget.pane.paneId);
    final s = widget.controller.strings;
    final pos = details.globalPosition;
    final isMac = Theme.of(context).platform == TargetPlatform.macOS;
    final link = await _viewportKey.currentState?.resolveLinkAtLocalPosition(
      details.localPosition,
    );
    if (!mounted) return;
    final choice = await showOrbitContextMenu<String>(
      context: context,
      position: pos,
      minWidth: 168,
      maxWidth: 168,
      items: [
        if (link != null) ...[
          OrbitPopupMenuItem(
            value: 'openLink',
            icon: LucideIcons.externalLink,
            label: s.t('terminal.openLink'),
            accent: true,
          ),
          OrbitPopupMenuItem(
            value: 'copyLink',
            icon: LucideIcons.link2,
            label: s.t('terminal.copyLink'),
          ),
        ],
        OrbitPopupMenuItem(
          value: 'copy',
          icon: LucideIcons.copy,
          label: s.t('terminal.copy'),
          shortcut: isMac ? '⌘C' : 'Ctrl+Shift+C',
        ),
        OrbitPopupMenuItem(
          value: 'paste',
          icon: LucideIcons.clipboardPaste,
          label: s.t('terminal.paste'),
          shortcut: isMac ? '⌘V' : 'Ctrl+Shift+V',
        ),
        OrbitPopupMenuItem(
          value: 'selectAll',
          icon: LucideIcons.textSelect,
          label: s.t('terminal.selectAll'),
        ),
        if (!isMobilePlatform &&
            widget.pane.state == 'running' &&
            (widget.pane.mouseReportActive.value || _localSelectMode))
          OrbitPopupMenuItem(
            value: 'toggleLocalSelect',
            icon: LucideIcons.mousePointer2,
            label: _localSelectMode
                ? s.t('terminal.localSelectDisable')
                : s.t('terminal.localSelectEnable'),
            accent: _localSelectMode,
          ),
        if (!isMobilePlatform && widget.pane.mouseReportActive.value)
          OrbitPopupMenuItem(
            value: 'forwardTmuxClicks',
            icon: LucideIcons.mousePointer2,
            label: s.t(_forwardTmuxClicks ? 'terminal.tmuxLocal' : 'terminal.tmuxRemote'),
            accent: _forwardTmuxClicks,
          ),
        if (!widget.pane.isLocal) ...[
          OrbitPopupMenuItem(
            value: 'sftp',
            icon: LucideIcons.folderOpen,
            label: s.t('terminal.sftp'),
          ),
          OrbitPopupMenuItem(
            value: 'tunnels',
            icon: LucideIcons.waypoints,
            label: s.t('terminal.tunnels'),
          ),
          OrbitPopupMenuItem(
            value: 'monitor',
            icon: LucideIcons.activity,
            label: s.t('terminal.monitor'),
          ),
        ],
        if (!widget.pane.isLocalAgent)
          OrbitPopupMenuItem(
            value: 'tmux',
            icon: LucideIcons.layers,
            label: s.t('terminal.tmux'),
          ),
        OrbitPopupMenuItem(
          value: 'broadcast',
          icon: LucideIcons.radio,
          label: widget.controller.isPaneInBroadcast(widget.pane.sessionId)
              ? '关闭广播输入'
              : '开启多窗格广播输入',
        ),
        OrbitPopupMenuItem(
          value: 'record',
          icon: LucideIcons.circleDot,
          label:
              widget.controller.recordingFor(widget.pane.sessionId)?.active ==
                  true
              ? '停止录制会话'
              : '录制终端会话 (.cast / .txt)',
        ),
        OrbitPopupMenuItem(
          value: 'replay',
          icon: LucideIcons.film,
          label: s.t('terminal.replay'),
        ),
        const OrbitPopupMenuDivider(),
        OrbitPopupMenuItem(
          value: 'clear',
          icon: LucideIcons.eraser,
          label: s.t('terminal.clear'),
        ),
        OrbitPopupMenuItem(
          value: 'reset',
          icon: LucideIcons.rotateCcw,
          label: s.t('terminal.reset'),
        ),
        OrbitPopupMenuItem(
          value: 'reconnect',
          icon: LucideIcons.refreshCw,
          label: widget.pane.isLocal
              ? s.t('local.restart')
              : s.t('terminal.reconnect'),
        ),
      ],
    );
    if (!mounted) return;
    if (choice == null) {
      _restoreTerminalFocus();
      return;
    }
    switch (choice) {
      case 'openLink':
        if (link != null) {
          await widget.controller.openExternalLink(link.url);
        }
        return;
      case 'copyLink':
        if (link != null) {
          await widget.controller.copyText(
            link.url,
            source: ClipboardEntrySource.terminal,
            notice: s.t('terminal.linkCopied'),
          );
        }
        break;
      case 'copy':
        await _viewportKey.currentState?.copySelection();
        break;
      case 'paste':
        await _viewportKey.currentState?.pasteFromClipboard();
        break;
      case 'selectAll':
        await _viewportKey.currentState?.selectAll();
        break;
      case 'toggleLocalSelect':
        _toggleLocalSelectMode();
        return;
      case 'forwardTmuxClicks':
        setState(() {
          _localSelectMode = false;
          _forwardTmuxClicks = !_forwardTmuxClicks;
        });
        _restoreTerminalFocus();
        return;
      case 'clear':
        await widget.controller.clearTerminal(widget.pane.sessionId);
        break;
      case 'reset':
        await widget.controller.resetTerminal(widget.pane.sessionId);
        break;
      case 'sftp':
        await widget.controller.toggleSftpDrawer(pane: widget.pane);
        return;
      case 'tunnels':
        widget.controller.toggleTunnelDrawer(pane: widget.pane);
        return;
      case 'monitor':
        widget.controller.toggleMonitorDrawer(pane: widget.pane);
        return;
      case 'tmux':
        widget.controller.toggleTmuxDrawer(pane: widget.pane);
        return;
      case 'broadcast':
        widget.controller.toggleBroadcastMode(triggerPane: widget.pane);
        break;
      case 'record':
        await _toggleRecording();
        return;
      case 'replay':
        widget.controller.setPage(OrbitPage.replay);
        return;
      case 'reconnect':
        await widget.controller.reconnectPane(widget.pane);
        break;
    }
    _restoreTerminalFocus();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = widget.controller.strings;
    final pane = widget.pane;
    final drawerShowsPane =
        widget.controller.sftpDrawerOpen &&
        widget.controller.activeSftpSshSessionId == pane.sessionId;
    final tunnelDrawerShowsPane =
        widget.controller.tunnelDrawerOpen &&
        widget.controller.focusedPane?.paneId == pane.paneId;
    final tmuxDrawerShowsPane =
        widget.controller.tmuxDrawerOpen &&
        widget.controller.focusedPane?.paneId == pane.paneId;
    final monitorDrawerShowsPane =
        widget.controller.monitorDrawerOpen &&
        widget.controller.focusedPane?.paneId == pane.paneId;
    final tmuxCount =
        widget.controller.tmuxResultFor(pane.sessionId)?.sessions.length ?? 0;
    final monitorSnap = pane.isLocal
        ? null
        : widget.controller.monitorSnapshotFor(pane.sessionId);
    final inBroadcast = widget.controller.isPaneInBroadcast(pane.sessionId);
    final recording = widget.controller.recordingFor(pane.sessionId);
    final isRecording = recording?.active == true;
    final paneActiveTunnels = pane.isLocal
        ? 0
        : widget.controller.activeTunnelCountForPane(pane);
    final pendingSftpConflict =
        !drawerShowsPane &&
        widget.controller.hasTerminalSftpConflict(pane.sessionId);
    final reduced = OrbitMotion.reduced(context);
    final overlayDuration = OrbitMotion.durationOf(context, OrbitMotion.normal);
    final overlayLayout = OrbitMotion.switcherLayoutOf(context);
    final isConnecting =
        pane.state == 'connecting' || pane.state == 'authenticating';
    final statusColor = switch (pane.state) {
      'running' => c.accentSecondary,
      'error' => c.error,
      'exited' => c.textMuted,
      _ => c.warning,
    };

    return LayoutBuilder(
      builder: (context, constraints) {
        final paneWidth = constraints.maxWidth;
        final compact = paneWidth < 560;
        final showMobileKeyBar =
            (widget.showExtraKeysBar ??
                (isMobilePlatform || paneWidth < 760)) &&
            (widget.tab.panes.length == 1 || widget.tab.focusedPane == pane);

        return AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          decoration: BoxDecoration(
            color: c.terminalBg,
            border: Border.all(
              color: inBroadcast
                  ? c.warning
                  : (widget.focused && widget.tab.panes.length > 1
                        ? c.accentPrimaryRing
                        : c.borderSubtle),
              width: inBroadcast ? 1.5 : 1.0,
            ),
          ),
          child: Column(
            children: [
              // Pane Header
              Container(
                height: 34,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: c.surface1,
                  border: Border(bottom: BorderSide(color: c.borderSubtle)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: WorkspaceDragSource(
                        drag: widget.drag,
                        data: (tabId: widget.tab.tabId, paneId: pane.paneId),
                        title: pane.title,
                        child: Tooltip(
                          message: s.t('terminal.paneDragHint'),
                          triggerMode: TooltipTriggerMode.manual,
                          child: MouseRegion(
                            cursor: SystemMouseCursors.grab,
                            child: SizedBox(
                              height: double.infinity,
                              child: Row(
                                children: [
                                  Icon(
                                    LucideIcons.gripVertical,
                                    size: 13,
                                    color: c.textMuted,
                                  ),
                                  const SizedBox(width: 5),
                                  if (isConnecting)
                                    OrbitMini3dIndicator(
                                      size: 13,
                                      authenticating:
                                          pane.state == 'authenticating',
                                    )
                                  else
                                    AnimatedContainer(
                                      duration: OrbitMotion.durationOf(
                                        context,
                                        OrbitMotion.normal,
                                      ),
                                      width: 7,
                                      height: 7,
                                      decoration: BoxDecoration(
                                        color: statusColor,
                                        shape: BoxShape.circle,
                                        boxShadow: pane.state == 'running'
                                            ? [
                                                BoxShadow(
                                                  color: statusColor.withValues(
                                                    alpha: 0.45,
                                                  ),
                                                  blurRadius: 5,
                                                ),
                                              ]
                                            : const [],
                                      ),
                                    ),
                                  const SizedBox(width: 7),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: pane.isLocal
                                          ? c.accentPrimarySoft
                                          : c.accentSecondarySoft,
                                      borderRadius: BorderRadius.circular(3),
                                    ),
                                    child: Text(
                                      pane.protocolBadge,
                                      style: TextStyle(
                                        color: pane.isLocal
                                            ? c.accentPrimary
                                            : c.accentSecondary,
                                        fontSize: 10,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    flex: 3,
                                    child: Text(
                                      pane.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      s.t('terminal.status.${pane.state}'),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: statusColor,
                                        fontSize: 11,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      '${pane.cols}×${pane.rows}',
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
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (!isMobilePlatform && pane.state == 'running')
                      ValueListenableBuilder<bool>(
                        valueListenable: pane.mouseReportActive,
                        builder: (context, mouseReport, _) {
                          if (!mouseReport && !_localSelectMode) {
                            return const SizedBox.shrink();
                          }
                          final tip = _localSelectMode
                              ? s.t('terminal.localSelectOnTip')
                              : s.t('terminal.localSelectOffTip');
                          if (compact) {
                            return _HeaderBtn(
                              icon: LucideIcons.textSelect,
                              tooltip: tip,
                              active: _localSelectMode,
                              onTap: _toggleLocalSelectMode,
                            );
                          }
                          return Tooltip(
                            message: tip,
                            child: InkWell(
                              onTap: _toggleLocalSelectMode,
                              borderRadius: BorderRadius.circular(4),
                              child: Container(
                                margin: const EdgeInsets.symmetric(horizontal: 2),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2.5,
                                ),
                                decoration: BoxDecoration(
                                  color: _localSelectMode
                                      ? c.accentPrimarySoft
                                      : c.surface2.withValues(alpha: 0.7),
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: _localSelectMode
                                        ? c.accentPrimaryRing
                                        : c.borderSubtle,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      LucideIcons.textSelect,
                                      size: 11.5,
                                      color: _localSelectMode
                                          ? c.accentPrimary
                                          : c.textSecondary,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      s.t('terminal.localSelect'),
                                      style: TextStyle(
                                        color: _localSelectMode
                                            ? c.accentPrimary
                                            : c.textSecondary,
                                        fontSize: 10.5,
                                        fontWeight: _localSelectMode
                                            ? FontWeight.w600
                                            : FontWeight.w500,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    if (!pane.isLocal) ...[
                      _HeaderBtn(
                        icon: LucideIcons.folderOpen,
                        tooltip: pendingSftpConflict
                            ? '${s.t('terminal.sftp')}（有文件冲突待确认）'
                            : s.t('terminal.sftp'),
                        active: drawerShowsPane,
                        badge: pendingSftpConflict,
                        onTap: () =>
                            widget.controller.toggleSftpDrawer(pane: pane),
                      ),
                      _HeaderBtn(
                        icon: LucideIcons.waypoints,
                        tooltip: paneActiveTunnels > 0
                            ? '${s.t('terminal.tunnels')}（$paneActiveTunnels 条运行中）'
                            : s.t('terminal.tunnels'),
                        active: tunnelDrawerShowsPane,
                        badge: paneActiveTunnels > 0,
                        badgeColor: c.accentSecondary,
                        onTap: () =>
                            widget.controller.toggleTunnelDrawer(pane: pane),
                      ),
                      _HeaderBtn(
                        icon: LucideIcons.activity,
                        tooltip: s.t('terminal.monitor'),
                        active: monitorDrawerShowsPane,
                        onTap: () =>
                            widget.controller.toggleMonitorDrawer(pane: pane),
                      ),
                    ],
                    if (!pane.isLocalAgent)
                      _HeaderBtn(
                        icon: LucideIcons.layers,
                        tooltip: tmuxCount > 0
                            ? '${s.t('terminal.tmux')}（$tmuxCount 个会话）'
                            : s.t('terminal.tmux'),
                        active: tmuxDrawerShowsPane,
                        badge: tmuxCount > 0,
                        badgeColor: c.accentPrimary,
                        onTap: () =>
                            widget.controller.toggleTmuxDrawer(pane: pane),
                      ),
                    if (!compact) ...[
                      _HeaderBtn(
                        icon: LucideIcons.radio,
                        tooltip: inBroadcast
                            ? '广播输入已开启（同步 ${widget.controller.broadcastSessionIds.length} 个终端）'
                            : '开启多窗格广播输入 (Ctrl+Shift+B)',
                        active: inBroadcast,
                        badge: inBroadcast,
                        badgeColor: c.warning,
                        onTap: () => widget.controller.toggleBroadcastMode(
                          triggerPane: pane,
                        ),
                      ),
                      if (isRecording)
                        Tooltip(
                          message: '正在录制至 ${recording!.path}（点击停止）',
                          child: InkWell(
                            onTap: () => unawaited(_toggleRecording()),
                            borderRadius: BorderRadius.circular(4),
                            child: Container(
                              margin: const EdgeInsets.symmetric(horizontal: 2),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: c.error.withValues(alpha: 0.18),
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(
                                  color: c.error.withValues(alpha: 0.65),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 6,
                                    height: 6,
                                    decoration: BoxDecoration(
                                      color: c.error,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    'REC',
                                    style: TextStyle(
                                      color: c.error,
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      fontFamily: 'JetBrains Mono',
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        )
                      else
                        _HeaderBtn(
                          icon: LucideIcons.circleDot,
                          tooltip: '录制终端会话 (.cast / .txt)',
                          onTap: () => unawaited(_toggleRecording()),
                        ),
                    ],
                    _HeaderBtn(
                      icon: LucideIcons.search,
                      tooltip: s.t('terminal.search'),
                      active: pane.searchOpen,
                      onTap: () {
                        final next = !pane.searchOpen;
                        if (next) {
                          widget.controller.setPaneSearchOpen(pane, true);
                        } else {
                          _closeSearch();
                        }
                      },
                    ),
                    if (widget.tab.canAddPane && !compact) ...[
                      _HeaderBtn(
                        icon: LucideIcons.columns2,
                        tooltip: s.t('terminal.splitH'),
                        onTap: () =>
                            widget.controller.splitCurrentPane(Axis.horizontal),
                      ),
                      _HeaderBtn(
                        icon: LucideIcons.rows2,
                        tooltip: s.t('terminal.splitV'),
                        onTap: () =>
                            widget.controller.splitCurrentPane(Axis.vertical),
                      ),
                    ],
                    _HeaderBtn(
                      icon: LucideIcons.eraser,
                      tooltip: s.t('terminal.clear'),
                      onTap: () {
                        widget.controller.clearTerminal(pane.sessionId);
                        _restoreTerminalFocus();
                      },
                    ),
                    _HeaderBtn(
                      icon: LucideIcons.rotateCw,
                      tooltip: pane.isLocal
                          ? s.t('local.restart')
                          : s.t('terminal.reconnect'),
                      onTap: () {
                        widget.controller.reconnectPane(pane);
                        _restoreTerminalFocus();
                      },
                    ),
                    if (widget.canClosePane)
                      _HeaderBtn(
                        icon: LucideIcons.x,
                        tooltip: s.t('terminal.unsplit'),
                        danger: true,
                        onTap: () =>
                            widget.controller.closePane(widget.tab, pane),
                      ),
                  ],
                ),
              ),
              if (inBroadcast)
                Container(
                  height: 26,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: c.warning.withValues(alpha: 0.14),
                    border: Border(
                      bottom: BorderSide(
                        color: c.warning.withValues(alpha: 0.45),
                      ),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(LucideIcons.radio, size: 12, color: c.warning),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '广播输入已开启 · 当前按键将同步发送至 ${widget.controller.broadcastSessionIds.length} 个活动终端',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: c.warning,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () =>
                            unawaited(_openBroadcastTargetDialog()),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          minimumSize: const Size(0, 22),
                        ),
                        child: Text(
                          '选择目标',
                          style: TextStyle(
                            color: c.accentPrimary,
                            fontSize: 10.5,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: widget.controller.disableBroadcastMode,
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          minimumSize: const Size(0, 22),
                        ),
                        child: Text(
                          '关闭',
                          style: TextStyle(color: c.error, fontSize: 10.5),
                        ),
                      ),
                    ],
                  ),
                ),
              // Terminal Canvas + floating Search Bar + Status overlay
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: TerminalViewport(
                        key: _viewportKey,
                        controller: widget.controller,
                        pane: pane,
                        focused: widget.focused,
                        resizeActive: widget.resizeActive,
                        virtualCtrl: _virtualCtrl,
                        virtualAlt: _virtualAlt,
                        touchSelectMode: showMobileKeyBar && _touchSelectMode,
                        localSelectMode: !isMobilePlatform && _localSelectMode,
                        forwardTmuxClicks: _forwardTmuxClicks,
                        onConsumeVirtualModifiers: _consumeVirtualModifiers,
                        onRequestFocus: () => widget.controller.focusPane(
                          widget.tab,
                          pane.paneId,
                        ),
                        onSecondaryTapDown: _openContextMenu,
                      ),
                    ),
                    Positioned.fill(
                      child: IgnorePointer(
                        ignoring: !isConnecting,
                        child: AnimatedSwitcher(
                          duration: overlayDuration,
                          reverseDuration: reduced
                              ? Duration.zero
                              : const Duration(milliseconds: 180),
                          layoutBuilder: overlayLayout,
                          switchInCurve: OrbitMotion.out,
                          switchOutCurve: OrbitMotion.inCurve,
                          transitionBuilder: (child, animation) {
                            final progress = reduced
                                ? kAlwaysCompleteAnimation
                                : animation;
                            return FadeTransition(
                              opacity: progress,
                              child: ScaleTransition(
                                scale: Tween<double>(
                                  begin: 0.96,
                                  end: 1.0,
                                ).animate(progress),
                                child: child,
                              ),
                            );
                          },
                          child: isConnecting
                              ? SshConnecting3dOverlay(
                                  key: const ValueKey('pane-connecting-3d'),
                                  protocol: pane.protocolBadge,
                                  title: pane.title,
                                  endpoint: pane.isLocal
                                      ? (pane.localProfile?.description ??
                                            pane.address)
                                      : formatUserHostPort(
                                          pane.username,
                                          pane.address,
                                          pane.port,
                                        ),
                                  state: pane.state,
                                  statusMessage: pane.statusMessage,
                                )
                              : const SizedBox.shrink(
                                  key: ValueKey('pane-connecting-none'),
                                ),
                        ),
                      ),
                    ),
                    Positioned(
                      top: 8,
                      right: 10,
                      child: AnimatedSwitcher(
                        duration: overlayDuration,
                        reverseDuration: reduced
                            ? Duration.zero
                            : const Duration(milliseconds: 130),
                        layoutBuilder: overlayLayout,
                        switchInCurve: OrbitMotion.out,
                        switchOutCurve: OrbitMotion.inCurve,
                        transitionBuilder: (child, animation) {
                          final progress = reduced
                              ? kAlwaysCompleteAnimation
                              : animation;
                          return FadeTransition(
                            opacity: progress,
                            child: SlideTransition(
                              position: Tween<Offset>(
                                begin: const Offset(0, -0.10),
                                end: Offset.zero,
                              ).animate(progress),
                              child: ScaleTransition(
                                scale: Tween<double>(begin: 0.96, end: 1.0)
                                    .chain(
                                      CurveTween(curve: OrbitMotion.spring),
                                    )
                                    .animate(progress),
                                alignment: Alignment.topRight,
                                child: child,
                              ),
                            ),
                          );
                        },
                        child: pane.searchOpen
                            ? Container(
                                key: const ValueKey('pane-search'),
                                width: math.min(
                                  352.0,
                                  math.max(220.0, paneWidth - 24),
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: c.surface1.withValues(alpha: 0.97),
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(
                                    color: c.accentPrimaryRing,
                                  ),
                                  boxShadow: const [
                                    BoxShadow(
                                      color: Colors.black54,
                                      blurRadius: 14,
                                      offset: Offset(0, 4),
                                    ),
                                  ],
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: SizedBox(
                                        height: 30,
                                        child: ListenableBuilder(
                                          listenable: _searchCtrl,
                                          builder: (_, _) => OrbitFocusRing(
                                            child: Focus(
                                              canRequestFocus: false,
                                              onKeyEvent: _onSearchKey,
                                              child: TextField(
                                                controller: _searchCtrl,
                                                autofocus: true,
                                                onChanged: (_) =>
                                                    _runSearch(debounce: true),
                                                onSubmitted: (_) =>
                                                    _runSearch(delta: 1),
                                                textAlignVertical:
                                                    TextAlignVertical.center,
                                                style: TextStyle(
                                                  color: c.textPrimary,
                                                  fontSize: 12,
                                                ),
                                                decoration: InputDecoration(
                                                  hintText: s.t(
                                                    'terminal.searchHint',
                                                  ),
                                                  prefixIcon: const Icon(
                                                    LucideIcons.search,
                                                    size: 13,
                                                  ),
                                                  prefixIconConstraints:
                                                      const BoxConstraints(
                                                        minWidth: 28,
                                                        minHeight: 30,
                                                      ),
                                                  suffixIcon:
                                                      _searchCtrl
                                                          .text
                                                          .isNotEmpty
                                                      ? Center(
                                                          widthFactor: 1.0,
                                                          child:
                                                              OrbitClearButton(
                                                                onTap: () {
                                                                  _searchCtrl
                                                                      .clear();
                                                                  _runSearch();
                                                                },
                                                              ),
                                                        )
                                                      : null,
                                                  suffixIconConstraints:
                                                      const BoxConstraints(
                                                        minWidth: 26,
                                                        minHeight: 30,
                                                      ),
                                                  contentPadding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 8,
                                                        vertical: 0,
                                                      ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      pane.searchTotal > 0
                                          ? '${pane.searchActiveIndex < 0 ? '—' : pane.searchActiveIndex + 1}/${pane.searchTotal}'
                                          : '0/0',
                                      style: TextStyle(
                                        color: c.textMuted,
                                        fontSize: 11,
                                        fontFamily: 'JetBrains Mono',
                                      ),
                                    ),
                                    const SizedBox(width: 2),
                                    _HeaderBtn(
                                      icon: LucideIcons.caseSensitive,
                                      tooltip: '区分大小写',
                                      active: pane.searchCaseSensitive,
                                      onTap: () {
                                        setState(
                                          () => pane.searchCaseSensitive =
                                              !pane.searchCaseSensitive,
                                        );
                                        _runSearch();
                                      },
                                    ),
                                    _HeaderBtn(
                                      icon: LucideIcons.regex,
                                      tooltip: '正则匹配',
                                      active: pane.searchRegex,
                                      onTap: () {
                                        setState(
                                          () => pane.searchRegex =
                                              !pane.searchRegex,
                                        );
                                        _runSearch();
                                      },
                                    ),
                                    _HeaderBtn(
                                      icon: LucideIcons.wholeWord,
                                      tooltip: '全词匹配',
                                      active: pane.searchWholeWord,
                                      onTap: () {
                                        setState(
                                          () => pane.searchWholeWord =
                                              !pane.searchWholeWord,
                                        );
                                        _runSearch();
                                      },
                                    ),
                                    _HeaderBtn(
                                      icon: LucideIcons.chevronUp,
                                      tooltip: '上一个',
                                      onTap: () => _runSearch(delta: -1),
                                    ),
                                    _HeaderBtn(
                                      icon: LucideIcons.chevronDown,
                                      tooltip: '下一个',
                                      onTap: () => _runSearch(delta: 1),
                                    ),
                                    _HeaderBtn(
                                      icon: LucideIcons.x,
                                      tooltip: '关闭搜索',
                                      danger: true,
                                      onTap: _closeSearch,
                                    ),
                                  ],
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ),
                    Positioned(
                      left: 16,
                      right: 16,
                      bottom: 14,
                      child: AnimatedSwitcher(
                        duration: overlayDuration,
                        reverseDuration: overlayDuration,
                        layoutBuilder: overlayLayout,
                        switchInCurve: OrbitMotion.out,
                        switchOutCurve: Curves.easeInCubic,
                        transitionBuilder: (child, animation) {
                          final progress = reduced
                              ? kAlwaysCompleteAnimation
                              : animation;
                          return FadeTransition(
                            opacity: progress,
                            child: SlideTransition(
                              position: Tween<Offset>(
                                begin: const Offset(0, 0.14),
                                end: Offset.zero,
                              ).animate(progress),
                              child: child,
                            ),
                          );
                        },
                        child: (pane.state == 'error' || pane.state == 'exited')
                            ? Container(
                                key: ValueKey('pane-banner-${pane.state}'),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 9,
                                ),
                                decoration: BoxDecoration(
                                  color: c.surface1.withValues(alpha: 0.96),
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(
                                    color: pane.state == 'error'
                                        ? c.seal
                                        : c.borderControl,
                                  ),
                                  boxShadow: const [
                                    BoxShadow(
                                      color: Colors.black54,
                                      blurRadius: 12,
                                      offset: Offset(0, 4),
                                    ),
                                  ],
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      pane.state == 'error'
                                          ? LucideIcons.alertCircle
                                          : LucideIcons.info,
                                      size: 15,
                                      color: pane.state == 'error'
                                          ? c.error
                                          : c.textSecondary,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        pane.statusMessage.isNotEmpty
                                            ? pane.statusMessage
                                            : (pane.state == 'error'
                                                  ? 'SSH 会话连接失败'
                                                  : '远程会话已结束'),
                                        style: TextStyle(
                                          color: c.textPrimary,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    OrbitToolbarButton(
                                      icon: LucideIcons.rotateCw,
                                      label: '重新连接',
                                      active: true,
                                      height: 28,
                                      onTap: () =>
                                          widget.controller.reconnectPane(pane),
                                    ),
                                  ],
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ),
                  ],
                ),
              ),
              if (!pane.isLocal &&
                  pane.state == 'running' &&
                  widget.controller.showMiniTelemetryBar &&
                  monitorSnap != null &&
                  !compact)
                _MiniTelemetryStrip(
                  snapshot: monitorSnap,
                  onTap: () =>
                      widget.controller.toggleMonitorDrawer(pane: pane),
                  onClose: widget.controller.toggleMiniTelemetryBar,
                ),
              if (showMobileKeyBar && _touchSelectMode)
                Container(
                  height: 30,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: c.accentPrimarySoft,
                    border: Border(top: BorderSide(color: c.accentPrimaryRing)),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        LucideIcons.textCursorInput,
                        size: 13,
                        color: c.accentPrimary,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          widget.controller.preferences.terminalCopyMode ==
                                  TerminalCopyMode.selectToCopy
                              ? s.t('terminal.touchSelectAutoHint')
                              : s.t('terminal.touchSelectManualHint'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: c.textPrimary,
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () =>
                            _viewportKey.currentState?.copySelection(),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          minimumSize: const Size(0, 24),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Text(
                          s.t('terminal.copy'),
                          style: TextStyle(
                            color: c.accentPrimaryHover,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () =>
                            setState(() => _touchSelectMode = false),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          minimumSize: const Size(0, 24),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Text(
                          s.t('terminal.exitTouchSelect'),
                          style: TextStyle(
                            color: c.textSecondary,
                            fontSize: 11.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (showMobileKeyBar)
                _MobileExtraKeysBar(
                  ctrlActive: _virtualCtrl,
                  altActive: _virtualAlt,
                  touchSelectActive: _touchSelectMode,
                  touchSelectLabel: s.t('terminal.touchSelectMode'),
                  copyLabel: s.t('terminal.copy'),
                  pasteLabel: s.t('terminal.paste'),
                  keyboardOpen: _isSoftKeyboardVisible(context),
                  onToggleCtrl: () =>
                      setState(() => _virtualCtrl = !_virtualCtrl),
                  onToggleAlt: () => setState(() => _virtualAlt = !_virtualAlt),
                  onToggleTouchSelect: () =>
                      setState(() => _touchSelectMode = !_touchSelectMode),
                  onSend: _sendExtraKey,
                  onArrow: (dir) {
                    final app =
                        _viewportKey.currentState?.isAppCursorMode ?? false;
                    final seq = switch (dir) {
                      'up' => app ? '\x1bOA' : '\x1b[A',
                      'down' => app ? '\x1bOB' : '\x1b[B',
                      'left' => app ? '\x1bOD' : '\x1b[D',
                      'right' => app ? '\x1bOC' : '\x1b[C',
                      _ => '',
                    };
                    _sendExtraKey(seq);
                  },
                  onCopy: () => _viewportKey.currentState?.copySelection(),
                  onPaste: () =>
                      _viewportKey.currentState?.pasteFromClipboard(),
                  onKeyboardToggle: () {
                    _viewportKey.currentState?.toggleKeyboard();
                  },
                ),
            ],
          ),
        );
      },
    );
  }

  bool _isSoftKeyboardVisible(BuildContext context) {
    final view = View.maybeOf(context);
    final viewBottom = view != null && view.devicePixelRatio > 0
        ? view.viewInsets.bottom / view.devicePixelRatio
        : 0.0;
    final mediaBottom = MediaQuery.viewInsetsOf(context).bottom;
    return math.max(viewBottom, mediaBottom) > 100;
  }
}

class _MobileExtraKeysBar extends StatelessWidget {
  const _MobileExtraKeysBar({
    required this.ctrlActive,
    required this.altActive,
    required this.touchSelectActive,
    required this.touchSelectLabel,
    required this.copyLabel,
    required this.pasteLabel,
    required this.keyboardOpen,
    required this.onToggleCtrl,
    required this.onToggleAlt,
    required this.onToggleTouchSelect,
    required this.onSend,
    required this.onArrow,
    required this.onCopy,
    required this.onPaste,
    required this.onKeyboardToggle,
  });

  final bool ctrlActive;
  final bool altActive;
  final bool touchSelectActive;
  final String touchSelectLabel;
  final String copyLabel;
  final String pasteLabel;
  final bool keyboardOpen;
  final VoidCallback onToggleCtrl;
  final VoidCallback onToggleAlt;
  final VoidCallback onToggleTouchSelect;
  final ValueChanged<String> onSend;
  final ValueChanged<String> onArrow;
  final VoidCallback onCopy;
  final VoidCallback onPaste;
  final VoidCallback onKeyboardToggle;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      height: 49,
      decoration: BoxDecoration(
        color: c.surfaceChrome,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: TerminalExtraKeysScrollView(
              children: [
                _ExtraKeyChip(label: 'ESC', onTap: () => onSend('\x1b')),
                _ExtraKeyChip(label: 'TAB', onTap: () => onSend('\t')),
                _ExtraKeyChip(
                  label: 'CTRL',
                  active: ctrlActive,
                  onTap: onToggleCtrl,
                ),
                _ExtraKeyChip(
                  label: 'ALT',
                  active: altActive,
                  onTap: onToggleAlt,
                ),
                _ExtraKeyChip(label: '↑', onTap: () => onArrow('up')),
                _ExtraKeyChip(label: '↓', onTap: () => onArrow('down')),
                _ExtraKeyChip(label: '←', onTap: () => onArrow('left')),
                _ExtraKeyChip(label: '→', onTap: () => onArrow('right')),
                _ExtraKeyChip(label: 'CTRL+C', onTap: () => onSend('\x03')),
                _ExtraKeyChip(label: 'HOME', onTap: () => onSend('\x1b[H')),
                _ExtraKeyChip(label: 'END', onTap: () => onSend('\x1b[F')),
                _ExtraKeyChip(label: 'PGUP', onTap: () => onSend('\x1b[5~')),
                _ExtraKeyChip(label: 'PGDN', onTap: () => onSend('\x1b[6~')),
                _ExtraKeyChip(label: '|', onTap: () => onSend('|')),
                _ExtraKeyChip(label: '/', onTap: () => onSend('/')),
                _ExtraKeyChip(label: '~', onTap: () => onSend('~')),
                _ExtraKeyChip(label: '-', onTap: () => onSend('-')),
                _ExtraKeyChip(label: copyLabel, onTap: onCopy),
                _ExtraKeyChip(label: pasteLabel, onTap: onPaste),
              ],
            ),
          ),
          Container(width: 1, height: 22, color: c.border),
          Padding(
            padding: const EdgeInsets.only(left: 5, top: 4, bottom: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Tooltip(
                  message: touchSelectLabel,
                  child: _ExtraKeyChip(
                    label: touchSelectLabel,
                    active: touchSelectActive,
                    onTap: onToggleTouchSelect,
                  ),
                ),
                Tooltip(
                  message: keyboardOpen ? '收起虚拟键盘' : '打开虚拟键盘',
                  child: _ExtraKeyChip(
                    icon: LucideIcons.keyboard,
                    active: keyboardOpen,
                    onTap: onKeyboardToggle,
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

class _ExtraKeyChip extends StatelessWidget {
  const _ExtraKeyChip({
    this.label,
    this.icon,
    this.active = false,
    required this.onTap,
  });

  final String? label;
  final IconData? icon;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Padding(
      padding: const EdgeInsets.only(right: 5),
      child: OrbitPressable(
        pressScale: 0.90,
        haptic: OrbitHaptic.light,
        onTap: onTap,
        builder: (context, hovered, press) {
          final lit = hovered || press > 0.12;
          return AnimatedContainer(
            duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
            curve: OrbitMotion.out,
            constraints: const BoxConstraints(minWidth: 34, minHeight: 40),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: active
                  ? c.accentPrimarySoft
                  : (lit
                        ? Color.lerp(
                            c.surface1,
                            c.accentPrimarySoft,
                            press * 0.65,
                          )!
                        : c.surface2),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: active
                    ? c.accentPrimary
                    : (lit ? c.accentPrimaryRing : c.borderControl),
              ),
            ),
            alignment: Alignment.center,
            child: icon != null
                ? Icon(
                    icon,
                    size: 14,
                    color: active
                        ? c.accentPrimary
                        : (lit ? c.textPrimary : c.textSecondary),
                  )
                : Text(
                    label!,
                    style: TextStyle(
                      color: active ? c.accentPrimaryHover : c.textPrimary,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      fontFamily: 'JetBrains Mono',
                    ),
                  ),
          );
        },
      ),
    );
  }
}

class _HeaderBtn extends StatelessWidget {
  const _HeaderBtn({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.active = false,
    this.danger = false,
    this.badge = false,
    this.badgeColor,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool active;
  final bool danger;
  final bool badge;
  final Color? badgeColor;

  @override
  Widget build(BuildContext context) {
    final action = OrbitIconAction(
      icon: icon,
      tooltip: tooltip,
      active: active,
      danger: danger,
      padding: 4.5,
      onTap: onTap,
    );
    if (!badge) return action;
    final c = context.orbit;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        action,
        Positioned(
          top: 2,
          right: 2,
          child: IgnorePointer(
            child: Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: badgeColor ?? c.warning,
                shape: BoxShape.circle,
                border: Border.all(color: c.surfaceChrome, width: 1),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _MiniTelemetryStrip extends StatelessWidget {
  const _MiniTelemetryStrip({
    required this.snapshot,
    required this.onTap,
    required this.onClose,
  });

  final ServerMonitorSnapshotModel snapshot;
  final VoidCallback onTap;
  final VoidCallback onClose;

  Color _levelColor(OrbitColorTokens c, double pct) {
    if (pct >= 88) return c.error;
    if (pct >= 70) return c.warning;
    if (pct >= 45) return c.accentPrimary;
    return c.accentSecondary;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final o = snapshot.overview;
    final root = snapshot.rootDisk;
    return InkWell(
      onTap: onTap,
      child: Container(
        height: 24,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: c.surfaceChrome,
          border: Border(top: BorderSide(color: c.borderSubtle)),
        ),
        child: Row(
          children: [
            Icon(LucideIcons.activity, size: 11.5, color: c.accentSecondary),
            const SizedBox(width: 6),
            _MiniStat(
              'CPU',
              '${o.cpuPercent.toStringAsFixed(0)}%',
              _levelColor(c, o.cpuPercent),
            ),
            const SizedBox(width: 10),
            _MiniStat(
              'MEM',
              '${formatCompactBytes(o.memUsedBytes)}/${formatCompactBytes(o.memTotalBytes)} (${o.memPercent.toStringAsFixed(0)}%)',
              _levelColor(c, o.memPercent),
            ),
            if (root != null) ...[
              const SizedBox(width: 10),
              _MiniStat(
                'DISK',
                '${root.mountPoint} ${root.usedPercent.toStringAsFixed(0)}%',
                _levelColor(c, root.usedPercent),
              ),
            ],
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '↓${formatCompactRate(o.netRxBytesPerSec)}  ↑${formatCompactRate(o.netTxBytesPerSec)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: c.textMuted,
                  fontSize: 10.5,
                  fontFamily: 'JetBrains Mono',
                ),
              ),
            ),
            Tooltip(
              message: '隐藏底部监控条',
              child: InkWell(
                onTap: onClose,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: Icon(LucideIcons.x, size: 11.5, color: c.textMuted),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniStat extends StatelessWidget {
  const _MiniStat(this.label, this.value, this.color);

  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$label ',
          style: TextStyle(
            color: c.textMuted,
            fontSize: 10,
            fontWeight: FontWeight.w600,
          ),
        ),
        Text(
          value,
          style: TextStyle(
            color: color,
            fontSize: 10.5,
            fontWeight: FontWeight.w600,
            fontFamily: 'JetBrains Mono',
          ),
        ),
      ],
    );
  }
}
