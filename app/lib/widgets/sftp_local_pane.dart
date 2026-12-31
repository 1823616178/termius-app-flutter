import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:path/path.dart' as p;

import '../theme/flutter_material.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import '../utils/sftp_paths.dart';
import 'orbit_ui.dart';
import 'sftp_editor_dialog.dart';
import 'ssh_connecting_3d.dart';

/// Drag payload carried when dragging remote entries into the Dual-Pane Local Explorer.
class SftpRemoteDragPayload {
  const SftpRemoteDragPayload(this.entries);
  final List<SftpEntryModel> entries;
}

/// Drag payload carried when dragging local entries into the Dual-Pane Remote Explorer.
class SftpLocalDragPayload {
  const SftpLocalDragPayload(this.localPaths);
  final List<String> localPaths;
}

class LocalFsEntry {
  const LocalFsEntry({
    required this.name,
    required this.path,
    required this.isDir,
    required this.size,
    required this.mtimeSec,
  });

  final String name;
  final String path;
  final bool isDir;
  final int size;
  final int mtimeSec;
}

/// Compact remote filesystem disk space indicator powered by OpenSSH `statvfs@openssh.com`.
class SftpDiskSpaceBar extends StatelessWidget {
  const SftpDiskSpaceBar({super.key, required this.fsInfo, this.compact = false});

  final SftpFsInfoModel fsInfo;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ratio = fsInfo.usedRatio;
    final barColor = ratio >= 0.90
        ? c.error
        : ratio >= 0.75
            ? c.warning
            : c.accentSecondary;
    final pct = (ratio * 100).toStringAsFixed(0);

