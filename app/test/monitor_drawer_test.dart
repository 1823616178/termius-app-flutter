import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/monitor_models.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/monitor_drawer.dart';

class _MonitorFakeBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async {
    return BootstrapModel.fromJson({
      'platform': 'windows',
      'hosts': [
        {
          'id': 'h-mon',
          'name': 'AI Node',
          'address': '10.0.0.99',
          'port': 22,
          'username': 'root',
          'auth': 'password',
          'keepalive': 30,
          'group': '',
          'notes': '',
          'favorite': false,
          'hasPassword': true,
          'updatedAt': '2026-12-01T00:00:00Z',
        },
      ],
      'encryption': {'available': true, 'backend': 'dpapi'},
    });
  }

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    calls.add((method, Map<String, dynamic>.from(payload)));
    switch (method) {
      case 'listHosts':
      case 'listGroups':
      case 'listKnownHosts':
      case 'listTunnels':
      case 'listTunnelStatuses':
      case 'listLocalShells':
      case 'listTerminalAdapters':
        return const <dynamic>[];
      case 'openSshSession':
      case 'openMultiplexedSession':
        return {
          'id': payload['sessionId'],
          'title': payload['title'] ?? 'AI Node',
          'address': '10.0.0.99',
          'port': 22,
          'username': 'root',
          'mode': 'shell',
        };
      case 'fetchServerMonitor':
        final secs = (payload['sections'] as List<dynamic>? ?? const ['full'])
            .map((e) => e.toString())
            .toList();
        return {
          'capturedAtMs': 1700000000000,
          'platform': 'linux',
          'sections': secs,
          'overview': {
            'hostname': 'gpu-node-01',
            'osName': 'Ubuntu 24.04 LTS',
            'kernel': '6.8.0',
            'arch': 'x86_64',
            'uptimeSecs': 172800,
            'cpuModel': 'AMD EPYC',
            'cpuCores': 16,
            'cpuPercent': 42.5,
            'cpuUserPercent': 35.0,
            'cpuSystemPercent': 7.5,
            'cpuIowaitPercent': 0.5,
            'perCorePercent': [40.0, 45.0],
            'load1': 2.1,
            'load5': 1.8,
            'load15': 1.5,
            'memTotalBytes': 16 * 1024 * 1024 * 1024,
            'memUsedBytes': 8 * 1024 * 1024 * 1024,
            'memAvailableBytes': 8 * 1024 * 1024 * 1024,
            'memBuffersBytes': 256 * 1024 * 1024,
            'memCachedBytes': 2 * 1024 * 1024 * 1024,
            'memPercent': 50.0,
            'swapTotalBytes': 4 * 1024 * 1024 * 1024,
            'swapUsedBytes': 512 * 1024 * 1024,
            'swapPercent': 12.5,
            'netRxBytesPerSec': 2097152.0,
            'netTxBytesPerSec': 524288.0,
            'diskReadBytesPerSec': 1048576.0,
            'diskWriteBytesPerSec': 262144.0,
          },
          'disks': [
            {
              'filesystem': '/dev/nvme0n1p1',
              'mountPoint': '/',
              'fsType': 'ext4',
              'totalBytes': 100 * 1024 * 1024 * 1024,
              'usedBytes': 62 * 1024 * 1024 * 1024,
              'availableBytes': 38 * 1024 * 1024 * 1024,
              'usedPercent': 62.0,
              'inodesTotal': 1000000,
              'inodesUsed': 180000,
              'inodesPercent': 18.0,
            },
          ],
          'gpus': [
            {
              'index': 0,
              'name': 'NVIDIA RTX 4090',
              'utilPercent': 75.0,
              'memUsedMb': 16384,
              'memTotalMb': 24576,
              'tempC': 66.0,
              'powerW': 310.0,
            },
          ],
          'processes': [
            {
              'pid': 2048,
              'ppid': 1,
              'user': 'ml',
              'cpuPercent': 38.2,
              'memPercent': 12.4,
              'rssBytes': 2 * 1024 * 1024 * 1024,
              'state': 'Rl',
              'elapsed': '02:15:00',
              'command': 'python3 train.py --gpu 0',
            },
          ],
          'ports': [
            {
              'protocol': 'tcp',
              'address': '0.0.0.0',
              'port': 8080,
              'pid': 512,
              'process': 'nginx',
            },
          ],
          'dockerAvailable': true,
          'containers': [
            {
              'id': 'a1b2c3d4',
              'name': 'vllm-server',
              'image': 'vllm/vllm-openai:latest',
              'state': 'running',
              'status': 'Up 4 hours',
              'ports': '0.0.0.0:8000->8000/tcp',
            },
          ],
          'systemdAvailable': true,
          'services': [
            {
              'unit': 'nginx.service',
              'load': 'loaded',
              'active': 'active',
              'sub': 'running',
              'description': 'High performance web server',
            },
          ],
        };
      case 'startTunnel':
        return {
          'tunnelId': 'ephemeral-1',
          'sshSessionId': payload['sshSessionId'],
          'name': 'nginx:8080',
          'type': 'L',
          'listenHost': '127.0.0.1',
          'listenPort': 8080,
          'boundPort': 8080,
          'destHost': '127.0.0.1',
          'destPort': 8080,
          'ephemeral': true,
          'state': 'running',
        };
      default:
        return {'ok': true};
    }
  }

  @override
  ViewportSnapshot? getViewportSnapshot(
    String sessionId,
    int lastGeneration, {
    void Function()? onBusy,
  }) => null;

  @override
  Future<void> shutdown() async => _events.close();

  @override
  void dispose() => unawaited(_events.close());
}

