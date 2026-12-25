import 'dart:async';

import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/orbit_models.dart' show HostModel;
import '../theme/flutter_material.dart';
import '../state/monitor_alert_engine.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

/// Localized label for a metric id, falling back to the raw id.
String monitorAlertMetricLabel(WorkbenchController ctrl, String metric) {
  final key = 'monitorAlert.metric.$metric';
  final text = ctrl.strings.t(key);
  return text == key ? metric : text;
}

/// Renders a metric reading with its unit, e.g. `92.4%` or `3 个`.
String monitorAlertValueText(
  WorkbenchController ctrl,
  String metric,
  double value,
) {
  final m = MonitorAlertMetric.byId(metric);
  final digits = (metric == 'failedServices' || metric == 'stoppedContainers')
      ? 0
      : (metric == 'load1' ? 2 : 1);
  final number = value.toStringAsFixed(digits);
  if (m == null) return number;
  if (m.unit.isEmpty) {
    final countUnit = ctrl.strings.t('monitorAlert.unit.count');
    return countUnit.isEmpty ? number : '$number $countUnit';
  }
  return '$number${m.unit}';
}

/// Opens the alert settings + rule list dialog.
Future<void> showMonitorAlertDialog(
  BuildContext context,
  WorkbenchController ctrl,
) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => _MonitorAlertDialog(controller: ctrl),
  );
}

class _MonitorAlertDialog extends StatelessWidget {
  const _MonitorAlertDialog({required this.controller});

  final WorkbenchController controller;

  static const _cooldownChoices = <int>[60, 300, 600, 1800, 3600];
  static const _pollChoices = <int>[15, 30, 60, 300];

  String _durationText(int secs) {
    if (secs < 60) return '$secs 秒';
    if (secs % 60 == 0) return '${secs ~/ 60} 分钟';
    return '${secs ~/ 60} 分 ${secs % 60} 秒';
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = controller;
    return ListenableBuilder(
      listenable: ctrl,
      builder: (ctx, _) {
        final c = ctx.orbit;
        final s = ctrl.strings;
        final prefs = ctrl.preferences;
        final rules = prefs.monitorAlertRules;
        return OrbitDialogShell(
          icon: LucideIcons.bellRing,
          title: s.t('monitorAlert.title'),
          subtitle: s.t('monitorAlert.subtitle'),
          maxWidth: 520,
          onClose: () => Navigator.of(ctx).pop(),
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              _SwitchRow(
                label: s.t('monitorAlert.enabled'),
                value: prefs.monitorAlertsEnabled,
                onChanged: (v) => unawaited(
                  ctrl.updatePreferences(
                    prefs.copyWith(monitorAlertsEnabled: v),
                  ),
                ),
              ),
              _SwitchRow(
                label: s.t('monitorAlert.notify'),
                value: prefs.monitorAlertsNotify,
                onChanged: prefs.monitorAlertsEnabled
                    ? (v) => unawaited(
                        ctrl.updatePreferences(
                          prefs.copyWith(monitorAlertsNotify: v),
                        ),
                      )
                    : null,
              ),
              const SizedBox(height: 6),
              _FieldRow(
                label: s.t('monitorAlert.cooldown'),
                child: OrbitDropdown<int>(
                  value: _cooldownChoices.contains(prefs.monitorAlertCooldownSecs)
                      ? prefs.monitorAlertCooldownSecs
                      : 300,
                  width: 132,
                  items: [
                    for (final v in _cooldownChoices)
                      DropdownMenuItem(value: v, child: Text(_durationText(v))),
                  ],
                  onChanged: prefs.monitorAlertsEnabled
                      ? (v) {
                          if (v == null) return;
                          unawaited(
                            ctrl.updatePreferences(
                              prefs.copyWith(monitorAlertCooldownSecs: v),
                            ),
                          );
                        }
                      : null,
                ),
              ),
              _FieldRow(
                label: s.t('monitorAlert.poll'),
                child: OrbitDropdown<int>(
                  value: _pollChoices.contains(prefs.monitorAlertPollSecs)
                      ? prefs.monitorAlertPollSecs
                      : 15,
                  width: 132,
                  items: [
                    for (final v in _pollChoices)
                      DropdownMenuItem(value: v, child: Text(_durationText(v))),
                  ],
                  onChanged: prefs.monitorAlertsEnabled
                      ? (v) {
                          if (v == null) return;
                          unawaited(
                            ctrl.updatePreferences(
                              prefs.copyWith(monitorAlertPollSecs: v),
                            ),
                          );
                        }
                      : null,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${s.t('monitorAlert.rules')} · ${rules.length}',
                      style: TextStyle(
                        color: c.textSecondary,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  OrbitToolbarButton(
                    icon: LucideIcons.plus,
                    label: s.t('monitorAlert.addRule'),
                    height: 28,
                    onTap: () => unawaited(_editRule(ctx, null)),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (rules.isEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 14,
                  ),
                  decoration: BoxDecoration(
                    color: c.surface2,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: c.borderSubtle),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.t('monitorAlert.emptyRules'),
                        style: TextStyle(color: c.textSecondary, fontSize: 12),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        s.t('monitorAlert.emptyRulesHint'),
                        style: TextStyle(color: c.textMuted, fontSize: 11),
                      ),
                    ],
                  ),
                )
              else
                for (final rule in rules)
                  _RuleTile(
                    controller: ctrl,
                    rule: rule,
                    onEdit: () => unawaited(_editRule(ctx, rule)),
                    onToggle: (v) => unawaited(
                      ctrl.saveMonitorAlertRule(rule.copyWith(enabled: v)),
                    ),
                    onDelete: () async {
                      await ctrl.deleteMonitorAlertRule(rule.id);
                      ctrl.showNotice(s.t('monitorAlert.deleted'));
                    },
                  ),
            ],
          ),
          actions: [
            ElevatedButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(s.t('common.close')),
            ),
          ],
        );
      },
    );
  }

  Future<void> _editRule(BuildContext ctx, MonitorAlertRule? rule) {
    return showDialog<void>(
      context: ctx,
      builder: (dialogCtx) => _RuleEditorDialog(
        controller: controller,
        rule: rule,
      ),
    );
  }
}

