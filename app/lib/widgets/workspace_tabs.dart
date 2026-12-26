import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:window_manager/window_manager.dart';

import '../theme/flutter_material.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import 'orbit_ui.dart';
import 'saved_workspaces.dart';
import 'ssh_connecting_3d.dart';
import 'workspace_drag.dart';

typedef _TabDropSpot = ({WorkspaceTabState? tab, bool after});

class WorkspaceTabStrip extends StatefulWidget {
  const WorkspaceTabStrip({
    super.key,
    required this.controller,
    required this.drag,
    this.compact = false,
  });

  final WorkbenchController controller;
  final WorkspaceDrag drag;
  final bool compact;

  @override
  State<WorkspaceTabStrip> createState() => _WorkspaceTabStripState();
}

class _WorkspaceTabStripState extends State<WorkspaceTabStrip>
    with TickerProviderStateMixin {
  final _listKey = GlobalKey();
  final _tabKeys = <WorkspaceTabState, GlobalKey>{};
  final _scrollController = ScrollController();
  late final Ticker _scrollTicker;
  late final AnimationController _indicator;
  String? _selectedId;
  int _selectedIndex = -1;
  Duration _lastScrollTick = Duration.zero;
  Offset? _dragPosition;
  _TabDropSpot? _dropSpot;
  bool _hasLeftOverflow = false;
  bool _hasRightOverflow = false;
  bool _fadeSyncScheduled = false;

  @override
  void initState() {
    super.initState();
    _scrollTicker = createTicker(_tickScroll);
    _indicator = AnimationController.unbounded(vsync: this);
    _scrollController.addListener(_scheduleSyncFade);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncScrollFade());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncIndicator();
  }

  @override
  void didUpdateWidget(covariant WorkspaceTabStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncIndicator();
    _scheduleSyncFade();
  }

  void _syncScrollFade() {
    if (!mounted) return;
    var left = false;
    var right = false;
    if (_scrollController.hasClients) {
      final pos = _scrollController.position;
      if (pos.hasContentDimensions && pos.maxScrollExtent > 0.5) {
        left = pos.pixels > pos.minScrollExtent + 0.5;
        right = pos.pixels < pos.maxScrollExtent - 0.5;
      }
    }
    if (left != _hasLeftOverflow || right != _hasRightOverflow) {
      setState(() {
        _hasLeftOverflow = left;
        _hasRightOverflow = right;
      });
    }
  }

  void _scheduleSyncFade() {
    if (!mounted) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.idle ||
        phase == SchedulerPhase.transientCallbacks ||
        phase == SchedulerPhase.postFrameCallbacks) {
      _syncScrollFade();
      return;
    }
    if (_fadeSyncScheduled) return;
    _fadeSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _fadeSyncScheduled = false;
      _syncScrollFade();
    });
  }

  void _syncIndicator() {
    final controller = widget.controller;
    final id = controller.page == OrbitPage.workspace
        ? controller.activeTabId
        : null;
    final index = id == null
        ? -1
        : controller.tabs.indexWhere((tab) => tab.tabId == id);
    final snap = OrbitMotion.reduced(context) || widget.drag.active != null;
    if (!snap && index == _selectedIndex && id == _selectedId) return;
    if (!snap && index >= 0 && _selectedIndex >= 0 && id != _selectedId) {
      _indicator.animateTo(
        index.toDouble(),
        duration: OrbitMotion.page,
        curve: OrbitMotion.travel,
      );
    } else {
      _indicator.value = index.toDouble();
    }
    _selectedId = id;
    _selectedIndex = index;
  }

  @override
  void dispose() {
    _scrollController.removeListener(_scheduleSyncFade);
    _indicator.dispose();
    _scrollTicker.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  RenderBox? _boxFor(GlobalKey? key) {
    final box = key?.currentContext?.findRenderObject();
    return box is RenderBox && box.attached && box.hasSize ? box : null;
  }

  _TabDropSpot _spotAt(Offset position) {
    final listBox = _boxFor(_listKey);
    if (listBox != null &&
        (Offset.zero & listBox.size).contains(
          listBox.globalToLocal(position),
        )) {
      for (final tab in widget.controller.tabs) {
        final box = _boxFor(_tabKeys[tab]);
        if (box == null) continue;
        final local = box.globalToLocal(position);
        if ((Offset.zero & box.size).contains(local)) {
          return (tab: tab, after: local.dx >= box.size.width / 2);
        }
      }
    }
    return (tab: null, after: true);
  }

  void _updateDropSpot(TerminalDragData data, Offset position) {
    final spot = _spotAt(position);
    final target = spot.tab;
    widget.drag.hoverTab(target?.tabId);
    final valid = data.paneId == null
        ? data.tabId != target?.tabId
        : target == null
        ? widget.controller.canDetachPane(data)
        : target.tabId != data.tabId &&
              widget.drag.canSplit(data, target, WorkspaceSplitSide.right);
    final next = valid ? spot : null;
    if (next != _dropSpot) setState(() => _dropSpot = next);
  }

  void _onMove(DragTargetDetails<TerminalDragData> details) {
    if (widget.drag.active != details.data) return;
    _dragPosition = details.offset;
    _updateDropSpot(details.data, details.offset);
    if (!_scrollTicker.isActive && _scrollDirection(details.offset) != 0) {
      _lastScrollTick = Duration.zero;
      _scrollTicker.start();
    }
  }

  int _scrollDirection(Offset position) {
    if (!_scrollController.hasClients) return 0;
    final listBox = _boxFor(_listKey);
    if (listBox == null) return 0;
    final local = listBox.globalToLocal(position);
    if (!(Offset.zero & listBox.size).contains(local)) return 0;
    if (local.dx < 28) return -1;
    if (local.dx > listBox.size.width - 28) return 1;
    return 0;
  }

  bool _scrollBy(double delta) {
    final position = _scrollController.position;
    if (!position.hasContentDimensions) return false;
    final next = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (next == position.pixels) return false;
    _scrollController.jumpTo(next);
    return true;
  }

  void _tickScroll(Duration elapsed) {
    final pointer = _dragPosition;
    final data = widget.drag.active;
    final direction = pointer == null ? 0 : _scrollDirection(pointer);
    if (data == null || pointer == null || direction == 0) {
      _scrollTicker.stop();
      return;
    }
    final frame = elapsed - _lastScrollTick;
    _lastScrollTick = elapsed;
    if (frame == Duration.zero) return;
    if (!_scrollBy(
      direction * 420 * frame.inMicroseconds / Duration.microsecondsPerSecond,
    )) {
      _scrollTicker.stop();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.drag.active == data && _dragPosition == pointer) {
        _updateDropSpot(data, pointer);
      }
    });
  }

  void _clearDropSpot() {
    _dragPosition = null;
    _scrollTicker.stop();
    widget.drag.hoverTab(null);
    if (_dropSpot != null) setState(() => _dropSpot = null);
  }

  void _onDrop(DragTargetDetails<TerminalDragData> details) {
    _clearDropSpot();
    final data = details.data;
    if (widget.drag.active != data) return;
    final spot = _spotAt(details.offset);
    final target = spot.tab;
    if (data.paneId == null) {
      widget.controller.reorderTab(
        data.tabId,
        targetTabId: target?.tabId,
        after: spot.after,
      );
    } else if (target == null) {
      widget.drag.detach(data);
    } else if (target.tabId != data.tabId) {
      widget.drag.dropIntoSplit(data, target, WorkspaceSplitSide.right);
    }
  }

  Widget _blankArea(
    BuildContext context, {
    required bool highlighted,
    required bool detachable,
  }) {
    final c = context.orbit;
    final detachLabel = widget.controller.strings.t('terminal.detachDrop');
    final area = AnimatedContainer(
      duration: OrbitMotion.durationOf(
        context,
        const Duration(milliseconds: 120),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 6),
      height: double.infinity,
      alignment: widget.compact ? Alignment.center : Alignment.centerLeft,
      decoration: BoxDecoration(
        color: highlighted ? c.accentPrimarySoft : null,
      ),
      child: detachable
          ? widget.compact
                ? Tooltip(
                    message: detachLabel,
                    child: Icon(
                      LucideIcons.plus,
                      color: c.accentPrimary,
                      size: 18,
                    ),
                  )
                : Text(
                    detachLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.accentPrimary, fontSize: 11),
                  )
          : null,
    );
    if (widget.compact || !isDesktopPlatform) return area;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onDoubleTap: () async {
        if (await windowManager.isMaximized()) {
          await windowManager.unmaximize();
        } else {
          await windowManager.maximize();
        }
      },
      child: DragToMoveArea(
        child: MouseRegion(cursor: SystemMouseCursors.move, child: area),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final controller = widget.controller;
    final tabs = controller.tabs;
    _tabKeys.removeWhere((tab, _) => !tabs.contains(tab));
    return DragTarget<TerminalDragData>(
      onMove: _onMove,
      onLeave: (_) => _clearDropSpot(),
      onAcceptWithDetails: _onDrop,
      builder: (context, _, _) => ListenableBuilder(
        listenable: widget.drag,
        builder: (context, _) {
          final data = widget.drag.active;
          final spot = data == null ? null : _dropSpot;
          final movingPane = data?.paneId != null;
          final detachReady = data != null && controller.canDetachPane(data);
          final minBlankWidth = widget.compact ? 36.0 : 112.0;
          return LayoutBuilder(
            builder: (context, constraints) {
              final maxListWidth = (constraints.maxWidth - minBlankWidth).clamp(
                0.0,
                double.infinity,
              );
              final rightFadeWidth = math.min(
                widget.compact ? 32.0 : 48.0,
                maxListWidth * 0.4,
              );
              final leftFadeWidth = math.min(
                widget.compact ? 20.0 : 28.0,
                maxListWidth * 0.25,
              );
              return Row(
                children: [
                  if (tabs.isNotEmpty)
                    ConstrainedBox(
                      key: _listKey,
                      constraints: BoxConstraints(maxWidth: maxListWidth),
                      child: Listener(
                        onPointerSignal: (event) {
                          if (event is PointerScrollEvent &&
                              event.scrollDelta.dx == 0 &&
                              _scrollController.hasClients) {
                            GestureBinding.instance.pointerSignalResolver
                                .register(event, (_) {
                                  _scrollBy(event.scrollDelta.dy);
                                });
                          }
                        },
                        child: NotificationListener<ScrollMetricsNotification>(
                          onNotification: (_) {
                            _scheduleSyncFade();
                            return false;
                          },
                          child: Stack(
                            fit: StackFit.passthrough,
                            children: [
                              ListView.builder(
                                controller: _scrollController,
                                scrollDirection: Axis.horizontal,
                                shrinkWrap: true,
                                padding: EdgeInsets.symmetric(
                                  vertical: widget.compact ? 6 : 0,
                                ),
                                itemCount: tabs.length,
                                findChildIndexCallback: (key) {
                                  final index = tabs.indexWhere(
                                    (tab) => _tabKeys[tab] == key,
                                  );
                                  return index < 0 ? null : index;
                                },
                                itemBuilder: (context, index) {
                                  final tab = tabs[index];
                                  return Stack(
                                    key: _tabKeys.putIfAbsent(
                                      tab,
                                      GlobalKey.new,
                                    ),
                                    fit: StackFit.passthrough,
                                    children: [
                                      _TabChip(
                                        tab: tab,
                                        controller: controller,
                                        drag: widget.drag,
                                        compact: widget.compact,
                                      ),
                                      if (_selectedIndex >= 0)
                                        PositionedDirectional(
                                          start: widget.compact ? 4 : 0,
                                          end: widget.compact ? 10 : 0,
                                          top: widget.compact ? null : 0,
                                          bottom: widget.compact ? 0 : null,
                                          height: 2,
                                          child: IgnorePointer(
                                            child: ClipRect(
                                              child: AnimatedBuilder(
                                                animation: _indicator,
                                                child: ColoredBox(
                                                  color: c.accentPrimary,
                                                ),
                                                builder: (context, child) =>
                                                    FractionalTranslation(
                                                      translation: Offset(
                                                        (_indicator.value -
                                                                index) *
                                                            (Directionality.of(
                                                                      context,
                                                                    ) ==
                                                                    TextDirection
                                                                        .rtl
                                                                ? -1
                                                                : 1),
                                                        0,
                                                      ),
                                                      child: child,
                                                    ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      if (spot != null && spot.tab == tab)
                                        Positioned(
                                          left: movingPane || !spot.after
                                              ? 0
                                              : null,
                                          right: movingPane || spot.after
                                              ? 0
                                              : null,
                                          top: 0,
                                          bottom: 0,
                                          width: movingPane ? null : 2,
                                          child: IgnorePointer(
                                            child: DecoratedBox(
                                              decoration: BoxDecoration(
                                                color: movingPane
                                                    ? c.accentPrimarySoft
                                                    : c.accentPrimary,
                                                border: movingPane
                                                    ? Border.all(
                                                        color: c.accentPrimary,
                                                      )
                                                    : null,
                                              ),
                                            ),
                                          ),
                                        ),
                                    ],
                                  );
                                },
                              ),
                              if (leftFadeWidth > 0)
                                PositionedDirectional(
                                  start: 0,
                                  top: 0,
                                  bottom: 0,
                                  width: leftFadeWidth,
                                  child: _TabEdgeFade(
                                    key: const ValueKey(
                                      'workspace-tab-fade-left',
                                    ),
                                    visible: _hasLeftOverflow,
                                    trailing: false,
                                  ),
                                ),
                              if (rightFadeWidth > 0)
                                PositionedDirectional(
                                  end: 0,
                                  top: 0,
                                  bottom: 0,
                                  width: rightFadeWidth,
                                  child: _TabEdgeFade(
                                    key: const ValueKey(
                                      'workspace-tab-fade-right',
                                    ),
                                    visible: _hasRightOverflow,
                                    trailing: true,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  Expanded(
                    child: widget.compact && data == null && tabs.isNotEmpty
                        ? Align(
                            alignment: Alignment.centerRight,
                            child: WorkspaceButton(controller: controller, compact: true),
                          )
                        : _blankArea(
                            context,
                            highlighted: spot != null && spot.tab == null,
                            detachable: detachReady,
                          ),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

class _TabChip extends StatefulWidget {
  const _TabChip({
    required this.tab,
    required this.controller,
    required this.drag,
    required this.compact,
  });

  final WorkspaceTabState tab;
  final WorkbenchController controller;
  final WorkspaceDrag drag;
  final bool compact;

  @override
  State<_TabChip> createState() => _TabChipState();
}

class _TabChipState extends State<_TabChip> {
  bool _hovered = false;
  bool _pressed = false;
  bool _closeHovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final tab = widget.tab;
    final controller = widget.controller;
    final compact = widget.compact;
    final active =
        controller.page == OrbitPage.workspace &&
        controller.activeTabId == tab.tabId;
    final connectingPanes = tab.panes.where(
      (p) => p.state == 'connecting' || p.state == 'authenticating',
    );
    final tabConnecting = connectingPanes.isNotEmpty;
    final tabAuthenticating = connectingPanes.any(
      (p) => p.state == 'authenticating',
    );
    final dotColor = switch (tab.panes.first.state) {
      'running' => c.accentSecondary,
      'error' => c.error,
      'exited' => c.textMuted,
      _ => c.warning,
    };
    final label = tab.panes.length > 1
        ? '${tab.title} (${tab.panes.length})'
        : tab.title;
    final background = _hovered
        ? c.surface2.withValues(alpha: 0.78)
        : c.surfaceTab;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
        _closeHovered = false;
      }),
      child: Listener(
        onPointerDown: (_) {
          if (!_closeHovered) setState(() => _pressed = true);
        },
        onPointerUp: (_) {
          if (_pressed) setState(() => _pressed = false);
        },
        onPointerCancel: (_) {
          if (_pressed) setState(() => _pressed = false);
        },
        child: AnimatedScale(
          scale:
              _pressed &&
                  widget.drag.active == null &&
                  !OrbitMotion.reduced(context)
              ? 0.99
              : 1.0,
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          child: AnimatedContainer(
            duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
            curve: OrbitMotion.out,
            margin: compact ? const EdgeInsets.only(right: 6) : null,
            constraints: BoxConstraints(maxWidth: compact ? 132 : 210),
            decoration: BoxDecoration(
              color: active
                  ? (compact ? c.accentPrimarySoft : c.surface1)
                  : background,
              borderRadius: compact ? BorderRadius.circular(5) : null,
              border: compact
                  ? Border.all(
                      color: active
                          ? c.accentPrimaryRing
                          : (_hovered ? c.borderControl : c.borderSubtle),
                    )
                  : Border(
                      right: BorderSide(color: c.borderSubtle),
                      top: BorderSide(
                        color: _hovered && !active
                            ? c.accentPrimary.withValues(alpha: 0.25)
                            : Colors.transparent,
                        width: 2,
                      ),
                    ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: WorkspaceDragSource(
                    drag: widget.drag,
                    data: (tabId: tab.tabId, paneId: null),
                    title: label,
                    child: Tooltip(
                      message: controller.strings.t('terminal.tabDragHint'),
                      triggerMode: TooltipTriggerMode.manual,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () {
                          OrbitMotion.triggerHaptic(OrbitHaptic.selection);
                          controller.activateTab(tab.tabId);
                        },
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            minWidth: compact ? 40 : 83,
                            minHeight: double.infinity,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.only(left: 10, right: 6),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (tabConnecting)
                                  OrbitMini3dIndicator(
                                    size: 12,
                                    authenticating: tabAuthenticating,
                                  )
                                else
                                  AnimatedContainer(
                                    duration: OrbitMotion.durationOf(
                                      context,
                                      OrbitMotion.normal,
                                    ),
                                    curve: OrbitMotion.out,
                                    width: 7,
                                    height: 7,
                                    decoration: BoxDecoration(
                                      color: dotColor,
                                      shape: BoxShape.circle,
                                      boxShadow:
                                          tab.panes.first.state == 'running' &&
                                              active
                                          ? [
                                              BoxShadow(
                                                color: c.accentSecondary
                                                    .withValues(alpha: 0.55),
                                                blurRadius: 6,
                                              ),
                                            ]
                                          : const [],
                                    ),
                                  ),
                                const SizedBox(width: 7),
                                Flexible(
                                  child: AnimatedDefaultTextStyle(
                                    duration: OrbitMotion.durationOf(
                                      context,
                                      OrbitMotion.fast,
                                    ),
                                    curve: OrbitMotion.out,
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodySmall!
                                        .copyWith(
                                          color: active
                                              ? c.textPrimary
                                              : (_hovered
                                                    ? c.textPrimary
                                                    : c.textSecondary),
                                          fontWeight: FontWeight.w500,
                                        ),
                                    child: Text(
                                      label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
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
                ),
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: MouseRegion(
                    onEnter: (_) => setState(() => _closeHovered = true),
                    onExit: (_) => setState(() => _closeHovered = false),
                    child: OrbitPressable(
                      pressScale: 0.86,
                      haptic: OrbitHaptic.selection,
                      onTap: () => controller.closeTab(tab.tabId),
                      builder: (context, hovered, press) => AnimatedContainer(
                        duration: OrbitMotion.durationOf(
                          context,
                          OrbitMotion.fast,
                        ),
                        padding: const EdgeInsets.all(3),
                        decoration: BoxDecoration(
                          color: (_closeHovered || hovered || press > 0.1)
                              ? c.sealSoft
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Icon(
                          LucideIcons.x,
                          size: 12,
                          color: (_closeHovered || hovered)
                              ? c.error
                              : c.textMuted,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TabEdgeFade extends StatelessWidget {
  const _TabEdgeFade({
    super.key,
    required this.visible,
    required this.trailing,
  });

  final bool visible;
  final bool trailing;

  @override
  Widget build(BuildContext context) {
    final chrome = context.orbit.surfaceChrome;
    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: visible ? 1.0 : 0.0,
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: trailing
                  ? AlignmentDirectional.centerStart
                  : AlignmentDirectional.centerEnd,
              end: trailing
                  ? AlignmentDirectional.centerEnd
                  : AlignmentDirectional.centerStart,
              stops: const [0.0, 0.28, 0.60, 0.85, 1.0],
              colors: [
                chrome.withValues(alpha: 0.0),
                chrome.withValues(alpha: 0.24),
                chrome.withValues(alpha: 0.68),
                chrome.withValues(alpha: 0.94),
                chrome,
              ],
            ),
          ),
        ),
      ),
    );
  }
}
