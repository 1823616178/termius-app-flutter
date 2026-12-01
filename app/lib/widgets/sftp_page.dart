import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:path/path.dart' as p;

import '../theme/flutter_material.dart';
import '../l10n/strings.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import '../utils/sftp_paths.dart';
import 'dialogs.dart';
import 'orbit_ui.dart';
import 'sftp_editor_dialog.dart';
import 'sftp_local_pane.dart';

/// Standalone multi-tab SFTP File Workbench page with optional Local ↔ Remote
/// Dual-Pane mode, built-in preview/atomic editor, external editor watch,
/// subfolder drag-and-drop, navigation history, bookmarks, `statvfs` disk bar,
/// and resumable transfer queue.
class SftpPage extends StatefulWidget {
  const SftpPage({
    super.key,
    required this.controller,
    required this.onNewHost,
    required this.onEditHost,
  });

  final WorkbenchController controller;
  final VoidCallback onNewHost;
  final ValueChanged<HostModel> onEditHost;

  @override
  State<SftpPage> createState() => _SftpPageState();
}

class _SftpPageState extends State<SftpPage> {
  final _localPaneKey = GlobalKey<SftpLocalExplorerPaneState>();

  bool _sidebarCollapsed = false;
  String _inventoryQuery = '';
  bool _favOnly = false;
  bool _dragOver = false;
  bool _queueExpanded = true;
  double _dualPaneRatio = 0.44;
  String _activeLocalDir = '';
  String? _actionError;

  final _pathJumpCtrl = TextEditingController();
  final _filterCtrl = TextEditingController();
  final _tableFocusNode = FocusNode();

  final Set<String> _selectedPaths = {};
  String _lastSelectedPath = '';
  String _lastContextKey = '';
  final _tapTracker = OrbitTapSerialTracker();
  String? _lastMotionTabId;
  int _lastMotionTabIdx = 0;
  String _lastMotionPath = '';
  int _motionDir = 1;
  Axis _motionAxis = Axis.horizontal;

  @override
  void initState() {
    super.initState();
    widget.controller.transferUpdates.addListener(_onTransfersChanged);
  }

  @override
  void dispose() {
    widget.controller.transferUpdates.removeListener(_onTransfersChanged);
    _pathJumpCtrl.dispose();
    _filterCtrl.dispose();
    _tableFocusNode.dispose();
    super.dispose();
  }

  int _lastCompletedDownloads = 0;

  void _onTransfersChanged() {
    if (!widget.controller.preferences.sftpDualPane) return;
    final completedDownloads = widget.controller.transfers.values
        .where((t) => t.direction == 'download' && t.status == 'completed')
        .length;
    if (completedDownloads != _lastCompletedDownloads) {
      _lastCompletedDownloads = completedDownloads;
      _localPaneKey.currentState?.refresh(recordHistory: false);
    }
  }

