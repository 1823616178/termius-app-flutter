import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:path/path.dart' as p;
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'theme/flutter_material.dart';
import 'bridge/orbit_bridge.dart';
import 'models/clipboard_entry.dart';
import 'models/orbit_models.dart';
import 'state/monitor_alert_engine.dart';
import 'state/workbench_controller.dart';
import 'theme/orbit_font_bundle.dart';
import 'theme/orbit_theme.dart';
import 'utils/app_update_service.dart';
import 'utils/display_corner_insets.dart';
import 'utils/platform_file_io.dart';
import 'widgets/cast_replay_page.dart';
import 'widgets/clipboard_history_page.dart';
import 'widgets/command_handbook_page.dart';
import 'widgets/command_palette.dart';
import 'widgets/dialogs.dart';
import 'widgets/host_sidebar.dart';
import 'widgets/hosts_page.dart';
import 'widgets/identities_page.dart';
import 'widgets/local_shell_picker.dart';
import 'widgets/nav_rail.dart';
import 'widgets/orbit_ui.dart';
import 'widgets/settings_page.dart';
import 'widgets/sftp_page.dart';
import 'widgets/saved_workspaces.dart';
import 'widgets/split_workspace.dart';
import 'widgets/ssh_connecting_3d.dart';
import 'widgets/sync_page.dart';
import 'widgets/title_bar.dart';
import 'widgets/tunnels_page.dart';
import 'widgets/workspace_drag.dart';
import 'widgets/workspace_tabs.dart';

Future<void> _configureMobileSystemUi() async {
  if (Platform.isAndroid) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      systemNavigationBarIconBrightness: Brightness.light,
    ),
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (isDesktopPlatform) {
    await windowManager.ensureInitialized();
    const options = WindowOptions(
      size: Size(1340, 860),
      minimumSize: Size(960, 620),
      center: true,
      backgroundColor: Color(0xFF080B0A),
      titleBarStyle: TitleBarStyle.hidden,
      title: '剑来',
    );
    await windowManager.waitUntilReadyToShow(options, () async {
      await windowManager.setPreventClose(true);
      await windowManager.show();
      await windowManager.focus();
    });
  } else {
    await _configureMobileSystemUi();
  }

  final bridge = OrbitBridge.open();
  final controller = WorkbenchController(
    bridge,
    fontBundle: OrbitFontBundle(),
    autoPollMiniTelemetry: true,
  );
  runApp(
    GraphiteOrbitApp(controller: controller, autoCheckUpdatesOnStartup: true),
  );
}

class GraphiteOrbitApp extends StatefulWidget {
  const GraphiteOrbitApp({
    super.key,
    required this.controller,
    this.autoCheckUpdatesOnStartup = false,
  });

  final WorkbenchController controller;
  final bool autoCheckUpdatesOnStartup;

  @override
  State<GraphiteOrbitApp> createState() => _GraphiteOrbitAppState();
}

