import 'dart:typed_data';

import '../state/monitor_alert_engine.dart' show MonitorAlertRule;
import 'typography_preferences.dart';

export '../state/monitor_alert_engine.dart' show MonitorAlertRule;

class SshKeyMetaModel {
  const SshKeyMetaModel({
    required this.id,
    required this.name,
    required this.algorithm,
    required this.fingerprint,
    required this.publicKey,
    this.hasPassphrase = false,
    this.notes = '',
    this.createdAt = '',
    this.updatedAt = '',
  });

  final String id;
  final String name;
  final String algorithm;
  final String fingerprint;
  final String publicKey;
  final bool hasPassphrase;
  final String notes;
  final String createdAt;
  final String updatedAt;

  String get shortAlgo => algorithm.replaceFirst('ssh-', '').toUpperCase();

  factory SshKeyMetaModel.fromJson(Map<String, dynamic> j) => SshKeyMetaModel(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        algorithm: j['algorithm'] as String? ?? '',
        fingerprint: j['fingerprint'] as String? ?? '',
        publicKey: j['publicKey'] as String? ?? '',
        hasPassphrase: j['hasPassphrase'] == true,
        notes: j['notes'] as String? ?? '',
        createdAt: j['createdAt'] as String? ?? '',
        updatedAt: j['updatedAt'] as String? ?? '',
      );
}

class SshConfigCandidateModel {
  const SshConfigCandidateModel({
    required this.alias,
    required this.address,
    required this.port,
    required this.username,
    this.identityFile,
    this.identityFileExists = false,
    this.proxyJump,
    this.keepalive = 30,
    this.alreadyExists = false,
  });

  final String alias;
  final String address;
  final int port;
  final String username;
  final String? identityFile;
  final bool identityFileExists;
  final String? proxyJump;
  final int keepalive;
  final bool alreadyExists;

  factory SshConfigCandidateModel.fromJson(Map<String, dynamic> j) =>
      SshConfigCandidateModel(
        alias: j['alias'] as String? ?? '',
        address: j['address'] as String? ?? '',
        port: (j['port'] as num?)?.toInt() ?? 22,
        username: j['username'] as String? ?? 'root',
        identityFile: j['identityFile'] as String?,
        identityFileExists: j['identityFileExists'] == true,
        proxyJump: j['proxyJump'] as String?,
        keepalive: (j['keepalive'] as num?)?.toInt() ?? 30,
        alreadyExists: j['alreadyExists'] == true,
      );

  Map<String, dynamic> toJson() => {
        'alias': alias,
        'address': address,
        'port': port,
        'username': username,
        'identityFile': identityFile,
        'identityFileExists': identityFileExists,
        'proxyJump': proxyJump,
        'keepalive': keepalive,
        'alreadyExists': alreadyExists,
      };
}

class SshConfigScanResultModel {
  const SshConfigScanResultModel({
    required this.path,
    required this.exists,
    required this.candidates,
  });

  final String path;
  final bool exists;
  final List<SshConfigCandidateModel> candidates;

  factory SshConfigScanResultModel.fromJson(Map<String, dynamic> j) =>
      SshConfigScanResultModel(
        path: j['path'] as String? ?? '',
        exists: j['exists'] == true,
        candidates: (j['candidates'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(SshConfigCandidateModel.fromJson)
            .toList(),
      );
}

class HostModel {
  const HostModel({
    required this.id,
    required this.name,
    required this.address,
    required this.port,
    required this.username,
    required this.auth,
    this.privateKeyId,
    this.jumpHostId,
    this.proxyType = 'none',
    this.proxyHost = '',
    this.proxyPort = 0,
    this.proxyUsername = '',
    this.hasProxyPassword = false,
    required this.keepalive,
    this.groupId,
    required this.group,
    required this.notes,
    required this.favorite,
    required this.hasPassword,
    this.lastUsedAt,
    required this.updatedAt,
  });

  final String id;
  final String name;
  final String address;
  final int port;
  final String username;
  final String auth; // 'password' | 'agent' | 'key'
  final String? privateKeyId;
  final String? jumpHostId;
  final String proxyType; // 'none' | 'socks5' | 'http'
  final String proxyHost;
  final int proxyPort;
  final String proxyUsername;
  final bool hasProxyPassword;
  final int keepalive;
  final String? groupId;
  final String group;
  final String notes;
  final bool favorite;
  final bool hasPassword;
  final String? lastUsedAt;
  final String updatedAt;

  bool get hasProxy =>
      (proxyType == 'socks5' || proxyType == 'http') &&
      proxyHost.isNotEmpty &&
      proxyPort > 0;
  bool get hasJumpHost => jumpHostId != null && jumpHostId!.isNotEmpty;

  factory HostModel.fromJson(Map<String, dynamic> j) => HostModel(
        id: j['id'] as String,
        name: j['name'] as String,
        address: j['address'] as String,
        port: (j['port'] as num).toInt(),
        username: j['username'] as String,
        auth: j['auth'] as String? ?? 'password',
        privateKeyId: j['privateKeyId'] as String?,
        jumpHostId: j['jumpHostId'] as String?,
        proxyType: j['proxyType'] as String? ?? 'none',
        proxyHost: j['proxyHost'] as String? ?? '',
        proxyPort: (j['proxyPort'] as num?)?.toInt() ?? 0,
        proxyUsername: j['proxyUsername'] as String? ?? '',
        hasProxyPassword: j['hasProxyPassword'] == true,
        keepalive: (j['keepalive'] as num?)?.toInt() ?? 30,
        groupId: j['groupId'] as String?,
        group: j['group'] as String? ?? '',
        notes: j['notes'] as String? ?? '',
        favorite: j['favorite'] as bool? ?? false,
        hasPassword: j['hasPassword'] as bool? ?? false,
        lastUsedAt: j['lastUsedAt'] as String?,
        updatedAt: j['updatedAt'] as String? ?? '',
      );
}

String _shellQuote(String value) => "'${value.replaceAll("'", r"'\''")}'";

String normalizeSshHost(String raw) {
  final trimmed = raw.trim();
  if (trimmed.startsWith('[') && trimmed.endsWith(']') && trimmed.length >= 2) {
    return trimmed.substring(1, trimmed.length - 1).trim();
  }
  return trimmed;
}

/// Parses `host`, `host:port`, `[ipv6]`, `[ipv6]:port`, or bare `2001:db8::1`
/// without misinterpreting the final hextet of a bare IPv6 address as a port.
({String address, int port, bool hadExplicitPort}) parseHostPort(
  String raw, {
  int defaultPort = 22,
}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return (address: '', port: defaultPort, hadExplicitPort: false);
  }
  if (trimmed.startsWith('[')) {
    final close = trimmed.indexOf(']');
    if (close > 1) {
      final addr = trimmed.substring(1, close).trim();
      if (close + 1 < trimmed.length && trimmed[close + 1] == ':') {
        final parsedPort = int.tryParse(trimmed.substring(close + 2).trim());
        if (parsedPort != null && parsedPort >= 1 && parsedPort <= 65535) {
          return (address: addr, port: parsedPort, hadExplicitPort: true);
        }
      }
      return (address: addr, port: defaultPort, hadExplicitPort: false);
    }
  }
  final firstColon = trimmed.indexOf(':');
  final lastColon = trimmed.lastIndexOf(':');
  if (firstColon > 0 && firstColon == lastColon) {
    final parsedPort = int.tryParse(trimmed.substring(lastColon + 1).trim());
    if (parsedPort != null && parsedPort >= 1 && parsedPort <= 65535) {
      return (
        address: trimmed.substring(0, lastColon).trim(),
        port: parsedPort,
        hadExplicitPort: true,
      );
    }
  }
  return (
    address: normalizeSshHost(trimmed),
    port: defaultPort,
    hadExplicitPort: false,
  );
}

String buildHostSshCommand(HostModel host, {String? password}) {
  final normalizedAddr = normalizeSshHost(host.address);
  final rawTarget = '${host.username}@$normalizedAddr';
  final target = RegExp(r'^[A-Za-z0-9._:@%+-]+$').hasMatch(rawTarget)
      ? rawTarget
      : _shellQuote(rawTarget);
  final command = 'ssh -p ${host.port} $target';
  if (password == null || password.isEmpty) return command;
  return 'sshpass -p ${_shellQuote(password)} $command';
}

class HostGroupModel {
  const HostGroupModel({
    required this.id,
    required this.name,
    required this.color,
    required this.updatedAt,
  });

  final String id;
  final String name;
  final String color;
  final String updatedAt;

  factory HostGroupModel.fromJson(Map<String, dynamic> j) => HostGroupModel(
        id: j['id'] as String,
        name: j['name'] as String,
        color: j['color'] as String? ?? '#d4af63',
        updatedAt: j['updatedAt'] as String? ?? '',
      );
}

class TunnelRuleModel {
  const TunnelRuleModel({
    required this.id,
    required this.name,
    required this.hostId,
    this.groupId,
    required this.type,
    required this.listenHost,
    required this.listenPort,
    required this.destHost,
    required this.destPort,
    this.destServerId = '',
    this.autoReconnect = true,
    this.enabled = false,
    this.notes = '',
    this.updatedAt = '',
  });

