// Run from app/ with flutter run --profile -d windows -t tool/terminal_frame_profile.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/terminal_viewport.dart';

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  final directory = await Directory.systemTemp.createTemp('orbit-frame-profile-');
  final bridge = OrbitBridge.open();
  final controller = WorkbenchController(bridge);
  final pane = TerminalPaneState(
    paneId: 'profile',
    sessionId: 'profile',
    title: 'Profile',
    address: '127.0.0.1',
    port: 0,
    username: 'profile',
  )..state = 'running';
  Process? fixture;
  var status = 0;
  try {
    final rates = (Platform.environment['ORBIT_PROFILE_FPS'] ?? '120,144,240')
        .split(',')
        .map(int.parse)
        .toList();
    final seconds = int.parse(Platform.environment['ORBIT_PROFILE_SECONDS'] ?? '10');
    if (seconds < 2 || rates.any((rate) => ![30, 60, 90, 120, 144, 240].contains(rate))) {
      throw ArgumentError('Use a supported frame rate and at least two seconds per workload.');
    }
    await bridge.initialize(directory.path);
    final process = fixture = await Process.start(Platform.environment['ORBIT_PROFILE_PYTHON'] ?? 'python', [
      Platform.environment['ORBIT_PROFILE_FIXTURE'] ?? 'tool/terminal_profile_server.py',
      directory.path,
    ]);
    unawaited(stderr.addStream(process.stderr));
    final lines = StreamIterator(process.stdout.transform(utf8.decoder).transform(const LineSplitter()));
    Future<String> line() async {
      if (!await lines.moveNext().timeout(Duration(seconds: seconds + 40))) {
        throw StateError('SSH fixture exited before completing the workload');
      }
      return lines.current;
    }

    final endpoint = jsonDecode(await line()) as Map<String, dynamic>;
    var updates = 0;
    bridge.onFrameDirty = (sid, generation) {
      updates++;
      pane.frameTick.value = generation;
    };
    runApp(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: TerminalViewport(controller: controller, pane: pane, focused: true, onRequestFocus: () {}),
        ),
      ),
    );
    await binding.endOfFrame;
    await Future<void>.delayed(const Duration(milliseconds: 350));
    await bridge
        .invoke('openSshSession', {
          'sessionId': 'profile',
          'address': '127.0.0.1',
          'port': endpoint['port'],
          'username': 'profile',
          'password': endpoint['password'],
          'cols': pane.cols,
          'rows': pane.rows,
        })
        .timeout(const Duration(seconds: 20));

    final displayHz = binding.platformDispatcher.views.first.display.refreshRate;
    final timings = <FrameTiming>[];
    binding.addTimingsCallback(timings.addAll);
    for (final hz in rates) {
      await bridge.invoke('savePreferences', AppPreferencesModel(terminalFrameRate: hz).toJson());
      for (final name in ['one_row', 'cjk_scroll', 'truecolor']) {
        process.stdin.writeln(jsonEncode([name, pane.cols, pane.rows, hz, seconds]));
        if (await line() != 'ready') throw StateError('Missing workload start');
        final initialUpdates = updates;
        final start = DateTime.now().microsecondsSinceEpoch;
        final sent = int.parse(await line());
        final updateCount = updates - initialUpdates;
        final end = DateTime.now().microsecondsSinceEpoch;
        // Profile-mode engines may deliver frame timings in batches.
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        final frames = timings.where((f) {
          final finish = f.timestampInMicroseconds(FramePhase.rasterFinishWallTime);
          return finish > start && finish <= end;
        }).toList();
        if (frames.isEmpty) throw StateError('No engine frames sampled for $name');
        int p99(List<int> values) => (values..sort())[(values.length * 0.99).ceil() - 1];
        final budget = 1000000 / displayHz;
        // FrameTiming cannot observe compositor presents. Report engine deadlines separately.
        final late = frames
            .where((f) => f.buildDuration.inMicroseconds > budget || f.rasterDuration.inMicroseconds > budget)
            .length;
        final intervals = <int>[
          for (var i = 1; i < frames.length; i++)
            frames[i].timestampInMicroseconds(FramePhase.vsyncStart) -
                frames[i - 1].timestampInMicroseconds(FramePhase.vsyncStart),
        ];
        final missed = intervals.fold(
          0,
          (total, gap) => total + ((gap / budget).round() - 1).clamp(0, 1000000),
        );
        // ignore: avoid_print
        print(
          jsonEncode({
            'scene': name,
            'cols': pane.cols,
            'rows': pane.rows,
            'targetHz': hz,
            'displayHz': displayHz,
            'sent': sent,
            'engineFrames': frames.length,
            'engineFps': frames.length * 1000000 / (end - start),
            'uiP99us': p99(frames.map((f) => f.buildDuration.inMicroseconds).toList()),
            'rasterP99us': p99(frames.map((f) => f.rasterDuration.inMicroseconds).toList()),
            'dirtyEvents': updateCount,
            'vsyncGapP99us': intervals.isEmpty ? null : p99(intervals),
            'estimatedMissedVsyncs': missed,
            'overDisplayBudget': late,
          }),
        );
        timings.clear();
      }
    }
  } catch (error, stack) {
    stderr.writeln('$error\n$stack');
    status = 1;
  } finally {
    fixture?.kill();
    await bridge.shutdown();
    await directory.delete(recursive: true);
  }
  exit(status);
}
