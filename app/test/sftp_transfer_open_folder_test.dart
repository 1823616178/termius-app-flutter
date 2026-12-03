import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/utils/platform_file_io.dart';
import 'package:graphite_orbit/widgets/sftp_drawer.dart';
import 'package:graphite_orbit/widgets/sftp_page.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:path/path.dart' as p;

class _FakeBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  void emit(Map<String, dynamic> event) => _events.add(event);

  @override
  Future<BootstrapModel> initialize(String appDataDir) async => BootstrapModel.fromJson({});

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    calls.add((method, Map<String, dynamic>.from(payload)));
    return switch (method) {
      'openSftp' => {'sftpSessionId': 'sftp-1', 'home': '/srv'},
      'sftpList' => {'path': '/srv', 'parentPath': '/', 'entries': <dynamic>[]},
      'sftpStatFs' => {'supported': false},
      'listHosts' || 'listGroups' || 'listKnownHosts' => <dynamic>[],
      _ => <String, dynamic>{},
    };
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
  final temp = Directory.systemTemp.createTempSync('orbit-sftp-open-folder-test-');
  addTearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathProvider, (call) async => temp.path);
  addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
}

void main() {
  group('SftpTransferModel.canRevealLocalFolder', () {
    SftpTransferModel buildItem({
      required String direction,
      required String localPath,
      String status = 'completed',
    }) {
      return SftpTransferModel(
        transferId: 'tx-1',
        sessionId: 'sftp-1',
        direction: direction,
        name: 'archive.tar.gz',
        localPath: localPath,
        remotePath: '/srv/archive.tar.gz',
        totalBytes: 1024,
        transferredBytes: status == 'completed' ? 1024 : 512,
        speedBps: 0,
        status: status,
      );
    }

    test('is true only for downloads with a non-empty local path across statuses', () {
      for (final status in ['queued', 'running', 'completed', 'failed', 'cancelled']) {
        expect(
          buildItem(
            direction: 'download',
            localPath: r'C:\Downloads\archive.tar.gz',
            status: status,
          ).canRevealLocalFolder,
          isTrue,
          reason: 'download in status $status should allow opening folder',
        );
      }

      expect(
        buildItem(direction: 'download', localPath: '   ').canRevealLocalFolder,
        isFalse,
      );
      expect(
        buildItem(
          direction: 'upload',
          localPath: r'C:\Downloads\archive.tar.gz',
        ).canRevealLocalFolder,
        isFalse,
      );
    });
  });

  group('resolveRevealLocalTarget and revealLocalPathInFolder', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('orbit_reveal_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('resolves existing file with selectTarget=true and launches platform file manager', () async {
      final downloadedFile = File(p.join(tempDir.path, 'report, 2026.log'));
      await downloadedFile.writeAsString('ok');

      final target = await resolveRevealLocalTarget(downloadedFile.path);
      expect(target, isNotNull);
      expect(target!.path, p.normalize(downloadedFile.absolute.path));
      expect(target.selectTarget, isTrue);

      final launched = <(String, List<String>)>[];
      final res = await revealLocalPathInFolder(
        downloadedFile.path,
        processStarter: (exe, args) async {
          launched.add((exe, args));
          return true;
        },
      );

      expect(res, LocalFolderRevealResult.opened);
      expect(launched, hasLength(1));
      if (Platform.isWindows) {
        expect(launched.single.$1, 'explorer.exe');
        expect(launched.single.$2, ['/select,', p.normalize(downloadedFile.absolute.path)]);
      } else if (Platform.isMacOS) {
        expect(launched.single.$1, 'open');
        expect(launched.single.$2, ['-R', p.normalize(downloadedFile.absolute.path)]);
      } else if (Platform.isLinux) {
        expect(launched.single.$1, 'xdg-open');
        expect(launched.single.$2, [p.normalize(tempDir.absolute.path)]);
      }
    });

    test('falls back to opening parent folder when downloaded file does not exist yet', () async {
      final pendingFilePath = p.join(tempDir.path, 'in-progress.iso');
      final target = await resolveRevealLocalTarget(pendingFilePath);
      expect(target, isNotNull);
      expect(target!.path, p.normalize(tempDir.absolute.path));
      expect(target.selectTarget, isFalse);

      final launched = <(String, List<String>)>[];
      final res = await revealLocalPathInFolder(
        pendingFilePath,
        processStarter: (exe, args) async {
          launched.add((exe, args));
          return true;
        },
      );

      expect(res, LocalFolderRevealResult.opened);
      expect(launched, hasLength(1));
      expect(launched.single.$2, [p.normalize(tempDir.absolute.path)]);
    });

    test('opens existing directory directly without selecting parent', () async {
      final subDir = Directory(p.join(tempDir.path, 'bundle'));
      await subDir.create();

      final target = await resolveRevealLocalTarget(subDir.path);
      expect(target, isNotNull);
      expect(target!.path, p.normalize(subDir.absolute.path));
      expect(target.selectTarget, isFalse);
    });

    test('normalizes mixed slash paths on Windows', () async {
      final downloadedFile = File(p.join(tempDir.path, 'mixed.txt'));
      await downloadedFile.writeAsString('data');
      final forwardSlashPath = downloadedFile.path.replaceAll(r'\', '/');

      final target = await resolveRevealLocalTarget(forwardSlashPath);
      expect(target, isNotNull);
      expect(target!.path, p.normalize(downloadedFile.absolute.path));
      expect(target.selectTarget, isTrue);
    });

    test('returns notFound when path is empty or neither target nor parent exists', () async {
      final launched = <(String, List<String>)>[];
      final emptyRes = await revealLocalPathInFolder(
        '   ',
        processStarter: (exe, args) async {
          launched.add((exe, args));
          return true;
        },
      );
      expect(emptyRes, LocalFolderRevealResult.notFound);

      final missingPath = p.join(tempDir.path, 'deleted_dir', 'missing.bin');
      final missingRes = await revealLocalPathInFolder(
        missingPath,
        processStarter: (exe, args) async {
          launched.add((exe, args));
          return true;
        },
      );
      expect(missingRes, LocalFolderRevealResult.notFound);
      expect(launched, isEmpty);
    });

    test('returns failed when process launcher throws or returns false', () async {
      final downloadedFile = File(p.join(tempDir.path, 'err.txt'));
      await downloadedFile.writeAsString('x');

      final falseRes = await revealLocalPathInFolder(
        downloadedFile.path,
        processStarter: (_, _) async => false,
      );
      expect(falseRes, LocalFolderRevealResult.failed);

      final throwRes = await revealLocalPathInFolder(
        downloadedFile.path,
        processStarter: (_, _) async => throw const ProcessException('explorer.exe', []),
      );
      expect(throwRes, LocalFolderRevealResult.failed);
    });
  });

  group('SFTP task list open-folder buttons', () {
    testWidgets(
      'SftpDrawer shows open-folder button only for local downloads and invokes controller',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(420, 760));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        _mockSupportDirectory();

        final bridge = _FakeBridge();
        final controller = WorkbenchController(bridge);
        addTearDown(controller.dispose);
        await controller.initialize();

        final revealedPaths = <String>[];
        var nextResult = LocalFolderRevealResult.opened;
        controller.localFolderOpener = (path) async {
          revealedPaths.add(path);
          return nextResult;
        };
        controller.transferQueueOpen = true;

        await tester.pumpWidget(
          MaterialApp(
            theme: buildOrbitTheme(highContrast: false),
            home: Scaffold(
              body: SizedBox(
                width: 420,
                height: 700,
                child: ListenableBuilder(
                  listenable: controller,
                  builder: (context, _) => SftpDrawer(controller: controller),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        bridge.emit({
          'type': 'sftpProgress',
          'transferId': 'up-done',
          'sessionId': 'sftp-1',
          'direction': 'upload',
          'name': 'deploy.sh',
          'localPath': r'C:\work\deploy.sh',
          'remotePath': '/srv/deploy.sh',
          'totalBytes': 128,
          'transferredBytes': 128,
          'speedBps': 0,
          'status': 'completed',
        });
        bridge.emit({
          'type': 'sftpProgress',
          'transferId': 'down-running',
          'sessionId': 'sftp-1',
          'direction': 'download',
          'name': 'backup.tar.gz',
          'localPath': r'C:\Downloads\backup.tar.gz',
          'remotePath': '/srv/backup.tar.gz',
          'totalBytes': 4096,
          'transferredBytes': 1024,
          'speedBps': 512,
          'status': 'running',
        });
        bridge.emit({
          'type': 'sftpProgress',
          'transferId': 'down-failed',
          'sessionId': 'sftp-1',
          'direction': 'download',
          'name': 'broken.log',
          'localPath': r'C:\Downloads\broken.log',
          'remotePath': '/srv/broken.log',
          'totalBytes': 2048,
          'transferredBytes': 1024,
          'speedBps': 0,
          'status': 'failed',
          'resumable': true,
        });
        bridge.emit({
          'type': 'sftpProgress',
          'transferId': 'down-done',
          'sessionId': 'sftp-1',
          'direction': 'download',
          'name': 'nginx.conf',
          'localPath': r'C:\Downloads\nginx.conf',
          'remotePath': '/etc/nginx/nginx.conf',
          'totalBytes': 512,
          'transferredBytes': 512,
          'speedBps': 0,
          'status': 'completed',
        });
        bridge.emit({
          'type': 'sftpProgress',
          'transferId': 'down-empty-path',
          'sessionId': 'sftp-1',
          'direction': 'download',
          'name': 'orphan.txt',
          'localPath': '',
          'remotePath': '/srv/orphan.txt',
          'totalBytes': 64,
          'transferredBytes': 64,
          'speedBps': 0,
          'status': 'completed',
        });

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('drawer-tx-open-folder-up-done')), findsNothing);
        expect(find.byKey(const ValueKey('drawer-tx-open-folder-down-empty-path')), findsNothing);

        final doneBtn = find.byKey(const ValueKey('drawer-tx-open-folder-down-done'));
        final runningBtn = find.byKey(const ValueKey('drawer-tx-open-folder-down-running'));
        final failedBtn = find.byKey(const ValueKey('drawer-tx-open-folder-down-failed'));
        expect(doneBtn, findsOneWidget);
        expect(runningBtn, findsOneWidget);
        expect(failedBtn, findsOneWidget);

        final tooltip = tester.widget<Tooltip>(
          find.descendant(of: doneBtn, matching: find.byType(Tooltip)),
        );
        expect(tooltip.message, '打开所在文件夹');

        await tester.tap(doneBtn);
        await tester.pump();
        expect(revealedPaths, [r'C:\Downloads\nginx.conf']);

        await tester.tap(runningBtn);
        await tester.pump();
        expect(revealedPaths.last, r'C:\Downloads\backup.tar.gz');

        // Verify failure & not-found notices in zh-CN and en-US.
        nextResult = LocalFolderRevealResult.notFound;
        await tester.tap(failedBtn);
        await tester.pump();
        expect(controller.noticeMessage, '本地文件夹不存在');

        nextResult = LocalFolderRevealResult.failed;
        await tester.tap(doneBtn);
        await tester.pump();
        expect(controller.noticeMessage, '无法打开所在文件夹');

        await controller.updatePreferences(controller.preferences.copyWith(locale: 'en-US'));
        await tester.pumpAndSettle();

        final enTooltip = tester.widget<Tooltip>(
          find.descendant(of: doneBtn, matching: find.byType(Tooltip)),
        );
        expect(enTooltip.message, 'Show in Folder');

        nextResult = LocalFolderRevealResult.copiedOnMobile;
        await tester.tap(doneBtn);
        await tester.pump();
        expect(controller.noticeMessage, r'Saved to: C:\Downloads\nginx.conf (path copied)');

        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'SftpPage shows open-folder button for all local downloads in wide and compact layouts',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        _mockSupportDirectory();

        final bridge = _FakeBridge();
        final controller = WorkbenchController(bridge);
        addTearDown(controller.dispose);
        await controller.initialize();

        final revealedPaths = <String>[];
        controller.localFolderOpener = (path) async {
          revealedPaths.add(path);
          return LocalFolderRevealResult.opened;
        };

        await tester.pumpWidget(
          MaterialApp(
            theme: buildOrbitTheme(highContrast: false),
            home: Scaffold(
              body: ListenableBuilder(
                listenable: controller,
                builder: (context, _) => SftpPage(
                  controller: controller,
                  onNewHost: () {},
                  onEditHost: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        bridge.emit({
          'type': 'sftpProgress',
          'transferId': 'page-up-1',
          'sessionId': 'sftp-1',
          'direction': 'upload',
          'name': 'release.zip',
          'localPath': r'C:\build\release.zip',
          'remotePath': '/srv/release.zip',
          'totalBytes': 1024,
          'transferredBytes': 1024,
          'speedBps': 0,
          'status': 'completed',
        });
        bridge.emit({
          'type': 'sftpProgress',
          'transferId': 'page-down-run',
          'sessionId': 'sftp-1',
          'direction': 'download',
          'name': 'stream.bin',
          'localPath': r'C:\Downloads\stream.bin',
          'remotePath': '/srv/stream.bin',
          'totalBytes': 8192,
          'transferredBytes': 2048,
          'speedBps': 1024,
          'status': 'running',
        });
        bridge.emit({
          'type': 'sftpProgress',
          'transferId': 'page-down-done',
          'sessionId': 'sftp-1',
          'direction': 'download',
          'name': 'config.yaml',
          'localPath': r'C:\Downloads\config.yaml',
          'remotePath': '/etc/app/config.yaml',
          'totalBytes': 256,
          'transferredBytes': 256,
          'speedBps': 0,
          'status': 'completed',
        });

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('page-tx-open-folder-page-up-1')), findsNothing);

        final doneBtn = find.byKey(const ValueKey('page-tx-open-folder-page-down-done'));
        final runBtn = find.byKey(const ValueKey('page-tx-open-folder-page-down-run'));
        expect(doneBtn, findsOneWidget);
        expect(runBtn, findsOneWidget);

        // Wide desktop layout shows icon + label on completed downloads and icon-only while running.
        expect(
          find.descendant(of: doneBtn, matching: find.byIcon(LucideIcons.folderOpen)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: doneBtn, matching: find.text('打开所在文件夹')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: runBtn, matching: find.byIcon(LucideIcons.folderOpen)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: runBtn, matching: find.text('打开所在文件夹')),
          findsNothing,
        );

        await tester.tap(doneBtn);
        await tester.pump();
        await tester.tap(runBtn);
        await tester.pump();
        expect(revealedPaths, [
          r'C:\Downloads\config.yaml',
          r'C:\Downloads\stream.bin',
        ]);

        // Compact layout collapses completed button to icon-only to avoid horizontal overflow.
        await tester.binding.setSurfaceSize(const Size(420, 800));
        await tester.pumpAndSettle();

        expect(doneBtn, findsOneWidget);
        expect(
          find.descendant(of: doneBtn, matching: find.text('打开所在文件夹')),
          findsNothing,
        );
        expect(
          find.descendant(of: doneBtn, matching: find.byIcon(LucideIcons.folderOpen)),
          findsOneWidget,
        );

        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