class _RuleTile extends StatelessWidget {
  const _RuleTile({
    required this.controller,
    required this.rule,
    required this.onEdit,
    required this.onToggle,
    required this.onDelete,
  });

  final WorkbenchController controller;
  final MonitorAlertRule rule;
  final VoidCallback onEdit;
  final ValueChanged<bool> onToggle;
  final Future<void> Function() onDelete;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ctrl = controller;
    final hostName = rule.hostId.isEmpty
        ? ctrl.strings.t('monitorAlert.allHosts')
        : (ctrl.hosts.where((h) => h.id == rule.hostId).firstOrNull?.name ??
            rule.hostId);
    final metric = MonitorAlertMetric.byId(rule.metric);
    final unit = metric?.unit ?? '';
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: rule.enabled ? c.borderSubtle : c.borderSubtle,
        ),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 28,
            height: 24,
            child: Checkbox(
              value: rule.enabled,
              onChanged: (v) => onToggle(v ?? false),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  rule.label.trim().isNotEmpty
                      ? rule.label.trim()
                      : monitorAlertMetricLabel(ctrl, rule.metric),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: rule.enabled ? c.textPrimary : c.textDisabled,
                    fontSize: 12.5,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${monitorAlertMetricLabel(ctrl, rule.metric)} '
                  '${rule.isLowerBound ? '≤' : '≥'} '
                  '${rule.threshold.toStringAsFixed(rule.threshold == rule.threshold.roundToDouble() ? 0 : 1)}$unit'
                  ' · $hostName',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.textMuted,
                    fontSize: 10.5,
                    fontFamily: 'JetBrains Mono',
                  ),
                ),
              ],
            ),
          ),
          OrbitIconAction(
            icon: LucideIcons.pencil,
            tooltip: ctrl.strings.t('monitorAlert.editRule'),
            onTap: onEdit,
          ),
          OrbitIconAction(
            icon: LucideIcons.trash2,
            tooltip: ctrl.strings.t('common.delete'),
            danger: true,
            onTap: () => unawaited(onDelete()),
          ),
        ],
      ),
    );
  }
}

class _RuleEditorDialog extends StatefulWidget {
  const _RuleEditorDialog({required this.controller, this.rule});

  final WorkbenchController controller;
  final MonitorAlertRule? rule;

  @override
  State<_RuleEditorDialog> createState() => _RuleEditorDialogState();
}

class _RuleEditorDialogState extends State<_RuleEditorDialog> {
  late String _metric = widget.rule?.metric ?? 'cpuPercent';
  late String _op = widget.rule?.op ?? 'gte';
  late String _hostId = widget.rule?.hostId ?? '';
  late bool _enabled = widget.rule?.enabled ?? true;
  late final TextEditingController _thresholdCtrl = TextEditingController(
    text: (widget.rule?.threshold ?? 90).toStringAsFixed(
      (widget.rule?.threshold ?? 90) ==
              (widget.rule?.threshold ?? 90).roundToDouble()
          ? 0
          : 1,
    ),
  );
  late final TextEditingController _labelCtrl =
      TextEditingController(text: widget.rule?.label ?? '');
  String? _error;

