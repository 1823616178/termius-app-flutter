import 'dart:async';

import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';
import 'ssh_config_import_dialog.dart';

/// Prompts the user to fill `{{variable:default}}` placeholders before running a snippet.
/// Returns `null` if cancelled, or the rendered command string if confirmed.
Future<String?> promptSnippetVariablesDialog(
  BuildContext context,
  SnippetModel snippet,
) async {
  final vars = snippet.variables;
  if (vars.isEmpty) return snippet.command;
  final ctrls = {
    for (final v in vars) v.name: TextEditingController(text: v.defaultValue),
  };
  try {
    final submitted = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final c = ctx.orbit;
        return OrbitDialogShell(
          icon: LucideIcons.braces,
          title: '填写片段变量 · ${snippet.name}',
          subtitle: snippet.description.isNotEmpty
              ? snippet.description
              : '填入参数值后将生成最终命令',
          maxWidth: 460,
          onClose: () => Navigator.of(ctx).pop(false),
          body: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < vars.length; i++) ...[
                OrbitDialogField(
                  label: vars[i].name,
                  controller: ctrls[vars[i].name]!,
                  hint: vars[i].defaultValue.isNotEmpty
                      ? '默认：${vars[i].defaultValue}'
                      : '输入 ${vars[i].name}',
                  prefixIcon: LucideIcons.code2,
                  autofocus: i == 0,
                  onSubmitted: (_) {
                    if (i == vars.length - 1) Navigator.of(ctx).pop(true);
                  },
                ),
                if (i < vars.length - 1) const SizedBox(height: 10),
              ],
              const SizedBox(height: 10),
              ListenableBuilder(
                listenable: Listenable.merge(ctrls.values),
                builder: (_, _) {
                  final preview = renderSnippetCommand(snippet.command, {
                    for (final e in ctrls.entries) e.key: e.value.text,
                  });
                  return Container(
                    padding: const EdgeInsets.all(9),
                    decoration: BoxDecoration(
                      color: c.surface2,
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(color: c.borderSubtle),
                    ),
                    child: Text(
                      preview,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.accentSecondary,
                        fontSize: 11.5,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
          actions: [
            OutlinedButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            ElevatedButton.icon(
              onPressed: () => Navigator.of(ctx).pop(true),
              icon: Icon(
                snippet.autoExecute
                    ? LucideIcons.play
                    : LucideIcons.cornerDownLeft,
                size: 13,
              ),
              label: Text(snippet.autoExecute ? '执行命令' : '填入终端'),
            ),
          ],
        );
      },
    );
    if (submitted != true) return null;
    return renderSnippetCommand(snippet.command, {
      for (final e in ctrls.entries) e.key: e.value.text,
    });
  } finally {
    for (final c in ctrls.values) {
      c.dispose();
    }
  }
}

Future<bool> openSnippetEditorDialog(
  BuildContext context, {
  required WorkbenchController controller,
  SnippetModel? initial,
}) async {
  final nameCtrl = TextEditingController(text: initial?.name ?? '');
  final groupCtrl = TextEditingController(text: initial?.group ?? '');
  final cmdCtrl = TextEditingController(text: initial?.command ?? '');
  final descCtrl = TextEditingController(text: initial?.description ?? '');
  var autoExec = initial?.autoExecute ?? false;
  var favorite = initial?.favorite ?? false;
  String? err;

  try {
    final res = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final c = ctx.orbit;
          final detectedVars = extractSnippetVariables(cmdCtrl.text);
          return OrbitDialogShell(
            icon: LucideIcons.code2,
            title: initial == null ? '新建命令片段' : '编辑命令片段',
            subtitle: '支持 {{变量名}} 或 {{变量名:默认值}} 模板占位符',
            maxWidth: 500,
            onClose: () => Navigator.of(ctx).pop(false),
            body: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: OrbitDialogField(
                        label: '片段名称',
                        controller: nameCtrl,
                        hint: '例如：查看 Nginx 错误日志',
                        prefixIcon: LucideIcons.tag,
                        autofocus: true,
                        required: true,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: OrbitDialogField(
                        label: '分组（可选）',
                        controller: groupCtrl,
                        hint: '例如：Docker / 排障',
                        prefixIcon: LucideIcons.folder,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '命令模板 *',
                  style: TextStyle(color: c.textSecondary, fontSize: 12),
                ),
                const SizedBox(height: 6),
                OrbitFocusRing(
                  child: TextField(
                    controller: cmdCtrl,
                    maxLines: 4,
                    onChanged: (_) => setDialogState(() {}),
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 12,
                      fontFamily: 'JetBrains Mono',
                    ),
                    decoration: const InputDecoration(
                      hintText:
                          'journalctl -u {{service:nginx}} -n {{lines:100}} -f',
                    ),
                  ),
                ),
                if (detectedVars.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 5,
                    runSpacing: 4,
                    children: [
                      Text(
                        '检测到变量：',
                        style: TextStyle(color: c.textMuted, fontSize: 11),
                      ),
                      for (final v in detectedVars)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: c.accentSecondarySoft,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            v.defaultValue.isNotEmpty
                                ? '${v.name}=${v.defaultValue}'
                                : v.name,
                            style: TextStyle(
                              color: c.accentSecondary,
                              fontSize: 10.5,
                              fontFamily: 'JetBrains Mono',
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 10),
                OrbitDialogField(
                  label: '说明备注（可选）',
                  controller: descCtrl,
                  prefixIcon: LucideIcons.fileText,
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Checkbox(
                      value: autoExec,
                      onChanged: (v) =>
                          setDialogState(() => autoExec = v ?? false),
                    ),
                    Text(
                      '发送后自动回车执行',
                      style: TextStyle(color: c.textSecondary, fontSize: 12),
                    ),
                    const SizedBox(width: 16),
                    Checkbox(
                      value: favorite,
                      onChanged: (v) =>
                          setDialogState(() => favorite = v ?? false),
                    ),
                    Text(
                      '收藏置顶',
                      style: TextStyle(color: c.textSecondary, fontSize: 12),
                    ),
                  ],
                ),
                if (err != null) ...[
                  const SizedBox(height: 6),
                  Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                ],
              ],
            ),
            actions: [
              OutlinedButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('取消'),
              ),
              ElevatedButton(
                onPressed: () async {
                  if (nameCtrl.text.trim().isEmpty) {
                    setDialogState(() => err = '请输入片段名称');
                    return;
                  }
                  if (cmdCtrl.text.trim().isEmpty) {
                    setDialogState(() => err = '请输入命令内容');
                    return;
                  }
                  try {
                    await controller.saveSnippet(
                      id: initial?.id,
                      name: nameCtrl.text.trim(),
                      group: groupCtrl.text.trim(),
                      command: cmdCtrl.text,
                      description: descCtrl.text.trim(),
                      autoExecute: autoExec,
                      favorite: favorite,
                    );
                    if (ctx.mounted) Navigator.of(ctx).pop(true);
                  } catch (e) {
                    setDialogState(
                      () => err = e.toString().replaceFirst('Exception: ', ''),
                    );
                  }
                },
                child: const Text('保存片段'),
              ),
            ],
          );
        },
      ),
    );
    return res == true;
  } finally {
    nameCtrl.dispose();
    groupCtrl.dispose();
    cmdCtrl.dispose();
    descCtrl.dispose();
  }
}