  final String id;
  final String name;
  final String hostId;
  final String? groupId;
  final String type; // 'L' | 'R' | 'D'
  final String listenHost;
  final int listenPort;
  final String destHost;
  final int destPort;
  final String destServerId;
  final bool autoReconnect;
  final bool enabled;
  final String notes;
  final String updatedAt;

  bool get isLocal => type == 'L';
  bool get isRemote => type == 'R';
  bool get isDynamic => type == 'D';
  String get typeFlag => '-$type';

  String listenEndpoint({int? boundPort}) {
    final host = listenHost.trim().isEmpty ? '127.0.0.1' : listenHost.trim();
    final port = (boundPort != null && boundPort > 0) ? boundPort : listenPort;
    return formatHostPort(host, port);
  }

  String get destEndpoint => isDynamic ? '' : formatHostPort(destHost, destPort);

  String copyableAddress({int? boundPort}) {
    final ep = listenEndpoint(boundPort: boundPort);
    return isDynamic ? 'socks5://$ep' : ep;
  }

  String openSshCommand({HostModel? host, String? username, String? address, int? port, int? boundPort}) {
    final u = host?.username ?? username ?? 'user';
    final a = normalizeSshHost(host?.address ?? address ?? '<host>');
    final p = host?.port ?? port ?? 22;
    final lp = (boundPort != null && boundPort > 0) ? boundPort : listenPort;
    final lh = listenHost.trim().isEmpty ? '127.0.0.1' : listenHost.trim();
    final portFlag = p == 22 ? '' : ' -p $p';
    if (isDynamic) {
      return 'ssh -N -D ${formatHostPort(lh, lp)} $u@$a$portFlag';
    }
    return 'ssh -N -$type ${formatHostPort(lh, lp)}:${formatHostPort(destHost, destPort)} $u@$a$portFlag';
  }

  factory TunnelRuleModel.fromJson(Map<String, dynamic> j) => TunnelRuleModel(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        hostId: j['hostId'] as String? ?? '',
        groupId: j['groupId'] as String?,
        type: (j['type'] as String? ?? 'L').toUpperCase(),
        listenHost: j['listenHost'] as String? ?? '127.0.0.1',
        listenPort: (j['listenPort'] as num?)?.toInt() ?? 0,
        destHost: j['destHost'] as String? ?? '',
        destPort: (j['destPort'] as num?)?.toInt() ?? 0,
        destServerId: j['destServerId'] as String? ?? '',
        autoReconnect: j['autoReconnect'] as bool? ?? true,
        enabled: j['enabled'] as bool? ?? false,
        notes: j['notes'] as String? ?? '',
        updatedAt: j['updatedAt'] as String? ?? '',
      );

  Map<String, dynamic> toInputJson() => {
        if (id.isNotEmpty) 'id': id,
        'name': name,
        'hostId': hostId,
        if (groupId != null) 'groupId': groupId,
        'type': type,
        'listenHost': listenHost,
        'listenPort': listenPort,
        'destHost': destHost,
        'destPort': destPort,
        'destServerId': destServerId,
        'autoReconnect': autoReconnect,
        'enabled': enabled,
        'notes': notes,
      };
}

class TunnelStatusModel {
  const TunnelStatusModel({
    required this.tunnelId,
    this.runId = 0,
    this.revision = 0,
    this.shared = false,
    this.hostId,
    this.sshSessionId,
    required this.name,
    required this.type,
    required this.listenHost,
    required this.listenPort,
    required this.boundPort,
    required this.destHost,
    required this.destPort,
    this.ephemeral = false,
    required this.state,
    this.message,
    this.reason,
    this.activeConnections = 0,
    this.totalConnections = 0,
    this.bytesUp = 0,
    this.bytesDown = 0,
    this.startedAtMs,
  });

  final String tunnelId;
  final int runId;
  final int revision;
  final bool shared;
  final String? hostId;
  final String? sshSessionId;
  final String name;
  final String type; // 'L' | 'R' | 'D'
  final String listenHost;
  final int listenPort;
  final int boundPort;
  final String destHost;
  final int destPort;
  final bool ephemeral;
  final String state; // 'stopped' | 'starting' | 'running' | 'reconnecting' | 'error'
  final String? message;
  final String? reason;
  final int activeConnections;
  final int totalConnections;
  final int bytesUp;
  final int bytesDown;
  final int? startedAtMs;

  bool get isRunning => state == 'running';
  bool get isActive => const {'running', 'starting', 'reconnecting', 'stopping'}.contains(state);
  bool get isMultiplexed => sshSessionId != null && sshSessionId!.isNotEmpty;
  int get effectiveListenPort => boundPort > 0 ? boundPort : listenPort;
  bool get isLocal => type == 'L';
  bool get isRemote => type == 'R';
  bool get isDynamic => type == 'D';

  String get listenEndpoint {
    final host = listenHost.trim().isEmpty ? '127.0.0.1' : listenHost.trim();
    return formatHostPort(host, effectiveListenPort);
  }

  String get destEndpoint => isDynamic ? '' : formatHostPort(destHost, destPort);

  String get copyableAddress => isDynamic ? 'socks5://$listenEndpoint' : listenEndpoint;

  factory TunnelStatusModel.fromJson(Map<String, dynamic> j) => TunnelStatusModel(
        tunnelId: j['tunnelId'] as String? ?? '',
        runId: (j['runId'] as num?)?.toInt() ?? 0,
        revision: (j['revision'] as num?)?.toInt() ?? 0,
        shared: j['shared'] == true,
        hostId: j['hostId'] as String?,
        sshSessionId: j['sshSessionId'] as String?,
        name: j['name'] as String? ?? '',
        type: (j['type'] as String? ?? 'L').toUpperCase(),
        listenHost: j['listenHost'] as String? ?? '127.0.0.1',
        listenPort: (j['listenPort'] as num?)?.toInt() ?? 0,
        boundPort: (j['boundPort'] as num?)?.toInt() ?? 0,
        destHost: j['destHost'] as String? ?? '',
        destPort: (j['destPort'] as num?)?.toInt() ?? 0,
        ephemeral: j['ephemeral'] as bool? ?? false,
        state: j['state'] as String? ?? 'stopped',
        message: j['message'] as String?,
        reason: j['reason'] as String?,
        activeConnections: (j['activeConnections'] as num?)?.toInt() ?? 0,
        totalConnections: (j['totalConnections'] as num?)?.toInt() ?? 0,
        bytesUp: (j['bytesUp'] as num?)?.toInt() ?? 0,
        bytesDown: (j['bytesDown'] as num?)?.toInt() ?? 0,
        startedAtMs: (j['startedAtMs'] as num?)?.toInt(),
      );
}

String formatHostPort(String host, int port) {
  final h = normalizeSshHost(host);
  if (h.contains(':')) {
    return '[$h]:$port';
  }
  return '$h:$port';
}

String formatUserHostPort(String username, String host, int port) =>
    '$username@${formatHostPort(host, port)}';

class KnownHostModel {
  const KnownHostModel({
    required this.hostKey,
    required this.algorithm,
    required this.fingerprint,
    required this.source,
    this.updatedAt,
  });

  final String hostKey;
  final String algorithm;
  final String fingerprint;
  final String source;
  final String? updatedAt;

  factory KnownHostModel.fromJson(Map<String, dynamic> j) => KnownHostModel(
        hostKey: j['hostKey'] as String,
        algorithm: j['algorithm'] as String,
        fingerprint: j['fingerprint'] as String,
        source: j['source'] as String? ?? 'orbit',
        updatedAt: j['updatedAt'] as String?,
      );
}

class TrayPreferencesModel {
  const TrayPreferencesModel({
    this.minimizeToTray = false,
    this.closeAction = 'quit',
    this.trayVisibility = 'when-minimized',
  });

  final bool minimizeToTray;
  final String closeAction; // 'quit' | 'minimize' (legacy 'tray' treated as 'minimize')
  final String trayVisibility; // 'when-minimized' | 'always'

  factory TrayPreferencesModel.fromJson(Map<String, dynamic>? j) => TrayPreferencesModel(
        minimizeToTray: j?['minimizeToTray'] as bool? ?? false,
        closeAction: j?['closeAction'] as String? ?? 'quit',
        trayVisibility: j?['trayVisibility'] as String? ?? 'when-minimized',
      );

  Map<String, dynamic> toJson() => {
        'minimizeToTray': minimizeToTray,
        'closeAction': closeAction,
        'trayVisibility': trayVisibility,
      };