  @override
  void dispose() {
    _thresholdCtrl.dispose();
    _labelCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final value = double.tryParse(_thresholdCtrl.text.trim());
    if (value == null || !value.isFinite) {
      setState(
        () => _error = widget.controller.strings.t(
          'monitorAlert.invalidThreshold',
        ),
      );
      return;
    }
    final existing = widget.rule;
    final rule = MonitorAlertRule(
      id: existing?.id ??
          'alert-${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}',
      hostId: _hostId,
      metric: _metric,
      op: _op,
      threshold: value,
      enabled: _enabled,
      label: _labelCtrl.text.trim(),
    );
    await widget.controller.saveMonitorAlertRule(rule);
    if (!mounted) return;
    widget.controller.showNotice(
      widget.controller.strings.t('monitorAlert.saved'),
    );
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ctrl = widget.controller;
    final s = ctrl.strings;
    final hosts = ctrl.hosts;
    final metric = MonitorAlertMetric.byId(_metric);
    return OrbitDialogShell(
      icon: LucideIcons.slidersHorizontal,
      title: s.t(
        widget.rule == null ? 'monitorAlert.addRule' : 'monitorAlert.editRule',
      ),
      maxWidth: 460,
      onClose: () => Navigator.of(context).pop(),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _FieldRow(
            label: s.t('monitorAlert.metric'),
            child: OrbitDropdown<String>(
              value: _metric,
              width: 236,
              items: [
                for (final m in MonitorAlertMetric.all)
                  DropdownMenuItem(
                    value: m.id,
                    child: Text(
                      monitorAlertMetricLabel(ctrl, m.id),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (v) {
                if (v == null) return;
                setState(() => _metric = v);
              },
            ),
          ),
          _FieldRow(
            label: s.t('monitorAlert.condition'),
            child: OrbitDropdown<String>(
              value: _op,
              width: 236,
              items: [
                DropdownMenuItem(value: 'gte', child: Text(s.t('monitorAlert.gte'))),
                DropdownMenuItem(value: 'lte', child: Text(s.t('monitorAlert.lte'))),
              ],
              onChanged: (v) {
                if (v == null) return;
                setState(() => _op = v);
              },
            ),
          ),
          _FieldRow(
            label: s.t('monitorAlert.threshold'),
            child: SizedBox(
              width: 236,
              child: TextField(
                controller: _thresholdCtrl,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                ],
                style: TextStyle(
                  color: c.textPrimary,
                  fontSize: 12.5,
                  fontFamily: 'JetBrains Mono',
                ),
                decoration: InputDecoration(
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 8,
                  ),
                  suffixText: metric == null || metric.unit.isEmpty
                      ? null
                      : ' ${metric.unit}',
                  suffixStyle: TextStyle(color: c.textMuted, fontSize: 11.5),
                  errorText: _error,
                  errorStyle: const TextStyle(fontSize: 10.5),
                ),
                onChanged: (_) {
                  if (_error != null) setState(() => _error = null);
                },
                onSubmitted: (_) => unawaited(_save()),
              ),
            ),
          ),
          _FieldRow(
            label: s.t('monitorAlert.host'),
            child: OrbitDropdown<String>(
              value: hosts.any((h) => h.id == _hostId) ? _hostId : '',
              width: 236,
              items: [
                DropdownMenuItem(
                  value: '',
                  child: Text(s.t('monitorAlert.allHosts')),
                ),
                for (final HostModel h in hosts)
                  DropdownMenuItem(
                    value: h.id,
                    child: Text(h.name, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (v) => setState(() => _hostId = v ?? ''),
            ),
          ),
          _FieldRow(
            label: s.t('monitorAlert.label'),
            child: SizedBox(
              width: 236,
              child: TextField(
                controller: _labelCtrl,
                style: TextStyle(color: c.textPrimary, fontSize: 12.5),
                decoration: InputDecoration(
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 8,
                  ),
                  hintText: s.t('monitorAlert.labelHint'),
                  hintStyle: TextStyle(color: c.textMuted, fontSize: 11),
                ),
              ),
            ),
          ),
          const SizedBox(height: 4),
          _SwitchRow(
            label: s.t('monitorAlert.ruleEnabled'),
            value: _enabled,
            onChanged: (v) => setState(() => _enabled = v),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.t('common.close')),
        ),
        ElevatedButton(
          onPressed: () => unawaited(_save()),
          child: Text(s.t('common.save')),
        ),
      ],
    );
  }
}

class _FieldRow extends StatelessWidget {
  const _FieldRow({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 132,
            child: Text(
              label,
              style: TextStyle(color: c.textSecondary, fontSize: 12),
            ),
          ),
          const SizedBox(width: 8),
          child,
        ],
      ),
    );
  }
}

class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: onChanged == null ? c.textDisabled : c.textSecondary,
                fontSize: 12,
              ),
            ),
          ),
          Switch(
            value: value,
            onChanged: onChanged,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
        ],
      ),
    );
  }
}