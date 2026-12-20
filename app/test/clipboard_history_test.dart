import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/main.dart';
import 'package:graphite_orbit/models/clipboard_entry.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/widgets/clipboard_history_page.dart';
import 'package:graphite_orbit/widgets/command_handbook_page.dart';

class _ClipboardTestBridge implements OrbitBridge {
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
      'listHosts' || 'listGroups' || 'listKnownHosts' => <dynamic>[],
      'openSshSession' => {'id': payload['sessionId']},
      'openSftp' => {'sftpSessionId': 'sftp-clip', 'home': '/srv'},
      'sftpList' => {'path': '/srv', 'parentPath': '/', 'entries': <dynamic>[]},
      'sftpStatFs' => {'supported': false},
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

Directory _mockSupportDir() {
  final temp = Directory.systemTemp.createTempSync('orbit-clipboard-test-');
  addTearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathProvider, (call) async => temp.path);
  addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
  return temp;
}

void main() {
  group('ClipboardEntryModel & WorkbenchController history', () {
    test('deduplicates, pins, deletes, clears unpinned, syncs system clipboard, and persists', () async {
      _mockSupportDir();
      final writes = <String>[];
      String? systemText;

      final ctrl = WorkbenchController(_ClipboardTestBridge())
        ..clipboardWriter = (text) async {
          writes.add(text);
          systemText = text;
        }
        ..clipboardReader = () async => systemText;
      await ctrl.initialize();

      // Blank strings and oversized strings are ignored in history.
      expect(ctrl.recordClipboardText('   \n  '), isNull);
      expect(
        ctrl.recordClipboardText('a' * (WorkbenchController.maxClipboardEntryChars + 1)),
        isNull,
      );

      await ctrl.copyText('ssh ops@10.0.0.1', source: ClipboardEntrySource.terminal);
      await ctrl.copyText('line1\nline2\nline3', source: ClipboardEntrySource.handbook);
      expect(ctrl.clipboardHistory, hasLength(2));
      expect(ctrl.clipboardHistory.first.text, 'line1\nline2\nline3');
      expect(ctrl.clipboardHistory.first.isMultiline, isTrue);
      expect(ctrl.clipboardHistory.first.lineCount, 3);
      expect(ctrl.clipboardHistory.first.preview, 'line1 line2 line3');

      final firstId = ctrl.clipboardHistory.last.id;
      // Re-copying an existing item keeps its id and bumps it to top.
      await ctrl.copyClipboardEntry(ctrl.clipboardHistory.last);
      expect(ctrl.clipboardHistory, hasLength(2));
      expect(ctrl.clipboardHistory.first.id, firstId);
      expect(ctrl.clipboardHistory.first.source, ClipboardEntrySource.terminal);
      expect(writes.last, 'ssh ops@10.0.0.1');

      // Pinning keeps item above newer unpinned entries.
      ctrl.toggleClipboardPin(firstId);
      expect(ctrl.clipboardHistory.first.pinned, isTrue);
      await ctrl.copyText('/var/log/nginx/error.log', source: ClipboardEntrySource.sftp);
      expect(ctrl.clipboardHistory.first.id, firstId);
      expect(ctrl.clipboardHistory[1].text, '/var/log/nginx/error.log');

      // System clipboard sync captures external changes without resurrecting deleted text.
      systemText = 'copied-from-browser';
      expect(await ctrl.syncSystemClipboard(silent: true), isTrue);
      expect(ctrl.clipboardHistory.any((e) => e.text == 'copied-from-browser'), isTrue);
      final sysId = ctrl.clipboardHistory.firstWhere((e) => e.text == 'copied-from-browser').id;
      ctrl.deleteClipboardEntry(sysId);
      expect(await ctrl.syncSystemClipboard(silent: true), isFalse);
      expect(ctrl.clipboardHistory.any((e) => e.text == 'copied-from-browser'), isFalse);

      // Manual sync can re-import explicitly.
      expect(await ctrl.syncSystemClipboard(silent: false), isTrue);
      expect(ctrl.clipboardHistory.any((e) => e.text == 'copied-from-browser'), isTrue);

      // Clear unpinned preserves pinned items.
      ctrl.clearUnpinnedClipboardHistory();
      expect(ctrl.clipboardHistory, hasLength(1));
      expect(ctrl.clipboardHistory.single.id, firstId);
      expect(ctrl.clipboardHistory.single.pinned, isTrue);

      // Persist and reload in a fresh controller sharing the same support dir.
      await ctrl.flushPreferences();
      ctrl.dispose();

      final reloaded = WorkbenchController(_ClipboardTestBridge());
      addTearDown(reloaded.dispose);
      await reloaded.initialize();
      expect(reloaded.clipboardHistory, hasLength(1));
      expect(reloaded.clipboardHistory.single.text, 'ssh ops@10.0.0.1');
      expect(reloaded.clipboardHistory.single.pinned, isTrue);
      expect(reloaded.clipboardHistory.single.source, ClipboardEntrySource.terminal);
    });
  });

  group('ClipboardHistoryPage UI & navigation', () {
    testWidgets(
      'Left sidebar opens clipboard list, captures copies, opens detail, and one-click copies again',
      (tester) async {
        _mockSupportDir();
        await tester.binding.setSurfaceSize(const Size(1280, 760));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final copiedWrites = <String>[];
        String? systemClipboardText;
        final bridge = _ClipboardTestBridge();
        final ctrl = WorkbenchController(bridge)
          ..clipboardWriter = (text) async {
            copiedWrites.add(text);
            systemClipboardText = text;
          }
          ..clipboardReader = () async => systemClipboardText;

        await tester.pumpWidget(GraphiteOrbitApp(controller: ctrl));
        await tester.pumpAndSettle();

        // Open a running terminal pane so we can verify OSC 52 capture & detail insert.
        await ctrl.openQuickConnect(username: 'ops', address: '10.0.0.2', port: 22);
        final sid = ctrl.focusedPane!.sessionId;
        bridge.emit({'type': 'sessionState', 'sessionId': sid, 'state': 'running'});
        await tester.pumpAndSettle();

        // 1. Copy via OSC 52 terminal clipboard event.
        await ctrl.updatePreferences(
          ctrl.preferences.copyWith(
            terminalCopyMode: TerminalCopyMode.selectToCopy,
          ),
        );
        bridge.emit({
          'type': 'terminalClipboard',
          'sessionId': sid,
          'text': 'kubectl get pods -A\nkubectl describe pod api-0',
        });
        await tester.pump();
        await tester.pump();

        // 2. Copy from Command Handbook.
        await tester.tap(find.byTooltip(ctrl.strings.t('nav.handbook')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('ssh-copy-id'));
        await tester.pumpAndSettle();
        final handbookCopyBtn = find
            .descendant(
              of: find.byType(CommandHandbookPage),
              matching: find.text(ctrl.strings.t('handbook.copy')),
            )
            .first;
        await tester.tap(handbookCopyBtn);
        await tester.pumpAndSettle();
        final handbookSyntax = ctrl.selectedManual!.syntax;

        // 3. Open Clipboard page from the left navigation rail.
        final navClipboard = find.byTooltip(ctrl.strings.t('nav.clipboard'));
        expect(navClipboard, findsOneWidget);
        await tester.tap(navClipboard);
        await tester.pumpAndSettle();

        expect(find.byType(ClipboardHistoryPage), findsOneWidget);
        expect(find.byKey(const PageStorageKey('clipboard-history-list')), findsOneWidget);
        expect(ctrl.clipboardHistory, hasLength(2));

        final multilineEntry = ctrl.clipboardHistory.firstWhere((e) => e.isMultiline);
        final handbookEntry = ctrl.clipboardHistory.firstWhere((e) => e.text == handbookSyntax);

        // 4. One-click copy directly from the list row.
        copiedWrites.clear();
        await tester.tap(find.byKey(ValueKey('clipboard-copy-${handbookEntry.id}')));
        await tester.pump();
        expect(copiedWrites, [handbookSyntax]);
        expect(find.text(ctrl.strings.t('clipboard.copied')), findsOneWidget);

        // 5. Filter by multiline pill -> only the multiline terminal copy remains.
        await tester.tap(find.text(ctrl.strings.t('clipboard.filterMultiline')));
        await tester.pumpAndSettle();
        expect(find.byKey(ValueKey('clipboard-item-${multilineEntry.id}')), findsOneWidget);
        expect(find.byKey(ValueKey('clipboard-item-${handbookEntry.id}')), findsNothing);

        // 6. Tap list row to open detail view and inspect full multiline text.
        await tester.tap(find.byKey(ValueKey('clipboard-item-${multilineEntry.id}')));
        await tester.pumpAndSettle();
        expect(ctrl.selectedClipboardEntryId, multilineEntry.id);
        final detailText = find.byKey(const ValueKey('clipboard-detail-text'));
        expect(detailText, findsOneWidget);

        // 7. Tap the detail content itself to copy again with a single click.
        copiedWrites.clear();
        await tester.tap(detailText);
        await tester.pump();
        expect(copiedWrites, [multilineEntry.text]);
        expect(ctrl.noticeMessage, ctrl.strings.t('clipboard.copiedNotice'));

        // 8. Tap the explicit detail Copy button as well.
        copiedWrites.clear();
        await tester.tap(find.byKey(const ValueKey('clipboard-detail-copy')));
        await tester.pump();
        expect(copiedWrites, [multilineEntry.text]);

        // 9. Insert into active terminal from detail view.
        await tester.tap(find.byKey(const ValueKey('clipboard-detail-insert')));
        await tester.pumpAndSettle();
        expect(ctrl.page, OrbitPage.workspace);
        expect(
          bridge.calls.any(
            (c) =>
                c.$1 == 'sendTerminalInput' &&
                c.$2['sessionId'] == sid &&
                c.$2['data'] == multilineEntry.text,
          ),
          isTrue,
        );

        // 10. Switch to en-US and verify compact rendering without overflow.
        await ctrl.updatePreferences(ctrl.preferences.copyWith(locale: 'en-US'));
        ctrl.setPage(OrbitPage.clipboard);
        await tester.pumpAndSettle();
        expect(find.text('Clipboard History'), findsOneWidget);

        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Compact mobile layout opens clipboard from drawer and pops detail before workspace',
      (tester) async {
        _mockSupportDir();
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final ctrl = WorkbenchController(_ClipboardTestBridge())
          ..clipboardWriter = (_) async {}
          ..clipboardReader = () async => null;

        await tester.pumpWidget(GraphiteOrbitApp(controller: ctrl));
        await tester.pumpAndSettle();

        await ctrl.copyText('tail -f /var/log/syslog', source: ClipboardEntrySource.terminal);
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('主机列表'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(ctrl.strings.t('nav.clipboard')));
        await tester.pumpAndSettle();

        expect(ctrl.page, OrbitPage.clipboard);
        final entry = ctrl.clipboardHistory.single;
        await tester.tap(find.byKey(ValueKey('clipboard-item-${entry.id}')));
        await tester.pumpAndSettle();
        expect(ctrl.selectedClipboardEntryId, entry.id);

        // First back returns to clipboard list; second back returns to workspace.
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(ctrl.selectedClipboardEntryId, isNull);
        expect(find.byKey(const PageStorageKey('clipboard-history-list')), findsOneWidget);

        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(ctrl.page, OrbitPage.workspace);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
