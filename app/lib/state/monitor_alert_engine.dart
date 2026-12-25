import '../models/monitor_models.dart';

/// Metric identifiers understood by [MonitorAlertEngine].
///
/// Every metric is derived from data the existing zero-agent probe already
/// collects, so enabling alerts never adds an extra SSH round trip.
class MonitorAlertMetric {
  const MonitorAlertMetric(this.id, this.unit, this.aggregate);

  final String id;
  final String unit;

  /// Aggregate metrics report the worst offender across a list (disks, GPUs)
  /// and carry that item's name in [MonitorAlertSample.detail].
  final bool aggregate;

  static const cpuPercent = MonitorAlertMetric('cpuPercent', '%', false);
  static const memPercent = MonitorAlertMetric('memPercent', '%', false);
  static const swapPercent = MonitorAlertMetric('swapPercent', '%', false);
  static const load1 = MonitorAlertMetric('load1', '', false);
  static const diskPercent = MonitorAlertMetric('diskPercent', '%', true);
  static const inodePercent = MonitorAlertMetric('inodePercent', '%', true);
  static const netRxMbps = MonitorAlertMetric('netRxMbps', 'Mbps', false);
  static const netTxMbps = MonitorAlertMetric('netTxMbps', 'Mbps', false);
  static const gpuPercent = MonitorAlertMetric('gpuPercent', '%', true);
  static const failedServices = MonitorAlertMetric('failedServices', '', true);
  static const stoppedContainers =
      MonitorAlertMetric('stoppedContainers', '', true);

  static const all = <MonitorAlertMetric>[
    cpuPercent,
    memPercent,
    swapPercent,
    load1,
    diskPercent,
    inodePercent,
    netRxMbps,
    netTxMbps,
    gpuPercent,
    failedServices,
    stoppedContainers,
  ];

  static MonitorAlertMetric? byId(String id) {
    for (final m in all) {
      if (m.id == id) return m;
    }
    return null;
  }
}

/// A user-defined threshold rule. An empty [hostId] applies to every host.
class MonitorAlertRule {
  const MonitorAlertRule({
    required this.id,
    this.hostId = '',
    this.metric = 'cpuPercent',
    this.op = 'gte',
    this.threshold = 90,
    this.enabled = true,
    this.label = '',
  });

  final String id;
  final String hostId;
  final String metric;
  final String op; // 'gte' | 'lte'
  final double threshold;
  final bool enabled;
  final String label;

  bool get isLowerBound => op == 'lte';

  bool appliesTo(String hostId) =>
      this.hostId.isEmpty || this.hostId == hostId;

  String get displayName {
    if (label.trim().isNotEmpty) return label.trim();
    final m = MonitorAlertMetric.byId(metric);
    final unit = m == null ? '' : m.unit;
    return '$metric ${isLowerBound ? '≤' : '≥'} $threshold$unit';
  }

  MonitorAlertRule copyWith({
    String? id,
    String? hostId,
    String? metric,
    String? op,
    double? threshold,
    bool? enabled,
    String? label,
  }) => MonitorAlertRule(
    id: id ?? this.id,
    hostId: hostId ?? this.hostId,
    metric: metric ?? this.metric,
    op: op ?? this.op,
    threshold: threshold ?? this.threshold,
    enabled: enabled ?? this.enabled,
    label: label ?? this.label,
  );

  factory MonitorAlertRule.fromJson(Map<String, dynamic> j) => MonitorAlertRule(
    id: j['id'] as String? ?? '',
    hostId: j['hostId'] as String? ?? '',
    metric: j['metric'] as String? ?? 'cpuPercent',
    op: (j['op'] as String? ?? 'gte') == 'lte' ? 'lte' : 'gte',
    threshold: (j['threshold'] as num?)?.toDouble() ?? 90,
    enabled: j['enabled'] as bool? ?? true,
    label: j['label'] as String? ?? '',
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'hostId': hostId,
    'metric': metric,
    'op': op,
    'threshold': threshold,
    'enabled': enabled,
    'label': label,
  };
}

