import 'dart:async';

import '../theme/flutter_material.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';

const workspaceDividerSize = 5.0;

class WorkspaceDrag extends ChangeNotifier {
  WorkspaceDrag(this.controller);

  final WorkbenchController controller;
  BuildContext? workspaceContext;

  // A canceled drag still owns the pointer until Flutter ends the gesture.
  TerminalDragData? _gesture;
  TerminalDragData? _active;
  ({String? tabId, OrbitPage page})? _originalSelection;
  String? _previewedTabId;
  String? _hoveredTabId;
  Timer? _hoverTimer;
  bool _disposed = false;

  TerminalDragData? get active => _active;
  bool get canStart => _gesture == null;

  RenderBox? get workspaceBox {
    final context = workspaceContext;
    if (context == null || !context.mounted) return null;
    final renderObject = context.findRenderObject();
    return renderObject is RenderBox &&
            renderObject.attached &&
            renderObject.hasSize
        ? renderObject
        : null;
  }

  void start(TerminalDragData data) {
    if (_disposed || !canStart) return;
    final tabs = controller.tabs;
    final index = tabs.indexWhere((tab) => tab.tabId == data.tabId);
    if (index < 0) return;
    if (data.paneId != null &&
        !tabs[index].panes.any((pane) => pane.paneId == data.paneId)) {
      return;
    }

    _gesture = _active = data;
    final selected = controller.activeTab?.tabId;
    _originalSelection = (tabId: controller.activeTabId, page: controller.page);
    var preview = selected ?? data.tabId;
    if (data.paneId == null && selected == data.tabId && tabs.length > 1) {
      preview = tabs[index < tabs.length - 1 ? index + 1 : index - 1].tabId;
    }
    if (controller.page != OrbitPage.workspace || preview != selected) {
      _previewTab(preview);
    }
    notifyListeners();
  }

  void hoverTab(String? tabId) {
    if (_hoveredTabId == tabId) return;
    _hoveredTabId = tabId;
    _hoverTimer?.cancel();
    final source = _active;
    if (tabId == null ||
        source == null ||
        source.tabId == tabId ||
        controller.activeTabId == tabId) {
      return;
    }
    _hoverTimer = Timer(const Duration(milliseconds: 420), () {
      if (controller.tabs.any((tab) => tab.tabId == tabId)) _previewTab(tabId);
    });
  }

  void _previewTab(String tabId) {
    _previewedTabId = tabId;
    controller.activateTab(tabId);
  }

  bool canSplit(
    TerminalDragData data,
    WorkspaceTabState target,
    WorkspaceSplitSide side, {
    String? targetPaneId,
  }) {
    if (_active != data ||
        !controller.canMoveTerminalToSplit(
          data,
          target.tabId,
          side,
          targetPaneId: targetPaneId,
        )) {
      return false;
    }
    if (data.tabId == target.tabId && target.splitAxis == side.axis) {
      return true;
    }
    final size = workspaceBox?.size;
    if (size == null) return false;
    final horizontal = side.axis == Axis.horizontal;
    final extent = horizontal ? size.width : size.height;
    final minPaneExtent = horizontal ? 320 : 180;
    return (extent - workspaceDividerSize) / 2 >= minPaneExtent;
  }

  void dropIntoSplit(
    TerminalDragData data,
    WorkspaceTabState target,
    WorkspaceSplitSide side, {
    String? targetPaneId,
  }) {
    if (canSplit(data, target, side, targetPaneId: targetPaneId) &&
        controller.moveTerminalToSplit(
          data,
          target.tabId,
          side,
          targetPaneId: targetPaneId,
        )) {
      _originalSelection = null;
    }
  }

  void detach(TerminalDragData data) {
    if (_active == data && controller.detachPaneToTab(data)) {
      _originalSelection = null;
    }
  }

  void end(TerminalDragData data) {
    if (_disposed || _gesture != data) return;
    _gesture = null;
    if (_active != null) {
      cancel();
    } else {
      notifyListeners();
    }
  }

  void cancel() {
    if (_active == null) return;
    _active = null;
    hoverTab(null);
    final original = _originalSelection;
    final preview = _previewedTabId;
    _originalSelection = null;
    _previewedTabId = null;
    if (original != null &&
        preview != null &&
        controller.page == OrbitPage.workspace &&
        controller.activeTabId == preview) {
      controller.restoreTabSelection(original.tabId, original.page);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    workspaceContext = null;
    _hoverTimer?.cancel();
    super.dispose();
  }
}

class WorkspaceDragSource extends StatelessWidget {
  const WorkspaceDragSource({
    super.key,
    required this.drag,
    required this.data,
    required this.title,
    required this.child,
  });

  final WorkspaceDrag drag;
  final TerminalDragData data;
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final draggable = isMobilePlatform
        ? LongPressDraggable<TerminalDragData>.new
        : Draggable<TerminalDragData>.new;
    return ListenableBuilder(
      listenable: drag,
      child: child,
      builder: (context, child) => draggable(
        key: ValueKey(data),
        data: data,
        maxSimultaneousDrags: drag.canStart ? 1 : 0,
        hitTestBehavior: HitTestBehavior.opaque,
        dragAnchorStrategy: pointerDragAnchorStrategy,
        onDragStarted: () => drag.start(data),
        onDraggableCanceled: (_, _) => drag.end(data),
        onDragCompleted: () => drag.end(data),
        feedback: ListenableBuilder(
          listenable: drag,
          builder: (context, child) =>
              drag.active == data ? child! : const SizedBox.shrink(),
          child: Transform.translate(
            offset: const Offset(12, 12),
            child: Material(
              color: c.surface1,
              elevation: 6,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(6),
                side: BorderSide(color: c.accentPrimaryRing),
              ),
              child: Container(
                constraints: const BoxConstraints(maxWidth: 210),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: c.textPrimary, fontSize: 12),
                ),
              ),
            ),
          ),
        ),
        child: Opacity(opacity: drag.active == data ? 0.45 : 1, child: child),
      ),
    );
  }
}