  List<HostModel> _filteredHosts() {
    final q = _inventoryQuery.trim().toLowerCase();
    final list = widget.controller.hosts.where((h) {
      if (_favOnly && !h.favorite) return false;
      if (q.isEmpty) return true;
      return h.name.toLowerCase().contains(q) ||
          h.address.toLowerCase().contains(q) ||
          h.username.toLowerCase().contains(q) ||
          h.group.toLowerCase().contains(q);
    }).toList();

    list.sort((a, b) {
      if (a.favorite != b.favorite) return a.favorite ? -1 : 1;
      final aUsed = a.lastUsedAt ?? '';
      final bUsed = b.lastUsedAt ?? '';
      if (aUsed != bUsed) return bUsed.compareTo(aUsed);
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return list;
  }

  List<TerminalPaneState> _runningTerminals() {
    final q = _inventoryQuery.trim().toLowerCase();
    return widget.controller.allSshPanes.where((pane) {
      if (pane.state != 'running') return false;
      if (q.isEmpty) return true;
      return pane.title.toLowerCase().contains(q) ||
          pane.address.toLowerCase().contains(q) ||
          pane.username.toLowerCase().contains(q);
    }).toList();
  }

  Future<void> _openQuickConnectDialog() async {
    await showDialog<bool>(
      context: context,
      animationStyle: OrbitMotion.animationStyleOf(context),
      builder: (_) => _QuickSftpConnectDialog(controller: widget.controller),
    );
  }

  Future<void> _pickAndUploadFiles({String? targetDir}) async {
    final paths = await pickSftpUploadFiles();
    if (paths.isEmpty) return;
    await _uploadLocalPaths(paths, targetDir: targetDir);
  }

  Future<void> _pickAndUploadFolder({String? targetDir}) async {
    final dir = await pickSftpUploadFolder();
    if (dir == null || dir.isEmpty) {
      if (isMobilePlatform) {
        widget.controller.showNotice('移动端暂不支持文件夹整传，请使用“上传文件”多选');
      }
      return;
    }
    await _uploadLocalPaths([dir], targetDir: targetDir);
  }

  Future<void> _uploadLocalPaths(List<String> paths, {String? targetDir}) async {
    if (paths.isEmpty) return;
    setState(() => _actionError = null);
    try {
      await widget.controller.sftpTabUploadLocalPaths(paths, targetRemoteDir: targetDir);
    } catch (e) {
      if (mounted) {
        setState(() => _actionError = e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _downloadEntries(
    List<SftpEntryModel> entries, {
    String? explicitLocalDir,
    bool forcePicker = false,
  }) async {
    if (entries.isEmpty) return;
    String? dir = explicitLocalDir;
    if (dir == null || dir.isEmpty) {
      final visiblePath = _localPaneKey.currentState?.currentPath;
      if (!forcePicker && visiblePath != null && visiblePath.isNotEmpty) {
        dir = visiblePath;
      } else {
        dir = await resolveSftpDownloadDirectory();
      }
    }
    if (dir == null || dir.isEmpty) return;
    if (isMobilePlatform) {
      widget.controller.showNotice('文件将下载至：$dir');
    }
    setState(() => _actionError = null);
    try {
      await widget.controller.sftpTabDownloadEntries(entries, dir);
    } catch (e) {
      if (mounted) {
        setState(() => _actionError = e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _openPreview(
    SftpTabState tab,
    SftpEntryModel entry, {
    bool tailMode = false,
  }) async {
    final sftpId = tab.sftpSessionId;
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
      hint: '输入目录名称',
      confirmLabel: widget.controller.strings.t('common.confirm'),
    );
    if (name != null && name.trim().isNotEmpty) {
      setState(() => _actionError = null);
      try {
        await widget.controller.sftpTabMkdir(name);
      } catch (e) {
        if (mounted) {
          setState(() => _actionError = e.toString().replaceFirst('Exception: ', ''));
        }
      }
    }
  }

  Future<void> _promptCreateFile(SftpTabState tab) async {
    final name = await promptSftpTextDialog(
      context,
      title: widget.controller.strings.t('sftp.newFile'),
      hint: '例如 nginx.conf、.env 或 script.sh',
      confirmLabel: widget.controller.strings.t('common.confirm'),
    );
    if (name != null && name.trim().isNotEmpty) {
      setState(() => _actionError = null);
      try {
        final created = await widget.controller.sftpTabCreateFile(name);
        if (mounted && created != null) {
          await _openPreview(tab, created);
        }
      } catch (e) {
        if (mounted) {
          setState(() => _actionError = e.toString().replaceFirst('Exception: ', ''));
        }
      }
    }
  }

  Future<void> _promptCreateSymlink({String initialTarget = ''}) async {
    final res = await promptSftpSymlinkDialog(context, initialTarget: initialTarget);
    if (res != null) {
      setState(() => _actionError = null);
      try {
        await widget.controller.sftpTabCreateSymlink(res.linkName, res.targetPath);
      } catch (e) {
        if (mounted) {
          setState(() => _actionError = e.toString().replaceFirst('Exception: ', ''));
        }
      }
    }
  }

  Future<void> _promptRename(SftpEntryModel entry) async {
    final nextName = await promptSftpTextDialog(
      context,
      title: '${widget.controller.strings.t('sftp.rename')} · ${entry.name}',
      hint: '输入新名称',
      initialValue: entry.name,
      confirmLabel: widget.controller.strings.t('common.save'),
    );
    if (nextName != null && nextName.trim().isNotEmpty && nextName.trim() != entry.name) {
      setState(() => _actionError = null);
      try {
        await widget.controller.sftpTabRename(entry, nextName);
      } catch (e) {
        if (mounted) {
          setState(() => _actionError = e.toString().replaceFirst('Exception: ', ''));
        }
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
      setState(() => _actionError = null);
      try {
        await widget.controller.sftpTabChmod(entry, nextMode);
      } catch (e) {
        if (mounted) {
          setState(() => _actionError = e.toString().replaceFirst('Exception: ', ''));
        }
      }
    }
  }

  Future<void> _promptDelete(List<SftpEntryModel> targets) async {
    if (targets.isEmpty) return;
    final c = context.orbit;
    final s = widget.controller.strings;
    final ok = await showDialog<bool>(
      context: context,
      animationStyle: OrbitMotion.animationStyleOf(context),
      builder: (ctx) => AlertDialog(
        title: const Text('确认删除远端项？'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Text(
            targets.length == 1
                ? (targets.first.isDirLike
                    ? '确定递归删除目录 "${targets.first.name}" 及其下全部内容吗？此操作不可恢复。'
                    : '确定删除 "${targets.first.name}" 吗？此操作不可恢复。')
                : '确定删除所选的 ${targets.length} 个远端项目吗？此操作不可恢复。',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.t('common.cancel')),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: ElevatedButton.styleFrom(backgroundColor: c.seal, foregroundColor: Colors.white),
            child: Text(s.t('common.delete')),
          ),
        ],
      ),
    );
    if (ok == true) {
      setState(() => _actionError = null);
      try {
        await widget.controller.sftpTabDelete(targets);
        if (mounted) {
          setState(() {
            _selectedPaths.clear();
            _lastSelectedPath = '';
          });
        }
      } catch (e) {
        if (mounted) {
          setState(() => _actionError = e.toString().replaceFirst('Exception: ', ''));
        }
      }
    }
  }

  Future<void> _openRowContextMenu(
    TapDownDetails details,
    SftpTabState activeTab,
    SftpEntryModel entry,
    List<SftpEntryModel> visibleEntries,
  ) async {
    _tapTracker.reset();
    if (!_selectedPaths.contains(entry.path)) {
      setState(() {
        _selectedPaths
          ..clear()
          ..add(entry.path);
        _lastSelectedPath = entry.path;
      });
    }
    final selectedItems = visibleEntries.where((e) => _selectedPaths.contains(e.path)).toList();
    final targets = selectedItems.isNotEmpty ? selectedItems : [entry];

    final s = widget.controller.strings;
    final pos = details.globalPosition;
    final dualActive = _localPaneKey.currentState != null;
    final menuPath = activeTab.currentPath;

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
            dualActive
                ? '${s.t('sftp.downloadToLocal')} (${targets.length})'
                : (targets.length > 1
                    ? '${s.t('sftp.download')} (${targets.length})'
                    : s.t('sftp.download')),
          ),
        ),
        if (dualActive)
          PopupMenuItem(value: 'downloadPicker', child: Text('${s.t('sftp.download')} (另存为...)')),
        if (targets.length == 1) ...[
          PopupMenuItem(value: 'rename', child: Text(s.t('sftp.rename'))),
          PopupMenuItem(value: 'chmod', child: Text(s.t('sftp.chmod'))),
          PopupMenuItem(value: 'symlink', child: Text(s.t('sftp.newSymlink'))),
        ],
        const PopupMenuDivider(),
        if (targets.length == 1 && entry.isDirLike) ...[
          PopupMenuItem(value: 'openTerm', child: Text(s.t('sftp.openTermHere'))),
          if (widget.controller.focusedPane != null)
            PopupMenuItem(value: 'cdTerm', child: Text(s.t('sftp.cdTermHere'))),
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
        widget.controller.activeSftpTab != activeTab ||
        activeTab.currentPath != menuPath) {
      return;
    }
    switch (action) {
      case 'openDirectory':
        await _activateEntry(activeTab, entry);
        break;
      case 'preview':
        await _openPreview(activeTab, entry);
        break;
      case 'tail':
        await _openPreview(activeTab, entry, tailMode: true);
        break;
      case 'editExternal':
        if (activeTab.sftpSessionId != null) {
          try {
            await widget.controller.openSftpEntryInExternalEditor(
              sftpSessionId: activeTab.sftpSessionId!,
              sessionTitle: activeTab.title,
              entry: entry,
            );
          } catch (e) {
            if (mounted) {
              setState(() => _actionError = e.toString().replaceFirst('Exception: ', ''));
            }
          }
        }
        break;
      case 'download':
        await _downloadEntries(targets);
        break;
      case 'downloadPicker':
        await _downloadEntries(targets, forcePicker: true);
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
      case 'openTerm':
        await widget.controller.openTerminalAtRemotePath(
          host: activeTab.host,
          sshSessionId: activeTab.sshSessionId,
          remotePath: entry.path,
        );
        break;
      case 'cdTerm':
        await widget.controller.cdFocusedTerminalTo(entry.path);
        break;
      case 'copyPath':
        final copied = targets.map((e) => e.path).join('\n');
        await Clipboard.setData(ClipboardData(text: copied));
        widget.controller.showNotice('已复制路径');
        break;
      case 'delete':
        await _promptDelete(targets);
        break;
    }
  }

  void _tapEntry(SftpTabState tab, SftpEntryModel entry, List<SftpEntryModel> visibleEntries) {
    if (_tapTracker.isDoubleTap(entry.path)) {
      unawaited(_activateEntry(tab, entry));
      return;
    }
    _tableFocusNode.requestFocus();
    final hw = HardwareKeyboard.instance;
    final shift = hw.isShiftPressed;
    final ctrl = hw.isControlPressed || hw.isMetaPressed;

    setState(() {
      if (shift && _lastSelectedPath.isNotEmpty) {
        final fromIdx = visibleEntries.indexWhere((e) => e.path == _lastSelectedPath);
        final toIdx = visibleEntries.indexWhere((e) => e.path == entry.path);
        if (fromIdx >= 0 && toIdx >= 0) {
          if (!ctrl) _selectedPaths.clear();
          final start = fromIdx < toIdx ? fromIdx : toIdx;
          final end = fromIdx > toIdx ? fromIdx : toIdx;
          for (var i = start; i <= end; i++) {
            _selectedPaths.add(visibleEntries[i].path);
          }
          return;
        }
      }
      if (ctrl) {
        if (_selectedPaths.contains(entry.path)) {
          _selectedPaths.remove(entry.path);
        } else {
          _selectedPaths.add(entry.path);
        }
      } else {
        _selectedPaths
          ..clear()
          ..add(entry.path);
      }
      _lastSelectedPath = entry.path;
    });
  }

  void _toggleRowCheckbox(SftpEntryModel entry) {
    _tapTracker.reset();
    _tableFocusNode.requestFocus();
    setState(() {
      if (_selectedPaths.contains(entry.path)) {
        _selectedPaths.remove(entry.path);
      } else {
        _selectedPaths.add(entry.path);
      }
      _lastSelectedPath = entry.path;
    });
  }

  void _toggleSelectAll(List<SftpEntryModel> visibleEntries) {
    _tapTracker.reset();
    setState(() {
      if (visibleEntries.isNotEmpty &&
          visibleEntries.every((e) => _selectedPaths.contains(e.path))) {
        _selectedPaths.clear();
        _lastSelectedPath = '';
      } else {
        _selectedPaths
          ..clear()
          ..addAll(visibleEntries.map((e) => e.path));
        _lastSelectedPath = visibleEntries.isNotEmpty ? visibleEntries.first.path : '';
      }
    });
  }

  Future<void> _activateEntry(SftpTabState tab, SftpEntryModel entry) async {
    if (entry.isDirLike) {
      await widget.controller.refreshSftpTab(tabId: tab.tabId, path: entry.path);
    } else if (shouldOpenInPreviewOnDoubleTap(entry)) {
      await _openPreview(tab, entry);
    } else {
      await _downloadEntries([entry]);
    }
  }

  KeyEventResult _onTableKeyEvent(
    FocusNode node,
    KeyEvent event,
    SftpTabState? activeTab,
    List<SftpEntryModel> visibleEntries,
  ) {
    if (!node.hasPrimaryFocus) return KeyEventResult.ignored;
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (activeTab == null || activeTab.state != 'running') return KeyEventResult.ignored;
    if (widget.controller.hasConflictsForSession(activeTab.sftpSessionId)) {
      return KeyEventResult.ignored;
    }

    final hw = HardwareKeyboard.instance;
    final ctrl = hw.isControlPressed || hw.isMetaPressed;
    final alt = hw.isAltPressed;
    final key = event.logicalKey;

    if (alt && key == LogicalKeyboardKey.arrowLeft) {
      unawaited(widget.controller.sftpTabGoBack(activeTab.tabId));
      return KeyEventResult.handled;
    }
    if (alt && key == LogicalKeyboardKey.arrowRight) {
      unawaited(widget.controller.sftpTabGoForward(activeTab.tabId));
      return KeyEventResult.handled;
    }
    if (ctrl && key == LogicalKeyboardKey.keyA) {
      _toggleSelectAll(visibleEntries);
      return KeyEventResult.handled;
    }
    if (ctrl && key == LogicalKeyboardKey.keyC) {
      final chosen = visibleEntries.where((e) => _selectedPaths.contains(e.path)).toList();
      if (chosen.isNotEmpty) {
        unawaited(Clipboard.setData(ClipboardData(text: chosen.map((e) => e.path).join('\n'))));
        widget.controller.showNotice('已复制 ${chosen.length} 条路径');
        return KeyEventResult.handled;
      }
    }
    if (key == LogicalKeyboardKey.backspace) {
      unawaited(widget.controller.refreshSftpTab(tabId: activeTab.tabId, path: activeTab.parentPath));
      return KeyEventResult.handled;
    }

    if ((key == LogicalKeyboardKey.arrowDown ||
            key == LogicalKeyboardKey.arrowUp ||
            key == LogicalKeyboardKey.home ||
            key == LogicalKeyboardKey.end) &&
        visibleEntries.isNotEmpty) {
      final curIdx = visibleEntries.indexWhere((e) => e.path == _lastSelectedPath);
      int nextIdx;
      if (key == LogicalKeyboardKey.home) {
        nextIdx = 0;
      } else if (key == LogicalKeyboardKey.end) {
        nextIdx = visibleEntries.length - 1;
      } else {
        final delta = key == LogicalKeyboardKey.arrowDown ? 1 : -1;
        nextIdx = curIdx < 0
            ? (delta > 0 ? 0 : visibleEntries.length - 1)
            : (curIdx + delta).clamp(0, visibleEntries.length - 1);
      }
      final next = visibleEntries[nextIdx];
      setState(() {
        if (!hw.isShiftPressed) _selectedPaths.clear();
        _selectedPaths.add(next.path);
        _lastSelectedPath = next.path;
      });
      return KeyEventResult.handled;
    }

    final chosen = visibleEntries.where((e) => _selectedPaths.contains(e.path)).toList();
    if (key == LogicalKeyboardKey.enter && chosen.length == 1) {
      _tapTracker.reset();
      unawaited(_activateEntry(activeTab, chosen.first));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.space && chosen.length == 1 && !chosen.first.isDirLike) {
      unawaited(_openPreview(activeTab, chosen.first));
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

  Future<void> _revealLocalFile(String localPath) async {
    if (localPath.isEmpty) return;
    if (isMobilePlatform) {
      await Clipboard.setData(ClipboardData(text: localPath));
      widget.controller.showNotice('已保存至：$localPath（路径已复制）');
      return;
    }
    try {
      if (Platform.isWindows) {
        if (File(localPath).existsSync()) {
          await Process.run('explorer.exe', ['/select,', localPath]);
        } else {
          await Process.run('explorer.exe', [p.dirname(localPath)]);
        }
      } else if (Platform.isMacOS) {
        await Process.run('open', ['-R', localPath]);
      } else if (Platform.isLinux) {
        await Process.run('xdg-open', [p.dirname(localPath)]);
      }
    } catch (_) {
      // Ignore if file manager launch is unavailable.
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ctrl = widget.controller;
    final s = ctrl.strings;
    final activeTab = ctrl.activeSftpTab;
    final visibleEntries =
        activeTab != null ? ctrl.visibleEntriesForSftpTab(activeTab) : const <SftpEntryModel>[];

    final contextKey = '${activeTab?.tabId ?? ''}:${activeTab?.currentPath ?? ''}';
    if (_lastContextKey != contextKey) {
      if (activeTab != null) {
        final nextTabIdx = ctrl.sftpTabs.indexOf(activeTab);
        if (_lastMotionTabId != null && _lastMotionTabId != activeTab.tabId && nextTabIdx >= 0) {
          _motionAxis = Axis.horizontal;
          _motionDir = nextTabIdx >= _lastMotionTabIdx ? 1 : -1;
        } else if (_lastMotionTabId == activeTab.tabId &&
            _lastMotionPath.isNotEmpty &&
            _lastMotionPath != activeTab.currentPath) {
          _motionAxis = Axis.vertical;
          _motionDir = sftpDirectoryDirection(_lastMotionPath, activeTab.currentPath);
        }
        _lastMotionTabId = activeTab.tabId;
        if (nextTabIdx >= 0) _lastMotionTabIdx = nextTabIdx;
        _lastMotionPath = activeTab.currentPath;
      }
      _lastContextKey = contextKey;
      _tapTracker.reset();
      _selectedPaths.clear();
      _lastSelectedPath = '';
      _actionError = null;
      _pathJumpCtrl.clear();
      if (_filterCtrl.text != ctrl.sftpPageFilter) {
        _filterCtrl.text = ctrl.sftpPageFilter;
      }
    }

    final selectedEntries = visibleEntries.where((e) => _selectedPaths.contains(e.path)).toList();
    final allSelected =
        visibleEntries.isNotEmpty && selectedEntries.length == visibleEntries.length;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 760;
        final stageColumn = LayoutBuilder(builder: (context, stageConstraints) {
          const padding = EdgeInsets.fromLTRB(10, 8, 10, 6);
          const dividerWidth = 8.0;
          const minLocalWidth = 320.0;
          const minRemoteWidth = 380.0;
          final paneSpace = stageConstraints.maxWidth - padding.horizontal - dividerWidth;
          final dualPane = !compact && isDesktopPlatform && ctrl.preferences.sftpDualPane &&
              paneSpace >= minLocalWidth + minRemoteWidth;
          final compactBrowser = !dualPane && stageConstraints.maxWidth < 760;

          final remoteStage = compact && !_sidebarCollapsed
              ? _buildInventorySidebar(
                  c,
                  ctrl,
                  s,
                  width: double.infinity,
                  onConnected: () => setState(() => _sidebarCollapsed = true),
                )
              : activeTab == null
                  ? _buildEmptyStage(c, s)
                  : _buildActiveBrowser(
                      c,
                      ctrl,
                      s,
                      activeTab,
                      visibleEntries,
                      selectedEntries,
                      allSelected,
                      compact: compactBrowser,
                      dualPane: dualPane,
                    );

          return Column(
            children: [
              _buildStageTopBar(c, ctrl, s, activeTab, compact: compact),
              Expanded(
                child: dualPane
                    ? Padding(
                        padding: padding,
                        child: Row(
                          children: [
                            SizedBox(
                              width: (paneSpace * _dualPaneRatio).clamp(minLocalWidth, paneSpace - minRemoteWidth),
                              child: SftpLocalExplorerPane(
                                key: _localPaneKey,
                                controller: ctrl,
                                initialPath: _activeLocalDir.isEmpty ? null : _activeLocalDir,
                                remoteReady:
                                    activeTab != null && activeTab.state == 'running',
                                onUploadToRemote: (paths) => _uploadLocalPaths(paths),
                                onDownloadFromRemoteDrop: (entries, localDir) =>
                                    _downloadEntries(entries, explicitLocalDir: localDir),
                                onDirectoryChanged: (dir) => _activeLocalDir = dir,
                              ),
                            ),
                            MouseRegion(
                              cursor: SystemMouseCursors.resizeColumn,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onHorizontalDragUpdate: (d) {
                                  setState(() {
                                    _dualPaneRatio = (_dualPaneRatio +
                                            d.delta.dx / paneSpace)
                                        .clamp(0.26, 0.68);
                                  });
                                },
                                child: SizedBox(
                                  width: dividerWidth,
                                  child: Center(
                                    child: Container(
                                      width: 2,
                                      height: 36,
                                      color: c.borderControl,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Expanded(child: remoteStage),
                          ],
                        ),
                      )
                    : remoteStage,
              ),
              ListenableBuilder(
                listenable: ctrl.transferUpdates,
                builder: (context, child) => ctrl.transfers.isNotEmpty
                    ? _buildTransferQueue(c, ctrl, s, compact: stageConstraints.maxWidth < 760)
                    : const SizedBox.shrink(),
              ),
            ],
          );
        });

        if (compact) {
          return Container(color: c.appBg, child: stageColumn);
        }

        return Listener(
          onPointerDown: (ev) {
            if (activeTab == null) return;
            if (ev.buttons == kBackMouseButton) {
              ctrl.sftpTabGoBack(activeTab.tabId);
            } else if (ev.buttons == kForwardMouseButton) {
              ctrl.sftpTabGoForward(activeTab.tabId);
            }
          },
          child: Container(
            color: c.appBg,
            child: Row(
              children: [
                ClipRect(
                  child: AnimatedSize(
                    duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                    curve: OrbitMotion.out,
                    alignment: Alignment.centerLeft,
                    child: _sidebarCollapsed
                        ? const SizedBox.shrink()
                        : _buildInventorySidebar(c, ctrl, s),
                  ),
                ),
                Expanded(child: stageColumn),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildInventorySidebar(
    OrbitColorTokens c,
    WorkbenchController ctrl,
    OrbitStrings s, {
    double width = 286,
    VoidCallback? onConnected,
  }) {
    final terminals = _runningTerminals();
    final sshHosts = _filteredHosts();

    return Container(
      width: width,
      decoration: BoxDecoration(
        color: c.surface1,
        border: Border(right: BorderSide(color: c.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: c.border)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.t('filesPage.eyebrow'),
                  style: TextStyle(
                    color: c.accentPrimary,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 1.2,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  s.t('filesPage.title'),
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(fontSize: 17),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: widget.onNewHost,
                        icon: const Icon(LucideIcons.plus, size: 13),
                        label: Text(s.t('filesPage.addHost'), style: const TextStyle(fontSize: 12)),
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                          minimumSize: const Size(0, 30),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _openQuickConnectDialog,
                        icon: Icon(LucideIcons.zap, size: 13, color: c.accentSecondary),
                        label: Text(
                          s.t('filesPage.quickConnect'),
                          style: TextStyle(fontSize: 12, color: c.textPrimary),
                        ),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                          minimumSize: const Size(0, 30),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 32,
                        child: OrbitFocusRing(
                          child: TextField(
                            onChanged: (v) => setState(() => _inventoryQuery = v),
                            style: TextStyle(color: c.textPrimary, fontSize: 12),
                            decoration: InputDecoration(
                              hintText: s.t('filesPage.searchPlaceholder'),
                              prefixIcon: Icon(LucideIcons.search, size: 13, color: c.textMuted),
                              prefixIconConstraints:
                                  const BoxConstraints(minWidth: 30, minHeight: 30),
                              contentPadding:
                                  const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    OrbitToolbarButton(
                      icon: LucideIcons.star,
                      tooltip: s.t('filesPage.favoritesOnly'),
                      active: _favOnly,
                      height: 32,
                      onTap: () => setState(() => _favOnly = !_favOnly),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(10),
              children: [
                if (terminals.isNotEmpty) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 2, 4, 6),
                    child: Text(
                      '${s.t('filesPage.terminalsGroup')} (${terminals.length})',
                      style: TextStyle(
                        color: c.textMuted,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.4,
                      ),
                    ),
                  ),
                  for (final pane in terminals)
                    _InventoryCard(
                      badge: 'MUX',
                      badgeColor: c.accentSecondary,
                      title: pane.title,
                      endpoint: '${pane.username}@${pane.address}:${pane.port}',
                      connectLabel: s.t('filesPage.attachBtn'),
                      onConnect: () {
                        onConnected?.call();
                        ctrl.openSftpTabFromTerminal(pane);
                      },
                    ),
                  const SizedBox(height: 12),
                ],
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 2, 4, 6),
                  child: Text(
                    '${s.t('filesPage.sshHostsGroup')} (${sshHosts.length})',
                    style: TextStyle(
                      color: c.textMuted,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.4,
                    ),
                  ),
                ),
                if (sshHosts.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text(
                      s.t('filesPage.noSshHosts'),
                      style: TextStyle(color: c.textMuted, fontSize: 12),
                    ),
                  )
                else
                  for (final host in sshHosts)
                    _InventoryCard(
                      badge: 'SFTP',
                      badgeColor: c.accentPrimary,
                      title: host.name,
                      endpoint: '${host.username}@${host.address}:${host.port}',
                      favorite: host.favorite,
                      hasSecrets: host.hasPassword || host.auth == 'agent',
                      connectLabel: s.t('filesPage.connectBtn'),
                      onConnect: () {
                        onConnected?.call();
                        ctrl.openSftpHostTab(host);
                      },
                      onEdit: () => widget.onEditHost(host),
                    ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStageTopBar(
    OrbitColorTokens c,
    WorkbenchController ctrl,
    OrbitStrings s,
    SftpTabState? activeTab, {
    required bool compact,
  }) {
    return Container(
      height: 42,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: c.surface1,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: Row(
        children: [
          _ActionBtn(
            icon: _sidebarCollapsed ? LucideIcons.panelLeftOpen : LucideIcons.panelLeftClose,
            tooltip: _sidebarCollapsed ? '展开服务器栏' : '收起服务器栏',
            onTap: () => setState(() => _sidebarCollapsed = !_sidebarCollapsed),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: ctrl.sftpTabs.isEmpty
                ? const SizedBox.shrink()
                : ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    itemCount: ctrl.sftpTabs.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 6),
                    itemBuilder: (context, idx) {
                      final tab = ctrl.sftpTabs[idx];
                      final selected = activeTab?.tabId == tab.tabId;
                      final dotColor = switch (tab.state) {
                        'running' => c.success,
                        'connecting' => c.warning,
                        'error' => c.error,
                        _ => c.textMuted,
                      };
                      return OrbitPressable(
                        pressScale: 0.96,
                        haptic: OrbitHaptic.selection,
                        onTap: () {
                          if (compact && !_sidebarCollapsed) {
                            setState(() => _sidebarCollapsed = true);
                          }
                          ctrl.activateSftpTab(tab.tabId);
                        },
                        builder: (context, hovered, press) {
                          final lit = hovered || press > 0.12;
                          return AnimatedContainer(
                            duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                            curve: OrbitMotion.out,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color: selected
                                  ? c.accentPrimarySoft
                                  : (lit ? c.surface2 : c.appBg),
                              borderRadius: BorderRadius.circular(5),
                              border: Border.all(
                                color: selected
                                    ? c.accentPrimary
                                    : (lit ? c.accentPrimaryRing : c.borderControl),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                AnimatedContainer(
                                  duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                                  curve: OrbitMotion.out,
                                  width: selected ? 7 : 6,
                                  height: selected ? 7 : 6,
                                  decoration: BoxDecoration(
                                    color: dotColor,
                                    shape: BoxShape.circle,
                                    boxShadow: tab.state == 'running'
                                        ? [
                                            BoxShadow(
                                              color: dotColor.withValues(alpha: 0.5),
                                              blurRadius: 5,
                                            ),
                                          ]
                                        : const [],
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  tab.ownsSshSession ? 'SFTP' : 'MUX',
                                  style: TextStyle(
                                    color: c.accentSecondary,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    fontFamily: 'JetBrains Mono',
                                  ),
                                ),
                                const SizedBox(width: 6),
                                ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 160),
                                  child: Text(
                                    tab.title,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: c.textPrimary,
                                      fontSize: 12,
                                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                                    ),
                                  ),
                                ),
                                if (ctrl.hasConflictsForSession(tab.sftpSessionId)) ...[
                                  const SizedBox(width: 5),
                                  Tooltip(
                                    message: '有文件冲突待确认',
                                    child: Icon(
                                      LucideIcons.fileWarning,
                                      size: 12,
                                      color: c.warning,
                                    ),
                                  ),
                                ],
                                const SizedBox(width: 6),
                                OrbitPressable(
                                  pressScale: 0.85,
                                  haptic: OrbitHaptic.selection,
                                  onTap: () => ctrl.closeSftpTab(tab.tabId),
                                  builder: (_, closeHover, _) => Padding(
                                    padding: const EdgeInsets.all(2),
                                    child: Icon(
                                      LucideIcons.x,
                                      size: 12,
                                      color: closeHover ? c.error : c.textMuted,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      );
                    },
                  ),
          ),
          if (!compact && isDesktopPlatform) ...[
            const SizedBox(width: 6),
            _ActionBtn(
              icon: LucideIcons.columns2,
              label: s.t('sftp.dualPane'),
              active: ctrl.preferences.sftpDualPane,
              onTap: () => ctrl.updatePreferences(
                ctrl.preferences.copyWith(sftpDualPane: !ctrl.preferences.sftpDualPane),
              ),
            ),
          ],
          if (!compact) ...[
            const SizedBox(width: 6),
            _ActionBtn(
              icon: LucideIcons.settings,
              label: s.t('filesPage.openSettings'),
              onTap: () => ctrl.setPage(OrbitPage.settings),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildEmptyStage(OrbitColorTokens c, OrbitStrings s) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: c.accentPrimarySoft,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: c.accentPrimaryRing),
                  boxShadow: [
                    BoxShadow(
                      color: c.accentPrimary.withValues(alpha: 0.14),
                      blurRadius: 16,
                    ),
                  ],
                ),
                child: Icon(LucideIcons.hardDrive, size: 28, color: c.accentPrimary),
              ),
              const SizedBox(height: 16),
              Text(
                s.t('filesPage.emptyStageTitle'),
                style: TextStyle(
                  color: c.textPrimary,
                  fontSize: 19,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                s.t('filesPage.emptyStageDesc'),
                textAlign: TextAlign.center,
                style: TextStyle(color: c.textMuted, fontSize: 13, height: 1.5),
              ),
              const SizedBox(height: 18),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  ElevatedButton.icon(
                    onPressed: widget.onNewHost,
                    icon: const Icon(LucideIcons.plus, size: 14),
                    label: Text(s.t('filesPage.openAddBtn')),
                  ),
                  OutlinedButton.icon(
                    onPressed: _openQuickConnectDialog,
                    icon: Icon(LucideIcons.zap, size: 14, color: c.accentSecondary),
                    label: Text(
                      s.t('filesPage.openQuickBtn'),
                      style: TextStyle(color: c.textPrimary),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildActiveBrowser(
    OrbitColorTokens c,
    WorkbenchController ctrl,
    OrbitStrings s,
    SftpTabState activeTab,
    List<SftpEntryModel> visibleEntries,
    List<SftpEntryModel> selectedEntries,
    bool allSelected, {
    required bool compact,
    required bool dualPane,
  }) {
    final running = activeTab.state == 'running';
    final crumbs = _buildBreadcrumbs(activeTab.currentPath);
    final bannerError = _actionError ?? activeTab.error;
    final bmKey = activeTab.bookmarkGroupKey;
    final bookmarks = ctrl.bookmarksForKey(bmKey);
    final isBookmarked = ctrl.isPathBookmarked(bmKey, activeTab.currentPath);

    Widget browserContent = Stack(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            dualPane ? 2 : (compact ? 10 : 14),
            dualPane ? 0 : 10,
            dualPane ? 2 : (compact ? 10 : 14),
            dualPane ? 0 : 10,
          ),
          child: Column(
            children: [
              // Toolbar Row 1: Back / Forward / Up / Home / Breadcrumbs / Bookmarks / Path Jump
              Row(
                children: [
                  _ActionBtn(
                    icon: LucideIcons.arrowLeft,
                    tooltip: '${s.t('sftp.back')} (Alt+←)',
                    enabled: running && activeTab.canGoBack,
                    onTap: () => ctrl.sftpTabGoBack(activeTab.tabId),
                  ),
                  const SizedBox(width: 4),
                  _ActionBtn(
                    icon: LucideIcons.arrowRight,
                    tooltip: '${s.t('sftp.forward')} (Alt+→)',
                    enabled: running && activeTab.canGoForward,
                    onTap: () => ctrl.sftpTabGoForward(activeTab.tabId),
                  ),
                  const SizedBox(width: 4),
                  _ActionBtn(
                    icon: LucideIcons.arrowUp,
                    tooltip: s.t('sftp.up'),
                    enabled: running,
                    onTap: () => ctrl.refreshSftpTab(
                      tabId: activeTab.tabId,
                      path: activeTab.parentPath,
                    ),
                  ),
                  const SizedBox(width: 4),
                  _ActionBtn(
                    icon: LucideIcons.home,
                    tooltip: s.t('sftp.home'),
                    enabled: running,
                    onTap: () => ctrl.refreshSftpTab(tabId: activeTab.tabId, path: '~'),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (var i = 0; i < crumbs.length; i++) ...[
                            if (i > 0)
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 2),
                                child: Icon(
                                  LucideIcons.chevronRight,
                                  size: 12,
                                  color: c.textMuted,
                                ),
                              ),
                            InkWell(
                              onTap: running
                                  ? () => ctrl.refreshSftpTab(
                                        tabId: activeTab.tabId,
                                        path: crumbs[i].path,
                                      )
                                  : null,
                              borderRadius: BorderRadius.circular(4),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                                decoration: BoxDecoration(
                                  color: i == crumbs.length - 1 ? c.surface2 : Colors.transparent,
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(color: c.borderSubtle),
                                ),
                                child: Text(
                                  crumbs[i].label,
                                  style: TextStyle(
                                    color: i == crumbs.length - 1
                                        ? c.textPrimary
                                        : c.textSecondary,
                                    fontSize: 12,
                                    fontFamily: 'JetBrains Mono',
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  PopupMenuButton<String>(
                    popUpAnimationStyle: OrbitMotion.animationStyleOf(context),
                    tooltip: s.t('sftp.bookmarks'),
                    enabled: running,
                    icon: Icon(
                      LucideIcons.bookmark,
                      size: 14,
                      color: isBookmarked ? c.accentPrimary : c.textSecondary,
                    ),
                    onSelected: (val) {
                      if (val == '__toggle__') {
                        ctrl.toggleSftpBookmark(bmKey, activeTab.currentPath);
                      } else {
                        ctrl.refreshSftpTab(tabId: activeTab.tabId, path: val);
                      }
                    },
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: '__toggle__',
                        child: Text(
                          isBookmarked ? s.t('sftp.bookmarkRemove') : s.t('sftp.bookmarkAdd'),
                        ),
                      ),
                      if (bookmarks.isNotEmpty) const PopupMenuDivider(),
                      for (final bp in bookmarks)
                        PopupMenuItem(
                          value: bp,
                          child: Text(
                            bp,
                            style: const TextStyle(fontFamily: 'JetBrains Mono', fontSize: 12),
                          ),
                        ),
                    ],
                  ),
                  if (!compact && !dualPane) ...[
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 210,
                      height: 30,
                      child: OrbitFocusRing(
                        child: TextField(
                          controller: _pathJumpCtrl,
                          enabled: running,
                          onSubmitted: (v) {
                            final target = v.trim().isEmpty ? activeTab.currentPath : v.trim();
                            ctrl.refreshSftpTab(tabId: activeTab.tabId, path: target);
                          },
                          style: TextStyle(
                            color: c.textPrimary,
                            fontSize: 12,
                            fontFamily: 'JetBrains Mono',
                          ),
                          decoration: InputDecoration(
                            hintText: activeTab.currentPath.isNotEmpty
                                ? activeTab.currentPath
                                : s.t('filesPage.pathPlaceholder'),
                            contentPadding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _ActionBtn(
                      label: s.t('filesPage.goPath'),
                      enabled: running,
                      onTap: () {
                        final v = _pathJumpCtrl.text.trim();
                        ctrl.refreshSftpTab(
                          tabId: activeTab.tabId,
                          path: v.isEmpty ? activeTab.currentPath : v,
                        );
                      },
                    ),
                  ],
                ],
              ),
              if (compact) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 30,
                        child: OrbitFocusRing(
                          child: TextField(
                            controller: _pathJumpCtrl,
                            enabled: running,
                            onSubmitted: (v) {
                              final target = v.trim().isEmpty ? activeTab.currentPath : v.trim();
                              ctrl.refreshSftpTab(tabId: activeTab.tabId, path: target);
                            },
                            style: TextStyle(
                              color: c.textPrimary,
                              fontSize: 12,
                              fontFamily: 'JetBrains Mono',
                            ),
                            decoration: InputDecoration(
                              hintText: activeTab.currentPath.isNotEmpty
                                  ? activeTab.currentPath
                                  : s.t('filesPage.pathPlaceholder'),
                              contentPadding:
                                  const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _ActionBtn(
                      label: s.t('filesPage.goPath'),
                      enabled: running,
                      onTap: () {
                        final v = _pathJumpCtrl.text.trim();
                        ctrl.refreshSftpTab(
                          tabId: activeTab.tabId,
                          path: v.isEmpty ? activeTab.currentPath : v,
                        );
                      },
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 8),
              // Toolbar Row 2: Actions + Terminal Sync + Disk Space + Filter
              LayoutBuilder(
                builder: (context, rowBox) {
                  final denseBar = compact || dualPane || rowBox.maxWidth < 1140;
                  if (denseBar) {
                    return Align(
                      alignment: Alignment.centerLeft,
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          _ActionBtn(
                            icon: LucideIcons.refreshCw,
                            tooltip: s.t('sftp.refresh'),
                            enabled: running && !activeTab.loading,
                            onTap: () => ctrl.refreshSftpTab(
                              tabId: activeTab.tabId,
                              path: activeTab.currentPath,
                            ),
                          ),
                          _ActionBtn(
                            icon: LucideIcons.filePlus,
                            tooltip: s.t('sftp.newFile'),
                            enabled: running,
                            onTap: () => _promptCreateFile(activeTab),
                          ),
                          _ActionBtn(
                            icon: LucideIcons.folderPlus,
                            tooltip: s.t('sftp.newFolder'),
                            enabled: running,
                            onTap: _promptMkdir,
                          ),
                          _ActionBtn(
                            icon: LucideIcons.upload,
                            label: compact ? s.t('sftp.uploadFiles') : null,
                            tooltip: s.t('sftp.uploadFiles'),
                            enabled: running,
                            onTap: _pickAndUploadFiles,
                          ),
                          if (!isMobilePlatform)
                            _ActionBtn(
                              icon: LucideIcons.folderUp,
                              tooltip: s.t('sftp.uploadFolder'),
                              enabled: running,
                              onTap: _pickAndUploadFolder,
                            ),
                          _ActionBtn(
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
                          if (!compact) ...[
                            _ActionBtn(
                              icon: LucideIcons.terminal,
                              tooltip: s.t('sftp.openTermHere'),
                              enabled: running,
                              onTap: () => ctrl.openTerminalAtRemotePath(
                                host: activeTab.host,
                                sshSessionId: activeTab.sshSessionId,
                                remotePath: activeTab.currentPath,
                              ),
                            ),
                            if (!activeTab.ownsSshSession || ctrl.focusedPane != null)
                              _ActionBtn(
                                icon: LucideIcons.locateFixed,
                                tooltip: s.t('sftp.syncTermCwd'),
                                enabled: running,
                                onTap: () => ctrl.syncSftpTabWithTerminalCwd(activeTab.tabId),
                              ),
                            if (activeTab.fsInfo != null)
                              SftpDiskSpaceBar(fsInfo: activeTab.fsInfo!, compact: true),
                            Text(
                              '${visibleEntries.length} 项',
                              style: TextStyle(color: c.textMuted, fontSize: 12),
                            ),
                          ],
                          SizedBox(
                            width: 145,
                            height: 28,
                            child: OrbitFocusRing(
                              child: TextField(
                                controller: _filterCtrl,
                                onChanged: ctrl.setSftpPageFilter,
                                style: TextStyle(color: c.textPrimary, fontSize: 12),
                                decoration: InputDecoration(
                                  hintText: s.t('sftp.filterHint'),
                                  prefixIcon:
                                      Icon(LucideIcons.search, size: 13, color: c.textMuted),
                                  prefixIconConstraints:
                                      const BoxConstraints(minWidth: 26, minHeight: 26),
                                  contentPadding:
                                      const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  }
                  return Row(
                    children: [
                      _ActionBtn(
                        icon: LucideIcons.refreshCw,
                        tooltip: s.t('sftp.refresh'),
                        label: s.t('sftp.refresh'),
                        enabled: running && !activeTab.loading,
                        onTap: () => ctrl.refreshSftpTab(
                          tabId: activeTab.tabId,
                          path: activeTab.currentPath,
                        ),
                      ),
                      const SizedBox(width: 6),
                      _ActionBtn(
                        icon: LucideIcons.filePlus,
                        tooltip: s.t('sftp.newFile'),
                        label: s.t('sftp.newFile'),
                        enabled: running,
                        onTap: () => _promptCreateFile(activeTab),
                      ),
                      const SizedBox(width: 6),
                      _ActionBtn(
                        icon: LucideIcons.folderPlus,
                        tooltip: s.t('sftp.newFolder'),
                        label: s.t('sftp.newFolder'),
                        enabled: running,
                        onTap: _promptMkdir,
                      ),
                      const SizedBox(width: 6),
                      _ActionBtn(
                        icon: LucideIcons.upload,
                        tooltip: s.t('sftp.uploadFiles'),
                        label: s.t('sftp.uploadFiles'),
                        enabled: running,
                        onTap: _pickAndUploadFiles,
                      ),
                      if (!isMobilePlatform) ...[
                        const SizedBox(width: 6),
                        _ActionBtn(
                          icon: LucideIcons.folderUp,
                          tooltip: s.t('sftp.uploadFolder'),
                          label: s.t('sftp.uploadFolder'),
                          enabled: running,
                          onTap: _pickAndUploadFolder,
                        ),
                      ],
                      const SizedBox(width: 6),
                      _ActionBtn(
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
                      const SizedBox(width: 6),
                      _ActionBtn(
                        icon: LucideIcons.terminal,
                        tooltip: s.t('sftp.openTermHere'),
                        enabled: running,
                        onTap: () => ctrl.openTerminalAtRemotePath(
                          host: activeTab.host,
                          sshSessionId: activeTab.sshSessionId,
                          remotePath: activeTab.currentPath,
                        ),
                      ),
                      if (!activeTab.ownsSshSession || ctrl.focusedPane != null) ...[
                        const SizedBox(width: 4),
                        _ActionBtn(
                          icon: LucideIcons.locateFixed,
                          tooltip: s.t('sftp.syncTermCwd'),
                          enabled: running,
                          onTap: () => ctrl.syncSftpTabWithTerminalCwd(activeTab.tabId),
                        ),
                      ],
                      const Spacer(),
                      if (activeTab.fsInfo != null) ...[
                        SftpDiskSpaceBar(fsInfo: activeTab.fsInfo!),
                        const SizedBox(width: 8),
                      ],
                      Text(
                        '${visibleEntries.length} 项',
                        style: TextStyle(color: c.textMuted, fontSize: 12),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 196,
                        height: 30,
                        child: OrbitFocusRing(
                          child: TextField(
                            controller: _filterCtrl,
                            onChanged: ctrl.setSftpPageFilter,
                            style: TextStyle(color: c.textPrimary, fontSize: 12),
                            decoration: InputDecoration(
                              hintText: s.t('sftp.filterHint'),
                              prefixIcon:
                                  Icon(LucideIcons.search, size: 13, color: c.textMuted),
                              prefixIconConstraints:
                                  const BoxConstraints(minWidth: 28, minHeight: 28),
                              contentPadding:
                                  const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
              // Error Banner
              if (bannerError != null && bannerError.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: c.sealSoft,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: c.seal),
                  ),
                  child: Row(
                    children: [
                      Icon(LucideIcons.alertCircle, size: 14, color: c.error),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          bannerError,
                          style: TextStyle(color: c.error, fontSize: 12),
                        ),
                      ),
                      if (activeTab.state == 'error' || activeTab.state == 'exited')
                        TextButton.icon(
                          onPressed: () => ctrl.reconnectSftpTab(activeTab.tabId),
                          icon: Icon(LucideIcons.rotateCw, size: 12, color: c.accentPrimary),
                          label: Text(
                            s.t('terminal.reconnect'),
                            style: TextStyle(color: c.accentPrimary, fontSize: 12),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 8),
              // Main Table / State Box
              Expanded(
                child: activeTab.state == 'connecting'
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              '正在连接 ${activeTab.title} (${activeTab.subtitle})…',
                              style: TextStyle(color: c.textMuted, fontSize: 12.5),
                            ),
                          ],
                        ),
                      )
                    : (activeTab.state == 'error' || activeTab.state == 'exited')
                        ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(LucideIcons.unplug, size: 28, color: c.textMuted),
                                const SizedBox(height: 10),
                                Text(
                                  'SFTP 会话已断开或连接未建立',
                                  style: TextStyle(color: c.textSecondary, fontSize: 13),
                                ),
                                const SizedBox(height: 12),
                                ElevatedButton.icon(
                                  onPressed: () => ctrl.reconnectSftpTab(activeTab.tabId),
                                  icon: const Icon(LucideIcons.rotateCw, size: 13),
                                  label: Text(s.t('terminal.reconnect')),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: c.accentPrimary,
                                    foregroundColor: c.textOnAccent,
                                  ),
                                ),
                              ],
                            ),
                          )
                        : Focus(
                            focusNode: _tableFocusNode,
                            onKeyEvent: (node, ev) =>
                                _onTableKeyEvent(node, ev, activeTab, visibleEntries),
                            child: DragTarget<SftpLocalDragPayload>(
                              onWillAcceptWithDetails: (d) =>
                                  running && d.data.localPaths.isNotEmpty,
                              onAcceptWithDetails: (d) => _uploadLocalPaths(d.data.localPaths),
                              builder: (context, localDropCandidates, _) => Container(
                                decoration: BoxDecoration(
                                  color: c.surface1,
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(
                                    color: localDropCandidates.isNotEmpty
                                        ? c.accentPrimary
                                        : c.border,
                                    width: localDropCandidates.isNotEmpty ? 1.5 : 1.0,
                                  ),
                                ),
                                child: Column(
                                  children: [
                                    // Sticky Table Header
                                    Container(
                                      height: 36,
                                      padding: const EdgeInsets.symmetric(horizontal: 8),
                                      decoration: BoxDecoration(
                                        color: c.surface2,
                                        borderRadius: const BorderRadius.vertical(
                                          top: Radius.circular(5),
                                        ),
                                        border: Border(bottom: BorderSide(color: c.border)),
                                      ),
                                      child: Row(
                                        children: [
                                          SizedBox(
                                            width: 34,
                                            child: Checkbox(
                                              value: allSelected,
                                              onChanged: visibleEntries.isEmpty
                                                  ? null
                                                  : (_) => _toggleSelectAll(visibleEntries),
                                            ),
                                          ),
                                          Expanded(
                                            flex: 5,
                                            child: _SortableHeaderCell(
                                              label: s.t('filesPage.colName'),
                                              active: ctrl.sftpPageSortBy == 'name',
                                              asc: ctrl.sftpPageSortAsc,
                                              onTap: () => ctrl.setSftpPageSort('name'),
                                            ),
                                          ),
                                          if (!compact) ...[
                                            SizedBox(
                                              width: dualPane ? 86 : 108,
                                              child: _SortableHeaderCell(
                                                label: s.t('filesPage.colSize'),
                                                active: ctrl.sftpPageSortBy == 'size',
                                                asc: ctrl.sftpPageSortAsc,
                                                onTap: () => ctrl.setSftpPageSort('size'),
                                              ),
                                            ),
                                            if (!dualPane) ...[
                                              SizedBox(
                                                width: 168,
                                                child: _SortableHeaderCell(
                                                  label: s.t('filesPage.colModified'),
                                                  active: ctrl.sftpPageSortBy == 'mtime',
                                                  asc: ctrl.sftpPageSortAsc,
                                                  onTap: () => ctrl.setSftpPageSort('mtime'),
                                                ),
                                              ),
                                              SizedBox(
                                                width: 112,
                                                child: Text(
                                                  s.t('filesPage.colPerms'),
                                                  style: TextStyle(
                                                    color: c.textSecondary,
                                                    fontSize: 12,
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                                ),
                                              ),
                                            ],
                                            SizedBox(
                                              width: dualPane ? 144 : 168,
                                              child: Text(
                                                s.t('filesPage.colActions'),
                                                style: TextStyle(
                                                  color: c.textSecondary,
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ),
                                          ] else
                                            Text(
                                              '${visibleEntries.length} 项',
                                              style: TextStyle(
                                                color: c.textMuted,
                                                fontSize: 11.5,
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                    // Virtualized Table Body
                                    Expanded(
                                      child: SftpConflictOverlay(
                                        controller: ctrl,
                                        sessionId: activeTab.sftpSessionId,
                                        borderRadius: const BorderRadius.vertical(
                                          bottom: Radius.circular(5),
                                        ),
                                        child: OrbitDirectionalEntrance(
                                          contentKey: _lastContextKey,
                                          direction: _motionDir,
                                          axis: _motionAxis,
                                          distance: _motionAxis == Axis.horizontal
                                              ? 10.0
                                              : 7.0,
                                          child: activeTab.loading && visibleEntries.isEmpty
                                              ? const Center(
                                                  child: CircularProgressIndicator(strokeWidth: 2),
                                                )
                                              : visibleEntries.isEmpty
                                                  ? Center(
                                                      child: Text(
                                                        ctrl.sftpPageFilter.trim().isNotEmpty
                                                            ? s.t('filesPage.emptyFilter')
                                                            : s.t('filesPage.emptyDir'),
                                                        style: TextStyle(
                                                          color: c.textMuted,
                                                          fontSize: 12.5,
                                                        ),
                                                      ),
                                                    )
                                                  : CustomScrollView(
                                                    key: ValueKey(_lastContextKey),
                                                    slivers: [
                                                      SliverFixedExtentList(
                                                        itemExtent: compact ? 54 : 40,
                                                        delegate: SliverChildBuilderDelegate(
                                                          (context, index) {
                                                            final entry = visibleEntries[index];
                                                            final selected =
                                                                _selectedPaths.contains(entry.path);
                                                            if (compact) {
                                                              return OrbitStaggeredItem(
                                                                key: ValueKey('m-sftp-${entry.path}'),
                                                                index: index,
                                                                staggerKey: _lastContextKey,
                                                                maxIndex: 10,
                                                                offset: const Offset(0, 5),
                                                                child: _MobileFileRow(
                                                                  entry: entry,
                                                                  selected: selected,
                                                                  strings: s,
                                                                  onTap: () => _tapEntry(
                                                                    activeTab,
                                                                    entry,
                                                                    visibleEntries,
                                                                  ),
                                                                  onToggleCheck: () =>
                                                                      _toggleRowCheckbox(entry),
                                                                  onDownload: () =>
                                                                      _downloadEntries([entry]),
                                                                  onMenu: (pos) => _openRowContextMenu(
                                                                    TapDownDetails(globalPosition: pos),
                                                                    activeTab,
                                                                    entry,
                                                                    visibleEntries,
                                                                  ),
                                                                ),
                                                              );
                                                            }

                                                            final dragList =
                                                                selected && selectedEntries.isNotEmpty
                                                                    ? selectedEntries
                                                                    : [entry];

                                                            return OrbitStaggeredItem(
                                                              key: ValueKey('d-sftp-${entry.path}'),
                                                              index: index,
                                                              staggerKey: _lastContextKey,
                                                              maxIndex: 10,
                                                              offset: const Offset(0, 5),
                                                              child: _FileTableRow(
                                                                entry: entry,
                                                                selected: selected,
                                                                dualPane: dualPane,
                                                                dragEntries: dragList,
                                                                onTap: () => _tapEntry(
                                                                  activeTab,
                                                                  entry,
                                                                  visibleEntries,
                                                                ),
                                                                onSecondaryTapDown: (d) =>
                                                                    _openRowContextMenu(
                                                                  d,
                                                                  activeTab,
                                                                  entry,
                                                                  visibleEntries,
                                                                ),
                                                                onToggleCheck: () =>
                                                                    _toggleRowCheckbox(entry),
                                                                onPreview: () =>
                                                                    _openPreview(activeTab, entry),
                                                                onDownload: () =>
                                                                    _downloadEntries([entry]),
                                                                onRename: () => _promptRename(entry),
                                                                onChmod: () => _promptChmod(entry),
                                                                onDelete: () => _promptDelete([entry]),
                                                                onDropLocalIntoFolder: entry.isDirLike
                                                                    ? (localPaths) => _uploadLocalPaths(
                                                                          localPaths,
                                                                          targetDir: entry.path,
                                                                        )
                                                                    : null,
                                                              ),
                                                            );
                                                          },
                                                          childCount: visibleEntries.length,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
              ),
              // Batch Selection Action Bar
              AnimatedSize(
                duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                curve: OrbitMotion.out,
                child: (selectedEntries.isNotEmpty && running)
                    ? Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                          decoration: BoxDecoration(
                            color: c.accentPrimarySoft,
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(color: c.accentPrimaryRing),
                          ),
                          child: Row(
                            children: [
                              Text(
                                '已选 ${selectedEntries.length} 项',
                                style: TextStyle(
                                  color: c.accentPrimaryHover,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const Spacer(),
                              _ActionBtn(
                                icon: LucideIcons.download,
                                label: dualPane ? s.t('sftp.downloadToLocal') : s.t('sftp.download'),
                                onTap: () => _downloadEntries(selectedEntries),
                              ),
                              const SizedBox(width: 6),
                              _ActionBtn(
                                icon: LucideIcons.trash2,
                                label: s.t('sftp.delete'),
                                danger: true,
                                onTap: () => _promptDelete(selectedEntries),
                              ),
                              const SizedBox(width: 6),
                              _ActionBtn(
                                label: s.t('filesPage.clearSelection'),
                                onTap: () => setState(() => _selectedPaths.clear()),
                              ),
                            ],
                          ),
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            ignoring: !_dragOver,
            child: AnimatedOpacity(
              duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
              opacity: _dragOver ? 1.0 : 0.0,
              child: Container(
                margin: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: c.appBg.withValues(alpha: 0.84),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: c.accentPrimary, width: 2),
                ),
                alignment: Alignment.center,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(LucideIcons.upload, size: 32, color: c.accentPrimary),
                    const SizedBox(height: 10),
                    Text(
                      '${s.t('sftp.dropHint')} (${activeTab.currentPath})',
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );

    if (!isDesktopPlatform) return browserContent;
    return DropTarget(
      onDragEntered: (_) {
        if (running) setState(() => _dragOver = true);
      },
      onDragExited: (_) => setState(() => _dragOver = false),
      onDragDone: (details) async {
        setState(() => _dragOver = false);
        if (!running) return;
        final paths = details.files.map((f) => f.path).where((p) => p.isNotEmpty).toList();
        if (paths.isNotEmpty) {
          await _uploadLocalPaths(paths);
        }
      },
      child: browserContent,
    );
  }

  Widget _buildTransferQueue(
    OrbitColorTokens c,
    WorkbenchController ctrl,
    OrbitStrings s, {
    required bool compact,
  }) {
    final list = ctrl.transfers.values.toList().reversed.toList();
    final activeCount = ctrl.activeTransferCount;
    final totalSpeed = ctrl.aggregateTransferSpeedBps;
    final hasFailed = list.any((t) => t.status == 'failed');

    return Container(
      decoration: BoxDecoration(
        color: c.surface1,
        border: Border(top: BorderSide(color: c.border)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              InkWell(
                onTap: () => setState(() => _queueExpanded = !_queueExpanded),
                borderRadius: BorderRadius.circular(4),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AnimatedRotation(
                        turns: _queueExpanded ? 0.0 : -0.25,
                        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                        curve: OrbitMotion.out,
                        child: Icon(
                          LucideIcons.chevronDown,
                          size: 14,
                          color: c.textSecondary,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        '${s.t('sftp.transfers')}（$activeCount / ${list.length}'
                        '${totalSpeed > 0 ? " · ${formatSpeed(totalSpeed)}" : ""}）',
                        style: TextStyle(
                          color: c.textPrimary,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const Spacer(),
              if (!compact) ...[
                PopupMenuButton<int>(
                  popUpAnimationStyle: OrbitMotion.animationStyleOf(context),
                  tooltip: '实时调整传输限速',
                  onSelected: ctrl.setSftpSpeedLimitLive,
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 0, child: Text('不限速')),
                    PopupMenuItem(value: 1024 * 1024, child: Text('限速 1 MB/s')),
                    PopupMenuItem(value: 5 * 1024 * 1024, child: Text('限速 5 MB/s')),
                    PopupMenuItem(value: 20 * 1024 * 1024, child: Text('限速 20 MB/s')),
                    PopupMenuItem(value: 50 * 1024 * 1024, child: Text('限速 50 MB/s')),
                  ],
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: c.appBg,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: c.borderControl),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(LucideIcons.gauge, size: 12, color: c.accentPrimary),
                        const SizedBox(width: 4),
                        Text(
                          ctrl.preferences.sftpSpeedLimitBps <= 0
                              ? '不限速'
                              : formatSpeed(ctrl.preferences.sftpSpeedLimitBps),
                          style: TextStyle(
                            color: c.textSecondary,
                            fontSize: 11,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              if (hasFailed) ...[
                _ActionBtn(
                  icon: LucideIcons.rotateCw,
                  label: s.t('sftp.retryAllFailed'),
                  onTap: ctrl.retryAllFailedTransfers,
                ),
                const SizedBox(width: 6),
              ],
              if (list.any((t) => !t.isActive))
                _ActionBtn(
                  label: s.t('sftp.clearDone'),
                  onTap: ctrl.clearFinishedTransfers,
                ),
            ],
          ),
          ClipRect(
            child: AnimatedSize(
              duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
              curve: OrbitMotion.out,
              alignment: Alignment.topCenter,
              child: !_queueExpanded
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 162),
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: list.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 5),
                          itemBuilder: (context, idx) {
                            final item = list[idx];
                            final etaText = formatEta(item.etaSecs);
                            final statusLabel = item.error != null && item.error!.isNotEmpty
                                ? item.error!
                                : switch (item.status) {
                                    'queued' => s.t('sftp.status.queued'),
                                    'running' =>
                                      '${s.t('sftp.status.running')}${etaText.isNotEmpty ? " · 剩余 $etaText" : ""}',
                                    'completed' => s.t('sftp.status.completed'),
                                    'cancelled' => s.t('sftp.status.cancelled'),
                                    _ => s.t('sftp.status.failed'),
                                  };
                            return Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              decoration: BoxDecoration(
                                color: c.surface2,
                                borderRadius: BorderRadius.circular(5),
                                border: Border.all(color: c.borderSubtle),
                              ),
                              child: Column(
                                children: [
                                  Row(
                                    children: [
                                      Text(
                                        'SFTP · ${item.direction == 'upload' ? 'UP' : 'DOWN'}',
                                        style: TextStyle(
                                          color: c.accentSecondary,
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w700,
                                          fontFamily: 'JetBrains Mono',
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Text(
                                          item.name,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(color: c.textPrimary, fontSize: 12),
                                        ),
                                      ),
                                      if (!compact) ...[
                                        Text(
                                          '${formatBytes(item.transferredBytes)} / ${formatBytes(item.totalBytes)}'
                                          '${item.status == 'running' && item.speedBps > 0 ? ' · ${formatSpeed(item.speedBps)}' : ''}',
                                          style: TextStyle(
                                            color: c.textMuted,
                                            fontSize: 11,
                                            fontFamily: 'JetBrains Mono',
                                          ),
                                        ),
                                        const SizedBox(width: 10),
                                      ],
                                      ConstrainedBox(
                                        constraints: BoxConstraints(maxWidth: compact ? 100 : 220),
                                        child: Text(
                                          statusLabel,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: item.status == 'failed'
                                                ? c.error
                                                : c.textSecondary,
                                            fontSize: 11.5,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      if (item.isActive)
                                        _ActionBtn(
                                          label: s.t('common.cancel'),
                                          danger: true,
                                          onTap: () => ctrl.cancelTransfer(item.transferId),
                                        )
                                      else ...[
                                        if (item.status == 'failed' || item.status == 'cancelled') ...[
                                          if (item.resumable && item.transferredBytes > 0) ...[
                                            _ActionBtn(
                                              icon: LucideIcons.play,
                                              label: s.t('sftp.resume'),
                                              active: true,
                                              onTap: () => ctrl.retryTransfer(
                                                item.transferId,
                                                resume: true,
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                          ],
                                          _ActionBtn(
                                            icon: LucideIcons.rotateCw,
                                            label: s.t('sftp.retry'),
                                            onTap: () => ctrl.retryTransfer(item.transferId),
                                          ),
                                        ] else if (item.direction == 'download' &&
                                            item.status == 'completed')
                                          _ActionBtn(
                                            label: s.t('filesPage.revealLocal'),
                                            onTap: () => _revealLocalFile(item.localPath),
                                          ),
                                      ],
                                    ],
                                  ),
                                  const SizedBox(height: 5),
                                  LinearProgressIndicator(
                                    value: item.progress,
                                    minHeight: 3,
                                    backgroundColor: c.surface1,
                                    color: item.status == 'failed'
                                        ? c.error
                                        : c.accentSecondary,
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

class _InventoryCard extends StatefulWidget {
  const _InventoryCard({
    required this.badge,
    required this.badgeColor,
    required this.title,
    required this.endpoint,
    required this.connectLabel,
    required this.onConnect,
    this.favorite = false,
    this.hasSecrets = false,
    this.onEdit,
  });

  final String badge;
  final Color badgeColor;
  final String title;
  final String endpoint;
  final String connectLabel;
  final VoidCallback onConnect;
  final bool favorite;
  final bool hasSecrets;
  final VoidCallback? onEdit;

  @override
  State<_InventoryCard> createState() => _InventoryCardState();
}

class _InventoryCardState extends State<_InventoryCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        margin: const EdgeInsets.only(bottom: 7),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: c.surface2,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: _hovered ? c.accentPrimaryRing : c.borderSubtle,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: widget.badgeColor.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: widget.badgeColor.withValues(alpha: 0.36),
                    ),
                  ),
                  child: Text(
                    widget.badge,
                    style: TextStyle(
                      color: widget.badgeColor,
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      fontFamily: 'JetBrains Mono',
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    widget.title,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (widget.favorite) ...[
                  Icon(LucideIcons.star, size: 12, color: c.accentPrimary),
                  const SizedBox(width: 4),
                ],
                if (widget.hasSecrets)
                  Icon(LucideIcons.lock, size: 11, color: c.textMuted),
              ],
            ),
            const SizedBox(height: 5),
            Text(
              widget.endpoint,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: c.textMuted,
                fontSize: 11,
                fontFamily: 'JetBrains Mono',
              ),
            ),
            const SizedBox(height: 7),
            Row(
              children: [
                Expanded(
                  child: OrbitToolbarButton(
                    icon: LucideIcons.link2,
                    label: widget.connectLabel,
                    active: true,
                    height: 27,
                    onTap: widget.onConnect,
                  ),
                ),
                if (widget.onEdit != null) ...[
                  const SizedBox(width: 6),
                  OrbitIconAction(
                    icon: LucideIcons.pencil,
                    tooltip: '编辑主机',
                    size: 12.5,
                    padding: 6,
                    onTap: widget.onEdit!,
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _SortableHeaderCell extends StatefulWidget {
  const _SortableHeaderCell({
    required this.label,
    required this.active,
    required this.asc,
    required this.onTap,
  });

  final String label;
  final bool active;
  final bool asc;
  final VoidCallback onTap;

  @override
  State<_SortableHeaderCell> createState() => _SortableHeaderCellState();
}

class _SortableHeaderCellState extends State<_SortableHeaderCell> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final arrow = !widget.active ? '' : (widget.asc ? ' ↑' : ' ↓');
    return Align(
      alignment: Alignment.centerLeft,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
            curve: OrbitMotion.out,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: BoxDecoration(
              color: widget.active
                  ? c.accentPrimarySoft
                  : (_hovered ? c.surface1 : Colors.transparent),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: widget.active
                    ? c.accentPrimaryRing
                    : (_hovered ? c.borderControl : Colors.transparent),
              ),
            ),
            child: Text(
              '${widget.label}$arrow',
              style: TextStyle(
                color: widget.active
                    ? c.accentPrimaryHover
                    : (_hovered ? c.textPrimary : c.textSecondary),
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MobileFileRow extends StatelessWidget {
  const _MobileFileRow({
    required this.entry,
    required this.selected,
    required this.strings,
    required this.onTap,
    required this.onToggleCheck,
    required this.onDownload,
    required this.onMenu,
  });

  final SftpEntryModel entry;
  final bool selected;
  final OrbitStrings strings;
  final VoidCallback onTap;
  final VoidCallback onToggleCheck;
  final VoidCallback onDownload;
  final ValueChanged<Offset> onMenu;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      pressScale: 1.0,
      onTap: onTap,
      onLongPressStart: (details) => onMenu(details.globalPosition),
      builder: (context, hovered, press) => AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          color: selected
              ? c.accentPrimarySoft
              : (hovered || press > 0.1 ? c.surface2 : Colors.transparent),
          border: Border(bottom: BorderSide(color: c.borderSubtle)),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 34,
              child: Checkbox(
                value: selected,
                onChanged: (_) => onToggleCheck(),
              ),
            ),
            Icon(
              entry.kind == 'symlink'
                  ? LucideIcons.link2
                  : entry.isDirLike
                      ? LucideIcons.folder
                      : LucideIcons.file,
              size: 16,
              color: entry.kind == 'symlink'
                  ? c.accentSecondary
                  : entry.isDirLike
                      ? c.accentPrimary
                      : c.textSecondary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.name,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.textPrimary, fontSize: 13),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${entry.isDirLike ? 'DIR' : formatBytes(entry.size)} · ${entry.permissions}',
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
            IconButton(
              icon: Icon(LucideIcons.download, size: 15, color: c.textSecondary),
              visualDensity: VisualDensity.compact,
              tooltip: strings.t('sftp.download'),
              onPressed: onDownload,
            ),
            Builder(
              builder: (buttonContext) => IconButton(
                icon: Icon(LucideIcons.ellipsisVertical, size: 15, color: c.textMuted),
                visualDensity: VisualDensity.compact,
                tooltip: strings.t('filesPage.colActions'),
                onPressed: () {
                  final button = buttonContext.findRenderObject()! as RenderBox;
                  onMenu(button.localToGlobal(button.size.bottomCenter(Offset.zero)));
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FileTableRow extends StatefulWidget {
  const _FileTableRow({
    required this.entry,
    required this.selected,
    required this.dualPane,
    required this.dragEntries,
    required this.onTap,
    required this.onSecondaryTapDown,
    required this.onToggleCheck,
    required this.onPreview,
    required this.onDownload,
    required this.onRename,
    required this.onChmod,
    required this.onDelete,
    this.onDropLocalIntoFolder,
  });

  final SftpEntryModel entry;
  final bool selected;
  final bool dualPane;
  final List<SftpEntryModel> dragEntries;
  final VoidCallback onTap;
  final GestureTapDownCallback onSecondaryTapDown;
  final VoidCallback onToggleCheck;
  final VoidCallback onPreview;
  final VoidCallback onDownload;
  final VoidCallback onRename;
  final VoidCallback onChmod;
  final VoidCallback onDelete;
  final Future<void> Function(List<String> localPaths)? onDropLocalIntoFolder;

  @override
  State<_FileTableRow> createState() => _FileTableRowState();
}

class _FileTableRowState extends State<_FileTableRow> {
  bool _folderDropHover = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final entry = widget.entry;
    final octal = (entry.mode & 0xFFF).toRadixString(8).padLeft(4, '0');

    Widget rowBody = OrbitPressable(
      pressScale: 1.0,
      haptic: OrbitHaptic.none,
      onTap: widget.onTap,
      onSecondaryTapDown: widget.onSecondaryTapDown,
      builder: (context, hovered, press) => AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: _folderDropHover
              ? c.accentPrimary.withValues(alpha: 0.24)
              : widget.selected
                  ? c.accentPrimarySoft
                  : (hovered || press > 0.1
                      ? Color.lerp(c.surface2, c.accentPrimarySoft, press * 0.45)!
                      : Colors.transparent),
          border: Border(
            bottom: BorderSide(
              color: _folderDropHover ? c.accentPrimary : c.borderSubtle,
            ),
          ),
        ),
          child: Row(
            children: [
              SizedBox(
                width: 34,
                child: Checkbox(
                  value: widget.selected,
                  onChanged: (_) => widget.onToggleCheck(),
                ),
              ),
              Expanded(
                flex: 5,
                child: Row(
                  children: [
                    Icon(
                      entry.kind == 'symlink'
                          ? LucideIcons.link2
                          : entry.isDirLike
                              ? LucideIcons.folder
                              : LucideIcons.file,
                      size: 15,
                      color: entry.kind == 'symlink'
                          ? c.accentSecondary
                          : entry.isDirLike
                              ? c.accentPrimary
                              : c.textSecondary,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        entry.name,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: c.textPrimary, fontSize: 12.5),
                      ),
                    ),
                    if (entry.linkTarget != null && entry.linkTarget!.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          '→ ${entry.linkTarget}',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: c.accentSecondary, fontSize: 11),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              SizedBox(
                width: widget.dualPane ? 86 : 108,
                child: Text(
                  entry.isDirLike ? '—' : formatBytes(entry.size),
                  style: TextStyle(
                    color: c.textMuted,
                    fontSize: 12,
                    fontFamily: 'JetBrains Mono',
                  ),
                ),
              ),
              if (!widget.dualPane) ...[
                SizedBox(
                  width: 168,
                  child: Text(
                    _formatMtime(entry.mtime),
                    style: TextStyle(
                      color: c.textMuted,
                      fontSize: 12,
                      fontFamily: 'JetBrains Mono',
                    ),
                  ),
                ),
                SizedBox(
                  width: 112,
                  child: Text(
                    entry.permissions,
                    style: TextStyle(
                      color: c.textMuted,
                      fontSize: 12,
                      fontFamily: 'JetBrains Mono',
                    ),
                  ),
                ),
              ],
              SizedBox(
                width: widget.dualPane ? 144 : 168,
                child: Row(
                  children: [
                    if (!entry.isDirLike && !widget.dualPane) ...[
                      _RowActionBtn(
                        icon: LucideIcons.eye,
                        tooltip: '预览 / 在线编辑',
                        onTap: widget.onPreview,
                      ),
                      const SizedBox(width: 4),
                    ],
                    _RowActionBtn(
                      icon: LucideIcons.download,
                      tooltip: '下载',
                      onTap: widget.onDownload,
                    ),
                    const SizedBox(width: 4),
                    _RowActionBtn(
                      icon: LucideIcons.pencil,
                      tooltip: '重命名',
                      onTap: widget.onRename,
                    ),
                    const SizedBox(width: 4),
                    _RowActionBtn(
                      label: octal,
                      tooltip: '修改权限 (chmod)',
                      onTap: widget.onChmod,
                    ),
                    const SizedBox(width: 4),
                    _RowActionBtn(
                      icon: LucideIcons.trash2,
                      tooltip: '删除',
                      danger: true,
                      onTap: widget.onDelete,
                    ),
                  ],
                ),
              ),
            ],
          ),
      ),
    );

    if (widget.dualPane) {
      rowBody = Draggable<SftpRemoteDragPayload>(
        data: SftpRemoteDragPayload(widget.dragEntries),
        dragAnchorStrategy: pointerDragAnchorStrategy,
        feedback: Material(
          color: Colors.transparent,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: c.surface2,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: c.accentSecondary),
              boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 10)],
            ),
            child: Text(
              widget.dragEntries.length == 1
                  ? '下载：${entry.name}'
                  : '批量下载 ${widget.dragEntries.length} 项',
              style: TextStyle(color: c.textPrimary, fontSize: 12),
            ),
          ),
        ),
        child: rowBody,
      );
    }

    final folderDrop = widget.onDropLocalIntoFolder;
    if (folderDrop != null && isDesktopPlatform) {
      final target = rowBody;
      rowBody = DragTarget<SftpLocalDragPayload>(
        onWillAcceptWithDetails: (d) => d.data.localPaths.isNotEmpty,
        onMove: (_) {
          if (!_folderDropHover) setState(() => _folderDropHover = true);
        },
        onLeave: (_) {
          if (_folderDropHover) setState(() => _folderDropHover = false);
        },
        onAcceptWithDetails: (d) async {
          setState(() => _folderDropHover = false);
          await folderDrop(d.data.localPaths);
        },
        builder: (_, _, _) => DropTarget(
          onDragEntered: (_) => setState(() => _folderDropHover = true),
          onDragExited: (_) => setState(() => _folderDropHover = false),
          onDragDone: (details) async {
            setState(() => _folderDropHover = false);
            final paths = details.files.map((f) => f.path).where((p) => p.isNotEmpty).toList();
            if (paths.isNotEmpty) {
              await folderDrop(paths);
            }
          },
          child: target,
        ),
      );
    }

    return rowBody;
  }
}

class _RowActionBtn extends StatelessWidget {
  const _RowActionBtn({
    this.icon,
    this.label,
    required this.tooltip,
    required this.onTap,
    this.danger = false,
  });

  final IconData? icon;
  final String? label;
  final String tooltip;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Tooltip(
      message: tooltip,
      child: OrbitPressable(
        pressScale: 0.90,
        haptic: OrbitHaptic.selection,
        onTap: onTap,
        builder: (context, hovered, press) {
          final lit = hovered || press > 0.12;
          return AnimatedContainer(
            duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
            curve: OrbitMotion.out,
            height: 24,
            padding: EdgeInsets.symmetric(
              horizontal: label != null ? 5 : 4.5,
            ),
            decoration: BoxDecoration(
              color: lit ? (danger ? c.sealSoft : c.appBg) : Colors.transparent,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: lit ? (danger ? c.seal : c.accentPrimaryRing) : c.borderControl,
              ),
            ),
            alignment: Alignment.center,
            child: label != null
                ? Text(
                    label!,
                    style: TextStyle(
                      color: lit ? c.textPrimary : c.textSecondary,
                      fontSize: 10.5,
                      fontFamily: 'JetBrains Mono',
                    ),
                  )
                : Icon(
                    icon,
                    size: 12,
                    color: danger
                        ? c.error
                        : (lit ? c.textPrimary : c.textSecondary),
                  ),
          );
        },
      ),
    );
  }
}

class _ActionBtn extends StatelessWidget {
  const _ActionBtn({
    this.icon,
    this.label,
    this.tooltip,
    required this.onTap,
    this.enabled = true,
    this.active = false,
    this.danger = false,
  });

  final IconData? icon;
  final String? label;
  final String? tooltip;
  final VoidCallback onTap;
  final bool enabled;
  final bool active;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    return OrbitToolbarButton(
      icon: icon,
      label: label,
      tooltip: tooltip,
      enabled: enabled,
      active: active,
      danger: danger,
      height: 28,
      onTap: onTap,
    );
  }
}

class _QuickSftpConnectDialog extends StatefulWidget {
  const _QuickSftpConnectDialog({required this.controller});

  final WorkbenchController controller;

  @override
  State<_QuickSftpConnectDialog> createState() => _QuickSftpConnectDialogState();
}

class _QuickSftpConnectDialogState extends State<_QuickSftpConnectDialog> {
  final _nameCtrl = TextEditingController();
  final _hostCtrl = TextEditingController();
  final _portCtrl = TextEditingController(text: '22');
  final _userCtrl = TextEditingController(text: 'root');
  final _passwordCtrl = TextEditingController();
  final _pathCtrl = TextEditingController();
  String _auth = 'password';
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _userCtrl.dispose();
    _passwordCtrl.dispose();
    _pathCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit({required bool saveHost}) async {
    final host = _hostCtrl.text.trim();
    final user = _userCtrl.text.trim();
    final port = int.tryParse(_portCtrl.text.trim()) ?? 22;
    if (host.isEmpty || user.isEmpty) {
      setState(() => _error = '请填写主机地址与用户名');
      return;
    }
    if (port < 1 || port > 65535) {
      setState(() => _error = '端口范围必须在 1–65535 之间');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });

    try {
      final pwd = _auth == 'password' && _passwordCtrl.text.isNotEmpty
          ? _passwordCtrl.text
          : null;
      final initPath = _pathCtrl.text.trim().isEmpty ? '~' : _pathCtrl.text.trim();

      if (saveHost) {
        final displayName = _nameCtrl.text.trim().isEmpty ? '$user@$host' : _nameCtrl.text.trim();
        await widget.controller.saveHost({
          'name': displayName,
          'address': host,
          'port': port,
          'username': user,
          'auth': _auth,
          'keepalive': 30,
          'group': '',
          'notes': '',
          'favorite': false,
          'password': ?pwd,
          'savePassword': widget.controller.encryptionAvailable && pwd != null,
          'clearPassword': false,
        });
        final saved = widget.controller.hosts
            .where((h) => h.address == host && h.port == port && h.username == user)
            .firstOrNull;
        if (mounted) Navigator.of(context).pop(true);
        if (saved != null) {
          unawaited(
            widget.controller.openSftpHostTab(
              saved,
              passwordOverride: saved.hasPassword ? null : pwd,
              initialPath: initPath,
            ),
          );
        }
        return;
      }

      if (mounted) Navigator.of(context).pop(true);
      unawaited(
        widget.controller.openQuickSftpTab(
          name: _nameCtrl.text.trim(),
          username: user,
          address: host,
          port: port,
          password: pwd,
          initialPath: initPath,
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return AlertDialog(
      title: const Text('手动直连 SFTP 服务器'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '可临时建立仅内存 SFTP 会话，或同时保存为 SSH 主机。',
                style: TextStyle(color: c.textSecondary, fontSize: 12),
              ),
              const SizedBox(height: 12),
              OrbitFocusRing(
                child: TextField(
                  controller: _nameCtrl,
                  decoration: const InputDecoration(
                    labelText: '标签名称（可选）',
                    hintText: '留空默认显示 user@host',
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: OrbitFocusRing(
                      child: TextField(
                        controller: _hostCtrl,
                        autofocus: true,
                        decoration: const InputDecoration(
                          labelText: '主机地址 (IP / 域名)',
                          hintText: '192.168.1.10',
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OrbitFocusRing(
                      child: TextField(
                        controller: _portCtrl,
                        decoration: const InputDecoration(labelText: '端口', hintText: '22'),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: OrbitFocusRing(
                      child: TextField(
                        controller: _userCtrl,
                        decoration: const InputDecoration(labelText: '用户名', hintText: 'root'),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OrbitFocusRing(
                      child: TextField(
                        controller: _pathCtrl,
                        decoration: const InputDecoration(
                          labelText: '初始目录（可选）',
                          hintText: '/var/www 或留空',
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('认证方式：', style: TextStyle(color: c.textSecondary, fontSize: 12.5)),
                  ChoiceChip(
                    label: const Text('密码'),
                    selected: _auth == 'password',
                    onSelected: (_) => setState(() => _auth = 'password'),
                  ),
                  ChoiceChip(
                    label: const Text('OpenSSH Agent'),
                    selected: _auth == 'agent',
                    onSelected: (_) => setState(() => _auth = 'agent'),
                  ),
                ],
              ),
              AnimatedSize(
                duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                curve: OrbitMotion.out,
                alignment: Alignment.topCenter,
                child: _auth == 'password'
                    ? Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: OrbitFocusRing(
                          child: TextField(
                            controller: _passwordCtrl,
                            obscureText: true,
                            onSubmitted: (_) => _submit(saveHost: false),
                            decoration: const InputDecoration(
                              labelText: 'SSH 密码',
                              hintText: '输入本次登录密码',
                            ),
                          ),
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!, style: TextStyle(color: c.error, fontSize: 12)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        OutlinedButton(
          onPressed: _busy ? null : () => _submit(saveHost: true),
          child: const Text('保存主机并连接'),
        ),
        ElevatedButton(
          onPressed: _busy ? null : () => _submit(saveHost: false),
          child: const Text('仅本次连接'),
        ),
      ],
    );
  }
}

List<({String label, String path})> _buildBreadcrumbs(String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty || trimmed == '~') {
    return const [(label: '~', path: '~')];
  }
  if (!trimmed.startsWith('/')) {
    return [(label: trimmed, path: trimmed)];
  }
  final crumbs = <({String label, String path})>[(label: '/', path: '/')];
  final parts = trimmed.split('/').where((s) => s.isNotEmpty).toList();
  var accum = '';
  for (final seg in parts) {
    accum = '$accum/$seg';
    crumbs.add((label: seg, path: accum));
  }
  return crumbs;
}

String _formatMtime(int epochSec) {
  if (epochSec <= 0) return '—';
  final dt = DateTime.fromMillisecondsSinceEpoch(epochSec * 1000).toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
}
