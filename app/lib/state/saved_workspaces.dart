part of 'workbench_controller.dart';

class TmuxDestination {
  const TmuxDestination(this.name, this.windowIndex);
  final String name;
  final int? windowIndex;

  // Session IDs can be reused after a server restart. Use an exact name
  // and leave the user at a shell prompt if the session no longer exists.
  String? get attachCommand {
    if (name.isEmpty || RegExp(r'[\x00-\x1f\x7f:]').hasMatch(name)) return null;
    final quoted = name.replaceAll("'", r"'\''");
    final window = windowIndex == null ? '' : ':$windowIndex';
    return " tmux attach-session -t '=$quoted$window'";
  }
}

// Persist an inventory reference or a quick-connect endpoint. Never serialize
// live sessions, credentials, terminal output or commands from a multiplexed pane.
class _SavedConnection {
  const _SavedConnection({
    this.hostId,
    this.profileId,
    this.adapterId,
    this.adapterSession,
    this.local = false,
    this.address,
    this.port,
    this.username,
    this.prompt = false,
    this.path,
    this.tmux,
  });

  final String? hostId, profileId, adapterId, adapterSession;
  final bool local, prompt;
  final String? address, username, path;
  final int? port;
  final TmuxDestination? tmux;

  Map<String, dynamic> toJson() => {
    'hostId': ?hostId,
    'profileId': ?profileId,
    'adapterId': ?adapterId,
    'adapterSession': ?adapterSession,
    if (local) 'local': true,
    if (!local && hostId == null) ...{
      'address': address,
      'username': username,
      'port': port,
      if (prompt) 'prompt': true,
    },
    'path': ?path,
    'tmux': ?tmux?.name,
    'window': ?tmux?.windowIndex,
  };

  factory _SavedConnection.fromJson(Map<String, dynamic> json) {
    final target = _SavedConnection(
      hostId: json['hostId'],
      profileId: json['profileId'],
      adapterId: json['adapterId'],
      adapterSession: json['adapterSession'],
      local: json['local'] == true,
      address: json['address'],
      port: json['port'],
      username: json['username'],
      prompt: json['prompt'] == true,
      path: json['path'],
      tmux: json['tmux'] == null
          ? null
          : TmuxDestination(json['tmux'], json['window']),
    );
    if (!target.local &&
        target.hostId == null &&
        (target.address?.isNotEmpty != true ||
            target.username?.isNotEmpty != true ||
            (target.port ?? 0) < 1 ||
            target.port! > 65535)) {
      throw const FormatException('Invalid connection');
    }
    return target;
  }
}

class _SavedTab {
  _SavedTab(this.panes, this.focus, this.axis, this.ratio);
  final List<_SavedConnection> panes;
  final int focus;
  final Axis axis;
  final double ratio;

  Map<String, dynamic> toJson() => {
    'panes': panes,
    'focus': focus,
    'axis': axis.name,
    'ratio': ratio,
  };

  factory _SavedTab.fromJson(Map<String, dynamic> json) {
    final panes = (json['panes'] as List)
        .cast<Map<String, dynamic>>()
        .map(_SavedConnection.fromJson)
        .toList();
    if (panes.isEmpty || panes.length > 2) {
      throw const FormatException('Invalid split');
    }
    return _SavedTab(
      panes,
      (json['focus'] as int).clamp(0, panes.length - 1),
      Axis.values.byName(json['axis']),
      (json['ratio'] as num).toDouble().clamp(0.22, 0.78),
    );
  }
}

class SavedWorkspace {
  SavedWorkspace._(
    this.name,
    this._tabs,
    this._active,
    this._drawer,
    this._sftp,
  );

  final String name;
  final List<_SavedTab> _tabs;
  final int _active;
  final bool _drawer;
  final List<_SavedConnection> _sftp;

  int get tabCount => _tabs.length;
  int get sftpCount =>
      _sftp.length +
      _tabs
          .expand((tab) => tab.panes)
          .where((pane) => pane.path != null)
          .length;

