import 'dart:async';
import 'dart:io' show InternetAddress;

import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../l10n/strings.dart';
import '../models/orbit_models.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';
import 'tunnel_drawer.dart';

class TunnelEditorResult {
  const TunnelEditorResult({
    required this.input,
    required this.saveToRules,
    required this.startImmediately,
  });

  final Map<String, dynamic> input;
  final bool saveToRules;
  final bool startImmediately;
}

Future<TunnelEditorResult?> openTunnelEditorDialog(
  BuildContext context, {
  required OrbitStrings strings,
  required List<HostModel> hosts,
  TunnelRuleModel? initial,
  String? initialHostId,
  String? sessionTitle,
  String? sessionEndpoint,
  bool sessionOnly = false,
  bool defaultStartImmediately = false,
}) {
  return showDialog<TunnelEditorResult>(
    context: context,
    animationStyle: OrbitMotion.animationStyleOf(context),
    builder: (_) => TunnelEditorDialog(
      strings: strings,
      hosts: hosts,
      initial: initial,
      initialHostId: initialHostId,
      sessionTitle: sessionTitle,
      sessionEndpoint: sessionEndpoint,
      sessionOnly: sessionOnly,
      defaultStartImmediately: defaultStartImmediately,
    ),
  );
}

class TunnelEditorDialog extends StatefulWidget {
  const TunnelEditorDialog({
    super.key,
    required this.strings,
    required this.hosts,
    this.initial,
    this.initialHostId,
    this.sessionTitle,
    this.sessionEndpoint,
    this.sessionOnly = false,
    this.defaultStartImmediately = false,
  });

  final OrbitStrings strings;
  final List<HostModel> hosts;
  final TunnelRuleModel? initial;
  final String? initialHostId;
  final String? sessionTitle;
  final String? sessionEndpoint;
  final bool sessionOnly;
  final bool defaultStartImmediately;

  @override
  State<TunnelEditorDialog> createState() => _TunnelEditorDialogState();
}

class _TunnelEditorDialogState extends State<TunnelEditorDialog> {
  late final TextEditingController _name;
  late final TextEditingController _listenHost;
  late final TextEditingController _listenPort;
  late final TextEditingController _destHost;
  late final TextEditingController _destPort;
  late final TextEditingController _notes;
  late final Listenable _previewListenable;

  late String _type; // 'L' | 'R' | 'D'
  late String _hostId;
  late bool _autoReconnect;
  late bool _saveToRules;
  String? _error;

  bool get _isEditing => widget.initial != null && widget.initial!.id.isNotEmpty;

  @override
  void initState() {
    super.initState();
    final init = widget.initial;
    _type = init?.type ?? 'L';
    _hostId = init?.hostId.isNotEmpty == true
        ? init!.hostId
        : (widget.initialHostId?.isNotEmpty == true
            ? widget.initialHostId!
            : (widget.hosts.isNotEmpty ? widget.hosts.first.id : ''));
    _autoReconnect = init?.autoReconnect ?? true;
    _saveToRules = !widget.sessionOnly;

    _name = TextEditingController(text: init?.name ?? '');
    _listenHost = TextEditingController(text: init?.listenHost ?? '127.0.0.1');
    _listenPort = TextEditingController(
      text: init != null
          ? '${init.listenPort}'
          : (_type == 'D' ? '1080' : '8080'),
    );
    _destHost = TextEditingController(
      text: init != null && init.destHost.isNotEmpty ? init.destHost : '127.0.0.1',
    );
    _destPort = TextEditingController(
      text: init != null && init.destPort > 0 ? '${init.destPort}' : '80',
    );
    _notes = TextEditingController(text: init?.notes ?? '');
    _previewListenable = Listenable.merge([
      _listenHost,
      _listenPort,
      _destHost,
      _destPort,
    ]);
  }

  @override
  void dispose() {
    _name.dispose();
    _listenHost.dispose();
    _listenPort.dispose();
    _destHost.dispose();
    _destPort.dispose();
    _notes.dispose();
    super.dispose();
  }

  HostModel? get _selectedHost {
    for (final h in widget.hosts) {
      if (h.id == _hostId) return h;
    }
    return null;
  }

