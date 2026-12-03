import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/main.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/widgets/host_sidebar.dart';
import 'package:graphite_orbit/widgets/split_workspace.dart';

class _ResizeTestBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async => BootstrapModel.fromJson({
        'platform': 'windows',
        'hosts': [
          {
            'id': 'h1',
            'name': 'Production Cluster Gateway Node 01',
            'address': '10.20.30.40',
            'port': 22,
            'username': 'deploy-admin',
            'group': 'Production',
            'favorite': true,
          },
        ],
        'localShells': [
          {
            'id': 'pwsh',
            'name': 'PowerShell 7',
            'kind': 'powershell',
            'executable': 'pwsh.exe',
            'badge': 'PS7',
            'isDefault': true,
          },
          {
            'id': 'wsl:Ubuntu-26.04',
            'name': 'WSL · Ubuntu-26.04-LongDistroName',
            'kind': 'wsl',
            'executable': 'wsl.exe',
            'badge': 'WSL',
          },
        ],
      });

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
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
  final temp = Directory.systemTemp.createTempSync('orbit-sidebar-resize-test-');
  addTearDown(() => temp.deleteSync(recursive: true));
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathProvider, (call) async => temp.path);
  addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Desktop HostSidebar and terminal workspace resize smoothly by dragging, clamp cleanly, and reset on double-tap',
    (tester) async {
      _mockSupportDirectory();
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _ResizeTestBridge();
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();

      final handleFinder = find.byKey(const ValueKey('sidebar-resize-handle'));
      final sidebarFinder = find.byType(HostSidebar);
      final workspaceFinder = find.byType(SplitWorkspaceView);

      expect(handleFinder, findsOneWidget);
      expect(sidebarFinder, findsOneWidget);
      expect(workspaceFinder, findsOneWidget);

      final initialSidebarW = tester.getSize(sidebarFinder).width;
      final initialWorkspaceW = tester.getSize(workspaceFinder).width;
      expect(controller.sidebarWidth, WorkbenchController.defaultSidebarWidth);

      // Drag right by +100px: sidebar grows, right terminal workspace shrinks by the exact same delta.
      await tester.drag(handleFinder, const Offset(100, 0));
      await tester.pumpAndSettle();

      expect(controller.sidebarWidth, greaterThan(WorkbenchController.defaultSidebarWidth + 70));
      final widenedSidebarW = tester.getSize(sidebarFinder).width;
      final narrowedWorkspaceW = tester.getSize(workspaceFinder).width;
      expect(widenedSidebarW - initialSidebarW, closeTo(initialWorkspaceW - narrowedWorkspaceW, 1.0));

      // Drag far left: clamps at minSidebarWidth (180px) with zero layout overflow.
      await tester.drag(handleFinder, const Offset(-500, 0));
      await tester.pumpAndSettle();
      expect(controller.sidebarWidth, WorkbenchController.minSidebarWidth);
      expect(tester.takeException(), isNull);

      // Drag far right: clamps at maxSidebarWidth (480px) while keeping terminal pane usable.
      await tester.drag(handleFinder, const Offset(700, 0));
      await tester.pumpAndSettle();
      expect(controller.sidebarWidth, WorkbenchController.maxSidebarWidth);
      expect(tester.getSize(workspaceFinder).width, greaterThanOrEqualTo(360));
      expect(tester.takeException(), isNull);

      // Double-tap handle resets sidebar back to defaultSidebarWidth (244px).
      final handleCenter = tester.getCenter(handleFinder);
      await tester.tapAt(handleCenter);
      await tester.pump(kDoubleTapMinTime);
      await tester.tapAt(handleCenter);
      await tester.pumpAndSettle();
      expect(controller.sidebarWidth, WorkbenchController.defaultSidebarWidth);

      // Collapsing sidebar unmounts HostSidebar and handle cleanly.
      controller.toggleSidebar();
      await tester.pumpAndSettle();
      expect(sidebarFinder, findsNothing);
      expect(handleFinder, findsNothing);
    },
  );
}
