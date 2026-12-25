import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/models/typography_preferences.dart';

Future<void> _deleteTestDirectory(Directory directory) async {
  // Windows can briefly retain native file handles after bridge shutdown.
  for (var attempt = 0; ; attempt++) {
    try {
      await directory.delete(recursive: true);
      return;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows || error.osError?.errorCode != 32 || attempt >= 5) {
        rethrow;
      }
      await Future<void>.delayed(Duration(milliseconds: 50 << attempt));
    }
  }
}

void main() {
  test('Tunnel events preserve the type and stop cancels a pending SSH handshake', () async {
    final dir = await Directory.systemTemp.createTemp('orbit_tunnel_events_');
    final bridge = OrbitBridge.open();
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final subscription = server.listen(accepted.complete);
    try {
      await bridge.initialize(dir.path);
      final host = await bridge.invoke('saveHost', {
        'name': 'Loopback',
        'address': '127.0.0.1',
        'port': server.port,
        'username': 'test',
        'auth': 'password',
      }) as Map<String, dynamic>;
      final saved = await bridge.invoke('saveTunnel', {
        'name': 'Pending',
        'hostId': host['id'],
        'type': 'D',
        'listenHost': '127.0.0.1',
        'listenPort': 1080,
        'autoReconnect': true,
      }) as Map<String, dynamic>;
      final events = bridge.events
          .where((event) => event['type'] == 'tunnelStatus')
          .map((event) => TunnelStatusModel.fromJson(event['status'] as Map<String, dynamic>))
          .take(3)
          .toList();
      final start = bridge.invoke('startTunnel', {'tunnelId': saved['id'], 'password': 'test'});
      final cancelled = expectLater(start, throwsA(isA<Exception>()));
      await accepted.future.timeout(const Duration(seconds: 5));
      final stop = await bridge.invoke('stopTunnel', {'tunnelId': saved['id']})
          .timeout(const Duration(seconds: 3)) as Map<String, dynamic>;
      await cancelled;
      final result = await events.timeout(const Duration(seconds: 3));
      expect(result.map((s) => s.state), ['starting', 'stopping', 'stopped']);
      expect(result.every((s) => s.type == 'D' && s.runId == stop['runId']), isTrue);
      expect(result.last.revision, greaterThan(result.first.revision));
      expect(result.last.runId, greaterThan(0));
    } finally {
      await bridge.shutdown();
      await subscription.cancel();
      if (accepted.isCompleted) (await accepted.future).destroy();
      await server.close();
      await _deleteTestDirectory(dir);
    }
  });

  test('Shutdown cancels an active native request and allows the core to reopen', () async {
    final dir = await Directory.systemTemp.createTemp('orbit_shutdown_test_');
    final bridge = OrbitBridge.open();
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final subscription = server.listen(accepted.complete);
    OrbitBridge? reopened;
    try {
      await bridge.initialize(dir.path);
      final request = bridge.invoke('openSshSession', {
        'sessionId': 'shutdown-pending-handshake',
        'address': '127.0.0.1',
        'port': server.port,
        'username': 'deploy',
        'password': 'test-password',
      });
      final cancelled = expectLater(request, throwsStateError);
      await accepted.future.timeout(const Duration(seconds: 3));
      await bridge.shutdown().timeout(const Duration(seconds: 3));
      await cancelled;
      expect(() => bridge.invoke('listHosts', const {}), throwsStateError);

      reopened = OrbitBridge.open();
      final boot = await reopened.initialize(dir.path).timeout(const Duration(seconds: 3));
      expect(boot.hosts, isEmpty);
    } finally {
      await bridge.shutdown();
      await reopened?.shutdown();
      await subscription.cancel();
      if (accepted.isCompleted) (await accepted.future).destroy();
      await server.close();
      await _deleteTestDirectory(dir);
    }
  });

  test('Terminal GPU rendering defaults on and retains an off setting after reopening', () async {
    final directory = await Directory.systemTemp.createTemp('orbit_render_preferences_test_');
    var bridge = OrbitBridge.open();
    try {
      final oldPreferences = AppPreferencesModel().toJson()..remove('terminalGpuRendering');
      await bridge.initialize(directory.path);
      await bridge.invoke('savePreferences', oldPreferences);
      final legacy = await bridge.initialize(directory.path);
      expect(legacy.preferences.terminalGpuRendering, isTrue);

      await bridge.invoke(
        'savePreferences',
        legacy.preferences.copyWith(terminalGpuRendering: false).toJson(),
      );
      await bridge.shutdown();
      bridge = OrbitBridge.open();
      final restored = await bridge.initialize(directory.path);
      expect(restored.preferences.terminalGpuRendering, isFalse);
    } finally {
      await bridge.shutdown();
      await _deleteTestDirectory(directory);
    }
  });

  test('Dart FFI bridge initializes real Rust orbit_ffi.dll and round-trips CRUD', () async {
    final tempDir = await Directory.systemTemp.createTemp('orbit_ffi_test_');
    final bridge = OrbitBridge.open();
    try {
      // A window event can reach the bridge while the support directory is loading.
      await expectLater(
        bridge.invoke('syncSetBackgrounded', {'backgrounded': true})
            .timeout(const Duration(seconds: 1)),
        throwsStateError,
      );
      final boot = await bridge.initialize(tempDir.path);
      expect(boot.platform, isNotEmpty);
      expect(boot.hosts, isEmpty);
      if (Platform.isWindows) {
        expect(boot.encryptionAvailable, isTrue);
        expect(boot.encryptionBackend, 'dpapi');
      }

      // Save host with encrypted password via Rust SQLite + Windows DPAPI
      final saved = await bridge.invoke('saveHost', {
        'name': 'ffi-test-server',
        'address': '10.10.0.5',
        'port': 2222,
        'username': 'deploy',
        'auth': 'password',
        'keepalive': 45,
        'group': 'Staging',
        'notes': 'FFI roundtrip check',
        'favorite': true,
        'password': 'FfiSecretPassword!99',
        'savePassword': boot.encryptionAvailable,
        'clearPassword': false,
      }) as Map<String, dynamic>;
      final host = HostModel.fromJson(saved);
      expect(host.name, 'ffi-test-server');
      expect(host.port, 2222);
      expect(host.group, 'Staging');
      expect(host.groupId, isNotNull);
      expect(host.hasPassword, boot.encryptionAvailable);
      expect(
        await bridge.invoke('getHostPassword', {'id': host.id}),
        boot.encryptionAvailable ? 'FfiSecretPassword!99' : null,
      );

      // Rename auto-created group and verify host.group propagates while keeping groupId
      await bridge.invoke('saveGroup', {
        'id': host.groupId,
        'name': 'Staging V2',
        'color': '#38BDF8',
      });
      final renamedHost = HostModel.fromJson(
        (await bridge.invoke('listHosts', const {}) as List<dynamic>).first
            as Map<String, dynamic>,
      );
      expect(renamedHost.groupId, host.groupId);
      expect(renamedHost.group, 'Staging V2');

      // Delete group and verify host.groupId / host.group are cleared cleanly
      await bridge.invoke('deleteGroup', {'id': host.groupId});
      final ungroupedHost = HostModel.fromJson(
        (await bridge.invoke('listHosts', const {}) as List<dynamic>).first
            as Map<String, dynamic>,
      );
      expect(ungroupedHost.groupId, isNull);
      expect(ungroupedHost.group, isEmpty);

      final hostsRaw = await bridge.invoke('listHosts', const {}) as List<dynamic>;
      expect(hostsRaw, hasLength(1));

      // Save preferences & verify persistence
      final prefs = AppPreferencesModel(
        locale: 'en-US',
        highContrast: true,
        terminalTheme: 'obsidian-gold',
        terminalFontSize: 15,
        terminalFrameRate: 240,
        terminalTypography: TerminalTypography(
          font: (id: 'embedded-maple-mono', custom: ''),
          cjkFont: (id: 'system-microsoft-yahei', custom: ''),
          boldWeight: 700,
          minimumContrast: 7,
          colorsEnabled: true,
          colors: {...TerminalTypography.defaultColors, 'foreground': '#a1b2c3'},
        ),
        panelTypography: PanelTypography(
          body: (id: 'embedded-inter', custom: ''),
          bodyCjk: (id: 'embedded-lxgw-wenkai', custom: ''),
          heading: (id: 'custom', custom: 'Cinzel, serif'),
          headingCjk: (id: 'embedded-smiley-sans', custom: ''),
          size: 16.5,
        ),
        sftpShowHidden: true,
        sftpSpeedLimitBps: 5 * 1024 * 1024,
        sftpConcurrency: 8,
        sftpPreserveMtime: false,
        sftpDualPane: true,
        sftpBookmarks: const {
          'prod-node': ['/etc/nginx', '/var/log'],
        },
      );
      await bridge.invoke('savePreferences', prefs.toJson());
      final liveSpeedRes = await bridge.invoke('sftpSetSpeedLimit', {
        'speedLimitBps': 2 * 1024 * 1024,
      }) as Map<String, dynamic>;
      expect(liveSpeedRes['speedLimitBps'], 2 * 1024 * 1024);

      final bootAfter = await bridge.initialize(tempDir.path);
      expect(bootAfter.preferences.locale, 'en-US');
      expect(bootAfter.preferences.highContrast, isTrue);
      expect(bootAfter.preferences.terminalFrameRate, 240);
      expect(bootAfter.preferences.terminalTheme, 'obsidian-gold');
      expect(bootAfter.preferences.terminalTypography.toJson(), prefs.terminalTypography.toJson());
      expect(bootAfter.preferences.panelTypography.toJson(), prefs.panelTypography.toJson());
      expect(bootAfter.preferences.sftpSpeedLimitBps, 5 * 1024 * 1024);
      expect(bootAfter.preferences.sftpConcurrency, 8);
      expect(bootAfter.preferences.sftpPreserveMtime, isFalse);
      expect(bootAfter.preferences.sftpDualPane, isTrue);
      expect(bootAfter.preferences.sftpBookmarks['prod-node'], ['/etc/nginx', '/var/log']);

      // SSH Tunnel CRUD roundtrip & validation via real Rust SQLite + FFI
      final savedTunnelRaw = await bridge.invoke('saveTunnel', {
        'name': 'FFI DB Forward',
        'hostId': host.id,
        'type': 'L',
        'listenHost': '127.0.0.1',
        'listenPort': 15432,
        'destHost': '127.0.0.1',
        'destPort': 5432,
        'autoReconnect': true,
        'enabled': false,
        'notes': 'FFI tunnel roundtrip',
      }) as Map<String, dynamic>;
      final savedTunnel = TunnelRuleModel.fromJson(savedTunnelRaw);
      expect(savedTunnel.name, 'FFI DB Forward');
      expect(savedTunnel.hostId, host.id);
      expect(savedTunnel.type, 'L');
      expect(savedTunnel.listenPort, 15432);
      expect(savedTunnel.destPort, 5432);

      final tunnelsRaw = await bridge.invoke('listTunnels', const {}) as List<dynamic>;
      expect(tunnelsRaw, hasLength(1));
      final statusesRaw = await bridge.invoke('listTunnelStatuses', const {}) as List<dynamic>;
      expect(statusesRaw, isEmpty);

      // Invalid local tunnel (listenPort 0) must be rejected cleanly by Rust validation
      await expectLater(
        bridge.invoke('saveTunnel', {
          'name': 'Bad Local Port',
          'hostId': host.id,
          'type': 'L',
          'listenHost': '127.0.0.1',
          'listenPort': 0,
          'destHost': '127.0.0.1',
          'destPort': 80,
        }),
        throwsA(isA<Exception>()),
      );

      final delTunnel = await bridge.invoke('deleteTunnel', {'id': savedTunnel.id}) as Map<String, dynamic>;
      expect(delTunnel['deleted'], isTrue);
      expect(await bridge.invoke('listTunnels', const {}) as List<dynamic>, isEmpty);

      // Delete host cleanly
      final del = await bridge.invoke('deleteHost', {'id': host.id}) as Map<String, dynamic>;
      expect(del['deleted'], isTrue);

      // Cloud Sync RPC sanity + insecure HTTP guard
      final syncStatusRaw = await bridge.invoke('syncGetStatus', const {}) as Map<String, dynamic>;
      final syncStatus = SyncStatusModel.fromJson(syncStatusRaw);
      expect(syncStatus.phase, 'unconfigured');
      expect(syncStatus.signedIn, isFalse);
      expect(syncStatus.syncPasswords, isFalse);
      expect(syncStatus.supportedSchemaVersion, 2);
      expect(syncStatus.hostGroupSyncSupported, isTrue);

      await expectLater(
        bridge.invoke('syncGetServerMeta', {
          'serverUrl': 'http://sync.example.com',
          'allowInsecureHttp': false,
        }),
        throwsA(isA<Exception>()),
      );

      final syncDefaultsRaw = await bridge.invoke('syncGetDefaults', const {}) as Map<String, dynamic>;
      final syncDefaults = SyncFormDefaultsModel.fromJson(syncDefaultsRaw);
      expect(syncDefaults.encryptionAvailable, boot.encryptionAvailable);

      await expectLater(
        bridge.invoke('syncLogin', {
          'serverUrl': 'http://sync.example.com',
          'allowInsecureHttp': false,
          'email': 'test@example.com',
          'password': 'password123',
          'rememberEmail': true,
          'keepSignedIn': false,
        }),
        throwsA(isA<Exception>()),
      );

      // Verify testHostConnectivity reports unreachable node & skipped SFTP cleanly via real FFI.
      final closedServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final closedPort = closedServer.port;
      await closedServer.close();
      final probeRaw = await bridge.invoke('testHostConnectivity', {
        'probeId': 'ffi-probe-closed-port',
        'address': '127.0.0.1',
        'port': closedPort,
        'username': 'root',
        'auth': 'password',
        'password': 'secret',
        'checkSftp': true,
      }) as Map<String, dynamic>;
      final probeRes = HostConnectivityTestResult.fromJson(probeRaw);
      expect(probeRes.tcpReachable, isFalse);
      expect(probeRes.nodeOk, isFalse);
      expect(probeRes.nodeMessage, contains('无法连接节点'));
      expect(probeRes.sftpChecked, isTrue);
      expect(probeRes.sftpOk, isFalse);
      expect(probeRes.sftpMessage, contains('节点未连通'));

      // Verify closing a tab mid-handshake cancels openSshSession immediately via FFI
      final stalledServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final acceptedSockets = <Socket>[];
      final sub = stalledServer.listen(acceptedSockets.add);
      try {
        final sw = Stopwatch()..start();
        final connectFuture = bridge.invoke('openSshSession', {
          'sessionId': 'ffi-mid-handshake-cancel',
          'address': '127.0.0.1',
          'port': stalledServer.port,
          'username': 'root',
          'password': 'secret',
          'mode': 'shell',
        });
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await bridge.invoke('closeSession', {'sessionId': 'ffi-mid-handshake-cancel'});
        await expectLater(connectFuture, throwsA(isA<Exception>()));
        expect(sw.elapsedMilliseconds, lessThan(3000));
      } finally {
        for (final s in acceptedSockets) {
          s.destroy();
        }
        await sub.cancel();
        await stalledServer.close();
      }

      // Verify auto-sniffed local shell environments + live local PTY session via real FFI.
      expect(boot.localShells, isNotEmpty);
      expect(boot.localShells.where((s) => s.isDefault), hasLength(1));
      final refreshedRaw =
          await bridge.invoke('listLocalShells', {'refresh': true}) as List<dynamic>;
      final refreshedShells = refreshedRaw
          .whereType<Map<String, dynamic>>()
          .map(LocalShellProfileModel.fromJson)
          .toList();
      expect(refreshedShells, isNotEmpty);
      final targetShell = refreshedShells.where((s) => s.id == 'cmd').firstOrNull ??
          refreshedShells.first;

      const localSid = 'ffi-local-pty-test';
      final opened = await bridge.invoke('openLocalSession', {
        'sessionId': localSid,
        'profileId': targetShell.id,
        'cols': 100,
        'rows': 30,
      }) as Map<String, dynamic>;
      expect(opened['id'], localSid);
      expect(opened['mode'], 'local');

      await bridge.invoke('resizeTerminal', {
        'sessionId': localSid,
        'cols': 110,
        'rows': 32,
      });
      await bridge.invoke('sendTerminalInput', {
        'sessionId': localSid,
        'data': 'echo FFI_LOCAL_PTY_ROUNDTRIP_OK\r\n',
      });

      expect(bridge.supportsBinaryInput, isTrue);
      await bridge.sendTerminalBytes(
        localSid,
        Uint8List.fromList('echo BINARY_INPUT_OK\r\n'.codeUnits),
        clearSelection: true,
      );

      final deadline = DateTime.now().add(const Duration(seconds: 5));
      var foundToken = false;
      while (DateTime.now().isBefore(deadline)) {
        await bridge.invoke('selectAllTerminal', {'sessionId': localSid});
        final sel = await bridge.invoke('extractSelection', {'sessionId': localSid})
            as Map<String, dynamic>;
        final text = sel['text'] as String? ?? '';
        if (text.contains('FFI_LOCAL_PTY_ROUNDTRIP_OK') && text.contains('BINARY_INPUT_OK')) {
          foundToken = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      expect(foundToken, isTrue);

      final snapshot = bridge.getViewportSnapshot(localSid, 0);
      expect(snapshot, isNotNull);
      expect(snapshot!.cols, 110);
      expect(snapshot.rows, 32);

      // SFTP must cleanly reject local terminal sessions.
      await expectLater(
        bridge.invoke('openSftp', {'sshSessionId': localSid}),
        throwsA(isA<Exception>()),
      );

      await bridge.invoke('closeSession', {'sessionId': localSid});
    } finally {
      bridge.dispose();
      await _deleteTestDirectory(tempDir);
    }
  });
}
