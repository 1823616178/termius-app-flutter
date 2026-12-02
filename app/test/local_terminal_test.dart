import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/main.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/widgets/local_shell_picker.dart';
import 'package:graphite_orbit/widgets/terminal_pane.dart';

class _LocalShellFakeBridge implements OrbitBridge {
  _LocalShellFakeBridge({
    required this.platform,
    required this.initialShells,
    this.refreshedShells,
  });

  final String platform;
  final List<LocalShellProfileModel> initialShells;
  final List<LocalShellProfileModel>? refreshedShells;
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async => BootstrapModel.fromJson({
        'platform': platform,
        'localShells': [for (final s in initialShells) s.toJson()],
      });

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    calls.add((method, Map<String, dynamic>.from(payload)));
    if (method == 'listLocalShells') {
      final list = refreshedShells ?? initialShells;
      return [for (final s in list) s.toJson()];
    }
    if (method == 'openLocalSession') {
      return {
        'id': payload['sessionId'],
        'title': payload['title'] ?? 'Local',
        'address': payload['executable'] ?? '',
        'port': 0,
        'username': 'LOCAL',
        'mode': 'local',
      };
    }
    if (method == 'listHosts' || method == 'listGroups' || method == 'listKnownHosts') {
      return const <dynamic>[];
    }
    return const <String, dynamic>{};
  }

  @override
  ViewportSnapshot? getViewportSnapshot(
    String sessionId,
    int lastGeneration, {
    void Function()? onBusy,
  }) =>
      null;

  @override
  Future<void> shutdown() async {}

  @override
  void dispose() {
    _events.close();
  }
}

void _mockSupportDirectory() {
  final temp = Directory.systemTemp.createTempSync('orbit-local-ui-test-');
  addTearDown(() => temp.deleteSync(recursive: true));
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathProvider, (call) async => temp.path);
  addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
}

List<LocalShellProfileModel> _windowsSampleShells() => const [
      LocalShellProfileModel(
        id: 'pwsh',
        name: 'PowerShell 7',
        kind: 'powershell',
        badge: 'PS7',
        executable: r'C:\Program Files\PowerShell\7\pwsh.exe',
        args: ['-NoLogo'],
        platform: 'windows',
        description: r'C:\Program Files\PowerShell\7\pwsh.exe',
        isDefault: true,
      ),
      LocalShellProfileModel(
        id: 'cmd',
        name: '命令提示符 (CMD)',
        kind: 'cmd',
        badge: 'CMD',
        executable: r'C:\Windows\System32\cmd.exe',
        platform: 'windows',
        description: r'C:\Windows\System32\cmd.exe',
      ),
      LocalShellProfileModel(
        id: 'git-bash',
        name: 'Git Bash',
        kind: 'git-bash',
        badge: 'BASH',
        executable: r'C:\Program Files\Git\bin\bash.exe',
        args: ['--login', '-i'],
        platform: 'windows',
        description: r'C:\Program Files\Git\bin\bash.exe',
      ),
      LocalShellProfileModel(
        id: 'git-cmd',
        name: 'Git CMD',
        kind: 'git-cmd',
        badge: 'GIT',
        executable: r'C:\Program Files\Git\git-cmd.exe',
        args: ['--no-cd'],
        platform: 'windows',
        description: r'C:\Program Files\Git\git-cmd.exe',
      ),
      LocalShellProfileModel(
        id: 'wsl:Ubuntu-26.04',
        name: 'WSL · Ubuntu-26.04',
        kind: 'wsl',
        badge: 'WSL',
        executable: r'C:\Windows\System32\wsl.exe',
        args: ['-d', 'Ubuntu-26.04', '--cd', '~'],
        platform: 'windows',
        description: 'WSL 默认发行版 · Ubuntu-26.04',
      ),
    ];