void _mockSupportDirectory() {
  final temp = Directory.systemTemp.createTempSync('orbit-monitor-test-');
  addTearDown(() => temp.deleteSync(recursive: true));
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathProvider, (call) async => temp.path);
  addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
}

void main() {
  test('monitor merge accepts an explicitly empty disk section', () {
    const previous = ServerMonitorSnapshotModel(
      capturedAtMs: 1,
      platform: 'linux',
      sections: ['disks'],
      disks: [
        DiskMountModel(
          filesystem: '/dev/sda1',
          mountPoint: '/',
          fsType: 'ext4',
          totalBytes: 100,
          usedBytes: 50,
          availableBytes: 50,
          usedPercent: 50,
        ),
      ],
    );
    const next = ServerMonitorSnapshotModel(
      capturedAtMs: 2,
      platform: 'linux',
      sections: ['disks'],
      disks: [],
    );

    expect(previous.mergeFrom(next).disks, isEmpty);
  });

  testWidgets(
    'MonitorDrawer displays telemetry across all 5 tabs and forwards listening ports',
    (tester) async {
      _mockSupportDirectory();
      final bridge = _MonitorFakeBridge();
      final ctrl = WorkbenchController(bridge);
      await ctrl.initialize();
      await ctrl.openHostTab(ctrl.hosts.first);
      final pane = ctrl.focusedPane!;
      ctrl.monitorAutoRefresh =
          false; // Keep timer deterministic in widget test.
      ctrl.toggleMonitorDrawer(pane: pane);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(
            body: SizedBox(
              width: 440,
              height: 760,
              child: ListenableBuilder(
                listenable: ctrl,
                builder: (_, _) => MonitorDrawer(controller: ctrl),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Overview tab: CPU, Memory, GPU
      expect(find.text('42.5%'), findsOneWidget);
      expect(find.text('50.0%'), findsOneWidget);
      expect(find.textContaining('RTX 4090'), findsOneWidget);
      // Host cache updated for HostsPage live badge!
      expect(ctrl.monitorSnapshotForHost('h-mon')?.overview.cpuPercent, 42.5);

      // Disks tab
      await tester.tap(find.text('硬盘'));
      await tester.pumpAndSettle();
      expect(find.text('/'), findsOneWidget);
      expect(find.text('18%'), findsOneWidget);

      // Processes tab
      await tester.tap(find.text('进程'));
      await tester.pumpAndSettle();
      expect(find.textContaining('train.py'), findsOneWidget);

      // Ports tab -> click Forward -> creates ephemeral -L tunnel
      await tester.tap(find.text('端口'));
      await tester.pumpAndSettle();
      expect(find.text('0.0.0.0:8080'), findsOneWidget);
      await tester.tap(find.text('转发'));
      await tester.pumpAndSettle();
      expect(bridge.calls.any((c) => c.$1 == 'startTunnel'), isTrue);

      // Services tab -> Docker & systemd + open multiplexed docker shell
      ctrl.toggleMonitorDrawer(pane: pane);
      await tester.pumpAndSettle();
      await tester.tap(find.text('服务'));
      await tester.pumpAndSettle();
      expect(find.text('vllm-server'), findsOneWidget);
      expect(find.text('nginx.service'), findsOneWidget);
      await tester.tap(find.text('进入终端'));
      await tester.pumpAndSettle();
      final mux = bridge.calls
          .where((c) => c.$1 == 'openMultiplexedSession')
          .toList();
      expect(mux, hasLength(1));
      expect(mux.first.$2['dockerExecId'], 'a1b2c3d4');

      ctrl.dispose();
    },
  );
}
