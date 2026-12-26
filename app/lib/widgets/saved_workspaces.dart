import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../state/workbench_controller.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

class WorkspaceButton extends StatelessWidget {
  const WorkspaceButton({
    super.key,
    required this.controller,
    this.compact = false,
  });

  final WorkbenchController controller;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (!controller.canSaveWorkspace && controller.workspaces.isEmpty) {
      return const SizedBox.shrink();
    }
    final size = compact ? 48.0 : 32.0;
    return IconButton(
      tooltip: controller.strings.t('workspace.manage'),
      icon: Icon(LucideIcons.layoutGrid, size: compact ? 20 : 16),
      color: context.orbit.accentPrimary,
      constraints: BoxConstraints.tightFor(width: size, height: size),
      onPressed: () => _manage(context, controller, compact),
    );
  }
}

Future<void> _manage(
  BuildContext context,
  WorkbenchController controller,
  bool compact,
) async {
  final layout = await showDialog<SavedWorkspace>(
    context: context,
    builder: (_) => _WorkspaceDialog(controller: controller),
  );
  if (layout != null && context.mounted) {
    await controller.restoreWorkspace(layout, compact: compact);
  }
}

class _WorkspaceDialog extends StatefulWidget {
  const _WorkspaceDialog({required this.controller});
  final WorkbenchController controller;

  @override
  State<_WorkspaceDialog> createState() => _WorkspaceDialogState();
}

class _WorkspaceDialogState extends State<_WorkspaceDialog> {
  String name = '';

  void _save() {
    final controller = widget.controller;
    if (controller.saveWorkspace(name)) {
      Navigator.pop(context);
      controller.showNotice(controller.strings.t('workspace.saved'));
    }
  }

  Future<void> _delete(SavedWorkspace item) async {
    final controller = widget.controller;
    final s = controller.strings;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => OrbitDialogShell(
        icon: LucideIcons.trash2,
        danger: true,
        title: s.t('workspace.delete'),
        body: Text(item.name),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(s.t('common.cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(s.t('common.delete')),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true && controller.deleteWorkspace(item)) {
      if (controller.workspaces.isEmpty && !controller.canSaveWorkspace) {
        Navigator.pop(context);
      } else {
        setState(() {});
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final s = controller.strings;
    final replace = controller.workspaces.any((item) => item.name == name);
    return OrbitDialogShell(
      icon: LucideIcons.layoutGrid,
      title: s.t('workspace.manage'),
      onClose: () => Navigator.pop(context),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (controller.canSaveWorkspace)
            TextField(
              autofocus: controller.workspaces.isEmpty,
              maxLength: 60,
              decoration: InputDecoration(
                labelText: s.t('workspace.name'),
                counterText: '',
              ),
              onChanged: (value) => setState(() => name = value.trim()),
              onSubmitted: (_) {
                if (name.isNotEmpty && !replace) _save();
              },
            ),
          for (final item in controller.workspaces)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Row(
                children: [
                  Expanded(
                    child: _WorkspaceCard(
                      controller: controller,
                      item: item,
                      onOpen: () => Navigator.pop(context, item),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(LucideIcons.trash2, size: 16),
                    tooltip: s.t('common.delete'),
                    onPressed: () => _delete(item),
                  ),
                ],
              ),
            ),
        ],
      ),
      actions: [
        if (controller.canSaveWorkspace)
          ElevatedButton(
            onPressed: name.isEmpty ? null : _save,
            child: Text(s.t(replace ? 'workspace.replace' : 'workspace.save')),
          )
        else
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(s.t('common.cancel')),
          ),
      ],
    );
  }
}

class WorkspaceCards extends StatelessWidget {
  const WorkspaceCards({
    super.key,
    required this.controller,
    required this.compact,
  });
  final WorkbenchController controller;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final s = controller.strings;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                s.t('workspace.title'),
                style: TextStyle(
                  color: context.orbit.textSecondary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            TextButton(
              onPressed: () => _manage(context, controller, compact),
              child: Text(s.t('workspace.manage')),
            ),
          ],
        ),
        LayoutBuilder(
          builder: (context, constraints) {
            final columns = (constraints.maxWidth / 230).floor().clamp(1, 3);
            return Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                for (final item in controller.workspaces.take(
                  columns == 1 ? 2 : columns,
                ))
                  SizedBox(
                    width:
                        (constraints.maxWidth - 10 * (columns - 1)) / columns,
                    child: _WorkspaceCard(
                      controller: controller,
                      item: item,
                      onOpen: () =>
                          controller.restoreWorkspace(item, compact: compact),
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _WorkspaceCard extends StatelessWidget {
  const _WorkspaceCard({
    required this.controller,
    required this.item,
    required this.onOpen,
  });
  final WorkbenchController controller;
  final SavedWorkspace item;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    final summary = [
      if (item.tabCount > 0)
        s.t('workspace.tabs').replaceAll('{count}', '${item.tabCount}'),
      if (item.sftpCount > 0) '${item.sftpCount} SFTP',
    ].join('  ·  ');
    return Tooltip(
      message: s.t('workspace.open').replaceAll('{name}', item.name),
      child: OrbitPressable(
        onTap: onOpen,
        builder: (context, hovered, _) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: hovered ? c.surface2 : c.surface1,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: hovered ? c.accentPrimary : c.borderControl,
            ),
          ),
          child: Row(
            children: [
              Icon(LucideIcons.layoutGrid, size: 18, color: c.accentSecondary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      summary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: c.textMuted),
                    ),
                  ],
                ),
              ),
              Icon(
                LucideIcons.chevronRight,
                size: 16,
                color: hovered ? c.accentPrimary : c.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