  TrayPreferencesModel copyWith({
    bool? minimizeToTray,
    String? closeAction,
    String? trayVisibility,
  }) =>
      TrayPreferencesModel(
        minimizeToTray: minimizeToTray ?? this.minimizeToTray,
        closeAction: closeAction ?? this.closeAction,
        trayVisibility: trayVisibility ?? this.trayVisibility,
      );
}

enum TerminalCopyMode {
  /// Drag/double-click/triple-click highlights text; copy via Ctrl+Shift+C or context menu.
  manual,

  /// Drag/double-click/triple-click copies selected text to clipboard automatically on release.
  selectToCopy,
}

class AppPreferencesModel {
  const AppPreferencesModel({
    this.locale = 'zh-CN',
    this.highContrast = false,
    this.terminalTheme = 'orbit-vivid',
    this.terminalFontSize = 14.0,
    this.terminalLineHeight = 1.28,
    this.terminalFrameRate = 120,
    this.terminalLigatures = true,
    this.terminalGpuRendering = true,
    this.terminalTypography = const TerminalTypography(),
    this.panelTypography = const PanelTypography(),
    this.copyOnSelect = false,
    this.confirmMultilinePaste = false,
    this.terminalLinkSniffing = true,
    this.sshKeepaliveInterval = 30,
    this.sshKeepaliveOverrideHost = false,
    this.sshKeepaliveMaxCount = 3,
    this.sshKeepaliveMaxDurationMinutes = 0,
    this.sshKeepaliveAntiIdleNul = false,
    this.sftpShowHidden = false,
    this.sftpSpeedLimitBps = 0,
    this.sftpConcurrency = 4,
    this.sftpPreserveMtime = true,
    this.sftpDualPane = false,
    this.sftpBookmarks = const {},
    this.tray = const TrayPreferencesModel(),
    this.autoCheckUpdates = true,
    this.skippedUpdateVersion = '',
    this.monitorAlertsEnabled = true,
    this.monitorAlertsNotify = false,
    this.monitorAlertCooldownSecs = 300,
    this.monitorAlertPollSecs = 15,
    this.monitorAlertRules = const [],
  });

  final String locale;
  final bool highContrast;
  final String terminalTheme;
  final double terminalFontSize;
  final double terminalLineHeight;
  final int terminalFrameRate;
  final bool terminalLigatures;
  final bool terminalGpuRendering;
  final TerminalTypography terminalTypography;
  final PanelTypography panelTypography;
  final bool copyOnSelect;
  final bool confirmMultilinePaste;
  final bool terminalLinkSniffing;
  final int sshKeepaliveInterval;
  final bool sshKeepaliveOverrideHost;
  final int sshKeepaliveMaxCount;
  final int sshKeepaliveMaxDurationMinutes;
  final bool sshKeepaliveAntiIdleNul;
  final bool sftpShowHidden;
  final int sftpSpeedLimitBps;
  final int sftpConcurrency;
  final bool sftpPreserveMtime;
  final bool sftpDualPane;
  final Map<String, List<String>> sftpBookmarks;
  final TrayPreferencesModel tray;
  final bool autoCheckUpdates;
  final String skippedUpdateVersion;
  final bool monitorAlertsEnabled;
  final bool monitorAlertsNotify;
  final int monitorAlertCooldownSecs;
  final int monitorAlertPollSecs;
  final List<MonitorAlertRule> monitorAlertRules;

  TerminalCopyMode get terminalCopyMode =>
      copyOnSelect ? TerminalCopyMode.selectToCopy : TerminalCopyMode.manual;

  factory AppPreferencesModel.fromJson(Map<String, dynamic>? j) {
    final rawBookmarks = j?['sftpBookmarks'];
    final parsedBookmarks = <String, List<String>>{};
    if (rawBookmarks is Map) {
      for (final entry in rawBookmarks.entries) {
        final key = '${entry.key}';
        final val = entry.value;
        if (val is List) {
          parsedBookmarks[key] = val.map((e) => '$e').where((s) => s.isNotEmpty).toList();
        }
      }
    }
    return AppPreferencesModel(
      locale: j?['locale'] as String? ?? 'zh-CN',
      highContrast: j?['highContrast'] as bool? ?? false,
      terminalTheme: j?['terminalTheme'] as String? ?? 'orbit-vivid',
      terminalFontSize: ((j?['terminalFontSize'] as num?)?.toDouble() ?? 14.0).clamp(10, 28),
      terminalLineHeight: ((j?['terminalLineHeight'] as num?)?.toDouble() ?? 1.28).clamp(1.0, 1.8),
      terminalFrameRate: (j?['terminalFrameRate'] as num?)?.toInt() ?? 120,
      terminalLigatures: j?['terminalLigatures'] as bool? ?? true,
      terminalGpuRendering: j?['terminalGpuRendering'] as bool? ?? true,
      terminalTypography: TerminalTypography.fromJson(j?['terminalTypography'] as Map<String, dynamic>?),
      panelTypography: PanelTypography.fromJson(j?['panelTypography'] as Map<String, dynamic>?),
      copyOnSelect: j?['copyOnSelect'] as bool? ?? false,
      confirmMultilinePaste: j?['confirmMultilinePaste'] as bool? ?? false,
      terminalLinkSniffing: j?['terminalLinkSniffing'] as bool? ?? true,
      sshKeepaliveInterval:
          ((j?['sshKeepaliveInterval'] as num?)?.toInt() ?? 30).clamp(0, 3600),
      sshKeepaliveOverrideHost: j?['sshKeepaliveOverrideHost'] as bool? ?? false,
      sshKeepaliveMaxCount:
          ((j?['sshKeepaliveMaxCount'] as num?)?.toInt() ?? 3).clamp(0, 20),
      sshKeepaliveMaxDurationMinutes:
          ((j?['sshKeepaliveMaxDurationMinutes'] as num?)?.toInt() ?? 0).clamp(0, 10080),
      sshKeepaliveAntiIdleNul: j?['sshKeepaliveAntiIdleNul'] as bool? ?? false,
      sftpShowHidden: j?['sftpShowHidden'] as bool? ?? false,
      sftpSpeedLimitBps: (j?['sftpSpeedLimitBps'] as num?)?.toInt() ?? 0,
      sftpConcurrency: ((j?['sftpConcurrency'] as num?)?.toInt() ?? 4).clamp(1, 16),
      sftpPreserveMtime: j?['sftpPreserveMtime'] as bool? ?? true,
      sftpDualPane: j?['sftpDualPane'] as bool? ?? false,
      sftpBookmarks: parsedBookmarks,
      tray: TrayPreferencesModel.fromJson(j?['tray'] as Map<String, dynamic>?),
      autoCheckUpdates: j?['autoCheckUpdates'] as bool? ?? true,
      skippedUpdateVersion: j?['skippedUpdateVersion'] as String? ?? '',
      monitorAlertsEnabled: j?['monitorAlertsEnabled'] as bool? ?? true,
      monitorAlertsNotify: j?['monitorAlertsNotify'] as bool? ?? false,
      monitorAlertCooldownSecs:
          ((j?['monitorAlertCooldownSecs'] as num?)?.toInt() ?? 300)
              .clamp(0, 86400),
      monitorAlertPollSecs:
          ((j?['monitorAlertPollSecs'] as num?)?.toInt() ?? 15).clamp(5, 3600),
      monitorAlertRules: _parseAlertRules(j?['monitorAlertRules']),
    );
  }

  static List<MonitorAlertRule> _parseAlertRules(Object? raw) {
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => MonitorAlertRule.fromJson(e.cast<String, dynamic>()))
        .where((r) => r.id.isNotEmpty)
        .take(200)
        .toList();
  }

  Map<String, dynamic> toJson() => {
        'locale': locale,
        'highContrast': highContrast,
        'terminalTheme': terminalTheme,
        'terminalFontSize': terminalFontSize,
        'terminalLineHeight': terminalLineHeight,
        'terminalFrameRate': terminalFrameRate,
        'terminalLigatures': terminalLigatures,
        'terminalGpuRendering': terminalGpuRendering,
        'terminalTypography': terminalTypography.toJson(),
        'panelTypography': panelTypography.toJson(),
        'copyOnSelect': copyOnSelect,
        'confirmMultilinePaste': confirmMultilinePaste,
        'terminalLinkSniffing': terminalLinkSniffing,
        'sshKeepaliveInterval': sshKeepaliveInterval,
        'sshKeepaliveOverrideHost': sshKeepaliveOverrideHost,
        'sshKeepaliveMaxCount': sshKeepaliveMaxCount,
        'sshKeepaliveMaxDurationMinutes': sshKeepaliveMaxDurationMinutes,
        'sshKeepaliveAntiIdleNul': sshKeepaliveAntiIdleNul,
        'sftpShowHidden': sftpShowHidden,
        'sftpSpeedLimitBps': sftpSpeedLimitBps,
        'sftpConcurrency': sftpConcurrency,
        'sftpPreserveMtime': sftpPreserveMtime,
        'sftpDualPane': sftpDualPane,
        'sftpBookmarks': sftpBookmarks,
        'tray': tray.toJson(),
        'autoCheckUpdates': autoCheckUpdates,
        'skippedUpdateVersion': skippedUpdateVersion,
        'monitorAlertsEnabled': monitorAlertsEnabled,
        'monitorAlertsNotify': monitorAlertsNotify,
        'monitorAlertCooldownSecs': monitorAlertCooldownSecs,
        'monitorAlertPollSecs': monitorAlertPollSecs,
        'monitorAlertRules': monitorAlertRules.map((r) => r.toJson()).toList(),
      };