class _PaletteEntry {
  const _PaletteEntry({
    required this.category,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.onRun,
    this.badge,
    this.accent = false,
  });

  final String category;
  final String title;
  final String subtitle;
  final IconData icon;
  final String? badge;
  final bool accent;
  final FutureOr<void> Function(BuildContext context) onRun;
}

Future<void> openCommandPaletteDialog(
  BuildContext context, {
  required WorkbenchController controller,
  VoidCallback? onNewHost,
}) async {
  await showDialog<void>(
    context: context,
    barrierColor: Colors.black54,
    builder: (ctx) =>
        _CommandPaletteDialog(controller: controller, onNewHost: onNewHost),
  );
}

class _CommandPaletteDialog extends StatefulWidget {
  const _CommandPaletteDialog({required this.controller, this.onNewHost});

  final WorkbenchController controller;
  final VoidCallback? onNewHost;

  @override
  State<_CommandPaletteDialog> createState() => _CommandPaletteDialogState();
}

class _CommandPaletteDialogState extends State<_CommandPaletteDialog> {
  final _searchCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  String _query = '';
  int _selectedIdx = 0;

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() {
      final next = _searchCtrl.text.trim();
      if (next != _query) {
        setState(() {
          _query = next;
          _selectedIdx = 0;
        });
      }
    });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  List<_PaletteEntry> _buildEntries() {
    final ctrl = widget.controller;
    final activePane = ctrl.focusedPane;
    final hasRunningSsh =
        activePane != null &&
        !activePane.isLocal &&
        activePane.state == 'running';
    final hasRunningAny = activePane != null && activePane.state == 'running';
    final canUseTmux = hasRunningAny && !activePane.isLocalAgent;

    final list = <_PaletteEntry>[
      // 1. Quick Actions
      if (hasRunningSsh) ...[
        _PaletteEntry(
          category: '快捷操作',
          title: '打开 / 切换服务器性能监控',
          subtitle: 'CPU、内存、硬盘、Inode、进程、端口、Docker/systemd',
          icon: LucideIcons.activity,
          badge: '监控',
          accent: true,
          onRun: (_) => ctrl.toggleMonitorDrawer(pane: activePane),
        ),
        _PaletteEntry(
          category: '快捷操作',
          title: '打开 / 切换 SFTP 文件抽屉',
          subtitle: '复用当前 SSH 连接管理远端文件',
          icon: LucideIcons.folderOpen,
          badge: 'SFTP',
          onRun: (_) => ctrl.toggleSftpDrawer(pane: activePane),
        ),
        _PaletteEntry(
          category: '快捷操作',
          title: '打开 / 切换 SSH 隧道转发',
          subtitle: '本地 (-L) / 远程 (-R) / 动态 SOCKS5 (-D)',
          icon: LucideIcons.waypoints,
          badge: '隧道',
          onRun: (_) => ctrl.toggleTunnelDrawer(pane: activePane),
        ),
      ],
      if (canUseTmux)
        _PaletteEntry(
          category: '快捷操作',
          title: '打开 / 切换 tmux 会话列表',
          subtitle: '查看 tmux ls 会话并点击进入',
          icon: LucideIcons.layers,
          badge: 'TMUX',
          accent: true,
          onRun: (_) => ctrl.toggleTmuxDrawer(pane: activePane),
        ),
      if (hasRunningAny) ...[
        _PaletteEntry(
          category: '快捷操作',
          title: ctrl.broadcastEnabled ? '关闭多窗格广播输入' : '开启多窗格广播输入',
          subtitle: '将键盘输入实时同步发送到多个活动终端',
          icon: LucideIcons.radio,
          badge: ctrl.broadcastEnabled ? '已开启' : '广播',
          onRun: (_) => ctrl.toggleBroadcastMode(triggerPane: activePane),
        ),
      ],
      _PaletteEntry(
        category: '快捷操作',
        title: '新建本地终端',
        subtitle: ctrl.defaultLocalShell?.name ?? '自动检测本机默认 Shell',
        icon: LucideIcons.terminal,
        badge: 'Ctrl+Shift+T',
        onRun: (_) => ctrl.openDefaultLocalTerminal(),
      ),
      if (widget.onNewHost != null)
        _PaletteEntry(
          category: '快捷操作',
          title: '新建 SSH 主机',
          subtitle: '支持密码、私钥库、OpenSSH Agent、跳板机与代理',
          icon: LucideIcons.plus,
          onRun: (_) => widget.onNewHost!(),
        ),
      _PaletteEntry(
        category: '快捷操作',
        title: '导入 ~/.ssh/config 主机',
        subtitle: '扫描并导入本机 OpenSSH 主机、私钥与 ProxyJump',
        icon: LucideIcons.fileCode2,
        onRun: (ctx) {
          unawaited(
            showDialog<void>(
              context: ctx,
              builder: (_) => SshConfigImportDialog(controller: ctrl),
            ),
          );
        },
      ),
      _PaletteEntry(
        category: '快捷操作',
        title: '新建个人命令片段 (Snippet)',
        subtitle: '创建带 {{变量}} 占位符的常用命令模板',
        icon: LucideIcons.code2,
        onRun: (ctx) =>
            unawaited(openSnippetEditorDialog(ctx, controller: ctrl)),
      ),

      // 2. Open Tabs
      for (final tab in ctrl.tabs)
        for (final pane in tab.panes)
          _PaletteEntry(
            category: '活动终端',
            title: pane.title,
            subtitle: pane.isLocal
                ? '本地终端 · ${pane.address}'
                : '${formatUserHostPort(pane.username, pane.address, pane.port)} · ${pane.state}',
            icon: pane.isLocal
                ? LucideIcons.squareTerminal
                : LucideIcons.terminal,
            badge: pane.protocolBadge,
            onRun: (_) => ctrl.activateTab(tab.tabId, paneId: pane.paneId),
          ),

      // 3. Cached tmux sessions of active pane
      if (canUseTmux)
        for (final ts
            in ctrl.tmuxResultFor(activePane.sessionId)?.sessions ??
                const <TmuxSessionModel>[])
          _PaletteEntry(
            category: 'tmux 会话',
            title: '进入 tmux: ${ts.name}',
            subtitle:
                '${ts.id} · ${ts.windowsCount} 窗口 · ${ts.isAttached ? '已连接' : '后台'}',
            icon: LucideIcons.layers,
            badge: 'TMUX',
            accent: true,
            onRun: (_) => ctrl.attachTmuxSession(
              activePane,
              ts,
              mode: activePane.isLocal
                  ? TmuxAttachMode.currentPane
                  : TmuxAttachMode.newTab,
            ),
          ),

      // 4. Snippets
      for (final sn in ctrl.snippets)
        _PaletteEntry(
          category: '命令片段',
          title: sn.name,
          subtitle: sn.command.replaceAll('\n', ' '),
          icon: LucideIcons.code2,
          badge: sn.group.isNotEmpty
              ? sn.group
              : (sn.autoExecute ? '自动执行' : '填入'),
          onRun: (ctx) async {
            final rendered = await promptSnippetVariablesDialog(ctx, sn);
            if (rendered == null) return;
            await ctrl.executeSnippetRendered(sn, rendered);
          },
        ),

      // 5. Hosts
      for (final h in ctrl.hosts)
        _PaletteEntry(
          category: 'SSH 主机',
          title: h.name,
          subtitle:
              '${formatUserHostPort(h.username, h.address, h.port)}${h.group.isNotEmpty ? ' · ${h.group}' : ''}',
          icon: h.favorite ? LucideIcons.star : LucideIcons.server,
          badge: 'SSH',
          onRun: (_) => ctrl.openHostTab(h),
        ),
    ];

    if (_query.isEmpty) return list;
    final q = _query.toLowerCase();
    return list.where((e) {
      return e.title.toLowerCase().contains(q) ||
          e.subtitle.toLowerCase().contains(q) ||
          e.category.toLowerCase().contains(q) ||
          (e.badge?.toLowerCase().contains(q) ?? false);
    }).toList();
  }

  void _execute(_PaletteEntry entry) {
    final nav = Navigator.of(context);
    final rootCtx = nav.context;
    nav.pop();
    unawaited(
      Future<void>.microtask(() async {
        if (!rootCtx.mounted) return;
        await entry.onRun(rootCtx);
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final items = _buildEntries();
    final safeIdx = items.isEmpty ? 0 : _selectedIdx.clamp(0, items.length - 1);

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      alignment: const Alignment(0, -0.35),
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620, maxHeight: 520),
        child: Container(
          decoration: BoxDecoration(
            color: c.surface1,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: c.accentPrimaryRing),
            boxShadow: const [
              BoxShadow(
                color: Color(0xC0000000),
                blurRadius: 28,
                offset: Offset(0, 12),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Search input bar
              Container(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                decoration: BoxDecoration(
                  color: c.surfaceChrome,
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(9.5),
                  ),
                  border: Border(bottom: BorderSide(color: c.border)),
                ),
                child: Focus(
                  onKeyEvent: (_, event) {
                    if (event is! KeyDownEvent) return KeyEventResult.ignored;
                    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
                      if (items.isNotEmpty) {
                        setState(
                          () => _selectedIdx = (safeIdx + 1) % items.length,
                        );
                      }
                      return KeyEventResult.handled;
                    }
                    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
                      if (items.isNotEmpty) {
                        setState(
                          () => _selectedIdx =
                              (safeIdx - 1 + items.length) % items.length,
                        );
                      }
                      return KeyEventResult.handled;
                    }
                    if (event.logicalKey == LogicalKeyboardKey.escape) {
                      Navigator.of(context).pop();
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: Row(
                    children: [
                      Icon(
                        LucideIcons.search,
                        size: 16,
                        color: c.accentPrimary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: _searchCtrl,
                          autofocus: true,
                          onSubmitted: (_) {
                            if (items.isNotEmpty) _execute(items[safeIdx]);
                          },
                          style: TextStyle(
                            color: c.textPrimary,
                            fontSize: 13.5,
                          ),
                          decoration: InputDecoration(
                            hintText: '搜索主机、命令片段、tmux 会话或快捷操作...',
                            hintStyle: TextStyle(
                              color: c.textMuted,
                              fontSize: 13,
                            ),
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                            isDense: true,
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: c.surface2,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: c.borderSubtle),
                        ),
                        child: Text(
                          'ESC',
                          style: TextStyle(
                            color: c.textMuted,
                            fontSize: 10,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              // Results
              Flexible(
                child: items.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 34),
                        child: Text(
                          '没有匹配的主机、命令片段或操作',
                          style: TextStyle(color: c.textMuted, fontSize: 12.5),
                        ),
                      )
                    : ListView.builder(
                        controller: _scrollCtrl,
                        shrinkWrap: true,
                        padding: const EdgeInsets.symmetric(
                          vertical: 6,
                          horizontal: 6,
                        ),
                        itemCount: items.length,
                        itemBuilder: (context, idx) {
                          final item = items[idx];
                          final selected = idx == safeIdx;
                          return InkWell(
                            onTap: () => _execute(item),
                            onHover: (h) {
                              if (h && _selectedIdx != idx) {
                                setState(() => _selectedIdx = idx);
                              }
                            },
                            borderRadius: BorderRadius.circular(6),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: selected
                                    ? c.accentPrimarySoft.withValues(
                                        alpha: 0.75,
                                      )
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: selected
                                      ? c.accentPrimaryRing
                                      : Colors.transparent,
                                ),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    item.icon,
                                    size: 15,
                                    color: item.accent || selected
                                        ? c.accentPrimary
                                        : c.textSecondary,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          item.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: c.textPrimary,
                                            fontSize: 12.5,
                                            fontWeight: selected
                                                ? FontWeight.w600
                                                : FontWeight.w500,
                                          ),
                                        ),
                                        Text(
                                          item.subtitle,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: c.textMuted,
                                            fontSize: 11,
                                            fontFamily: 'JetBrains Mono',
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    item.category,
                                    style: TextStyle(
                                      color: c.textMuted,
                                      fontSize: 10,
                                    ),
                                  ),
                                  if (item.badge != null) ...[
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 5,
                                        vertical: 1.5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: c.surface2,
                                        borderRadius: BorderRadius.circular(4),
                                        border: Border.all(
                                          color: c.borderSubtle,
                                        ),
                                      ),
                                      child: Text(
                                        item.badge!,
                                        style: TextStyle(
                                          color: item.accent
                                              ? c.accentSecondary
                                              : c.textSecondary,
                                          fontSize: 9.5,
                                          fontFamily: 'JetBrains Mono',
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          );
                        },
                      ),
              ),

              // Footer hint
              Container(
                height: 28,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: c.surfaceChrome,
                  borderRadius: const BorderRadius.vertical(
                    bottom: Radius.circular(9.5),
                  ),
                  border: Border(top: BorderSide(color: c.borderSubtle)),
                ),
                child: Row(
                  children: [
                    Text(
                      '↑↓ 选择 · Enter 执行 · Esc 关闭',
                      style: TextStyle(color: c.textMuted, fontSize: 10.5),
                    ),
                    const Spacer(),
                    Text(
                      '${items.length} 项',
                      style: TextStyle(
                        color: c.textMuted,
                        fontSize: 10.5,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