/// One metric reading extracted from a snapshot, plus the offending item name
/// for aggregate metrics (mount point, GPU name, unit name...).
class MonitorAlertSample {
  const MonitorAlertSample(this.value, {this.detail = ''});

  final double value;
  final String detail;
}

/// A state transition produced by the engine: either a rule started firing or
/// a previously firing rule recovered.
class MonitorAlertEvent {
  const MonitorAlertEvent({
    required this.rule,
    required this.hostId,
    required this.hostName,
    required this.sessionId,
    required this.value,
    required this.detail,
    required this.resolved,
    required this.atMs,
  });

  final MonitorAlertRule rule;
  final String hostId;
  final String hostName;
  final String sessionId;
  final double value;
  final String detail;
  final bool resolved;
  final int atMs;

  String get key => '${rule.id}@$hostId';
}

/// A currently breached rule, kept so the UI can highlight offending metrics.
class MonitorActiveAlert {
  const MonitorActiveAlert({
    required this.rule,
    required this.hostId,
    required this.hostName,
    required this.sessionId,
    required this.value,
    required this.detail,
    required this.sinceMs,
  });

  final MonitorAlertRule rule;
  final String hostId;
  final String hostName;
  final String sessionId;
  final double value;
  final String detail;
  final int sinceMs;

  String get key => '${rule.id}@$hostId';
}

class _RuleState {
  _RuleState({required this.firing, required this.lastNotifiedMs});

  bool firing;
  int lastNotifiedMs;
}

/// Evaluates threshold rules against monitor snapshots with per-rule cooldown
/// and recovery detection.
///
/// Pure Dart with no Flutter dependency so it can be unit tested directly.
/// The engine never notifies twice for the same continuous breach within the
/// cooldown window, and emits a single `resolved` event when a metric recovers.
class MonitorAlertEngine {
  MonitorAlertEngine({this.cooldown = const Duration(seconds: 300)});

  Duration cooldown;

  final Map<String, _RuleState> _states = {};
  final Map<String, MonitorActiveAlert> _active = {};

  List<MonitorActiveAlert> get activeAlerts => _active.values.toList();

  List<MonitorActiveAlert> activeForHost(String hostId) =>
      _active.values.where((a) => a.hostId == hostId).toList();

  bool isRuleFiring(String ruleId, String hostId) =>
      _active.containsKey('$ruleId@$hostId');

  /// Drops cached state for rules that no longer exist or were disabled, so a
  /// deleted rule cannot keep a stale highlight alive.
  void pruneRules(List<MonitorAlertRule> rules) {
    final live = rules.where((r) => r.enabled).map((r) => r.id).toSet();
    _states.removeWhere((key, _) => !live.contains(key.split('@').first));
    _active.removeWhere((key, _) => !live.contains(key.split('@').first));
  }

  void forgetHost(String hostId) {
    _states.removeWhere((key, _) => key.endsWith('@$hostId'));
    _active.removeWhere((key, _) => key.endsWith('@$hostId'));
  }

  void reset() {
    _states.clear();
    _active.clear();
  }

