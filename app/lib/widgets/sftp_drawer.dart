import 'dart:async';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/clipboard_entry.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import '../utils/sftp_paths.dart';
import 'dialogs.dart';
import 'orbit_ui.dart';
import 'sftp_editor_dialog.dart';
import 'sftp_local_pane.dart';
import 'ssh_connecting_3d.dart';

class SftpDrawer extends StatefulWidget {
  const SftpDrawer({super.key, required this.controller});

  final WorkbenchController controller;

  @override
  State<SftpDrawer> createState() => _SftpDrawerState();
}

class _SftpDrawerState extends State<SftpDrawer> {
  final Set<String> _selected = {};
  String _lastSelectedPath = '';
  final _pathCtrl = TextEditingController();
  final _filterCtrl = TextEditingController();
  final _listFocusNode = FocusNode();
  bool _editingPath = false;
  bool _dragOver = false;
  String _lastContextKey = '';
  final _tapTracker = OrbitTapSerialTracker();
  String? _lastMotionSessionId;
  String _lastMotionPath = '';
  int _pathDirection = 1;

  @override
  void dispose() {
    _pathCtrl.dispose();
    _filterCtrl.dispose();
    _listFocusNode.dispose();
    super.dispose();
  }

  (String?, String) get _location =>
      (widget.controller.activeSftpSessionId, widget.controller.sftpPath);

  Future<void> _pickAndUploadFiles({String? targetDir}) async {
    final location = _location;
    final paths = await pickSftpUploadFiles();
    if (!mounted || _location != location) return;
    if (paths.isEmpty) return;
    await widget.controller.sftpUploadLocalPaths(paths, targetRemoteDir: targetDir);
  }

  Future<void> _pickAndUploadFolder({String? targetDir}) async {
    final location = _location;
    final dir = await pickSftpUploadFolder();
    if (!mounted || _location != location) return;
    if (dir == null || dir.isEmpty) {
      if (isMobilePlatform) {
        widget.controller.showNotice('移动端暂不支持文件夹整传，请使用“上传文件”多选');
      }
      return;
    }
    await widget.controller.sftpUploadLocalPaths([dir], targetRemoteDir: targetDir);
  }

  Future<void> _downloadEntries(List<SftpEntryModel> entries) async {
    final location = _location;
    if (entries.isEmpty) return;
    try {
      final dir = await resolveSftpDownloadDirectory();
      if (!mounted || _location != location) return;
      if (dir == null || dir.isEmpty) return;
      if (isMobilePlatform) {
        widget.controller.showNotice('文件将下载至：$dir');
      }
      await widget.controller.sftpDownloadRemotePaths(
        entries.map((e) => e.path).toList(),
        dir,
      );
    } catch (e) {
      if (mounted && _location == location) widget.controller.showNotice('下载失败：$e');
    }
  }

  Future<void> _openPreview(SftpEntryModel entry, {bool tailMode = false}) async {
    final sftpId = widget.controller.activeSftpSessionId;
    if (sftpId == null) return;
    await openSftpPreviewEditorDialog(
      context,
      controller: widget.controller,
      sftpSessionId: sftpId,
      entry: entry,
      initialTailMode: tailMode,
      onDownload: () async {
        if (mounted && widget.controller.activeSftpSessionId == sftpId) await _downloadEntries([entry]);
      },
    );
  }

