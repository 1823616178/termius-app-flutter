import 'dart:math' as math;

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import 'monitor_drawer.dart';
import 'orbit_ui.dart';
import 'sftp_drawer.dart';
import 'terminal_pane.dart';
import 'tmux_drawer.dart';
import 'tunnel_drawer.dart';
import 'welcome_view.dart';
import 'workspace_drag.dart';

typedef _SplitDropSpot = ({
  String tabId,
  String? paneId,
  WorkspaceSplitSide side,
});

class SplitWorkspaceView extends StatefulWidget {
  const SplitWorkspaceView({
    super.key,
    required this.controller,
    required this.drag,
    required this.onNewHost,
    this.compactShell = false,
    this.resizePaused = false,
  });

  final WorkbenchController controller;
  final WorkspaceDrag drag;
  final VoidCallback onNewHost;
  final bool compactShell;
  final bool resizePaused;

  @override
  State<SplitWorkspaceView> createState() => _SplitWorkspaceViewState();
}

class _SplitWorkspaceViewState extends State<SplitWorkspaceView> {
  static const _totalFlex = 10000;
  _SplitDropSpot? _dropSpot;
  String? _lastActiveTabId;
  int _lastActiveTabIndex = 0;
  int _tabSwitchDirection = 1;
  bool _resizingDrawer = false;

  int _firstFlex(WorkspaceTabState tab) =>
      (tab.splitRatio * _totalFlex).round();

  double _firstExtent(WorkspaceTabState tab, Size size) {
    final total = tab.splitAxis == Axis.horizontal ? size.width : size.height;
    return math.max(0.0, total - workspaceDividerSize) *
        _firstFlex(tab) /
        _totalFlex;
  }

  WorkspaceSplitSide _sideAt(Offset position, Rect bounds) {
    final x = (position.dx - bounds.left) / bounds.width;
    final y = (position.dy - bounds.top) / bounds.height;
    final toSide = math.min(x, 1 - x);
    if (y < 0.28 && y <= toSide) return WorkspaceSplitSide.top;
    if (y > 0.72 && 1 - y <= toSide) return WorkspaceSplitSide.bottom;
    return x < 0.5 ? WorkspaceSplitSide.left : WorkspaceSplitSide.right;
  }

  _SplitDropSpot? _spotAt(
    WorkspaceTabState tab,
    DragTargetDetails<TerminalDragData> details,
  ) {
    if (widget.controller.activeTab != tab || tab.panes.isEmpty) return null;
    final box = widget.drag.workspaceBox;
    if (box == null) return null;
    final position = box.globalToLocal(details.offset);
    var bounds = Offset.zero & box.size;
    if (!bounds.contains(position)) return null;
    String? paneId = tab.panes.first.paneId;
    if (!tab.canAddPane) {
      final horizontal = tab.splitAxis == Axis.horizontal;
      final first = _firstExtent(tab, box.size);
      final second = first + workspaceDividerSize;
      final coordinate = horizontal ? position.dx : position.dy;
      if (coordinate < first) {
        bounds = horizontal
            ? Rect.fromLTRB(0, 0, first, bounds.bottom)
            : Rect.fromLTRB(0, 0, bounds.right, first);
      } else if (coordinate >= second) {
        paneId = tab.panes[1].paneId;
        bounds = horizontal
            ? Rect.fromLTRB(second, 0, bounds.right, bounds.bottom)
            : Rect.fromLTRB(0, second, bounds.right, bounds.bottom);
      } else {
        paneId = null;
      }
    }
    final side = _sideAt(position, bounds);
    return widget.drag.canSplit(details.data, tab, side, targetPaneId: paneId)
        ? (tabId: tab.tabId, paneId: paneId, side: side)
        : null;
  }

  void _setDropSpot(_SplitDropSpot? spot) {
    if (_dropSpot != spot) setState(() => _dropSpot = spot);
  }