    return Tooltip(
      message:
          '远端挂载点容量：已用 ${formatBytes(fsInfo.usedBytes)} / 总计 ${formatBytes(fsInfo.totalBytes)} ($pct%)'
          ' · 可用 ${formatBytes(fsInfo.availBytes)}${fsInfo.readonly ? " (只读)" : ""}',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: c.appBg,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: c.borderSubtle),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(LucideIcons.hardDrive, size: 12, color: barColor),
            const SizedBox(width: 6),
            SizedBox(
              width: compact ? 42 : 56,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: ratio,
                  minHeight: 4,
                  backgroundColor: c.surface2,
                  color: barColor,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              compact
                  ? '${formatBytes(fsInfo.availBytes)} 可用'
                  : '${formatBytes(fsInfo.availBytes)} / ${formatBytes(fsInfo.totalBytes)}',
              style: TextStyle(
                color: c.textMuted,
                fontSize: 11,
                fontFamily: 'JetBrains Mono',
              ),
            ),
            if (fsInfo.readonly) ...[
              const SizedBox(width: 5),
              Text(
                'RO',
                style: TextStyle(
                  color: c.warning,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  fontFamily: 'JetBrains Mono',
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Local filesystem explorer pane for Dual-Pane (Local ↔ Remote) SFTP Workbench.
class SftpLocalExplorerPane extends StatefulWidget {
  const SftpLocalExplorerPane({
    super.key,
    required this.controller,
    required this.remoteReady,
    required this.onUploadToRemote,
    required this.onDownloadFromRemoteDrop,
    required this.onDirectoryChanged,
    this.initialPath,
  });

  final WorkbenchController controller;
  final bool remoteReady;
  final Future<void> Function(List<String> localPaths) onUploadToRemote;
  final Future<void> Function(List<SftpEntryModel> remoteEntries, String localDir)
      onDownloadFromRemoteDrop;
  final ValueChanged<String> onDirectoryChanged;
  final String? initialPath;

  @override
  State<SftpLocalExplorerPane> createState() => SftpLocalExplorerPaneState();
}

enum _LocalHistoryMove { back, forward }

class SftpLocalExplorerPaneState extends State<SftpLocalExplorerPane> {
  String _currentPath = '';
  final List<String> _backStack = [];
  final List<String> _forwardStack = [];
  List<LocalFsEntry> _entries = [];
  final _windowsDrives = windowsDriveRoots();
  final _posixRoots = posixQuickJumpRoots();
  Completer<void>? _queuedRefresh;
  bool _loading = true;
  bool _showLoadingIndicator = true;
  int _refreshSequence = 0;
  int _pathDirection = 1;
  String? _error;

  String _filter = '';
  String _sortBy = 'name'; // 'name' | 'size' | 'mtime'
  bool _sortAsc = true;
  bool _editingPath = false;
  bool _dropHover = false;

  final Set<String> _selected = {};
  String _lastSelected = '';
  final _tapTracker = OrbitTapSerialTracker();
  final _pathCtrl = TextEditingController();
  final _filterCtrl = TextEditingController();

  String get currentPath => _currentPath;

  @override
  void initState() {
    super.initState();
    _initLocalExplorer();
  }

  @override
  void dispose() {
    _queuedRefresh?.complete();
    _queuedRefresh = null;
    _pathCtrl.dispose();
    _filterCtrl.dispose();
    super.dispose();
  }

  Future<void> _initLocalExplorer() async {
    final initial = widget.initialPath ?? await resolveDefaultLocalExplorerPath();
    if (!mounted || _refreshSequence != 0) return;
    await refresh(path: initial, recordHistory: false);
  }

  Future<void> refresh({String? path, bool recordHistory = true}) {
    if (!mounted) return Future<void>.value();
    if (path == null && _loading) {
      return (_queuedRefresh ??= Completer<void>()).future;
    }
    return _loadDirectory(path ?? _currentPath, recordHistory: recordHistory);
  }

  Future<LocalFsEntry?> _readLocalEntry(FileSystemEntity entity) async {
    try {
      final stat = await entity.stat();
      final name = p.basename(entity.path);
      if (name.isEmpty || stat.type == FileSystemEntityType.notFound) return null;
      final isDir = stat.type == FileSystemEntityType.directory;
      return LocalFsEntry(
        name: name,
        path: entity.path,
        isDir: isDir,
        size: isDir ? 0 : stat.size,
        mtimeSec: stat.modified.millisecondsSinceEpoch ~/ 1000,
      );
    } on FileSystemException {
      return null;
    }
  }

  Future<void> _loadDirectory(
    String path, {
    bool recordHistory = true,
    _LocalHistoryMove? historyMove,
  }) async {
    if (!mounted) return;
    final target = path.trim();
    if (target.isEmpty) return;
    final request = ++_refreshSequence;
    _tapTracker.reset();
    setState(() {
      _loading = true;
      _showLoadingIndicator = true;
      _error = null;
    });

    try {
      final dir = Directory(target).absolute;
      if (!await dir.exists()) {
        throw Exception('本地目录不存在：$target');
      }
      if (!mounted || request != _refreshSequence) return;
      final resolved = dir.path;
      final list = <LocalFsEntry>[];
      var firstPage = true;
      final sinceUpdate = Stopwatch()..start();
      void publish({required bool finished}) {
        final notifyDirectory = firstPage;
        setState(() {
          if (_currentPath != resolved) {
            switch (historyMove) {
              case _LocalHistoryMove.back:
                _backStack.removeLast();
                _forwardStack.add(_currentPath);
              case _LocalHistoryMove.forward:
                _forwardStack.removeLast();
                _backStack.add(_currentPath);
              case null:
                if (recordHistory && _currentPath.isNotEmpty) {
                  if (_backStack.lastOrNull != _currentPath) {
                    _backStack.add(_currentPath);
                  }
                  _forwardStack.clear();
                }
            }
            _pathDirection = sftpDirectoryDirection(
              _currentPath,
              resolved,
              pathContext: p.context,
            );
            _selected.clear();
            _lastSelected = '';
            if (_filter.isNotEmpty) {
              _filter = '';
              _filterCtrl.clear();
            }
          }
          _currentPath = resolved;
          _entries = list;
          _loading = !finished;
          _showLoadingIndicator = false;
          if (firstPage) _editingPath = false;
        });
        firstPage = false;
        sinceUpdate.reset();
        if (notifyDirectory) widget.onDirectoryChanged(resolved);
      }

      final pending = <Future<LocalFsEntry?>>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (!mounted || request != _refreshSequence) return;
        pending.add(_readLocalEntry(entity));
        if (pending.length < 16) continue;
        final entries = await Future.wait(pending);
        if (!mounted || request != _refreshSequence) return;
        list.addAll(entries.whereType<LocalFsEntry>());
        pending.clear();
        if (firstPage || sinceUpdate.elapsedMilliseconds >= 150) {
          publish(finished: false);
        }
      }
      final remaining = await Future.wait(pending);
      if (!mounted || request != _refreshSequence) return;
      list.addAll(remaining.whereType<LocalFsEntry>());
      publish(finished: true);
    } catch (e) {
      if (!mounted || request != _refreshSequence) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _loading = false;
        _showLoadingIndicator = false;
      });
    }
    if (!mounted || request != _refreshSequence) return;
    final queued = _queuedRefresh;
    if (queued != null) {
      _queuedRefresh = null;
      try {
        await _loadDirectory(target, recordHistory: recordHistory, historyMove: historyMove);
      } finally {
        queued.complete();
      }
    }
  }

  Future<void> _goBack() async {
    if (_backStack.lastOrNull case final path?) {
      await _loadDirectory(path, historyMove: _LocalHistoryMove.back);
    }
  }

  Future<void> _goForward() async {
    if (_forwardStack.lastOrNull case final path?) {
      await _loadDirectory(path, historyMove: _LocalHistoryMove.forward);
    }
  }

  Future<void> _goUp() async {
    if (_currentPath.isEmpty) return;
    final parent = p.dirname(_currentPath);
    if (parent != _currentPath) {
      await refresh(path: parent);
    }
  }

  Future<void> _promptMkdir() async {
    final name = await promptSftpTextDialog(
      context,
      title: '新建本机文件夹',
      hint: '输入文件夹名称',
      confirmLabel: '创建',
      icon: LucideIcons.folderPlus,
      subtitle: _currentPath,
      fieldLabel: '文件夹名称',
    );
    if (name == null || name.trim().isEmpty) return;
    try {
      await Directory(p.join(_currentPath, name.trim())).create(recursive: true);
      await refresh(recordHistory: false);
    } catch (e) {
      if (mounted) {
        setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  List<LocalFsEntry> _visibleEntries() {
    final showHidden = widget.controller.preferences.sftpShowHidden;
    final q = _filter.trim().toLowerCase();
    final filtered = _entries.where((e) {
      if (!showHidden && e.name.startsWith('.')) return false;
      if (q.isNotEmpty && !e.name.toLowerCase().contains(q)) return false;
      return true;
    }).toList();

    final factor = _sortAsc ? 1 : -1;
    filtered.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      if (_sortBy == 'size' && a.size != b.size) return (a.size - b.size) * factor;
      if (_sortBy == 'mtime' && a.mtimeSec != b.mtimeSec) {
        return (a.mtimeSec - b.mtimeSec) * factor;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase()) * factor;
    });
    return filtered;
  }

  void _handleRowTap(LocalFsEntry entry, List<LocalFsEntry> visible) {
    final hw = HardwareKeyboard.instance;
    final shift = hw.isShiftPressed;
    final ctrl = hw.isControlPressed || hw.isMetaPressed;
    setState(() {
      if (shift && _lastSelected.isNotEmpty) {
        final a = visible.indexWhere((e) => e.path == _lastSelected);
        final b = visible.indexWhere((e) => e.path == entry.path);
        if (a >= 0 && b >= 0) {
          if (!ctrl) _selected.clear();
          final s = a < b ? a : b;
          final end = a > b ? a : b;
          for (var i = s; i <= end; i++) {
            _selected.add(visible[i].path);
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
      _lastSelected = entry.path;
    });
  }

  Future<void> _openEntry(LocalFsEntry entry) async {
    if (entry.isDir) {
      await refresh(path: entry.path);
      return;
    }
    final path = _currentPath;
    if (!await openWithSystemDefaultApp(entry.path) && mounted && _currentPath == path) {
      setState(() {
        _error = '${widget.controller.strings.t('sftp.localOpenFailed')} · ${entry.name}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = widget.controller.strings;
    final visible = _visibleEntries();
    final selectedItems = visible.where((e) => _selected.contains(e.path)).toList();

    return DragTarget<SftpRemoteDragPayload>(
      onWillAcceptWithDetails: (d) => d.data.entries.isNotEmpty && _currentPath.isNotEmpty,
      onMove: (_) {
        if (!_dropHover) setState(() => _dropHover = true);
      },
      onLeave: (_) {
        if (_dropHover) setState(() => _dropHover = false);
      },
      onAcceptWithDetails: (details) async {
        setState(() => _dropHover = false);
        await widget.onDownloadFromRemoteDrop(details.data.entries, _currentPath);
      },
      builder: (context, _, _) {
        return Container(
          decoration: BoxDecoration(
            color: c.surface1,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: _dropHover ? c.accentSecondary : c.border,
              width: _dropHover ? 1.5 : 1.0,
            ),
          ),
          child: Column(
            children: [
              // Local Header + Navigation
              Container(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(5)),
                  border: Border(bottom: BorderSide(color: c.border)),
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: c.accentSecondarySoft,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            'LOCAL',
                            style: TextStyle(
                              color: c.accentSecondary,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              fontFamily: 'JetBrains Mono',
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          s.t('sftp.localTitle'),
                          style: TextStyle(
                            color: c.textPrimary,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const Spacer(),
                        if (_windowsDrives.isNotEmpty)
                          PopupMenuButton<String>(
                            popUpAnimationStyle: OrbitMotion.animationStyleOf(context),
                            tooltip: '切换本机盘符',
                            onSelected: (drive) => refresh(path: drive),
                            constraints: const BoxConstraints(minWidth: 168, maxWidth: 220),
                            itemBuilder: (_) => [
                              const OrbitPopupMenuHeader('切换本机磁盘'),
                              for (final d in _windowsDrives)
                                OrbitPopupMenuItem(
                                  value: d,
                                  icon: LucideIcons.hardDrive,
                                  label: '磁盘 $d',
                                  mono: true,
                                  selected: _currentPath.toUpperCase().startsWith(d.toUpperCase()),
                                ),
                            ],
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                              decoration: BoxDecoration(
                                color: c.appBg,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(color: c.borderControl),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(LucideIcons.hardDrive, size: 11.5, color: c.accentPrimary),
                                  const SizedBox(width: 4),
                                  Text(
                                    _currentPath.length >= 3 ? _currentPath.substring(0, 3) : '盘符',
                                    style: TextStyle(
                                      color: c.textSecondary,
                                      fontSize: 11,
                                      fontFamily: 'JetBrains Mono',
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          )
                        else if (_posixRoots.isNotEmpty)
                          PopupMenuButton<String>(
                            key: const ValueKey('local-posix-roots-btn'),
                            popUpAnimationStyle: OrbitMotion.animationStyleOf(context),
                            tooltip: '快速跳转目录',
                            onSelected: (root) => refresh(path: root),
                            constraints: const BoxConstraints(minWidth: 168, maxWidth: 240),
                            itemBuilder: (_) => [
                              const OrbitPopupMenuHeader('常用目录'),
                              for (final r in _posixRoots)
                                OrbitPopupMenuItem(
                                  value: r.path,
                                  icon: r.path == '/' ? LucideIcons.hardDrive : LucideIcons.folder,
                                  label: r.label,
                                  mono: true,
                                  selected: _currentPath == r.path,
                                ),
                            ],
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                              decoration: BoxDecoration(
                                color: c.appBg,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(color: c.borderControl),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(LucideIcons.hardDrive, size: 11.5, color: c.accentPrimary),
                                  const SizedBox(width: 4),
                                  Text(
                                    () {
                                      final home = Platform.environment['HOME'];
                                      if (home != null &&
                                          home.isNotEmpty &&
                                          (_currentPath == home ||
                                              _currentPath.startsWith('$home/'))) {
                                        return '~';
                                      }
                                      return '/';
                                    }(),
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
                        const SizedBox(width: 4),
                        OrbitIconAction(
                          icon: LucideIcons.folderPlus,
                          tooltip: '新建本机目录',
                          onTap: _promptMkdir,
                        ),
                        OrbitIconAction(
                          icon: LucideIcons.refreshCw,
                          tooltip: '刷新本机目录',
                          onTap: () => refresh(recordHistory: false),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        OrbitIconAction(
                          icon: LucideIcons.arrowLeft,
                          tooltip: s.t('sftp.back'),
                          onTap: _goBack,
                        ),
                        OrbitIconAction(
                          icon: LucideIcons.arrowRight,
                          tooltip: s.t('sftp.forward'),
                          onTap: _goForward,
                        ),
                        OrbitIconAction(
                          icon: LucideIcons.arrowUp,
                          tooltip: s.t('sftp.up'),
                          onTap: _goUp,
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
                                          fontSize: 11.5,
                                          fontFamily: 'JetBrains Mono',
                                        ),
                                        decoration: const InputDecoration(
                                          prefixIcon: Icon(LucideIcons.folder, size: 12.5),
                                          prefixIconConstraints:
                                              BoxConstraints(minWidth: 26, minHeight: 30),
                                          contentPadding:
                                              EdgeInsets.symmetric(horizontal: 7, vertical: 0),
                                        ),
                                        onSubmitted: (v) => refresh(path: v),
                                      ),
                                    ),
                                  ),
                                )
                              : GestureDetector(
                                  onTap: () {
                                    _pathCtrl.text = _currentPath;
                                    setState(() => _editingPath = true);
                                  },
                                  child: Container(
                                    height: 30,
                                    padding: const EdgeInsets.symmetric(horizontal: 8),
                                    alignment: Alignment.centerLeft,
                                    decoration: BoxDecoration(
                                      color: c.appBg,
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(color: c.borderControl),
                                    ),
                                    child: Text(
                                      _currentPath,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 11.5,
                                        fontFamily: 'JetBrains Mono',
                                      ),
                                    ),
                                  ),
                                ),
                        ),
                        const SizedBox(width: 6),
                        SizedBox(
                          width: 132,
                          height: 30,
                          child: OrbitFocusRing(
                            child: TextField(
                              controller: _filterCtrl,
                              onChanged: (v) => setState(() => _filter = v),
                              textAlignVertical: TextAlignVertical.center,
                              style: TextStyle(color: c.textPrimary, fontSize: 11.5),
                              decoration: InputDecoration(
                                hintText: '筛选本机...',
                                prefixIcon: const Icon(LucideIcons.search, size: 12.5),
                                prefixIconConstraints:
                                    const BoxConstraints(minWidth: 26, minHeight: 30),
                                suffixIcon: _filter.isNotEmpty
                                    ? Center(
                                        widthFactor: 1.0,
                                        child: OrbitClearButton(
                                          onTap: () {
                                            _filterCtrl.clear();
                                            setState(() => _filter = '');
                                          },
                                        ),
                                      )
                                    : null,
                                suffixIconConstraints:
                                    const BoxConstraints(minWidth: 24, minHeight: 30),
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 0,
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
              if (_error != null)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  color: c.sealSoft,
                  child: Text(_error!, style: TextStyle(color: c.error, fontSize: 11.5)),
                ),
              // Column Header
              Container(
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: c.surface1,
                  border: Border(bottom: BorderSide(color: c.borderSubtle)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        onTap: () => setState(() {
                          if (_sortBy == 'name') {
                            _sortAsc = !_sortAsc;
                          } else {
                            _sortBy = 'name';
                            _sortAsc = true;
                          }
                        }),
                        child: Text(
                          '名称${_sortBy == "name" ? (_sortAsc ? " ↑" : " ↓") : ""}',
                          style: TextStyle(
                            color: c.textSecondary,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 84,
                      child: InkWell(
                        onTap: () => setState(() {
                          if (_sortBy == 'size') {
                            _sortAsc = !_sortAsc;
                          } else {
                            _sortBy = 'size';
                            _sortAsc = false;
                          }
                        }),
                        child: Text(
                          '大小${_sortBy == "size" ? (_sortAsc ? " ↑" : " ↓") : ""}',
                          style: TextStyle(
                            color: c.textSecondary,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 34),
                  ],
                ),
              ),
              // Virtualized local list
              Expanded(
                child: OrbitDirectionalEntrance(
                  contentKey: _currentPath,
                  direction: _pathDirection,
                  axis: Axis.vertical,
                  distance: 6.0,
                  child: _showLoadingIndicator
                      ? const Center(child: Orbit3dLoadingIndicator(size: 104))
                      : visible.isEmpty
                          ? Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    _filter.trim().isNotEmpty
                                        ? '没有符合筛选条件的条目'
                                        : '本机目录为空',
                                    style: TextStyle(color: c.textMuted, fontSize: 12),
                                  ),
                                  if (_filter.trim().isNotEmpty) ...[
                                    const SizedBox(height: 6),
                                    TextButton(
                                      onPressed: () {
                                        _filterCtrl.clear();
                                        setState(() => _filter = '');
                                      },
                                      child: const Text('清除筛选'),
                                    ),
                                  ],
                                ],
                              ),
                            )
                          : CustomScrollView(
                            key: ValueKey(_currentPath),
                            slivers: [
                              SliverFixedExtentList(
                                itemExtent: 36,
                                delegate: SliverChildBuilderDelegate(
                                  (context, index) {
                                    final item = visible[index];
                                    final isSelected = _selected.contains(item.path);
                                    final dragPaths = isSelected && selectedItems.isNotEmpty
                                        ? selectedItems.map((e) => e.path).toList()
                                        : [item.path];

                                    return OrbitStaggeredItem(
                                      key: ValueKey('loc-${item.path}'),
                                      index: index,
                                      staggerKey: _currentPath,
                                      maxIndex: 10,
                                      offset: const Offset(0, 4),
                                      child: Draggable<SftpLocalDragPayload>(
                                        data: SftpLocalDragPayload(dragPaths),
                                        dragAnchorStrategy: pointerDragAnchorStrategy,
                                        feedback: Material(
                                          color: Colors.transparent,
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                              vertical: 6,
                                            ),
                                            decoration: BoxDecoration(
                                              color: c.surface2,
                                              borderRadius: BorderRadius.circular(5),
                                              border: Border.all(color: c.accentPrimary),
                                              boxShadow: const [
                                                BoxShadow(color: Colors.black54, blurRadius: 10),
                                              ],
                                            ),
                                            child: Text(
                                              dragPaths.length == 1
                                                  ? '上传：${item.name}'
                                                  : '批量上传 ${dragPaths.length} 项',
                                              style: TextStyle(color: c.textPrimary, fontSize: 12),
                                            ),
                                          ),
                                        ),
                                        child: OrbitPressable(
                                          pressScale: 1.0,
                                          haptic: OrbitHaptic.none,
                                          onTap: () {
                                            if (_tapTracker.isDoubleTap(item.path)) {
                                              _openEntry(item);
                                            } else {
                                              _handleRowTap(item, visible);
                                            }
                                          },
                                          builder: (context, hovered, press) => AnimatedContainer(
                                            duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                                            curve: OrbitMotion.out,
                                            padding: const EdgeInsets.symmetric(horizontal: 10),
                                            decoration: BoxDecoration(
                                              color: isSelected
                                                  ? c.accentPrimarySoft
                                                  : (hovered || press > 0.1
                                                      ? c.surface2
                                                      : Colors.transparent),
                                              border: Border(
                                                bottom: BorderSide(color: c.borderSubtle),
                                              ),
                                            ),
                                            child: Row(
                                              children: [
                                                Icon(
                                                  item.isDir
                                                      ? LucideIcons.folder
                                                      : LucideIcons.file,
                                                  size: 14.5,
                                                  color: item.isDir
                                                      ? c.accentPrimary
                                                      : c.textSecondary,
                                                ),
                                                const SizedBox(width: 7),
                                                Expanded(
                                                  child: Text(
                                                    item.name,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      color: c.textPrimary,
                                                      fontSize: 12,
                                                    ),
                                                  ),
                                                ),
                                                SizedBox(
                                                  width: 84,
                                                  child: Text(
                                                    item.isDir ? '—' : formatBytes(item.size),
                                                    style: TextStyle(
                                                      color: c.textMuted,
                                                      fontSize: 11,
                                                      fontFamily: 'JetBrains Mono',
                                                    ),
                                                  ),
                                                ),
                                                if (widget.remoteReady)
                                                  OrbitIconAction(
                                                    icon: LucideIcons.arrowRight,
                                                    tooltip: '上传到当前远端目录',
                                                    size: 12.5,
                                                    padding: 4,
                                                    onTap: () =>
                                                        widget.onUploadToRemote([item.path]),
                                                  )
                                                else
                                                  const SizedBox(width: 24),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                  childCount: visible.length,
                                ),
                              ),
                            ],
                          ),
                ),
              ),
              // Local Batch Upload Footer
              if (selectedItems.isNotEmpty && widget.remoteReady)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: c.accentPrimarySoft,
                    border: Border(top: BorderSide(color: c.accentPrimaryRing)),
                  ),
                  child: Row(
                    children: [
                      Text(
                        '本机已选 ${selectedItems.length} 项',
                        style: TextStyle(
                          color: c.accentPrimaryHover,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Spacer(),
                      OrbitToolbarButton(
                        icon: LucideIcons.upload,
                        label: s.t('sftp.uploadToRemote'),
                        active: true,
                        height: 26,
                        onTap: () => widget.onUploadToRemote(
                          selectedItems.map((e) => e.path).toList(),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