  Future<void> _promptMkdir() async {
    final location = _location;
    final name = await promptSftpTextDialog(
      context,
      title: widget.controller.strings.t('sftp.newFolder'),
      hint: '输入目录名',
      confirmLabel: widget.controller.strings.t('common.confirm'),
      icon: LucideIcons.folderPlus,
      subtitle: widget.controller.sftpPath,
      fieldLabel: '目录名称',
    );
    if (!mounted || _location != location) return;
    if (name != null && name.trim().isNotEmpty) {
      try {
        await widget.controller.sftpMkdir(name);
      } catch (e) {
        widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _promptCreateFile() async {
    final location = _location;
    final name = await promptSftpTextDialog(
      context,
      title: widget.controller.strings.t('sftp.newFile'),
      hint: '例如 config.yaml 或 deploy.sh',
      confirmLabel: widget.controller.strings.t('common.confirm'),
      icon: LucideIcons.filePlus,
      subtitle: widget.controller.sftpPath,
      fieldLabel: '文件名称',
    );
    if (!mounted || _location != location) return;
    if (name != null && name.trim().isNotEmpty) {
      try {
        final created = await widget.controller.sftpCreateFile(name);
        if (mounted && _location == location && created != null) {
          await _openPreview(created);
        }
      } catch (e) {
        widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _promptCreateSymlink({String initialTarget = ''}) async {
    final location = _location;
    final res = await promptSftpSymlinkDialog(
      context,
      initialTarget: initialTarget,
      currentDir: widget.controller.sftpPath,
    );
    if (!mounted || _location != location) return;
    if (res != null) {
      try {
        await widget.controller.sftpCreateSymlink(res.linkName, res.targetPath);
      } catch (e) {
        widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _promptRename(SftpEntryModel entry) async {
    final location = _location;
    final nextName = await promptSftpTextDialog(
      context,
      title: widget.controller.strings.t('sftp.rename'),
      hint: '输入新名称',
      initialValue: entry.name,
      confirmLabel: widget.controller.strings.t('common.confirm'),
      icon: LucideIcons.pencil,
      subtitle: entry.path,
      fieldLabel: '新名称',
    );
    if (!mounted || _location != location) return;
    if (nextName != null && nextName.trim().isNotEmpty && nextName.trim() != entry.name) {
      try {
        await widget.controller.sftpRename(entry.path, nextName);
      } catch (e) {
        widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _promptChmod(SftpEntryModel entry) async {
    final location = _location;
    final nextMode = await showDialog<int>(
      context: context,
      animationStyle: OrbitMotion.animationStyleOf(context),
      builder: (_) => ChmodDialog(entry: entry),
    );
    if (!mounted || _location != location) return;
    if (nextMode != null) {
      try {
        await widget.controller.sftpChmod(entry.path, nextMode);
      } catch (e) {
        widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _promptDelete(List<SftpEntryModel> targets) async {
    final location = _location;
    if (targets.isEmpty) return;
    final ok = await confirmSftpDeleteDialog(
      context,
      targets: targets,
      confirmLabel: widget.controller.strings.t('common.delete'),
    );
    if (!mounted || _location != location) return;
    if (ok) {
      try {
        await widget.controller.sftpDelete(targets.map((e) => e.path).toList());
        if (mounted) {
          setState(() {
            _selected.clear();
            _lastSelectedPath = '';
          });
        }
      } catch (e) {
        widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  void _handleRowTap(SftpEntryModel entry, List<SftpEntryModel> entries) {
    _listFocusNode.requestFocus();
    final hw = HardwareKeyboard.instance;
    final shift = hw.isShiftPressed;
    final ctrl = hw.isControlPressed || hw.isMetaPressed;

    setState(() {
      if (shift && _lastSelectedPath.isNotEmpty) {
        final a = entries.indexWhere((e) => e.path == _lastSelectedPath);
        final b = entries.indexWhere((e) => e.path == entry.path);
        if (a >= 0 && b >= 0) {
          if (!ctrl) _selected.clear();
          final s = a < b ? a : b;
          final end = a > b ? a : b;
          for (var i = s; i <= end; i++) {
            _selected.add(entries[i].path);
          }
          return;
        }
      }
      if (ctrl) {
        if (_selected.contains(entry.path)) {
          _selected.remove(entry.path);
        } else {
          _selected.add(entry.path);
        }
      } else {
        _selected
          ..clear()
          ..add(entry.path);
      }
      _lastSelectedPath = entry.path;
    });
  }

  Future<void> _activateEntry(SftpEntryModel entry) async {
    if (entry.isDirLike) {
      await widget.controller.refreshSftp(path: entry.path);
    } else if (shouldOpenInPreviewOnDoubleTap(entry)) {
      await _openPreview(entry);
    } else {
      await _downloadEntries([entry]);
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event, List<SftpEntryModel> entries) {
    if (!node.hasPrimaryFocus || event is! KeyDownEvent) return KeyEventResult.ignored;
    if (widget.controller.activeSftpSessionId == null) return KeyEventResult.ignored;
    if (widget.controller.hasConflictsForSession(widget.controller.activeSftpSessionId)) {
      return KeyEventResult.ignored;
    }

    final hw = HardwareKeyboard.instance;
    final ctrl = hw.isControlPressed || hw.isMetaPressed;
    final alt = hw.isAltPressed;
    final key = event.logicalKey;

    if (alt && key == LogicalKeyboardKey.arrowLeft) {
      unawaited(widget.controller.sftpGoBack());
      return KeyEventResult.handled;
    }
    if (alt && key == LogicalKeyboardKey.arrowRight) {
      unawaited(widget.controller.sftpGoForward());
      return KeyEventResult.handled;
    }
    if (ctrl && key == LogicalKeyboardKey.keyA) {
      setState(() {
        _selected
          ..clear()
          ..addAll(entries.map((e) => e.path));
        if (entries.isNotEmpty) _lastSelectedPath = entries.first.path;
      });
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.backspace) {
      unawaited(widget.controller.refreshSftp(path: widget.controller.sftpParentPath));
      return KeyEventResult.handled;
    }

    if ((key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) &&
        entries.isNotEmpty) {
      final curIdx = entries.indexWhere((e) => e.path == _lastSelectedPath);
      final delta = key == LogicalKeyboardKey.arrowDown ? 1 : -1;
      final nextIdx = curIdx < 0
          ? (delta > 0 ? 0 : entries.length - 1)
          : (curIdx + delta).clamp(0, entries.length - 1);
      final next = entries[nextIdx];
      setState(() {
        _selected
          ..clear()
          ..add(next.path);
        _lastSelectedPath = next.path;
      });
      return KeyEventResult.handled;
    }

    final chosen = entries.where((e) => _selected.contains(e.path)).toList();
    if (key == LogicalKeyboardKey.enter && chosen.length == 1) {
      _tapTracker.reset();
      unawaited(_activateEntry(chosen.first));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.space && chosen.length == 1 && !chosen.first.isDirLike) {
      unawaited(_openPreview(chosen.first));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.f2 && chosen.length == 1) {
      unawaited(_promptRename(chosen.first));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.delete && chosen.isNotEmpty) {
      unawaited(_promptDelete(chosen));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _openEntryMenu(
    TapDownDetails details,
    SftpEntryModel entry,
    List<SftpEntryModel> visibleEntries,
  ) async {
    _tapTracker.reset();
    if (!_selected.contains(entry.path)) {
      setState(() {
        _selected
          ..clear()
          ..add(entry.path);
        _lastSelectedPath = entry.path;
      });
    }
    final selectedItems = visibleEntries.where((e) => _selected.contains(e.path)).toList();
    final targets = selectedItems.isNotEmpty ? selectedItems : [entry];

    final controller = widget.controller;
    final s = controller.strings;
    final pos = details.globalPosition;
    final menuSessionId = controller.activeSftpSessionId;
    final menuPath = controller.sftpPath;
    final action = await showOrbitContextMenu<String>(
      context: context,
      position: pos,
      minWidth: 168,
      items: [
        if (targets.length == 1 && entry.isDirLike)
          OrbitPopupMenuItem(
            value: 'openDirectory',
            icon: LucideIcons.folderOpen,
            label: s.t('sftp.openDirectory'),
            accent: true,
          ),
        if (targets.length == 1 && !entry.isDirLike) ...[
          OrbitPopupMenuItem(
            value: 'preview',
            icon: LucideIcons.fileCode2,
            label: s.t('sftp.preview'),
            accent: true,
          ),
          if (entry.size > 64 * 1024)
            OrbitPopupMenuItem(
              value: 'tail',
              icon: LucideIcons.scrollText,
              label: s.t('sftp.tailLog'),
            ),
          if (isDesktopPlatform)
            OrbitPopupMenuItem(
              value: 'editExternal',
              icon: LucideIcons.externalLink,
              label: s.t('sftp.editExternal'),
            ),
          const OrbitPopupMenuDivider(),
        ],
        OrbitPopupMenuItem(
          value: 'download',
          icon: LucideIcons.download,
          label: s.t('sftp.download'),
          badge: targets.length > 1 ? '${targets.length}' : null,
        ),
        if (targets.length == 1) ...[
          OrbitPopupMenuItem(
            value: 'rename',
            icon: LucideIcons.pencil,
            label: s.t('sftp.rename'),
            shortcut: 'F2',
          ),
          OrbitPopupMenuItem(
            value: 'chmod',
            icon: LucideIcons.shield,
            label: s.t('sftp.chmod'),
          ),
          OrbitPopupMenuItem(
            value: 'symlink',
            icon: LucideIcons.link2,
            label: s.t('sftp.newSymlink'),
          ),
        ],
        const OrbitPopupMenuDivider(),
        if (widget.controller.focusedPane != null) ...[
          OrbitPopupMenuItem(
            value: 'insert',
            icon: LucideIcons.terminal,
            label: s.t('sftp.insertPath'),
          ),
          if (targets.length == 1 && entry.isDirLike)
            OrbitPopupMenuItem(
              value: 'cdHere',
              icon: LucideIcons.cornerDownRight,
              label: s.t('sftp.cdTermHere'),
            ),
        ],
        OrbitPopupMenuItem(
          value: 'copyPath',
          icon: LucideIcons.copy,
          label: s.t('sftp.copyPath'),
        ),
        const OrbitPopupMenuDivider(),
        OrbitPopupMenuItem(
          value: 'delete',
          icon: LucideIcons.trash2,
          label: s.t('sftp.delete'),
          badge: targets.length > 1 ? '${targets.length}' : null,
          shortcut: 'Del',
          danger: true,
        ),
      ],
    );
    if (!mounted ||
        action == null ||
        controller.activeSftpSessionId != menuSessionId ||
        controller.sftpPath != menuPath) {
      return;
    }
    switch (action) {
      case 'openDirectory':
        await _activateEntry(entry);
        break;
      case 'preview':
        await _openPreview(entry);
        break;
      case 'tail':
        await _openPreview(entry, tailMode: true);
        break;
      case 'editExternal':
        final sftpId = widget.controller.activeSftpSessionId;
        if (sftpId != null) {
          try {
            await widget.controller.openSftpEntryInExternalEditor(
              sftpSessionId: sftpId,
              sessionTitle: widget.controller.sftpTargetTitle,
              entry: entry,
            );
          } catch (e) {
            widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
          }
        }
        break;
      case 'download':
        await _downloadEntries(targets);
        break;
      case 'rename':
        await _promptRename(entry);
        break;
      case 'chmod':
        await _promptChmod(entry);
        break;
      case 'symlink':
        await _promptCreateSymlink(initialTarget: entry.path);
        break;
      case 'insert':
        final fp = widget.controller.focusedPane;
        if (fp != null) {
          final joined = targets.map((e) => quotePosixShellArg(e.path)).join(' ');
          await widget.controller.sendInput(fp.sessionId, joined);
        }
        break;
      case 'cdHere':
        await widget.controller.cdFocusedTerminalTo(entry.path);
        break;
      case 'copyPath':
        final text = targets.map((e) => e.path).join('\n');
        await widget.controller.copyText(
          text,
          source: ClipboardEntrySource.sftp,
          notice: '已复制路径',
        );
        break;
      case 'delete':
        await _promptDelete(targets);
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ctrl = widget.controller;
    final s = ctrl.strings;
    final entries = ctrl.visibleSftpEntries;
    final ready = ctrl.activeSftpSessionId != null;
    final contextKey = '${ctrl.activeSftpSessionId ?? ''}:${ctrl.sftpPath}';
    if (_lastContextKey != contextKey) {
      _pathDirection = _lastMotionSessionId == ctrl.activeSftpSessionId
          ? sftpDirectoryDirection(_lastMotionPath, ctrl.sftpPath)
          : 1;
      _lastMotionSessionId = ctrl.activeSftpSessionId;
      _lastMotionPath = ctrl.sftpPath;
      _lastContextKey = contextKey;
      _tapTracker.reset();
      _selected.clear();
      _lastSelectedPath = '';
      _editingPath = false;
    }
    if (_filterCtrl.text != ctrl.sftpFilter) {
      _filterCtrl.value = TextEditingValue(
        text: ctrl.sftpFilter,
        selection: TextSelection.collapsed(offset: ctrl.sftpFilter.length),
      );
    }

    final bmKey = ctrl.drawerBookmarkGroupKey;
    final bookmarks = ctrl.bookmarksForKey(bmKey);
    final isBookmarked = ctrl.isPathBookmarked(bmKey, ctrl.sftpPath);

    final body = Container(
      color: c.surface1,
      child: Stack(
        children: [
          Column(
            children: [
              // Header
              Container(
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: c.surfaceChrome,
                  border: Border(bottom: BorderSide(color: c.borderSubtle)),
                ),
                child: Row(
                  children: [
                    if (!ready && ctrl.sftpLoading)
                      OrbitMini3dIndicator(
                        size: 14,
                        authenticating: ctrl.sftpDrawerState == 'authenticating' ||
                            ctrl.sftpDrawerState == 'initializing',
                      )
                    else
                      Icon(LucideIcons.folderOpen, size: 15, color: c.accentSecondary),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        ctrl.sftpTargetTitle.isEmpty
                            ? s.t('sftp.title')
                            : 'SFTP · ${ctrl.sftpTargetTitle}',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: c.textPrimary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (ready && ctrl.focusedPane != null) ...[
                      OrbitIconAction(
                        icon: LucideIcons.locateFixed,
                        tooltip: s.t('sftp.syncTermCwd'),
                        onTap: ctrl.syncSftpDrawerWithTerminalCwd,
                      ),
                      OrbitIconAction(
                        icon: LucideIcons.link2,
                        tooltip: ctrl.sftpAutoFollowCwd
                            ? '自动跟随终端目录：已开启（点击关闭）'
                            : '开启自动跟随终端当前目录 (OSC 7)',
                        active: ctrl.sftpAutoFollowCwd,
                        onTap: ctrl.toggleSftpAutoFollowCwd,
                      ),
                    ],
                    PopupMenuButton<String>(
                      popUpAnimationStyle: OrbitMotion.animationStyleOf(context),
                      tooltip: '切换或新建 SFTP 会话',
                      icon: Icon(
                        LucideIcons.arrowLeftRight,
                        size: 14,
                        color: c.textSecondary,
                      ),
                      onSelected: (value) {
                        if (value.startsWith('ssh:')) {
                          final sid = value.substring(4);
                          final pane = ctrl.allSshPanes
                              .where((p) => p.sessionId == sid)
                              .firstOrNull;
                          if (pane != null) {
                            ctrl.attachSftpToSshSession(pane.sessionId, pane.title);
                          }
                        } else if (value.startsWith('host:')) {
                          final hid = value.substring(5);
                          final host =
                              ctrl.hosts.where((h) => h.id == hid).firstOrNull;
                          if (host != null) ctrl.openStandaloneSftp(host);
                        }
                      },
                      constraints: const BoxConstraints(minWidth: 210, maxWidth: 280),
                      itemBuilder: (_) {
                        final runningPanes =
                            ctrl.allSshPanes.where((p) => p.state == 'running').toList();
                        return [
                          if (runningPanes.isNotEmpty) ...[
                            const OrbitPopupMenuHeader('复用运行中终端'),
                            for (final p in runningPanes)
                              OrbitPopupMenuItem(
                                value: 'ssh:${p.sessionId}',
                                icon: LucideIcons.terminal,
                                label: p.title,
                                selected: ctrl.activeSftpSshSessionId == p.sessionId,
                              ),
                          ],
                          if (runningPanes.isNotEmpty && ctrl.hosts.isNotEmpty)
                            const OrbitPopupMenuDivider(),
                          if (ctrl.hosts.isNotEmpty) ...[
                            const OrbitPopupMenuHeader('独立连接主机'),
                            for (final h in ctrl.hosts)
                              OrbitPopupMenuItem(
                                value: 'host:${h.id}',
                                icon: LucideIcons.server,
                                label: h.name,
                                selected: ctrl.sftpTargetTitle == '${h.name} (SFTP)',
                              ),
                          ],
                        ];
                      },
                    ),
                    OrbitIconAction(
                      icon: LucideIcons.x,
                      tooltip: s.t('common.close'),
                      danger: true,
                      onTap: () => ctrl.toggleSftpDrawer(),
                    ),
                  ],
                ),
              ),
              // Action toolbar + path bar
              if (ready) ...[
                Container(
                  padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: c.borderSubtle)),
                  ),
                  child: Column(
                    children: [
                      Row(
                        children: [
                          _ToolBtn(
                            icon: LucideIcons.arrowLeft,
                            tooltip: s.t('sftp.back'),
                            onTap: ctrl.sftpGoBack,
                          ),
                          _ToolBtn(
                            icon: LucideIcons.arrowRight,
                            tooltip: s.t('sftp.forward'),
                            onTap: ctrl.sftpGoForward,
                          ),
                          _ToolBtn(
                            icon: LucideIcons.arrowUp,
                            tooltip: s.t('sftp.up'),
                            onTap: () => ctrl.refreshSftp(path: ctrl.sftpParentPath),
                          ),
                          _ToolBtn(
                            icon: LucideIcons.home,
                            tooltip: s.t('sftp.home'),
                            onTap: () => ctrl.refreshSftp(path: '~'),
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: _editingPath
                                ? SizedBox(
                                    height: 30,
                                    child: Focus(
                                      canRequestFocus: false,
                                      onKeyEvent: (_, ev) {
                                        if (ev is KeyDownEvent &&
                                            ev.logicalKey == LogicalKeyboardKey.escape) {
                                          setState(() => _editingPath = false);
                                          return KeyEventResult.handled;
                                        }
                                        return KeyEventResult.ignored;
                                      },
                                      child: OrbitFocusRing(
                                        child: TextField(
                                          controller: _pathCtrl,
                                          autofocus: true,
                                          textAlignVertical: TextAlignVertical.center,
                                          style: TextStyle(
                                            color: c.textPrimary,
                                            fontSize: 12,
                                            fontFamily: 'JetBrains Mono',
                                          ),
                                          decoration: const InputDecoration(
                                            prefixIcon: Icon(LucideIcons.folder, size: 13),
                                            prefixIconConstraints:
                                                BoxConstraints(minWidth: 28, minHeight: 30),
                                            contentPadding:
                                                EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                                          ),
                                          onSubmitted: (v) {
                                            setState(() => _editingPath = false);
                                            ctrl.refreshSftp(path: v);
                                          },
                                        ),
                                      ),
                                    ),
                                  )
                                : _DrawerPathBar(
                                    path: ctrl.sftpPath,
                                    onTap: () {
                                      _pathCtrl.text = ctrl.sftpPath;
                                      setState(() => _editingPath = true);
                                    },
                                  ),
                          ),
                          PopupMenuButton<String>(
                            popUpAnimationStyle: OrbitMotion.animationStyleOf(context),
                            tooltip: s.t('sftp.bookmarks'),
                            icon: Icon(
                              LucideIcons.bookmark,
                              size: 13.5,
                              color: isBookmarked ? c.accentPrimary : c.textSecondary,
                            ),
                            onSelected: (val) {
                              if (val == '__toggle__') {
                                ctrl.toggleSftpBookmark(bmKey, ctrl.sftpPath);
                              } else {
                                ctrl.refreshSftp(path: val);
                              }
                            },
                            constraints: const BoxConstraints(minWidth: 210, maxWidth: 300),
                            itemBuilder: (_) => [
                              OrbitPopupMenuItem(
                                value: '__toggle__',
                                icon: isBookmarked
                                    ? LucideIcons.bookmarkMinus
                                    : LucideIcons.bookmarkPlus,
                                label: isBookmarked
                                    ? s.t('sftp.bookmarkRemove')
                                    : s.t('sftp.bookmarkAdd'),
                                accent: true,
                              ),
                              if (bookmarks.isNotEmpty) ...[
                                const OrbitPopupMenuDivider(),
                                const OrbitPopupMenuHeader('常用目录书签'),
                              ],
                              for (final bp in bookmarks)
                                OrbitPopupMenuItem(
                                  value: bp,
                                  icon: LucideIcons.folder,
                                  label: bp,
                                  mono: true,
                                  selected: bp == ctrl.sftpPath,
                                ),
                            ],
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          _ToolBtn(
                            icon: LucideIcons.upload,
                            tooltip: s.t('sftp.uploadFiles'),
                            onTap: _pickAndUploadFiles,
                          ),
                          if (!isMobilePlatform)
                            _ToolBtn(
                              icon: LucideIcons.folderUp,
                              tooltip: s.t('sftp.uploadFolder'),
                              onTap: _pickAndUploadFolder,
                            ),
                          _ToolBtn(
                            icon: LucideIcons.filePlus,
                            tooltip: s.t('sftp.newFile'),
                            onTap: _promptCreateFile,
                          ),
                          _ToolBtn(
                            icon: LucideIcons.folderPlus,
                            tooltip: s.t('sftp.newFolder'),
                            onTap: _promptMkdir,
                          ),
                          _ToolBtn(
                            icon: LucideIcons.refreshCw,
                            tooltip: s.t('sftp.refresh'),
                            onTap: () => ctrl.refreshSftp(),
                          ),
                          _ToolBtn(
                            icon: ctrl.preferences.sftpShowHidden
                                ? LucideIcons.eye
                                : LucideIcons.eyeOff,
                            tooltip: s.t('sftp.showHidden'),
                            active: ctrl.preferences.sftpShowHidden,
                            onTap: () => ctrl.updatePreferences(
                              ctrl.preferences.copyWith(
                                sftpShowHidden: !ctrl.preferences.sftpShowHidden,
                              ),
                            ),
                          ),
                          PopupMenuButton<String>(
                            popUpAnimationStyle: OrbitMotion.animationStyleOf(context),
                            tooltip: '排序方式',
                            icon: Icon(
                              LucideIcons.arrowDownUp,
                              size: 13.5,
                              color: c.textSecondary,
                            ),
                            onSelected: ctrl.setSftpSort,
                            constraints: const BoxConstraints(minWidth: 168, maxWidth: 220),
                            itemBuilder: (_) => [
                              const OrbitPopupMenuHeader('排序方式'),
                              OrbitPopupMenuItem(
                                value: 'name',
                                icon: LucideIcons.arrowDownAZ,
                                label: s.t('filesPage.colName'),
                                selected: ctrl.sftpSortBy == 'name',
                                badge: ctrl.sftpSortBy == 'name'
                                    ? (ctrl.sftpSortAsc ? '↑' : '↓')
                                    : null,
                              ),
                              OrbitPopupMenuItem(
                                value: 'size',
                                icon: LucideIcons.hardDrive,
                                label: s.t('filesPage.colSize'),
                                selected: ctrl.sftpSortBy == 'size',
                                badge: ctrl.sftpSortBy == 'size'
                                    ? (ctrl.sftpSortAsc ? '↑' : '↓')
                                    : null,
                              ),
                              OrbitPopupMenuItem(
                                value: 'mtime',
                                icon: LucideIcons.clock,
                                label: s.t('filesPage.colModified'),
                                selected: ctrl.sftpSortBy == 'mtime',
                                badge: ctrl.sftpSortBy == 'mtime'
                                    ? (ctrl.sftpSortAsc ? '↑' : '↓')
                                    : null,
                              ),
                            ],
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: SizedBox(
                              height: 30,
                              child: OrbitFocusRing(
                                child: TextField(
                                  controller: _filterCtrl,
                                  onChanged: ctrl.setSftpFilter,
                                  textAlignVertical: TextAlignVertical.center,
                                  style: TextStyle(
                                    color: c.textPrimary,
                                    fontSize: 11.5,
                                  ),
                                  decoration: InputDecoration(
                                    hintText: s.t('sftp.filterHint'),
                                    prefixIcon: const Icon(LucideIcons.search, size: 13),
                                    prefixIconConstraints:
                                        const BoxConstraints(minWidth: 28, minHeight: 30),
                                    suffixIcon: ctrl.sftpFilter.isNotEmpty
                                        ? Center(
                                            widthFactor: 1.0,
                                            child: OrbitClearButton(
                                              onTap: () {
                                                _filterCtrl.clear();
                                                ctrl.setSftpFilter('');
                                              },
                                            ),
                                          )
                                        : null,
                                    suffixIconConstraints:
                                        const BoxConstraints(minWidth: 26, minHeight: 30),
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 0,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
              // Error banner (shown above file list when connected and a directory/action error occurs)
              if (ready && ctrl.sftpError != null)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  color: c.sealSoft,
                  child: Row(
                    children: [
                      Icon(LucideIcons.circleAlert, size: 13.5, color: c.error),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          ctrl.sftpError!,
                          style: TextStyle(color: c.error, fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
              // Virtualized directory list
              Expanded(
                child: SftpConflictOverlay(
                  controller: ctrl,
                  sessionId: ctrl.activeSftpSessionId,
                  child: OrbitDirectionalEntrance(
                    contentKey: contextKey,
                    direction: _pathDirection,
                    axis: Axis.vertical,
                    distance: 7.0,
                    child: !ready && ctrl.sftpLoading
                        ? SshConnecting3dOverlay(
                            key: const ValueKey('sftp-drawer-connecting-3d'),
                            protocol: 'SFTP',
                            title: ctrl.sftpTargetTitle.isNotEmpty
                                ? ctrl.sftpTargetTitle
                                : s.t('sftp.title'),
                            endpoint: ctrl.sftpTargetEndpoint,
                            state: ctrl.sftpDrawerState == 'idle'
                                ? 'connecting'
                                : ctrl.sftpDrawerState,
                            statusMessage: ctrl.sftpStatusMessage,
                            surfaceColor: c.surface1,
                          )
                        : !ready && ctrl.sftpError != null
                            ? Center(
                                child: SingleChildScrollView(
                                  padding: const EdgeInsets.all(20),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        width: 44,
                                        height: 44,
                                        decoration: BoxDecoration(
                                          color: c.sealSoft,
                                          borderRadius: BorderRadius.circular(10),
                                          border: Border.all(
                                            color: c.seal.withValues(alpha: 0.6),
                                          ),
                                        ),
                                        child: Icon(
                                          LucideIcons.unplug,
                                          size: 20,
                                          color: c.error,
                                        ),
                                      ),
                                      const SizedBox(height: 12),
                                      Text(
                                        ctrl.sftpDrawerState == 'exited'
                                            ? 'SFTP 会话已断开'
                                            : '无法连接到 SFTP',
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          color: c.textPrimary,
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 8),
                                      Container(
                                        width: double.infinity,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 8,
                                        ),
                                        decoration: BoxDecoration(
                                          color: c.sealSoft,
                                          borderRadius: BorderRadius.circular(6),
                                          border: Border.all(
                                            color: c.seal.withValues(alpha: 0.55),
                                          ),
                                        ),
                                        child: Row(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Padding(
                                              padding: const EdgeInsets.only(top: 1.5),
                                              child: Icon(
                                                LucideIcons.circleAlert,
                                                size: 13.5,
                                                color: c.error,
                                              ),
                                            ),
                                            const SizedBox(width: 7),
                                            Expanded(
                                              child: Text(
                                                ctrl.sftpError!,
                                                style: TextStyle(
                                                  color: c.error,
                                                  fontSize: 12,
                                                  height: 1.4,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      if (ctrl.hasSftpDrawerTarget) ...[
                                        const SizedBox(height: 12),
                                        ElevatedButton.icon(
                                          onPressed: ctrl.reconnectSftpDrawer,
                                          icon: const Icon(LucideIcons.rotateCw, size: 13),
                                          label: Text(s.t('terminal.reconnect')),
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: c.accentPrimary,
                                            foregroundColor: c.textOnAccent,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              )
                            : !ready
                                ? Center(
                                    child: Padding(
                                      padding: const EdgeInsets.all(24),
                                      child: Text(
                                        s.t('sftp.emptySession'),
                                        textAlign: TextAlign.center,
                                        style: TextStyle(color: c.textMuted, fontSize: 12.5),
                                      ),
                                    ),
                                  )
                                : ctrl.sftpLoading && entries.isEmpty
                                    ? const Center(
                                        child: Orbit3dLoadingIndicator(
                                          key: ValueKey('sftp-drawer-dir-loading-3d'),
                                          size: 108,
                                          label: '正在加载目录...',
                                        ),
                                      )
                                    : entries.isEmpty &&
                                            ctrl.sftpError != null &&
                                            ctrl.sftpFilter.trim().isEmpty
                                        ? Center(
                                            child: Padding(
                                              padding: const EdgeInsets.all(20),
                                              child: Column(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    LucideIcons.folderX,
                                                    size: 26,
                                                    color: c.error,
                                                  ),
                                                  const SizedBox(height: 8),
                                                  Text(
                                                    ctrl.sftpError!,
                                                    textAlign: TextAlign.center,
                                                    style: TextStyle(
                                                      color: c.error,
                                                      fontSize: 12,
                                                    ),
                                                  ),
                                                  const SizedBox(height: 10),
                                                  OutlinedButton.icon(
                                                    onPressed: () => ctrl.refreshSftp(),
                                                    icon: const Icon(
                                                      LucideIcons.refreshCw,
                                                      size: 13,
                                                    ),
                                                    label: Text(s.t('sftp.retry')),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          )
                                        : Focus(
                                focusNode: _listFocusNode,
                                onKeyEvent: (n, ev) => _handleKeyEvent(n, ev, entries),
                                child: entries.isEmpty
                                    ? Center(
                                        child: Padding(
                                          padding: const EdgeInsets.all(20),
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Text(
                                                ctrl.sftpFilter.trim().isNotEmpty
                                                    ? s.t('filesPage.emptyFilter')
                                                    : s.t('filesPage.emptyDir'),
                                                textAlign: TextAlign.center,
                                                style: TextStyle(
                                                  color: c.textMuted,
                                                  fontSize: 12,
                                                ),
                                              ),
                                              if (ctrl.sftpFilter.trim().isNotEmpty) ...[
                                                const SizedBox(height: 8),
                                                TextButton(
                                                  onPressed: () {
                                                    _filterCtrl.clear();
                                                    ctrl.setSftpFilter('');
                                                  },
                                                  child: Text(s.t('mobile.reset')),
                                                ),
                                              ],
                                            ],
                                          ),
                                        ),
                                      )
                                    : CustomScrollView(
                                  key: ValueKey(contextKey),
                                  slivers: [
                                    SliverFixedExtentList(
                                      itemExtent: 46,
                                      delegate: SliverChildBuilderDelegate(
                                        (context, index) {
                                          final entry = entries[index];
                                          final selected = _selected.contains(entry.path);
                                          return OrbitStaggeredItem(
                                            key: ValueKey('drw-sftp-${entry.path}'),
                                            index: index,
                                            staggerKey: ctrl.sftpPath,
                                            maxIndex: 10,
                                            offset: const Offset(0, 5),
                                            child: _SftpDrawerEntryRow(
                                              entry: entry,
                                              selected: selected,
                                              onTap: () {
                                                if (_tapTracker.isDoubleTap(entry.path)) {
                                                  _activateEntry(entry);
                                                } else {
                                                  _handleRowTap(entry, entries);
                                                }
                                              },
                                              onSecondaryTapDown: (d) =>
                                                  _openEntryMenu(d, entry, entries),
                                              onLongPress: () => _openEntryMenu(
                                                TapDownDetails(
                                                  globalPosition: Offset(
                                                    MediaQuery.sizeOf(context).width * 0.5,
                                                    MediaQuery.sizeOf(context).height * 0.45,
                                                  ),
                                                ),
                                                entry,
                                                entries,
                                              ),
                                              onDownload: () => _downloadEntries([entry]),
                                            ),
                                          );
                                        },
                                        childCount: entries.length,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                  ),
                ),
              ),
              // Disk space summary strip
              if (ready && ctrl.sftpFsInfo != null)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: c.surfaceChrome,
                    border: Border(top: BorderSide(color: c.borderSubtle)),
                  ),
                  child: Row(
                    children: [
                      SftpDiskSpaceBar(fsInfo: ctrl.sftpFsInfo!, compact: true),
                      const Spacer(),
                      Text(
                        '${entries.length} 项${_selected.isNotEmpty ? " · 已选 ${_selected.length}" : ""}',
                        style: TextStyle(color: c.textMuted, fontSize: 11),
                      ),
                    ],
                  ),
                ),
              // Transfer queue panel
              _TransferQueueBar(controller: ctrl),
            ],
          ),
          Positioned.fill(
            child: IgnorePointer(
              ignoring: !_dragOver,
              child: AnimatedOpacity(
                duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                opacity: _dragOver ? 1.0 : 0.0,
                child: Container(
                  color: c.appBg.withValues(alpha: 0.84),
                  alignment: Alignment.center,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                    decoration: BoxDecoration(
                      color: c.surface2,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: c.accentPrimary, width: 1.5),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(LucideIcons.upload, size: 28, color: c.accentPrimary),
                        const SizedBox(height: 8),
                        Text(
                          s.t('sftp.dropHint'),
                          style: TextStyle(color: c.textPrimary, fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );

    if (!isDesktopPlatform) return body;
    return DropTarget(
      onDragEntered: (_) => setState(() => _dragOver = true),
      onDragExited: (_) => setState(() => _dragOver = false),
      onDragDone: (details) async {
        setState(() => _dragOver = false);
        if (!ready) return;
        final paths = details.files
            .map((f) => f.path)
            .where((p) => p.isNotEmpty)
            .toList();
        if (paths.isNotEmpty) {
          await ctrl.sftpUploadLocalPaths(paths);
        }
      },
      child: body,
    );
  }
}

class _DrawerPathBar extends StatefulWidget {
  const _DrawerPathBar({required this.path, required this.onTap});

  final String path;
  final VoidCallback onTap;

  @override
  State<_DrawerPathBar> createState() => _DrawerPathBarState();
}

class _DrawerPathBarState extends State<_DrawerPathBar> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            color: _hovered ? c.surface2 : c.appBg,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: _hovered ? c.accentPrimaryRing : c.borderControl,
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  widget.path,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 12,
                    fontFamily: 'JetBrains Mono',
                  ),
                ),
              ),
              if (_hovered)
                Icon(LucideIcons.pencil, size: 11, color: c.accentPrimary),
            ],
          ),
        ),
      ),
    );
  }
}

class _SftpDrawerEntryRow extends StatelessWidget {
  const _SftpDrawerEntryRow({
    required this.entry,
    required this.selected,
    required this.onTap,
    required this.onSecondaryTapDown,
    required this.onLongPress,
    required this.onDownload,
  });

  final SftpEntryModel entry;
  final bool selected;
  final VoidCallback onTap;
  final GestureTapDownCallback onSecondaryTapDown;
  final VoidCallback onLongPress;
  final VoidCallback onDownload;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      pressScale: 0.99,
      haptic: OrbitHaptic.selection,
      onTap: onTap,
      onSecondaryTapDown: onSecondaryTapDown,
      onLongPress: onLongPress,
      builder: (context, hovered, press) => AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: selected
              ? c.accentPrimarySoft
              : (hovered || press > 0.1
                  ? Color.lerp(c.surface2, c.accentPrimarySoft, press * 0.45)!
                  : Colors.transparent),
          border: Border(bottom: BorderSide(color: c.borderSubtle)),
        ),
        child: Row(
          children: [
            Icon(
              entry.isDirLike
                  ? LucideIcons.folder
                  : entry.kind == 'symlink'
                      ? LucideIcons.link2
                      : LucideIcons.file,
              size: 16,
              color: entry.isDirLike
                  ? c.accentPrimary
                  : entry.kind == 'symlink'
                      ? c.accentSecondary
                      : c.textSecondary,
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.name,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.textPrimary, fontSize: 12.5),
                  ),
                  Text(
                    '${entry.permissions}  ·  ${entry.isDirLike ? "DIR" : formatBytes(entry.size)}',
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
              icon: LucideIcons.download,
              tooltip: '下载',
              onTap: onDownload,
            ),
          ],
        ),
      ),
    );
  }
}

class _TransferQueueBar extends StatelessWidget {
  const _TransferQueueBar({required this.controller});

  final WorkbenchController controller;

  Future<void> _copyTransferName(String name) async {
    final s = controller.strings;
    await controller.copyText(
      name,
      source: ClipboardEntrySource.sftp,
      notice: s.isEn
          ? '${s.t('sftp.transferNameCopied')}: $name'
          : '${s.t('sftp.transferNameCopied')}：$name',
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller.transferUpdates,
    builder: (context, child) => _buildQueue(context),
  );

  Widget _buildQueue(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    final count = controller.transfers.length;
    final activeCount = controller.activeTransferCount;
    final totalSpeed = controller.aggregateTransferSpeedBps;
    final hasFailed = controller.hasFailedTransfers;

    return Container(
      decoration: BoxDecoration(
        color: c.surfaceChrome,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: controller.toggleTransferQueue,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                children: [
                  Icon(LucideIcons.arrowUpDown, size: 13.5, color: c.accentSecondary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '${s.t('sftp.transfers')} ($count'
                      '${activeCount > 0 ? " · $activeCount" : ""}'
                      '${totalSpeed > 0 ? " · ${formatSpeed(totalSpeed)}" : ""})',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  if (hasFailed)
                    TextButton(
                      onPressed: controller.retryAllFailedTransfers,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: const Size(0, 22),
                      ),
                      child: Text(
                        s.t('sftp.retryAllFailed'),
                        style: TextStyle(color: c.accentPrimary, fontSize: 11),
                      ),
                    ),
                  if (count > activeCount)
                    TextButton(
                      onPressed: controller.clearFinishedTransfers,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: const Size(0, 22),
                      ),
                      child: Text(
                        s.t('sftp.clearDone'),
                        style: TextStyle(color: c.textMuted, fontSize: 11),
                      ),
                    ),
                  AnimatedRotation(
                    turns: controller.transferQueueOpen ? 0.0 : 0.5,
                    duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                    curve: OrbitMotion.out,
                    child: Icon(
                      LucideIcons.chevronDown,
                      size: 14,
                      color: c.textMuted,
                    ),
                  ),
                ],
              ),
            ),
          ),
          ClipRect(
            child: AnimatedSize(
              duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
              curve: OrbitMotion.out,
              alignment: Alignment.topCenter,
              child: controller.transferQueueOpen && count > 0
                  ? ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 185),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: count,
                        itemBuilder: (context, idx) {
                          final item = controller.transferNewestFirst(idx);
                          final etaText = formatEta(item.etaSecs);
                          final statusText = switch (item.status) {
                            'queued' => s.t('sftp.status.queued'),
                            'running' =>
                              '${formatSpeed(item.speedBps)}${etaText.isNotEmpty ? " · $etaText" : ""}',
                            'completed' => s.t('sftp.status.completed'),
                            'cancelled' => s.t('sftp.status.cancelled'),
                            _ => s.t('sftp.status.failed'),
                          };

                          return Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              border: Border(
                                top: BorderSide(color: c.borderSubtle),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      item.direction == 'upload'
                                          ? LucideIcons.arrowUp
                                          : LucideIcons.arrowDown,
                                      size: 12,
                                      color: c.accentPrimary,
                                    ),
                                    const SizedBox(width: 2),
                                    Expanded(
                                      child: OrbitCopyableLabel(
                                        key: ValueKey('drawer-tx-name-${item.transferId}'),
                                        text: item.name,
                                        copyTooltip: s.t('sftp.copyTransferName'),
                                        copiedTooltip: s.t('sftp.transferNameCopied'),
                                        fontSize: 11.5,
                                        onCopy: _copyTransferName,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      statusText,
                                      style: TextStyle(
                                        color: item.status == 'failed'
                                            ? c.error
                                            : c.textMuted,
                                        fontSize: 11,
                                      ),
                                    ),
                                    if (item.canRevealLocalFolder) ...[
                                      const SizedBox(width: 4),
                                      OrbitIconAction(
                                        key: ValueKey('drawer-tx-open-folder-${item.transferId}'),
                                        icon: LucideIcons.folderOpen,
                                        tooltip: s.t('filesPage.revealLocal'),
                                        size: 12.5,
                                        padding: 3,
                                        onTap: () => unawaited(
                                          controller.revealTransferLocalFolder(item.localPath),
                                        ),
                                      ),
                                    ],
                                    if (item.status == 'failed' || item.status == 'cancelled') ...[
                                      if (item.resumable && item.transferredBytes > 0)
                                        OrbitIconAction(
                                          icon: LucideIcons.play,
                                          tooltip: s.t('sftp.resume'),
                                          size: 12,
                                          padding: 3,
                                          onTap: () => controller.retryTransfer(
                                            item.transferId,
                                            resume: true,
                                          ),
                                        ),
                                      OrbitIconAction(
                                        icon: LucideIcons.rotateCw,
                                        tooltip: s.t('sftp.retry'),
                                        size: 12,
                                        padding: 3,
                                        onTap: () => controller.retryTransfer(item.transferId),
                                      ),
                                    ],
                                    if (item.isActive)
                                      OrbitIconAction(
                                        icon: LucideIcons.x,
                                        tooltip: s.t('common.cancel'),
                                        danger: true,
                                        size: 12.5,
                                        padding: 3,
                                        onTap: () => controller.cancelTransfer(
                                          item.transferId,
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                LinearProgressIndicator(
                                  value: item.progress,
                                  minHeight: 3,
                                  backgroundColor: c.surface2,
                                  color: item.status == 'failed'
                                      ? c.error
                                      : c.accentSecondary,
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ),
        ],
      ),
    );
  }
}

class _ToolBtn extends StatelessWidget {
  const _ToolBtn({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return OrbitIconAction(
      icon: icon,
      tooltip: tooltip,
      active: active,
      onTap: onTap,
    );
  }
}