  AppPreferencesModel copyWith({
    String? locale,
    bool? highContrast,
    String? terminalTheme,
    double? terminalFontSize,
    double? terminalLineHeight,
    int? terminalFrameRate,
    bool? terminalLigatures,
    bool? terminalGpuRendering,
    TerminalTypography? terminalTypography,
    PanelTypography? panelTypography,
    bool? copyOnSelect,
    TerminalCopyMode? terminalCopyMode,
    bool? confirmMultilinePaste,
    bool? terminalLinkSniffing,
    int? sshKeepaliveInterval,
    bool? sshKeepaliveOverrideHost,
    int? sshKeepaliveMaxCount,
    int? sshKeepaliveMaxDurationMinutes,
    bool? sshKeepaliveAntiIdleNul,
    bool? sftpShowHidden,
    int? sftpSpeedLimitBps,
    int? sftpConcurrency,
    bool? sftpPreserveMtime,
    bool? sftpDualPane,
    Map<String, List<String>>? sftpBookmarks,
    TrayPreferencesModel? tray,
    bool? autoCheckUpdates,
    String? skippedUpdateVersion,
    bool? monitorAlertsEnabled,
    bool? monitorAlertsNotify,
    int? monitorAlertCooldownSecs,
    int? monitorAlertPollSecs,
    List<MonitorAlertRule>? monitorAlertRules,
  }) =>
      AppPreferencesModel(
        locale: locale ?? this.locale,
        highContrast: highContrast ?? this.highContrast,
        terminalTheme: terminalTheme ?? this.terminalTheme,
        terminalFontSize: terminalFontSize ?? this.terminalFontSize,
        terminalLineHeight: terminalLineHeight ?? this.terminalLineHeight,
        terminalFrameRate: terminalFrameRate ?? this.terminalFrameRate,
        terminalLigatures: terminalLigatures ?? this.terminalLigatures,
        terminalGpuRendering: terminalGpuRendering ?? this.terminalGpuRendering,
        terminalTypography: terminalTypography ?? this.terminalTypography,
        panelTypography: panelTypography ?? this.panelTypography,
        copyOnSelect: terminalCopyMode != null
            ? terminalCopyMode == TerminalCopyMode.selectToCopy
            : (copyOnSelect ?? this.copyOnSelect),
        confirmMultilinePaste: confirmMultilinePaste ?? this.confirmMultilinePaste,
        terminalLinkSniffing: terminalLinkSniffing ?? this.terminalLinkSniffing,
        sshKeepaliveInterval:
            (sshKeepaliveInterval ?? this.sshKeepaliveInterval).clamp(0, 3600),
        sshKeepaliveOverrideHost:
            sshKeepaliveOverrideHost ?? this.sshKeepaliveOverrideHost,
        sshKeepaliveMaxCount:
            (sshKeepaliveMaxCount ?? this.sshKeepaliveMaxCount).clamp(0, 20),
        sshKeepaliveMaxDurationMinutes:
            (sshKeepaliveMaxDurationMinutes ?? this.sshKeepaliveMaxDurationMinutes)
                .clamp(0, 10080),
        sshKeepaliveAntiIdleNul:
            sshKeepaliveAntiIdleNul ?? this.sshKeepaliveAntiIdleNul,
        sftpShowHidden: sftpShowHidden ?? this.sftpShowHidden,
        sftpSpeedLimitBps: sftpSpeedLimitBps ?? this.sftpSpeedLimitBps,
        sftpConcurrency: sftpConcurrency ?? this.sftpConcurrency,
        sftpPreserveMtime: sftpPreserveMtime ?? this.sftpPreserveMtime,
        sftpDualPane: sftpDualPane ?? this.sftpDualPane,
        sftpBookmarks: sftpBookmarks ?? this.sftpBookmarks,
        tray: tray ?? this.tray,
        autoCheckUpdates: autoCheckUpdates ?? this.autoCheckUpdates,
        skippedUpdateVersion: skippedUpdateVersion ?? this.skippedUpdateVersion,
        monitorAlertsEnabled: monitorAlertsEnabled ?? this.monitorAlertsEnabled,
        monitorAlertsNotify: monitorAlertsNotify ?? this.monitorAlertsNotify,
        monitorAlertCooldownSecs:
            (monitorAlertCooldownSecs ?? this.monitorAlertCooldownSecs)
                .clamp(0, 86400),
        monitorAlertPollSecs:
            (monitorAlertPollSecs ?? this.monitorAlertPollSecs).clamp(5, 3600),
        monitorAlertRules: monitorAlertRules ?? this.monitorAlertRules,
      );
}

class LocalShellProfileModel {
  const LocalShellProfileModel({
    required this.id,
    required this.name,
    required this.kind,
    required this.badge,
    required this.executable,
    this.args = const [],
    this.env = const {},
    this.cwd,
    required this.platform,
    required this.description,
    this.isDefault = false,
  });

  final String id;
  final String name;
  final String kind; // 'powershell' | 'cmd' | 'git-bash' | 'git-cmd' | 'wsl' | 'msys2' | 'bash' | 'zsh' | 'fish' | 'nushell' | 'sh'
  final String badge; // 'PS7' | 'PS' | 'CMD' | 'BASH' | 'GIT' | 'WSL' | 'MSYS' | 'ZSH' | 'FISH' | 'NU' | 'SH'
  final String executable;
  final List<String> args;
  final Map<String, String> env;
  final String? cwd;
  final String platform; // 'windows' | 'linux' | 'macos' | 'android'
  final String description;
  final bool isDefault;

