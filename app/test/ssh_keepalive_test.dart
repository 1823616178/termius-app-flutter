import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/dialogs.dart';
import 'package:graphite_orbit/widgets/settings_page.dart';

class _RecordingBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async =>
      BootstrapModel.fromJson({
        'platform': Platform.operatingSystem,
        'hosts': const <dynamic>[],
        'groups': const <dynamic>[],
        'knownHosts': const <dynamic>[],
      });

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    calls.add((method, Map<String, dynamic>.from(payload)));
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('AppPreferencesModel parses, clamps, and serializes SSH keepalive fields', () {
    final defaults = AppPreferencesModel.fromJson(const {});
    expect(defaults.sshKeepaliveInterval, 30);
    expect(defaults.sshKeepaliveOverrideHost, isFalse);
    expect(defaults.sshKeepaliveMaxCount, 3);
    expect(defaults.sshKeepaliveMaxDurationMinutes, 0);
    expect(defaults.sshKeepaliveAntiIdleNul, isFalse);

    final clamped = AppPreferencesModel.fromJson(const {
      'sshKeepaliveInterval': 99999,
      'sshKeepaliveOverrideHost': true,
      'sshKeepaliveMaxCount': 50,
      'sshKeepaliveMaxDurationMinutes': 50000,
      'sshKeepaliveAntiIdleNul': true,
    });
    expect(clamped.sshKeepaliveInterval, 3600);
    expect(clamped.sshKeepaliveOverrideHost, isTrue);
    expect(clamped.sshKeepaliveMaxCount, 20);
    expect(clamped.sshKeepaliveMaxDurationMinutes, 10080);
    expect(clamped.sshKeepaliveAntiIdleNul, isTrue);

    final roundtrip = AppPreferencesModel.fromJson(clamped.toJson());
    expect(roundtrip.sshKeepaliveInterval, 3600);
    expect(roundtrip.sshKeepaliveOverrideHost, isTrue);
    expect(roundtrip.sshKeepaliveMaxCount, 20);
    expect(roundtrip.sshKeepaliveMaxDurationMinutes, 10080);
    expect(roundtrip.sshKeepaliveAntiIdleNul, isTrue);
  });

  testWidgets('SettingsPage updates SSH keepalive interval, override, duration, and anti-TMOUT live', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final temp = Directory.systemTemp.createTempSync('orbit-keepalive-ui-');
    addTearDown(() => temp.deleteSync(recursive: true));
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProvider, (_) async => temp.path);
    addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));

    final bridge = _RecordingBridge();
    final ctrl = WorkbenchController(bridge);
    await ctrl.initialize();
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: AnimatedBuilder(
            animation: ctrl,
            builder: (context, _) => SettingsPage(controller: ctrl),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final section = find.byKey(const ValueKey('settings-ssh-keepalive-section'));
    await tester.scrollUntilVisible(section, 250, scrollable: find.byType(Scrollable).first);
    expect(section, findsOneWidget);

    // Preset chip tap: 60s
    final chip60 = find.descendant(of: section, matching: find.text('60s'));
    await tester.ensureVisible(chip60);
    await tester.tap(chip60);
    await tester.pumpAndSettle();
    expect(ctrl.preferences.sshKeepaliveInterval, 60);

    // Custom numeric input above 3600 clamps to 3600 on submit.
    final intervalInput = find.byKey(const ValueKey('ssh-keepalive-interval-input'));
    await tester.ensureVisible(intervalInput);
    await tester.enterText(intervalInput, '9999');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(ctrl.preferences.sshKeepaliveInterval, 3600);

    // Toggle global override switch.
    final overrideSwitch = find.byKey(const ValueKey('ssh-keepalive-override-switch'));
    await tester.ensureVisible(overrideSwitch);
    await tester.tap(overrideSwitch);
    await tester.pumpAndSettle();
    expect(ctrl.preferences.sshKeepaliveOverrideHost, isTrue);

    // Duration preset: 2 小时 (120 min).
    final chip2h = find.descendant(of: section, matching: find.text('2 小时'));
    await tester.ensureVisible(chip2h);
    await tester.tap(chip2h);
    await tester.pumpAndSettle();
    expect(ctrl.preferences.sshKeepaliveMaxDurationMinutes, 120);

    // Toggle anti-TMOUT NUL switch.
    final antiIdleSwitch = find.byKey(const ValueKey('ssh-keepalive-anti-idle-switch'));
    await tester.ensureVisible(antiIdleSwitch);
    await tester.tap(antiIdleSwitch);
    await tester.pumpAndSettle();
    expect(ctrl.preferences.sshKeepaliveAntiIdleNul, isTrue);

    final summaryText =
        tester.widget<Text>(find.byKey(const ValueKey('ssh-keepalive-summary'))).data ?? '';
    expect(summaryText, contains('60 分钟'));
    expect(summaryText, contains('空闲 2 小时后停止'));
    expect(summaryText, contains('防 TMOUT 已开启'));
    expect(summaryText, contains('已统一覆盖全部主机'));

    await ctrl.flushPreferences();
    final savedCall = bridge.calls.lastWhere((c) => c.$1 == 'savePreferences');
    expect(savedCall.$2['sshKeepaliveInterval'], 3600);
    expect(savedCall.$2['sshKeepaliveOverrideHost'], isTrue);
    expect(savedCall.$2['sshKeepaliveMaxDurationMinutes'], 120);
    expect(savedCall.$2['sshKeepaliveAntiIdleNul'], isTrue);
  });

  testWidgets('HostEditorDialog inherits defaultKeepalive, validates <= 3600, and displays override notice', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    Map<String, dynamic>? saved;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: HostEditorDialog(
            groups: const [],
            encryptionAvailable: false,
            defaultKeepalive: 45,
            globalKeepaliveOverride: true,
            onSave: (input) async => saved = input,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final keepaliveField = find.byKey(const ValueKey('host-editor-keepalive-input'));
    expect(tester.widget<TextField>(keepaliveField).controller?.text, '45');
    expect(find.textContaining('全局保活覆盖（45s）'), findsOneWidget);

    // Fill required name (at 0) and address (at 2; at 1 is group), enter invalid keepalive 3601.
    final textFields = find.byType(TextField);
    await tester.enterText(textFields.at(0), 'prod-node');
    await tester.enterText(textFields.at(2), '10.0.0.8');
    await tester.ensureVisible(keepaliveField);
    await tester.enterText(keepaliveField, '3601');
    await tester.tap(find.text('保存主机'));
    await tester.pumpAndSettle();
    expect(saved, isNull);
    expect(
      find.text('保活心跳间隔需为 0–3600 之间的整数（0 表示关闭）'),
      findsOneWidget,
    );

    // Pick 120s chip and save successfully.
    final chip120 = find.text('120s');
    await tester.ensureVisible(chip120);
    await tester.tap(chip120);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存主机'));
    await tester.pumpAndSettle();
    expect(saved, isNotNull);
    expect(saved!['keepalive'], 120);
  });

  test('Real FFI bridge persists and clamps SSH keepalive preferences across restarts', () async {
    final dir = await Directory.systemTemp.createTemp('orbit_keepalive_ffi_');
    var bridge = OrbitBridge.open();
    try {
      await bridge.initialize(dir.path);
      final raw = AppPreferencesModel(
        sshKeepaliveInterval: 75,
        sshKeepaliveOverrideHost: true,
        sshKeepaliveMaxCount: 10,
        sshKeepaliveMaxDurationMinutes: 180,
        sshKeepaliveAntiIdleNul: true,
      ).toJson();
      // Pass out-of-range values to confirm Rust savePreferences clamps them.
      raw['sshKeepaliveInterval'] = 7200;
      raw['sshKeepaliveMaxCount'] = 99;
      raw['sshKeepaliveMaxDurationMinutes'] = 99999;

      final saved = await bridge.invoke('savePreferences', raw) as Map<String, dynamic>;
      expect(saved['sshKeepaliveInterval'], 3600);
      expect(saved['sshKeepaliveMaxCount'], 20);
      expect(saved['sshKeepaliveMaxDurationMinutes'], 10080);

      await bridge.invoke(
        'savePreferences',
        AppPreferencesModel(
          sshKeepaliveInterval: 75,
          sshKeepaliveOverrideHost: true,
          sshKeepaliveMaxCount: 10,
          sshKeepaliveMaxDurationMinutes: 180,
          sshKeepaliveAntiIdleNul: true,
        ).toJson(),
      );
      await bridge.shutdown();

      bridge = OrbitBridge.open();
      final restored = await bridge.initialize(dir.path);
      expect(restored.preferences.sshKeepaliveInterval, 75);
      expect(restored.preferences.sshKeepaliveOverrideHost, isTrue);
      expect(restored.preferences.sshKeepaliveMaxCount, 10);
      expect(restored.preferences.sshKeepaliveMaxDurationMinutes, 180);
      expect(restored.preferences.sshKeepaliveAntiIdleNul, isTrue);
    } finally {
      await bridge.shutdown();
      await dir.delete(recursive: true);
    }
  });
}