  Map<String, dynamic> toJson() => {
    'name': name,
    'tabs': _tabs,
    'active': _active,
    'drawer': _drawer,
    'sftp': _sftp,
  };

  static List<SavedWorkspace> load(File file) {
    if (!file.existsSync()) return const [];
    final saved = <SavedWorkspace>[];
    try {
      final entries = jsonDecode(file.readAsStringSync()) as List;
      for (final entry in entries) {
        try {
          final tabs = (entry['tabs'] as List)
              .cast<Map<String, dynamic>>()
              .map(_SavedTab.fromJson)
              .toList();
          final files = (entry['sftp'] as List)
              .cast<Map<String, dynamic>>()
              .map(_SavedConnection.fromJson)
              .toList();
          if (tabs.isEmpty && files.isEmpty) continue;
          saved.add(
            SavedWorkspace._(
              entry['name'],
              tabs,
              entry['active'],
              entry['drawer'] == true,
              files,
            ),
          );
        } on Object {
          // A damaged entry must not prevent other layouts from loading.
          continue;
        }
      }
    } on Object {
      return const [];
    }
    return List.unmodifiable(saved);
  }
}

extension WorkspaceActions on WorkbenchController {
  bool get canSaveWorkspace =>
      tabs.isNotEmpty || sftpTabs.any((t) => t.ownsSshSession);

  _SavedConnection _capturePane(TerminalPaneState pane) {
    final linked = _findSftpTabBySshSessionId(pane.sessionId);
    return _SavedConnection(
      hostId: pane.hostId,
      profileId: pane.localProfile?.id,
      adapterId: pane.adapterProfile?.id,
      adapterSession: pane.adapterProfile?.id == 'tmux'
          ? pane.adapterSession ??
                (pane.isLocal ? 'orbit-${pane.sessionId}' : pane.sessionId)
          : null,
      local: pane.isLocal,
      address: pane.address,
      port: pane.port,
      username: pane.username,
      prompt: pane.promptOnRestore,
      path: linked?.currentPath ?? pane.restoredSftpPath,
      tmux: pane.tmuxDestination,
    );
  }

  bool saveWorkspace(String name) {
    name = name.trim();
    if (name.isEmpty || !canSaveWorkspace) return false;
    final layout = SavedWorkspace._(
      name,
      [
        for (final tab in tabs)
          _SavedTab(
            tab.panes.map(_capturePane).toList(),
            tab.panes.indexOf(tab.focusedPane),
            tab.splitAxis,
            tab.splitRatio,
          ),
      ],
      tabs.indexWhere((t) => t.tabId == activeTabId),
      sftpDrawerOpen,
      [
        for (final tab in sftpTabs)
          if (tab.ownsSshSession)
            _SavedConnection(
              hostId: tab.host?.id,
              address: tab.address,
              port: tab.port,
              username: tab.username,
              prompt: tab.promptOnRestore,
              path: tab.currentPath,
            ),
      ],
    );
    return _writeWorkspaces([
      layout,
      ...workspaces.where((item) => item.name != name),
    ]);
  }

  bool deleteWorkspace(SavedWorkspace layout) =>
      _writeWorkspaces(workspaces.where((item) => item != layout).toList());

  bool _writeWorkspaces(List<SavedWorkspace> next) {
    try {
      final temp = File('${_workspaceFile.path}.tmp');
      temp.writeAsStringSync(jsonEncode(next), flush: true);
      temp.renameSync(_workspaceFile.path);
    } on FileSystemException {
      showNotice(strings.t('workspace.writeFailed'));
      return false;
    }
    _workspaces = List.unmodifiable(next);
    _workspaceChanged();
    return true;
  }