  factory LocalShellProfileModel.fromJson(Map<String, dynamic> j) {
    final rawEnv = j['env'];
    final envMap = <String, String>{};
    if (rawEnv is Map) {
      for (final entry in rawEnv.entries) {
        envMap['${entry.key}'] = '${entry.value}';
      }
    }
    return LocalShellProfileModel(
      id: j['id'] as String? ?? '',
      name: j['name'] as String? ?? 'Local Shell',
      kind: j['kind'] as String? ?? 'sh',
      badge: j['badge'] as String? ?? 'LOCAL',
      executable: j['executable'] as String? ?? '',
      args: (j['args'] as List<dynamic>? ?? const []).map((e) => '$e').toList(),
      env: envMap,
      cwd: j['cwd'] as String?,
      platform: j['platform'] as String? ?? '',
      description: j['description'] as String? ?? '',
      isDefault: j['isDefault'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'kind': kind,
        'badge': badge,
        'executable': executable,
        'args': args,
        'env': env,
        if (cwd != null) 'cwd': cwd,
        'platform': platform,
        'description': description,
        'isDefault': isDefault,
      };
}

class TerminalAdapterProfileModel {
  const TerminalAdapterProfileModel({
    required this.id,
    required this.name,
    required this.kind,
    required this.badge,
    required this.command,
    this.args = const [],
    required this.description,
    this.available = false,
    this.local = true,
    this.remote = true,
  });

  final String id;
  final String name;
  final String kind;
  final String badge;
  final String command;
  final List<String> args;
  final String description;
  final bool available;
  final bool local;
  final bool remote;

  factory TerminalAdapterProfileModel.fromJson(Map<String, dynamic> j) =>
      TerminalAdapterProfileModel(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? 'Terminal adapter',
        kind: j['kind'] as String? ?? 'agent',
        badge: j['badge'] as String? ?? 'AGENT',
        command: j['command'] as String? ?? '',
        args: (j['args'] as List<dynamic>? ?? const []).map((e) => '$e').toList(),
        description: j['description'] as String? ?? '',
        available: j['available'] as bool? ?? false,
        local: j['local'] as bool? ?? true,
        remote: j['remote'] as bool? ?? true,
      );
}

class BootstrapModel {
  const BootstrapModel({
    required this.platform,
    required this.hosts,
    required this.groups,
    required this.knownHosts,
    required this.preferences,
    required this.encryptionAvailable,
    required this.encryptionBackend,
    required this.agentAvailable,
    required this.legacyDbDetected,
    this.localShells = const [],
    this.terminalAdapters = const [],
    this.tunnels = const [],
    this.tunnelStatuses = const [],
    this.sshKeys = const [],
    this.snippets = const [],
  });

  final String platform;
  final List<HostModel> hosts;
  final List<HostGroupModel> groups;
  final List<KnownHostModel> knownHosts;
  final AppPreferencesModel preferences;
  final bool encryptionAvailable;
  final String encryptionBackend;
  final bool agentAvailable;
  final bool legacyDbDetected;
  final List<LocalShellProfileModel> localShells;
  final List<TerminalAdapterProfileModel> terminalAdapters;
  final List<TunnelRuleModel> tunnels;
  final List<TunnelStatusModel> tunnelStatuses;
  final List<SshKeyMetaModel> sshKeys;
  final List<SnippetModel> snippets;

  factory BootstrapModel.fromJson(Map<String, dynamic> j) {
    final enc = j['encryption'] as Map<String, dynamic>? ?? const {};
    return BootstrapModel(
      platform: j['platform'] as String? ?? 'windows',
      hosts: (j['hosts'] as List<dynamic>? ?? const [])
          .map((e) => HostModel.fromJson(e as Map<String, dynamic>))
          .toList(),
      groups: (j['groups'] as List<dynamic>? ?? const [])
          .map((e) => HostGroupModel.fromJson(e as Map<String, dynamic>))
          .toList(),
      knownHosts: (j['knownHosts'] as List<dynamic>? ?? const [])
          .map((e) => KnownHostModel.fromJson(e as Map<String, dynamic>))
          .toList(),
      preferences: AppPreferencesModel.fromJson(j['preferences'] as Map<String, dynamic>?),
      encryptionAvailable: enc['available'] as bool? ?? false,
      encryptionBackend: enc['backend'] as String? ?? 'unknown',
      agentAvailable: j['agentAvailable'] as bool? ?? false,
      legacyDbDetected: j['legacyDbDetected'] as bool? ?? false,
      localShells: (j['localShells'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(LocalShellProfileModel.fromJson)
          .toList(),
      terminalAdapters: (j['terminalAdapters'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(TerminalAdapterProfileModel.fromJson)
          .toList(),
      tunnels: (j['tunnels'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(TunnelRuleModel.fromJson)
          .toList(),
      tunnelStatuses: (j['tunnelStatuses'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(TunnelStatusModel.fromJson)
          .toList(),
      sshKeys: (j['sshKeys'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(SshKeyMetaModel.fromJson)
          .toList(),
      snippets: (j['snippets'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(SnippetModel.fromJson)
          .toList(),
    );
  }
}

class HostTrustChallengeModel {
  const HostTrustChallengeModel({
    required this.sessionId,
    required this.address,
    required this.port,
    required this.algorithm,
    required this.fingerprint,
    this.previousFingerprint,
  });

  final String sessionId;
  final String address;
  final int port;
  final String algorithm;
  final String fingerprint;
  final String? previousFingerprint;

  factory HostTrustChallengeModel.fromJson(Map<String, dynamic> j) => HostTrustChallengeModel(
        sessionId: j['sessionId'] as String,
        address: j['address'] as String,
        port: (j['port'] as num).toInt(),
        algorithm: j['algorithm'] as String,
        fingerprint: j['fingerprint'] as String,
        previousFingerprint: j['previousFingerprint'] as String?,
      );
}

class HostConnectivityTestResult {
  const HostConnectivityTestResult({
    required this.probeId,
    required this.tcpReachable,
    required this.nodeOk,
    this.nodeLatencyMs,
    required this.nodeMessage,
    required this.hostKeyStatus,
    this.trustChallenge,
    required this.sftpChecked,
    required this.sftpOk,
    this.sftpLatencyMs,
    this.sftpHome,
    required this.sftpMessage,
  });

  final String probeId;
  final bool tcpReachable;
  final bool nodeOk;
  final int? nodeLatencyMs;
  final String nodeMessage;
  final String hostKeyStatus; // 'trusted' | 'untrusted' | 'mismatch' | 'unknown'
  final HostTrustChallengeModel? trustChallenge;

  final bool sftpChecked;
  final bool sftpOk;
  final int? sftpLatencyMs;
  final String? sftpHome;
  final String sftpMessage;

  factory HostConnectivityTestResult.fromJson(Map<String, dynamic> j) {
    final rawChallenge = j['trustChallenge'];
    return HostConnectivityTestResult(
      probeId: j['probeId'] as String? ?? '',
      tcpReachable: j['tcpReachable'] as bool? ?? false,
      nodeOk: j['nodeOk'] as bool? ?? false,
      nodeLatencyMs: (j['nodeLatencyMs'] as num?)?.toInt(),
      nodeMessage: j['nodeMessage'] as String? ?? '',
      hostKeyStatus: j['hostKeyStatus'] as String? ?? 'unknown',
      trustChallenge:
          rawChallenge is Map<String, dynamic> ? HostTrustChallengeModel.fromJson(rawChallenge) : null,
      sftpChecked: j['sftpChecked'] as bool? ?? false,
      sftpOk: j['sftpOk'] as bool? ?? false,
      sftpLatencyMs: (j['sftpLatencyMs'] as num?)?.toInt(),
      sftpHome: j['sftpHome'] as String?,
      sftpMessage: j['sftpMessage'] as String? ?? '',
    );
  }
}

class SftpEntryModel {
  const SftpEntryModel({
    required this.name,
    required this.path,
    required this.kind,
    this.targetKind,
    this.linkTarget,
    required this.size,
    required this.mode,
    required this.permissions,
    required this.mtime,
    required this.uid,
    required this.gid,
  });

  final String name;
  final String path;
  final String kind; // 'file' | 'directory' | 'symlink' | 'other'
  final String? targetKind;
  final String? linkTarget;
  final int size;
  final int mode;
  final String permissions;
  final int mtime;
  final int uid;
  final int gid;

  bool get isDirLike => kind == 'directory' || targetKind == 'directory';

  factory SftpEntryModel.fromJson(Map<String, dynamic> j) => SftpEntryModel(
        name: j['name'] as String,
        path: j['path'] as String,
        kind: j['kind'] as String? ?? 'file',
        targetKind: j['targetKind'] as String?,
        linkTarget: j['linkTarget'] as String?,
        size: (j['size'] as num?)?.toInt() ?? 0,
        mode: (j['mode'] as num?)?.toInt() ?? 0,
        permissions: j['permissions'] as String? ?? '----------',
        mtime: (j['mtime'] as num?)?.toInt() ?? 0,
        uid: (j['uid'] as num?)?.toInt() ?? 0,
        gid: (j['gid'] as num?)?.toInt() ?? 0,
      );
}

class SftpFsInfoModel {
  const SftpFsInfoModel({
    required this.totalBytes,
    required this.freeBytes,
    required this.availBytes,
    required this.usedBytes,
    required this.readonly,
  });

  final int totalBytes;
  final int freeBytes;
  final int availBytes;
  final int usedBytes;
  final bool readonly;

  double get usedRatio => totalBytes > 0 ? (usedBytes / totalBytes).clamp(0.0, 1.0) : 0.0;

  factory SftpFsInfoModel.fromJson(Map<String, dynamic> j) => SftpFsInfoModel(
        totalBytes: (j['totalBytes'] as num?)?.toInt() ?? 0,
        freeBytes: (j['freeBytes'] as num?)?.toInt() ?? 0,
        availBytes: (j['availBytes'] as num?)?.toInt() ?? 0,
        usedBytes: (j['usedBytes'] as num?)?.toInt() ?? 0,
        readonly: j['readonly'] as bool? ?? false,
      );
}

class SftpListResultModel {
  const SftpListResultModel({
    required this.path,
    required this.parentPath,
    required this.entries,
    this.fsInfo,
  });

  final String path;
  final String parentPath;
  final List<SftpEntryModel> entries;
  final SftpFsInfoModel? fsInfo;

  factory SftpListResultModel.fromJson(Map<String, dynamic> j) => SftpListResultModel(
        path: j['path'] as String,
        parentPath: j['parentPath'] as String,
        entries: (j['entries'] as List<dynamic>? ?? const [])
            .map((e) => SftpEntryModel.fromJson(e as Map<String, dynamic>))
            .toList(),
        fsInfo: j['fsInfo'] is Map<String, dynamic>
            ? SftpFsInfoModel.fromJson(j['fsInfo'] as Map<String, dynamic>)
            : null,
      );
}

class SftpFilePreviewModel {
  const SftpFilePreviewModel({
    required this.path,
    required this.name,
    required this.size,
    required this.mtime,
    required this.mode,
    required this.permissions,
    required this.kind,
    required this.truncated,
    required this.tailMode,
    required this.editable,
    this.content,
    this.base64Bytes,
    this.mime,
  });

  final String path;
  final String name;
  final int size;
  final int mtime;
  final int mode;
  final String permissions;
  final String kind; // 'text' | 'image' | 'binary'
  final bool truncated;
  final bool tailMode;
  final bool editable;
  final String? content;
  final String? base64Bytes;
  final String? mime;

  factory SftpFilePreviewModel.fromJson(Map<String, dynamic> j) => SftpFilePreviewModel(
        path: j['path'] as String? ?? '',
        name: j['name'] as String? ?? '',
        size: (j['size'] as num?)?.toInt() ?? 0,
        mtime: (j['mtime'] as num?)?.toInt() ?? 0,
        mode: (j['mode'] as num?)?.toInt() ?? 0,
        permissions: j['permissions'] as String? ?? '----------',
        kind: j['kind'] as String? ?? 'text',
        truncated: j['truncated'] as bool? ?? false,
        tailMode: j['tailMode'] as bool? ?? false,
        editable: j['editable'] as bool? ?? false,
        content: j['content'] as String?,
        base64Bytes: j['base64Bytes'] as String?,
        mime: j['mime'] as String?,
      );
}

class SftpTransferModel {
  const SftpTransferModel({
    required this.transferId,
    required this.sessionId,
    required this.direction,
    required this.name,
    required this.localPath,
    required this.remotePath,
    required this.totalBytes,
    required this.transferredBytes,
    required this.speedBps,
    required this.status,
    this.error,
    this.etaSecs,
    this.batchId,
    this.resumable = false,
  });

  final String transferId;
  final String sessionId;
  final String direction; // 'upload' | 'download'
  final String name;
  final String localPath;
  final String remotePath;
  final int totalBytes;
  final int transferredBytes;
  final int speedBps;
  final String status; // 'queued' | 'running' | 'completed' | 'failed' | 'cancelled'
  final String? error;
  final int? etaSecs;
  final String? batchId;
  final bool resumable;

  double get progress =>
      totalBytes > 0 ? (transferredBytes / totalBytes).clamp(0.0, 1.0) : (status == 'completed' ? 1.0 : 0.0);

  bool get isActive => status == 'queued' || status == 'running';

  bool get isDownload => direction == 'download';

  bool get canRevealLocalFolder => isDownload && localPath.trim().isNotEmpty;

  factory SftpTransferModel.fromJson(Map<String, dynamic> j) => SftpTransferModel(
        transferId: j['transferId'] as String,
        sessionId: j['sessionId'] as String,
        direction: j['direction'] as String? ?? 'upload',
        name: j['name'] as String? ?? '',
        localPath: j['localPath'] as String? ?? '',
        remotePath: j['remotePath'] as String? ?? '',
        totalBytes: (j['totalBytes'] as num?)?.toInt() ?? 0,
        transferredBytes: (j['transferredBytes'] as num?)?.toInt() ?? 0,
        speedBps: (j['speedBps'] as num?)?.toInt() ?? 0,
        status: j['status'] as String? ?? 'queued',
        error: j['error'] as String?,
        etaSecs: (j['etaSecs'] as num?)?.toInt(),
        batchId: j['batchId'] as String?,
        resumable: j['resumable'] as bool? ?? false,
      );
}

class SftpConflictPromptModel {
  const SftpConflictPromptModel({
    required this.promptId,
    required this.transferId,
    required this.direction,
    required this.name,
    required this.targetPath,
    this.batchId,
    this.sourceSize,
    this.sourceMtime,
    this.targetSize,
    this.targetMtime,
    this.canResume = false,
  });

  final String promptId;
  final String transferId;
  final String direction;
  final String name;
  final String targetPath;
  final String? batchId;
  final int? sourceSize;
  final int? sourceMtime;
  final int? targetSize;
  final int? targetMtime;
  final bool canResume;

  factory SftpConflictPromptModel.fromJson(Map<String, dynamic> j) => SftpConflictPromptModel(
        promptId: j['promptId'] as String,
        transferId: j['transferId'] as String,
        direction: j['direction'] as String? ?? 'upload',
        name: j['name'] as String? ?? '',
        targetPath: j['targetPath'] as String? ?? '',
        batchId: j['batchId'] as String?,
        sourceSize: (j['sourceSize'] as num?)?.toInt(),
        sourceMtime: (j['sourceMtime'] as num?)?.toInt(),
        targetSize: (j['targetSize'] as num?)?.toInt(),
        targetMtime: (j['targetMtime'] as num?)?.toInt(),
        canResume: j['canResume'] as bool? ?? false,
      );
}

/// Zero-copy binary viewport snapshot view decoded from Rust `orbit-vt`.
class ViewportSnapshot {
  ViewportSnapshot(this.bytes)
      : _data = ByteData.sublistView(bytes),
        _u32 = _tryAlignedUint32(bytes) {
    rebind(bytes.length);
  }

  static Uint32List? _tryAlignedUint32(Uint8List buf) {
    if (Endian.host == Endian.little &&
        (buf.offsetInBytes & 3) == 0 &&
        (buf.lengthInBytes & 3) == 0) {
      return buf.buffer.asUint32List(buf.offsetInBytes, buf.lengthInBytes >> 2);
    }
    return null;
  }

  static const int headerBytes = 32;
  static const int cellBytes = 16;
  static const int damageTrailerBytes = 12;
  static const int rowsPerDamageByte = 8;

  static const int modeAltScreen = 1 << 0;
  static const int modeBracketedPaste = 1 << 1;
  static const int modeAppCursor = 1 << 2;
  static const int modeMouseReport = 1 << 3;
  static const int modeMouseSgr = 1 << 4;
  static const int modeMouseUtf8 = 1 << 5;
  static const int modeMouseDrag = 1 << 6;
  static const int modeMouseMotion = 1 << 7;
  static const int modeAlternateScroll = 1 << 8;
  static const int modeHasSelection = 1 << 9;

  static const int flagBold = 1 << 0;
  static const int flagItalic = 1 << 1;
  static const int flagUnderline = 1 << 2;
  static const int flagStrikeout = 1 << 3;
  static const int flagWide = 1 << 4;
  static const int flagWideSpacer = 1 << 5;
  static const int flagInverse = 1 << 6;
  static const int flagDim = 1 << 7;
  static const int flagSelected = 1 << 8;
  static const int flagSearchMatch = 1 << 9;
  static const int flagSearchActive = 1 << 10;
  static const int flagWrapLine = 1 << 11;
  static const int flagHyperlink = 1 << 12;

  final Uint8List bytes;
  final ByteData _data;
  final Uint32List? _u32;

  int byteLength = 0;
  int damageBase = 0;
  int firstChangedRow = 0;
  int endChangedRow = 0;
  int _damageMaskOffset = 0;
  int generation = 0;
  int cols = 0;
  int rows = 0;
  int displayOffset = 0;
  int totalLines = 0;
  int cursorRow = 0;
  int cursorCol = 0;
  int cursorShape = 0;
  bool cursorVisible = false;
  int modeFlags = 0;
  int cellCount = 0;

  /// Refreshes header metadata in-place after updating [bytes] without allocating.
  void rebind(int validBytes) {
    byteLength = validBytes;
    generation = _data.getUint64(0, Endian.little);
    cols = _data.getUint16(8, Endian.little);
    rows = _data.getUint16(10, Endian.little);
    displayOffset = _data.getUint32(12, Endian.little);
    totalLines = _data.getUint32(16, Endian.little);
    cursorRow = _data.getInt16(20, Endian.little);
    cursorCol = _data.getInt16(22, Endian.little);
    cursorShape = _data.getUint8(24);
    cursorVisible = _data.getUint8(25) != 0;
    modeFlags = _data.getUint16(26, Endian.little);
    cellCount = _data.getUint32(28, Endian.little);
    damageBase = 0;
    _damageMaskOffset = 0;
    firstChangedRow = 0;
    endChangedRow = rows;
  }

  void bindNativeUpdate(int length) {
    final trailer = length - damageTrailerBytes;
    rebind(trailer);
    damageBase = _data.getUint64(trailer, Endian.little);
    firstChangedRow = _data.getUint16(trailer + 8, Endian.little);
    endChangedRow = _data.getUint16(trailer + 10, Endian.little);
    final cellsEnd = headerBytes + cellCount * cellBytes;
    if (trailer == cellsEnd + damageBandCount) _damageMaskOffset = cellsEnd;
  }

  int get damageBandCount => (rows + rowsPerDamageByte - 1) ~/ rowsPerDamageByte;

  bool bandChanged(int band) {
    if (_damageMaskOffset != 0 && damageBase != 0) {
      return bytes[_damageMaskOffset + band] != 0;
    }
    final first = band * rowsPerDamageByte;
    return first < endChangedRow && first + rowsPerDamageByte > firstChangedRow;
  }

  bool get prefersFullPaint {
    if (damageBase == 0) return true;
    if ((endChangedRow - firstChangedRow) * 2 <= rows) return false;
    if (_damageMaskOffset == 0) return true;
    final bands = damageBandCount;
    var changed = 0;
    for (var i = 0; i < bands; i++) {
      if (bandChanged(i)) changed++;
    }
    return changed * 2 > bands;
  }

  bool get bracketedPaste => (modeFlags & modeBracketedPaste) != 0;
  bool get appCursor => (modeFlags & modeAppCursor) != 0;
  bool get altScreen => (modeFlags & modeAltScreen) != 0;
  bool get mouseReport => (modeFlags & modeMouseReport) != 0;
  bool get mouseSgr => (modeFlags & modeMouseSgr) != 0;
  bool get mouseUtf8 => (modeFlags & modeMouseUtf8) != 0;
  bool get mouseDrag => (modeFlags & modeMouseDrag) != 0;
  bool get mouseMotion => (modeFlags & modeMouseMotion) != 0;
  bool get alternateScroll => (modeFlags & modeAlternateScroll) != 0;
  bool get hasSelection => (modeFlags & modeHasSelection) != 0;

  @pragma('vm:prefer-inline')
  int codepointAt(int index) {
    final u32 = _u32;
    return u32 != null
        ? u32[8 + (index << 2)]
        : _data.getUint32(headerBytes + (index << 4), Endian.little);
  }

  @pragma('vm:prefer-inline')
  int fgArgbAt(int index) {
    final u32 = _u32;
    return u32 != null
        ? u32[9 + (index << 2)]
        : _data.getUint32(headerBytes + (index << 4) + 4, Endian.little);
  }

  @pragma('vm:prefer-inline')
  int bgArgbAt(int index) {
    final u32 = _u32;
    return u32 != null
        ? u32[10 + (index << 2)]
        : _data.getUint32(headerBytes + (index << 4) + 8, Endian.little);
  }

  @pragma('vm:prefer-inline')
  int flagsAt(int index) {
    final u32 = _u32;
    return u32 != null
        ? (u32[11 + (index << 2)] & 0xFFFF)
        : _data.getUint16(headerBytes + (index << 4) + 12, Endian.little);
  }
}

String formatBytes(int bytes) {
  if (bytes < 0) return '—';
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var idx = 0;
  while (value >= 1024 && idx < units.length - 1) {
    value /= 1024;
    idx++;
  }
  final text = value >= 100
      ? value.toStringAsFixed(0)
      : value >= 10
          ? value.toStringAsFixed(1)
          : value.toStringAsFixed(2);
  return '$text ${units[idx]}';
}

String formatSpeed(int bps) => bps <= 0 ? '0 B/s' : '${formatBytes(bps)}/s';

String formatEta(int? secs) {
  if (secs == null || secs <= 0) return '';
  if (secs < 60) return '${secs}s';
  final mins = secs ~/ 60;
  final remSecs = secs % 60;
  if (mins < 60) return '${mins}m ${remSecs.toString().padLeft(2, '0')}s';
  final hours = mins ~/ 60;
  final remMins = mins % 60;
  return '${hours}h ${remMins.toString().padLeft(2, '0')}m';
}

final _safePosixShellRegExp = RegExp(r'^[a-zA-Z0-9_./:@+-]+$');

/// Safely quotes a remote POSIX path for insertion or command execution in shell.
String quotePosixShellArg(String raw) {
  if (raw.isNotEmpty && _safePosixShellRegExp.hasMatch(raw)) {
    return raw;
  }
  return "'${raw.replaceAll("'", r"'\''")}'";
}

// ---- Cloud Sync Models ----

class SyncConflictModel {
  const SyncConflictModel({
    required this.id,
    required this.entityType,
    required this.entityId,
    required this.entityName,
    required this.field,
    required this.fieldLabel,
    required this.isSecret,
    required this.localDisplay,
    required this.remoteDisplay,
  });

  final String id;
  final String entityType; // 'server' | 'group' | 'tunnel' | 'preferences'
  final String entityId;
  final String entityName;
  final String field;
  final String fieldLabel;
  final bool isSecret;
  final String localDisplay;
  final String remoteDisplay;

  factory SyncConflictModel.fromJson(Map<String, dynamic> j) => SyncConflictModel(
        id: j['id'] as String? ?? '',
        entityType: j['entityType'] as String? ?? 'server',
        entityId: j['entityId'] as String? ?? '',
        entityName: j['entityName'] as String? ?? '',
        field: j['field'] as String? ?? '',
        fieldLabel: j['fieldLabel'] as String? ?? '',
        isSecret: j['isSecret'] as bool? ?? false,
        localDisplay: j['localDisplay'] as String? ?? '',
        remoteDisplay: j['remoteDisplay'] as String? ?? '',
      );
}

class SyncStatusModel {
  const SyncStatusModel({
    this.phase = 'unconfigured',
    this.serverUrl = '',
    this.allowInsecureHttp = false,
    this.email = '',
    this.rememberEmail = true,
    this.keepSignedIn = false,
    this.autoSync = true,
    this.writeMode = 'realtime',
    this.signedIn = false,
    this.vaultConfigured = false,
    this.vaultUnlocked = false,
    this.vaultId,
    this.keyVersion = 1,
    this.deviceId = '',
    this.deviceName = '',
    this.syncPasswords = false,
    this.syncPrivateKeys = false,
    this.lastRevision,
    this.lastSyncAt,
    this.pendingChanges = false,
    this.readOnlyRemoteSchema = false,
    this.remoteSchemaVersion,
    this.lastError,
    this.conflicts = const [],
    this.keySyncReason = '',
    this.supportedSchemaVersion = 2,
    this.hostGroupSyncSupported = true,
  });

  static const initial = SyncStatusModel();

  final String phase;
  final String serverUrl;
  final bool allowInsecureHttp;
  final String email;
  final bool rememberEmail;
  final bool keepSignedIn;
  final bool autoSync;
  final String writeMode;
  final bool signedIn;
  final bool vaultConfigured;
  final bool vaultUnlocked;
  final String? vaultId;
  final int keyVersion;
  final String deviceId;
  final String deviceName;
  final bool syncPasswords;
  final bool syncPrivateKeys;
  final String? lastRevision;
  final String? lastSyncAt;
  final bool pendingChanges;
  final bool readOnlyRemoteSchema;
  final int? remoteSchemaVersion;
  final String? lastError;
  final List<SyncConflictModel> conflicts;
  final String keySyncReason;
  final int supportedSchemaVersion;
  final bool hostGroupSyncSupported;

  factory SyncStatusModel.fromJson(Map<String, dynamic> j) {
    final cap = j['capabilities'] as Map<String, dynamic>? ?? const {};
    return SyncStatusModel(
      phase: j['phase'] as String? ?? 'unconfigured',
      serverUrl: j['serverUrl'] as String? ?? '',
      allowInsecureHttp: j['allowInsecureHttp'] as bool? ?? false,
      email: j['email'] as String? ?? '',
      rememberEmail: j['rememberEmail'] as bool? ?? true,
      keepSignedIn: j['keepSignedIn'] as bool? ?? false,
      autoSync: j['autoSync'] as bool? ?? true,
      writeMode: j['writeMode'] as String? ?? 'realtime',
      signedIn: j['signedIn'] as bool? ?? false,
      vaultConfigured: j['vaultConfigured'] as bool? ?? false,
      vaultUnlocked: j['vaultUnlocked'] as bool? ?? false,
      vaultId: j['vaultId'] as String?,
      keyVersion: (j['keyVersion'] as num?)?.toInt() ?? 1,
      deviceId: j['deviceId'] as String? ?? '',
      deviceName: j['deviceName'] as String? ?? '',
      syncPasswords: j['syncPasswords'] as bool? ?? false,
      syncPrivateKeys: j['syncPrivateKeys'] as bool? ?? false,
      lastRevision: j['lastRevision'] as String?,
      lastSyncAt: j['lastSyncAt'] as String?,
      pendingChanges: j['pendingChanges'] as bool? ?? false,
      readOnlyRemoteSchema: j['readOnlyRemoteSchema'] as bool? ?? false,
      remoteSchemaVersion: (j['remoteSchemaVersion'] as num?)?.toInt(),
      lastError: j['lastError'] as String?,
      conflicts: (j['conflicts'] as List<dynamic>? ?? const [])
          .map((e) => SyncConflictModel.fromJson(e as Map<String, dynamic>))
          .toList(),
      keySyncReason: cap['keySyncReason'] as String? ?? '',
      supportedSchemaVersion: (cap['supportedSchemaVersion'] as num?)?.toInt() ?? 2,
      hostGroupSyncSupported: cap['hostGroupSyncSupported'] as bool? ?? true,
    );
  }
}

class SyncServerMetaModel {
  const SyncServerMetaModel({
    this.maintenanceMode = false,
    this.clientAnnouncement = '',
    this.registrationEnabled = true,
    this.invitationRequired = false,
  });

  final bool maintenanceMode;
  final String clientAnnouncement;
  final bool registrationEnabled;
  final bool invitationRequired;

  factory SyncServerMetaModel.fromJson(Map<String, dynamic> j) => SyncServerMetaModel(
        maintenanceMode: j['maintenanceMode'] as bool? ?? false,
        clientAnnouncement: j['clientAnnouncement'] as String? ?? '',
        registrationEnabled: j['registrationEnabled'] as bool? ?? true,
        invitationRequired: j['invitationRequired'] as bool? ?? false,
      );
}

class SyncRevisionPaginationModel {
  const SyncRevisionPaginationModel({
    this.limit = 20,
    this.hasMore = false,
    this.nextBeforeRevision,
  });

  final int limit;
  final bool hasMore;
  final String? nextBeforeRevision;

  factory SyncRevisionPaginationModel.fromJson(Map<String, dynamic> j) =>
      SyncRevisionPaginationModel(
        limit: (j['limit'] as num?)?.toInt() ?? 20,
        hasMore: j['hasMore'] as bool? ?? false,
        nextBeforeRevision: j['nextBeforeRevision']?.toString(),
      );
}

class SyncFormDefaultsModel {
  const SyncFormDefaultsModel({
    this.serverUrl = '',
    this.allowInsecureHttp = false,
    this.email = '',
    this.rememberEmail = true,
    this.keepSignedIn = false,
    this.encryptionAvailable = false,
  });

  final String serverUrl;
  final bool allowInsecureHttp;
  final String email;
  final bool rememberEmail;
  final bool keepSignedIn;
  final bool encryptionAvailable;

  factory SyncFormDefaultsModel.fromJson(Map<String, dynamic> j) => SyncFormDefaultsModel(
        serverUrl: j['serverUrl'] as String? ?? '',
        allowInsecureHttp: j['allowInsecureHttp'] as bool? ?? false,
        email: j['email'] as String? ?? '',
        rememberEmail: j['rememberEmail'] as bool? ?? true,
        keepSignedIn: j['keepSignedIn'] as bool? ?? false,
        encryptionAvailable: j['encryptionAvailable'] as bool? ?? false,
      );
}

class SyncDeviceModel {
  const SyncDeviceModel({
    required this.id,
    required this.name,
    required this.platform,
    required this.appVersion,
    required this.lastSeenAt,
    required this.createdAt,
    required this.current,
  });

  final String id;
  final String name;
  final String platform;
  final String appVersion;
  final String lastSeenAt;
  final String createdAt;
  final bool current;

  factory SyncDeviceModel.fromJson(Map<String, dynamic> j) => SyncDeviceModel(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        platform: j['platform'] as String? ?? '',
        appVersion: j['appVersion'] as String? ?? '',
        lastSeenAt: j['lastSeenAt'] as String? ?? '',
        createdAt: j['createdAt'] as String? ?? '',
        current: j['current'] as bool? ?? false,
      );
}

class SyncRevisionModel {
  const SyncRevisionModel({
    required this.revision,
    required this.schemaVersion,
    required this.keyVersion,
    required this.algorithm,
    required this.ciphertextHash,
    required this.createdAt,
    this.createdByDeviceId,
    this.createdByDeviceName,
  });

  final String revision;
  final int schemaVersion;
  final int keyVersion;
  final String algorithm;
  final String ciphertextHash;
  final String createdAt;
  final String? createdByDeviceId;
  final String? createdByDeviceName;

  factory SyncRevisionModel.fromJson(Map<String, dynamic> j) => SyncRevisionModel(
        revision: j['revision'] as String? ?? '0',
        schemaVersion: (j['schemaVersion'] as num?)?.toInt() ?? 1,
        keyVersion: (j['keyVersion'] as num?)?.toInt() ?? 1,
        algorithm: j['algorithm'] as String? ?? 'AES-256-GCM',
        ciphertextHash: j['ciphertextHash'] as String? ?? '',
        createdAt: j['createdAt'] as String? ?? '',
        createdByDeviceId: j['createdByDeviceId'] as String?,
        createdByDeviceName: j['createdByDeviceName'] as String?,
      );
}

enum TmuxAttachMode {
  newTab,
  splitHorizontal,
  splitVertical,
  currentPane,
}

class TmuxWindowModel {
  const TmuxWindowModel({
    required this.id,
    required this.index,
    required this.name,
    required this.active,
    required this.panes,
    required this.currentCommand,
    required this.currentPath,
  });

  final String id;
  final int index;
  final String name;
  final bool active;
  final int panes;
  final String currentCommand;
  final String currentPath;

  factory TmuxWindowModel.fromJson(Map<String, dynamic> j) => TmuxWindowModel(
        id: j['id'] as String? ?? '',
        index: (j['index'] as num?)?.toInt() ?? 0,
        name: j['name'] as String? ?? '',
        active: j['active'] == true,
        panes: (j['panes'] as num?)?.toInt() ?? 1,
        currentCommand: j['currentCommand'] as String? ?? '',
        currentPath: j['currentPath'] as String? ?? '',
      );
}

class TmuxSessionModel {
  const TmuxSessionModel({
    required this.id,
    required this.name,
    required this.windowsCount,
    required this.attached,
    required this.createdEpoch,
    required this.activityEpoch,
    this.windows = const [],
  });

  final String id;
  final String name;
  final int windowsCount;
  final int attached;
  final int createdEpoch;
  final int activityEpoch;
  final List<TmuxWindowModel> windows;

  bool get isAttached => attached > 0;

  factory TmuxSessionModel.fromJson(Map<String, dynamic> j) => TmuxSessionModel(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        windowsCount: (j['windowsCount'] as num?)?.toInt() ?? 0,
        attached: (j['attached'] as num?)?.toInt() ?? 0,
        createdEpoch: (j['createdEpoch'] as num?)?.toInt() ?? 0,
        activityEpoch: (j['activityEpoch'] as num?)?.toInt() ?? 0,
        windows: (j['windows'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(TmuxWindowModel.fromJson)
            .toList(),
      );
}

class TmuxListResultModel {
  const TmuxListResultModel({
    required this.installed,
    required this.serverRunning,
    this.version,
    this.sessions = const [],
    this.error,
  });

  final bool installed;
  final bool serverRunning;
  final String? version;
  final List<TmuxSessionModel> sessions;
  final String? error;

  factory TmuxListResultModel.fromJson(Map<String, dynamic> j) =>
      TmuxListResultModel(
        installed: j['installed'] == true,
        serverRunning: j['serverRunning'] == true,
        version: j['version'] as String?,
        sessions: (j['sessions'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(TmuxSessionModel.fromJson)
            .toList(),
        error: j['error'] as String?,
      );
}

class SnippetVariable {
  const SnippetVariable({required this.name, this.defaultValue = ''});

  final String name;
  final String defaultValue;
}

final RegExp _snippetVarPattern = RegExp(r'\{\{\s*([A-Za-z0-9_.\-\u4e00-\u9fff]+)(?::([^}]*))?\s*\}\}');

List<SnippetVariable> extractSnippetVariables(String command) {
  final seen = <String>{};
  final out = <SnippetVariable>[];
  for (final m in _snippetVarPattern.allMatches(command)) {
    final name = m.group(1)!.trim();
    if (seen.add(name)) {
      out.add(SnippetVariable(
        name: name,
        defaultValue: (m.group(2) ?? '').trim(),
      ));
    }
  }
  return out;
}

String renderSnippetCommand(String command, Map<String, String> values) {
  return command.replaceAllMapped(_snippetVarPattern, (m) {
    final name = m.group(1)!.trim();
    final fallback = (m.group(2) ?? '').trim();
    return values[name] ?? fallback;
  });
}

class SnippetModel {
  const SnippetModel({
    required this.id,
    required this.name,
    this.group = '',
    required this.command,
    this.description = '',
    this.autoExecute = false,
    this.favorite = false,
    this.updatedAt = '',
  });

  final String id;
  final String name;
  final String group;
  final String command;
  final String description;
  final bool autoExecute;
  final bool favorite;
  final String updatedAt;

  List<SnippetVariable> get variables => extractSnippetVariables(command);

  factory SnippetModel.fromJson(Map<String, dynamic> j) => SnippetModel(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        group: j['group'] as String? ?? '',
        command: j['command'] as String? ?? '',
        description: j['description'] as String? ?? '',
        autoExecute: j['autoExecute'] == true,
        favorite: j['favorite'] == true,
        updatedAt: j['updatedAt'] as String? ?? '',
      );
}

class RecordingStatusModel {
  const RecordingStatusModel({
    required this.active,
    required this.path,
    required this.format,
    required this.bytesWritten,
    required this.startedAtMs,
  });

  final bool active;
  final String path;
  final String format; // 'cast' | 'txt'
  final int bytesWritten;
  final int startedAtMs;

  factory RecordingStatusModel.fromJson(Map<String, dynamic> j) =>
      RecordingStatusModel(
        active: j['active'] == true,
        path: j['path'] as String? ?? '',
        format: j['format'] as String? ?? 'cast',
        bytesWritten: (j['bytesWritten'] as num?)?.toInt() ?? 0,
        startedAtMs: (j['startedAtMs'] as num?)?.toInt() ?? 0,
      );
}
