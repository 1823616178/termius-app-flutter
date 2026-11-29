import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/dialogs.dart';

void main() {
  testWidgets('HostEditorDialog uses spacious 680px desktop layout and submits full payload', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    Map<String, dynamic>? saved;
    final groups = [
      const HostGroupModel(id: 'g1', name: 'Production', color: '#D4AF63', updatedAt: ''),
      const HostGroupModel(id: 'g2', name: 'Staging', color: '#5EC4A6', updatedAt: ''),
    ];

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: HostEditorDialog(
            groups: groups,
            encryptionAvailable: true,
            onSave: (input) async => saved = input,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Verify dialog card width is spacious (680px, not collapsed to narrow AlertDialog width).
    final dialogRect = tester.getRect(find.byKey(const ValueKey('host-editor-dialog-surface')));
    expect(dialogRect.width, 680.0);
    expect(dialogRect.height, greaterThan(600.0));

    // Initial preview shows ssh root@host.
    expect(find.text('ssh root@host'), findsOneWidget);

    // Submitting with empty address shows validation error banner.
    await tester.tap(find.text('保存主机'));
    await tester.pumpAndSettle();
    expect(find.text('请输入主机地址（IP 或域名）'), findsOneWidget);
    expect(saved, isNull);

    // Fill host address, port, username, and click a group quick-pick chip.
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'prod-api-01');
    await tester.tap(find.text('Production'));
    await tester.pump();
    await tester.enterText(fields.at(2), '10.20.30.40');
    await tester.enterText(fields.at(3), '2222');
    await tester.enterText(fields.at(4), 'deploy');
    await tester.pump();

    // Live command preview updates automatically.
    expect(find.text('ssh -p 2222 deploy@10.20.30.40'), findsOneWidget);

    // Toggle password visibility and switch keepalive preset to 60s.
    expect(find.byTooltip('显示密码'), findsOneWidget);
    await tester.tap(find.byTooltip('显示密码'));
    await tester.pump();
    expect(find.byTooltip('隐藏密码'), findsOneWidget);

    // Switch auth to OpenSSH Agent and verify info banner appears.
    await tester.tap(find.text('OpenSSH Agent'));
    await tester.pumpAndSettle();
    expect(find.text('Agent 认证'), findsOneWidget);

    // Pick 60s keepalive preset and toggle favorite.
    await tester.ensureVisible(find.text('60s'));
    await tester.tap(find.text('60s'));
    await tester.pump();
    await tester.ensureVisible(find.text('收藏置顶'));
    await tester.tap(find.text('收藏置顶'));
    await tester.pump();

    await tester.tap(find.text('保存主机'));
    await tester.pumpAndSettle();

    expect(saved, isNotNull);
    expect(saved!['name'], 'prod-api-01');
    expect(saved!['group'], 'Production');
    expect(saved!['address'], '10.20.30.40');
    expect(saved!['port'], 2222);
    expect(saved!['username'], 'deploy');
    expect(saved!['auth'], 'agent');
    expect(saved!['keepalive'], 60);
    expect(saved!['favorite'], isTrue);
  });

  testWidgets('HostEditorDialog adapts cleanly to compact mobile widths without overflow', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: HostEditorDialog(
            groups: const [
              HostGroupModel(id: 'g1', name: 'Prod', color: '#D4AF63', updatedAt: ''),
            ],
            encryptionAvailable: false,
            onSave: (_) async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('新建 SSH 主机'), findsOneWidget);
    expect(find.text('保存主机'), findsOneWidget);
  });
}