  void _switchType(String next) {
    if (_type == next) return;
    setState(() {
      _type = next;
      _error = null;
      if (next == 'D' && _listenPort.text.trim() == '8080') {
        _listenPort.text = '1080';
      } else if (next != 'D' && _listenPort.text.trim() == '1080') {
        _listenPort.text = '8080';
      }
      if (next != 'D' && _destHost.text.trim().isEmpty) {
        _destHost.text = '127.0.0.1';
      }
      if (next != 'D' && _destPort.text.trim().isEmpty) {
        _destPort.text = '80';
      }
    });
  }

  String _autoNameIfEmpty() {
    final typed = _name.text.trim();
    if (typed.isNotEmpty) return typed;
    final lp = _listenPort.text.trim();
    final dp = _destPort.text.trim();
    return switch (_type) {
      'D' => 'SOCKS5 :${lp.isEmpty ? '1080' : lp}',
      'R' => '远程 :$lp → :$dp',
      _ => '本地 :$lp → :$dp',
    };
  }

  String _buildCliPreview() {
    final lh = _listenHost.text.trim().isEmpty ? '127.0.0.1' : _listenHost.text.trim();
    final lp = int.tryParse(_listenPort.text.trim()) ?? 0;
    final dh = _destHost.text.trim().isEmpty ? '127.0.0.1' : _destHost.text.trim();
    final dp = int.tryParse(_destPort.text.trim()) ?? 0;
    final host = _saveToRules ? _selectedHost : null;
    final rule = TunnelRuleModel(
      id: '',
      name: '',
      hostId: _hostId,
      type: _type,
      listenHost: lh,
      listenPort: lp,
      destHost: _type == 'D' ? '' : dh,
      destPort: _type == 'D' ? 0 : dp,
    );
    if (host != null) {
      return rule.openSshCommand(host: host);
    }
    final endpoint = widget.sessionEndpoint ?? 'user@host';
    final parts = endpoint.split('@');
    final u = parts.length == 2 ? parts.first : 'user';
    final hostPort = parts.length == 2 ? parts.last : endpoint;
    final colonIdx = hostPort.lastIndexOf(':');
    final addr = colonIdx > 0 ? hostPort.substring(0, colonIdx) : hostPort;
    final port = colonIdx > 0 ? (int.tryParse(hostPort.substring(colonIdx + 1)) ?? 22) : 22;
    return rule.openSshCommand(username: u, address: addr, port: port);
  }

  void _submit({required bool startImmediately}) {
    final name = _autoNameIfEmpty();
    if (name.length > 80) {
      setState(() => _error = '隧道名称不能超过 80 个字符');
      return;
    }
    final needsHostId = !widget.sessionOnly && _saveToRules;
    if (needsHostId && _hostId.trim().isEmpty) {
      setState(() => _error = '请先选择关联的 SSH 主机');
      return;
    }

    final listenHost = _listenHost.text.trim().isEmpty ? '127.0.0.1' : _listenHost.text.trim();
    if (_hasInvalidHostChars(listenHost)) {
      setState(() => _error = '监听地址不能包含空格、@ 或路径分隔符');
      return;
    }
    final listenPort = int.tryParse(_listenPort.text.trim());
    if (_type == 'R') {
      if (listenPort == null || listenPort < 0 || listenPort > 65535) {
        setState(() => _error = '远端监听端口需为 0–65535 之间的整数（0 表示自动分配）');
        return;
      }
    } else {
      if (listenPort == null || listenPort < 1 || listenPort > 65535) {
        setState(() => _error = '监听端口需为 1–65535 之间的整数');
        return;
      }
    }

    var destHost = '';
    var destPort = 0;
    if (_type != 'D') {
      destHost = _destHost.text.trim();
      if (destHost.isEmpty || _hasInvalidHostChars(destHost)) {
        setState(() => _error = '请输入有效的目标地址（不能包含空格、@ 或路径分隔符）');
        return;
      }
      final parsedDestPort = int.tryParse(_destPort.text.trim());
      if (parsedDestPort == null || parsedDestPort < 1 || parsedDestPort > 65535) {
        setState(() => _error = '目标端口需为 1–65535 之间的整数');
        return;
      }
      destPort = parsedDestPort;
    }

    final input = <String, dynamic>{
      if (_isEditing) 'id': widget.initial!.id,
      'name': name,
      'hostId': _saveToRules ? _hostId : (widget.initialHostId ?? ''),
      'type': _type,
      'listenHost': listenHost,
      'listenPort': listenPort,
      'destHost': destHost,
      'destPort': destPort,
      'autoReconnect': _autoReconnect,
      'enabled': widget.initial?.enabled ?? false,
      'notes': _notes.text.trim(),
    };

    Navigator.of(context).pop(
      TunnelEditorResult(
        input: input,
        saveToRules: !widget.sessionOnly && _saveToRules,
        startImmediately: startImmediately,
      ),
    );
  }

