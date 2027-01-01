import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import '../bridge/orbit_bridge.dart';
import '../l10n/strings.dart';
import '../models/clipboard_entry.dart';
import '../models/command_manual.dart';
import '../models/monitor_models.dart';
import '../models/orbit_models.dart';
import '../theme/orbit_font_bundle.dart';
import '../utils/app_update_service.dart';
import '../utils/platform_file_io.dart';
import '../utils/terminal_link_detector.dart';
import 'monitor_alert_engine.dart';

part 'saved_workspaces.dart';

enum OrbitPage {
  workspace,
  hosts,
  sftp,
  tunnels,
  handbook,
  clipboard,
  replay,
  identities,
  sync,
  settings,
}

enum WorkspaceSplitSide {
  left,
  right,
  top,
  bottom;

  Axis get axis =>
      this == left || this == right ? Axis.horizontal : Axis.vertical;
  bool get before => this == left || this == top;
}

typedef TerminalDragData = ({String tabId, String? paneId});

class SftpTabState {
  SftpTabState({
    required this.tabId,
    required this.title,
    required this.subtitle,
    required this.sourceKind,
    required this.sshSessionId,
    this.host,
    required this.address,
    required this.port,
    required this.username,
    this.initialPath = '~',
  }) : currentPath = initialPath.trim().isEmpty ? '~' : initialPath.trim();

  final String tabId;
  String title;
  String subtitle;
  final String sourceKind; // 'host' | 'quick' | 'terminal'
  String sshSessionId;
  final HostModel? host;
  final String address;
  final int port;
  final String username;
  final String initialPath;
  bool promptOnRestore = false;

  String? sftpSessionId;
  String state =
      'connecting'; // 'connecting' | 'verifying' | 'authenticating' | 'initializing' | 'running' | 'error' | 'exited'
  String statusMessage = '';
  String currentPath;
  String parentPath = '/';
  List<SftpEntryModel> entries = [];
  SftpFsInfoModel? fsInfo;
  bool loading = true;
  String? error;

  bool get isConnecting =>
      state == 'connecting' ||
      state == 'verifying' ||
      state == 'authenticating' ||
      state == 'initializing';

  final List<String> backStack = [];
  final List<String> forwardStack = [];

  bool get canGoBack => backStack.isNotEmpty;
  bool get canGoForward => forwardStack.isNotEmpty;

  String get bookmarkGroupKey =>
      host?.id ?? formatUserHostPort(username, address, port);

  List<SftpEntryModel>? _cachedVisible;
  List<SftpEntryModel>? _cachedEntriesRef;
  String _cachedFilter = '';
  String _cachedSortBy = '';
  bool _cachedSortAsc = true;
  bool _cachedShowHidden = false;

  int connectSeq = 0;
  int listSeq = 0;

  bool get ownsSshSession => sourceKind != 'terminal';
}

class _ExternalEditWatch {
  _ExternalEditWatch({
    required this.sftpSessionId,
    required this.remotePath,
    required this.localFile,
    required this.lastUploadedMtimeMs,
    required this.lastUploadedSize,
  });

  final String sftpSessionId;
  final String remotePath;
  final File localFile;
  int lastUploadedMtimeMs;
  int lastUploadedSize;
  StreamSubscription<FileSystemEvent>? sub;
  Timer? debounce;
  bool uploading = false;

  Future<void> dispose() async {
    debounce?.cancel();
    await sub?.cancel();
  }
}

class TerminalPaneState {
  TerminalPaneState({
    required this.paneId,
    required this.sessionId,
    this.hostId,
    this.sessionKind = 'ssh',
    this.localProfile,
    this.adapterProfile,
    required this.title,
    required this.address,
    required this.port,
    required this.username,
    this.cols = 120,
    this.rows = 36,
  });

  final String paneId;
  String sessionId;
  final String? hostId;
  final String sessionKind; // 'ssh' | 'local'
  final LocalShellProfileModel? localProfile;
  final TerminalAdapterProfileModel? adapterProfile;
  String title;
  final String address;
  final int port;
  final String username;

  bool get isLocal => sessionKind == 'local';
  bool promptOnRestore = false;
  String? restoredSftpPath;
  String? adapterSession;
  // Explicit attach also identifies tmux with a hidden/custom status line.
  TmuxDestination? tmuxDestination;
  bool get tmuxAttached => tmuxDestination != null || adapterProfile?.id == 'tmux';
  bool get isLocalAgent => isLocal && adapterProfile?.kind == 'agent';
  String get protocolBadge =>
      adapterProfile?.badge ??
      (isLocal ? (localProfile?.badge ?? 'LOCAL') : 'SSH');

  String state = 'connecting';
  String statusMessage = '';
  String? _registeredSessionId;
  bool? _appliedVisibility;
  (int, int)? _appliedSize;
  String? _resizingSessionId;
  Future<void> _inputTail = Future.value();
  int _pendingInputBytes = 0;
  int cols;
  int rows;
  bool searchOpen = false;
  int _searchSequence = 0;
  String searchPattern = '';
  bool searchCaseSensitive = false;
  bool searchRegex = false;
  bool searchWholeWord = false;
  int searchStep = 0;
  int searchTotal = 0;
  int searchActiveIndex = -1;

  /// Per-pane repaint ticker updated directly on Rust `FrameDirty` without
  /// rebuilding the rest of the Flutter widget tree.
  final ValueNotifier<int> frameTick = ValueNotifier<int>(0);

  /// Latest OSC 52 clipboard payload buffered in [TerminalCopyMode.manual] so
  /// tmux selections can be copied explicitly without silently overwriting the
  /// system clipboard.
  final ValueNotifier<String?> pendingOsc52Text = ValueNotifier<String?>(null);

  /// Whether the remote terminal (e.g. tmux / vim / htop) currently captures
  /// mouse events via VT mouse reporting.
  final ValueNotifier<bool> mouseReportActive = ValueNotifier<bool>(false);

  void dispose() {
    frameTick.dispose();
    pendingOsc52Text.dispose();
    mouseReportActive.dispose();
  }
}

class WorkspaceTabState {
  WorkspaceTabState({
    required this.tabId,
    required this.panes,
    required this.focusedPaneId,
    this.splitAxis = Axis.horizontal,
    this.splitRatio = 0.5,
  });

  final String tabId;
  final List<TerminalPaneState> panes;
  String focusedPaneId;
  Axis splitAxis;
  double splitRatio;

  bool get canAddPane => panes.length < 2;
  String get title => panes.isEmpty ? 'SSH' : panes.first.title;
  TerminalPaneState get focusedPane => panes.firstWhere(
    (p) => p.paneId == focusedPaneId,
    orElse: () => panes.first,
  );
}

typedef _SplitMove = ({
  WorkspaceTabState source,
  WorkspaceTabState target,
  TerminalPaneState pane,
});

class PasswordPromptRequest {
  const PasswordPromptRequest({
    required this.title,
    required this.subtitle,
    this.hostId,
    this.address,
    this.port = 22,
    this.username,
    this.retryPaneId,
    this.standaloneSftp = false,
    this.sftpPageTab = false,
    this.retrySftpTabId,
    this.initialPath,
    this.tunnelId,
    this.tunnelSshSessionId,
    this.adapter,
    this.splitInActiveTab = false,
    this.splitAxis = Axis.horizontal,
  });

  final String title;
  final String subtitle;
  final String? hostId;
  final String? address;
  final int port;
  final String? username;
  final String? retryPaneId;
  final bool standaloneSftp;
  final bool sftpPageTab;
  final String? retrySftpTabId;
  final String? initialPath;
  final String? tunnelId;
  final String? tunnelSshSessionId;
  final TerminalAdapterProfileModel? adapter;
  final bool splitInActiveTab;
  final Axis splitAxis;
}

class WorkbenchController extends ChangeNotifier {
  WorkbenchController(
    this.bridge, {
    OrbitFontBundle? fontBundle,
    AppUpdateService? updateService,
    this.autoPollMiniTelemetry = false,
  }) : _fontBundle = fontBundle,
       _updateService = updateService ?? AppUpdateService(),
       _updateState = AppUpdateState(
         currentVersion: (updateService ?? AppUpdateService()).currentVersion,
       );

  final OrbitBridge bridge;
  final OrbitFontBundle? _fontBundle;
  final AppUpdateService _updateService;
  final bool autoPollMiniTelemetry;
  AppUpdateState _updateState;
  AppUpdateCancelToken? _updateCancelToken;
  int _lastUpdateProgressNotifyMicros = 0;

  AppUpdateState get updateState => _updateState;
  String get appVersion => _updateService.currentVersion;
  String get updateReleasesUrl => _updateService.releasesPageUrl;
  bool get hasAvailableUpdate => _updateState.hasUpdate;
  bool get hasUnignoredUpdate =>
      _updateState.hasUpdate &&
      preferences.skippedUpdateVersion != _updateState.latestRelease?.version;
  StreamSubscription<Map<String, dynamic>>? _eventSub;
  bool _disposed = false;

  bool initialized = false;
  String? initError;
  bool windowVisible = true;
  bool _appliedWindowVisible = true;
  bool _updatingCloudVisibility = false;
  bool _visibilityUpdateRequested = false;
  bool _updatingVisibilities = false;
  static const double defaultSidebarWidth = 244.0;
  static const double minSidebarWidth = 180.0;
  static const double maxSidebarWidth = 480.0;
  bool sidebarOpen = true;
  double sidebarWidth = defaultSidebarWidth;
  static const int maxClipboardHistoryEntries = 200;
  static const int maxClipboardEntryChars = 256 * 1024;

  OrbitPage page = OrbitPage.workspace;
  late File _workspaceFile;
  List<SavedWorkspace> _workspaces = const [];
  List<SavedWorkspace> get workspaces => _workspaces;
  void _workspaceChanged() {
    _syncVisibilities();
    notifyListeners();
  }

  CommandManual? selectedManual;
  String? selectedClipboardEntryId;
  final List<ClipboardEntryModel> _clipboardHistory = [];
  File? _clipboardHistoryFile;
  Timer? _clipboardSaveTimer;
  Timer? _clipboardSyncTimer;
  String? _lastSeenSystemClipboardText;
  bool _clipboardSyncing = false;

  List<ClipboardEntryModel> get clipboardHistory =>
      List.unmodifiable(_clipboardHistory);

