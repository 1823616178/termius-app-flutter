import 'dart:async';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import '../utils/sftp_paths.dart';
import 'dialogs.dart';
import 'orbit_ui.dart';
import 'sftp_editor_dialog.dart';
import 'sftp_local_pane.dart';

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
    _listFocusNode.dispose();
    super.dispose();
  }

  Future<void> _pickAndUploadFiles({String? targetDir}) async {
    final paths = await pickSftpUploadFiles();
    if (paths.isEmpty) return;
    await widget.controller.sftpUploadLocalPaths(paths, targetRemoteDir: targetDir);
  }

  Future<void> _pickAndUploadFolder({String? targetDir}) async {
    final dir = await pickSftpUploadFolder();
    if (dir == null || dir.isEmpty) {
      if (isMobilePlatform) {
        widget.controller.showNotice('移动端暂不支持文件夹整传，请使用“上传文件”多选');
      }
      return;
    }
    await widget.controller.sftpUploadLocalPaths([dir], targetRemoteDir: targetDir);
  }

  Future<void> _downloadEntries(List<SftpEntryModel> entries) async {
    if (entries.isEmpty) return;
    final dir = await resolveSftpDownloadDirectory();
    if (dir == null || dir.isEmpty) return;
    if (isMobilePlatform) {
      widget.controller.showNotice('文件将下载至：$dir');
    }
    await widget.controller.sftpDownloadRemotePaths(
      entries.map((e) => e.path).toList(),
      dir,
    );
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
      onDownload: () => _downloadEntries([entry]),
    );
  }

  Future<void> _promptMkdir() async {
    final name = await promptSftpTextDialog(
      context,
      title: widget.controller.strings.t('sftp.newFolder'),
      hint: '输入目录名',
      confirmLabel: widget.controller.strings.t('common.confirm'),
    );
    if (name != null && name.trim().isNotEmpty) {
      try {
        await widget.controller.sftpMkdir(name);
      } catch (e) {
        widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _promptCreateFile() async {
    final name = await promptSftpTextDialog(
      context,
      title: widget.controller.strings.t('sftp.newFile'),
      hint: '例如 config.yaml 或 deploy.sh',
      confirmLabel: widget.controller.strings.t('common.confirm'),
    );
    if (name != null && name.trim().isNotEmpty) {
      try {
        final created = await widget.controller.sftpCreateFile(name);
        if (mounted && created != null) {
          await _openPreview(created);
        }
      } catch (e) {
        widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _promptCreateSymlink({String initialTarget = ''}) async {
    final res = await promptSftpSymlinkDialog(context, initialTarget: initialTarget);
    if (res != null) {
      try {
        await widget.controller.sftpCreateSymlink(res.linkName, res.targetPath);
      } catch (e) {
        widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _promptRename(SftpEntryModel entry) async {
    final nextName = await promptSftpTextDialog(
      context,
      title: widget.controller.strings.t('sftp.rename'),
      hint: '输入新名称',
      initialValue: entry.name,
      confirmLabel: widget.controller.strings.t('common.confirm'),
    );
    if (nextName != null && nextName.trim().isNotEmpty && nextName.trim() != entry.name) {
      try {
        await widget.controller.sftpRename(entry.path, nextName);
      } catch (e) {
        widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _promptChmod(SftpEntryModel entry) async {
    final nextMode = await showDialog<int>(
      context: context,
      animationStyle: OrbitMotion.animationStyleOf(context),
      builder: (_) => ChmodDialog(entry: entry),
    );
    if (nextMode != null) {
      try {
        await widget.controller.sftpChmod(entry.path, nextMode);
      } catch (e) {
        widget.controller.showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _promptDelete(List<SftpEntryModel> targets) async {
    if (targets.isEmpty) return;
    final c = context.orbit;
    final ok = await showDialog<bool>(
      context: context,
      animationStyle: OrbitMotion.animationStyleOf(context),
      builder: (ctx) => AlertDialog(
        title: const Text('确认删除远端文件'),
        content: Text(
          targets.length == 1
              ? '确认永久删除 "${targets.first.name}"？（目录将递归删除内部文件）'
              : '确认永久删除选中的 ${targets.length} 项？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(widget.controller.strings.t('common.cancel')),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: ElevatedButton.styleFrom(
              backgroundColor: c.seal,
              foregroundColor: Colors.white,
            ),
            child: Text(widget.controller.strings.t('common.delete')),
          ),
        ],
      ),
    );
    if (ok == true) {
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
    final action = await showMenu<String>(
      context: context,
      popUpAnimationStyle: OrbitMotion.animationStyleOf(context),
      position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx + 1, pos.dy + 1),
      items: [
        if (targets.length == 1 && entry.isDirLike)
          PopupMenuItem(value: 'openDirectory', child: Text(s.t('sftp.openDirectory'))),
        if (targets.length == 1 && !entry.isDirLike) ...[
          PopupMenuItem(value: 'preview', child: Text(s.t('sftp.preview'))),
          if (entry.size > 64 * 1024)
            PopupMenuItem(value: 'tail', child: Text(s.t('sftp.tailLog'))),
          if (isDesktopPlatform)
            PopupMenuItem(value: 'editExternal', child: Text(s.t('sftp.editExternal'))),
          const PopupMenuDivider(),
        ],
        PopupMenuItem(
          value: 'download',
          child: Text(
            targets.length > 1
                ? '${s.t('sftp.download')} (${targets.length})'
                : s.t('sftp.download'),
          ),
        ),
        if (targets.length == 1) ...[
          PopupMenuItem(value: 'rename', child: Text(s.t('sftp.rename'))),
          PopupMenuItem(value: 'chmod', child: Text(s.t('sftp.chmod'))),
          PopupMenuItem(value: 'symlink', child: Text(s.t('sftp.newSymlink'))),
        ],
        const PopupMenuDivider(),
        if (widget.controller.focusedPane != null) ...[
          PopupMenuItem(value: 'insert', child: Text(s.t('sftp.insertPath'))),
          if (targets.length == 1 && entry.isDirLike)
            PopupMenuItem(value: 'cdHere', child: Text(s.t('sftp.cdTermHere'))),
        ],
        PopupMenuItem(value: 'copyPath', child: Text(s.t('sftp.copyPath'))),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'delete',
          child: Text(
            targets.length > 1
                ? '${s.t('sftp.delete')} (${targets.length})'
                : s.t('sftp.delete'),
          ),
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
        await Clipboard.setData(ClipboardData(text: text));
        widget.controller.showNotice('已复制路径');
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
                    if (ready && ctrl.focusedPane != null)
                      OrbitIconAction(
                        icon: LucideIcons.locateFixed,
                        tooltip: s.t('sftp.syncTermCwd'),
                        onTap: ctrl.syncSftpDrawerWithTerminalCwd,
                      ),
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
                      itemBuilder: (_) => [
                        for (final p
                            in ctrl.allSshPanes.where((p) => p.state == 'running'))
                          PopupMenuItem(
                            value: 'ssh:${p.sessionId}',
                            child: Text('复用终端：${p.title}'),
                          ),
                        if (ctrl.allSshPanes.isNotEmpty && ctrl.hosts.isNotEmpty)
                          const PopupMenuDivider(),
                        for (final h in ctrl.hosts)
                          PopupMenuItem(
                            value: 'host:${h.id}',
                            child: Text('独立连接：${h.name}'),
                          ),
                      ],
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
                                ? OrbitFocusRing(
                                    child: TextField(
                                      controller: _pathCtrl,
                                      autofocus: true,
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 12,
                                        fontFamily: 'JetBrains Mono',
                                      ),
                                      onSubmitted: (v) {
                                        setState(() => _editingPath = false);
                                        ctrl.refreshSftp(path: v);
                                      },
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
                            itemBuilder: (_) => [
                              PopupMenuItem(
                                value: '__toggle__',
                                child: Text(
                                  isBookmarked
                                      ? s.t('sftp.bookmarkRemove')
                                      : s.t('sftp.bookmarkAdd'),
                                ),
                              ),
                              if (bookmarks.isNotEmpty) const PopupMenuDivider(),
                              for (final bp in bookmarks)
                                PopupMenuItem(
                                  value: bp,
                                  child: Text(
                                    bp,
                                    style: const TextStyle(
                                      fontFamily: 'JetBrains Mono',
                                      fontSize: 12,
                                    ),
                                  ),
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
                            itemBuilder: (_) => [
                              PopupMenuItem(
                                value: 'name',
                                child: Text(
                                  '${s.t('filesPage.colName')}${ctrl.sftpSortBy == "name" ? (ctrl.sftpSortAsc ? " ↑" : " ↓") : ""}',
                                ),
                              ),
                              PopupMenuItem(
                                value: 'size',
                                child: Text(
                                  '${s.t('filesPage.colSize')}${ctrl.sftpSortBy == "size" ? (ctrl.sftpSortAsc ? " ↑" : " ↓") : ""}',
                                ),
                              ),
                              PopupMenuItem(
                                value: 'mtime',
                                child: Text(
                                  '${s.t('filesPage.colModified')}${ctrl.sftpSortBy == "mtime" ? (ctrl.sftpSortAsc ? " ↑" : " ↓") : ""}',
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: SizedBox(
                              height: 28,
                              child: OrbitFocusRing(
                                child: TextField(
                                  onChanged: ctrl.setSftpFilter,
                                  style: TextStyle(
                                    color: c.textPrimary,
                                    fontSize: 11.5,
                                  ),
                                  decoration: InputDecoration(
                                    hintText: s.t('sftp.filterHint'),
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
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
              // Error banner
              if (ctrl.sftpError != null)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  color: c.sealSoft,
                  child: Text(
                    ctrl.sftpError!,
                    style: TextStyle(color: c.error, fontSize: 12),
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
                    child: ctrl.sftpLoading && (!ready || entries.isEmpty)
                        ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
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
                            : Focus(
                                focusNode: _listFocusNode,
                                onKeyEvent: (n, ev) => _handleKeyEvent(n, ev, entries),
                                child: CustomScrollView(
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

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller.transferUpdates,
    builder: (context, child) => _buildQueue(context),
  );

  Widget _buildQueue(BuildContext context) {
    final c = context.orbit;
    final s = controller.strings;
    final list = controller.transfers.values.toList().reversed.toList();
    final activeCount = controller.activeTransferCount;
    final totalSpeed = controller.aggregateTransferSpeedBps;
    final hasFailed = list.any((t) => t.status == 'failed');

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
                      '${s.t('sftp.transfers')} (${list.length}'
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
                  if (list.any((t) => !t.isActive))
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
              child: controller.transferQueueOpen && list.isNotEmpty
                  ? ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 185),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: list.length,
                        itemBuilder: (context, idx) {
                          final item = list[idx];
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
                                    const SizedBox(width: 5),
                                    Expanded(
                                      child: Text(
                                        item.name,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: c.textPrimary,
                                          fontSize: 11.5,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      statusText,
                                      style: TextStyle(
                                        color: item.status == 'failed'
                                            ? c.error
                                            : c.textMuted,
                                        fontSize: 11,
                                      ),
                                    ),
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