  TerminalPaneState? _restorePane(_SavedConnection saved) {
    final host = hosts.where((h) => h.id == saved.hostId).firstOrNull;
    final profile = localShells
        .where((p) => p.id == saved.profileId)
        .firstOrNull;
    final adapter = terminalAdapters
        .where((a) => a.id == saved.adapterId)
        .firstOrNull;
    if ((saved.hostId != null && host == null) ||
        (saved.adapterId != null && adapter == null) ||
        (saved.local && profile == null && adapter == null)) {
      return null;
    }
    final local = saved.local;
    final title = local
        ? profile?.name ?? adapter!.name
        : host?.name ?? '${saved.username}@${saved.address}';
    return TerminalPaneState(
        paneId: _nextId('pane'),
        sessionId: _nextId(local ? 'local' : 'ssh'),
        sessionKind: local ? 'local' : 'ssh',
        hostId: host?.id,
        localProfile: profile,
        adapterProfile: adapter,
        title: saved.tmux == null ? title : '$title · tmux:${saved.tmux!.name}',
        address: local
            ? profile?.executable ?? adapter!.command
            : host?.address ?? saved.address!,
        port: local ? 0 : host?.port ?? saved.port!,
        username: local
            ? profile?.badge ?? adapter!.badge
            : host?.username ?? saved.username!,
        cols: _lastTerminalCols,
        rows: _lastTerminalRows,
      )
      ..adapterSession = saved.adapterSession
      ..promptOnRestore = saved.prompt
      ..tmuxDestination = saved.tmux
      ..restoredSftpPath = saved.path;
  }

  Future<void> restoreWorkspace(
    SavedWorkspace layout, {
    bool compact = false,
  }) async {
    final added = <WorkspaceTabState>[];
    final files = <SftpTabState>[];
    String? selected;
    var skipped = 0;
    for (final (index, tab) in layout._tabs.indexed) {
      final resolved = tab.panes.map(_restorePane).toList();
      final panes = resolved.whereType<TerminalPaneState>().toList();
      skipped += resolved.length - panes.length;
      if (panes.isEmpty) continue;
      final focus = resolved[tab.focus] ?? panes.first;
      final groups = compact ? panes.map((pane) => [pane]) : [panes];
      for (final group in groups) {
        final id = _nextId('tab');
        if (index == layout._active && group.contains(focus)) selected = id;
        added.add(
          WorkspaceTabState(
            tabId: id,
            panes: group,
            focusedPaneId: compact ? group.first.paneId : focus.paneId,
            splitAxis: tab.axis,
            splitRatio: tab.ratio,
          ),
        );
      }
    }
    for (final saved in layout._sftp) {
      final host = hosts.where((h) => h.id == saved.hostId).firstOrNull;
      if ((saved.hostId != null && host == null) || saved.local) {
        skipped++;
        continue;
      }
      final tab = host != null
          ? _hostSftpTab(host, saved.path ?? '~')
          : _quickSftpTab(
              saved.username!,
              saved.address!,
              saved.port!,
              saved.path ?? '~',
            );
      tab.promptOnRestore = saved.prompt;
      files.add(tab);
    }
    if (skipped > 0) {
      showNotice(
        strings.t('workspace.missing').replaceAll('{count}', '$skipped'),
      );
    }
    if (files.isNotEmpty) activeSftpTabId = files.first.tabId;
    if (added.isNotEmpty) {
      tabs.addAll(added);
      activeTabId = selected ?? added.first.tabId;
      page = OrbitPage.workspace;
      sftpDrawerOpen = layout._drawer && !compact;
      if (sftpDrawerOpen) {
        monitorDrawerOpen = tunnelDrawerOpen = tmuxDrawerOpen = false;
      }
      unawaited(_followDrawerPane(focusedPane));
    } else if (files.isNotEmpty) {
      page = OrbitPage.sftp;
    } else {
      return;
    }
    _workspaceChanged();
    // Each connection owns its own retry state. Install the entire layout
    // before starting any requests so completion order cannot change focus.
    await Future.wait([
      for (final tab in added)
        for (final pane in tab.panes) _connectPane(pane),
      for (final tab in files) _connectSftpTab(tab),
    ]);
  }
}