  ClipboardEntryModel? get selectedClipboardEntry {
    final id = selectedClipboardEntryId;
    if (id == null) return null;
    for (final entry in _clipboardHistory) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  List<HostModel> hosts = [];
  List<HostGroupModel> groups = [];
  List<KnownHostModel> knownHosts = [];
  List<SshKeyMetaModel> sshKeys = [];
  List<SnippetModel> snippets = [];
  List<LocalShellProfileModel> localShells = [];
  List<TerminalAdapterProfileModel> terminalAdapters = [];
  List<TunnelRuleModel> tunnels = [];
  final Map<String, TunnelStatusModel> _tunnelStatuses = {};
  late final Map<String, TunnelStatusModel> tunnelStatuses =
      UnmodifiableMapView(_tunnelStatuses);
  final _activeTunnelCount = ValueNotifier<int>(0);
  final _tunnelStats = <String, ValueNotifier<int>>{};
  final _tunnelTotals = ValueNotifier<int>(0);
  final _retiredTunnelRuns = <String, int>{};
  int _tunnelRefresh = 0;

  ValueListenable<int> get tunnelTotals => _tunnelTotals;
  ValueListenable<int> tunnelStats(String id) =>
      _tunnelStats.putIfAbsent(id, () => ValueNotifier<int>(0));
  ValueListenable<int> get activeTunnelCountListenable => _activeTunnelCount;
  int get activeTunnelCount => _activeTunnelCount.value;
  bool tunnelDrawerOpen = false;
  double tunnelDrawerWidth = 420;
  bool tmuxDrawerOpen = false;
  double tmuxDrawerWidth = 400;
  bool monitorDrawerOpen = false;
  double monitorDrawerWidth = 430;

  final Map<String, TmuxListResultModel> _tmuxBySession = {};
  final Set<String> _tmuxLoadingSessions = {};
  final Map<String, String> _tmuxErrors = {};

  TmuxListResultModel? tmuxResultFor(String sessionId) =>
      _tmuxBySession[sessionId];
  bool isTmuxLoading(String sessionId) =>
      _tmuxLoadingSessions.contains(sessionId);
  String? tmuxErrorFor(String sessionId) => _tmuxErrors[sessionId];

  int monitorDrawerTab = 0; // 0:overview 1:disks 2:processes 3:ports 4:services
  bool monitorAutoRefresh = true;
  bool showMiniTelemetryBar = true;
  Timer? _monitorTimer;
  final Map<String, ServerMonitorSnapshotModel> _monitorBySession = {};
  final Map<String, ServerMonitorSnapshotModel> _monitorByHostId = {};
  final Map<String, MonitorHistoryBuffer> _monitorHistoryBySession = {};
  final Set<String> _monitorLoadingSessions = {};
  final Map<String, String> _monitorErrors = {};

  ServerMonitorSnapshotModel? monitorSnapshotFor(String sessionId) =>
      _monitorBySession[sessionId];
  ServerMonitorSnapshotModel? monitorSnapshotForHost(String hostId) =>
      _monitorByHostId[hostId];
  MonitorHistoryBuffer? monitorHistoryFor(String sessionId) =>
      _monitorHistoryBySession[sessionId];
  bool isMonitorLoading(String sessionId) =>
      _monitorLoadingSessions.contains(sessionId);
  String? monitorErrorFor(String sessionId) => _monitorErrors[sessionId];

  /// Threshold alerting layered on top of the existing monitor probe. Alerts
  /// are evaluated in Dart right after a snapshot merge, so no extra Rust
  /// polling task or SSH round trip is introduced for the focused session.
  final MonitorAlertEngine _alertEngine = MonitorAlertEngine();
  Timer? _monitorAlertTimer;
  final List<MonitorAlertEvent> _alertHistory = [];
  final Set<String> _alertPollingSessions = {};

  /// Fired when a rule breaches or recovers; the shell uses it for tray hints.
  void Function(MonitorAlertEvent event)? onMonitorAlert;

  List<MonitorActiveAlert> get activeMonitorAlerts => _alertEngine.activeAlerts;
  List<MonitorAlertEvent> get monitorAlertHistory =>
      List.unmodifiable(_alertHistory);
  List<MonitorActiveAlert> monitorAlertsForHost(String hostId) =>
      _alertEngine.activeForHost(hostId);
  List<MonitorActiveAlert> monitorAlertsForSession(String sessionId) {
    final hostId = _findPaneBySessionId(sessionId)?.hostId;
    if (hostId == null || hostId.isEmpty) return const [];
    return _alertEngine.activeForHost(hostId);
  }

  bool get monitorAlertsActive =>
      preferences.monitorAlertsEnabled &&
      preferences.monitorAlertRules.any((r) => r.enabled);

  bool localShellsLoading = false;
  String hostPlatform = Platform.operatingSystem;
  AppPreferencesModel preferences = const AppPreferencesModel();
  Future<void> _preferenceWrites = Future.value();
  bool encryptionAvailable = false;
  String encryptionBackend = 'unknown';
  bool agentAvailable = false;
  bool legacyDbDetected = false;

  String hostSearch = '';
  String selectedGroup = '';

  final List<WorkspaceTabState> tabs = [];
  String? activeTabId;
  int _lastTerminalCols = 120;
  int _lastTerminalRows = 36;

  // SFTP drawer state
  bool sftpDrawerOpen = false;
  double sftpDrawerWidth = 420;
  bool sftpAutoFollowCwd = false;
  Timer? _cwdFollowTimer;
  String? _lastAutoFollowedCwd;

  bool broadcastEnabled = false;
  final Set<String> broadcastSessionIds = {};

  final Map<String, RecordingStatusModel> _recordingsBySession = {};

  RecordingStatusModel? recordingFor(String sessionId) =>
      _recordingsBySession[sessionId];

  bool isPaneInBroadcast(String sessionId) =>
      broadcastEnabled && broadcastSessionIds.contains(sessionId);

  List<TerminalPaneState> get allRunningPanes => [
    for (final tab in tabs)
      for (final p in tab.panes)
        if (p.state == 'running') p,
  ];
  SftpTabState? _drawerTab;
  TerminalPaneState? _waitingDrawerPane;
  String? get activeSftpSshSessionId =>
      _drawerTab?.sshSessionId ?? _waitingDrawerPane?.sessionId;
  String? get activeSftpSessionId =>
      _drawerTab?.state == 'running' ? _drawerTab?.sftpSessionId : null;
  String get sftpTargetTitle {
    final tab = _drawerTab;
    if (tab == null) return _waitingDrawerPane?.title ?? '';
    return tab.ownsSshSession ? '${tab.title} (SFTP)' : tab.title;
  }

  String get sftpTargetEndpoint {
    final tab = _drawerTab;
    if (tab != null) return tab.subtitle;
    final pane = _waitingDrawerPane;
    return pane == null
        ? ''
        : formatUserHostPort(pane.username, pane.address, pane.port);
  }

  String get sftpDrawerState {
    final tab = _drawerTab;
    if (tab != null) return tab.state;
    return _waitingDrawerPane?.state ?? 'idle';
  }

  String get sftpStatusMessage {
    final tab = _drawerTab;
    if (tab != null) return tab.statusMessage;
    return _waitingDrawerPane?.statusMessage ?? '';
  }

  bool get hasSftpDrawerTarget =>
      _drawerTab != null || _waitingDrawerPane != null;
  String get sftpPath => _drawerTab?.currentPath ?? '~';
  String get sftpParentPath => _drawerTab?.parentPath ?? '/';
  List<SftpEntryModel> get sftpEntries => _drawerTab?.entries ?? const [];
  SftpFsInfoModel? get sftpFsInfo => _drawerTab?.fsInfo;
  List<String> get sftpBackStack => _drawerTab?.backStack ?? const [];
  List<String> get sftpForwardStack => _drawerTab?.forwardStack ?? const [];
  bool get canSftpGoBack => sftpBackStack.isNotEmpty;
  bool get canSftpGoForward => sftpForwardStack.isNotEmpty;

  List<SftpEntryModel>? _drawerCachedVisible;
  List<SftpEntryModel>? _drawerCachedEntriesRef;
  String _drawerCachedFilter = '';
  String _drawerCachedSortBy = '';
  bool _drawerCachedSortAsc = true;
  bool _drawerCachedShowHidden = false;

  bool get sftpLoading =>
      (_drawerTab?.loading ?? false) ||
      (_drawerTab?.isConnecting ?? false) ||
      (_waitingDrawerPane?.state == 'connecting' ||
          _waitingDrawerPane?.state == 'verifying' ||
          _waitingDrawerPane?.state == 'authenticating');
  String? get sftpError {
    final tab = _drawerTab;
    if (tab != null) {
      if (tab.error != null && tab.error!.trim().isNotEmpty) return tab.error;
      if (tab.state == 'error') return 'SFTP 连接失败';
      if (tab.state == 'exited') return 'SFTP 会话已断开';
      return null;
    }
    final pane = _waitingDrawerPane;
    if (pane != null && (pane.state == 'error' || pane.state == 'exited')) {
      return pane.statusMessage.trim().isNotEmpty
          ? pane.statusMessage
          : (pane.state == 'exited'
                ? 'SSH 会话已退出，无法启动 SFTP'
                : 'SSH 连接失败，无法启动 SFTP');
    }
    return null;
  }

  String sftpFilter = '';
  String sftpSortBy = 'name'; // 'name' | 'size' | 'mtime'
  bool sftpSortAsc = true;
  bool transferQueueOpen = false;
  final Map<String, SftpTransferModel> _transfers = {};
  late final Map<String, SftpTransferModel> transfers = UnmodifiableMapView(
    _transfers,
  );
  final List<String> _transferOrder = [];
  int _runningSpeedBps = 0;
  int _failedTransferCount = 0;
  int _completedDownloadRevision = 0;
  Timer? _transferNotifyTimer;
  final _transferUpdates = ValueNotifier<int>(0);
  final _activeTransferCount = ValueNotifier<int>(0);
  Listenable get transferUpdates => _transferUpdates;
  ValueListenable<int> get activeTransferCountListenable =>
      _activeTransferCount;
  final Map<String, Timer> _uploadRefreshTimers =
      {}; // sftpSessionId -> debounce timer
  final Map<String, Completer<SftpTransferModel>> _downloadWaiters = {};
  final List<_ExternalEditWatch> _externalEditWatches = [];
  final Map<String, Future<void>> _selectionChains = {};
  final Map<String, int> _selectionDragEpoch = {};
  final Map<String, (int, Future<void> Function())> _pendingDragSelectionOps = {};
  final Map<String, int> _activeDragDrainEpoch = {};
  Object? _focusedTerminalOwner;

  bool get terminalHasFocus => _focusedTerminalOwner != null;

  void setTerminalFocus(Object owner, bool focused) {
    if (focused) {
      _focusedTerminalOwner = owner;
    } else if (identical(_focusedTerminalOwner, owner)) {
      _focusedTerminalOwner = null;
    }
  }

  /// Optional override for opening external URLs (used in tests).
  Future<bool> Function(String url)? externalUrlOpener;

  /// Optional override for revealing a downloaded local file's folder (used in tests).
  Future<LocalFolderRevealResult> Function(String localPath)? localFolderOpener;

  /// Writes copied payloads to the system clipboard (can be overridden in tests).
  Future<void> Function(String text)? clipboardWriter;

  /// Reads plain text from the system clipboard (can be overridden in tests).
  Future<String?> Function()? clipboardReader;

  static Future<void> _defaultClipboardWriter(String text) =>
      Clipboard.setData(ClipboardData(text: text));

  static Future<String?> _defaultClipboardReader() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      return data?.text;
    } catch (_) {
      return null;
    }
  }

  // Standalone SFTP workbench page multi-tab state
  final List<SftpTabState> sftpTabs = [];
  String? activeSftpTabId;
  String sftpPageFilter = '';
  String sftpPageSortBy = 'name'; // 'name' | 'size' | 'mtime'
  bool sftpPageSortAsc = true;

  // Cloud sync state
  SyncStatusModel syncStatus = SyncStatusModel.initial;
  SyncFormDefaultsModel syncDefaults = const SyncFormDefaultsModel();
  SyncServerMetaModel? syncServerMeta;
  List<SyncDeviceModel> syncDevices = [];
  List<SyncRevisionModel> syncRevisions = [];
  bool syncRevisionsHasMore = false;
  String? syncRevisionsNextCursor;
  bool syncRevisionsLoadingMore = false;
  String? pendingRecoveryKey;
  bool syncBusy = false;
  bool syncManageLoading = false;
  String? syncActionError;

  // Prompts & notices
  final _trustQueue = <HostTrustChallengeModel>[];
  HostTrustChallengeModel? get pendingTrust => _trustQueue.firstOrNull;

  void _removeTrust(String? sessionId) {
    _trustQueue.removeWhere((item) => item.sessionId == sessionId);
  }

  final _conflictQueue = <SftpConflictPromptModel>[];
  SftpConflictPromptModel? get pendingConflict => _conflictQueue.firstOrNull;
  int get pendingConflictCount => _conflictQueue.length;

  List<SftpConflictPromptModel> conflictsForSession(String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) return const [];
    return _conflictQueue
        .where((p) => _transfers[p.transferId]?.sessionId == sessionId)
        .toList(growable: false);
  }

  bool hasTerminalSftpConflict(String sshSessionId) =>
      _conflictQueue.isNotEmpty &&
      hasConflictsForSession(
        _findSftpTabBySshSessionId(sshSessionId)?.sftpSessionId,
      );

  bool hasConflictsForSession(String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) return false;
    return _conflictQueue.any(
      (p) => _transfers[p.transferId]?.sessionId == sessionId,
    );
  }

  final _passwordQueue = Queue<PasswordPromptRequest>();
  PasswordPromptRequest? get pendingPassword => _passwordQueue.firstOrNull;
  set pendingPassword(PasswordPromptRequest? request) {
    if (request == null) {
      if (_passwordQueue.isNotEmpty) _passwordQueue.removeFirst();
    } else {
      _passwordQueue.add(request);
    }
  }
  String? noticeMessage;
  Timer? _noticeTimer;
  int _idSeq = 1;

  OrbitStrings get strings => OrbitStrings(preferences.locale);

  WorkspaceTabState? get activeTab {
    final id = activeTabId;
    return id == null ? null : _tabById(id) ?? tabs.firstOrNull;
  }

  WorkspaceTabState? _tabById(String id) =>
      tabs.where((tab) => tab.tabId == id).firstOrNull;

  TerminalPaneState? get focusedPane => activeTab?.focusedPane;

  SftpTabState? get activeSftpTab {
    if (activeSftpTabId == null) {
      return sftpTabs.isNotEmpty ? sftpTabs.first : null;
    }
    for (final tab in sftpTabs) {
      if (tab.tabId == activeSftpTabId) return tab;
    }
    return sftpTabs.isNotEmpty ? sftpTabs.first : null;
  }

  List<SftpEntryModel> visibleEntriesForSftpTab(SftpTabState tab) {
    final q = sftpPageFilter.trim().toLowerCase();
    final showHidden = preferences.sftpShowHidden;
    if (tab._cachedVisible != null &&
        identical(tab._cachedEntriesRef, tab.entries) &&
        tab._cachedFilter == q &&
        tab._cachedSortBy == sftpPageSortBy &&
        tab._cachedSortAsc == sftpPageSortAsc &&
        tab._cachedShowHidden == showHidden) {
      return tab._cachedVisible!;
    }
    final filtered = tab.entries.where((e) {
      if (!showHidden && e.name.startsWith('.')) return false;
      if (q.isNotEmpty && !e.name.toLowerCase().contains(q)) return false;
      return true;
    }).toList();

    final factor = sftpPageSortAsc ? 1 : -1;
    filtered.sort((a, b) {
      if (a.isDirLike != b.isDirLike) return a.isDirLike ? -1 : 1;
      if (sftpPageSortBy == 'size' && a.size != b.size) {
        return (a.size - b.size) * factor;
      }
      if (sftpPageSortBy == 'mtime' && a.mtime != b.mtime) {
        return (a.mtime - b.mtime) * factor;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase()) * factor;
    });
    tab._cachedEntriesRef = tab.entries;
    tab._cachedFilter = q;
    tab._cachedSortBy = sftpPageSortBy;
    tab._cachedSortAsc = sftpPageSortAsc;
    tab._cachedShowHidden = showHidden;
    tab._cachedVisible = filtered;
    return filtered;
  }

  LocalShellProfileModel? get defaultLocalShell =>
      localShells.where((s) => s.isDefault).firstOrNull ??
      localShells.firstOrNull;

  int get activeLocalSessionCount {
    var count = 0;
    for (final tab in tabs) {
      for (final p in tab.panes) {
        if (p.isLocal &&
            (p.state == 'running' ||
                p.state == 'connecting' ||
                p.state == 'authenticating')) {
          count++;
        }
      }
    }
    return count;
  }

  int get activeSshSessionCount {
    var count = 0;
    for (final tab in tabs) {
      for (final p in tab.panes) {
        if (!p.isLocal &&
            (p.state == 'running' ||
                p.state == 'connecting' ||
                p.state == 'authenticating')) {
          count++;
        }
      }
    }
    for (final ft in sftpTabs) {
      if (ft.ownsSshSession &&
          (ft.state == 'running' ||
              ft.state == 'connecting' ||
              ft.state == 'authenticating')) {
        count++;
      }
    }
    return count;
  }

  int get activeSessionCount => activeSshSessionCount + activeLocalSessionCount;

  int get activeTransferCount => _activeTransferCount.value;

  int get aggregateTransferSpeedBps => _runningSpeedBps;
  bool get hasFailedTransfers => _failedTransferCount > 0;
  int get completedDownloadRevision => _completedDownloadRevision;
  SftpTransferModel transferNewestFirst(int index) =>
      _transfers[_transferOrder[_transferOrder.length - 1 - index]]!;

  void _scheduleTransferUpdate() {
    _transferNotifyTimer ??= Timer(const Duration(milliseconds: 80), () {
      _transferNotifyTimer = null;
      _transferUpdates.value++;
    });
  }

  List<TerminalPaneState> get allSshPanes => [
    for (final tab in tabs) ...tab.panes,
  ];

  List<String> get hostGroupNames => <String>{
    for (final group in groups) group.name,
    for (final host in hosts)
      if (host.group.isNotEmpty) host.group,
  }.toList()..sort();

  List<HostModel> get filteredHosts {
    final q = hostSearch.trim().toLowerCase();
    return hosts.where((h) {
      if (selectedGroup.isNotEmpty && h.group != selectedGroup) return false;
      if (q.isEmpty) return true;
      return h.name.toLowerCase().contains(q) ||
          h.address.toLowerCase().contains(q) ||
          h.username.toLowerCase().contains(q) ||
          h.group.toLowerCase().contains(q);
    }).toList();
  }

  List<SftpEntryModel> get visibleSftpEntries {
    final q = sftpFilter.trim().toLowerCase();
    final showHidden = preferences.sftpShowHidden;
    if (_drawerCachedVisible != null &&
        identical(_drawerCachedEntriesRef, sftpEntries) &&
        _drawerCachedFilter == q &&
        _drawerCachedSortBy == sftpSortBy &&
        _drawerCachedSortAsc == sftpSortAsc &&
        _drawerCachedShowHidden == showHidden) {
      return _drawerCachedVisible!;
    }
    final filtered = sftpEntries.where((e) {
      if (!showHidden && e.name.startsWith('.')) return false;
      if (q.isNotEmpty && !e.name.toLowerCase().contains(q)) return false;
      return true;
    }).toList();

    final factor = sftpSortAsc ? 1 : -1;
    filtered.sort((a, b) {
      if (a.isDirLike != b.isDirLike) return a.isDirLike ? -1 : 1;
      if (sftpSortBy == 'size' && a.size != b.size) {
        return (a.size - b.size) * factor;
      }
      if (sftpSortBy == 'mtime' && a.mtime != b.mtime) {
        return (a.mtime - b.mtime) * factor;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase()) * factor;
    });
    _drawerCachedEntriesRef = sftpEntries;
    _drawerCachedFilter = q;
    _drawerCachedSortBy = sftpSortBy;
    _drawerCachedSortAsc = sftpSortAsc;
    _drawerCachedShowHidden = showHidden;
    _drawerCachedVisible = filtered;
    return filtered;
  }

  String _nextId(String prefix) =>
      '$prefix-${DateTime.now().microsecondsSinceEpoch}-${_idSeq++}';

  Future<void> initialize() async {
    try {
      final supportDir = await getApplicationSupportDirectory();
      final dataDir = Directory(
        '${supportDir.path}${Platform.pathSeparator}orbit-flutter',
      );
      if (!dataDir.existsSync()) dataDir.createSync(recursive: true);
      _clipboardHistoryFile = File(
        '${dataDir.path}${Platform.pathSeparator}clipboard_history.json',
      );
      _loadClipboardHistorySync();
      _workspaceFile = File('${dataDir.path}${Platform.pathSeparator}workspaces.json');
      _workspaces = SavedWorkspace.load(_workspaceFile);

      bridge.onFrameDirty = _handleFrameDirty;
      _eventSub = bridge.events.listen(_handleCoreEvent);
      final boot = await bridge.initialize(dataDir.path);
      hostPlatform = boot.platform;
      hosts = boot.hosts;
      groups = boot.groups;
      knownHosts = boot.knownHosts;
      sshKeys = boot.sshKeys;
      snippets = boot.snippets;
      localShells = boot.localShells;
      terminalAdapters = boot.terminalAdapters;
      tunnels = boot.tunnels;
      _tunnelStatuses
        ..clear()
        ..addEntries(boot.tunnelStatuses.map((s) => MapEntry(s.tunnelId, s)));
      _recomputeActiveTunnelCount();
      preferences = boot.preferences;
      encryptionAvailable = boot.encryptionAvailable;
      encryptionBackend = boot.encryptionBackend;
      agentAvailable = boot.agentAvailable;
      legacyDbDetected = boot.legacyDbDetected;
      final fontLoad = _fontBundle?.loadTypography(
        preferences.panelTypography,
        preferences.terminalTypography,
      );
      await refreshSyncBootstrap();
      await fontLoad;
      unawaited(cleanupStaleSftpTempDirs());
      initialized = true;
      _syncVisibilities();
      initError = null;
    } catch (e) {
      initError = e.toString();
    }
    notifyListeners();
  }

  void showNotice(String text) {
    noticeMessage = text;
    _noticeTimer?.cancel();
    _noticeTimer = Timer(const Duration(milliseconds: 3200), () {
      noticeMessage = null;
      notifyListeners();
    });
    notifyListeners();
  }

  void setPage(OrbitPage next) {
    if (page == next) return;
    if (next == OrbitPage.handbook) selectedManual = null;
    if (next == OrbitPage.clipboard) {
      selectedClipboardEntryId = null;
      if (isDesktopPlatform) {
        unawaited(syncSystemClipboard(silent: true));
      }
    }
    if (page == OrbitPage.workspace &&
        next == OrbitPage.sftp &&
        sftpDrawerOpen &&
        _drawerTab != null) {
      activeSftpTabId = _drawerTab!.tabId;
    }
    page = next;
    if (next == OrbitPage.workspace &&
        sftpDrawerOpen &&
        (_waitingDrawerPane != null || _drawerTab == null)) {
      unawaited(_followDrawerPane(focusedPane));
    }
    _syncVisibilities();
    notifyListeners();
  }

  void selectManual(CommandManual? manual) {
    selectedManual = manual;
    notifyListeners();
  }

  void selectClipboardEntry(String? entryId) {
    if (selectedClipboardEntryId == entryId) return;
    selectedClipboardEntryId = entryId;
    notifyListeners();
  }

  Future<bool> copyText(
    String text, {
    ClipboardEntrySource source = ClipboardEntrySource.app,
    String? notice,
    bool recordHistory = true,
    bool preserveExistingSource = false,
    String? replaceTransientText,
  }) async {
    if (text.isEmpty) return false;
    _clipboardSyncTimer?.cancel();
    _clipboardSyncTimer = null;
    final writer = clipboardWriter ?? _defaultClipboardWriter;
    var wrote = false;
    const retryDelays = [
      Duration(milliseconds: 25),
      Duration(milliseconds: 50),
    ];
    for (var attempt = 0; attempt <= retryDelays.length; attempt++) {
      try {
        await writer(text);
        wrote = true;
        break;
      } catch (_) {
        if (attempt == retryDelays.length || _disposed) break;
        await Future<void>.delayed(retryDelays[attempt]);
      }
    }
    if (_disposed) return false;
    if (!wrote) {
      showNotice(strings.t('terminal.copyFailed'));
      return false;
    }
    _clipboardSyncTimer?.cancel();
    _clipboardSyncTimer = null;
    _lastSeenSystemClipboardText = text;
    if (recordHistory) {
      recordClipboardText(
        text,
        source: source,
        preserveExistingSource: preserveExistingSource,
        replaceTransientText: replaceTransientText,
      );
    }
    if (notice != null && notice.isNotEmpty) {
      showNotice(notice);
    }
    return true;
  }

  Future<bool> copyPendingOsc52(TerminalPaneState pane) async {
    final text = pane.pendingOsc52Text.value;
    if (text == null || text.isEmpty) return false;
    pane.pendingOsc52Text.value = null;
    return copyText(
      text,
      source: ClipboardEntrySource.terminal,
      notice: strings.copiedCharsNotice(text.length),
    );
  }

  void dismissPendingOsc52(TerminalPaneState pane) {
    if (pane.pendingOsc52Text.value != null) {
      pane.pendingOsc52Text.value = null;
    }
  }

  Future<void> copyHostSshCommand(HostModel host) async {
    String? password;
    if (host.auth == 'password' && host.hasPassword) {
      try {
        final raw = await bridge.invoke('getHostPassword', {'id': host.id});
        if (raw is String && raw.isNotEmpty) password = raw;
      } catch (_) {
        // Fall back to a plain ssh command if the stored secret cannot be read.
      }
    }
    final command = buildHostSshCommand(host, password: password);
    // Never persist a command that embeds the password into clipboard history.
    await copyText(
      command,
      notice: strings.t('hosts.sshCommandCopied'),
      recordHistory: password == null,
    );
  }

  Future<void> copyClipboardEntry(ClipboardEntryModel entry) async {
    await copyText(
      entry.text,
      source: entry.source,
      notice: strings.t('clipboard.copiedNotice'),
      preserveExistingSource: true,
    );
  }

  ClipboardEntryModel? recordClipboardText(
    String text, {
    ClipboardEntrySource source = ClipboardEntrySource.app,
    bool preserveExistingSource = false,
    DateTime? copiedAt,
    String? replaceTransientText,
  }) {
    if (_disposed ||
        text.trim().isEmpty ||
        text.length > maxClipboardEntryChars) {
      return null;
    }
    final now = copiedAt ?? DateTime.now();
    if (replaceTransientText != null &&
        replaceTransientText.isNotEmpty &&
        replaceTransientText != text) {
      final transientIdx = _clipboardHistory.indexWhere(
        (e) =>
            !e.pinned &&
            e.source == source &&
            e.text == replaceTransientText &&
            now.difference(e.copiedAt).abs() <= const Duration(seconds: 2),
      );
      if (transientIdx >= 0) {
        final removed = _clipboardHistory.removeAt(transientIdx);
        if (selectedClipboardEntryId == removed.id) {
          selectedClipboardEntryId = null;
        }
      }
    }
    final existingIdx = _clipboardHistory.indexWhere((e) => e.text == text);
    late final ClipboardEntryModel entry;
    if (existingIdx >= 0) {
      final prev = _clipboardHistory.removeAt(existingIdx);
      final nextSource =
          preserveExistingSource || source == ClipboardEntrySource.system
          ? prev.source
          : source;
      entry = prev.copyWith(copiedAt: now, source: nextSource);
    } else {
      entry = ClipboardEntryModel(
        id: _nextId('clip'),
        text: text,
        copiedAt: now,
        source: source,
      );
    }
    _insertClipboardEntrySorted(entry);
    _trimClipboardHistory();
    _scheduleClipboardHistorySave();
    notifyListeners();
    return entry;
  }

  void toggleClipboardPin(String entryId) {
    final idx = _clipboardHistory.indexWhere((e) => e.id == entryId);
    if (idx < 0) return;
    final removed = _clipboardHistory.removeAt(idx);
    final updated = removed.copyWith(pinned: !removed.pinned);
    _insertClipboardEntrySorted(updated);
    _scheduleClipboardHistorySave();
    notifyListeners();
  }

  void deleteClipboardEntry(String entryId) {
    final idx = _clipboardHistory.indexWhere((e) => e.id == entryId);
    if (idx < 0) return;
    final removed = _clipboardHistory.removeAt(idx);
    _lastSeenSystemClipboardText ??= removed.text;
    if (selectedClipboardEntryId == entryId) {
      selectedClipboardEntryId = null;
    }
    _scheduleClipboardHistorySave();
    notifyListeners();
  }

  void clearUnpinnedClipboardHistory() {
    final before = _clipboardHistory.length;
    if (before == 0) return;
    final selectedId = selectedClipboardEntryId;
    _clipboardHistory.removeWhere((e) => !e.pinned);
    if (_clipboardHistory.length == before) return;
    if (selectedId != null &&
        !_clipboardHistory.any((e) => e.id == selectedId)) {
      selectedClipboardEntryId = null;
    }
    _scheduleClipboardHistorySave();
    showNotice(strings.t('clipboard.clearedNotice'));
  }

  Future<bool> syncSystemClipboard({bool silent = true}) async {
    if (_disposed || _clipboardSyncing) return false;
    _clipboardSyncing = true;
    try {
      final reader = clipboardReader ?? _defaultClipboardReader;
      final text = await reader();
      if (_disposed) return false;
      if (text == null || text.trim().isEmpty) {
        if (!silent) showNotice(strings.t('clipboard.syncEmpty'));
        return false;
      }
      final changed = text != _lastSeenSystemClipboardText;
      final alreadyRecorded = _clipboardHistory.any((e) => e.text == text);
      _lastSeenSystemClipboardText = text;
      if (silent && !changed) {
        return false;
      }
      if (!silent && !changed && alreadyRecorded) {
        showNotice(strings.t('clipboard.syncUpToDate'));
        return false;
      }
      final recorded = recordClipboardText(
        text,
        source: ClipboardEntrySource.system,
        preserveExistingSource: true,
      );
      if (!silent && recorded != null) {
        showNotice(strings.t('clipboard.syncedNotice'));
      }
      return recorded != null;
    } finally {
      _clipboardSyncing = false;
    }
  }

  void scheduleDesktopClipboardSync() {
    if (_disposed || !isDesktopPlatform) return;
    _clipboardSyncTimer?.cancel();
    _clipboardSyncTimer = Timer(const Duration(milliseconds: 120), () {
      _clipboardSyncTimer = null;
      if (!_disposed) {
        unawaited(syncSystemClipboard(silent: true));
      }
    });
  }

  void _insertClipboardEntrySorted(ClipboardEntryModel entry) {
    if (entry.pinned) {
      var insertAt = 0;
      while (insertAt < _clipboardHistory.length &&
          _clipboardHistory[insertAt].pinned &&
          _clipboardHistory[insertAt].copiedAt.isAfter(entry.copiedAt)) {
        insertAt++;
      }
      _clipboardHistory.insert(insertAt, entry);
      return;
    }
    var insertAt = 0;
    while (insertAt < _clipboardHistory.length &&
        _clipboardHistory[insertAt].pinned) {
      insertAt++;
    }
    while (insertAt < _clipboardHistory.length &&
        _clipboardHistory[insertAt].copiedAt.isAfter(entry.copiedAt)) {
      insertAt++;
    }
    _clipboardHistory.insert(insertAt, entry);
  }

  void _trimClipboardHistory() {
    while (_clipboardHistory.length > maxClipboardHistoryEntries) {
      final idx = _clipboardHistory.lastIndexWhere((e) => !e.pinned);
      if (idx < 0) {
        _clipboardHistory.removeLast();
      } else {
        final removed = _clipboardHistory.removeAt(idx);
        if (selectedClipboardEntryId == removed.id) {
          selectedClipboardEntryId = null;
        }
      }
    }
  }

  void _loadClipboardHistorySync() {
    final file = _clipboardHistoryFile;
    if (file == null || !file.existsSync()) return;
    try {
      final raw = file.readAsStringSync();
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final loaded = <ClipboardEntryModel>[];
      final seenTexts = <String>{};
      for (final item in decoded) {
        if (item is! Map) continue;
        final map = Map<String, dynamic>.from(item);
        final entry = ClipboardEntryModel.fromJson(map);
        if (entry.id.isEmpty ||
            entry.text.trim().isEmpty ||
            entry.text.length > maxClipboardEntryChars) {
          continue;
        }
        if (seenTexts.add(entry.text)) {
          loaded.add(entry);
        }
      }
      _clipboardHistory.clear();
      for (final entry in loaded) {
        _insertClipboardEntrySorted(entry);
      }
      _trimClipboardHistory();
    } catch (_) {
      // Ignore corrupted local history cache and start fresh.
    }
  }

  void _scheduleClipboardHistorySave() {
    if (_clipboardHistoryFile == null || _disposed) return;
    _clipboardSaveTimer?.cancel();
    _clipboardSaveTimer = Timer(const Duration(milliseconds: 350), () {
      _clipboardSaveTimer = null;
      _writeClipboardHistorySync();
    });
  }

  /// Clipboard history can hold secrets copied out of a password manager, so
  /// the file is kept owner-readable only on POSIX systems.
  static void _restrictToOwnerSync(File file) {
    restrictFileToOwnerSync(file.path);
  }

  void _writeClipboardHistorySync() {
    final file = _clipboardHistoryFile;
    if (file == null) return;
    try {
      final parent = file.parent;
      if (!parent.existsSync()) parent.createSync(recursive: true);
      final payload = jsonEncode(
        _clipboardHistory.map((e) => e.toJson()).toList(growable: false),
      );
      final tmp = File('${file.path}.tmp');
      tmp.writeAsStringSync(payload, flush: true);
      _restrictToOwnerSync(tmp);
      try {
        tmp.renameSync(file.path);
      } catch (_) {
        if (file.existsSync()) file.deleteSync();
        tmp.renameSync(file.path);
      }
    } catch (_) {
      // Non-fatal persistence failure.
    }
  }

  void toggleSidebar() {
    sidebarOpen = !sidebarOpen;
    notifyListeners();
  }

  void setSidebarWidth(double width) {
    final clamped = width.clamp(minSidebarWidth, maxSidebarWidth);
    if ((clamped - sidebarWidth).abs() < 0.01) return;
    sidebarWidth = clamped;
    notifyListeners();
  }

  void resetSidebarWidth() => setSidebarWidth(defaultSidebarWidth);

  void setHostSearch(String value) {
    hostSearch = value;
    notifyListeners();
  }

  void setSelectedGroup(String group) {
    selectedGroup = group;
    notifyListeners();
  }

  void setWindowVisible(bool visible) {
    if (windowVisible == visible) return;
    windowVisible = visible;
    _syncVisibilities();
  }

  void _syncVisibilities() {
    if (_disposed) return;
    if (!_updatingCloudVisibility && windowVisible != _appliedWindowVisible) {
      unawaited(_applyCloudVisibility());
    }
    _visibilityUpdateRequested = true;
    if (!_updatingVisibilities) unawaited(_applyVisibilities());
  }

  // Cloud sync and terminal rendering have independent native state. A stalled
  // sync response must not delay a terminal redraw when the window restores.
  Future<void> _applyCloudVisibility() async {
    _updatingCloudVisibility = true;
    try {
      while (!_disposed && windowVisible != _appliedWindowVisible) {
        final visible = windowVisible;
        try {
          await bridge.invoke('syncSetBackgrounded', {
            'backgrounded': !visible,
          });
          _appliedWindowVisible = visible;
        } catch (_) {
          if (visible == windowVisible) return;
        }
      }
    } finally {
      _updatingCloudVisibility = false;
    }
  }

  // Rust dispatches FFI requests independently. Wait for each batch before
  // sending newer values so an older update cannot win after a rapid switch.
  Future<void> _applyVisibilities() async {
    _updatingVisibilities = true;
    try {
      while (_visibilityUpdateRequested && !_disposed) {
        _visibilityUpdateRequested = false;
        final visible = windowVisible;
        final updates = <Future<void>>[];
        for (final tab in tabs) {
          final tabVisible =
              visible &&
              page == OrbitPage.workspace &&
              activeTabId == tab.tabId;
          for (final pane in tab.panes) {
            final sessionId = pane.sessionId;
            if (pane._registeredSessionId != sessionId ||
                pane._appliedVisibility == tabVisible) {
              continue;
            }
            updates.add(
              bridge
                  .invoke('setTerminalVisibility', {
                    'sessionId': sessionId,
                    'visible': tabVisible,
                  })
                  .then<void>((_) {
                    if (pane.sessionId == sessionId) {
                      pane._appliedVisibility = tabVisible;
                    }
                  })
                  .catchError((_) {}),
            );
          }
        }
        if (updates.isNotEmpty) await Future.wait(updates);
      }
    } finally {
      _updatingVisibilities = false;
    }
  }

  void _handleFrameDirty(String sid, int gen) {
    final pane = _findPaneBySessionId(sid);
    if (pane != null && gen > pane.frameTick.value) {
      pane.frameTick.value = gen;
    }
  }

  void _handleCoreEvent(Map<String, dynamic> event) {
    final type = event['type'] as String?;
    switch (type) {
      case 'frameDirty':
        final sid = event['sessionId'] as String?;
        final gen = (event['generation'] as num?)?.toInt() ?? 0;
        if (sid != null) {
          _handleFrameDirty(sid, gen);
        }
        break;
      case 'terminalClipboard':
        final sid = event['sessionId'] as String?;
        final text = event['text'] as String?;
        final pane = sid == null ? null : _findPaneBySessionId(sid);
        if (pane != null && text != null && text.isNotEmpty) {
          if (preferences.terminalCopyMode == TerminalCopyMode.selectToCopy) {
            pane.pendingOsc52Text.value = null;
            unawaited(
              copyText(
                text,
                source: ClipboardEntrySource.terminal,
                notice: strings.copiedCharsNotice(text.length),
              ),
            );
          } else {
            // In manual copy mode, never overwrite the system clipboard
            // automatically; buffer the tmux/OSC 52 selection so the user can
            // explicitly copy it with Ctrl+Shift+C, Ctrl+Insert, right-click,
            // or the floating copy pill.
            pane.pendingOsc52Text.value = text;
          }
        }
        break;
      case 'terminalCwd':
        final sid = event['sessionId'] as String?;
        final cwd = event['cwd'] as String?;
        if (sid != null &&
            cwd != null &&
            cwd.trim().isNotEmpty &&
            sftpAutoFollowCwd &&
            sftpDrawerOpen &&
            activeSftpSshSessionId == sid &&
            activeSftpSessionId != null) {
          final normalized = cwd.trim();
          if (normalized != sftpPath && normalized != _lastAutoFollowedCwd) {
            _lastAutoFollowedCwd = normalized;
            unawaited(refreshSftp(path: normalized));
          }
        }
        break;
      case 'sessionState':
        final sid = event['sessionId'] as String?;
        final state = event['state'] as String? ?? 'error';
        final msg = event['message'] as String? ?? '';
        final reason = event['reason'] as String?;
        if (sid != null) {
          if (state == 'error' || state == 'exited') {
            final visibleChallenge = pendingTrust?.sessionId == sid;
            _removeTrust(sid);
            if (visibleChallenge) notifyListeners();
          }
          final pane = _findPaneBySessionId(sid);
          if (pane != null) {
            if (state == 'running' && pane._registeredSessionId != sid) break;
            pane.state = state;
            pane.statusMessage = msg;
            if (reason == 'auth-failed') {
              pendingPassword = PasswordPromptRequest(
                title: pane.title,
                subtitle: msg.isNotEmpty
                    ? msg
                    : formatUserHostPort(pane.username, pane.address, pane.port),
                hostId: pane.hostId,
                address: pane.address,
                port: pane.port,
                username: pane.username,
                retryPaneId: pane.paneId,
              );
            }
            notifyListeners();
          }
          final sftpTab = _findSftpTabBySshSessionId(sid);
          if (sftpTab != null) {
            if (reason == 'auth-failed' && sftpTab.ownsSshSession) {
              sftpTab.state = 'error';
              sftpTab.loading = false;
              sftpTab.statusMessage = '';
              sftpTab.error = msg.isNotEmpty ? msg : 'SSH 认证失败，请重新输入密码';
              pendingPassword = PasswordPromptRequest(
                title: 'SFTP · ${sftpTab.title}',
                subtitle: msg.isNotEmpty ? msg : sftpTab.subtitle,
                hostId: sftpTab.host?.id,
                address: sftpTab.address,
                port: sftpTab.port,
                username: sftpTab.username,
                sftpPageTab: true,
                retrySftpTabId: sftpTab.tabId,
                initialPath: sftpTab.initialPath,
              );
              notifyListeners();
            } else if (state == 'error' || state == 'exited') {
              ++sftpTab.connectSeq;
              ++sftpTab.listSeq;
              _releaseExternalEditWatchesFor(sftpTab.sftpSessionId);
              sftpTab.state = state;
              sftpTab.loading = false;
              sftpTab.statusMessage = '';
              if (msg.isNotEmpty) {
                sftpTab.error = msg;
              } else if (sftpTab.error == null ||
                  sftpTab.error!.trim().isEmpty) {
                sftpTab.error = state == 'exited'
                    ? 'SSH 连接已关闭，SFTP 会话中断'
                    : 'SFTP 连接失败';
              }
              notifyListeners();
            } else if (sftpTab.ownsSshSession &&
                sftpTab.isConnecting &&
                (state == 'connecting' ||
                    state == 'verifying' ||
                    state == 'authenticating')) {
              sftpTab.state = state;
              if (msg.isNotEmpty) sftpTab.statusMessage = msg;
              notifyListeners();
            }
          }
        }
        break;
      case 'hostTrust':
        final challenge = HostTrustChallengeModel.fromJson(event);
        _removeTrust(challenge.sessionId);
        _trustQueue.add(challenge);
        notifyListeners();
        break;
      case 'sftpProgress':
        final item = SftpTransferModel.fromJson(event);
        final previous = _transfers[item.transferId];
        if (previous == null) _transferOrder.add(item.transferId);
        if (previous?.status == 'running') {
          _runningSpeedBps -= previous!.speedBps;
        }
        if (item.status == 'running') _runningSpeedBps += item.speedBps;
        if (previous?.status == 'failed') _failedTransferCount--;
        if (item.status == 'failed') _failedTransferCount++;
        if (item.direction == 'download' &&
            item.status == 'completed' &&
            previous?.status != 'completed') {
          _completedDownloadRevision++;
        }
        _transfers[item.transferId] = item;
        if (item.status == 'running' && previous?.status != 'running') {
          transferQueueOpen = true;
        }
        if (item.isActive != (previous?.isActive ?? false)) {
          _activeTransferCount.value += item.isActive ? 1 : -1;
        }
        _scheduleTransferUpdate();

        if (item.isActive &&
            (previous == null || previous.sessionId != item.sessionId) &&
            _conflictQueue.any((p) => p.transferId == item.transferId)) {
          notifyListeners();
        }
        if (!item.isActive) {
          final waiter = _downloadWaiters.remove(item.transferId);
          if (waiter != null && !waiter.isCompleted) {
            waiter.complete(item);
          }
          final hadConflict = _conflictQueue.any(
            (c) => c.transferId == item.transferId,
          );
          if (hadConflict) {
            _conflictQueue.removeWhere((c) => c.transferId == item.transferId);
            notifyListeners();
          }
          if (item.direction == 'upload' &&
              (item.status == 'completed' || item.status == 'cancelled')) {
            unawaited(cleanupStagedUploadFile(item.localPath));
          }
        }

        if (item.status == 'completed' && item.direction == 'upload') {
          _scheduleUploadDirRefresh(item.sessionId, item.remotePath);
        }
        break;
      case 'sftpConflict':
        final prompt = SftpConflictPromptModel.fromJson(event);
        _conflictQueue.removeWhere((c) => c.promptId == prompt.promptId);
        _conflictQueue.add(prompt);
        notifyListeners();
        break;
      case 'tunnelStatus':
        final raw = event['status'];
        final status = TunnelStatusModel.fromJson(
          raw is Map<String, dynamic> ? raw : event,
        );
        final previous = _tunnelStatuses[status.tunnelId];
        if (_applyTunnelStatus(status)) {
          if (previous != null &&
              status.runId == previous.runId &&
              status.state == 'running' &&
              previous.isRunning &&
              status.boundPort == previous.boundPort) {
            // Traffic updates only rebuild this row and the traffic summary.
            final stats = _tunnelStats[status.tunnelId];
            if (stats != null) stats.value++;
            _tunnelTotals.value++;
            break;
          }
          _recomputeActiveTunnelCount();
          if (status.state == 'error' &&
              status.reason == 'auth-failed' &&
              !status.isMultiplexed) {
            final rule = tunnels
                .where((t) => t.id == status.tunnelId)
                .firstOrNull;
            final host = hostById(rule?.hostId ?? status.hostId);
            if (rule != null && host != null) {
              pendingPassword = PasswordPromptRequest(
                title: '隧道 · ${rule.name}',
                subtitle: (status.message?.isNotEmpty ?? false)
                    ? status.message!
                    : formatUserHostPort(host.username, host.address, host.port),
                hostId: host.id,
                address: host.address,
                port: host.port,
                username: host.username,
                tunnelId: rule.id,
              );
            }
          }
          notifyListeners();
        }
        break;
      case 'syncStatus':
        final rawStatus = event['status'] as Map<String, dynamic>?;
        if (rawStatus != null) {
          syncStatus = SyncStatusModel.fromJson(rawStatus);
          notifyListeners();
        }
        break;
      case 'syncDataChanged':
        unawaited(refreshInventory());
        unawaited(refreshKnownHosts());
        unawaited(refreshTunnels());
        break;
    }
  }

  final _panesBySession = <String, TerminalPaneState>{};

  TerminalPaneState? _findPaneBySessionId(String sessionId) {
    final cached = _panesBySession[sessionId];
    if (cached != null && cached.sessionId == sessionId) return cached;
    for (final tab in tabs) {
      for (final p in tab.panes) {
        if (p.sessionId == sessionId) return _panesBySession[sessionId] = p;
      }
    }
    return null;
  }

  TerminalPaneState? _findPaneById(String paneId) {
    for (final tab in tabs) {
      for (final p in tab.panes) {
        if (p.paneId == paneId) return p;
      }
    }
    return null;
  }

  SftpTabState? _findSftpTabById(String tabId) {
    for (final tab in sftpTabs) {
      if (tab.tabId == tabId) return tab;
    }
    return null;
  }

  SftpTabState? _findSftpTabBySshSessionId(String sshSessionId) {
    for (final tab in sftpTabs) {
      if (tab.sshSessionId == sshSessionId) return tab;
    }
    return null;
  }

  // ---- Host / Group / KnownHosts / Preferences CRUD ----

  Future<void> saveHost(Map<String, dynamic> input) async {
    await bridge.invoke('saveHost', input);
    await refreshInventory();
    showNotice('主机配置已保存');
  }

  Future<HostConnectivityTestResult> testHostConnectivity(
    Map<String, dynamic> input,
  ) async {
    final raw =
        await bridge.invoke('testHostConnectivity', input)
            as Map<String, dynamic>;
    final result = HostConnectivityTestResult.fromJson(raw);
    if (result.hostKeyStatus == 'trusted' &&
        input['trustFingerprint'] != null) {
      unawaited(refreshKnownHosts().catchError((_) {}));
    }
    return result;
  }

  Future<void> cancelHostConnectivityTest(String probeId) async {
    if (probeId.isEmpty) return;
    await bridge
        .invoke('cancelHostConnectivityTest', {'probeId': probeId})
        .catchError((_) {});
  }

  Future<void> deleteHost(String id) async {
    await bridge.invoke('deleteHost', {'id': id});
    await refreshInventory();
    await refreshTunnels();
    showNotice('主机已删除');
  }

  Future<void> saveGroup({
    String? id,
    required String name,
    required String color,
  }) async {
    String? prevName;
    if (id != null) {
      for (final g in groups) {
        if (g.id == id) {
          prevName = g.name;
          break;
        }
      }
    }
    await bridge.invoke('saveGroup', {'id': ?id, 'name': name, 'color': color});
    if (prevName != null && selectedGroup == prevName) {
      selectedGroup = name.trim();
    }
    await refreshInventory();
  }

  Future<void> deleteGroup(String id) async {
    String? deletedName;
    for (final g in groups) {
      if (g.id == id) {
        deletedName = g.name;
        break;
      }
    }
    await bridge.invoke('deleteGroup', {'id': id});
    if (deletedName != null && selectedGroup == deletedName) {
      selectedGroup = '';
    }
    await refreshInventory();
    await refreshTunnels();
  }

  Future<void> removeKnownHost(String hostKey) async {
    await bridge.invoke('removeKnownHost', {'hostKey': hostKey});
    await refreshKnownHosts();
    showNotice('已移除信任指纹：$hostKey');
  }

  Future<void> refreshInventory() async {
    final rawHosts =
        await bridge.invoke('listHosts', const {}) as List<dynamic>;
    final rawGroups =
        await bridge.invoke('listGroups', const {}) as List<dynamic>;
    hosts = rawHosts
        .map((e) => HostModel.fromJson(e as Map<String, dynamic>))
        .toList();
    groups = rawGroups
        .map((e) => HostGroupModel.fromJson(e as Map<String, dynamic>))
        .toList();
    notifyListeners();
  }

  Future<void> refreshKnownHosts() async {
    final raw =
        await bridge.invoke('listKnownHosts', const {}) as List<dynamic>;
    knownHosts = raw
        .map((e) => KnownHostModel.fromJson(e as Map<String, dynamic>))
        .toList();
    notifyListeners();
  }

  Future<void> updatePreferences(AppPreferencesModel next) {
    final previous = preferences;
    preferences = next;
    _alertEngine.cooldown = Duration(seconds: next.monitorAlertCooldownSecs);
    _alertEngine.pruneRules(next.monitorAlertRules);
    if (!next.monitorAlertsEnabled) _alertEngine.reset();
    syncMonitorAlertTimer();
    if (next.terminalCopyMode == TerminalCopyMode.selectToCopy) {
      for (final tab in tabs) {
        for (final p in tab.panes) {
          if (p.pendingOsc52Text.value != null) {
            p.pendingOsc52Text.value = null;
          }
        }
      }
    }
    if (!identical(previous.panelTypography, next.panelTypography) ||
        !identical(previous.terminalTypography, next.terminalTypography)) {
      unawaited(
        _fontBundle?.loadTypography(
          next.panelTypography,
          next.terminalTypography,
        ),
      );
    }
    _preferenceWrites = _preferenceWrites.then((_) async {
      try {
        await bridge.invoke('savePreferences', next.toJson());
      } catch (_) {
        if (!_disposed && identical(preferences, next)) {
          showNotice(strings.t('typography.saveFailed'));
        }
      }
    });
    notifyListeners();
    return _preferenceWrites;
  }

  Future<void> flushPreferences() async {
    if (_clipboardSaveTimer != null) {
      _clipboardSaveTimer?.cancel();
      _clipboardSaveTimer = null;
      _writeClipboardHistorySync();
    }
    await _preferenceWrites;
  }

  Future<void> importLegacyDb() async {
    final res =
        await bridge.invoke('importLegacyDb', const {}) as Map<String, dynamic>;
    await refreshInventory();
    showNotice(
      '已导入 ${res['importedHosts']} 台主机、${res['importedGroups']} 个分组（跳过 ${res['skippedHosts']} 台已存在）',
    );
  }

  Future<void> resolveHostTrust(
    HostTrustChallengeModel challenge,
    bool accept,
  ) async {
    if (!identical(challenge, pendingTrust)) return;
    _removeTrust(challenge.sessionId);
    notifyListeners();
    await bridge.invoke('resolveHostTrust', {
      'sessionId': challenge.sessionId,
      'accept': accept,
    });
    if (accept) {
      await refreshKnownHosts();
    }
  }

  Future<void> resolveSftpConflict(
    SftpConflictPromptModel prompt,
    String decision,
    bool applyAll,
  ) async {
    final idx = _conflictQueue.indexWhere((c) => c.promptId == prompt.promptId);
    if (idx < 0) return;
    _conflictQueue.removeAt(idx);

    final sessionId = _transfers[prompt.transferId]?.sessionId;
    final cascaded = <SftpConflictPromptModel>[];
    if (applyAll && prompt.batchId != null && prompt.batchId!.isNotEmpty) {
      _conflictQueue.removeWhere((other) {
        if ((decision != 'resume' || other.canResume) &&
            other.batchId == prompt.batchId &&
            _transfers[other.transferId]?.sessionId == sessionId) {
          cascaded.add(other);
          return true;
        }
        return false;
      });
    }
    notifyListeners();

    await bridge.invoke('sftpResolveConflict', {
      'promptId': prompt.promptId,
      'decision': decision,
      'applyAll': applyAll,
    });
    for (final other in cascaded) {
      unawaited(
        bridge
            .invoke('sftpResolveConflict', {
              'promptId': other.promptId,
              'decision': decision,
              'applyAll': true,
            })
            .catchError((_) {}),
      );
    }
  }

  void dismissPasswordPrompt() {
    pendingPassword = null;
    notifyListeners();
  }

  Future<void> submitPasswordPrompt(String password) async {
    final req = pendingPassword;
    if (req == null) return;
    pendingPassword = null;
    notifyListeners();

    if (req.tunnelId != null) {
      final rule = tunnels.where((t) => t.id == req.tunnelId).firstOrNull;
      if (rule != null) {
        await startTunnel(
          rule,
          sshSessionId: req.tunnelSshSessionId,
          passwordOverride: password,
        );
      }
      return;
    }
    if (req.retrySftpTabId != null) {
      await reconnectSftpTab(req.retrySftpTabId!, passwordOverride: password);
      return;
    }
    if (req.sftpPageTab) {
      if (req.hostId != null) {
        final host = hosts.where((h) => h.id == req.hostId).firstOrNull;
        if (host != null) {
          await openSftpHostTab(host, passwordOverride: password, initialPath: req.initialPath ?? '~');
        }
      } else if (req.address != null && req.username != null) {
        await openQuickSftpTab(
          username: req.username!,
          address: req.address!,
          port: req.port,
          password: password,
          initialPath: req.initialPath ?? '~',
        );
      }
      return;
    }
    if (req.standaloneSftp && req.hostId != null) {
      final host = hosts.firstWhere((h) => h.id == req.hostId);
      await openStandaloneSftp(host, passwordOverride: password);
      return;
    }
    if (req.retryPaneId != null) {
      final pane = _findPaneById(req.retryPaneId!);
      if (pane != null) {
        await reconnectPane(pane, passwordOverride: password);
      }
      return;
    }
    if (req.hostId != null) {
      final host = hosts.firstWhere((h) => h.id == req.hostId);
      await openHostTab(
        host,
        passwordOverride: password,
        adapter: req.adapter,
        splitInActiveTab: req.splitInActiveTab,
        splitAxis: req.splitAxis,
      );
    } else if (req.address != null && req.username != null) {
      await openQuickConnect(
        username: req.username!,
        address: req.address!,
        port: req.port,
        password: password,
      );
    }
  }

  // ---- SSH Tabs & Split Panes ----

  Future<void> openHostTab(
    HostModel host, {
    String? passwordOverride,
    TerminalAdapterProfileModel? adapter,
    bool splitInActiveTab = false,
    Axis splitAxis = Axis.horizontal,
  }) async {
    if (host.auth == 'password' &&
        !host.hasPassword &&
        passwordOverride == null) {
      pendingPassword = PasswordPromptRequest(
        title: host.name,
        subtitle: formatUserHostPort(host.username, host.address, host.port),
        hostId: host.id,
        address: host.address,
        port: host.port,
        username: host.username,
        adapter: adapter,
        splitInActiveTab: splitInActiveTab,
        splitAxis: splitAxis,
      );
      notifyListeners();
      return;
    }

    final paneId = _nextId('pane');
    final sessionId = _nextId('ssh');
    final pane = TerminalPaneState(
      paneId: paneId,
      sessionId: sessionId,
      hostId: host.id,
      title: host.name,
      address: host.address,
      port: host.port,
      username: host.username,
      adapterProfile: adapter,
      cols: _lastTerminalCols,
      rows: _lastTerminalRows,
    );

    final cur = activeTab;
    if (splitInActiveTab && cur != null && cur.canAddPane) {
      cur.splitAxis = splitAxis;
      cur.panes.add(pane);
      cur.focusedPaneId = pane.paneId;
    } else {
      final tab = WorkspaceTabState(
        tabId: _nextId('tab'),
        panes: [pane],
        focusedPaneId: pane.paneId,
      );
      tabs.add(tab);
      activeTabId = tab.tabId;
    }
    page = OrbitPage.workspace;
    _syncVisibilities();
    notifyListeners();

    await _connectPane(pane, passwordOverride: passwordOverride);
  }

  Future<void> openQuickConnect({
    required String username,
    required String address,
    int port = 22,
    String? password,
    TerminalAdapterProfileModel? adapter,
  }) async {
    final normalizedAddress = normalizeSshHost(address);
    final pane = TerminalPaneState(
      paneId: _nextId('pane'),
      sessionId: _nextId('ssh'),
      title: '$username@$normalizedAddress',
      address: normalizedAddress,
      port: port,
      username: username,
      adapterProfile: adapter,
      cols: _lastTerminalCols,
      rows: _lastTerminalRows,
    );
    final tab = WorkspaceTabState(
      tabId: _nextId('tab'),
      panes: [pane],
      focusedPaneId: pane.paneId,
    );
    tabs.add(tab);
    activeTabId = tab.tabId;
    page = OrbitPage.workspace;
    _syncVisibilities();
    notifyListeners();

    await _connectPane(pane, passwordOverride: password);
  }

  // ---- Local Terminal Environments ----

  Future<void> refreshLocalShells({bool showNoticeOnComplete = false}) async {
    if (localShellsLoading) return;
    localShellsLoading = true;
    notifyListeners();
    try {
      final raw = await bridge.invoke('listLocalShells', {'refresh': true});
      if (_disposed) return;
      if (raw is List) {
        localShells = raw
            .whereType<Map<String, dynamic>>()
            .map(LocalShellProfileModel.fromJson)
            .toList();
      }
      if (showNoticeOnComplete) {
        showNotice(
          localShells.isEmpty
              ? strings.t('local.empty')
              : '${strings.t('local.detectedCount')} ${localShells.length} 个本地终端环境',
        );
      }
    } catch (e) {
      if (showNoticeOnComplete && !_disposed) {
        showNotice('嗅探本地终端环境失败：$e');
      }
    } finally {
      if (!_disposed) {
        localShellsLoading = false;
        notifyListeners();
      }
    }
  }

  Future<void> refreshTerminalAdapters() async {
    try {
      final raw = await bridge.invoke('listTerminalAdapters', const {});
      if (_disposed || raw is! List) return;
      terminalAdapters = raw
          .whereType<Map<String, dynamic>>()
          .map(TerminalAdapterProfileModel.fromJson)
          .toList();
      notifyListeners();
    } catch (_) {
      // Optional integrations should not make the shell picker unavailable.
    }
  }

  Future<void> openDefaultLocalTerminal({
    bool splitInActiveTab = false,
    Axis splitAxis = Axis.horizontal,
    String? cwd,
  }) async {
    var profile = defaultLocalShell;
    if (profile == null) {
      await refreshLocalShells();
      profile = defaultLocalShell;
    }
    if (profile == null) {
      showNotice(strings.t('local.empty'));
      return;
    }
    await openLocalShellTab(
      profile,
      splitInActiveTab: splitInActiveTab,
      splitAxis: splitAxis,
      cwd: cwd,
    );
  }

  Future<void> openLocalShellTab(
    LocalShellProfileModel profile, {
    bool splitInActiveTab = false,
    Axis splitAxis = Axis.horizontal,
    String? cwd,
  }) async {
    final pane = TerminalPaneState(
      paneId: _nextId('pane'),
      sessionId: _nextId('local'),
      sessionKind: 'local',
      localProfile: profile,
      title: profile.name,
      address: profile.executable,
      port: 0,
      username: profile.badge,
      cols: _lastTerminalCols,
      rows: _lastTerminalRows,
    );

    final cur = activeTab;
    if (splitInActiveTab && cur != null && cur.canAddPane) {
      cur.splitAxis = splitAxis;
      cur.panes.add(pane);
      cur.focusedPaneId = pane.paneId;
    } else {
      final tab = WorkspaceTabState(
        tabId: _nextId('tab'),
        panes: [pane],
        focusedPaneId: pane.paneId,
      );
      tabs.add(tab);
      activeTabId = tab.tabId;
    }
    page = OrbitPage.workspace;
    _syncVisibilities();
    notifyListeners();

    await _connectLocalPane(pane, cwdOverride: cwd);
  }

  Future<void> openTerminalAdapterTab(
    TerminalAdapterProfileModel adapter, {
    bool splitInActiveTab = false,
    Axis splitAxis = Axis.horizontal,
    String? cwd,
    String? sessionName,
  }) async {
    if (!adapter.local) return;
    final pane = TerminalPaneState(
      paneId: _nextId('pane'),
      sessionId: _nextId(adapter.kind == 'multiplexer' ? 'tmux' : 'agent'),
      sessionKind: 'local',
      adapterProfile: adapter,
      title: adapter.name,
      address: adapter.command,
      port: 0,
      username: adapter.badge,
      cols: _lastTerminalCols,
      rows: _lastTerminalRows,
    );
    final cur = activeTab;
    if (splitInActiveTab && cur != null && cur.canAddPane) {
      cur.splitAxis = splitAxis;
      cur.panes.add(pane);
      cur.focusedPaneId = pane.paneId;
    } else {
      final tab = WorkspaceTabState(
        tabId: _nextId('tab'),
        panes: [pane],
        focusedPaneId: pane.paneId,
      );
      tabs.add(tab);
      activeTabId = tab.tabId;
    }
    page = OrbitPage.workspace;
    _syncVisibilities();
    notifyListeners();
    await _connectLocalPane(
      pane,
      cwdOverride: cwd,
      adapterSession: sessionName,
    );
  }

  Future<void> _connectLocalPane(
    TerminalPaneState pane, {
    String? cwdOverride,
    String? adapterSession,
  }) async {
    final attemptSid = pane.sessionId;
    final initialSize = (pane.cols, pane.rows);
    final profile = pane.localProfile;
    pane.adapterSession ??= adapterSession;
    pane._inputTail = Future.value();
    pane._pendingInputBytes = 0;
    pane.state = 'connecting';
    pane.pendingOsc52Text.value = null;
    pane.mouseReportActive.value = false;
    if (pane == focusedPane) unawaited(_followDrawerPane(pane));
    pane.statusMessage = '正在启动 ${pane.title}...';
    notifyListeners();
    try {
      await bridge.invoke('openLocalSession', {
        'sessionId': attemptSid,
        if (profile != null && profile.id.isNotEmpty) 'profileId': profile.id,
        if (profile == null || profile.id.isEmpty) 'executable': pane.address,
        if (pane.adapterProfile != null) 'adapterId': pane.adapterProfile!.id,
        'adapterSession': ?pane.adapterSession,
        if (cwdOverride != null && cwdOverride.isNotEmpty) 'cwd': cwdOverride,
        'title': pane.title,
        'cols': initialSize.$1,
        'rows': initialSize.$2,
      });
      if (_disposed ||
          _findPaneById(pane.paneId) == null ||
          pane.sessionId != attemptSid) {
        return;
      }
      pane._registeredSessionId = attemptSid;
      pane._appliedSize = initialSize;
      if (pane.state != 'exited' && pane.state != 'error') {
        pane.state = 'running';
        pane.statusMessage = '';
        final attach = pane.tmuxDestination?.attachCommand;
        if (attach != null && pane.adapterProfile == null) {
          final command = '$attach\r';
          unawaited(_enqueueTerminalInput(
            attemptSid,
            utf8.encode(command),
            originalText: command,
            clearSelection: false,
            scrollToBottom: true,
          ));
        }
      }
      unawaited(_syncPaneSize(pane));
      notifyListeners();
      pane._appliedVisibility = null;
      _syncVisibilities();
    } catch (e) {
      if (_disposed ||
          _findPaneById(pane.paneId) == null ||
          pane.sessionId != attemptSid) {
        return;
      }
      pane.state = 'error';
      pane.statusMessage = e.toString().replaceFirst('Exception: ', '');
      notifyListeners();
    }
  }

  Future<void> _connectPane(
    TerminalPaneState pane, {
    String? passwordOverride,
  }) async {
    if (pane.isLocal) {
      await _connectLocalPane(pane);
      return;
    }
    final host = hosts.where((h) => h.id == pane.hostId).firstOrNull;
    if (passwordOverride == null &&
        (pane.promptOnRestore || (host != null && host.auth == 'password' && !host.hasPassword))) {
      pane.state = 'error';
      pane.statusMessage = strings.t('workspace.password');
      pendingPassword = PasswordPromptRequest(
        title: pane.title, subtitle: formatUserHostPort(pane.username, pane.address, pane.port),
        hostId: pane.hostId, retryPaneId: pane.paneId,
      );
      notifyListeners();
      return;
    }
    final attemptSid = pane.sessionId;
    final initialSize = (pane.cols, pane.rows);
    pane._inputTail = Future.value();
    pane._pendingInputBytes = 0;
    pane.state = 'connecting';
    pane.pendingOsc52Text.value = null;
    pane.mouseReportActive.value = false;
    if (pane == focusedPane) unawaited(_followDrawerPane(pane));
    pane.statusMessage = '正在连接 ${formatHostPort(pane.address, pane.port)}...';
    if (pane.hostId == null && passwordOverride?.isNotEmpty == true) {
      pane.promptOnRestore = true;
    }
    notifyListeners();
    try {
      await bridge.invoke('openSshSession', {
        'sessionId': attemptSid,
        'hostId': ?pane.hostId,
        if (pane.hostId == null) 'address': pane.address,
        if (pane.hostId == null) 'port': pane.port,
        if (pane.hostId == null) 'username': pane.username,
        'password': ?passwordOverride,
        'mode': 'shell',
        if (pane.adapterProfile != null)
          'terminalAdapter': pane.adapterProfile!.id,
        if (pane.adapterProfile != null) 'adapterSession': pane.adapterSession ?? pane.sessionId,
        'startupCommand': ?pane.tmuxDestination?.attachCommand,
        'cols': initialSize.$1,
        'rows': initialSize.$2,
      });
      if (_disposed ||
          _findPaneById(pane.paneId) == null ||
          pane.sessionId != attemptSid) {
        return;
      }
      pane._registeredSessionId = attemptSid;
      pane._appliedSize = initialSize;
      if (pane.state != 'exited' && pane.state != 'error') {
        pane.state = 'running';
        pane.statusMessage = '';
      }
      if (_waitingDrawerPane == pane && pane.state == 'running') {
        unawaited(_followDrawerPane(pane));
      }
      if (pane.state == 'running' && pane.restoredSftpPath != null) {
        final tab = _terminalSftpTab(attemptSid, pane.title, pane);
        unawaited(_attachSftpChannelToTab(tab, ++tab.connectSeq));
      }
      unawaited(_syncPaneSize(pane));
      notifyListeners();
      pane._appliedVisibility = null;
      _syncVisibilities();
      _syncMonitorTimer();
      await refreshInventory();
    } catch (e) {
      if (_disposed ||
          _findPaneById(pane.paneId) == null ||
          pane.sessionId != attemptSid) {
        return;
      }
      pane.state = 'error';
      pane.statusMessage = e.toString().replaceFirst('Exception: ', '');
      notifyListeners();
    }
  }

  Future<void> openRemoteTerminalAdapterTab(
    HostModel host,
    TerminalAdapterProfileModel adapter, {
    String? passwordOverride,
    bool splitInActiveTab = false,
    Axis splitAxis = Axis.horizontal,
  }) => openHostTab(
    host,
    passwordOverride: passwordOverride,
    adapter: adapter,
    splitInActiveTab: splitInActiveTab,
    splitAxis: splitAxis,
  );

  Future<void> reconnectPane(
    TerminalPaneState pane, {
    String? passwordOverride,
  }) async {
    final oldSid = pane.sessionId;
    _removeTrust(oldSid);
    _endTerminalSftp(oldSid);
    unawaited(
      bridge.invoke('closeSession', {'sessionId': oldSid}).catchError((_) {}),
    );
    pane.searchOpen = false;
    pane.searchPattern = '';
    pane.searchStep = 0;
    pane.searchTotal = 0;
    pane.searchActiveIndex = -1;
    _panesBySession.remove(oldSid);
    pane.sessionId = _nextId(pane.isLocal ? 'local' : 'ssh');
    pane.frameTick.value = 0;
    await _connectPane(pane, passwordOverride: passwordOverride);
  }

  void activateTab(String tabId, {String? paneId}) {
    if (paneId != null) {
      final tab = _tabById(tabId);
      if (tab != null &&
          tab.focusedPaneId != paneId &&
          tab.panes.any((pane) => pane.paneId == paneId)) {
        if (tabId == activeTabId && page == OrbitPage.workspace) {
          focusPane(tab, paneId);
          return;
        }
        tab.focusedPaneId = paneId;
      }
    }
    restoreTabSelection(tabId, OrbitPage.workspace);
  }

  void restoreTabSelection(String? tabId, OrbitPage nextPage) {
    final nextTabId = tabId == null || _tabById(tabId) != null
        ? tabId
        : activeTabId;
    if (activeTabId == nextTabId && page == nextPage) return;
    activeTabId = nextTabId;
    page = nextPage;
    unawaited(_followDrawerPane(focusedPane));
    _syncVisibilities();
    notifyListeners();
  }

  void reorderTab(String tabId, {String? targetTabId, bool after = false}) {
    if (tabId == targetTabId) return;
    final from = tabs.indexWhere((tab) => tab.tabId == tabId);
    final target = targetTabId == null
        ? tabs.length
        : tabs.indexWhere((tab) => tab.tabId == targetTabId);
    if (from < 0 || target < 0) return;
    var to = target + (targetTabId != null && after ? 1 : 0);
    if (from < to) to--;
    if (from == to) return;
    final moved = tabs.removeAt(from);
    tabs.insert(to, moved);
    notifyListeners();
  }

  bool canMoveTerminalToSplit(
    TerminalDragData data,
    String targetTabId,
    WorkspaceSplitSide side, {
    String? targetPaneId,
  }) => _splitMove(data, targetTabId, side, targetPaneId) != null;

  _SplitMove? _splitMove(
    TerminalDragData data,
    String targetTabId,
    WorkspaceSplitSide side,
    String? targetPaneId,
  ) {
    final source = _tabById(data.tabId);
    final target = _tabById(targetTabId);
    if (source == null || target == null || target.panes.isEmpty) return null;
    if (targetPaneId != null &&
        !target.panes.any((p) => p.paneId == targetPaneId)) {
      return null;
    }
    final pane = data.paneId == null
        ? (source.panes.length == 1 ? source.panes.single : null)
        : source.panes.where((p) => p.paneId == data.paneId).firstOrNull;
    if (pane == null) return null;

    if (source != target) {
      if (!target.canAddPane) return null;
    } else {
      if (source.canAddPane) return null;
      if (source.splitAxis == side.axis) {
        final wouldSwap = (source.panes.first == pane) != side.before;
        if (!wouldSwap || targetPaneId == null || targetPaneId == pane.paneId) {
          return null;
        }
      }
    }
    return (source: source, target: target, pane: pane);
  }

  bool moveTerminalToSplit(
    TerminalDragData data,
    String targetTabId,
    WorkspaceSplitSide side, {
    String? targetPaneId,
  }) {
    final move = _splitMove(data, targetTabId, side, targetPaneId);
    if (move == null) return false;
    final (:source, :target, :pane) = move;
    final ratio = source == target && target.splitAxis == side.axis
        ? 1 - target.splitRatio
        : 0.5;
    if (source == target) {
      source.panes.remove(pane);
    } else {
      _takePane(source, pane);
    }
    target.panes.insert(side.before ? 0 : target.panes.length, pane);
    target.splitAxis = side.axis;
    target.splitRatio = ratio;
    _showMovedPane(target, pane);
    return true;
  }

  bool canDetachPane(TerminalDragData data) => _detachablePane(data) != null;

  (WorkspaceTabState, TerminalPaneState)? _detachablePane(
    TerminalDragData data,
  ) {
    final tab = _tabById(data.tabId);
    if (tab == null || tab.canAddPane || data.paneId == null) return null;
    final pane = tab.panes.where((p) => p.paneId == data.paneId).firstOrNull;
    return pane == null ? null : (tab, pane);
  }

  bool detachPaneToTab(TerminalDragData data) {
    final detached = _detachablePane(data);
    if (detached == null) return false;
    final (source, pane) = detached;
    final tab = WorkspaceTabState(
      tabId: _nextId('tab'),
      panes: [pane],
      focusedPaneId: pane.paneId,
    );
    _takePane(source, pane);
    tabs.insert(tabs.indexOf(source) + 1, tab);
    _showMovedPane(tab, pane);
    return true;
  }

  void _takePane(WorkspaceTabState tab, TerminalPaneState pane) {
    tab.panes.remove(pane);
    if (tab.panes.isEmpty) {
      tabs.remove(tab);
      return;
    }
    tab.splitRatio = 0.5;
    if (tab.focusedPaneId == pane.paneId) {
      tab.focusedPaneId = tab.panes.first.paneId;
    }
  }

  void _showMovedPane(WorkspaceTabState tab, TerminalPaneState pane) {
    tab.focusedPaneId = pane.paneId;
    activeTabId = tab.tabId;
    page = OrbitPage.workspace;
    unawaited(_followDrawerPane(pane));
    _syncVisibilities();
    notifyListeners();
  }

  void cycleTab() {
    if (tabs.length < 2) return;
    final idx = tabs.indexWhere((t) => t.tabId == activeTabId);
    final next = tabs[(idx + 1) % tabs.length];
    activateTab(next.tabId);
  }

  void cyclePreviousTab() {
    if (tabs.length < 2) return;
    final idx = tabs.indexWhere((t) => t.tabId == activeTabId);
    final prev = tabs[(idx - 1 + tabs.length) % tabs.length];
    activateTab(prev.tabId);
  }

  void focusPane(WorkspaceTabState tab, String paneId) {
    if (tab.focusedPaneId == paneId) return;
    tab.focusedPaneId = paneId;
    if (tab == activeTab) unawaited(_followDrawerPane(tab.focusedPane));
    notifyListeners();
  }

  void updateSplitRatio(WorkspaceTabState tab, double ratio) {
    tab.splitRatio = ratio.clamp(0.22, 0.78);
    notifyListeners();
  }

  Future<void> splitCurrentPane(Axis axis) async {
    final cur = activeTab;
    if (cur == null || !cur.canAddPane) return;
    final src = cur.focusedPane;
    if (src.isLocal && src.localProfile != null) {
      await openLocalShellTab(
        src.localProfile!,
        splitInActiveTab: true,
        splitAxis: axis,
      );
      return;
    }
    if (src.hostId != null) {
      final host = hosts.where((h) => h.id == src.hostId).firstOrNull;
      if (host != null) {
        await openHostTab(host, splitInActiveTab: true, splitAxis: axis);
        return;
      }
    }
    showNotice('请从左侧主机栏选择已保存主机或本地终端进行分屏');
  }

  void _setDrawerTab(SftpTabState? next) {
    if (!identical(_drawerTab, next)) {
      _drawerTab = next;
      sftpFilter = '';
    }
  }

  bool _endTerminalSftp(String sshSessionId) {
    final clearedDrawer = activeSftpSshSessionId == sshSessionId;
    if (clearedDrawer) {
      _setDrawerTab(null);
      _waitingDrawerPane = null;
    }
    final tab = _findSftpTabBySshSessionId(sshSessionId);
    if (tab == null || tab.ownsSshSession) return clearedDrawer;
    ++tab.connectSeq;
    ++tab.listSeq;
    _releaseExternalEditWatchesFor(tab.sftpSessionId);
    tab.state = 'exited';
    tab.sftpSessionId = null;
    tab.loading = false;
    tab.error = '关联的终端会话已关闭';
    return clearedDrawer;
  }

  Future<void> closePane(WorkspaceTabState tab, TerminalPaneState pane) async {
    final previousFocus = focusedPane;
    final sid = pane.sessionId;
    _clearSelectionQueueState(sid);
    tab.panes.removeWhere((p) => p.paneId == pane.paneId);
    _passwordQueue.removeWhere((r) => r.retryPaneId == pane.paneId);
    _panesBySession.remove(pane.sessionId);
    pane.dispose();
    _removeTrust(sid);
    final drawerCleared = _endTerminalSftp(sid);
    if (tab.panes.isEmpty) {
      tabs.removeWhere((t) => t.tabId == tab.tabId);
      if (activeTabId == tab.tabId) {
        activeTabId = tabs.isNotEmpty ? tabs.last.tabId : null;
      }
    } else {
      tab.focusedPaneId = tab.panes.first.paneId;
    }
    if (focusedPane != previousFocus || drawerCleared) {
      unawaited(_followDrawerPane(focusedPane));
    }
    _forgetMonitorAlertsFor(pane.hostId);
    _syncVisibilities();
    notifyListeners();
    await bridge.invoke('closeSession', {'sessionId': sid}).catchError((_) {});
  }

  /// Clears cached alert state once the host has no live session left, so a
  /// disconnected server cannot keep a stale breach highlighted.
  void _forgetMonitorAlertsFor(String? hostId) {
    if (hostId == null || hostId.isEmpty) return;
    final stillConnected = allRunningPanes.any(
      (p) => !p.isLocal && p.hostId == hostId,
    );
    if (stillConnected) return;
    _alertEngine.forgetHost(hostId);
  }

  Future<void> closeTab(String tabId) async {
    final idx = tabs.indexWhere((t) => t.tabId == tabId);
    if (idx < 0) return;
    final previousFocus = focusedPane;
    final tab = tabs.removeAt(idx);
    if (activeTabId == tabId) {
      activeTabId = tabs.isNotEmpty
          ? tabs[(idx - 1).clamp(0, tabs.length - 1)].tabId
          : null;
    }
    final sessionIds = tab.panes.map((p) => p.sessionId).toList();
    var drawerCleared = false;
    for (final p in tab.panes) {
      _passwordQueue.removeWhere((r) => r.retryPaneId == p.paneId);
      _clearSelectionQueueState(p.sessionId);
      _panesBySession.remove(p.sessionId);
      p.dispose();
      _removeTrust(p.sessionId);
      drawerCleared = _endTerminalSftp(p.sessionId) || drawerCleared;
    }
    if (focusedPane != previousFocus || drawerCleared) {
      unawaited(_followDrawerPane(focusedPane));
    }
    for (final p in tab.panes) {
      _forgetMonitorAlertsFor(p.hostId);
    }
    _syncVisibilities();
    notifyListeners();
    for (final sid in sessionIds) {
      await bridge
          .invoke('closeSession', {'sessionId': sid})
          .catchError((_) {});
    }
  }

  Future<void> sendInput(
    String sessionId,
    String data, {
    bool clearSelection = false,
    bool scrollToBottom = true,
  }) {
    if (data.isEmpty) return Future.value();
    final encoded = utf8.encode(data);
    final original = bridge.supportsBinaryInput ? null : data;

    if (sftpAutoFollowCwd &&
        sftpDrawerOpen &&
        activeSftpSshSessionId == sessionId &&
        (data.contains('\r') || data.contains('\n'))) {
      _cwdFollowTimer?.cancel();
      _cwdFollowTimer = Timer(const Duration(milliseconds: 450), () {
        if (_disposed || !sftpAutoFollowCwd || !sftpDrawerOpen) return;
        if (activeSftpSshSessionId != sessionId) return;
        unawaited(_pollTerminalCwdForSftp(sessionId));
      });
    }

    if (broadcastEnabled && broadcastSessionIds.contains(sessionId)) {
      final targets = broadcastSessionIds
          .where((id) => _findPaneBySessionId(id)?.state == 'running')
          .toList();
      if (targets.isNotEmpty) {
        return Future.wait([
          for (final targetId in targets)
            _enqueueTerminalInput(
              targetId,
              encoded,
              originalText: original,
              clearSelection: clearSelection,
              scrollToBottom: scrollToBottom,
            ),
        ]).then((_) {});
      }
    }

    return _enqueueTerminalInput(
      sessionId,
      encoded,
      originalText: original,
      clearSelection: clearSelection,
      scrollToBottom: scrollToBottom,
    );
  }

  Future<void> sendInputBytes(String sessionId, List<int> data) {
    if (data.isEmpty ||
        (data is! Uint8List && data.any((byte) => byte < 0 || byte > 255))) {
      return Future.value();
    }
    final bytes = Uint8List.fromList(data);
    if (broadcastEnabled && broadcastSessionIds.contains(sessionId)) {
      final targets = broadcastSessionIds
          .where((id) => _findPaneBySessionId(id)?.state == 'running')
          .toList();
      if (targets.isNotEmpty) {
        return Future.wait([
          for (final targetId in targets)
            _enqueueTerminalInput(targetId, bytes, scrollToBottom: false),
        ]).then((_) {});
      }
    }
    return _enqueueTerminalInput(sessionId, bytes, scrollToBottom: false);
  }

  Future<void> _enqueueTerminalInput(
    String sessionId,
    Uint8List bytes, {
    String? originalText,
    bool clearSelection = false,
    required bool scrollToBottom,
  }) {
    final byteCount = bytes.length;
    final pane = _findPaneBySessionId(sessionId);
    if (pane == null ||
        pane.state != 'running' ||
        pane._registeredSessionId != sessionId) {
      return Future.value();
    }
    if (pane._pendingInputBytes + byteCount > 2 * 1024 * 1024) {
      showNotice('输入队列已满，本次输入未发送');
      return Future.value();
    }
    pane._pendingInputBytes += byteCount;
    final pendingSelection = clearSelection ? _selectionChains[sessionId] : null;
    if (clearSelection) {
      _bumpSelectionEpoch(sessionId);
    }
    return pane._inputTail = pane._inputTail.then((_) async {
      try {
        if (pendingSelection != null) {
          await pendingSelection.catchError((_) {});
        }
        if (_disposed ||
            _findPaneBySessionId(sessionId) != pane ||
            pane.state != 'running') {
          return;
        }
        await bridge.sendTerminalBytes(
          sessionId,
          bytes,
          originalText: originalText,
          clearSelection: clearSelection,
          scrollToBottom: scrollToBottom,
        );
      } catch (error) {
        if (!_disposed &&
            _findPaneBySessionId(sessionId) == pane &&
            pane.state == 'running') {
          pane.state = 'error';
          pane.statusMessage = '终端输入未完整写入：$error';
          notifyListeners();
        }
      } finally {
        if (pane.sessionId == sessionId) pane._pendingInputBytes -= byteCount;
      }
    });
  }

  Future<void> resizePane(TerminalPaneState pane, int cols, int rows) async {
    if (cols < 2 || rows < 1) return;
    if (cols >= 20 && rows >= 5) {
      _lastTerminalCols = cols;
      _lastTerminalRows = rows;
    }
    if (pane.cols == cols && pane.rows == rows) return;
    pane.cols = cols;
    pane.rows = rows;
    await _syncPaneSize(pane);
  }

  Future<void> _syncPaneSize(TerminalPaneState pane) async {
    final sid = pane.sessionId;
    if (pane._registeredSessionId != sid || pane._resizingSessionId == sid) {
      return;
    }
    pane._resizingSessionId = sid;
    try {
      while (!_disposed && _findPaneBySessionId(sid) == pane) {
        final size = (pane.cols, pane.rows);
        if (size == pane._appliedSize) break;
        await bridge.invoke('resizeTerminal', {
          'sessionId': sid,
          'cols': size.$1,
          'rows': size.$2,
        });
        if (pane.sessionId != sid) break;
        pane._appliedSize = size;
      }
    } catch (_) {
      // A closing shell can release its channel before the last layout update.
    } finally {
      if (pane._resizingSessionId == sid) pane._resizingSessionId = null;
    }
  }

  Future<void> scrollTerminal(String sessionId, int deltaLines) async {
    await bridge
        .invoke('scrollTerminal', {
          'sessionId': sessionId,
          'deltaLines': deltaLines,
        })
        .catchError((_) {});
  }

  Future<void> scrollTerminalToBottom(String sessionId) async {
    await bridge
        .invoke('scrollTerminal', {'sessionId': sessionId, 'toBottom': true})
        .catchError((_) {});
  }

  Future<void> clearTerminal(String sessionId) async {
    await bridge
        .invoke('clearTerminal', {'sessionId': sessionId})
        .catchError((_) {});
  }

  Future<void> resetTerminal(String sessionId) async {
    await bridge
        .invoke('resetTerminal', {'sessionId': sessionId})
        .catchError((_) {});
  }

  void _clearSelectionQueueState(String sessionId) {
    _selectionChains.remove(sessionId);
    _selectionDragEpoch.remove(sessionId);
    _pendingDragSelectionOps.remove(sessionId);
    _activeDragDrainEpoch.remove(sessionId);
  }

  int _bumpSelectionEpoch(String sessionId) {
    final next = (_selectionDragEpoch[sessionId] ?? 0) + 1;
    _selectionDragEpoch[sessionId] = next;
    _pendingDragSelectionOps.remove(sessionId);
    return next;
  }

  Future<T> _enqueueSelectionOp<T>(
    String sessionId,
    Future<T> Function() action,
  ) {
    final prev = _selectionChains[sessionId] ?? Future<void>.value();
    final next = prev.catchError((_) {}).then((_) => action());
    final tail = next.then<void>((_) {}, onError: (_) {});
    _selectionChains[sessionId] = tail;
    unawaited(
      tail.whenComplete(() {
        if (identical(_selectionChains[sessionId], tail)) {
          _selectionChains.remove(sessionId);
        }
      }),
    );
    return next;
  }

  Future<void> _enqueueCoalescedSelectionOp(
    String sessionId,
    Future<void> Function() action,
  ) {
    final epoch = _selectionDragEpoch[sessionId] ?? 0;
    _pendingDragSelectionOps[sessionId] = (epoch, action);
    if (_activeDragDrainEpoch[sessionId] == epoch) {
      return _selectionChains[sessionId] ?? Future<void>.value();
    }
    _activeDragDrainEpoch[sessionId] = epoch;
    return _enqueueSelectionOp<void>(sessionId, () async {
      try {
        while (true) {
          final pending = _pendingDragSelectionOps[sessionId];
          if (pending == null || pending.$1 != epoch) break;
          _pendingDragSelectionOps.remove(sessionId);
          await pending.$2().catchError((_) {});
        }
      } finally {
        if (_activeDragDrainEpoch[sessionId] == epoch) {
          _activeDragDrainEpoch.remove(sessionId);
        }
      }
    });
  }

  Future<void> selectAllTerminal(String sessionId) {
    _bumpSelectionEpoch(sessionId);
    return _enqueueSelectionOp<void>(sessionId, () async {
      await bridge
          .invoke('selectAllTerminal', {'sessionId': sessionId})
          .catchError((_) {});
    });
  }

  Future<bool> selectTerminalWord(String sessionId, int row, int col) {
    _bumpSelectionEpoch(sessionId);
    return _enqueueSelectionOp<bool>(sessionId, () async {
      try {
        final raw = await bridge.invoke('selectTerminalWord', {
          'sessionId': sessionId,
          'row': row,
          'col': col,
        });
        if (raw is Map && raw['selected'] == false) return false;
        return true;
      } catch (_) {
        return false;
      }
    });
  }

  Future<void> selectTerminalLine(String sessionId, int row) {
    _bumpSelectionEpoch(sessionId);
    return _enqueueSelectionOp<void>(sessionId, () async {
      await bridge
          .invoke('selectTerminalLine', {'sessionId': sessionId, 'row': row})
          .catchError((_) {});
    });
  }

  Future<void> setSelection(
    String sessionId,
    int startRow,
    int startCol,
    int endRow,
    int endCol,
  ) {
    return _enqueueCoalescedSelectionOp(sessionId, () async {
      await bridge.invoke('setTerminalSelection', {
        'sessionId': sessionId,
        'startRow': startRow,
        'startCol': startCol,
        'endRow': endRow,
        'endCol': endCol,
      });
    });
  }

  Future<bool> extendSelection(
    String sessionId,
    int row,
    int col, {
    bool coalesce = true,
  }) {
    if (coalesce) {
      return _enqueueCoalescedSelectionOp(sessionId, () async {
        await bridge.invoke('extendTerminalSelection', {
          'sessionId': sessionId,
          'row': row,
          'col': col,
        });
      }).then((_) => true);
    }
    _bumpSelectionEpoch(sessionId);
    return _enqueueSelectionOp<bool>(sessionId, () async {
      try {
        final raw = await bridge.invoke('extendTerminalSelection', {
          'sessionId': sessionId,
          'row': row,
          'col': col,
        });
        if (raw is Map && raw['selected'] == false) return false;
        return true;
      } catch (_) {
        return false;
      }
    });
  }

  Future<void> clearSelection(String sessionId) {
    _bumpSelectionEpoch(sessionId);
    return _enqueueSelectionOp<void>(sessionId, () async {
      await bridge
          .invoke('clearTerminalSelection', {'sessionId': sessionId})
          .catchError((_) {});
    });
  }

  Future<String> extractSelection(String sessionId) {
    final pane = _findPaneBySessionId(sessionId);
    if (pane != null &&
        pane.state != 'running' &&
        pane.state != 'exited' &&
        pane.state != 'error') {
      return Future.value('');
    }
    _bumpSelectionEpoch(sessionId);
    return _enqueueSelectionOp<String>(sessionId, () async {
      try {
        final raw =
            await bridge.invoke('extractSelection', {'sessionId': sessionId})
                as Map<String, dynamic>;
        return raw['text'] as String? ?? '';
      } catch (_) {
        return '';
      }
    });
  }

  Future<TerminalLinkMatch?> getTerminalLinkAt(
    String sessionId,
    int row,
    int col,
  ) async {
    try {
      final raw = await bridge.invoke('getTerminalLinkAt', {
        'sessionId': sessionId,
        'row': row,
        'col': col,
      });
      if (raw is! Map<String, dynamic>) return null;
      final link = raw['link'];
      if (link is! Map<String, dynamic>) return null;
      final url = sanitizeExternalUrl(link['url'] as String? ?? '');
      if (url == null) return null;
      final rawSpans = link['spans'] as List<dynamic>? ?? const [];
      final spans = <TerminalLinkSpan>[
        for (final item in rawSpans)
          if (item is Map<String, dynamic>)
            TerminalLinkSpan(
              row: (item['row'] as num).toInt(),
              startCol: (item['startCol'] as num).toInt(),
              endCol: (item['endCol'] as num).toInt(),
            ),
      ];
      if (spans.isEmpty) return null;
      return TerminalLinkMatch(
        url: url,
        spans: spans,
        isExplicitHyperlink: true,
      );
    } catch (_) {
      return null;
    }
  }

  Future<bool> openExternalLink(String rawUrl) async {
    final safeUrl = sanitizeExternalUrl(rawUrl);
    if (safeUrl == null) {
      showNotice(strings.t('terminal.linkOpenFailed'));
      return false;
    }
    final opener = externalUrlOpener ?? openExternalUrl;
    final ok = await opener(safeUrl);
    if (!ok) {
      showNotice(strings.t('terminal.linkOpenFailed'));
    }
    return ok;
  }

  void setPaneSearchOpen(TerminalPaneState pane, bool open) {
    if (pane.searchOpen == open) return;
    pane.searchOpen = open;
    if (!open) {
      pane.searchStep = 0;
      pane.searchTotal = 0;
      pane.searchActiveIndex = -1;
      unawaited(searchPane(pane, pattern: ''));
    }
    notifyListeners();
  }

  Future<void> searchPane(
    TerminalPaneState pane, {
    required String pattern,
    bool caseSensitive = false,
    bool regex = false,
    bool wholeWord = false,
    int step = 0,
    bool debounce = false,
  }) async {
    final sid = pane.sessionId;
    final sequence = ++pane._searchSequence;
    pane.searchPattern = pattern;
    bool current() =>
        !_disposed &&
        sequence == pane._searchSequence &&
        pane.sessionId == sid &&
        _findPaneBySessionId(sid) == pane;
    if (debounce && pattern.isNotEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 90));
    }
    if (!current()) return;
    if (pane.state != 'running' && pane.state != 'exited') {
      pane.searchTotal = 0;
      pane.searchActiveIndex = -1;
      notifyListeners();
      return;
    }
    try {
      final raw = await bridge.invoke('searchTerminal', {
        'sessionId': sid,
        'sequence': sequence,
        'pattern': pattern,
        'caseSensitive': caseSensitive,
        'regex': regex,
        'wholeWord': wholeWord,
        'step': step,
      });
      if (!current() || raw is! Map<String, dynamic>) return;
      pane.searchTotal = (raw['total'] as num?)?.toInt() ?? 0;
      pane.searchActiveIndex = (raw['activeIndex'] as num?)?.toInt() ?? -1;
    } catch (_) {
      if (!current()) return;
      pane.searchTotal = 0;
      pane.searchActiveIndex = -1;
    }
    notifyListeners();
  }

  // ---- SFTP Operations ----

  Future<void> toggleSftpDrawer({TerminalPaneState? pane}) async {
    // Clicking the folder button of the pane already shown in the drawer closes it;
    // clicking a different pane switches the drawer to that pane.
    final showsThisPane =
        pane != null &&
        sftpDrawerOpen &&
        activeSftpSshSessionId == pane.sessionId;
    sftpDrawerOpen = pane == null ? !sftpDrawerOpen : !showsThisPane;
    if (sftpDrawerOpen) {
      tunnelDrawerOpen = false;
      tmuxDrawerOpen = false;
      monitorDrawerOpen = false;
    }
    if (pane != null && sftpDrawerOpen) {
      final prevPage = page;
      final prevTabId = activeTabId;
      page = OrbitPage.workspace;
      for (final tab in tabs) {
        if (tab.panes.any((p) => p.paneId == pane.paneId)) {
          activeTabId = tab.tabId;
          tab.focusedPaneId = pane.paneId;
          break;
        }
      }
      if (page != prevPage || activeTabId != prevTabId) _syncVisibilities();
    }
    if (sftpDrawerOpen && (pane ?? focusedPane) != null) {
      await _followDrawerPane(pane ?? focusedPane);
    } else {
      notifyListeners();
    }
  }

  Future<void> _followDrawerPane(TerminalPaneState? pane) async {
    if (!sftpDrawerOpen || page != OrbitPage.workspace) return;
    if (pane != null && !pane.isLocal && pane.state == 'running') {
      await attachSftpToSshSession(pane.sessionId, pane.title);
    } else {
      _setDrawerTab(null);
      _waitingDrawerPane = (pane != null && pane.isLocal) ? null : pane;
      notifyListeners();
    }
  }

  void setSftpDrawerWidth(double width) {
    sftpDrawerWidth = width.clamp(320.0, 680.0);
    notifyListeners();
  }

  void _scheduleUploadDirRefresh(String sftpSessionId, String remoteFilePath) {
    if (_disposed) return;
    _uploadRefreshTimers[sftpSessionId]?.cancel();
    _uploadRefreshTimers[sftpSessionId] = Timer(
      const Duration(milliseconds: 280),
      () {
        _uploadRefreshTimers.remove(sftpSessionId);
        if (_disposed) return;
        final idx = remoteFilePath.lastIndexOf('/');
        final parentDir = idx <= 0 ? '/' : remoteFilePath.substring(0, idx);
        for (final ft in sftpTabs) {
          if (ft.sftpSessionId == sftpSessionId &&
              (ft.currentPath == parentDir ||
                  remoteFilePath.startsWith('${ft.currentPath}/'))) {
            unawaited(refreshSftpTab(tabId: ft.tabId, silent: true));
          }
        }
      },
    );
  }

  Future<void> attachSftpToSshSession(String sshSessionId, String title) async {
    _waitingDrawerPane = null;
    final existing = _findSftpTabBySshSessionId(sshSessionId);
    if (existing != null) {
      _setDrawerTab(existing);
      notifyListeners();
      if (existing.state == 'error' && existing.sftpSessionId == null) {
        await reconnectSftpTab(existing.tabId);
      }
      return;
    }
    final pane = _findPaneBySessionId(sshSessionId);
    final tab = _terminalSftpTab(sshSessionId, title, pane);
    _setDrawerTab(tab);
    notifyListeners();
    await _attachSftpChannelToTab(tab, ++tab.connectSeq);
  }

  Future<void> openStandaloneSftp(
    HostModel host, {
    String? passwordOverride,
  }) async {
    final existing = sftpTabs
        .where(
          (tab) =>
              tab.ownsSshSession &&
              tab.host?.id == host.id &&
              (tab.state == 'running' || tab.isConnecting),
        )
        .firstOrNull;
    if (existing != null) {
      page = OrbitPage.workspace;
      sftpDrawerOpen = true;
      _waitingDrawerPane = null;
      _setDrawerTab(existing);
      notifyListeners();
      return;
    }
    if (host.auth == 'password' &&
        !host.hasPassword &&
        passwordOverride == null) {
      pendingPassword = PasswordPromptRequest(
        title: 'SFTP · ${host.name}',
        subtitle: formatUserHostPort(host.username, host.address, host.port),
        hostId: host.id,
        address: host.address,
        port: host.port,
        username: host.username,
        standaloneSftp: true,
      );
      notifyListeners();
      return;
    }
    page = OrbitPage.workspace;
    sftpDrawerOpen = true;
    final tab = _hostSftpTab(host, '~');
    _waitingDrawerPane = null;
    _setDrawerTab(tab);
    await _connectSftpTab(tab, passwordOverride: passwordOverride);
  }

  Future<void> reconnectSftpDrawer() async {
    final tab = _drawerTab;
    if (tab != null) {
      await reconnectSftpTab(tab.tabId);
      return;
    }
    final pane = _waitingDrawerPane;
    if (pane != null) {
      await reconnectPane(pane);
    }
  }

  Future<void> refreshSftp({
    String? path,
    bool recordHistory = true,
    bool silent = false,
  }) async {
    final tab = _drawerTab;
    if (tab != null) {
      await refreshSftpTab(
        tabId: tab.tabId,
        path: path,
        recordHistory: recordHistory,
        silent: silent,
      );
    }
  }

  Future<void> sftpGoBack() async {
    final tab = _drawerTab;
    if (tab != null) await sftpTabGoBack(tab.tabId);
  }

  Future<void> sftpGoForward() async {
    final tab = _drawerTab;
    if (tab != null) await sftpTabGoForward(tab.tabId);
  }

  void setSftpFilter(String v) {
    sftpFilter = v;
    notifyListeners();
  }

  void setSftpSort(String field) {
    if (sftpSortBy == field) {
      sftpSortAsc = !sftpSortAsc;
    } else {
      sftpSortBy = field;
      sftpSortAsc = true;
    }
    notifyListeners();
  }

  Future<void> sftpMkdir(String name) async {
    final sftpId = activeSftpSessionId;
    if (sftpId == null || name.trim().isEmpty) return;
    final target = sftpPath == '/'
        ? '/${name.trim()}'
        : '$sftpPath/${name.trim()}';
    await bridge.invoke('sftpMkdir', {'sftpSessionId': sftpId, 'path': target});
    if (activeSftpSessionId == sftpId) await refreshSftp();
  }

  Future<SftpEntryModel?> sftpCreateFile(String name) async {
    final sftpId = activeSftpSessionId;
    final clean = name.trim();
    if (sftpId == null || clean.isEmpty) return null;
    if (clean.contains('/') || clean.contains('\\')) {
      throw Exception('文件名称不能包含路径分隔符');
    }
    final target = sftpPath == '/' ? '/$clean' : '$sftpPath/$clean';
    final raw =
        await bridge.invoke('sftpCreateFile', {
              'sftpSessionId': sftpId,
              'path': target,
            })
            as Map<String, dynamic>;
    if (activeSftpSessionId == sftpId) await refreshSftp();
    return SftpEntryModel.fromJson(raw);
  }

  Future<void> sftpCreateSymlink(String linkName, String targetPath) async {
    final sftpId = activeSftpSessionId;
    final clean = linkName.trim();
    if (sftpId == null || clean.isEmpty || targetPath.trim().isEmpty) return;
    final linkFull = sftpPath == '/' ? '/$clean' : '$sftpPath/$clean';
    await bridge.invoke('sftpCreateSymlink', {
      'sftpSessionId': sftpId,
      'linkPath': linkFull,
      'targetPath': targetPath.trim(),
    });
    if (activeSftpSessionId == sftpId) await refreshSftp();
  }

  Future<void> sftpRename(String oldPath, String newName) async {
    final sftpId = activeSftpSessionId;
    if (sftpId == null || newName.trim().isEmpty) return;
    final idx = oldPath.lastIndexOf('/');
    final parent = idx <= 0 ? '/' : oldPath.substring(0, idx);
    final nextPath = parent == '/'
        ? '/${newName.trim()}'
        : '$parent/${newName.trim()}';
    await bridge.invoke('sftpRename', {
      'sftpSessionId': sftpId,
      'oldPath': oldPath,
      'newPath': nextPath,
    });
    if (activeSftpSessionId == sftpId) await refreshSftp();
  }

  Future<void> sftpChmod(String path, int mode) async {
    final sftpId = activeSftpSessionId;
    if (sftpId == null) return;
    await bridge.invoke('sftpChmod', {
      'sftpSessionId': sftpId,
      'path': path,
      'mode': mode,
    });
    if (activeSftpSessionId == sftpId) await refreshSftp();
  }

  Future<void> sftpDelete(List<String> paths) async {
    final sftpId = activeSftpSessionId;
    if (sftpId == null || paths.isEmpty) return;
    for (final path in paths) {
      await bridge.invoke('sftpDelete', {
        'sftpSessionId': sftpId,
        'path': path,
        'recursive': true,
      });
    }
    if (activeSftpSessionId == sftpId) await refreshSftp();
  }

  Future<void> sftpUploadLocalPaths(
    List<String> localPaths, {
    String? targetRemoteDir,
  }) async {
    final sftpId = activeSftpSessionId;
    if (sftpId == null || localPaths.isEmpty) return;
    transferQueueOpen = true;
    _transferUpdates.value++;
    final res = await bridge.invoke('sftpUpload', {
      'sftpSessionId': sftpId,
      'remoteDir': targetRemoteDir ?? sftpPath,
      'localPaths': localPaths,
      'speedLimitBps': preferences.sftpSpeedLimitBps,
      'preserveMtime': preferences.sftpPreserveMtime,
    });
    if (res is Map<String, dynamic>) {
      final skipped = (res['skippedSymlinks'] as num?)?.toInt() ?? 0;
      if (skipped > 0) {
        showNotice('已安全跳过 $skipped 个本地符号链接');
      }
    }
  }

  Future<void> sftpDownloadRemotePaths(
    List<String> remotePaths,
    String localDir,
  ) async {
    final sftpId = activeSftpSessionId;
    if (sftpId == null || remotePaths.isEmpty) return;
    transferQueueOpen = true;
    _transferUpdates.value++;
    final res = await bridge.invoke('sftpDownload', {
      'sftpSessionId': sftpId,
      'remotePaths': remotePaths,
      'localDir': localDir,
      'speedLimitBps': preferences.sftpSpeedLimitBps,
      'preserveMtime': preferences.sftpPreserveMtime,
    });
    if (res is Map<String, dynamic>) {
      final skipped = (res['skippedSymlinks'] as num?)?.toInt() ?? 0;
      if (skipped > 0) {
        showNotice('已安全跳过 $skipped 个远端目录符号链接');
      }
    }
  }

  Future<void> cancelTransfer(String transferId) async {
    await bridge.invoke('sftpCancelTransfer', {'transferId': transferId});
  }

  Future<void> retryTransfer(String transferId, {bool resume = false}) async {
    final res = await bridge.invoke('sftpRetryTransfer', {
      'transferId': transferId,
      'resume': resume,
    });
    if (res is Map<String, dynamic> && res['retried'] == false) {
      showNotice('所属 SFTP 会话已关闭，请重新发起传输');
    }
  }

  Future<void> retryAllFailedTransfers() async {
    final failedIds = _transfers.values
        .where((t) => t.status == 'failed')
        .map((t) => (id: t.transferId, resume: t.resumable))
        .toList();
    for (final item in failedIds) {
      await retryTransfer(item.id, resume: item.resume);
    }
  }

  Future<void> setSftpSpeedLimitLive(int bps) async {
    unawaited(
      bridge
          .invoke('sftpSetSpeedLimit', {'speedLimitBps': bps})
          .catchError((_) {}),
    );
    await updatePreferences(preferences.copyWith(sftpSpeedLimitBps: bps));
  }

  void clearFinishedTransfers() {
    _transfers.removeWhere((_, t) => !t.isActive);
    _transferOrder.removeWhere((id) => !_transfers.containsKey(id));
    _failedTransferCount = 0;
    _transferUpdates.value++;
  }

  void toggleTransferQueue() {
    transferQueueOpen = !transferQueueOpen;
    _transferUpdates.value++;
  }

  Future<bool> revealTransferLocalFolder(String localPath) async {
    final trimmed = localPath.trim();
    if (trimmed.isEmpty) {
      showNotice(strings.t('sftp.revealLocalNotFound'));
      return false;
    }
    final opener = localFolderOpener ?? revealLocalPathInFolder;
    final result = await opener(trimmed);
    switch (result) {
      case LocalFolderRevealResult.opened:
        return true;
      case LocalFolderRevealResult.copiedOnMobile:
        final s = strings;
        showNotice(
          s.isEn
              ? 'Saved to: $trimmed (${s.t('sftp.revealLocalCopied')})'
              : '已保存至：$trimmed（${s.t('sftp.revealLocalCopied')}）',
        );
        return true;
      case LocalFolderRevealResult.notFound:
        showNotice(strings.t('sftp.revealLocalNotFound'));
        return false;
      case LocalFolderRevealResult.failed:
        showNotice(strings.t('sftp.revealLocalFailed'));
        return false;
    }
  }

  // ---- Independent SFTP Workbench Page (Multi-Tab) ----

  void activateSftpTab(String tabId) {
    if (activeSftpTabId == tabId && page == OrbitPage.sftp) return;
    activeSftpTabId = tabId;
    sftpPageFilter = '';
    page = OrbitPage.sftp;
    _syncVisibilities();
    notifyListeners();
  }

  void setSftpPageFilter(String value) {
    sftpPageFilter = value;
    notifyListeners();
  }

  void setSftpPageSort(String field) {
    if (sftpPageSortBy == field) {
      sftpPageSortAsc = !sftpPageSortAsc;
    } else {
      sftpPageSortBy = field;
      sftpPageSortAsc = field == 'name';
    }
    notifyListeners();
  }

  Future<void> openSftpHostTab(
    HostModel host, {
    String? passwordOverride,
    String initialPath = '~',
  }) async {
    page = OrbitPage.sftp;
    _syncVisibilities();
    if (host.auth == 'password' &&
        !host.hasPassword &&
        passwordOverride == null) {
      pendingPassword = PasswordPromptRequest(
        title: 'SFTP · ${host.name}',
        subtitle: formatUserHostPort(host.username, host.address, host.port),
        hostId: host.id,
        address: host.address,
        port: host.port,
        username: host.username,
        sftpPageTab: true,
        initialPath: initialPath,
      );
      notifyListeners();
      return;
    }

    final tab = _hostSftpTab(host, initialPath);
    activeSftpTabId = tab.tabId;
    sftpPageFilter = '';
    notifyListeners();

    await _connectSftpTab(tab, passwordOverride: passwordOverride);
  }

  SftpTabState _hostSftpTab(HostModel host, String initialPath) {
    final tab = SftpTabState(
      tabId: _nextId('ftab'),
      title: host.name,
      subtitle: formatUserHostPort(host.username, host.address, host.port),
      sourceKind: 'host',
      sshSessionId: _nextId('sftp-page-ssh'),
      host: host,
      address: host.address,
      port: host.port,
      username: host.username,
      initialPath: initialPath,
    );
    sftpTabs.add(tab);
    return tab;
  }

  Future<void> openQuickSftpTab({
    String? name,
    required String username,
    required String address,
    int port = 22,
    String? password,
    String initialPath = '~',
  }) async {
    page = OrbitPage.sftp;
    _syncVisibilities();

    final tab = _quickSftpTab(username, address, port, initialPath, name: name);
    activeSftpTabId = tab.tabId;
    sftpPageFilter = '';
    notifyListeners();
    await _connectSftpTab(tab, passwordOverride: password);
  }

  SftpTabState _quickSftpTab(String username, String address, int port, String initialPath, {String? name}) {
    final normalizedAddress = normalizeSshHost(address);
    final cleanTitle = (name != null && name.trim().isNotEmpty)
        ? name.trim()
        : '$username@$normalizedAddress';
    final tab = SftpTabState(
      tabId: _nextId('ftab'),
      title: cleanTitle,
      subtitle: formatUserHostPort(username, normalizedAddress, port),
      sourceKind: 'quick',
      sshSessionId: _nextId('sftp-page-ssh'),
      address: normalizedAddress,
      port: port,
      username: username,
      initialPath: initialPath,
    );
    sftpTabs.add(tab);
    return tab;
  }

  Future<void> openSftpTabFromTerminal(TerminalPaneState pane) async {
    page = OrbitPage.sftp;
    _syncVisibilities();

    final existing = _findSftpTabBySshSessionId(pane.sessionId);
    final tab = existing ?? _terminalSftpTab(pane.sessionId, pane.title, pane);
    activeSftpTabId = tab.tabId;
    sftpPageFilter = '';
    notifyListeners();
    if (existing == null) {
      await _attachSftpChannelToTab(tab, ++tab.connectSeq);
    } else if (existing.state == 'error') {
      await reconnectSftpTab(tab.tabId);
    }
  }

  SftpTabState _terminalSftpTab(
    String sshSessionId,
    String title,
    TerminalPaneState? pane,
  ) {
    final host = pane?.hostId == null
        ? null
        : hosts.where((h) => h.id == pane!.hostId).firstOrNull;
    final tab = SftpTabState(
      tabId: _nextId('ftab'),
      title: title,
      subtitle: pane == null
          ? title
          : formatUserHostPort(pane.username, pane.address, pane.port),
      sourceKind: 'terminal',
      sshSessionId: sshSessionId,
      host: host,
      address: pane?.address ?? title,
      port: pane?.port ?? 22,
      username: pane?.username ?? '',
      initialPath: pane?.restoredSftpPath ?? '~',
    );
    pane?.restoredSftpPath = null;
    sftpTabs.add(tab);
    return tab;
  }

  Future<void> _connectSftpTab(
    SftpTabState tab, {
    String? passwordOverride,
  }) async {
    final seq = ++tab.connectSeq;
    ++tab.listSeq;
    final attemptSshId = tab.sshSessionId;
    final host = tab.host;
    if (passwordOverride == null &&
        (tab.promptOnRestore || (host != null && host.auth == 'password' && !host.hasPassword))) {
      tab.state = 'error';
      tab.loading = false;
      tab.error = strings.t('workspace.password');
      pendingPassword = PasswordPromptRequest(
        title: 'SFTP · ${tab.title}', subtitle: tab.subtitle, hostId: host?.id,
        sftpPageTab: true, retrySftpTabId: tab.tabId,
      );
      notifyListeners();
      return;
    }
    if (tab.host == null && passwordOverride?.isNotEmpty == true) {
      tab.promptOnRestore = true;
    }
    tab.state = 'connecting';
    tab.statusMessage = '正在连接 ${formatHostPort(tab.address, tab.port)}...';
    tab.loading = true;
    tab.error = null;
    _releaseExternalEditWatchesFor(tab.sftpSessionId);
    tab.sftpSessionId = null;
    notifyListeners();

    try {
      await bridge.invoke('openSshSession', {
        'sessionId': attemptSshId,
        'hostId': ?tab.host?.id,
        if (tab.host == null) 'address': tab.address,
        if (tab.host == null) 'port': tab.port,
        if (tab.host == null) 'username': tab.username,
        'password': ?passwordOverride,
        'mode': 'sftp',
      });
      if (_disposed) return;
      if (_findSftpTabById(tab.tabId) == null ||
          tab.connectSeq != seq ||
          tab.sshSessionId != attemptSshId) {
        unawaited(
          bridge
              .invoke('closeSession', {'sessionId': attemptSshId})
              .catchError((_) {}),
        );
        return;
      }
      if (tab.host != null) {
        unawaited(refreshInventory().catchError((_) {}));
      }
      await _attachSftpChannelToTab(tab, seq);
    } catch (e) {
      if (_disposed) return;
      if (_findSftpTabById(tab.tabId) == null ||
          tab.sshSessionId != attemptSshId) {
        return;
      }
      final errMsg = e.toString().replaceFirst('Exception: ', '').trim();
      if (tab.connectSeq != seq) {
        if (tab.state == 'error' &&
            errMsg.isNotEmpty &&
            (tab.error == null ||
                tab.error!.trim().isEmpty ||
                tab.error == 'SFTP 连接失败')) {
          tab.error = errMsg;
          notifyListeners();
        }
        return;
      }
      tab.state = 'error';
      tab.loading = false;
      tab.statusMessage = '';
      tab.error = errMsg.isNotEmpty ? errMsg : 'SFTP 连接失败';
      notifyListeners();
    }
  }

  Future<void> _attachSftpChannelToTab(SftpTabState tab, int connectSeq) async {
    tab.state = 'initializing';
    tab.loading = true;
    tab.error = null;
    tab.statusMessage = '正在初始化 SFTP 子系统...';
    notifyListeners();
    try {
      final res =
          await bridge.invoke('openSftp', {'sshSessionId': tab.sshSessionId})
              as Map<String, dynamic>;
      if (_disposed) return;
      if (_findSftpTabById(tab.tabId) == null || tab.connectSeq != connectSeq) {
        await bridge
            .invoke('closeSftp', {'sftpSessionId': res['sftpSessionId']})
            .catchError((_) {});
        return;
      }
      final nextSftpId = res['sftpSessionId'] as String;
      if (tab.sftpSessionId != null && tab.sftpSessionId != nextSftpId) {
        _releaseExternalEditWatchesFor(tab.sftpSessionId);
      }
      tab.sftpSessionId = nextSftpId;
      tab.state = 'running';
      tab.statusMessage = '';
      final resolvedHome = res['home'] as String? ?? '/';
      final desired =
          (tab.initialPath.trim().isNotEmpty && tab.initialPath.trim() != '~')
          ? tab.initialPath.trim()
          : resolvedHome;
      tab.currentPath = desired;
      await refreshSftpTab(tabId: tab.tabId, path: desired);
    } catch (e) {
      if (_disposed ||
          _findSftpTabById(tab.tabId) == null ||
          tab.connectSeq != connectSeq) {
        return;
      }
      final errMsg = e.toString().replaceFirst('Exception: ', '').trim();
      tab.state = 'error';
      tab.loading = false;
      tab.statusMessage = '';
      tab.error = errMsg.isNotEmpty ? errMsg : '无法启动 SFTP 子系统';
      if (tab.ownsSshSession) {
        unawaited(
          bridge
              .invoke('closeSession', {'sessionId': tab.sshSessionId})
              .catchError((_) {}),
        );
      }
      notifyListeners();
    }
  }

  Future<void> reconnectSftpTab(
    String tabId, {
    String? passwordOverride,
  }) async {
    final tab = _findSftpTabById(tabId);
    if (tab == null) return;
    _releaseExternalEditWatchesFor(tab.sftpSessionId);
    if (tab.ownsSshSession) {
      final oldSshId = tab.sshSessionId;
      _removeTrust(oldSshId);
      ++tab.connectSeq;
      ++tab.listSeq;
      unawaited(
        bridge
            .invoke('closeSession', {'sessionId': oldSshId})
            .catchError((_) {}),
      );
      tab.sshSessionId = _nextId('sftp-page-ssh');
      await _connectSftpTab(tab, passwordOverride: passwordOverride);
    } else {
      final pane = _findPaneBySessionId(tab.sshSessionId);
      if (pane != null && pane.state == 'running') {
        final seq = ++tab.connectSeq;
        tab.state = 'initializing';
        tab.statusMessage = '正在初始化 SFTP 子系统...';
        tab.loading = true;
        tab.error = null;
        notifyListeners();
        await _attachSftpChannelToTab(tab, seq);
      } else if (tab.host != null) {
        final latest =
            hosts.where((h) => h.id == tab.host!.id).firstOrNull ?? tab.host!;
        await closeSftpTab(tabId);
        await openSftpHostTab(latest, passwordOverride: passwordOverride);
      } else {
        tab.state = 'error';
        tab.loading = false;
        tab.statusMessage = '';
        tab.error = '关联的 SSH 终端会话已断开，请先重新连接终端';
        notifyListeners();
      }
    }
  }

  Future<void> closeSftpTab(String tabId) async {
    final idx = sftpTabs.indexWhere((t) => t.tabId == tabId);
    if (idx < 0) return;
    final tab = sftpTabs.removeAt(idx);
    _passwordQueue.removeWhere((r) => r.retrySftpTabId == tabId);
    if (_drawerTab == tab) _setDrawerTab(null);
    ++tab.connectSeq;
    ++tab.listSeq;
    _removeTrust(tab.sshSessionId);
    if (activeSftpTabId == tabId) {
      activeSftpTabId = sftpTabs.isNotEmpty
          ? sftpTabs[(idx - 1).clamp(0, sftpTabs.length - 1)].tabId
          : null;
    }

    final sftpId = tab.sftpSessionId;
    _releaseExternalEditWatchesFor(sftpId);
    if (sftpId != null) {
      for (final item in transfers.values) {
        if (item.sessionId == sftpId && item.isActive) {
          unawaited(
            bridge
                .invoke('sftpCancelTransfer', {'transferId': item.transferId})
                .catchError((_) {}),
          );
        }
      }
    }
    notifyListeners();

    if (tab.ownsSshSession) {
      await bridge
          .invoke('closeSession', {'sessionId': tab.sshSessionId})
          .catchError((_) {});
    } else if (sftpId != null) {
      await bridge
          .invoke('closeSftp', {'sftpSessionId': sftpId})
          .catchError((_) {});
    }
  }

  Future<void> refreshSftpTab({
    String? tabId,
    String? path,
    bool recordHistory = true,
    bool silent = false,
  }) async {
    final tab = tabId != null ? _findSftpTabById(tabId) : activeSftpTab;
    final sftpId = tab?.sftpSessionId;
    if (tab == null || sftpId == null || tab.state != 'running') return;

    final connSeq = tab.connectSeq;
    final reqSeq = ++tab.listSeq;
    final previousPath = tab.currentPath;
    final targetPath = path ?? tab.currentPath;
    if (!silent) {
      tab.loading = true;
      tab.error = null;
      notifyListeners();
    }

    try {
      final raw =
          await bridge.invoke('sftpList', {
                'sftpSessionId': sftpId,
                'path': targetPath,
              })
              as Map<String, dynamic>;
      if (_disposed ||
          _findSftpTabById(tab.tabId) == null ||
          tab.connectSeq != connSeq ||
          tab.listSeq != reqSeq ||
          tab.sftpSessionId != sftpId) {
        return;
      }
      final res = SftpListResultModel.fromJson(raw);
      if (recordHistory &&
          previousPath.isNotEmpty &&
          previousPath != '~' &&
          res.path != previousPath) {
        if (tab.backStack.lastOrNull != previousPath) {
          tab.backStack.add(previousPath);
          if (tab.backStack.length > 50) tab.backStack.removeAt(0);
        }
        tab.forwardStack.clear();
      }
      if (tab.tabId == activeSftpTabId && res.path != previousPath) {
        sftpPageFilter = '';
      }
      if (tab == _drawerTab && res.path != previousPath) {
        sftpFilter = '';
      }
      tab.currentPath = res.path;
      tab.parentPath = res.parentPath;
      tab.entries = res.entries;
      tab.fsInfo = res.fsInfo ?? tab.fsInfo;
      tab.error = null;
      if (silent) notifyListeners();
    } catch (e) {
      if (_disposed ||
          _findSftpTabById(tab.tabId) == null ||
          tab.connectSeq != connSeq ||
          tab.listSeq != reqSeq ||
          tab.sftpSessionId != sftpId) {
        return;
      }
      if (!silent) {
        tab.error = e.toString().replaceFirst('Exception: ', '');
      }
    } finally {
      if (!_disposed &&
          _findSftpTabById(tab.tabId) != null &&
          tab.connectSeq == connSeq &&
          tab.listSeq == reqSeq) {
        tab.loading = false;
        notifyListeners();
      }
    }
  }

  Future<void> sftpTabGoBack(String tabId) async {
    final tab = _findSftpTabById(tabId);
    if (tab == null || tab.backStack.isEmpty) return;
    final prev = tab.backStack.removeLast();
    if (tab.currentPath.isNotEmpty && tab.currentPath != '~') {
      tab.forwardStack.add(tab.currentPath);
    }
    await refreshSftpTab(tabId: tabId, path: prev, recordHistory: false);
  }

  Future<void> sftpTabGoForward(String tabId) async {
    final tab = _findSftpTabById(tabId);
    if (tab == null || tab.forwardStack.isEmpty) return;
    final next = tab.forwardStack.removeLast();
    if (tab.currentPath.isNotEmpty && tab.currentPath != '~') {
      tab.backStack.add(tab.currentPath);
    }
    await refreshSftpTab(tabId: tabId, path: next, recordHistory: false);
  }

  Future<void> sftpTabMkdir(String name) async {
    final tab = activeSftpTab;
    final sftpId = tab?.sftpSessionId;
    final clean = name.trim();
    if (tab == null ||
        sftpId == null ||
        tab.state != 'running' ||
        clean.isEmpty) {
      return;
    }
    if (clean.contains('/') || clean.contains('\\')) {
      throw Exception('目录名称不能包含路径分隔符');
    }
    final target = tab.currentPath == '/'
        ? '/$clean'
        : '${tab.currentPath}/$clean';
    await bridge.invoke('sftpMkdir', {'sftpSessionId': sftpId, 'path': target});
    await refreshSftpTab(tabId: tab.tabId);
  }

  Future<SftpEntryModel?> sftpTabCreateFile(String name) async {
    final tab = activeSftpTab;
    final sftpId = tab?.sftpSessionId;
    final clean = name.trim();
    if (tab == null ||
        sftpId == null ||
        tab.state != 'running' ||
        clean.isEmpty) {
      return null;
    }
    if (clean.contains('/') || clean.contains('\\')) {
      throw Exception('文件名称不能包含路径分隔符');
    }
    final target = tab.currentPath == '/'
        ? '/$clean'
        : '${tab.currentPath}/$clean';
    final raw =
        await bridge.invoke('sftpCreateFile', {
              'sftpSessionId': sftpId,
              'path': target,
            })
            as Map<String, dynamic>;
    await refreshSftpTab(tabId: tab.tabId);
    return SftpEntryModel.fromJson(raw);
  }

  Future<void> sftpTabCreateSymlink(String linkName, String targetPath) async {
    final tab = activeSftpTab;
    final sftpId = tab?.sftpSessionId;
    final clean = linkName.trim();
    if (tab == null ||
        sftpId == null ||
        tab.state != 'running' ||
        clean.isEmpty ||
        targetPath.trim().isEmpty) {
      return;
    }
    if (clean.contains('/') || clean.contains('\\')) {
      throw Exception('链接名称不能包含路径分隔符');
    }
    final linkFull = tab.currentPath == '/'
        ? '/$clean'
        : '${tab.currentPath}/$clean';
    await bridge.invoke('sftpCreateSymlink', {
      'sftpSessionId': sftpId,
      'linkPath': linkFull,
      'targetPath': targetPath.trim(),
    });
    await refreshSftpTab(tabId: tab.tabId);
  }

  Future<void> sftpTabRename(SftpEntryModel entry, String newName) async {
    final tab = activeSftpTab;
    final sftpId = tab?.sftpSessionId;
    final clean = newName.trim();
    if (tab == null ||
        sftpId == null ||
        tab.state != 'running' ||
        clean.isEmpty) {
      return;
    }
    if (clean == entry.name) return;
    if (clean.contains('/') || clean.contains('\\')) {
      throw Exception('名称不能包含路径分隔符');
    }
    final idx = entry.path.lastIndexOf('/');
    final parent = idx <= 0 ? '/' : entry.path.substring(0, idx);
    final nextPath = parent == '/' ? '/$clean' : '$parent/$clean';
    await bridge.invoke('sftpRename', {
      'sftpSessionId': sftpId,
      'oldPath': entry.path,
      'newPath': nextPath,
    });
    await refreshSftpTab(tabId: tab.tabId);
  }

  Future<void> sftpTabChmod(SftpEntryModel entry, int mode) async {
    final tab = activeSftpTab;
    final sftpId = tab?.sftpSessionId;
    if (tab == null || sftpId == null || tab.state != 'running') return;
    await bridge.invoke('sftpChmod', {
      'sftpSessionId': sftpId,
      'path': entry.path,
      'mode': mode,
    });
    await refreshSftpTab(tabId: tab.tabId);
  }

  Future<void> sftpTabDelete(List<SftpEntryModel> entries) async {
    final tab = activeSftpTab;
    final sftpId = tab?.sftpSessionId;
    if (tab == null ||
        sftpId == null ||
        tab.state != 'running' ||
        entries.isEmpty) {
      return;
    }
    for (final entry in entries) {
      await bridge.invoke('sftpDelete', {
        'sftpSessionId': sftpId,
        'path': entry.path,
        'recursive': entry.isDirLike,
      });
    }
    await refreshSftpTab(tabId: tab.tabId);
  }

  Future<void> sftpTabUploadLocalPaths(
    List<String> localPaths, {
    String? targetRemoteDir,
  }) async {
    final tab = activeSftpTab;
    final sftpId = tab?.sftpSessionId;
    if (tab == null ||
        sftpId == null ||
        tab.state != 'running' ||
        localPaths.isEmpty) {
      return;
    }
    transferQueueOpen = true;
    _transferUpdates.value++;
    final res = await bridge.invoke('sftpUpload', {
      'sftpSessionId': sftpId,
      'remoteDir': targetRemoteDir ?? tab.currentPath,
      'localPaths': localPaths,
      'speedLimitBps': preferences.sftpSpeedLimitBps,
      'preserveMtime': preferences.sftpPreserveMtime,
    });
    if (res is Map<String, dynamic>) {
      final skipped = (res['skippedSymlinks'] as num?)?.toInt() ?? 0;
      if (skipped > 0) {
        showNotice('已安全跳过 $skipped 个本地符号链接');
      }
    }
  }

  Future<void> sftpTabDownloadEntries(
    List<SftpEntryModel> entries,
    String localDir,
  ) async {
    final tab = activeSftpTab;
    final sftpId = tab?.sftpSessionId;
    if (tab == null ||
        sftpId == null ||
        tab.state != 'running' ||
        entries.isEmpty) {
      return;
    }
    transferQueueOpen = true;
    _transferUpdates.value++;
    final res = await bridge.invoke('sftpDownload', {
      'sftpSessionId': sftpId,
      'remotePaths': entries.map((e) => e.path).toList(),
      'localDir': localDir,
      'speedLimitBps': preferences.sftpSpeedLimitBps,
      'preserveMtime': preferences.sftpPreserveMtime,
    });
    if (res is Map<String, dynamic>) {
      final skipped = (res['skippedSymlinks'] as num?)?.toInt() ?? 0;
      if (skipped > 0) {
        showNotice('已安全跳过 $skipped 个远端目录符号链接');
      }
    }
  }

  // ---- SFTP Bookmarks, Preview/Edit, External Watch & Terminal CWD Sync ----

  String get drawerBookmarkGroupKey {
    final sid = activeSftpSshSessionId;
    if (sid != null) {
      final pane = _findPaneBySessionId(sid);
      if (pane != null) {
        return pane.hostId ??
            formatUserHostPort(pane.username, pane.address, pane.port);
      }
    }
    return sftpTargetTitle.isNotEmpty ? sftpTargetTitle : 'global';
  }

  List<String> bookmarksForKey(String key) =>
      List.unmodifiable(preferences.sftpBookmarks[key] ?? const <String>[]);

  bool isPathBookmarked(String key, String remotePath) =>
      (preferences.sftpBookmarks[key] ?? const <String>[]).contains(remotePath);

  Future<void> toggleSftpBookmark(String key, String remotePath) async {
    final clean = remotePath.trim();
    if (clean.isEmpty) return;
    final nextMap = <String, List<String>>{
      for (final entry in preferences.sftpBookmarks.entries)
        entry.key: List<String>.from(entry.value),
    };
    final list = nextMap.putIfAbsent(key, () => <String>[]);
    final removed = list.remove(clean);
    if (!removed) {
      list.add(clean);
    }
    if (list.isEmpty) nextMap.remove(key);
    await updatePreferences(preferences.copyWith(sftpBookmarks: nextMap));
    showNotice(removed ? '已取消收藏：$clean' : '已收藏路径：$clean');
  }

  Future<SftpFilePreviewModel> readSftpFilePreview({
    required String sftpSessionId,
    required String path,
    int? maxBytes,
    bool tailMode = false,
  }) async {
    final raw =
        await bridge.invoke('sftpReadPreview', {
              'sftpSessionId': sftpSessionId,
              'path': path,
              'maxBytes': ?maxBytes,
              'tailMode': tailMode,
            })
            as Map<String, dynamic>;
    return SftpFilePreviewModel.fromJson(raw);
  }

  Future<SftpEntryModel> writeSftpFileAtomic({
    required String sftpSessionId,
    required String path,
    required String content,
    int? expectedMtime,
    bool force = false,
  }) async {
    final raw =
        await bridge.invoke('sftpWriteFile', {
              'sftpSessionId': sftpSessionId,
              'path': path,
              'content': content,
              'expectedMtime': ?expectedMtime,
              'force': force,
            })
            as Map<String, dynamic>;
    final entry = SftpEntryModel.fromJson(raw);
    _scheduleUploadDirRefresh(sftpSessionId, path);
    return entry;
  }

  Future<void> openSftpEntryInExternalEditor({
    required String sftpSessionId,
    required String sessionTitle,
    required SftpEntryModel entry,
  }) async {
    if (!isDesktopPlatform) return;
    final localFile = await allocateExternalEditTempFile(
      sessionTitle,
      entry.name,
    );
    final localDir = localFile.parent.path;
    final res =
        await bridge.invoke('sftpDownload', {
              'sftpSessionId': sftpSessionId,
              'remotePaths': [entry.path],
              'localDir': localDir,
              'conflictDecision': 'overwrite',
            })
            as Map<String, dynamic>;
    final ids = (res['transferIds'] as List<dynamic>? ?? const [])
        .map((e) => '$e')
        .toList();
    if (ids.isNotEmpty) {
      final tid = ids.first;
      final existing = _transfers[tid];
      if (existing == null || existing.isActive) {
        final waiter = Completer<SftpTransferModel>();
        _downloadWaiters[tid] = waiter;
        final done = await waiter.future.timeout(
          const Duration(minutes: 5),
          onTimeout: () => throw Exception('下载文件超时'),
        );
        if (done.status != 'completed') {
          throw Exception(done.error ?? '下载远端文件失败');
        }
      } else if (existing.status != 'completed') {
        throw Exception(existing.error ?? '下载远端文件失败');
      }
    }

    final downloadedFile = File(localFile.path);
    if (!await downloadedFile.exists()) {
      // Fallback if filename was sanitized differently by Rust
      final files = await localFile.parent
          .list()
          .where((f) => f is File && !f.path.endsWith('.orbit-part'))
          .cast<File>()
          .toList();
      if (files.isEmpty) throw Exception('未找到下载的本地暂存文件');
      await _startExternalEditWatch(sftpSessionId, entry.path, files.first);
      return;
    }
    await _startExternalEditWatch(sftpSessionId, entry.path, downloadedFile);
  }

  Future<void> _startExternalEditWatch(
    String sftpSessionId,
    String remotePath,
    File targetFile,
  ) async {
    final stat = await targetFile.stat();
    final opened = await openWithSystemDefaultApp(targetFile.path);
    if (!opened) {
      throw Exception('无法调用系统默认编辑器打开文件');
    }
    showNotice('已在外部编辑器打开，保存后将自动原子回传远端');

    final idx = remotePath.lastIndexOf('/');
    final remoteParent = idx <= 0 ? '/' : remotePath.substring(0, idx);

    final watch = _ExternalEditWatch(
      sftpSessionId: sftpSessionId,
      remotePath: remotePath,
      localFile: targetFile,
      lastUploadedMtimeMs: stat.modified.millisecondsSinceEpoch,
      lastUploadedSize: stat.size,
    );

    watch.sub = targetFile.parent.watch().listen((_) {
      watch.debounce?.cancel();
      watch.debounce = Timer(const Duration(milliseconds: 520), () async {
        if (_disposed || watch.uploading) return;
        if (!await targetFile.exists()) return;
        final nextStat = await targetFile.stat();
        final nextMs = nextStat.modified.millisecondsSinceEpoch;
        if (nextMs <= watch.lastUploadedMtimeMs &&
            nextStat.size == watch.lastUploadedSize) {
          return;
        }
        watch.uploading = true;
        watch.lastUploadedMtimeMs = nextMs;
        watch.lastUploadedSize = nextStat.size;
        try {
          await bridge.invoke('sftpUpload', {
            'sftpSessionId': sftpSessionId,
            'remoteDir': remoteParent,
            'localPaths': [targetFile.path],
            'conflictDecision': 'overwrite',
          });
          final baseName = remotePath.substring(idx + 1);
          showNotice('检测到外部保存，已自动回传：$baseName');
        } catch (e) {
          showNotice(
            '外部编辑自动回传失败：${e.toString().replaceFirst("Exception: ", "")}',
          );
        } finally {
          watch.uploading = false;
        }
      });
    });
    final duplicates = _externalEditWatches
        .where(
          (w) =>
              w.sftpSessionId == sftpSessionId &&
              w.localFile.path == targetFile.path,
        )
        .toList(growable: false);
    for (final w in duplicates) {
      _externalEditWatches.remove(w);
      unawaited(w.dispose());
    }
    _externalEditWatches.add(watch);
  }

  /// Active external-edit watcher count (exposed for lifecycle tests).
  int get activeExternalEditWatchCount => _externalEditWatches.length;

  /// Registers a test external-edit watch bound to [sftpSessionId] without
  /// launching an external OS editor process.
  @visibleForTesting
  void attachExternalEditWatchForTest(
    String sftpSessionId,
    String remotePath,
    File targetFile,
  ) {
    final watch = _ExternalEditWatch(
      sftpSessionId: sftpSessionId,
      remotePath: remotePath,
      localFile: targetFile,
      lastUploadedMtimeMs: 0,
      lastUploadedSize: 0,
    );
    _externalEditWatches.add(watch);
  }

  /// Cancels watchers and pending auto-uploads bound to [sftpSessionId].
  void _releaseExternalEditWatchesFor(String? sftpSessionId) {
    if (sftpSessionId == null || _externalEditWatches.isEmpty) return;
    final doomed = _externalEditWatches
        .where((w) => w.sftpSessionId == sftpSessionId)
        .toList(growable: false);
    for (final w in doomed) {
      _externalEditWatches.remove(w);
      unawaited(w.dispose());
    }
  }

  /// Cancels every external-edit watcher (used on dispose).
  void _releaseAllExternalEditWatches() {
    for (final w in _externalEditWatches) {
      unawaited(w.dispose());
    }
    _externalEditWatches.clear();
  }

  Future<void> cdFocusedTerminalTo(String remotePath) async {
    final fp = focusedPane;
    if (fp == null || fp.state != 'running') {
      showNotice('当前没有正在运行的 SSH 终端');
      return;
    }
    final cmd = 'cd -- ${quotePosixShellArg(remotePath)}\r';
    await sendInput(fp.sessionId, cmd);
    page = OrbitPage.workspace;
    _syncVisibilities();
    notifyListeners();
  }

  Future<void> openTerminalAtRemotePath({
    HostModel? host,
    String? sshSessionId,
    required String remotePath,
  }) async {
    HostModel? resolvedHost = host;
    if (resolvedHost == null && sshSessionId != null) {
      final pane = _findPaneBySessionId(sshSessionId);
      if (pane?.hostId != null) {
        resolvedHost = hosts.where((h) => h.id == pane!.hostId).firstOrNull;
      }
      if (resolvedHost == null && pane != null) {
        await openQuickConnect(
          username: pane.username,
          address: pane.address,
          port: pane.port,
        );
        final created = focusedPane;
        if (created != null &&
            created.state == 'running' &&
            remotePath != '~') {
          await sendInput(
            created.sessionId,
            'cd -- ${quotePosixShellArg(remotePath)}\r',
          );
        }
        return;
      }
    }
    if (resolvedHost == null) {
      showNotice('请先保存该主机配置以新建终端会话');
      return;
    }
    await openHostTab(resolvedHost);
    final created = focusedPane;
    if (created != null && created.state == 'running' && remotePath != '~') {
      await sendInput(
        created.sessionId,
        'cd -- ${quotePosixShellArg(remotePath)}\r',
      );
    }
  }

  Future<void> syncSftpDrawerWithTerminalCwd() async {
    final sshId = activeSftpSshSessionId ?? focusedPane?.sessionId;
    if (sshId == null) return;
    try {
      final raw =
          await bridge.invoke('getTerminalWorkingDir', {'sessionId': sshId})
              as Map<String, dynamic>;
      if (activeSftpSshSessionId != sshId) return;
      final cwd = raw['cwd'] as String?;
      if (cwd != null && cwd.trim().isNotEmpty) {
        await refreshSftp(path: cwd.trim());
      } else {
        showNotice('暂未捕获到终端当前目录（可在 Shell 执行一次命令或配置 OSC 7）');
      }
    } catch (_) {
      showNotice('无法读取关联终端的当前工作目录');
    }
  }

  Future<void> syncSftpTabWithTerminalCwd(String tabId) async {
    final tab = _findSftpTabById(tabId);
    if (tab == null) return;
    final targetSshId = !tab.ownsSshSession
        ? tab.sshSessionId
        : focusedPane?.sessionId;
    if (targetSshId == null) {
      showNotice('当前标签未关联运行中的 SSH 终端');
      return;
    }
    try {
      final raw =
          await bridge.invoke('getTerminalWorkingDir', {
                'sessionId': targetSshId,
              })
              as Map<String, dynamic>;
      final cwd = raw['cwd'] as String?;
      if (cwd != null && cwd.trim().isNotEmpty) {
        await refreshSftpTab(tabId: tabId, path: cwd.trim());
      } else {
        showNotice('暂未捕获到终端当前目录（可在 Shell 执行一次命令或配置 OSC 7）');
      }
    } catch (_) {
      showNotice('无法读取终端当前工作目录');
    }
  }

  // ---- E2EE Cloud Sync Operations ----

  Future<void> refreshSyncBootstrap() async {
    try {
      final rawStatus =
          await bridge.invoke('syncGetStatus', const {})
              as Map<String, dynamic>;
      final rawDefaults =
          await bridge.invoke('syncGetDefaults', const {})
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(rawStatus);
      syncDefaults = SyncFormDefaultsModel.fromJson(rawDefaults);
    } catch (_) {
      // Non-fatal during startup.
    }
  }

  void dismissRecoveryKey() {
    pendingRecoveryKey = null;
    notifyListeners();
  }

  void clearSyncActionError() {
    if (syncActionError == null) return;
    syncActionError = null;
    notifyListeners();
  }

  Future<T?> _runSyncAction<T>(Future<T> Function() action) async {
    syncBusy = true;
    syncActionError = null;
    notifyListeners();
    try {
      return await action();
    } catch (e) {
      syncActionError = e.toString().replaceFirst('Exception: ', '');
      return null;
    } finally {
      syncBusy = false;
      notifyListeners();
    }
  }

  Future<bool> syncLogin({
    required String serverUrl,
    required bool allowInsecureHttp,
    required String email,
    required String password,
    required bool rememberEmail,
    required bool keepSignedIn,
  }) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncLogin', {
                'serverUrl': serverUrl.trim(),
                'allowInsecureHttp': allowInsecureHttp,
                'email': email.trim(),
                'password': password,
                'rememberEmail': rememberEmail,
                'keepSignedIn': keepSignedIn,
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      return true;
    });
    if (res == true) {
      showNotice('已连接并登录云同步账号');
      unawaited(loadSyncManageData());
      return true;
    }
    return false;
  }

  Future<bool> syncRegister({
    required String serverUrl,
    required bool allowInsecureHttp,
    required String email,
    required String password,
    String? inviteCode,
    required bool rememberEmail,
    required bool keepSignedIn,
  }) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncRegister', {
                'serverUrl': serverUrl.trim(),
                'allowInsecureHttp': allowInsecureHttp,
                'email': email.trim(),
                'password': password,
                if (inviteCode != null && inviteCode.trim().isNotEmpty)
                  'inviteCode': inviteCode.trim(),
                'rememberEmail': rememberEmail,
                'keepSignedIn': keepSignedIn,
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      return true;
    });
    if (res == true) {
      showNotice('账号注册成功并已登录');
      unawaited(loadSyncManageData());
      return true;
    }
    return false;
  }

  Future<SyncServerMetaModel?> fetchSyncServerMeta(
    String serverUrl, {
    bool allowInsecureHttp = false,
    bool silent = true,
  }) async {
    final trimmed = serverUrl.trim();
    if (trimmed.isEmpty) {
      syncServerMeta = null;
      notifyListeners();
      return null;
    }
    try {
      final raw = await bridge.invoke('syncGetServerMeta', {
        'serverUrl': trimmed,
        'allowInsecureHttp': allowInsecureHttp,
      });
      if (_disposed) return null;
      if (raw is Map<String, dynamic> && raw.isNotEmpty) {
        final parsed = SyncServerMetaModel.fromJson(raw);
        syncServerMeta = parsed;
        notifyListeners();
        return parsed;
      }
      return null;
    } catch (e) {
      if (!silent && !_disposed) {
        syncActionError = e.toString().replaceFirst('Exception: ', '');
        notifyListeners();
      }
      return null;
    }
  }

  Future<void> syncLogout({bool revokeDevice = true}) async {
    await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncLogout', {'revokeDevice': revokeDevice})
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      syncDevices = [];
      syncRevisions = [];
      syncRevisionsHasMore = false;
      syncRevisionsNextCursor = null;
      pendingRecoveryKey = null;
      final rawDefaults =
          await bridge.invoke('syncGetDefaults', const {})
              as Map<String, dynamic>;
      syncDefaults = SyncFormDefaultsModel.fromJson(rawDefaults);
      showNotice('已退出同步账号并清除本地令牌');
    });
  }

  Future<bool> syncLogoutAll() async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncLogoutAll', const {})
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(
        raw['status'] as Map<String, dynamic>,
      );
      syncDevices = [];
      syncRevisions = [];
      syncRevisionsHasMore = false;
      syncRevisionsNextCursor = null;
      pendingRecoveryKey = null;
      final rawDefaults =
          await bridge.invoke('syncGetDefaults', const {})
              as Map<String, dynamic>;
      syncDefaults = SyncFormDefaultsModel.fromJson(rawDefaults);
      final revokedDevices = (raw['revokedDevices'] as num?)?.toInt() ?? 0;
      return revokedDevices;
    });
    if (res != null) {
      showNotice('已退出所有设备（共吊销 $res 台设备会话）');
      return true;
    }
    return false;
  }

  Future<bool> syncChangePassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncChangePassword', {
                'currentPassword': currentPassword,
                'newPassword': newPassword,
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(
        raw['status'] as Map<String, dynamic>,
      );
      syncDevices = [];
      syncRevisions = [];
      syncRevisionsHasMore = false;
      syncRevisionsNextCursor = null;
      pendingRecoveryKey = null;
      final rawDefaults =
          await bridge.invoke('syncGetDefaults', const {})
              as Map<String, dynamic>;
      syncDefaults = SyncFormDefaultsModel.fromJson(rawDefaults);
      return true;
    });
    if (res == true) {
      showNotice('账号登录密码已修改，所有设备会话已失效，请使用新密码重新登录');
      return true;
    }
    return false;
  }

  Future<bool> syncDeleteAccount({
    required String currentPassword,
    required String confirmation,
  }) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncDeleteAccount', {
                'currentPassword': currentPassword,
                'confirmation': confirmation.trim(),
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      syncDevices = [];
      syncRevisions = [];
      syncRevisionsHasMore = false;
      syncRevisionsNextCursor = null;
      syncServerMeta = null;
      pendingRecoveryKey = null;
      final rawDefaults =
          await bridge.invoke('syncGetDefaults', const {})
              as Map<String, dynamic>;
      syncDefaults = SyncFormDefaultsModel.fromJson(rawDefaults);
      return true;
    });
    if (res == true) {
      showNotice('云端同步账号已永久注销（本地主机与配置数据已保留）');
      return true;
    }
    return false;
  }

  Future<bool> syncChangeVaultPassword({
    required String currentAccountPassword,
    required String newMasterPassword,
  }) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncChangeVaultPassword', {
                'currentAccountPassword': currentAccountPassword,
                'newMasterPassword': newMasterPassword,
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      return true;
    });
    if (res == true) {
      showNotice('保管库主密码已更新（密钥版本与恢复密钥保持不变）');
      return true;
    }
    return false;
  }

  Future<bool> syncRotateVault({
    required String currentAccountPassword,
    required String newMasterPassword,
  }) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncRotateVault', {
                'currentAccountPassword': currentAccountPassword,
                'newMasterPassword': newMasterPassword,
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(
        raw['status'] as Map<String, dynamic>,
      );
      final key = raw['recoveryKey'] as String?;
      if (key != null && key.isNotEmpty) {
        pendingRecoveryKey = key;
      }
      return true;
    });
    if (res == true) {
      showNotice('保管库密钥已轮换并重新加密云端文档，请立即备份新恢复密钥');
      unawaited(loadSyncManageData());
      return true;
    }
    return false;
  }

  Future<bool> syncDeleteVault({required String currentAccountPassword}) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncDeleteVault', {
                'currentAccountPassword': currentAccountPassword,
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      syncRevisions = [];
      syncRevisionsHasMore = false;
      syncRevisionsNextCursor = null;
      pendingRecoveryKey = null;
      return true;
    });
    if (res == true) {
      showNotice('云端加密保管库及云端同步数据已删除（本地主机与配置数据已保留）');
      return true;
    }
    return false;
  }

  Future<bool> syncCreateVault(String masterPassword) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncCreateVault', {
                'masterPassword': masterPassword,
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(
        raw['status'] as Map<String, dynamic>,
      );
      pendingRecoveryKey = raw['recoveryKey'] as String?;
      return true;
    });
    if (res == true) {
      showNotice('加密保管库已创建，请立即备份恢复密钥');
      unawaited(loadSyncManageData());
      return true;
    }
    return false;
  }

  Future<bool> syncUnlockVault(String masterPassword) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncUnlockVault', {
                'masterPassword': masterPassword,
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      return true;
    });
    if (res == true) {
      await refreshInventory();
      await refreshKnownHosts();
      showNotice('保管库已解锁并完成同步');
      unawaited(loadSyncManageData());
      return true;
    }
    return false;
  }

  Future<bool> syncRecoverVault({
    required String recoveryKey,
    String? newMasterPassword,
    String? currentAccountPassword,
  }) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncRecoverVault', {
                'recoveryKey': recoveryKey.trim(),
                if (newMasterPassword != null && newMasterPassword.isNotEmpty)
                  'newMasterPassword': newMasterPassword,
                if (currentAccountPassword != null &&
                    currentAccountPassword.isNotEmpty)
                  'currentAccountPassword': currentAccountPassword,
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      return true;
    });
    if (res == true) {
      await refreshInventory();
      await refreshKnownHosts();
      showNotice('已通过恢复密钥解锁保管库');
      unawaited(loadSyncManageData());
      return true;
    }
    return false;
  }

  Future<void> syncLockVault() async {
    await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncLockVault', const {})
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      showNotice('已立即锁定保管库并清除内存密钥');
    });
  }

  Future<void> syncNow() async {
    await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncNow', const {}) as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      await refreshInventory();
      await refreshKnownHosts();
      showNotice(
        !syncStatus.vaultUnlocked
            ? '已重新连接同步服务器，请解锁保管库'
            : syncStatus.conflicts.isEmpty
            ? '云端同步完成'
            : '检测到同步冲突，请手动选择保留版本',
      );
      unawaited(loadSyncManageData());
    });
  }

  Future<void> syncResolveConflicts(
    List<Map<String, String>> resolutions,
  ) async {
    await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncResolveConflicts', {
                'resolutions': resolutions,
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      await refreshInventory();
      await refreshKnownHosts();
      showNotice('冲突已解决并完成同步');
      unawaited(loadSyncManageData());
    });
  }

  Future<bool> syncUpdatePreferences({
    bool? autoSync,
    bool? keepSignedIn,
    String? writeMode,
    bool? syncPasswords,
    String? masterPassword,
    String? currentAccountPassword,
  }) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncUpdatePreferences', {
                'autoSync': ?autoSync,
                'keepSignedIn': ?keepSignedIn,
                'writeMode': ?writeMode,
                'syncPasswords': ?syncPasswords,
                'masterPassword': ?masterPassword,
                'currentAccountPassword': ?currentAccountPassword,
              })
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(
        raw['status'] as Map<String, dynamic>,
      );
      final rotated = raw['rotatedRecoveryKey'] as String?;
      if (rotated != null && rotated.isNotEmpty) {
        pendingRecoveryKey = rotated;
      }
      return rotated != null && rotated.isNotEmpty;
    });
    if (res != null) {
      if (res) {
        showNotice('已关闭密码同步、轮换保管库密钥并上传剥离密码后的文档，请备份新恢复密钥');
        unawaited(loadSyncManageData());
      } else if (syncPasswords == true) {
        showNotice('已开启 SSH 密码端到端加密同步并推送当前主机密码');
        unawaited(loadSyncManageData());
      }
      return true;
    }
    return false;
  }

  (List<SyncRevisionModel>, SyncRevisionPaginationModel) _parseRevisionsResult(
    dynamic raw,
  ) {
    if (raw is List<dynamic>) {
      return (
        raw
            .whereType<Map<String, dynamic>>()
            .map(SyncRevisionModel.fromJson)
            .toList(),
        const SyncRevisionPaginationModel(),
      );
    }
    if (raw is Map<String, dynamic>) {
      final items = (raw['items'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(SyncRevisionModel.fromJson)
          .toList();
      final pag = raw['pagination'] is Map<String, dynamic>
          ? SyncRevisionPaginationModel.fromJson(
              raw['pagination'] as Map<String, dynamic>,
            )
          : const SyncRevisionPaginationModel();
      return (items, pag);
    }
    return (const <SyncRevisionModel>[], const SyncRevisionPaginationModel());
  }

  Future<void> loadSyncManageData() async {
    if (!syncStatus.signedIn || _disposed) return;
    syncManageLoading = true;
    notifyListeners();
    try {
      final results = await Future.wait([
        bridge
            .invoke('syncListDevices', const {})
            .catchError((_) => const <dynamic>[]),
        bridge
            .invoke('syncListRevisions', const {'limit': 20})
            .catchError((_) => const <dynamic>[]),
      ]);
      if (_disposed) return;
      syncDevices = (results[0] as List<dynamic>)
          .whereType<Map<String, dynamic>>()
          .map(SyncDeviceModel.fromJson)
          .toList();
      final (items, pagination) = _parseRevisionsResult(results[1]);
      syncRevisions = items;
      syncRevisionsHasMore = pagination.hasMore;
      syncRevisionsNextCursor = pagination.nextBeforeRevision;
      if (syncStatus.serverUrl.isNotEmpty) {
        unawaited(
          fetchSyncServerMeta(
            syncStatus.serverUrl,
            allowInsecureHttp: syncStatus.allowInsecureHttp,
          ),
        );
      }
    } finally {
      syncManageLoading = false;
      if (!_disposed) {
        notifyListeners();
      }
    }
  }

  Future<void> loadMoreSyncRevisions() async {
    if (!syncStatus.signedIn ||
        !syncRevisionsHasMore ||
        syncRevisionsNextCursor == null ||
        syncRevisionsLoadingMore ||
        _disposed) {
      return;
    }
    syncRevisionsLoadingMore = true;
    notifyListeners();
    try {
      final raw = await bridge.invoke('syncListRevisions', {
        'limit': 20,
        'beforeRevision': syncRevisionsNextCursor,
      });
      if (_disposed) return;
      final (moreItems, pagination) = _parseRevisionsResult(raw);
      final seen = syncRevisions.map((r) => r.revision).toSet();
      syncRevisions = [
        ...syncRevisions,
        for (final item in moreItems)
          if (seen.add(item.revision)) item,
      ];
      syncRevisionsHasMore = pagination.hasMore;
      syncRevisionsNextCursor = pagination.nextBeforeRevision;
    } catch (e) {
      if (!_disposed) {
        syncActionError = e.toString().replaceFirst('Exception: ', '');
      }
    } finally {
      syncRevisionsLoadingMore = false;
      if (!_disposed) {
        notifyListeners();
      }
    }
  }

  Future<bool> syncClearRevisions() async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncClearRevisions', const {})
              as Map<String, dynamic>;
      syncRevisions = [];
      syncRevisionsHasMore = false;
      syncRevisionsNextCursor = null;
      return (raw['deletedRevisions'] as num?)?.toInt() ?? 0;
    });
    if (res != null) {
      showNotice('已清空 $res 条历史同步快照（当前云端文档不受影响）');
      return true;
    }
    return false;
  }

  Future<bool> syncRenameDevice(String deviceId, String name) async {
    final res = await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncRenameDevice', {
                'deviceId': deviceId,
                'name': name.trim(),
              })
              as List<dynamic>;
      syncDevices = raw
          .whereType<Map<String, dynamic>>()
          .map(SyncDeviceModel.fromJson)
          .toList();
      final statusRaw = await bridge.invoke('syncGetStatus', const {});
      if (statusRaw is Map<String, dynamic> && statusRaw.isNotEmpty) {
        syncStatus = SyncStatusModel.fromJson(statusRaw);
      }
      return true;
    });
    if (res == true) {
      showNotice('设备名称已更新');
      return true;
    }
    return false;
  }

  Future<void> syncRevokeDevice(String deviceId) async {
    await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncRevokeDevice', {'deviceId': deviceId})
              as List<dynamic>;
      syncDevices = raw
          .map((e) => SyncDeviceModel.fromJson(e as Map<String, dynamic>))
          .toList();
      showNotice('已吊销目标设备会话');
    });
  }

  Future<void> syncRestoreRevision(String revision) async {
    await _runSyncAction(() async {
      final raw =
          await bridge.invoke('syncRestoreRevision', {'revision': revision})
              as Map<String, dynamic>;
      syncStatus = SyncStatusModel.fromJson(raw);
      await refreshInventory();
      await refreshTunnels();
      await refreshKnownHosts();
      showNotice('已恢复至历史版本 rev-$revision');
      unawaited(loadSyncManageData());
    });
  }

  Future<AppUpdateState> checkForUpdates({bool silent = false}) async {
    if (_disposed) return _updateState;
    if (_updateState.phase == AppUpdatePhase.checking ||
        _updateState.phase == AppUpdatePhase.downloading) {
      return _updateState;
    }
    _updateState = _updateState.copyWith(
      phase: AppUpdatePhase.checking,
      clearErrorMessage: true,
    );
    notifyListeners();

    try {
      final release = await _updateService.fetchLatestRelease();
      if (_disposed) return _updateState;
      final now = DateTime.now();
      if (release == null) {
        _updateState = _updateState.copyWith(
          phase: AppUpdatePhase.upToDate,
          clearLatestRelease: true,
          clearDownloadedPath: true,
          clearErrorMessage: true,
          checkedAt: now,
        );
        notifyListeners();
        if (!silent) showNotice(strings.t('updates.noReleaseYet'));
        return _updateState;
      }

      final cmp = compareSemanticVersions(
        release.version,
        _updateService.currentVersion,
      );
      if (cmp > 0) {
        final keepReady =
            _updateState.phase == AppUpdatePhase.readyToInstall &&
            _updateState.latestRelease?.version == release.version &&
            _updateState.downloadedPath != null &&
            File(_updateState.downloadedPath!).existsSync();
        _updateState = _updateState.copyWith(
          phase: keepReady
              ? AppUpdatePhase.readyToInstall
              : AppUpdatePhase.available,
          latestRelease: release,
          clearDownloadedPath: !keepReady,
          clearErrorMessage: true,
          checkedAt: now,
        );
        notifyListeners();
        if (!silent) {
          showNotice('${strings.t('updates.foundNotice')} v${release.version}');
        }
      } else {
        _updateState = _updateState.copyWith(
          phase: AppUpdatePhase.upToDate,
          latestRelease: release,
          clearDownloadedPath: true,
          clearErrorMessage: true,
          checkedAt: now,
        );
        notifyListeners();
        if (!silent) showNotice(strings.t('updates.upToDateNotice'));
      }
      return _updateState;
    } catch (e) {
      if (_disposed) return _updateState;
      final msg = e.toString().replaceFirst('Exception: ', '');
      if (silent) {
        _updateState = _updateState.copyWith(
          phase: AppUpdatePhase.idle,
          clearErrorMessage: true,
          checkedAt: DateTime.now(),
        );
        notifyListeners();
      } else {
        _updateState = _updateState.copyWith(
          phase: AppUpdatePhase.error,
          errorMessage: msg,
          checkedAt: DateTime.now(),
        );
        notifyListeners();
        showNotice(msg);
      }
      return _updateState;
    }
  }

  Future<String?> downloadUpdate() async {
    if (_disposed) return null;
    final release = _updateState.latestRelease;
    if (release == null || _updateState.phase == AppUpdatePhase.downloading) {
      return _updateState.downloadedPath;
    }
    if (release.installerAsset == null) {
      final url = release.htmlUrl.isNotEmpty
          ? release.htmlUrl
          : updateReleasesUrl;
      await openExternalLink(url);
      return null;
    }

    final token = AppUpdateCancelToken();
    _updateCancelToken = token;
    _lastUpdateProgressNotifyMicros = 0;
    _updateState = _updateState.copyWith(
      phase: AppUpdatePhase.downloading,
      downloadedBytes: 0,
      totalBytes: release.installerAsset!.size,
      clearDownloadedPath: true,
      clearErrorMessage: true,
    );
    notifyListeners();

    try {
      final path = await _updateService.downloadInstaller(
        release,
        cancelToken: token,
        onProgress: (received, total) {
          if (_disposed || token.isCancelled) return;
          final nowMicros = DateTime.now().microsecondsSinceEpoch;
          final finished = total > 0 && received >= total;
          if (!finished &&
              nowMicros - _lastUpdateProgressNotifyMicros < 60000) {
            return;
          }
          _lastUpdateProgressNotifyMicros = nowMicros;
          _updateState = _updateState.copyWith(
            downloadedBytes: received,
            totalBytes: total > 0 ? total : _updateState.totalBytes,
          );
          notifyListeners();
        },
      );
      if (_disposed) return null;
      final downloadedFile = File(path);
      final size = downloadedFile.existsSync()
          ? downloadedFile.lengthSync()
          : _updateState.totalBytes;
      _updateState = _updateState.copyWith(
        phase: AppUpdatePhase.readyToInstall,
        downloadedPath: path,
        downloadedBytes: size,
        totalBytes: size,
        clearErrorMessage: true,
      );
      notifyListeners();
      showNotice(strings.t('updates.readyNotice'));
      return path;
    } catch (e) {
      if (_disposed) return null;
      if (token.isCancelled) {
        _updateState = _updateState.copyWith(
          phase: AppUpdatePhase.available,
          downloadedBytes: 0,
          clearDownloadedPath: true,
          clearErrorMessage: true,
        );
        notifyListeners();
        showNotice(strings.t('updates.downloadCancelled'));
        return null;
      }
      final msg = e.toString().replaceFirst('Exception: ', '');
      _updateState = _updateState.copyWith(
        phase: AppUpdatePhase.error,
        errorMessage: msg,
        clearDownloadedPath: true,
      );
      notifyListeners();
      showNotice(msg);
      return null;
    } finally {
      if (identical(_updateCancelToken, token)) {
        _updateCancelToken = null;
      }
    }
  }

  void cancelUpdateDownload() {
    _updateCancelToken?.cancel();
  }

  Future<bool> launchDownloadedUpdateInstaller() async {
    final path = _updateState.downloadedPath;
    if (path == null || path.isEmpty) return false;
    final launched = await _updateService.launchInstaller(path);
    if (!launched) {
      showNotice(strings.t('updates.launchFailed'));
    }
    return launched;
  }

  Future<void> skipAvailableUpdate() async {
    final version = _updateState.latestRelease?.version;
    if (version == null || version.isEmpty) return;
    await updatePreferences(
      preferences.copyWith(skippedUpdateVersion: version),
    );
    showNotice('${strings.t('updates.skippedNotice')} v$version');
  }

  Future<void> revealDownloadedUpdateFolder() async {
    final path = _updateState.downloadedPath;
    if (path == null || path.isEmpty) return;
    await revealTransferLocalFolder(path);
  }

  // ---- SSH Tunnels & Port Forwarding ----

  void _retireTunnel(String id, int runId) {
    _tunnelStatuses.remove(id);
    _tunnelStats.remove(id)?.dispose();
    if (runId > 0) {
      _retiredTunnelRuns[id] = runId;
      if (_retiredTunnelRuns.length > 1024) {
        _retiredTunnelRuns.remove(_retiredTunnelRuns.keys.first);
      }
    }
  }

  bool _applyTunnelStatus(TunnelStatusModel status) {
    final id = status.tunnelId;
    if (id.isEmpty) return false;
    final current = _tunnelStatuses[id];
    if (status.runId > 0 && status.runId <= (_retiredTunnelRuns[id] ?? 0)) {
      return false;
    }
    if (current != null &&
        (status.runId < current.runId ||
            (status.runId == current.runId &&
                status.revision < current.revision))) {
      return false;
    }
    if (status.ephemeral &&
        (status.state == 'stopped' || status.state == 'error')) {
      _retireTunnel(id, status.runId);
    } else {
      _tunnelStatuses[id] = status;
    }
    return true;
  }

  void _recomputeActiveTunnelCount() {
    var count = 0;
    for (final s in _tunnelStatuses.values) {
      if (s.isActive) count++;
    }
    if (_activeTunnelCount.value != count) {
      _activeTunnelCount.value = count;
    }
  }

  HostModel? hostById(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final h in hosts) {
      if (h.id == id) return h;
    }
    return null;
  }

  TunnelStatusModel? tunnelStatusFor(String tunnelId) =>
      _tunnelStatuses[tunnelId];

  List<TunnelStatusModel> get ephemeralTunnelStatuses => _tunnelStatuses.values
      .where((s) => s.ephemeral && s.state != 'stopped')
      .toList(growable: false);

  List<TunnelStatusModel> activeTunnelsForSession(String sshSessionId) =>
      _tunnelStatuses.values
          .where((s) => s.sshSessionId == sshSessionId && s.isActive)
          .toList(growable: false);

  int activeTunnelCountForPane(TerminalPaneState pane) {
    if (pane.isLocal) return 0;
    var count = 0;
    for (final s in _tunnelStatuses.values) {
      if (!s.isActive) continue;
      if (s.sshSessionId == pane.sessionId ||
          (!s.ephemeral &&
              pane.hostId != null &&
              pane.hostId!.isNotEmpty &&
              s.hostId == pane.hostId)) {
        count++;
      }
    }
    return count;
  }

  TerminalPaneState? runningSshPaneForHost(String hostId) {
    if (hostId.isEmpty) return null;
    final active = activeTab;
    for (final tab in [?active, ...tabs.where((t) => t != active)]) {
      for (final p in tab.panes) {
        if (!p.isLocal && p.hostId == hostId && p.state == 'running') {
          return p;
        }
      }
    }
    return null;
  }

  int get aggregateTunnelConnections {
    var total = 0;
    for (final s in _tunnelStatuses.values) {
      if (s.isActive) total += s.activeConnections;
    }
    return total;
  }

  int get aggregateTunnelBytesUp {
    var total = 0;
    for (final s in _tunnelStatuses.values) {
      if (s.isActive) total += s.bytesUp;
    }
    return total;
  }

  int get aggregateTunnelBytesDown {
    var total = 0;
    for (final s in _tunnelStatuses.values) {
      if (s.isActive) total += s.bytesDown;
    }
    return total;
  }

  void toggleTunnelDrawer({TerminalPaneState? pane}) {
    final showsThisPane =
        pane != null && tunnelDrawerOpen && focusedPane?.paneId == pane.paneId;
    tunnelDrawerOpen = pane == null ? !tunnelDrawerOpen : !showsThisPane;
    if (tunnelDrawerOpen) {
      sftpDrawerOpen = false;
      tmuxDrawerOpen = false;
      monitorDrawerOpen = false;
    }
    if (pane != null && tunnelDrawerOpen) {
      final prevPage = page;
      final prevTabId = activeTabId;
      page = OrbitPage.workspace;
      for (final tab in tabs) {
        if (tab.panes.any((p) => p.paneId == pane.paneId)) {
          activeTabId = tab.tabId;
          tab.focusedPaneId = pane.paneId;
          break;
        }
      }
      if (page != prevPage || activeTabId != prevTabId) _syncVisibilities();
    }
    notifyListeners();
  }

  void setTunnelDrawerWidth(double width) {
    tunnelDrawerWidth = width.clamp(320.0, 680.0);
    notifyListeners();
  }

  void toggleTmuxDrawer({TerminalPaneState? pane}) {
    final targetPane = pane ?? focusedPane;
    if (targetPane?.isLocalAgent == true) {
      showNotice('Agent 终端不支持直接附加 tmux，请切换到本地 Shell 终端');
      return;
    }
    final showsThisPane =
        pane != null && tmuxDrawerOpen && focusedPane?.paneId == pane.paneId;
    tmuxDrawerOpen = pane == null ? !tmuxDrawerOpen : !showsThisPane;
    if (tmuxDrawerOpen) {
      sftpDrawerOpen = false;
      tunnelDrawerOpen = false;
      monitorDrawerOpen = false;
    }
    if (pane != null && tmuxDrawerOpen) {
      final prevPage = page;
      final prevTabId = activeTabId;
      page = OrbitPage.workspace;
      for (final tab in tabs) {
        if (tab.panes.any((p) => p.paneId == pane.paneId)) {
          activeTabId = tab.tabId;
          tab.focusedPaneId = pane.paneId;
          break;
        }
      }
      if (page != prevPage || activeTabId != prevTabId) _syncVisibilities();
    }
    notifyListeners();
    final active = focusedPane;
    if (tmuxDrawerOpen && active != null && active.state == 'running') {
      unawaited(refreshTmuxSessions(active.sessionId));
    }
  }

  void setTmuxDrawerWidth(double width) {
    tmuxDrawerWidth = width.clamp(300.0, 680.0);
    notifyListeners();
  }

  Future<TmuxListResultModel?> refreshTmuxSessions(String sessionId) async {
    if (_disposed || _tmuxLoadingSessions.contains(sessionId)) {
      return _tmuxBySession[sessionId];
    }
    _tmuxLoadingSessions.add(sessionId);
    _tmuxErrors.remove(sessionId);
    notifyListeners();
    try {
      final raw =
          await bridge.invoke('listTmuxSessions', {'sessionId': sessionId})
              as Map<String, dynamic>;
      if (_disposed) return null;
      final parsed = TmuxListResultModel.fromJson(raw);
      _tmuxBySession[sessionId] = parsed;
      return parsed;
    } catch (e) {
      if (!_disposed) {
        _tmuxErrors[sessionId] = e.toString().replaceFirst('Exception: ', '');
      }
      return null;
    } finally {
      _tmuxLoadingSessions.remove(sessionId);
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> createTmuxSession(
    String sessionId,
    String name, {
    String? cwd,
  }) async {
    await bridge.invoke('createTmuxSession', {
      'sessionId': sessionId,
      'name': name,
      if (cwd != null && cwd.isNotEmpty) 'cwd': cwd,
    });
    showNotice('${strings.t('tmux.createdNotice')}: $name');
    await refreshTmuxSessions(sessionId);
  }

  Future<void> renameTmuxSession(
    String sessionId,
    String target,
    String newName,
  ) async {
    await bridge.invoke('renameTmuxSession', {
      'sessionId': sessionId,
      'target': target,
      'newName': newName,
    });
    showNotice('${strings.t('tmux.renamedNotice')}: $newName');
    await refreshTmuxSessions(sessionId);
  }

  Future<void> killTmuxSession(String sessionId, String target) async {
    try {
      await bridge.invoke('killTmuxSession', {
        'sessionId': sessionId,
        'target': target,
      });
      showNotice(strings.t('tmux.killedNotice'));
      await refreshTmuxSessions(sessionId);
    } catch (e) {
      showNotice(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> detachTmuxSession(String sessionId, String target) async {
    try {
      await bridge.invoke('detachTmuxSession', {
        'sessionId': sessionId,
        'target': target,
      });
      showNotice(strings.t('tmux.detachedNotice'));
      await refreshTmuxSessions(sessionId);
    } catch (e) {
      showNotice(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> openMultiplexedSshPane(
    TerminalPaneState parentPane, {
    required String title,
    String? command,
    String? tmuxTarget,
    String? tmuxWindowId,
    TmuxDestination? tmuxDestination,
    String? dockerLogsId,
    String? dockerExecId,
    String? systemdLogsUnit,
    bool splitInActiveTab = false,
    Axis splitAxis = Axis.horizontal,
  }) async {
    if (parentPane.isLocal || parentPane.state != 'running') {
      showNotice('请先等待 SSH 会话连接就绪');
      return;
    }
    final pane = TerminalPaneState(
      paneId: _nextId('pane'),
      sessionId: _nextId('mux'),
      hostId: parentPane.hostId,
      title: title,
      address: parentPane.address,
      port: parentPane.port,
      username: parentPane.username,
      cols: _lastTerminalCols,
      rows: _lastTerminalRows,
    )..tmuxDestination = tmuxDestination;
    pane.promptOnRestore = parentPane.promptOnRestore;

    final cur = activeTab;
    if (splitInActiveTab && cur != null && cur.canAddPane) {
      cur.splitAxis = splitAxis;
      cur.panes.add(pane);
      cur.focusedPaneId = pane.paneId;
    } else {
      final tab = WorkspaceTabState(
        tabId: _nextId('tab'),
        panes: [pane],
        focusedPaneId: pane.paneId,
      );
      tabs.add(tab);
      activeTabId = tab.tabId;
    }
    page = OrbitPage.workspace;
    pane.state = 'connecting';
    pane.statusMessage = '正在复用 SSH 通道打开终端...';
    _syncVisibilities();
    notifyListeners();

    final attemptSid = pane.sessionId;
    final initialSize = (pane.cols, pane.rows);
    try {
      await bridge.invoke('openMultiplexedSession', {
        'parentSessionId': parentPane.sessionId,
        'sessionId': attemptSid,
        'title': title,
        if (command != null && command.isNotEmpty) 'command': command,
        if (tmuxTarget != null && tmuxTarget.isNotEmpty)
          'tmuxTarget': tmuxTarget,
        if (tmuxWindowId != null && tmuxWindowId.isNotEmpty)
          'tmuxWindowId': tmuxWindowId,
        if (dockerLogsId != null && dockerLogsId.isNotEmpty)
          'dockerLogsId': dockerLogsId,
        if (dockerExecId != null && dockerExecId.isNotEmpty)
          'dockerExecId': dockerExecId,
        if (systemdLogsUnit != null && systemdLogsUnit.isNotEmpty)
          'systemdLogsUnit': systemdLogsUnit,
        'cols': initialSize.$1,
        'rows': initialSize.$2,
      });
      if (_disposed ||
          _findPaneById(pane.paneId) == null ||
          pane.sessionId != attemptSid) {
        return;
      }
      pane._registeredSessionId = attemptSid;
      pane._appliedSize = initialSize;
      if (pane.state != 'exited' && pane.state != 'error') {
        pane.state = 'running';
        pane.statusMessage = '';
      }
      unawaited(_syncPaneSize(pane));
      notifyListeners();
      pane._appliedVisibility = null;
      _syncVisibilities();
    } catch (e) {
      if (_disposed ||
          _findPaneById(pane.paneId) == null ||
          pane.sessionId != attemptSid) {
        return;
      }
      pane.state = 'error';
      pane.statusMessage = e.toString().replaceFirst('Exception: ', '');
      notifyListeners();
    }
  }

  // ---- Server Monitoring, Processes, Ports & Services ----

  List<String> sectionsForMonitorTab(int tabIndex) => switch (tabIndex) {
    1 => const ['overview', 'disks'],
    2 => const ['overview', 'processes'],
    3 => const ['overview', 'ports'],
    4 => const ['overview', 'services'],
    _ => const ['overview', 'disks', 'gpu'],
  };

  void toggleMonitorDrawer({TerminalPaneState? pane}) {
    final showsThisPane =
        pane != null && monitorDrawerOpen && focusedPane?.paneId == pane.paneId;
    monitorDrawerOpen = pane == null ? !monitorDrawerOpen : !showsThisPane;
    if (monitorDrawerOpen) {
      sftpDrawerOpen = false;
      tunnelDrawerOpen = false;
      tmuxDrawerOpen = false;
    }
    if (pane != null && monitorDrawerOpen) {
      final prevPage = page;
      final prevTabId = activeTabId;
      page = OrbitPage.workspace;
      for (final tab in tabs) {
        if (tab.panes.any((p) => p.paneId == pane.paneId)) {
          activeTabId = tab.tabId;
          tab.focusedPaneId = pane.paneId;
          break;
        }
      }
      if (page != prevPage || activeTabId != prevTabId) _syncVisibilities();
    }
    notifyListeners();
    _syncMonitorTimer();
    final active = focusedPane;
    if (monitorDrawerOpen &&
        active != null &&
        !active.isLocal &&
        active.state == 'running') {
      unawaited(
        refreshServerMonitor(
          active.sessionId,
          sections: sectionsForMonitorTab(monitorDrawerTab),
        ),
      );
    }
  }

  void setMonitorDrawerWidth(double width) {
    monitorDrawerWidth = width.clamp(340.0, 720.0);
    notifyListeners();
  }

  void setMonitorDrawerTab(int index) {
    final clamped = index.clamp(0, 4);
    if (monitorDrawerTab == clamped) return;
    monitorDrawerTab = clamped;
    notifyListeners();
    final active = focusedPane;
    if (active != null && !active.isLocal && active.state == 'running') {
      unawaited(
        refreshServerMonitor(
          active.sessionId,
          sections: sectionsForMonitorTab(clamped),
        ),
      );
    }
  }

  void toggleMonitorAutoRefresh() {
    monitorAutoRefresh = !monitorAutoRefresh;
    notifyListeners();
    _syncMonitorTimer();
  }

  void toggleMiniTelemetryBar() {
    showMiniTelemetryBar = !showMiniTelemetryBar;
    notifyListeners();
    _syncMonitorTimer();
  }

  void _syncMonitorTimer() {
    _monitorTimer?.cancel();
    _monitorTimer = null;
    if (_disposed || !windowVisible || page != OrbitPage.workspace) return;
    final active = focusedPane;
    if (active == null || active.isLocal || active.state != 'running') return;
    final shouldPollDrawer = monitorDrawerOpen && monitorAutoRefresh;
    final shouldPollMini =
        autoPollMiniTelemetry && showMiniTelemetryBar && monitorAutoRefresh;
    if (!shouldPollDrawer && !shouldPollMini) return;

    final interval = shouldPollDrawer
        ? const Duration(milliseconds: 2500)
        : const Duration(milliseconds: 3500);
    _monitorTimer = Timer.periodic(interval, (_) {
      if (_disposed || !windowVisible || page != OrbitPage.workspace) return;
      final cur = focusedPane;
      if (cur == null || cur.isLocal || cur.state != 'running') return;
      final secs = monitorDrawerOpen
          ? sectionsForMonitorTab(monitorDrawerTab)
          : const ['summary'];
      unawaited(refreshServerMonitor(cur.sessionId, sections: secs));
    });
  }

  Future<ServerMonitorSnapshotModel?> refreshServerMonitor(
    String sessionId, {
    List<String> sections = const ['summary'],
  }) async {
    if (_disposed || _monitorLoadingSessions.contains(sessionId)) {
      return _monitorBySession[sessionId];
    }
    _monitorLoadingSessions.add(sessionId);
    _monitorErrors.remove(sessionId);
    notifyListeners();
    try {
      final raw = await bridge.invoke('fetchServerMonitor', {
        'sessionId': sessionId,
        'sections': sections,
      });
      if (_disposed || raw is! Map<String, dynamic>) return null;
      final incoming = ServerMonitorSnapshotModel.fromJson(raw);
      final prev = _monitorBySession[sessionId];
      final merged = prev != null ? prev.mergeFrom(incoming) : incoming;
      _monitorBySession[sessionId] = merged;
      final pane = _findPaneBySessionId(sessionId);
      if (pane?.hostId != null && pane!.hostId!.isNotEmpty) {
        _monitorByHostId[pane.hostId!] = merged;
      }
      _monitorHistoryBySession
          .putIfAbsent(sessionId, MonitorHistoryBuffer.new)
          .push(merged.overview);
      _evaluateMonitorAlerts(sessionId, merged);
      return merged;
    } catch (e) {
      if (!_disposed) {
        _monitorErrors[sessionId] = e.toString().replaceFirst(
          'Exception: ',
          '',
        );
      }
      return null;
    } finally {
      _monitorLoadingSessions.remove(sessionId);
      if (!_disposed) notifyListeners();
    }
  }

  /// Evaluates every enabled rule against a freshly merged snapshot and
  /// surfaces only state transitions, so a continuous breach notifies once
  /// per cooldown window instead of on every sample.
  void _evaluateMonitorAlerts(
    String sessionId,
    ServerMonitorSnapshotModel snapshot,
  ) {
    if (!preferences.monitorAlertsEnabled) return;
    final rules = preferences.monitorAlertRules;
    if (rules.isEmpty) return;
    final pane = _findPaneBySessionId(sessionId);
    if (pane == null || pane.isLocal) return;
    final hostId = pane.hostId ?? '';
    if (hostId.isEmpty) return;

    final events = _alertEngine.evaluate(
      hostId: hostId,
      hostName: pane.title,
      sessionId: sessionId,
      snapshot: snapshot,
      rules: rules,
    );
    if (events.isEmpty) return;

    for (final event in events) {
      _alertHistory.insert(0, event);
      final metric = MonitorAlertMetric.byId(event.rule.metric);
      final unit = metric?.unit ?? '';
      final value = event.value.toStringAsFixed(unit == '%' ? 1 : 2);
      final where = event.detail.isEmpty ? '' : '（${event.detail}）';
      showNotice(
        event.resolved
            ? '${event.hostName}：${event.rule.displayName} 已恢复正常（当前 $value$unit）'
            : '${event.hostName}：${event.rule.displayName} 触发告警$where，当前 $value$unit',
      );
      onMonitorAlert?.call(event);
    }
    if (_alertHistory.length > 100) {
      _alertHistory.removeRange(100, _alertHistory.length);
    }
    notifyListeners();
  }

  /// Low-frequency polling for hosts that are connected but not focused, so
  /// background servers still raise alerts. The focused pane keeps using the
  /// faster drawer/mini-bar timer and is skipped here to avoid double probing.
  void syncMonitorAlertTimer() {
    _monitorAlertTimer?.cancel();
    _monitorAlertTimer = null;
    if (_disposed || !windowVisible || !monitorAlertsActive) return;
    final interval = Duration(seconds: preferences.monitorAlertPollSecs);
    _monitorAlertTimer = Timer.periodic(interval, (_) => _pollMonitorAlerts());
  }

  Future<void> _pollMonitorAlerts() async {
    if (_disposed || !windowVisible || !monitorAlertsActive) return;
    final focusedId = focusedPane?.sessionId;
    final seen = <String>{};
    for (final pane in allRunningPanes) {
      if (pane.isLocal) continue;
      final hostId = pane.hostId ?? '';
      if (hostId.isEmpty || !seen.add(hostId)) continue;
      if (pane.sessionId == focusedId) continue;
      if (_alertPollingSessions.contains(pane.sessionId)) continue;
      if (!preferences.monitorAlertRules.any(
        (r) => r.enabled && r.appliesTo(hostId),
      )) {
        continue;
      }
      _alertPollingSessions.add(pane.sessionId);
      try {
        await refreshServerMonitor(
          pane.sessionId,
          sections: _alertSectionsFor(hostId),
        );
      } finally {
        _alertPollingSessions.remove(pane.sessionId);
      }
    }
  }

  /// Requests only the probe sections the host's rules actually need.
  List<String> _alertSectionsFor(String hostId) {
    final metrics = preferences.monitorAlertRules
        .where((r) => r.enabled && r.appliesTo(hostId))
        .map((r) => r.metric)
        .toSet();
    final sections = <String>{'summary'};
    if (metrics.contains('diskPercent') || metrics.contains('inodePercent')) {
      sections.add('disks');
    }
    if (metrics.contains('failedServices') ||
        metrics.contains('stoppedContainers')) {
      sections.add('services');
    }
    if (metrics.contains('gpuPercent')) sections.add('gpu');
    return sections.toList();
  }

  Future<void> saveMonitorAlertRule(MonitorAlertRule rule) async {
    final rules = [...preferences.monitorAlertRules];
    final idx = rules.indexWhere((r) => r.id == rule.id);
    if (idx >= 0) {
      rules[idx] = rule;
    } else {
      rules.add(rule);
    }
    await updatePreferences(preferences.copyWith(monitorAlertRules: rules));
    _alertEngine.pruneRules(rules);
    syncMonitorAlertTimer();
    notifyListeners();
  }

  Future<void> deleteMonitorAlertRule(String ruleId) async {
    final rules =
        preferences.monitorAlertRules.where((r) => r.id != ruleId).toList();
    await updatePreferences(preferences.copyWith(monitorAlertRules: rules));
    _alertEngine.pruneRules(rules);
    syncMonitorAlertTimer();
    notifyListeners();
  }

  Future<void> killRemoteProcess(
    String sessionId,
    int pid, {
    bool force = false,
  }) async {
    try {
      await bridge.invoke('killRemoteProcess', {
        'sessionId': sessionId,
        'pid': pid,
        'force': force,
      });
      showNotice(force ? '已发送 SIGKILL 至 PID $pid' : '已发送 SIGTERM 至 PID $pid');
      await refreshServerMonitor(
        sessionId,
        sections: const ['overview', 'processes'],
      );
    } catch (e) {
      showNotice(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> controlDockerContainer(
    String sessionId,
    String containerId,
    String action,
  ) async {
    try {
      await bridge.invoke('controlDockerContainer', {
        'sessionId': sessionId,
        'containerId': containerId,
        'action': action,
      });
      showNotice('已执行 docker $action');
      await refreshServerMonitor(
        sessionId,
        sections: const ['overview', 'services'],
      );
    } catch (e) {
      showNotice(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> openDockerLogs(
    TerminalPaneState pane,
    String containerId,
    String containerName,
  ) async {
    await openMultiplexedSshPane(
      pane,
      title: 'docker logs · $containerName',
      dockerLogsId: containerId,
      splitInActiveTab: activeTab?.canAddPane == true,
    );
  }

  Future<void> openDockerShell(
    TerminalPaneState pane,
    String containerId,
    String containerName,
  ) async {
    await openMultiplexedSshPane(
      pane,
      title: 'docker exec · $containerName',
      dockerExecId: containerId,
      splitInActiveTab: activeTab?.canAddPane == true,
    );
  }

  Future<void> controlSystemdService(
    String sessionId,
    String unit,
    String action,
  ) async {
    try {
      await bridge.invoke('controlSystemdService', {
        'sessionId': sessionId,
        'unit': unit,
        'action': action,
      });
      showNotice('已执行 systemctl $action $unit');
      await refreshServerMonitor(
        sessionId,
        sections: const ['overview', 'services'],
      );
    } catch (e) {
      showNotice(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> openSystemdLogs(TerminalPaneState pane, String unit) async {
    await openMultiplexedSshPane(
      pane,
      title: 'logs · $unit',
      systemdLogsUnit: unit,
      splitInActiveTab: activeTab?.canAddPane == true,
    );
  }

  Future<void> forwardListeningPort(
    TerminalPaneState pane,
    ListeningPortModel port,
  ) async {
    final normalizedAddr = normalizeSshHost(port.address);
    final destHost =
        (normalizedAddr.isEmpty ||
            normalizedAddr == '0.0.0.0' ||
            normalizedAddr == '::' ||
            normalizedAddr == '*')
        ? '127.0.0.1'
        : normalizedAddr;
    final label = port.process.isNotEmpty
        ? '${port.process}:${port.port}'
        : 'Port ${port.port}';
    final ok = await startEphemeralTunnel(
      sshSessionId: pane.sessionId,
      ruleInput: {
        'name': label,
        'type': 'L',
        'listenHost': '127.0.0.1',
        'listenPort': port.port,
        'destHost': destHost,
        'destPort': port.port,
        'autoReconnect': false,
      },
    );
    if (ok) {
      toggleTunnelDrawer(pane: pane);
    }
  }

  // ---- SSH Private Key Vault & ~/.ssh/config Import ----

  Future<void> refreshSshKeys() async {
    try {
      final raw = await bridge.invoke('listSshKeys', const {});
      if (_disposed || raw is! List) return;
      sshKeys = raw
          .whereType<Map<String, dynamic>>()
          .map(SshKeyMetaModel.fromJson)
          .toList();
      notifyListeners();
    } catch (_) {
      // Non-fatal refresh error.
    }
  }

  Future<SshKeyMetaModel> saveSshKey({
    String? id,
    required String name,
    String? privateKeyPem,
    String? passphrase,
    bool clearPassphrase = false,
    String notes = '',
  }) async {
    final raw =
        await bridge.invoke('saveSshKey', {
              if (id != null && id.isNotEmpty) 'id': id,
              'name': name,
              if (privateKeyPem != null && privateKeyPem.isNotEmpty)
                'privateKeyPem': privateKeyPem,
              if (passphrase != null && passphrase.isNotEmpty)
                'passphrase': passphrase,
              'clearPassphrase': clearPassphrase,
              'notes': notes,
            })
            as Map<String, dynamic>;
    final saved = SshKeyMetaModel.fromJson(raw);
    await refreshSshKeys();
    showNotice('已保存 SSH 私钥：${saved.name}');
    return saved;
  }

  Future<SshKeyMetaModel> generateSshKey({
    required String name,
    String? passphrase,
    String? comment,
    String notes = '',
  }) async {
    final raw =
        await bridge.invoke('generateSshKey', {
              'name': name,
              if (passphrase != null && passphrase.isNotEmpty)
                'passphrase': passphrase,
              if (comment != null && comment.isNotEmpty) 'comment': comment,
              'notes': notes,
            })
            as Map<String, dynamic>;
    final saved = SshKeyMetaModel.fromJson(raw);
    await refreshSshKeys();
    showNotice('已生成 Ed25519 密钥对：${saved.name}');
    return saved;
  }

  Future<void> deleteSshKey(String id) async {
    await bridge.invoke('deleteSshKey', {'id': id});
    await refreshSshKeys();
    await refreshInventory();
    showNotice('已删除 SSH 私钥');
  }

  Future<SshConfigScanResultModel> scanSshConfig({String? path}) async {
    final raw =
        await bridge.invoke('scanSshConfig', {
              if (path != null && path.isNotEmpty) 'path': path,
            })
            as Map<String, dynamic>;
    return SshConfigScanResultModel.fromJson(raw);
  }

  Future<Map<String, dynamic>> importSshConfig({
    required List<SshConfigCandidateModel> entries,
    bool importKeys = true,
    String? group,
  }) async {
    final raw =
        await bridge.invoke('importSshConfig', {
              'entries': entries.map((e) => e.toJson()).toList(),
              'importKeys': importKeys,
              if (group != null && group.isNotEmpty) 'group': group,
            })
            as Map<String, dynamic>;
    await refreshInventory();
    await refreshSshKeys();
    final h = (raw['importedHosts'] as num?)?.toInt() ?? 0;
    final k = (raw['importedKeys'] as num?)?.toInt() ?? 0;
    final j = (raw['linkedJumps'] as num?)?.toInt() ?? 0;
    final warnings = (raw['keyWarnings'] as List<dynamic>? ?? const [])
        .map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList();
    final summary = '导入完成：$h 台主机 · $k 把私钥 · $j 条跳板机关联';
    if (warnings.isEmpty) {
      showNotice(summary);
    } else {
      final detail = warnings.take(2).join('；');
      final more = warnings.length > 2 ? '（另有 ${warnings.length - 2} 项）' : '';
      showNotice('$summary。$detail$more');
    }
    return raw;
  }

  // ---- Snippets, Broadcast Input, Recording & SFTP Auto-Follow CWD ----

  Future<void> refreshSnippets() async {
    try {
      final raw = await bridge.invoke('listSnippets', const {});
      if (_disposed || raw is! List) return;
      snippets = raw
          .whereType<Map<String, dynamic>>()
          .map(SnippetModel.fromJson)
          .toList();
      notifyListeners();
    } catch (_) {}
  }

  Future<SnippetModel> saveSnippet({
    String? id,
    required String name,
    String group = '',
    required String command,
    String description = '',
    bool autoExecute = false,
    bool favorite = false,
  }) async {
    final raw =
        await bridge.invoke('saveSnippet', {
              if (id != null && id.isNotEmpty) 'id': id,
              'name': name,
              'group': group,
              'command': command,
              'description': description,
              'autoExecute': autoExecute,
              'favorite': favorite,
            })
            as Map<String, dynamic>;
    final saved = SnippetModel.fromJson(raw);
    await refreshSnippets();
    showNotice('已保存命令片段：${saved.name}');
    return saved;
  }

  Future<void> deleteSnippet(String id) async {
    await bridge.invoke('deleteSnippet', {'id': id});
    await refreshSnippets();
    showNotice('已删除命令片段');
  }

  Future<void> executeSnippetRendered(
    SnippetModel snippet,
    String renderedCommand, {
    String? sessionId,
  }) async {
    final target = sessionId != null
        ? _findPaneBySessionId(sessionId)
        : focusedPane;
    if (target == null || target.state != 'running') {
      showNotice('请先打开并选中一个运行中的终端会话');
      return;
    }
    final payload = snippet.autoExecute
        ? '$renderedCommand\r'
        : renderedCommand;
    await sendInput(target.sessionId, payload);
    page = OrbitPage.workspace;
    notifyListeners();
    showNotice(
      snippet.autoExecute
          ? '已执行片段：${snippet.name}'
          : '已填入片段：${snippet.name}（请核对后回车）',
    );
  }

  void toggleBroadcastMode({TerminalPaneState? triggerPane}) {
    if (broadcastEnabled) {
      disableBroadcastMode();
      return;
    }
    final running = allRunningPanes;
    if (running.isEmpty) {
      showNotice('当前没有运行中的终端会话可开启广播');
      return;
    }
    broadcastSessionIds.clear();
    final tabPanes =
        activeTab?.panes.where((p) => p.state == 'running').toList() ??
        const [];
    if (tabPanes.length >= 2) {
      broadcastSessionIds.addAll(tabPanes.map((p) => p.sessionId));
    } else {
      broadcastSessionIds.addAll(running.map((p) => p.sessionId));
    }
    if (triggerPane != null && triggerPane.state == 'running') {
      broadcastSessionIds.add(triggerPane.sessionId);
    }
    broadcastEnabled = true;
    showNotice('已开启广播输入：同步发送至 ${broadcastSessionIds.length} 个终端');
    notifyListeners();
  }

  void toggleBroadcastSession(String sessionId) {
    if (broadcastSessionIds.contains(sessionId)) {
      broadcastSessionIds.remove(sessionId);
      if (broadcastSessionIds.isEmpty) {
        broadcastEnabled = false;
      }
    } else {
      broadcastSessionIds.add(sessionId);
      broadcastEnabled = true;
    }
    notifyListeners();
  }

  void disableBroadcastMode() {
    if (!broadcastEnabled && broadcastSessionIds.isEmpty) return;
    broadcastEnabled = false;
    broadcastSessionIds.clear();
    showNotice('已关闭广播输入');
    notifyListeners();
  }

  Future<RecordingStatusModel?> startSessionRecording(
    String sessionId, {
    required String path,
    String format = 'cast',
    String? title,
  }) async {
    try {
      final raw =
          await bridge.invoke('startSessionRecording', {
                'sessionId': sessionId,
                'path': path,
                'format': format,
                if (title != null && title.isNotEmpty) 'title': title,
              })
              as Map<String, dynamic>;
      final status = RecordingStatusModel.fromJson(raw);
      _recordingsBySession[sessionId] = status;
      showNotice('开始录制会话 → $path');
      notifyListeners();
      return status;
    } catch (e) {
      showNotice(e.toString().replaceFirst('Exception: ', ''));
      return null;
    }
  }

  Future<RecordingStatusModel?> stopSessionRecording(String sessionId) async {
    try {
      final raw = await bridge.invoke('stopSessionRecording', {
        'sessionId': sessionId,
      });
      _recordingsBySession.remove(sessionId);
      notifyListeners();
      if (raw is Map<String, dynamic>) {
        final status = RecordingStatusModel.fromJson(raw);
        showNotice('录制已保存：${status.path}');
        return status;
      }
      showNotice('已停止会话录制');
      return null;
    } catch (e) {
      _recordingsBySession.remove(sessionId);
      notifyListeners();
      showNotice(e.toString().replaceFirst('Exception: ', ''));
      return null;
    }
  }

  void toggleSftpAutoFollowCwd() {
    sftpAutoFollowCwd = !sftpAutoFollowCwd;
    _lastAutoFollowedCwd = null;
    notifyListeners();
    if (sftpAutoFollowCwd) {
      showNotice('已开启 SFTP 自动跟随终端当前目录');
      unawaited(syncSftpDrawerWithTerminalCwd());
    } else {
      _cwdFollowTimer?.cancel();
      showNotice('已关闭 SFTP 自动跟随目录');
    }
  }

  Future<void> _pollTerminalCwdForSftp(String sshId) async {
    try {
      final raw =
          await bridge.invoke('getTerminalWorkingDir', {'sessionId': sshId})
              as Map<String, dynamic>;
      if (_disposed || !sftpAutoFollowCwd || activeSftpSshSessionId != sshId) {
        return;
      }
      final cwd = (raw['cwd'] as String?)?.trim();
      if (cwd != null &&
          cwd.isNotEmpty &&
          cwd != sftpPath &&
          cwd != _lastAutoFollowedCwd) {
        _lastAutoFollowedCwd = cwd;
        await refreshSftp(path: cwd);
      }
    } catch (_) {}
  }

  Future<void> attachTmuxSession(
    TerminalPaneState sourcePane,
    TmuxSessionModel session, {
    TmuxWindowModel? window,
    TmuxAttachMode mode = TmuxAttachMode.newTab,
  }) async {
    if (sourcePane.isLocalAgent ||
        (sourcePane.adapterProfile?.kind == 'agent' &&
            mode == TmuxAttachMode.currentPane)) {
      showNotice('Agent 终端不支持在当前进程附加 tmux，请打开独立 Shell 终端');
      return;
    }
    final target = session.id.isNotEmpty ? session.id : session.name;
    final destination = TmuxDestination(session.name, window?.index);
    final label = window != null
        ? 'tmux:${session.name}/${window.name}'
        : 'tmux:${session.name}';
    if (mode == TmuxAttachMode.currentPane || sourcePane.isLocal) {
      String quote(String v) => "'${v.replaceAll("'", r"'\''")}'";
      final qTarget = quote(target);
      final cmd = window != null
          ? 'tmux select-window -t ${quote(window.id)} 2>/dev/null; '
                'if [ -n "\$TMUX" ]; then tmux switch-client -t $qTarget; '
                'else tmux attach-session -t $qTarget; fi\r'
          : 'if [ -n "\$TMUX" ]; then tmux switch-client -t $qTarget; '
                'else tmux attach-session -t $qTarget; fi\r';
      sourcePane.tmuxDestination = destination;
      await sendInput(sourcePane.sessionId, cmd);
      showNotice('已进入 $label');
      return;
    }

    final split =
        mode == TmuxAttachMode.splitHorizontal ||
        mode == TmuxAttachMode.splitVertical;
    final axis = mode == TmuxAttachMode.splitVertical
        ? Axis.vertical
        : Axis.horizontal;
    await openMultiplexedSshPane(
      sourcePane,
      title: '${sourcePane.title} · $label',
      tmuxTarget: target,
      tmuxDestination: destination,
      tmuxWindowId: window?.id,
      splitInActiveTab: split,
      splitAxis: axis,
    );
  }

  Future<void> refreshTunnels() async {
    try {
      final refresh = ++_tunnelRefresh;
      final before = Map.of(_tunnelStatuses);
      final rawRules =
          await bridge.invoke('listTunnels', const {}) as List<dynamic>;
      final rawStatuses =
          await bridge.invoke('listTunnelStatuses', const {}) as List<dynamic>;
      if (_disposed || refresh != _tunnelRefresh) return;
      tunnels = rawRules
          .whereType<Map<String, dynamic>>()
          .map(TunnelRuleModel.fromJson)
          .toList();
      final seen = <String>{};
      for (final raw in rawStatuses.whereType<Map<String, dynamic>>()) {
        final status = TunnelStatusModel.fromJson(raw);
        seen.add(status.tunnelId);
        _applyTunnelStatus(status);
      }
      for (final entry in before.entries) {
        if (!seen.contains(entry.key) &&
            identical(entry.value, _tunnelStatuses[entry.key])) {
          _retireTunnel(entry.key, entry.value.runId);
        }
      }
      final validIds = tunnels.map((t) => t.id).toSet();
      for (final id
          in _tunnelStats.keys
              .where(
                (id) =>
                    !validIds.contains(id) && !_tunnelStatuses.containsKey(id),
              )
              .toList()) {
        _tunnelStats.remove(id)?.dispose();
      }
      _recomputeActiveTunnelCount();
      notifyListeners();
    } catch (_) {
      // Non-fatal refresh error.
    }
  }

  Future<TunnelRuleModel> saveTunnel(Map<String, dynamic> input) async {
    final raw =
        await bridge.invoke('saveTunnel', input) as Map<String, dynamic>;
    final saved = TunnelRuleModel.fromJson(raw);
    await refreshTunnels();
    showNotice(strings.t('tunnels.savedNotice'));
    return saved;
  }

  Future<void> deleteTunnel(String id) async {
    await bridge.invoke('deleteTunnel', {'id': id});
    _retireTunnel(id, _tunnelStatuses[id]?.runId ?? 0);
    _recomputeActiveTunnelCount();
    await refreshTunnels();
    showNotice(strings.t('tunnels.deletedNotice'));
  }

  Future<bool> startTunnel(
    TunnelRuleModel rule, {
    String? sshSessionId,
    String? passwordOverride,
    bool shareConnection = false,
  }) async {
    final sid = sshSessionId?.trim();
    final useMultiplex = sid != null && sid.isNotEmpty;
    if (useMultiplex && _findPaneBySessionId(sid)?.hostId != rule.hostId) {
      showNotice(strings.t('tunnels.hostMismatch'));
      return false;
    }
    if (!useMultiplex) {
      final host = hostById(rule.hostId);
      if (host == null) {
        showNotice(strings.t('tunnels.missingHost'));
        return false;
      }
      if (host.auth == 'password' &&
          !host.hasPassword &&
          passwordOverride == null) {
        pendingPassword = PasswordPromptRequest(
          title: '隧道 · ${rule.name}',
          subtitle: formatUserHostPort(host.username, host.address, host.port),
          hostId: host.id,
          address: host.address,
          port: host.port,
          username: host.username,
          tunnelId: rule.id,
        );
        notifyListeners();
        return false;
      }
    }

    try {
      final raw =
          await bridge.invoke('startTunnel', {
                'tunnelId': rule.id,
                if (useMultiplex) 'sshSessionId': sid,
                if (!useMultiplex && shareConnection) 'shareConnection': true,
                if (passwordOverride != null && passwordOverride.isNotEmpty)
                  'password': passwordOverride,
              })
              as Map<String, dynamic>;
      if (_disposed) return false;
      final status = TunnelStatusModel.fromJson(raw);
      if (!_applyTunnelStatus(status)) return false;
      _recomputeActiveTunnelCount();
      notifyListeners();
      if (!status.isRunning) {
        if (status.state == 'reconnecting') {
          showNotice(
            status.message ?? strings.t('tunnels.status.reconnecting'),
          );
        }
        return false;
      }
      showNotice(
        '${strings.t('tunnels.startedNotice')}：${rule.name} (${status.listenEndpoint})',
      );
      return true;
    } catch (e) {
      if (!_disposed) {
        final msg = e.toString().replaceFirst('Exception: ', '');
        if (!msg.contains('已取消')) {
          showNotice(msg);
        }
      }
      return false;
    }
  }

  Future<bool> startEphemeralTunnel({
    required String sshSessionId,
    required Map<String, dynamic> ruleInput,
  }) async {
    final hostId = (ruleInput['hostId'] as String?)?.trim();
    if (hostId != null &&
        hostId.isNotEmpty &&
        _findPaneBySessionId(sshSessionId)?.hostId != hostId) {
      showNotice(strings.t('tunnels.hostMismatch'));
      return false;
    }
    try {
      final raw =
          await bridge.invoke('startTunnel', {
                'sshSessionId': sshSessionId,
                'rule': ruleInput,
              })
              as Map<String, dynamic>;
      if (_disposed) return false;
      final status = TunnelStatusModel.fromJson(raw);
      if (!_applyTunnelStatus(status)) return false;
      _recomputeActiveTunnelCount();
      notifyListeners();
      showNotice(
        '${strings.t('tunnels.startedNotice')}：${status.name} (${status.listenEndpoint})',
      );
      return true;
    } catch (e) {
      if (!_disposed) {
        showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
      return false;
    }
  }

  Future<void> stopTunnel(String tunnelId) async {
    try {
      final raw =
          await bridge.invoke('stopTunnel', {'tunnelId': tunnelId})
              as Map<String, dynamic>;
      if (_disposed) return;
      final status = TunnelStatusModel.fromJson(raw);
      if (!_applyTunnelStatus(status)) return;
      _recomputeActiveTunnelCount();
      notifyListeners();
      showNotice(status.message ?? strings.t('tunnels.stoppedNotice'));
    } catch (e) {
      if (!_disposed) {
        showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> stopAllTunnels({String? sshSessionId}) async {
    try {
      await bridge.invoke('stopAllTunnels', {
        if (sshSessionId != null && sshSessionId.isNotEmpty)
          'sshSessionId': sshSessionId,
      });
      await refreshTunnels();
      if (!_disposed) {
        showNotice(strings.t('tunnels.stoppedAllNotice'));
      }
    } catch (e) {
      if (!_disposed) {
        showNotice(e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _updateCancelToken?.cancel();
    _updateCancelToken = null;
    _noticeTimer?.cancel();
    _monitorTimer?.cancel();
    _monitorAlertTimer?.cancel();
    _cwdFollowTimer?.cancel();
    _clipboardSaveTimer?.cancel();
    _clipboardSyncTimer?.cancel();
    _eventSub?.cancel();
    for (final timer in _uploadRefreshTimers.values) {
      timer.cancel();
    }
    _uploadRefreshTimers.clear();
    _releaseAllExternalEditWatches();
    _transferNotifyTimer?.cancel();
    _transferUpdates.dispose();
    _activeTransferCount.dispose();
    _activeTunnelCount.dispose();
    _tunnelTotals.dispose();
    for (final stats in _tunnelStats.values) {
      stats.dispose();
    }
    _tunnelStats.clear();
    for (final tab in tabs) {
      for (final p in tab.panes) {
        _panesBySession.remove(p.sessionId);
        p.dispose();
      }
    }
    bridge.dispose();
    super.dispose();
  }
}