  Widget _pane(
    WorkspaceTabState tab,
    TerminalPaneState pane, {
    required bool tabActive,
    required bool resizeActive,
  }) => TerminalPaneWidget(
    controller: widget.controller,
    drag: widget.drag,
    tab: tab,
    pane: pane,
    focused:
        widget.controller.page == OrbitPage.workspace &&
        tabActive &&
        tab.focusedPane == pane,
    canClosePane: !tab.canAddPane,
    showExtraKeysBar: isMobilePlatform || widget.compactShell,
    resizeActive: resizeActive && tabActive,
  );

  Widget _panes(
    BuildContext context,
    WorkspaceTabState tab,
    Size size, {
    required bool tabActive,
    required bool resizeActive,
  }) {
    final horizontal = tab.splitAxis == Axis.horizontal;
    final total = horizontal ? size.width : size.height;
    final first = tab.canAddPane ? _totalFlex : _firstFlex(tab);
    final firstPane = tab.panes.first;
    return Flex(
      direction: tab.splitAxis,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          key: ValueKey(firstPane.paneId),
          flex: first,
          child: _pane(
            tab,
            firstPane,
            tabActive: tabActive,
            resizeActive: resizeActive,
          ),
        ),
        if (!tab.canAddPane) ...[
          _ResizeHandle(
            horizontal: horizontal,
            extent: workspaceDividerSize,
            onDelta: (delta) {
              if (total <= 10) return;
              widget.controller.updateSplitRatio(
                tab,
                tab.splitRatio + delta / total,
              );
            },
          ),
          Expanded(
            key: ValueKey(tab.panes[1].paneId),
            flex: _totalFlex - first,
            child: _pane(
              tab,
              tab.panes[1],
              tabActive: tabActive,
              resizeActive: resizeActive,
            ),
          ),
        ],
      ],
    );
  }

  Rect _previewBounds(
    Size size,
    WorkspaceTabState tab,
    TerminalDragData data,
    WorkspaceSplitSide side,
  ) {
    final share = tab.tabId == data.tabId && tab.splitAxis == side.axis
        ? (tab.panes.first.paneId == data.paneId
              ? tab.splitRatio
              : 1 - tab.splitRatio)
        : 0.5;
    final width = (size.width - workspaceDividerSize) * share;
    final height = (size.height - workspaceDividerSize) * share;
    final bounds = switch (side) {
      WorkspaceSplitSide.left => Rect.fromLTWH(0, 0, width, size.height),
      WorkspaceSplitSide.right => Rect.fromLTWH(
        size.width - width,
        0,
        width,
        size.height,
      ),
      WorkspaceSplitSide.top => Rect.fromLTWH(0, 0, size.width, height),
      WorkspaceSplitSide.bottom => Rect.fromLTWH(
        0,
        size.height - height,
        size.width,
        height,
      ),
    };
    return bounds.deflate(
      math.min(8.0, math.min(bounds.width, bounds.height) / 2),
    );
  }

  Widget _terminalArea(
    WorkspaceTabState tab, {
    required bool isActive,
    required bool resizeActive,
  }) => DragTarget<TerminalDragData>(
    onMove: (details) => _setDropSpot(_spotAt(tab, details)),
    onLeave: (_) => _setDropSpot(null),
    onAcceptWithDetails: (details) {
      final spot = _spotAt(tab, details);
      _setDropSpot(null);
      if (spot != null) {
        widget.drag.dropIntoSplit(
          details.data,
          tab,
          spot.side,
          targetPaneId: spot.paneId,
        );
      }
    },
    builder: (context, _, _) {
      if (isActive) {
        widget.drag.workspaceContext = context;
      }
      return LayoutBuilder(
        builder: (context, constraints) => ListenableBuilder(
          listenable: widget.drag,
          child: _panes(
            context,
            tab,
            constraints.biggest,
            tabActive: isActive,
            resizeActive: resizeActive,
          ),
          builder: (context, child) {
            final spot = _dropSpot;
            final data = widget.drag.active;
            return Stack(
              fit: StackFit.expand,
              children: [
                child!,
                if (isActive &&
                    spot != null &&
                    spot.tabId == tab.tabId &&
                    data != null)
                  AnimatedPositioned.fromRect(
                    rect: _previewBounds(
                      constraints.biggest,
                      tab,
                      data,
                      spot.side,
                    ),
                    duration: OrbitMotion.durationOf(
                      context,
                      const Duration(milliseconds: 150),
                    ),
                    curve: OrbitMotion.out,
                    child: _SplitDropPreview(
                      side: spot.side,
                      label: widget.controller.strings.t(
                        'terminal.${data.tabId == tab.tabId ? 'dropMove' : 'dropDock'}.${spot.side.name}',
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final controller = widget.controller;
    final activeTab = controller.activeTab;
    if (activeTab == null) {
      widget.drag.workspaceContext = null;
      _lastActiveTabId = null;
      _lastActiveTabIndex = 0;
    } else {
      final nextIdx = controller.tabs.indexOf(activeTab);
      if (_lastActiveTabId != null &&
          _lastActiveTabId != activeTab.tabId &&
          nextIdx >= 0) {
        _tabSwitchDirection = nextIdx >= _lastActiveTabIndex ? 1 : -1;
      }
      _lastActiveTabId = activeTab.tabId;
      if (nextIdx >= 0) _lastActiveTabIndex = nextIdx;
    }

    Widget buildMainArea({required bool resizeActive}) => activeTab == null
        ? AnimatedSwitcher(
            duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
            layoutBuilder: OrbitMotion.switcherLayoutOf(context),
            transitionBuilder: OrbitMotion.fadeTransitionOf(context),
            switchInCurve: OrbitMotion.out,
            child: WorkspaceWelcomeView(
              key: const ValueKey('workspace-welcome'),
              compactShell: widget.compactShell,
              controller: controller,
              onNewHost: widget.onNewHost,
            ),
          )
        : ListenableBuilder(
            listenable: widget.drag,
            builder: (context, child) => OrbitDirectionalEntrance(
              contentKey: activeTab.tabId,
              direction: _tabSwitchDirection,
              axis: Axis.horizontal,
              distance: 6.0,
              enabled: widget.drag.active == null,
              child: child!,
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                for (final t in controller.tabs)
                  Offstage(
                    key: ValueKey('tab-stage-${t.tabId}'),
                    offstage: t != activeTab,
                    child: TickerMode(
                      enabled: t == activeTab,
                      child: ExcludeFocus(
                        excluding: t != activeTab,
                        child: _terminalArea(
                          t,
                          isActive: t == activeTab,
                          resizeActive: resizeActive,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );

    return LayoutBuilder(
      builder: (context, constraints) {
        final compactDrawer = constraints.maxWidth < 760;
        final showSftpDrawer = controller.sftpDrawerOpen;
        final showTunnelDrawer = !showSftpDrawer && controller.tunnelDrawerOpen;
        final showTmuxDrawer =
            !showSftpDrawer && !showTunnelDrawer && controller.tmuxDrawerOpen;
        final showMonitorDrawer = !showSftpDrawer &&
            !showTunnelDrawer &&
            !showTmuxDrawer &&
            controller.monitorDrawerOpen;
        final drawerOpen = showSftpDrawer ||
            showTunnelDrawer ||
            showTmuxDrawer ||
            showMonitorDrawer;
        if (compactDrawer || !drawerOpen) _resizingDrawer = false;
        final drawerDuration = OrbitMotion.durationOf(
          context,
          OrbitMotion.modal,
        );
        final drawerLayout = OrbitMotion.switcherLayoutOf(context);
        final configuredWidth = showTunnelDrawer
            ? controller.tunnelDrawerWidth
            : showTmuxDrawer
                ? controller.tmuxDrawerWidth
                : showMonitorDrawer
                    ? controller.monitorDrawerWidth
                    : controller.sftpDrawerWidth;
        final drawerTargetWidth = math.min(
          configuredWidth,
          constraints.maxWidth * 0.65,
        );
        const handleWidth = 4.0;
        final drawerExtent = drawerTargetWidth + handleWidth;
        final targetExtent = (!compactDrawer && drawerOpen)
            ? drawerExtent
            : 0.0;
        final baseResizeActive =
            !widget.resizePaused && controller.page == OrbitPage.workspace;
        final Widget drawerBody = showTunnelDrawer
            ? TunnelDrawer(controller: controller)
            : showTmuxDrawer
                ? TmuxDrawer(controller: controller)
                : showMonitorDrawer
                    ? MonitorDrawer(controller: controller)
                    : SftpDrawer(controller: controller);

        void closeActiveDrawer() {
          if (showTunnelDrawer) {
            controller.toggleTunnelDrawer();
          } else if (showTmuxDrawer) {
            controller.toggleTmuxDrawer();
          } else if (showMonitorDrawer) {
            controller.toggleMonitorDrawer();
          } else if (showSftpDrawer) {
            controller.toggleSftpDrawer();
          }
        }

        return Stack(
          fit: StackFit.expand,
          children: [
            TweenAnimationBuilder<double>(
              tween: Tween(end: targetExtent),
              duration: (compactDrawer || _resizingDrawer)
                  ? Duration.zero
                  : drawerDuration,
              curve: OrbitMotion.out,
              builder: (context, width, child) {
                final extent =
                    (compactDrawer ||
                        drawerDuration == Duration.zero ||
                        _resizingDrawer)
                    ? targetExtent
                    : width;
                final drawerAnimating =
                    !compactDrawer &&
                    !_resizingDrawer &&
                    drawerDuration > Duration.zero &&
                    (extent - targetExtent).abs() > 0.5;
                return Row(
                  children: [
                    Expanded(
                      child: buildMainArea(
                        resizeActive: baseResizeActive && !drawerAnimating,
                      ),
                    ),
                    if (!compactDrawer && (extent > 0.0 || drawerOpen))
                      SizedBox(
                        width: extent,
                        child: ClipRect(
                          child: OverflowBox(
                            minWidth: drawerExtent,
                            maxWidth: drawerExtent,
                            alignment: Alignment.centerLeft,
                            child: IgnorePointer(
                              ignoring: !drawerOpen,
                              child: ExcludeFocus(
                                excluding: !drawerOpen,
                                child: child!,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
              child: Row(
                children: [
                  _ResizeHandle(
                    horizontal: true,
                    extent: handleWidth,
                    onDragStateChanged: (dragging) {
                      if (_resizingDrawer != dragging) {
                        setState(() => _resizingDrawer = dragging);
                      }
                    },
                    onDelta: (dx) {
                      if (showTunnelDrawer) {
                        controller.setTunnelDrawerWidth(
                          controller.tunnelDrawerWidth - dx,
                        );
                      } else if (showTmuxDrawer) {
                        controller.setTmuxDrawerWidth(
                          controller.tmuxDrawerWidth - dx,
                        );
                      } else if (showMonitorDrawer) {
                        controller.setMonitorDrawerWidth(
                          controller.monitorDrawerWidth - dx,
                        );
                      } else {
                        controller.setSftpDrawerWidth(
                          controller.sftpDrawerWidth - dx,
                        );
                      }
                    },
                  ),
                  Expanded(child: drawerBody),
                ],
              ),
            ),
            if (compactDrawer) ...[
              Positioned.fill(
                child: IgnorePointer(
                  ignoring: !drawerOpen,
                  child: AnimatedSwitcher(
                    duration: drawerDuration,
                    reverseDuration: drawerDuration,
                    layoutBuilder: drawerLayout,
                    transitionBuilder: OrbitMotion.fadeTransitionOf(context),
                    child: drawerOpen
                        ? GestureDetector(
                            key: ValueKey(
                              showTunnelDrawer
                                  ? 'tunnel-scrim'
                                  : showTmuxDrawer
                                      ? 'tmux-scrim'
                                      : showMonitorDrawer
                                          ? 'monitor-scrim'
                                          : 'sftp-scrim',
                            ),
                            onTap: closeActiveDrawer,
                            child: const ColoredBox(color: Colors.black54),
                          )
                        : const SizedBox.shrink(),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                bottom: 0,
                right: 0,
                width: math.min(constraints.maxWidth * 0.92, 420.0),
                child: IgnorePointer(
                  ignoring: !drawerOpen,
                  child: ExcludeFocus(
                    excluding: !drawerOpen,
                    child: AnimatedSwitcher(
                      duration: drawerDuration,
                      reverseDuration: drawerDuration,
                      layoutBuilder: drawerLayout,
                      switchInCurve: OrbitMotion.out,
                      switchOutCurve: OrbitMotion.inCurve,
                      transitionBuilder: (child, animation) {
                        final progress = drawerDuration == Duration.zero
                            ? kAlwaysCompleteAnimation
                            : animation;
                        return SlideTransition(
                          position: Tween<Offset>(
                            begin: const Offset(1.0, 0.0),
                            end: Offset.zero,
                          ).animate(progress),
                          child: FadeTransition(
                            opacity: progress,
                            child: child,
                          ),
                        );
                      },
                      child: drawerOpen
                          ? DecoratedBox(
                              key: ValueKey(
                                showTunnelDrawer
                                    ? 'tunnel-drawer-compact'
                                    : showTmuxDrawer
                                        ? 'tmux-drawer-compact'
                                        : showMonitorDrawer
                                            ? 'monitor-drawer-compact'
                                            : 'sftp-drawer-compact',
                              ),
                              decoration: BoxDecoration(
                                border: Border(
                                  left: BorderSide(color: c.border),
                                ),
                                boxShadow: const [
                                  BoxShadow(
                                    color: Colors.black54,
                                    blurRadius: 16,
                                  ),
                                ],
                              ),
                              child: drawerBody,
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _ResizeHandle extends StatefulWidget {
  const _ResizeHandle({
    required this.horizontal,
    required this.extent,
    required this.onDelta,
    this.onDragStateChanged,
  });

  final bool horizontal;
  final double extent;
  final ValueChanged<double> onDelta;
  final ValueChanged<bool>? onDragStateChanged;

  @override
  State<_ResizeHandle> createState() => _ResizeHandleState();
}

class _ResizeHandleState extends State<_ResizeHandle> {
  bool _hovered = false;
  bool _dragging = false;

  void _setDragging(bool next) {
    if (_dragging == next) return;
    setState(() => _dragging = next);
    widget.onDragStateChanged?.call(next);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final active = _hovered || _dragging;
    return MouseRegion(
      cursor: widget.horizontal
          ? SystemMouseCursors.resizeColumn
          : SystemMouseCursors.resizeRow,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (_) => _setDragging(true),
        onPanEnd: (_) => _setDragging(false),
        onPanCancel: () => _setDragging(false),
        onPanUpdate: (details) {
          widget.onDelta(
            widget.horizontal ? details.delta.dx : details.delta.dy,
          );
        },
        child: AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          width: widget.horizontal ? widget.extent : null,
          height: widget.horizontal ? null : widget.extent,
          color: _dragging
              ? c.accentPrimary
              : (_hovered ? c.accentPrimaryRing : c.border),
          alignment: Alignment.center,
          child: AnimatedOpacity(
            duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
            opacity: active ? 1.0 : 0.0,
            child: Container(
              width: widget.horizontal ? 1.5 : 22,
              height: widget.horizontal ? 22 : 1.5,
              decoration: BoxDecoration(
                color: c.accentPrimaryHover,
                borderRadius: BorderRadius.circular(1),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SplitDropPreview extends StatelessWidget {
  const _SplitDropPreview({required this.side, required this.label});

  final WorkspaceSplitSide side;
  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final icon = switch (side) {
      WorkspaceSplitSide.left => LucideIcons.arrowLeft,
      WorkspaceSplitSide.right => LucideIcons.arrowRight,
      WorkspaceSplitSide.top => LucideIcons.arrowUp,
      WorkspaceSplitSide.bottom => LucideIcons.arrowDown,
    };
    return IgnorePointer(
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: 1),
        duration: OrbitMotion.durationOf(
          context,
          const Duration(milliseconds: 150),
        ),
        builder: (_, opacity, child) => Opacity(opacity: opacity, child: child),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: c.accentPrimary.withValues(alpha: 0.16),
            border: Border.all(color: c.accentPrimary, width: 1.5),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: c.surface1,
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: c.accentPrimaryRing),
                boxShadow: const [
                  BoxShadow(color: Colors.black54, blurRadius: 12),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, color: c.accentPrimary, size: 15),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