  static bool _hasInvalidHostChars(String raw) {
    for (final code in raw.codeUnits) {
      if (code < 0x20 || code == 0x20 || code == 0x40 || code == 0x2F || code == 0x5C) {
        return true;
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = widget.strings;
    final isDynamic = _type == 'D';
    final isRemote = _type == 'R';
    final hostIds = widget.hosts.map((h) => h.id).toSet();
    final dropdownValue = hostIds.contains(_hostId)
        ? _hostId
        : (widget.hosts.isNotEmpty ? widget.hosts.first.id : '');
    if (dropdownValue != _hostId && widget.hosts.isNotEmpty && !widget.sessionOnly) {
      _hostId = dropdownValue;
    }

    final title = widget.sessionOnly
        ? s.t('tunnels.newQuick')
        : (_isEditing ? s.t('tunnels.edit') : s.t('tunnels.new'));
    final subtitle = !_saveToRules && widget.sessionEndpoint != null
        ? '${widget.sessionTitle ?? 'SSH'} · ${widget.sessionEndpoint}'
        : s.t('tunnels.typeDesc.$_type');

    return OrbitDialogShell(
      icon: LucideIcons.waypoints,
      title: title,
      subtitle: subtitle,
      subtitleMono: !_saveToRules && widget.sessionEndpoint != null,
      maxWidth: 560,
      footerHint: 'Esc 取消',
      onClose: () => Navigator.of(context).pop(),
      body: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 540),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // Type selector segmented pills
              Text(
                s.t('tunnels.field.type'),
                style: TextStyle(
                  color: c.textSecondary,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  _TypeOptionCard(
                    code: '-L',
                    label: s.t('tunnels.type.L'),
                    active: _type == 'L',
                    accent: c.accentPrimary,
                    onTap: () => _switchType('L'),
                  ),
                  const SizedBox(width: 8),
                  _TypeOptionCard(
                    code: '-R',
                    label: s.t('tunnels.type.R'),
                    active: _type == 'R',
                    accent: c.accentSecondary,
                    onTap: () => _switchType('R'),
                  ),
                  const SizedBox(width: 8),
                  _TypeOptionCard(
                    code: '-D',
                    label: s.t('tunnels.type.D'),
                    active: _type == 'D',
                    accent: tunnelTypeAccent(c, 'D'),
                    onTap: () => _switchType('D'),
                  ),
                ],
              ),
              const SizedBox(height: 12),

              // Live route preview banner
              AnimatedBuilder(
                animation: _previewListenable,
                builder: (context, _) {
                  final lh = _listenHost.text.trim().isEmpty ? '127.0.0.1' : _listenHost.text.trim();
                  final lp = _listenPort.text.trim().isEmpty ? '?' : _listenPort.text.trim();
                  final dh = _destHost.text.trim().isEmpty ? '127.0.0.1' : _destHost.text.trim();
                  final dp = _destPort.text.trim().isEmpty ? '?' : _destPort.text.trim();
                  final routeText = switch (_type) {
                    'D' => '本机 SOCKS5 $lh:$lp  ──SSH──▶  动态目标',
                    'R' => '远端 $lh:$lp  ──SSH──▶  本机 $dh:$dp',
                    _ => '本机 $lh:$lp  ──SSH──▶  远端 $dh:$dp',
                  };
                  return Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    decoration: BoxDecoration(
                      color: c.appBg,
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(color: c.borderSubtle),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(LucideIcons.route, size: 13, color: c.accentPrimary),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                routeText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: c.textPrimary,
                                  fontSize: 12,
                                  fontFamily: 'JetBrains Mono',
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _buildCliPreview(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: c.textMuted,
                            fontSize: 11,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
              const SizedBox(height: 14),

              // Name & Host row
              OrbitDialogField(
                label: s.t('tunnels.field.name'),
                controller: _name,
                hint: isDynamic
                    ? '例如 SOCKS5 代理'
                    : (isRemote ? '例如 本地 Web 暴露' : '例如 生产 PostgreSQL 映射'),
                prefixIcon: LucideIcons.tag,
                autofocus: true,
              ),
              const SizedBox(height: 12),

              if (_saveToRules) ...[
                Text(
                  s.t('tunnels.field.host'),
                  style: TextStyle(
                    color: c.textSecondary,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                if (widget.hosts.isEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                    decoration: BoxDecoration(
                      color: c.warning.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(color: c.warning.withValues(alpha: 0.35)),
                    ),
                    child: Text(
                      s.t('tunnels.noHostHint'),
                      style: TextStyle(color: c.warning, fontSize: 12),
                    ),
                  )
                else
                  OrbitDropdown<String>(
                    value: dropdownValue,
                    isExpanded: true,
                    items: [
                      for (final h in widget.hosts)
                        DropdownMenuItem<String>(
                          value: h.id,
                          child: Text(
                            '${h.name}  (${h.username}@${h.address}:${h.port})',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => _hostId = v);
                    },
                  ),
                const SizedBox(height: 12),
              ],

              // Listen endpoint
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 3,
                    child: OrbitDialogField(
                      label: isRemote
                          ? s.t('tunnels.field.remoteListenHost')
                          : s.t('tunnels.field.listenHost'),
                      controller: _listenHost,
                      hint: '127.0.0.1',
                      prefixIcon: LucideIcons.radio,
                      mono: true,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: OrbitDialogField(
                      label: isRemote
                          ? s.t('tunnels.field.remoteListenPort')
                          : s.t('tunnels.field.listenPort'),
                      controller: _listenPort,
                      hint: isDynamic ? '1080' : '8080',
                      prefixIcon: LucideIcons.hash,
                      mono: true,
                      required: true,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                children: [
                  for (final preset in const ['127.0.0.1', '0.0.0.0'])
                    InkWell(
                      onTap: () => setState(() => _listenHost.text = preset),
                      borderRadius: BorderRadius.circular(4),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                        decoration: BoxDecoration(
                          color: _listenHost.text.trim() == preset
                              ? c.accentPrimarySoft
                              : c.surface2,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: _listenHost.text.trim() == preset
                                ? c.accentPrimaryRing
                                : c.borderSubtle,
                          ),
                        ),
                        child: Text(
                          preset == '127.0.0.1' ? '127.0.0.1 (仅本机)' : '0.0.0.0 (全部网卡)',
                          style: TextStyle(
                            color: _listenHost.text.trim() == preset
                                ? c.accentPrimary
                                : c.textMuted,
                            fontSize: 10.5,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ),
                    ),
                ],
              ),

              if (isDynamic)
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: _listenHost,
                  builder: (context, value, _) {
                    final host = value.text.trim().toLowerCase().replaceAll(RegExp(r'^\[|\]$'), '');
                    if (host.isEmpty || host == 'localhost' ||
                        InternetAddress.tryParse(host)?.isLoopback == true) {
                      return const SizedBox.shrink();
                    }
                    return Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        s.t('tunnels.socksWarning'),
                        style: TextStyle(color: c.warning, fontSize: 12),
                      ),
                    );
                  },
                ),
              if (!isDynamic) ...[
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 3,
                      child: OrbitDialogField(
                        label: isRemote
                            ? s.t('tunnels.field.localDestHost')
                            : s.t('tunnels.field.destHost'),
                        controller: _destHost,
                        hint: '127.0.0.1',
                        prefixIcon: LucideIcons.server,
                        mono: true,
                        required: true,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: OrbitDialogField(
                        label: isRemote
                            ? s.t('tunnels.field.localDestPort')
                            : s.t('tunnels.field.destPort'),
                        controller: _destPort,
                        hint: '5432',
                        prefixIcon: LucideIcons.hash,
                        mono: true,
                        required: true,
                        keyboardType: TextInputType.number,
                        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      ),
                    ),
                  ],
                ),
              ],

              if (_saveToRules) ...[
                const SizedBox(height: 12),
                OrbitDialogField(
                  label: s.t('tunnels.field.notes'),
                  controller: _notes,
                  hint: '可选用途说明',
                  prefixIcon: LucideIcons.fileText,
                ),
                const SizedBox(height: 10),
                InkWell(
                  onTap: () => setState(() => _autoReconnect = !_autoReconnect),
                  borderRadius: BorderRadius.circular(5),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 20,
                          height: 20,
                          child: Checkbox(
                            value: _autoReconnect,
                            onChanged: (v) => setState(() => _autoReconnect = v ?? true),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            s.t('tunnels.field.autoReconnect'),
                            style: TextStyle(color: c.textSecondary, fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],

              if (widget.defaultStartImmediately && !widget.sessionOnly && !_isEditing) ...[
                const SizedBox(height: 4),
                InkWell(
                  onTap: () => setState(() => _saveToRules = !_saveToRules),
                  borderRadius: BorderRadius.circular(5),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 20,
                          height: 20,
                          child: Checkbox(
                            value: _saveToRules,
                            onChanged: (v) => setState(() => _saveToRules = v ?? true),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            s.t('tunnels.field.saveToRules'),
                            style: TextStyle(color: c.textSecondary, fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],

              if (_error != null) ...[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: c.error.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: c.error.withValues(alpha: 0.4)),
                  ),
                  child: Row(
                    children: [
                      Icon(LucideIcons.alertCircle, size: 14, color: c.error),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _error!,
                          style: TextStyle(color: c.error, fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.t('common.cancel')),
        ),
        if (!widget.sessionOnly && !widget.defaultStartImmediately)
          ElevatedButton.icon(
            onPressed: widget.hosts.isEmpty ? null : () => _submit(startImmediately: false),
            icon: const Icon(LucideIcons.check, size: 14),
            label: Text(s.t('common.save')),
          ),
        if (widget.defaultStartImmediately && !widget.sessionOnly && _saveToRules)
          OutlinedButton(
            onPressed: widget.hosts.isEmpty ? null : () => _submit(startImmediately: false),
            child: Text(s.t('common.save')),
          ),
        if (widget.sessionOnly || widget.defaultStartImmediately)
          ElevatedButton.icon(
            onPressed: (!widget.sessionOnly && _saveToRules && widget.hosts.isEmpty)
                ? null
                : () => _submit(startImmediately: true),
            icon: const Icon(LucideIcons.play, size: 13.5),
            label: Text(
              widget.sessionOnly || !_saveToRules
                  ? s.t('tunnels.start')
                  : '${s.t('common.save')}并${s.t('tunnels.start')}',
            ),
          ),
      ],
    );
  }
}

class _TypeOptionCard extends StatelessWidget {
  const _TypeOptionCard({
    required this.code,
    required this.label,
    required this.active,
    required this.accent,
    required this.onTap,
  });

  final String code;
  final String label;
  final bool active;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Expanded(
      child: OrbitPressable(
        pressScale: 0.97,
        onTap: onTap,
        builder: (context, hovered, _) => AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: active
                ? accent.withValues(alpha: 0.16)
                : (hovered ? c.surface2 : c.appBg),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: active
                  ? accent.withValues(alpha: 0.7)
                  : (hovered ? c.borderControl : c.borderSubtle),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: active ? accent.withValues(alpha: 0.25) : c.surface2,
                  borderRadius: BorderRadius.circular(3),
                ),
                child: Text(
                  code,
                  style: TextStyle(
                    color: active ? accent : c.textMuted,
                    fontSize: 10.5,
                    fontFamily: 'JetBrains Mono',
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: active ? c.textPrimary : c.textSecondary,
                    fontSize: 12,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
