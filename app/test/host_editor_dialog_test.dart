import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/dialogs.dart';
import 'package:graphite_orbit/widgets/ssh_connecting_3d.dart';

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
    expect(saved!['groupId'], 'g1');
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

  testWidgets('HostEditorDialog tests node connectivity, SFTP connectivity, TOFU trust, and cancel', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final requests = <Map<String, dynamic>>[];
    final cancelledIds = <String>[];
    var pendingProbe = Completer<HostConnectivityTestResult>();

    final initialHost = const HostModel(
      id: 'host-42',
      name: 'Edge Gateway',
      address: '10.10.0.42',
      port: 2222,
      username: 'ops',
      auth: 'password',
      keepalive: 30,
      group: 'Prod',
      notes: '',
      favorite: false,
      hasPassword: true,
      updatedAt: '',
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: HostEditorDialog(
            initial: initialHost,
            groups: const [
              HostGroupModel(id: 'g1', name: 'Prod', color: '#D4AF63', updatedAt: ''),
            ],
            encryptionAvailable: true,
            onSave: (_) async {},
            onTestConnectivity: (input) {
              requests.add(Map<String, dynamic>.from(input));
              return pendingProbe.future;
            },
            onCancelTestConnectivity: (probeId) async => cancelledIds.add(probeId),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Node connectivity test shows 3D indicator while running and displays latency + ok message.
    await tester.ensureVisible(find.byKey(const ValueKey('host-test-node-btn')));
    await tester.tap(find.byKey(const ValueKey('host-test-node-btn')));
    await tester.pump();
    expect(requests, hasLength(1));
    expect(requests.last['hostId'], 'host-42');
    expect(requests.last['address'], '10.10.0.42');
    expect(requests.last['port'], 2222);
    expect(requests.last['checkSftp'], isFalse);
    expect(find.byType(OrbitMini3dIndicator), findsWidgets);

    pendingProbe.complete(
      const HostConnectivityTestResult(
        probeId: 'p1',
        tcpReachable: true,
        nodeOk: true,
        nodeLatencyMs: 18,
        nodeMessage: 'SSH 握手与身份认证通过',
        hostKeyStatus: 'trusted',
        sftpChecked: false,
        sftpOk: false,
        sftpMessage: '',
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('已连通 · 18 ms'), findsOneWidget);
    expect(find.text('SSH 握手与身份认证通过'), findsOneWidget);

    // 2. SFTP connectivity test handles untrusted host key TOFU dialog and retries with fingerprint.
    pendingProbe = Completer<HostConnectivityTestResult>();
    await tester.tap(find.byKey(const ValueKey('host-test-sftp-btn')));
    await tester.pump();
    expect(requests.last['checkSftp'], isTrue);
    expect(requests.last['trustFingerprint'], isNull);

    pendingProbe.complete(
      const HostConnectivityTestResult(
        probeId: 'p2',
        tcpReachable: true,
        nodeOk: false,
        nodeLatencyMs: 12,
        nodeMessage: '节点 SSH 端口可达，等待确认首次连接的主机指纹',
        hostKeyStatus: 'untrusted',
        trustChallenge: HostTrustChallengeModel(
          sessionId: '',
          address: '10.10.0.42',
          port: 2222,
          algorithm: 'ssh-ed25519',
          fingerprint: 'SHA256:testfingerprint123',
        ),
        sftpChecked: true,
        sftpOk: false,
        sftpMessage: '等待确认主机指纹后继续检测 SFTP',
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    // HostTrustDialog appears on top of HostEditorDialog.
    expect(find.byType(HostTrustDialog), findsOneWidget);
    expect(find.text('SHA256:testfingerprint123'), findsOneWidget);

    // Accept fingerprint -> automatically retries with trustFingerprint and reports SFTP error clearly.
    pendingProbe = Completer<HostConnectivityTestResult>();
    await tester.tap(find.text('信任并继续'));
    await tester.pump();
    await tester.pump();

    expect(requests, hasLength(3));
    expect(requests.last['trustFingerprint'], 'SHA256:testfingerprint123');
    expect(requests.last['checkSftp'], isTrue);

    pendingProbe.complete(
      const HostConnectivityTestResult(
        probeId: 'p3',
        tcpReachable: true,
        nodeOk: true,
        nodeLatencyMs: 21,
        nodeMessage: 'SSH 握手与身份认证通过',
        hostKeyStatus: 'trusted',
        sftpChecked: true,
        sftpOk: false,
        sftpLatencyMs: 15,
        sftpMessage: '服务器拒绝启动 SFTP 子系统（请确认远端 sshd_config 已启用 Subsystem sftp）',
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('已连通 · 21 ms'), findsOneWidget);
    expect(find.text('不可用'), findsOneWidget);
    expect(
      find.text('服务器拒绝启动 SFTP 子系统（请确认远端 sshd_config 已启用 Subsystem sftp）'),
      findsOneWidget,
    );

    // 3. Cancelling an in-flight test calls onCancelTestConnectivity cleanly.
    pendingProbe = Completer<HostConnectivityTestResult>();
    await tester.tap(find.byKey(const ValueKey('host-test-sftp-btn')));
    await tester.pump();
    final activeId = requests.last['probeId'] as String;
    await tester.tap(find.byKey(const ValueKey('host-test-cancel-btn')));
    await tester.pumpAndSettle();

    expect(cancelledIds, contains(activeId));
    expect(find.byType(OrbitMini3dIndicator), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