class _GraphiteOrbitAppState extends State<GraphiteOrbitApp>
    with WindowListener, TrayListener, WidgetsBindingObserver {
  static const _androidDisplayChannel = MethodChannel(
    'com.graphite.orbit/android_display',
  );
  static const _singleInstanceChannel = MethodChannel(
    'com.graphite.orbit/single_instance',
  );

  final GlobalKey<ScaffoldState> _mobileScaffoldKey =
      GlobalKey<ScaffoldState>();
  late final _workspaceDrag = WorkspaceDrag(widget.controller);
  bool _quitting = false;
  bool _trayReady = false;
  bool _updatingTrayMenu = false;
  bool _resizingSidebar = false;
  bool _windowMaximized = false;
  bool _windowFullScreen = false;
  (int, int, int)? _trayMenuCounts;
  String _trayTooltip = '剑来';
  Timer? _trayAlertResetTimer;
  int _trayMenuAlertCount = 0;
  String? _panelSelection;
  bool _panelSelectionChanged = false;
  bool _panelPrimaryPointerDown = false;
  DisplayCornerInsets _displayCornerInsets = DisplayCornerInsets.zero;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addEarlyKeyEventHandler(_handleDragEscape);
    if (isDesktopPlatform) {
      windowManager.addListener(this);
      trayManager.addListener(this);
      _singleInstanceChannel.setMethodCallHandler(_handleSingleInstanceCall);
    } else if (Platform.isAndroid) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(_refreshDisplayCornerInsets()),
      );
    }
    widget.controller.clipboardWriter ??= (text) =>
        Clipboard.setData(ClipboardData(text: text));
    widget.controller.addListener(_onControllerChanged);
    widget.controller.activeTransferCountListenable.addListener(
      _onTransferCountChanged,
    );
    widget.controller.activeTunnelCountListenable.addListener(
      _onTransferCountChanged,
    );
    widget.controller.onMonitorAlert = _onMonitorAlert;
    unawaited(_initApp());
  }

  @override
  void didChangeMetrics() {
    if (Platform.isAndroid) {
      unawaited(_refreshDisplayCornerInsets());
    }
  }

  Future<void> _refreshDisplayCornerInsets() async {
    if (!Platform.isAndroid || !mounted) return;
    try {
      final raw = await _androidDisplayChannel
          .invokeMethod<Map<dynamic, dynamic>>('getRoundedCornerInsets');
      if (raw == null || !mounted) return;
      final next = DisplayCornerInsets.fromMap(raw);
      if (next != _displayCornerInsets) {
        setState(() => _displayCornerInsets = next);
      }
    } catch (_) {
      // Fall back to default mobile safe insets when the platform channel is absent.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!isDesktopPlatform) {
      if (state == AppLifecycleState.resumed) {
        unawaited(_configureMobileSystemUi());
      }
      if (state != AppLifecycleState.resumed) _workspaceDrag.cancel();
      widget.controller.setWindowVisible(state == AppLifecycleState.resumed);
      if (state == AppLifecycleState.paused ||
          state == AppLifecycleState.detached) {
        unawaited(widget.controller.flushPreferences());
      }
    }
  }

  Future<dynamic> _handleSingleInstanceCall(MethodCall call) async {
    if (call.method == 'activate') {
      await _restoreFromTray();
    }
    return null;
  }

  Future<void> _initApp() async {
    await widget.controller.initialize();
    if (mounted &&
        !_quitting &&
        widget.autoCheckUpdatesOnStartup &&
        widget.controller.preferences.autoCheckUpdates) {
      unawaited(widget.controller.checkForUpdates(silent: true));
    }
    await _initTray();
  }

  Future<void> _initTray() async {
    if (!mounted || _quitting) return;
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) return;
    var iconRequested = false;
    try {
      final exeDir = p.dirname(Platform.resolvedExecutable);
      final candidates = Platform.isWindows
          ? [
              p.join(exeDir, 'app_icon.ico'),
              'windows/runner/resources/app_icon.ico',
            ]
          : [
              p.join(exeDir, 'app_icon.png'),
              if (Platform.isLinux)
                '/usr/share/icons/hicolor/256x256/apps/com.graphite.orbit.graphite_orbit.png',
              'macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png',
              'assets/icon.png',
            ];
      final iconPath = candidates
          .where((c) => File(c).existsSync())
          .firstOrNull;
      if (iconPath == null) return;
      iconRequested = true;
      await trayManager.setIcon(
        Platform.isMacOS ? iconPath : File(iconPath).absolute.path,
      );
      if (Platform.isWindows || Platform.isMacOS) {
        await trayManager.setToolTip(_trayTooltip);
      }
      await _writeTrayMenu(_activityCounts);
      if (!mounted || _quitting) {
        await _destroyTray();
        return;
      }
      _trayReady = true;
      await _refreshTrayMenu();
    } catch (_) {
      if (iconRequested) await _destroyTray();
    }
  }

  (int, int, int) get _activityCounts => (
    widget.controller.activeSessionCount,
    widget.controller.activeTransferCount,
    widget.controller.activeTunnelCount,
  );

  Future<void> _refreshTrayMenu() async {
    if (!_trayReady || _updatingTrayMenu || _quitting) return;
    _updatingTrayMenu = true;
    try {
      while (mounted && !_quitting) {
        final counts = _activityCounts;
        if (counts == _trayMenuCounts && _alertCount == _trayMenuAlertCount) {
          break;
        }
        await _writeTrayMenu(counts);
      }
    } catch (_) {
      // Retry the menu update on the next state change.
    } finally {
      _updatingTrayMenu = false;
    }
  }

  Future<void> _writeTrayMenu((int, int, int) counts) async {
    final (sessions, transfers, tunnels) = counts;
    await trayManager.setContextMenu(
      Menu(
        items: [
          MenuItem(key: 'show', label: '显示 剑来'),
          MenuItem.separator(),
          MenuItem(
            key: 'status',
            label: '活动会话: $sessions · 隧道: $tunnels · SFTP: $transfers'
                '${_alertCount == 0 ? '' : ' · 告警: $_alertCount'}',
            disabled: true,
          ),
          MenuItem.separator(),
          MenuItem(key: 'hosts', label: '主机管理'),
          MenuItem(key: 'sftp', label: 'SFTP 文件中心'),
          MenuItem(key: 'tunnels', label: 'SSH 隧道转发'),
          MenuItem(key: 'sync', label: '云同步与密码库'),
          MenuItem(key: 'settings', label: '设置'),
          MenuItem.separator(),
          MenuItem(key: 'quit', label: '彻底退出'),
        ],
      ),
    );
    _trayMenuCounts = counts;
    _trayMenuAlertCount = _alertCount;
  }

  int get _alertCount => widget.controller.activeMonitorAlerts.length;

  /// Surfaces a breach through the tray tooltip so a minimized window still
  /// reports it. No extra native dependency: `tray_manager` already ships
  /// `setToolTip`, and the in-app notice bar carries the full text.
  void _onMonitorAlert(MonitorAlertEvent event) {
    if (!mounted || _quitting) return;
    unawaited(_refreshTrayMenu());
    if (!widget.controller.preferences.monitorAlertsNotify) return;
    if (!_trayReady || (!Platform.isWindows && !Platform.isMacOS)) return;
    final metric = MonitorAlertMetric.byId(event.rule.metric);
    final unit = metric?.unit ?? '';
    final value = event.value.toStringAsFixed(unit == '%' ? 1 : 2);
    final label = event.rule.label.trim().isNotEmpty
        ? event.rule.label.trim()
        : event.rule.displayName;
    _trayAlertResetTimer?.cancel();
    _trayTooltip = event.resolved
        ? '剑来 · ${event.hostName} $label 已恢复（$value$unit）'
        : '剑来 · 告警 ${event.hostName} $label（$value$unit）';
    unawaited(_applyTrayTooltip());
    _trayAlertResetTimer = Timer(const Duration(seconds: 20), () {
      _trayTooltip = _alertCount == 0 ? '剑来' : '剑来 · 告警 $_alertCount 项';
      unawaited(_applyTrayTooltip());
    });
  }

  Future<void> _applyTrayTooltip() async {
    if (!_trayReady || _quitting) return;
    try {
      await trayManager.setToolTip(_trayTooltip);
    } catch (_) {
      // Tooltip support varies per platform; alerts stay visible in-app.
    }
  }

  Future<void> _destroyTray() async {
    _trayReady = false;
    try {
      await trayManager.destroy();
    } catch (_) {
      // Window controls remain usable when the tray plugin is unavailable.
    }
  }

  void _onTransferCountChanged() {
    unawaited(_refreshTrayMenu());
  }

  void _onControllerChanged() {
    unawaited(_refreshTrayMenu());
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    FocusManager.instance.removeEarlyKeyEventHandler(_handleDragEscape);
    _workspaceDrag.dispose();
    if (isDesktopPlatform) {
      _singleInstanceChannel.setMethodCallHandler(null);
      windowManager.removeListener(this);
      trayManager.removeListener(this);
    }
    widget.controller.removeListener(_onControllerChanged);
    widget.controller.activeTransferCountListenable.removeListener(
      _onTransferCountChanged,
    );
    widget.controller.activeTunnelCountListenable.removeListener(
      _onTransferCountChanged,
    );
    _trayAlertResetTimer?.cancel();
    widget.controller.onMonitorAlert = null;
    widget.controller.dispose();
    super.dispose();
  }

  Future<void> _restoreFromTray() async {
    if (_quitting) return;
    await windowManager.setSkipTaskbar(false);
    if (await windowManager.isMinimized()) {
      await windowManager.restore();
    }
    await windowManager.show();
    widget.controller.setWindowVisible(true);
    await windowManager.focus();
  }

  Future<void> _handleMinimizeButton() async {
    await _minimizeWindow();
  }

  Future<void> _minimizeWindow() async {
    if (_quitting) return;
    _workspaceDrag.cancel();
    widget.controller.setWindowVisible(false);
    await windowManager.minimize();
  }

  Future<void> _handleCloseButton(BuildContext dialogCtx) async {
    if (_quitting) return;
    final action = widget.controller.preferences.tray.closeAction;
    if (action == 'tray' || action == 'minimize') {
      await _minimizeWindow();
      return;
    }
    final activeSessions = widget.controller.activeSessionCount;
    final activeTransfers = widget.controller.activeTransferCount;
    final activeTunnels = widget.controller.activeTunnelCount;
    if (activeSessions > 0 || activeTransfers > 0 || activeTunnels > 0) {
      final decision = await showDialog<String>(
        context: dialogCtx,
        animationStyle: OrbitMotion.animationStyleOf(dialogCtx),
        builder: (ctx) => AlertDialog(
          title: const Text('结束活动会话与转发？'),
          content: Text(
            activeTunnels > 0
                ? '当前仍有 $activeSessions 个 SSH 会话、$activeTunnels 条隧道转发和 $activeTransfers 个 SFTP 传输任务正在运行。'
                : '当前仍有 $activeSessions 个 SSH 会话和 $activeTransfers 个 SFTP 传输任务正在运行。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('cancel'),
              child: const Text('取消'),
            ),
            OutlinedButton(
              onPressed: () => Navigator.of(ctx).pop('minimize'),
              child: const Text('最小化到后台'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(ctx).pop('quit'),
              child: const Text('结束并退出'),
            ),
          ],
        ),
      );
      if (decision == 'cancel' || decision == null) return;
      if (decision == 'minimize' || decision == 'tray') {
        await _minimizeWindow();
        return;
      }
    }
    await _quitApp();
  }

  Future<void> _quitApp() async {
    if (_quitting) return;
    _quitting = true;
    _workspaceDrag.cancel();
    try {
      await widget.controller.flushPreferences().timeout(
        const Duration(seconds: 2),
        onTimeout: () {},
      );
      await widget.controller.bridge.shutdown();
    } finally {
      widget.controller.dispose();
      if (isDesktopPlatform) {
        if (_trayReady) await _destroyTray();
        await windowManager.setPreventClose(false);
        await windowManager.close();
      } else {
        await SystemNavigator.pop();
      }
    }
  }

  // ---- WindowListener & TrayListener ----

  KeyEventResult _handleDragEscape(KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape &&
        _workspaceDrag.active != null) {
      _workspaceDrag.cancel();
      return KeyEventResult.handled;
    }
    if (isDesktopPlatform && !widget.controller.terminalHasFocus) {
      final hw = HardwareKeyboard.instance;
      final key = event.logicalKey;
      final physicalKey = event.physicalKey;
      final label = key.keyLabel;
      final isDifferentAsciiLetter = label.length == 1 &&
          ((label.codeUnitAt(0) >= 65 && label.codeUnitAt(0) <= 90) ||
              (label.codeUnitAt(0) >= 97 && label.codeUnitAt(0) <= 122));
      final isKeyC = key == LogicalKeyboardKey.keyC ||
          (!isDifferentAsciiLetter && physicalKey == PhysicalKeyboardKey.keyC);
      final isInsert = key == LogicalKeyboardKey.insert ||
          physicalKey == PhysicalKeyboardKey.insert;
      final copyMod = Platform.isMacOS ? hw.isMetaPressed : hw.isControlPressed;
      final isCopyChord = (copyMod && !hw.isAltPressed && isKeyC) ||
          (!Platform.isMacOS &&
              hw.isControlPressed &&
              !hw.isShiftPressed &&
              !hw.isAltPressed &&
              !hw.isMetaPressed &&
              isInsert);
      if (isCopyChord) {
        widget.controller.scheduleDesktopClipboardSync();
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  void onWindowBlur() {
    _workspaceDrag.cancel();
  }

  @override
  void onWindowMinimize() {
    _workspaceDrag.cancel();
    widget.controller.setWindowVisible(false);
  }

  @override
  void onWindowRestore() {
    widget.controller.setWindowVisible(true);
    unawaited(widget.controller.syncSystemClipboard(silent: true));
  }

  @override
  void onWindowFocus() {
    widget.controller.setWindowVisible(true);
    unawaited(widget.controller.syncSystemClipboard(silent: true));
  }

  @override
  void onWindowMaximize() {
    if (!_windowMaximized && mounted) {
      setState(() => _windowMaximized = true);
    }
  }

  @override
  void onWindowUnmaximize() {
    if (_windowMaximized && mounted) {
      setState(() => _windowMaximized = false);
    }
  }

  @override
  void onWindowEnterFullScreen() {
    if (!_windowFullScreen && mounted) {
      setState(() => _windowFullScreen = true);
    }
  }

  @override
  void onWindowLeaveFullScreen() {
    if (_windowFullScreen && mounted) {
      setState(() => _windowFullScreen = false);
    }
  }

  @override
  void onWindowClose() {
    if (!_quitting) {
      final ctx = _navigatorKey.currentContext;
      if (ctx != null) {
        unawaited(_handleCloseButton(ctx));
      } else {
        unawaited(_quitApp());
      }
    }
  }

  @override
  void onTrayIconMouseDown() {
    unawaited(_restoreFromTray());
  }

  @override
  void onTrayIconRightMouseDown() {
    if (Platform.isLinux) return;
    unawaited(trayManager.popUpContextMenu());
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        unawaited(_restoreFromTray());
        break;
      case 'hosts':
        widget.controller.setPage(OrbitPage.hosts);
        unawaited(_restoreFromTray());
        break;
      case 'sftp':
        widget.controller.setPage(OrbitPage.sftp);
        unawaited(_restoreFromTray());
        break;
      case 'tunnels':
        widget.controller.setPage(OrbitPage.tunnels);
        unawaited(_restoreFromTray());
        break;
      case 'sync':
        widget.controller.setPage(OrbitPage.sync);
        unawaited(_restoreFromTray());
        break;
      case 'settings':
        widget.controller.setPage(OrbitPage.settings);
        unawaited(_restoreFromTray());
        break;
      case 'quit':
        unawaited(_quitApp());
        break;
    }
  }

  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();

  Future<void> _openUpdateDialog(BuildContext ctx) async {
    await showDialog<void>(
      context: ctx,
      animationStyle: OrbitMotion.animationStyleOf(ctx),
      builder: (_) => AppUpdateDialog(
        controller: widget.controller,
        onInstallAndQuit: _quitApp,
      ),
    );
  }

  Future<void> _openHostEditor(BuildContext ctx, {HostModel? host}) async {
    await showDialog<bool>(
      context: ctx,
      animationStyle: OrbitMotion.animationStyleOf(ctx),
      builder: (_) => HostEditorDialog(
        initial: host,
        groups: widget.controller.groups,
        sshKeys: widget.controller.sshKeys,
        allHosts: widget.controller.hosts,
        encryptionAvailable: widget.controller.encryptionAvailable,
        defaultKeepalive: widget.controller.preferences.sshKeepaliveInterval,
        globalKeepaliveOverride:
            widget.controller.preferences.sshKeepaliveOverrideHost,
        onSave: widget.controller.saveHost,
        onTestConnectivity: widget.controller.testHostConnectivity,
        onCancelTestConnectivity: widget.controller.cancelHostConnectivityTest,
      ),
    );
  }

  Future<void> _handleMobileBack(BuildContext ctx) async {
    final ctrl = widget.controller;
    if (_workspaceDrag.active != null) {
      _workspaceDrag.cancel();
      return;
    }
    if (_mobileScaffoldKey.currentState?.isDrawerOpen == true) {
      Navigator.of(ctx).pop();
      return;
    }
    if (ctrl.sftpDrawerOpen) {
      await ctrl.toggleSftpDrawer();
      return;
    }
    if (ctrl.tunnelDrawerOpen) {
      ctrl.toggleTunnelDrawer();
      return;
    }
    if (ctrl.pendingPassword != null) {
      ctrl.dismissPasswordPrompt();
      return;
    }
    if (ctrl.page != OrbitPage.workspace) {
      if (ctrl.page == OrbitPage.handbook && ctrl.selectedManual != null) {
        ctrl.selectManual(null);
        return;
      }
      if (ctrl.page == OrbitPage.clipboard &&
          ctrl.selectedClipboardEntryId != null) {
        ctrl.selectClipboardEntry(null);
        return;
      }
      ctrl.setPage(OrbitPage.workspace);
      return;
    }
    final activeSessions = ctrl.activeSessionCount;
    final activeTransfers = ctrl.activeTransferCount;
    final activeTunnels = ctrl.activeTunnelCount;
    if (activeSessions > 0 || activeTransfers > 0 || activeTunnels > 0) {
      final quit = await showDialog<bool>(
        context: ctx,
        animationStyle: OrbitMotion.animationStyleOf(ctx),
        builder: (dialogCtx) => AlertDialog(
          title: const Text('退出 剑来？'),
          content: Text(
            activeTunnels > 0
                ? '当前仍有 $activeSessions 个 SSH 会话、$activeTunnels 条隧道转发和 $activeTransfers 个 SFTP 传输任务正在运行。'
                : '当前仍有 $activeSessions 个 SSH 会话和 $activeTransfers 个 SFTP 传输任务正在运行。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: const Text('取消'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: const Text('断开并退出'),
            ),
          ],
        ),
      );
      if (quit != true) return;
    }
    await _quitApp();
  }

  Widget _buildActivePage(
    BuildContext shellCtx, {
    bool horizontal = false,
    bool workspaceResizePaused = false,
  }) {
    final ctrl = widget.controller;
    final isWorkspace = ctrl.page == OrbitPage.workspace;
    final otherPage = switch (ctrl.page) {
      OrbitPage.workspace => const SizedBox.shrink(
        key: ValueKey('page-workspace-placeholder'),
      ),
      OrbitPage.hosts => KeyedSubtree(
        key: const ValueKey(OrbitPage.hosts),
        child: HostsPage(
          controller: ctrl,
          compactShell: horizontal,
          onNewHost: () => _openHostEditor(shellCtx),
          onEditHost: (h) => _openHostEditor(shellCtx, host: h),
        ),
      ),
      OrbitPage.sftp => KeyedSubtree(
        key: const ValueKey(OrbitPage.sftp),
        child: SftpPage(
          controller: ctrl,
          onNewHost: () => _openHostEditor(shellCtx),
          onEditHost: (h) => _openHostEditor(shellCtx, host: h),
        ),
      ),
      OrbitPage.tunnels => KeyedSubtree(
        key: const ValueKey(OrbitPage.tunnels),
        child: TunnelsPage(
          controller: ctrl,
          onNewHost: () => _openHostEditor(shellCtx),
        ),
      ),
      OrbitPage.handbook => CommandHandbookPage(
        key: const ValueKey(OrbitPage.handbook),
        controller: ctrl,
      ),
      OrbitPage.clipboard => ClipboardHistoryPage(
        key: const ValueKey(OrbitPage.clipboard),
        controller: ctrl,
      ),
      OrbitPage.replay => KeyedSubtree(
        key: const ValueKey(OrbitPage.replay),
        child: CastReplayPage(controller: ctrl),
      ),
      OrbitPage.identities => KeyedSubtree(
        key: const ValueKey(OrbitPage.identities),
        child: IdentitiesPage(controller: ctrl),
      ),
      OrbitPage.sync => KeyedSubtree(
        key: const ValueKey(OrbitPage.sync),
        child: SyncPage(controller: ctrl),
      ),
      OrbitPage.settings => KeyedSubtree(
        key: const ValueKey(OrbitPage.settings),
        child: SettingsPage(
          controller: ctrl,
          onOpenUpdateDialog: () => unawaited(_openUpdateDialog(shellCtx)),
          onQuitForUpdate: _quitApp,
        ),
      ),
    };
    return Stack(
      fit: StackFit.expand,
      children: [
        Offstage(
          offstage: !isWorkspace,
          child: TickerMode(
            enabled: isWorkspace,
            child: ExcludeFocus(
              excluding: !isWorkspace,
              child: OrbitDirectionalEntrance(
                contentKey: isWorkspace
                    ? 'workspace-active'
                    : 'workspace-hidden',
                direction: -1,
                axis: horizontal ? Axis.horizontal : Axis.vertical,
                distance: horizontal ? 6.0 : 8.0,
                duration: horizontal
                    ? OrbitMotion.mobilePage
                    : OrbitMotion.normal,
                enabled: isWorkspace,
                child: SplitWorkspaceView(
                  key: const ValueKey(OrbitPage.workspace),
                  controller: ctrl,
                  drag: _workspaceDrag,
                  compactShell: horizontal,
                  resizePaused: workspaceResizePaused || !isWorkspace,
                  onNewHost: () => _openHostEditor(shellCtx),
                ),
              ),
            ),
          ),
        ),
        IgnorePointer(
          ignoring: isWorkspace,
          child: ExcludeFocus(
            excluding: isWorkspace,
            child: OrbitSharedAxisPageSwitcher(
              pageIndex: ctrl.page.index,
              axis: horizontal ? Axis.horizontal : Axis.vertical,
              compact: horizontal,
              child: otherPage,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildModalScrim(
    BuildContext context,
    Widget dialog, {
    required Key key,
  }) {
    final reduced = OrbitMotion.reduced(context);
    return AnimatedSwitcher(
      duration: OrbitMotion.durationOf(context, OrbitMotion.modal),
      reverseDuration: OrbitMotion.durationOf(
        context,
        const Duration(milliseconds: 140),
      ),
      layoutBuilder: OrbitMotion.switcherLayoutOf(context),
      switchInCurve: OrbitMotion.out,
      switchOutCurve: OrbitMotion.inCurve,
      transitionBuilder: (child, animation) {
        final progress = reduced ? kAlwaysCompleteAnimation : animation;
        return FadeTransition(
          opacity: progress,
          child: ScaleTransition(
            scale: Tween<double>(
              begin: 0.95,
              end: 1.0,
            ).chain(CurveTween(curve: OrbitMotion.spring)).animate(progress),
            child: child,
          ),
        );
      },
      child: SizedBox.expand(
        key: key,
        child: ColoredBox(
          color: Colors.black.withValues(alpha: 0.62),
          child: Center(child: dialog),
        ),
      ),
    );
  }

  List<Widget> _buildSharedOverlays(BuildContext context, OrbitColorTokens c) {
    final ctrl = widget.controller;
    final reduced = OrbitMotion.reduced(context);
    return [
      if (ctrl.pendingTrust case final challenge?)
        Positioned.fill(
          child: _buildModalScrim(
            context,
            HostTrustDialog(
              challenge: challenge,
              onDecision: (accept) => ctrl.resolveHostTrust(challenge, accept),
            ),
            key: ValueKey('trust-${challenge.sessionId}'),
          ),
        ),
      if (ctrl.pendingPassword != null)
        Positioned.fill(
          child: _buildModalScrim(
            context,
            PasswordPromptDialog(
              title: ctrl.pendingPassword!.title,
              subtitle: ctrl.pendingPassword!.subtitle,
              onCancel: ctrl.dismissPasswordPrompt,
              onSubmit: ctrl.submitPasswordPrompt,
            ),
            key: ObjectKey(ctrl.pendingPassword),
          ),
        ),
      Positioned(
        bottom: 38,
        left: 16,
        right: 16,
        child: IgnorePointer(
          child: AnimatedSwitcher(
            duration: OrbitMotion.durationOf(context, OrbitMotion.modal),
            reverseDuration: OrbitMotion.durationOf(context, OrbitMotion.modal),
            layoutBuilder: OrbitMotion.switcherLayoutOf(context),
            switchInCurve: OrbitMotion.out,
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, animation) {
              final progress = reduced ? kAlwaysCompleteAnimation : animation;
              return FadeTransition(
                opacity: progress,
                child: SlideTransition(
                  position: Tween<Offset>(
                    begin: const Offset(0, 0.28),
                    end: Offset.zero,
                  ).animate(progress),
                  child: child,
                ),
              );
            },
            child: ctrl.noticeMessage == null
                ? const SizedBox.shrink()
                : Center(
                    key: ValueKey(ctrl.noticeMessage),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 9,
                      ),
                      decoration: BoxDecoration(
                        color: c.surface2,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: c.accentPrimaryRing),
                        boxShadow: const [
                          BoxShadow(
                            color: Colors.black54,
                            blurRadius: 16,
                            offset: Offset(0, 6),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            LucideIcons.sparkles,
                            size: 13.5,
                            color: c.accentPrimary,
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              ctrl.noticeMessage!,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: c.textPrimary,
                                fontSize: 12.5,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
          ),
        ),
      ),
    ];
  }

  Widget _buildCompactShell(BuildContext shellCtx, OrbitColorTokens c) {
    final ctrl = widget.controller;
    final media = MediaQuery.of(shellCtx);
    final hideBottomNav = media.viewInsets.bottom > 0;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          unawaited(_handleMobileBack(shellCtx));
        }
      },
      child: Scaffold(
        key: _mobileScaffoldKey,
        drawer: Drawer(
          width: math.min(304.0, media.size.width * 0.86),
          backgroundColor: c.surface1,
          child: SafeArea(
            minimum: isMobilePlatform
                ? _displayCornerInsets.resolveSafeAreaMinimum(
                    mediaPadding: media.padding,
                    includeRight: false,
                  )
                : EdgeInsets.zero,
            child: Column(
              children: [
                Expanded(
                  child: HostSidebar(
                    controller: ctrl,
                    width: double.infinity,
                    onNewHost: () {
                      Navigator.of(shellCtx).pop();
                      _openHostEditor(shellCtx);
                    },
                    onEditHost: (h) {
                      Navigator.of(shellCtx).pop();
                      _openHostEditor(shellCtx, host: h);
                    },
                    onHostAction: () {
                      if (_mobileScaffoldKey.currentState?.isDrawerOpen ==
                          true) {
                        Navigator.of(shellCtx).pop();
                      }
                    },
                  ),
                ),
                ListTile(
                  dense: true,
                  leading: const Icon(LucideIcons.waypoints, size: 18),
                  title: Text(ctrl.strings.t('nav.tunnels')),
                  trailing: ctrl.activeTunnelCount > 0
                      ? Text(
                          '${ctrl.activeTunnelCount}',
                          style: TextStyle(
                            color: c.accentSecondary,
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        )
                      : null,
                  onTap: () {
                    _mobileScaffoldKey.currentState?.closeDrawer();
                    ctrl.setPage(OrbitPage.tunnels);
                  },
                ),
                ListTile(
                  dense: true,
                  leading: const Icon(LucideIcons.bookOpen, size: 18),
                  title: Text(ctrl.strings.t('nav.handbook')),
                  onTap: () {
                    _mobileScaffoldKey.currentState?.closeDrawer();
                    ctrl.setPage(OrbitPage.handbook);
                  },
                ),
                ListTile(
                  dense: true,
                  leading: const Icon(LucideIcons.clipboardList, size: 18),
                  title: Text(ctrl.strings.t('nav.clipboard')),
                  onTap: () {
                    _mobileScaffoldKey.currentState?.closeDrawer();
                    ctrl.setPage(OrbitPage.clipboard);
                  },
                ),
              ],
            ),
          ),
        ),
        body: SafeArea(
          bottom: hideBottomNav,
          child: Stack(
            children: [
              Column(
                children: [
                  _MobileTopBar(
                    controller: ctrl,
                    drag: _workspaceDrag,
                    onOpenDrawer: () =>
                        _mobileScaffoldKey.currentState?.openDrawer(),
                    onNewHost: () => _openHostEditor(shellCtx),
                  ),
                  Expanded(
                    child: ctrl.initError != null
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(20),
                              child: Text(
                                'Rust 内核初始化失败：${ctrl.initError}',
                                textAlign: TextAlign.center,
                                style: TextStyle(color: c.error),
                              ),
                            ),
                          )
                        : !ctrl.initialized
                        ? const Center(
                            child: Orbit3dLoadingIndicator(
                              key: ValueKey('app-init-loading-3d'),
                              size: 156,
                              label: '正在唤醒 剑来 内核...',
                            ),
                          )
                        : _buildActivePage(shellCtx, horizontal: true),
                  ),
                ],
              ),
              ..._buildSharedOverlays(shellCtx, c),
            ],
          ),
        ),
        bottomNavigationBar: hideBottomNav
            ? null
            : MobileBottomNav(
                controller: ctrl,
                cornerInsets: _displayCornerInsets,
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return MaterialApp(
      navigatorKey: _navigatorKey,
      debugShowCheckedModeBanner: false,
      title: '剑来',
      scrollBehavior: const OrbitScrollBehavior(),
      themeAnimationDuration: OrbitMotion.durationOf(
        context,
        kThemeAnimationDuration,
      ),
      theme: buildOrbitTheme(
        highContrast: ctrl.preferences.highContrast,
        typography: ctrl.preferences.panelTypography,
      ),
      builder: (context, child) {
        final panel = ctrl.preferences.panelTypography;
        if (panel.size == 13) return child!;
        final media = MediaQuery.of(context);
        return MediaQuery(
          data: media.copyWith(
            textScaler: TextScaler.linear(
              media.textScaler.scale(panel.size) / 13,
            ),
          ),
          child: child!,
        );
      },
      home: LayoutBuilder(
        builder: (shellCtx, constraints) {
          final c = shellCtx.orbit;
          final isCompact = constraints.maxWidth < 760;
          final Widget shell = isCompact
              ? _buildCompactShell(shellCtx, c)
              : Scaffold(
                  body: SafeArea(
                    top: isMobilePlatform,
                    bottom: isMobilePlatform,
                    left: isMobilePlatform,
                    right: isMobilePlatform,
                    minimum: isMobilePlatform
                        ? _displayCornerInsets.resolveSafeAreaMinimum(
                            mediaPadding: MediaQuery.paddingOf(shellCtx),
                          )
                        : EdgeInsets.zero,
                    child: Stack(
                      children: [
                        Column(
                          children: [
                            OrbitTitleBar(
                              controller: ctrl,
                              drag: _workspaceDrag,
                              onMinimize: () =>
                                  unawaited(_handleMinimizeButton()),
                              onClose: () =>
                                  unawaited(_handleCloseButton(shellCtx)),
                              onOpenCommandPalette: () => unawaited(
                                openCommandPaletteDialog(
                                  shellCtx,
                                  controller: ctrl,
                                  onNewHost: () => _openHostEditor(shellCtx),
                                ),
                              ),
                            ),
                            Expanded(
                              child: ctrl.initError != null
                                  ? Center(
                                      child: Text(
                                        'Rust 内核初始化失败：${ctrl.initError}',
                                        style: TextStyle(color: c.error),
                                      ),
                                    )
                                  : !ctrl.initialized
                                  ? const Center(
                                      child: Orbit3dLoadingIndicator(
                                        key: ValueKey('app-init-loading-3d'),
                                        size: 184,
                                        label: '正在唤醒 剑来 内核...',
                                      ),
                                    )
                                  : () {
                                      final sidebarVisible =
                                          ctrl.sidebarOpen &&
                                          ctrl.page != OrbitPage.sftp;
                                      if (!sidebarVisible) {
                                        _resizingSidebar = false;
                                      }
                                      const sidebarHandleWidth = 4.0;
                                      final maxSidebarForWindow = math.max(
                                        WorkbenchController.minSidebarWidth,
                                        math.min(
                                          WorkbenchController.maxSidebarWidth,
                                          constraints.maxWidth - 420.0,
                                        ),
                                      );
                                      final sidebarTargetWidth = ctrl
                                          .sidebarWidth
                                          .clamp(
                                            WorkbenchController.minSidebarWidth,
                                            maxSidebarForWindow,
                                          );
                                      final sidebarExtent = sidebarTargetWidth;
                                      final targetExtent = sidebarVisible
                                          ? sidebarExtent
                                          : 0.0;
                                      final sidebarDuration =
                                          OrbitMotion.durationOf(
                                            shellCtx,
                                            OrbitMotion.normal,
                                          );
                                      final maxRowExtent = math.max(
                                        0.0,
                                        constraints.maxWidth - 320.0,
                                      );

                                      return Row(
                                        children: [
                                          OrbitNavRail(controller: ctrl),
                                          Expanded(
                                            child: TweenAnimationBuilder<double>(
                                              tween: Tween(end: targetExtent),
                                              duration: _resizingSidebar
                                                  ? Duration.zero
                                                  : sidebarDuration,
                                              curve: OrbitMotion.out,
                                              builder: (context, width, child) {
                                                final rawExtent =
                                                    sidebarDuration ==
                                                            Duration.zero ||
                                                        _resizingSidebar
                                                    ? targetExtent
                                                    : width;
                                                final extent = rawExtent.clamp(
                                                  0.0,
                                                  maxRowExtent,
                                                );
                                                final settledTarget =
                                                    targetExtent.clamp(
                                                      0.0,
                                                      maxRowExtent,
                                                    );
                                                final sidebarAnimating =
                                                    !_resizingSidebar &&
                                                    sidebarDuration >
                                                        Duration.zero &&
                                                    (extent - settledTarget)
                                                            .abs() >
                                                        0.5;
                                                return Row(
                                                  children: [
                                                    if (extent > 0.0 ||
                                                        sidebarVisible)
                                                      SizedBox(
                                                        width: extent,
                                                        child: ClipRect(
                                                          child: OverflowBox(
                                                            minWidth:
                                                                sidebarExtent,
                                                            maxWidth:
                                                                sidebarExtent,
                                                            alignment: Alignment
                                                                .centerRight,
                                                            child: IgnorePointer(
                                                              ignoring:
                                                                  !sidebarVisible,
                                                              child: ExcludeFocus(
                                                                excluding:
                                                                    !sidebarVisible,
                                                                child: child!,
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                    Expanded(
                                                      child: _buildActivePage(
                                                        shellCtx,
                                                        workspaceResizePaused:
                                                            sidebarAnimating,
                                                      ),
                                                    ),
                                                  ],
                                                );
                                              },
                                              child: Row(
                                                children: [
                                                  Expanded(
                                                    child: HostSidebar(
                                                      controller: ctrl,
                                                      width: double.infinity,
                                                      showRightBorder: false,
                                                      onNewHost: () =>
                                                          _openHostEditor(
                                                            shellCtx,
                                                          ),
                                                      onEditHost: (h) =>
                                                          _openHostEditor(
                                                            shellCtx,
                                                            host: h,
                                                          ),
                                                    ),
                                                  ),
                                                  _SidebarResizeHandle(
                                                    key: const ValueKey(
                                                      'sidebar-resize-handle',
                                                    ),
                                                    width: sidebarHandleWidth,
                                                    onDragStateChanged: (dragging) {
                                                      if (_resizingSidebar !=
                                                          dragging) {
                                                        setState(
                                                          () =>
                                                              _resizingSidebar =
                                                                  dragging,
                                                        );
                                                      }
                                                    },
                                                    onDelta: (dx) {
                                                      final current = ctrl
                                                          .sidebarWidth
                                                          .clamp(
                                                            WorkbenchController
                                                                .minSidebarWidth,
                                                            maxSidebarForWindow,
                                                          );
                                                      ctrl.setSidebarWidth(
                                                        (current + dx).clamp(
                                                          WorkbenchController
                                                              .minSidebarWidth,
                                                          maxSidebarForWindow,
                                                        ),
                                                      );
                                                    },
                                                    onDoubleTap:
                                                        ctrl.resetSidebarWidth,
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ],
                                      );
                                    }(),
                            ),
                            // StatusBar (26px)
                            Container(
                              height: 26,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                              decoration: BoxDecoration(
                                color: c.surfaceChrome,
                                border: Border(
                                  top: BorderSide(color: c.border),
                                ),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    LucideIcons.circleDot,
                                    size: 11,
                                    color: ctrl.activeSessionCount > 0
                                        ? c.accentSecondary
                                        : c.textMuted,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    ctrl.activeLocalSessionCount > 0
                                        ? '已连接 ${ctrl.activeSshSessionCount} 个 SSH · ${ctrl.activeLocalSessionCount} 个本地终端'
                                        : '已连接 ${ctrl.activeSessionCount} 个 SSH 会话',
                                    style: TextStyle(
                                      color: c.textSecondary,
                                      fontSize: 11,
                                    ),
                                  ),
                                  const SizedBox(width: 16),
                                  Text(
                                    'Rust Headless VT · UTF-8',
                                    style: TextStyle(
                                      color: c.textMuted,
                                      fontSize: 11,
                                    ),
                                  ),
                                  const SizedBox(width: 16),
                                  InkWell(
                                    onTap: () => ctrl.setPage(OrbitPage.sync),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          LucideIcons.cloud,
                                          size: 11,
                                          color:
                                              ctrl.syncStatus.phase == 'synced'
                                              ? c.success
                                              : ctrl.syncStatus.phase ==
                                                        'conflict' ||
                                                    ctrl.syncStatus.phase ==
                                                        'error'
                                              ? c.error
                                              : ctrl.syncStatus.signedIn
                                              ? c.warning
                                              : c.textMuted,
                                        ),
                                        const SizedBox(width: 5),
                                        Text(
                                          _statusBarSyncText(ctrl.syncStatus),
                                          style: TextStyle(
                                            color: c.textSecondary,
                                            fontSize: 11,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const Spacer(),
                                  if (ctrl.activeTunnelCount > 0) ...[
                                    InkWell(
                                      onTap: () =>
                                          ctrl.setPage(OrbitPage.tunnels),
                                      borderRadius: BorderRadius.circular(4),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            LucideIcons.waypoints,
                                            size: 11,
                                            color: c.accentSecondary,
                                          ),
                                          const SizedBox(width: 5),
                                          Text(
                                            '隧道 ${ctrl.activeTunnelCount} 运行中',
                                            style: TextStyle(
                                              color: c.accentSecondary,
                                              fontSize: 11,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 14),
                                  ],
                                  ListenableBuilder(
                                    listenable: ctrl.transferUpdates,
                                    builder: (context, child) {
                                      final count = ctrl.activeTransferCount;
                                      if (count == 0) {
                                        return const SizedBox.shrink();
                                      }
                                      return Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            LucideIcons.arrowUpDown,
                                            size: 11,
                                            color: c.accentPrimary,
                                          ),
                                          const SizedBox(width: 5),
                                          Text(
                                            'SFTP $count 任务 · ${formatSpeed(ctrl.aggregateTransferSpeedBps)}',
                                            style: TextStyle(
                                              color: c.accentPrimary,
                                              fontSize: 11,
                                            ),
                                          ),
                                          const SizedBox(width: 14),
                                        ],
                                      );
                                    },
                                  ),
                                  if (ctrl.hasUnignoredUpdate &&
                                      ctrl.updateState.latestRelease !=
                                          null) ...[
                                    InkWell(
                                      onTap: () => unawaited(
                                        _openUpdateDialog(shellCtx),
                                      ),
                                      borderRadius: BorderRadius.circular(4),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 1.5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: c.accentPrimarySoft,
                                          borderRadius: BorderRadius.circular(
                                            4,
                                          ),
                                          border: Border.all(
                                            color: c.accentPrimaryRing,
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(
                                              ctrl.updateState.phase ==
                                                      AppUpdatePhase
                                                          .readyToInstall
                                                  ? LucideIcons.rocket
                                                  : LucideIcons.arrowUpCircle,
                                              size: 11,
                                              color: c.accentPrimary,
                                            ),
                                            const SizedBox(width: 4),
                                            Text(
                                              ctrl.updateState.phase ==
                                                      AppUpdatePhase.downloading
                                                  ? '${ctrl.strings.t('updates.availableBadge')} ${((ctrl.updateState.progress ?? 0) * 100).round()}%'
                                                  : '${ctrl.strings.t('updates.availableBadge')} v${ctrl.updateState.latestRelease!.version}',
                                              style: TextStyle(
                                                color: c.accentPrimaryHover,
                                                fontSize: 10.5,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                  ],
                                  if (ctrl.focusedPane != null)
                                    Text(
                                      '${ctrl.focusedPane!.cols}×${ctrl.focusedPane!.rows}',
                                      style: TextStyle(
                                        color: c.textMuted,
                                        fontSize: 11,
                                        fontFamily: 'JetBrains Mono',
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        ..._buildSharedOverlays(shellCtx, c),
                      ],
                    ),
                  ),
                );
          final framedShell = Platform.isLinux
              ? _wrapLinuxWindowFrame(shell, c)
              : shell;
          final workbench = CallbackShortcuts(
            bindings: {
              const SingleActivator(
                LogicalKeyboardKey.keyK,
                control: true,
                shift: true,
              ): () {
                unawaited(
                  openCommandPaletteDialog(
                    shellCtx,
                    controller: ctrl,
                    onNewHost: () => _openHostEditor(shellCtx),
                  ),
                );
              },
              const SingleActivator(
                LogicalKeyboardKey.keyP,
                control: true,
                shift: true,
              ): () {
                unawaited(
                  openCommandPaletteDialog(
                    shellCtx,
                    controller: ctrl,
                    onNewHost: () => _openHostEditor(shellCtx),
                  ),
                );
              },
              const SingleActivator(
                LogicalKeyboardKey.keyK,
                meta: true,
              ): () {
                unawaited(
                  openCommandPaletteDialog(
                    shellCtx,
                    controller: ctrl,
                    onNewHost: () => _openHostEditor(shellCtx),
                  ),
                );
              },
              const SingleActivator(
                LogicalKeyboardKey.keyM,
                control: true,
                shift: true,
              ): () {
                ctrl.toggleMonitorDrawer();
              },
              const SingleActivator(
                LogicalKeyboardKey.keyX,
                control: true,
                shift: true,
              ): () {
                ctrl.toggleTmuxDrawer();
              },
              const SingleActivator(
                LogicalKeyboardKey.keyB,
                control: true,
                shift: true,
              ): () {
                ctrl.toggleBroadcastMode(triggerPane: ctrl.focusedPane);
              },
              const SingleActivator(
                LogicalKeyboardKey.keyT,
                control: true,
                shift: true,
              ): () {
                unawaited(ctrl.openDefaultLocalTerminal());
              },
              const SingleActivator(
                LogicalKeyboardKey.keyE,
                control: true,
                shift: true,
              ): () {
                unawaited(ctrl.toggleSftpDrawer());
              },
              const SingleActivator(
                LogicalKeyboardKey.keyU,
                control: true,
                shift: true,
              ): () {
                ctrl.toggleTunnelDrawer();
              },
              const SingleActivator(LogicalKeyboardKey.tab, control: true):
                  ctrl.cycleTab,
              const SingleActivator(
                LogicalKeyboardKey.tab,
                control: true,
                shift: true,
              ): ctrl.cyclePreviousTab,
            },
            child: framedShell,
          );
          if (!ctrl.preferences.panelTypography.copyOnSelect) {
            _panelSelection = null;
            _panelSelectionChanged = false;
            _panelPrimaryPointerDown = false;
            return workbench;
          }
          return Listener(
            onPointerDown: (event) {
              _panelPrimaryPointerDown =
                  (event.buttons & kPrimaryMouseButton) != 0 ||
                  event.kind == PointerDeviceKind.touch;
              _panelSelectionChanged = false;
            },
            onPointerUp: (_) {
              final shouldCopy =
                  _panelPrimaryPointerDown && _panelSelectionChanged;
              _panelPrimaryPointerDown = false;
              _panelSelectionChanged = false;
              if (!shouldCopy) return;
              final selection = _panelSelection;
              if (selection != null && selection.isNotEmpty) {
                unawaited(
                  ctrl.copyText(selection, source: ClipboardEntrySource.app),
                );
              }
            },
            onPointerCancel: (_) {
              _panelPrimaryPointerDown = false;
              _panelSelectionChanged = false;
            },
            child: SelectionArea(
              onSelectionChanged: (selection) {
                final next = selection?.plainText;
                if (next != _panelSelection) {
                  _panelSelection = next;
                  _panelSelectionChanged = next != null && next.isNotEmpty;
                }
              },
              child: workbench,
            ),
          );
        },
      ),
    );
  }

  Widget _wrapLinuxWindowFrame(Widget child, OrbitColorTokens c) {
    final resizable = !_windowMaximized && !_windowFullScreen;
    final bordered = resizable
        ? DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              border: Border.all(color: c.border, width: 1),
            ),
            child: child,
          )
        : child;
    return DragToResizeArea(
      key: const ValueKey('linux-window-resize-frame'),
      resizeEdgeSize: 5,
      enableResizeEdges: resizable ? null : const [],
      child: bordered,
    );
  }
}

class _MobileTopBar extends StatelessWidget {
  const _MobileTopBar({
    required this.controller,
    required this.drag,
    required this.onOpenDrawer,
    required this.onNewHost,
  });

  final WorkbenchController controller;
  final WorkspaceDrag drag;
  final VoidCallback onOpenDrawer;
  final VoidCallback onNewHost;

  String _pageTitle(WorkbenchController ctrl) {
    final s = ctrl.strings;
    return switch (ctrl.page) {
      OrbitPage.workspace => s.t('app.name'),
      OrbitPage.hosts => s.t('nav.hosts'),
      OrbitPage.sftp => s.t('nav.sftp'),
      OrbitPage.tunnels => s.t('nav.tunnels'),
      OrbitPage.handbook => s.t('nav.handbook'),
      OrbitPage.clipboard => s.t('nav.clipboard'),
      OrbitPage.replay => s.t('nav.replay'),
      OrbitPage.identities => s.t('nav.identities'),
      OrbitPage.sync => s.t('nav.sync'),
      OrbitPage.settings => s.t('nav.settings'),
    };
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final showTabs =
        controller.page == OrbitPage.workspace && controller.tabs.isNotEmpty;

    Widget actionButton({
      required IconData icon,
      required String tooltip,
      required VoidCallback onPressed,
      Color? color,
    }) {
      return IconButton(
        constraints: const BoxConstraints.tightFor(width: 48, height: 48),
        iconSize: 22,
        tooltip: tooltip,
        color: color ?? c.textSecondary,
        icon: Icon(icon),
        onPressed: onPressed,
      );
    }

    return Container(
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        color: c.surfaceChrome,
        border: Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      child: Row(
        children: [
          actionButton(
            icon: LucideIcons.menu,
            tooltip: controller.strings.t('mobile.drawer'),
            onPressed: onOpenDrawer,
          ),
          const SizedBox(width: 8),
          if (showTabs)
            Expanded(
              child: WorkspaceTabStrip(
                controller: controller,
                drag: drag,
                compact: true,
              ),
            )
          else
            Expanded(
              child: AnimatedSwitcher(
                duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                switchInCurve: OrbitMotion.out,
                switchOutCurve: OrbitMotion.inCurve,
                layoutBuilder: OrbitMotion.switcherLayoutOf(context),
                child: Row(
                  key: ValueKey(controller.page),
                  children: [
                    Flexible(
                      child: Text(
                        _pageTitle(controller),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: c.textPrimary,
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (controller.activeSessionCount > 0 &&
                        MediaQuery.sizeOf(context).width >= 360) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: c.accentSecondarySoft,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: c.accentSecondary.withValues(alpha: 0.28),
                          ),
                        ),
                        child: Text(
                          '${controller.activeSessionCount} SSH',
                          style: TextStyle(
                            color: c.accentSecondary,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          const SizedBox(width: 4),
          if (controller.page == OrbitPage.sftp)
            WorkspaceButton(controller: controller, compact: true),
          LocalShellQuickButton(controller: controller, compact: true),
          actionButton(
            icon: LucideIcons.plus,
            tooltip: controller.strings.t('hosts.new'),
            color: c.accentPrimary,
            onPressed: onNewHost,
          ),
        ],
      ),
    );
  }
}

class MobileBottomNav extends StatelessWidget {
  const MobileBottomNav({
    super.key,
    required this.controller,
    this.cornerInsets = DisplayCornerInsets.zero,
    this.isMobileOverride,
    this.isAndroidOverride,
  });

  final WorkbenchController controller;
  final DisplayCornerInsets cornerInsets;
  final bool? isMobileOverride;
  final bool? isAndroidOverride;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final mediaPadding = MediaQuery.paddingOf(context);
    final safePadding = cornerInsets.resolveBottomNavPadding(
      mediaPadding: mediaPadding,
      isMobileOverride: isMobileOverride,
      isAndroidOverride: isAndroidOverride,
    );
    final s = controller.strings;
    final items = <(OrbitPage, IconData, String)>[
      (OrbitPage.workspace, LucideIcons.cat, s.t('mobile.terminal')),
      (OrbitPage.hosts, LucideIcons.server, s.t('mobile.hosts')),
      (OrbitPage.sftp, LucideIcons.folderOpen, 'SFTP'),
      (OrbitPage.identities, LucideIcons.keyRound, s.t('mobile.keys')),
      (OrbitPage.sync, LucideIcons.cloud, s.t('mobile.sync')),
      (OrbitPage.settings, LucideIcons.settings, s.t('nav.settings')),
    ];

    return Container(
      padding: safePadding,
      decoration: BoxDecoration(
        color: c.surfaceChrome,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: Row(
        children: [
          for (final (target, icon, label) in items)
            Expanded(
              child: Semantics(
                selected: controller.page == target,
                button: true,
                child: _MobileNavItem(
                  controller: controller,
                  target: target,
                  icon: icon,
                  label: label,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MobileNavItem extends StatelessWidget {
  const _MobileNavItem({
    required this.controller,
    required this.target,
    required this.icon,
    required this.label,
  });

  final WorkbenchController controller;
  final OrbitPage target;
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      pressScale: 0.965,
      haptic: OrbitHaptic.selection,
      onTap: () {
        controller.setPage(target);
        if (target == OrbitPage.sync && controller.syncStatus.signedIn) {
          unawaited(controller.loadSyncManageData());
        }
      },
      builder: (context, hovered, press) {
        final active = controller.page == target;
        final fast = OrbitMotion.durationOf(context, OrbitMotion.fast);
        return AnimatedContainer(
          duration: fast,
          curve: OrbitMotion.out,
          margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 5),
          padding: const EdgeInsets.symmetric(vertical: 5),
          decoration: BoxDecoration(
            color: active
                ? c.accentPrimarySoft
                : (hovered || press > 0.1
                      ? c.surface2.withValues(alpha: 0.72)
                      : Colors.transparent),
            borderRadius: BorderRadius.circular(13),
            border: Border.all(
              color: active ? c.accentPrimaryRing : Colors.transparent,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              AnimatedScale(
                scale: active ? 1.08 : 1.0,
                duration: fast,
                curve: Curves.easeOutCubic,
                child: Icon(
                  icon,
                  size: 21,
                  color: active ? c.accentPrimaryHover : c.textSecondary,
                ),
              ),
              const SizedBox(height: 3),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  style: TextStyle(
                    color: active ? c.accentPrimaryHover : c.textSecondary,
                    fontSize: 11.5,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

String _statusBarSyncText(SyncStatusModel s) {
  switch (s.phase) {
    case 'synced':
      return s.syncPasswords ? '云同步已就绪（含加密密码）' : '云同步已就绪';
    case 'syncing':
      return '正在云同步...';
    case 'vault-locked':
      return '保管库未解锁';
    case 'conflict':
      return '云同步冲突 (${s.conflicts.length})';
    case 'offline':
      return '云同步离线';
    case 'read-only-schema':
      return '云同步只读保护';
    case 'error':
      return '云同步异常';
    case 'signed-out':
      return '云同步未登录';
    default:
      return '云同步未配置';
  }
}

class _SidebarResizeHandle extends StatefulWidget {
  const _SidebarResizeHandle({
    super.key,
    required this.width,
    required this.onDelta,
    this.onDragStateChanged,
    this.onDoubleTap,
  });

  final double width;
  final ValueChanged<double> onDelta;
  final ValueChanged<bool>? onDragStateChanged;
  final VoidCallback? onDoubleTap;

  @override
  State<_SidebarResizeHandle> createState() => _SidebarResizeHandleState();
}

class _SidebarResizeHandleState extends State<_SidebarResizeHandle> {
  bool _hovered = false;
  bool _dragging = false;

  void _setDragging(bool next) {
    if (_dragging == next) return;
    setState(() => _dragging = next);
    widget.onDragStateChanged?.call(next);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final active = _hovered || _dragging;
    final fast = OrbitMotion.durationOf(context, OrbitMotion.fast);

    return Semantics(
      label: '调整侧栏宽度',
      child: MouseRegion(
        cursor: SystemMouseCursors.resizeColumn,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: (_) => _setDragging(true),
          onHorizontalDragEnd: (_) => _setDragging(false),
          onHorizontalDragCancel: () => _setDragging(false),
          onHorizontalDragUpdate: (details) => widget.onDelta(details.delta.dx),
          onDoubleTap: widget.onDoubleTap,
          child: SizedBox(
            width: widget.width,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Positioned.fill(
                  child: AnimatedContainer(
                    duration: fast,
                    curve: OrbitMotion.out,
                    decoration: BoxDecoration(
                      color: _dragging
                          ? c.accentPrimary.withValues(alpha: 0.78)
                          : (_hovered
                                ? c.accentPrimaryRing.withValues(alpha: 0.65)
                                : c.surface1),
                      border: Border(
                        right: BorderSide(
                          color: active ? Colors.transparent : c.border,
                        ),
                      ),
                    ),
                  ),
                ),
                AnimatedOpacity(
                  duration: fast,
                  opacity: active ? 1.0 : 0.0,
                  child: Container(
                    width: 1.5,
                    height: 24,
                    decoration: BoxDecoration(
                      color: c.accentPrimaryHover,
                      borderRadius: BorderRadius.circular(1),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