void main() {
  testWidgets('Desktop displays auto-sniffed Windows shells, launches WSL/PS7, splits, restarts, and rescans', (
    tester,
  ) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final updatedShells = [
      ..._windowsSampleShells(),
      const LocalShellProfileModel(
        id: 'wsl:Debian',
        name: 'WSL · Debian',
        kind: 'wsl',
        badge: 'WSL',
        executable: r'C:\Windows\System32\wsl.exe',
        args: ['-d', 'Debian', '--cd', '~'],
        platform: 'windows',
        description: 'WSL 发行版 · Debian',
      ),
    ];

    final bridge = _LocalShellFakeBridge(
      platform: 'windows',
      initialShells: _windowsSampleShells(),
      refreshedShells: updatedShells,
    );
    final controller = WorkbenchController(bridge);
    addTearDown(controller.dispose);

    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    // Welcome view & sidebar show auto-detected environments.
    expect(find.byKey(const ValueKey('welcome-local-shells-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('sidebar-local-shells')), findsOneWidget);
    expect(find.byKey(const ValueKey('welcome-local-shell-pwsh')), findsOneWidget);
    expect(find.byKey(const ValueKey('welcome-local-shell-git-cmd')), findsOneWidget);
    expect(find.byKey(const ValueKey('welcome-local-shell-wsl:Ubuntu-26.04')), findsOneWidget);

    // Rescan updates newly detected WSL distro dynamically.
    await tester.tap(find.byKey(const ValueKey('welcome-local-rescan-btn')));
    await tester.pumpAndSettle();
    expect(bridge.calls.where((c) => c.$1 == 'listLocalShells'), hasLength(1));
    expect(find.byKey(const ValueKey('welcome-local-shell-wsl:Debian')), findsOneWidget);

    // Launch WSL from Welcome card.
    await tester.tap(find.byKey(const ValueKey('welcome-local-shell-wsl:Ubuntu-26.04')));
    await tester.pumpAndSettle();

    expect(controller.tabs, hasLength(1));
    final wslPane = controller.focusedPane!;
    expect(wslPane.isLocal, isTrue);
    expect(wslPane.protocolBadge, 'WSL');
    expect(wslPane.state, 'running');
    expect(
      bridge.calls.where((c) => c.$1 == 'openLocalSession').single.$2['profileId'],
      'wsl:Ubuntu-26.04',
    );

    // Local terminal pane displays WSL badge, hides SFTP drawer button, and shows Restart tooltip.
    expect(
      find.descendant(of: find.byType(TerminalPaneWidget), matching: find.text('WSL')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(TerminalPaneWidget),
        matching: find.byTooltip(controller.strings.t('terminal.sftp')),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byType(TerminalPaneWidget),
        matching: find.byTooltip(controller.strings.t('local.restart')),
      ),
      findsOneWidget,
    );

    // Split local terminal pane creates a second WSL pane side-by-side.
    await tester.tap(find.byTooltip(controller.strings.t('terminal.splitH')));
    await tester.pumpAndSettle();
    expect(controller.activeTab!.panes, hasLength(2));
    expect(controller.activeTab!.panes.every((p) => p.isLocal && p.protocolBadge == 'WSL'), isTrue);

    // Title bar quick-launch button opens the default PowerShell 7 shell in a new tab.
    await tester.tap(find.byKey(const ValueKey('titlebar-local-quick-btn')));
    await tester.pumpAndSettle();
    expect(controller.tabs, hasLength(2));
    expect(controller.focusedPane!.protocolBadge, 'PS7');

    // Restart local terminal closes previous session and opens a fresh one.
    final beforeSid = controller.focusedPane!.sessionId;
    await tester.tap(
      find.descendant(
        of: find.byType(TerminalPaneWidget),
        matching: find.byTooltip(controller.strings.t('local.restart')),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.focusedPane!.sessionId, isNot(beforeSid));
    expect(bridge.calls.any((c) => c.$1 == 'closeSession' && c.$2['sessionId'] == beforeSid), isTrue);

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Compact mobile / Android layout adapts local shell picker cleanly without overflow', (
    tester,
  ) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _LocalShellFakeBridge(
      platform: 'android',
      initialShells: const [
        LocalShellProfileModel(
          id: 'termux-zsh',
          name: 'Termux Zsh',
          kind: 'zsh',
          badge: 'ZSH',
          executable: '/data/data/com.termux/files/usr/bin/zsh',
          args: ['-l'],
          platform: 'android',
          description: '/data/data/com.termux/files/usr/bin/zsh',
          isDefault: true,
        ),
        LocalShellProfileModel(
          id: 'android-sh',
          name: 'Android Shell (sh)',
          kind: 'sh',
          badge: 'SH',
          executable: '/system/bin/sh',
          platform: 'android',
          description: '/system/bin/sh',
        ),
      ],
    );
    final controller = WorkbenchController(bridge);
    addTearDown(controller.dispose);

    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('mobile-local-shell-btn')), findsOneWidget);
    expect(find.byType(LocalShellEnvironmentsCard), findsOneWidget);
    expect(find.textContaining('Android'), findsWidgets);

    // Open Termux Zsh from mobile top bar picker menu.
    await tester.tap(find.byKey(const ValueKey('mobile-local-shell-btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Termux Zsh').last);
    await tester.pumpAndSettle();

    expect(controller.focusedPane?.isLocal, isTrue);
    expect(controller.focusedPane?.protocolBadge, 'ZSH');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