  /// Returns only transitions (newly firing / newly recovered), not every
  /// sample, so callers can surface notifications without de-duplicating.
  List<MonitorAlertEvent> evaluate({
    required String hostId,
    required String hostName,
    required String sessionId,
    required ServerMonitorSnapshotModel snapshot,
    required List<MonitorAlertRule> rules,
    DateTime? now,
  }) {
    final at = now ?? DateTime.now();
    final atMs = at.millisecondsSinceEpoch;
    final events = <MonitorAlertEvent>[];

    for (final rule in rules) {
      if (!rule.enabled || !rule.appliesTo(hostId)) continue;
      final sample = sampleFor(rule.metric, snapshot);
      // A section that was not part of this probe carries no data; skipping
      // avoids false "recovered" events when the drawer switches tabs.
      if (sample == null) continue;

      final key = '${rule.id}@$hostId';
      final breached = rule.isLowerBound
          ? sample.value <= rule.threshold
          : sample.value >= rule.threshold;
      final state = _states[key];

      if (breached) {
        final lastNotified = state?.lastNotifiedMs ?? 0;
        final cooledDown =
            state == null || atMs - lastNotified >= cooldown.inMilliseconds;
        _active[key] = MonitorActiveAlert(
          rule: rule,
          hostId: hostId,
          hostName: hostName,
          sessionId: sessionId,
          value: sample.value,
          detail: sample.detail,
          sinceMs: state?.firing == true
              ? (_active[key]?.sinceMs ?? atMs)
              : atMs,
        );
        if (cooledDown) {
          _states[key] = _RuleState(firing: true, lastNotifiedMs: atMs);
          events.add(MonitorAlertEvent(
            rule: rule,
            hostId: hostId,
            hostName: hostName,
            sessionId: sessionId,
            value: sample.value,
            detail: sample.detail,
            resolved: false,
            atMs: atMs,
          ));
        } else {
          state.firing = true;
        }
      } else if (state?.firing == true) {
        _states.remove(key);
        _active.remove(key);
        events.add(MonitorAlertEvent(
          rule: rule,
          hostId: hostId,
          hostName: hostName,
          sessionId: sessionId,
          value: sample.value,
          detail: sample.detail,
          resolved: true,
          atMs: atMs,
        ));
      } else {
        _active.remove(key);
      }
    }
    return events;
  }

  /// Extracts a metric reading, or null when the snapshot lacks that section.
  static MonitorAlertSample? sampleFor(
    String metric,
    ServerMonitorSnapshotModel snap,
  ) {
    final o = snap.overview;
    switch (metric) {
      case 'cpuPercent':
        return MonitorAlertSample(o.cpuPercent);
      case 'memPercent':
        return MonitorAlertSample(o.memPercent);
      case 'swapPercent':
        return o.swapTotalBytes > 0
            ? MonitorAlertSample(o.swapPercent)
            : null;
      case 'load1':
        return MonitorAlertSample(o.load1);
      case 'netRxMbps':
        return MonitorAlertSample(o.netRxBytesPerSec / 125000.0);
      case 'netTxMbps':
        return MonitorAlertSample(o.netTxBytesPerSec / 125000.0);
      case 'diskPercent':
        return _worst(snap.disks, (d) => d.usedPercent, (d) => d.mountPoint);
      case 'inodePercent':
        return _worst(
          snap.disks.where((d) => d.inodesTotal > 0).toList(),
          (d) => d.inodesPercent,
          (d) => d.mountPoint,
        );
      case 'gpuPercent':
        return _worst(snap.gpus, (g) => g.utilPercent, (g) => g.name);
      case 'failedServices':
        if (!snap.systemdAvailable) return null;
        final failed = snap.services.where((s) => s.isFailed).toList();
        return MonitorAlertSample(
          failed.length.toDouble(),
          detail: failed.map((s) => s.unit).take(3).join(', '),
        );
      case 'stoppedContainers':
        if (!snap.dockerAvailable) return null;
        final stopped = snap.containers.where((c) => !c.isRunning).toList();
        return MonitorAlertSample(
          stopped.length.toDouble(),
          detail: stopped.map((c) => c.name).take(3).join(', '),
        );
      default:
        return null;
    }
  }

  static MonitorAlertSample? _worst<T>(
    List<T> items,
    double Function(T) value,
    String Function(T) name,
  ) {
    if (items.isEmpty) return null;
    var worst = items.first;
    for (final item in items.skip(1)) {
      if (value(item) > value(worst)) worst = item;
    }
    return MonitorAlertSample(value(worst), detail: name(worst));
  }
}