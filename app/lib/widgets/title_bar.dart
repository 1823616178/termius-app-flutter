import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:window_manager/window_manager.dart';

import '../theme/flutter_material.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import 'local_shell_picker.dart';
import 'orbit_ui.dart';
import 'saved_workspaces.dart';
import 'workspace_drag.dart';
import 'workspace_tabs.dart';

class OrbitTitleBar extends StatelessWidget {
  const OrbitTitleBar({
    super.key,
    required this.controller,
    required this.drag,
    required this.onMinimize,
    required this.onClose,
    this.onOpenCommandPalette,
  });

  final WorkbenchController controller;
  final WorkspaceDrag drag;
  final VoidCallback onMinimize;
  final VoidCallback onClose;
  final VoidCallback? onOpenCommandPalette;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final brand = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                colors: [c.accentPrimaryHover, c.accentPrimary],
              ),
              boxShadow: [BoxShadow(color: c.accentPrimaryRing, blurRadius: 8)],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            controller.strings.t('app.name'),
            style: TextStyle(
              color: c.textPrimary,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.3,
            ),
          ),
        ],
      ),
    );
    return Container(
      height: 36,
      decoration: BoxDecoration(
        color: c.surfaceChrome,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: Row(
        children: [
          // Brand + drag area
          if (isDesktopPlatform)
            DragToMoveArea(
              child: MouseRegion(
                cursor: SystemMouseCursors.move,
                child: brand,
              ),
            )
          else
            brand,
          Expanded(child: WorkspaceTabStrip(controller: controller, drag: drag)),
          WorkspaceButton(controller: controller),
          if (onOpenCommandPalette != null)
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: Tooltip(
                message: '全局命令面板 (Ctrl+Shift+K / Ctrl+Shift+P)',
                child: OrbitPressable(
                  onTap: onOpenCommandPalette,
                  pressScale: 0.94,
                  builder: (context, hovered, _) => Container(
                    height: 24,
                    padding: const EdgeInsets.symmetric(horizontal: 7),
                    decoration: BoxDecoration(
                      color: hovered ? c.surface2 : c.surface1,
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(
                        color: hovered ? c.accentPrimaryRing : c.borderControl,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(LucideIcons.search, size: 12, color: c.accentPrimary),
                        const SizedBox(width: 5),
                        Text(
                          'Ctrl+Shift+K',
                          style: TextStyle(
                            color: hovered ? c.textPrimary : c.textMuted,
                            fontSize: 10.5,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          LocalShellQuickButton(controller: controller),
          // Window controls (desktop only)
          if (isDesktopPlatform) ...[
            _WindowControlBtn(
              icon: LucideIcons.minus,
              tooltip: '最小化',
              onTap: onMinimize,
            ),
            _WindowControlBtn(
              icon: LucideIcons.square,
              tooltip: '最大化 / 还原',
              onTap: () async {
                if (await windowManager.isMaximized()) {
                  await windowManager.unmaximize();
                } else {
                  await windowManager.maximize();
                }
              },
            ),
            _WindowControlBtn(
              icon: LucideIcons.x,
              tooltip: '关闭',
              isClose: true,
              onTap: onClose,
            ),
          ],
        ],
      ),
    );
  }
}

class _WindowControlBtn extends StatefulWidget {
  const _WindowControlBtn({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.isClose = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool isClose;

  @override
  State<_WindowControlBtn> createState() => _WindowControlBtnState();
}

class _WindowControlBtnState extends State<_WindowControlBtn> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
            curve: OrbitMotion.out,
            width: 44,
            height: 36,
            color: _hovered
                ? (widget.isClose ? c.closeHover : c.surface2)
                : Colors.transparent,
            alignment: Alignment.center,
            child: Icon(
              widget.icon,
              size: 14,
              color: _hovered && widget.isClose
                  ? Colors.white
                  : (_hovered ? c.textPrimary : c.textSecondary),
            ),
          ),
        ),
      ),
    );
  }
}
