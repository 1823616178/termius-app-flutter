import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/main.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/ssh_connecting_3d.dart';
import 'package:graphite_orbit/widgets/sword_array_3d.dart';

class _DelayedInitBridge implements OrbitBridge {
  _DelayedInitBridge(this.initCompleter);

  final Completer<BootstrapModel> initCompleter;
  final _events = StreamController<Map<String, dynamic>>.broadcast();

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) => initCompleter.future;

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

void main() {
  test('SwordArraySimulation spawns 100 swords across all 8 3D octants and forms 4 tiers', () {
    final swords = SwordArraySimulation.swords;
    expect(kSwordArrayCount, 100);
    expect(swords, hasLength(100));

    // Verify 4-tier breakdown: 12 + 24 + 36 + 28 = 100
    final tierCounts = <int, int>{};
    final octantCounts = <int, int>{};
    for (final s in swords) {
      tierCounts[s.tier] = (tierCounts[s.tier] ?? 0) + 1;
      final octant = (s.spawnDir.x >= 0 ? 1 : 0) |
          (s.spawnDir.y >= 0 ? 2 : 0) |
          (s.spawnDir.z >= 0 ? 4 : 0);
      octantCounts[octant] = (octantCounts[octant] ?? 0) + 1;
      expect(s.spawnDir.length, closeTo(1.0, 1e-5));
      expect(s.scatterDir.length, closeTo(1.0, 1e-5));
    }

    expect(tierCounts, {0: 12, 1: 24, 2: 36, 3: 28});
    // Every single one of the 8 3D octants must contribute incoming flying swords.
    expect(octantCounts.length, 8);
    for (var oct = 0; oct < 8; oct++) {
      expect(octantCounts[oct], greaterThanOrEqualTo(6), reason: 'Octant $oct');
    }

    // At launch time each sword starts far outside the formation, then converges
    // cleanly onto its tier radius by peak formation phase.
    for (final s in swords) {
      final launchPose = SwordArraySimulation.evaluatePose(s, s.arriveDelay + 0.01);
      expect(launchPose.position.length, greaterThan(4.5));
      expect(launchPose.formationLock, lessThan(0.1));

      final formedPose = SwordArraySimulation.evaluatePose(
        s,
        kSwordArrayReducedMotionPhase,
      );
      expect(formedPose.formationLock, closeTo(1.0, 1e-6));
      expect(formedPose.visibility, closeTo(1.0, 1e-6));
      expect(formedPose.position.length, closeTo(s.formationRadius, 0.25));
    }
  });

  test('All 100 sword poses keep valid right-handed orthonormal 3D frames across full cycle', () {
    final swords = SwordArraySimulation.swords;
    for (var step = 0; step <= 40; step++) {
      final phase = step * (kSwordArrayCycleSeconds * 1.4 / 40.0);
      for (final s in swords) {
        final pose = SwordArraySimulation.evaluatePose(s, phase, authBlend: 0.4);
        expect(pose.position.x.isFinite, isTrue);
        expect(pose.position.y.isFinite, isTrue);
        expect(pose.position.z.isFinite, isTrue);

        expect(pose.right.length, closeTo(1.0, 1e-4));
        expect(pose.up.length, closeTo(1.0, 1e-4));
        expect(pose.forward.length, closeTo(1.0, 1e-4));
        expect(pose.right.dot(pose.up).abs(), lessThan(1e-4));
        expect(pose.right.dot(pose.forward).abs(), lessThan(1e-4));
        expect(pose.up.dot(pose.forward).abs(), lessThan(1e-4));
        // Right-handed basis: (R x U) . F == +1
        expect(pose.right.cross(pose.up).dot(pose.forward), closeTo(1.0, 1e-4));
      }
    }
  });

  test('3D Chinese Jian and Zhen-Yan meshes have outward-facing triangle winding', () {
    final jian = SwordMesh3d.jian;
    expect(jian.vertices.length, 24);
    expect(jian.faces.length, 32);

    for (final f in jian.faces) {
      final v0 = jian.vertices[f.a];
      final v1 = jian.vertices[f.b];
      final v2 = jian.vertices[f.c];
      final normal = (v1 - v0).cross(v2 - v0);
      expect(normal.lengthSquared, greaterThan(1e-10));
      final partCenter = switch (f.material) {
        SwordPartMaterial.blade => const Vec3(0.0, 0.0, 0.12),
        SwordPartMaterial.guard => f.a == 23 || f.b == 23 || f.c == 23
            ? const Vec3(0.0, 0.0, -0.33)
            : const Vec3(0.0, 0.0, -0.195),
        SwordPartMaterial.hilt => const Vec3(0.0, 0.0, -0.33),
      };
      final centroid = (v0 + v1 + v2) * (1.0 / 3.0) - partCenter;
      expect(normal.dot(centroid), greaterThan(0.0));
    }

    final core = SwordMesh3d.zhenYanCore;
    expect(core.faces.length, 8);
    for (final f in core.faces) {
      final v0 = core.vertices[f.a];
      final v1 = core.vertices[f.b];
      final v2 = core.vertices[f.c];
      final normal = (v1 - v0).cross(v2 - v0);
      final centroid = (v0 + v1 + v2) * (1.0 / 3.0);
      expect(normal.dot(centroid), greaterThan(0.0));
    }
  });

  test('SwordArray3dPainter renders batched native GPU drawVertices across all choreography phases', () async {
    const tokens = OrbitColorTokens.obsidianGold;
    final phases = [
      kSwordArrayInitialPhase, // Active fly-in
      1.35, // Mid convergence storm
      2.15, // Formation lock + expanding shockwave
      kSwordArrayReducedMotionPhase, // Peak 100-sword formation
      6.45, // Outward scatter
    ];

    for (final phase in phases) {
      final painter = SwordArray3dPainter(
        repaint: const AlwaysStoppedAnimation<double>(0),
        getPhase: () => phase,
        getAuthBlend: () => phase > 2.0 ? 0.8 : 0.0,
        getCamYaw: () => 0.15,
        getCamPitch: () => -0.1,
        tokens: tokens,
      );

      // Verify batched drawVertices call count (1 main sorted 3D mesh batch + up to 1 glow batch).
      final recordingCanvas = TestRecordingCanvas();
      painter.paint(recordingCanvas, const Size(480, 320));
      final drawVerticesCalls = recordingCanvas.invocations
          .where((call) => call.invocation.memberName == #drawVertices)
          .length;
      expect(drawVerticesCalls, inInclusiveRange(1, 2), reason: 'phase=$phase');

      // Verify actual offscreen rasterization produces visible gold/jade pixels.
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      painter.paint(canvas, const Size(240, 240));
      final picture = recorder.endRecording();
      final image = await picture.toImage(240, 240);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      expect(byteData, isNotNull);
      final bytes = byteData!.buffer.asUint8List();
      var litPixels = 0;
      for (var i = 0; i < bytes.length; i += 4) {
        if (bytes[i + 3] > 24 && (bytes[i] > 60 || bytes[i + 1] > 60)) {
          litPixels++;
        }
      }
      expect(litPixels, greaterThan(400), reason: 'phase=$phase should render visible 3D swords');
      image.dispose();
      picture.dispose();
    }
  });

  testWidgets('Global app initialization displays native 3D 100-sword loader on desktop and mobile', (
    tester,
  ) async {
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProvider, (call) async => '.');
    addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));

    for (final surfaceSize in const [Size(1340, 860), Size(390, 844)]) {
      await tester.binding.setSurfaceSize(surfaceSize);
      final initCompleter = Completer<BootstrapModel>();
      final controller = WorkbenchController(_DelayedInitBridge(initCompleter));
      addTearDown(controller.dispose);

      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 80));

      expect(find.byKey(const ValueKey('app-init-loading-3d')), findsOneWidget);
      expect(find.byType(Orbit3dLoadingIndicator), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      // Complete initialization -> global 3D loader unmounts cleanly.
      initCompleter.complete(BootstrapModel.fromJson({}));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-init-loading-3d')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    }
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('SshConnecting3dOverlay and OrbitMini3dIndicator animate smoothly and honor reduced motion', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: const Scaffold(
          body: SizedBox(
            width: 720,
            height: 480,
            child: Column(
              children: [
                OrbitMini3dIndicator(
                  size: 14,
                  color: Color(0xFF171209),
                  coreColor: Color(0xFF171209),
                ),
                Expanded(
                  child: SshConnecting3dOverlay(
                    title: 'prod-sword-01',
                    endpoint: 'ops@10.0.0.8:22',
                    state: 'connecting',
                    statusMessage: '',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    final rect = tester.getRect(find.byType(SshConnecting3dOverlay));
    await mouse.moveTo(rect.topLeft + const Offset(40, 40));
    await tester.pump(const Duration(milliseconds: 120));
    await mouse.moveTo(rect.bottomRight - const Offset(40, 40));
    await tester.pump(const Duration(milliseconds: 120));
    expect(tester.takeException(), isNull);

    // Verify reduced motion settles immediately without infinite ticker loops.
    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: const MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: Center(
              child: Orbit3dLoadingIndicator(size: 120, label: '百剑归宗'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('百剑归宗'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
