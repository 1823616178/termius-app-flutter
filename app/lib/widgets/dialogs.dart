import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/app_update_service.dart';
import 'orbit_ui.dart';
import 'ssh_connecting_3d.dart';

class HostTrustDialog extends StatelessWidget {
  const HostTrustDialog({
    super.key,
    required this.challenge,
    required this.onDecision,
  });

  final HostTrustChallengeModel challenge;
  final ValueChanged<bool> onDecision;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final mismatch = challenge.previousFingerprint != null;
    return AlertDialog(
      title: Row(
        children: [
          Icon(
            mismatch ? LucideIcons.shieldAlert : LucideIcons.shieldCheck,
            color: mismatch ? c.seal : c.accentPrimary,
            size: 20,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(mismatch ? '警告：主机密钥指纹已变更！' : '确认服务器身份指纹'),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                mismatch
                    ? '该主机的公钥指纹与之前信任的记录不一致，可能存在中间人攻击或系统重装，请谨慎核对：'
                    : '首次连接到该 SSH 主机，请确认以下指纹是否与服务器一致：',
                style: TextStyle(
                  color: mismatch ? c.error : c.textSecondary,
                  fontSize: 12.5,
                ),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: c.appBg,
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(color: mismatch ? c.seal : c.border),
                ),
                child: Column(
                  children: [
                    _InfoLine(
                      label: '目标主机',
                      value: formatHostPort(challenge.address, challenge.port),
                    ),
                    _InfoLine(label: '密钥算法', value: challenge.algorithm),
                    _InfoLine(
                      label: '当前指纹',
                      value: challenge.fingerprint,
                      mono: true,
                    ),
                    if (mismatch)
                      _InfoLine(
                        label: '历史指纹',
                        value: challenge.previousFingerprint!,
                        mono: true,
                        danger: true,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => onDecision(false),
          child: const Text('拒绝连接'),
        ),
        ElevatedButton(
          onPressed: () => onDecision(true),
          style: mismatch
              ? ElevatedButton.styleFrom(
                  backgroundColor: c.seal,
                  foregroundColor: Colors.white,
                )
              : null,
          child: Text(mismatch ? '仍信任并覆盖' : '信任并继续'),
        ),
      ],
    );
  }
}

class PasswordPromptDialog extends StatefulWidget {
  const PasswordPromptDialog({
    super.key,
    required this.title,
    required this.subtitle,
    required this.onCancel,
    required this.onSubmit,
  });

  final String title;
  final String subtitle;
  final VoidCallback onCancel;
  final ValueChanged<String> onSubmit;

  @override
  State<PasswordPromptDialog> createState() => _PasswordPromptDialogState();
}

class _PasswordPromptDialogState extends State<PasswordPromptDialog> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return OrbitDialogShell(
      icon: LucideIcons.keyRound,
      title: '输入密码 · ${widget.title}',
      subtitle: widget.subtitle,
      subtitleMono: true,
      maxWidth: 420,
      footerHint: 'Enter 连接 · Esc 取消',
      onClose: widget.onCancel,
      body: OrbitDialogField(
        label: 'SSH 登录密码',
        controller: _ctrl,
        hint: '输入当前会话的登录密码',
        prefixIcon: LucideIcons.lock,
        obscure: true,
        autofocus: true,
        required: true,
        onSubmitted: (v) => widget.onSubmit(v),
      ),
      actions: [
        OutlinedButton(onPressed: widget.onCancel, child: const Text('取消')),
        ElevatedButton.icon(
          onPressed: () => widget.onSubmit(_ctrl.text),
          icon: const Icon(LucideIcons.logIn, size: 14),
          label: const Text('连接'),
        ),
      ],
    );
  }
}

class SftpConflictOverlay extends StatelessWidget {
  const SftpConflictOverlay({
    super.key,
    required this.controller,
    required this.sessionId,
    required this.child,
    this.borderRadius,
  });

  final WorkbenchController controller;
  final String? sessionId;
  final Widget child;
  final BorderRadius? borderRadius;

  @override
  Widget build(BuildContext context) {
    final reduced = OrbitMotion.reduced(context);
    final switcherLayout = OrbitMotion.switcherLayoutOf(context);
    final duration = OrbitMotion.durationOf(context, OrbitMotion.modal);
    final reverseDuration = OrbitMotion.durationOf(
      context,
      const Duration(milliseconds: 140),
    );

    return ListenableBuilder(
      listenable: controller,
      child: child,
      builder: (context, listChild) {
        final conflicts = controller.conflictsForSession(sessionId);
        final prompt = conflicts.firstOrNull;
        final stack = Stack(
          fit: StackFit.expand,
          children: [
            IgnorePointer(
              ignoring: prompt != null,
              child: ExcludeFocus(
                excluding: prompt != null,
                child: listChild!,
              ),
            ),
            Positioned.fill(
              child: IgnorePointer(
                ignoring: prompt == null,
                child: AnimatedSwitcher(
                  duration: duration,
                  reverseDuration: reverseDuration,
                  layoutBuilder: switcherLayout,
                  switchInCurve: OrbitMotion.out,
                  switchOutCurve: OrbitMotion.inCurve,
                  transitionBuilder: OrbitMotion.fadeTransitionOf(context),
                  child: prompt == null
                      ? const SizedBox.shrink()
                      : SizedBox.expand(
                          key: const ValueKey('sftp-conflict-scrim'),
                          child: ColoredBox(
                            color: Colors.black.withValues(alpha: 0.58),
                            child: Center(
                              child: SingleChildScrollView(
                                primary: false,
                                padding: const EdgeInsets.all(10),
                                child: AnimatedSwitcher(
                                  duration: duration,
                                  reverseDuration: reverseDuration,
                                  layoutBuilder: switcherLayout,
                                  switchInCurve: OrbitMotion.out,
                                  switchOutCurve: OrbitMotion.inCurve,
                                  transitionBuilder: (card, animation) {
                                    final progress =
                                        reduced ? kAlwaysCompleteAnimation : animation;
                                    return FadeTransition(
                                      opacity: progress,
                                      child: ScaleTransition(
                                        scale: Tween<double>(begin: 0.96, end: 1.0)
                                            .chain(CurveTween(curve: OrbitMotion.spring))
                                            .animate(progress),
                                        child: card,
                                      ),
                                    );
                                  },
                                  child: SftpConflictDialog(
                                    key: ValueKey('conflict-${prompt.promptId}'),
                                    prompt: prompt,
                                    queuedCount: conflicts.length,
                                    onResolve: (decision, applyAll) =>
                                        controller.resolveSftpConflict(
                                      prompt,
                                      decision,
                                      applyAll,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                ),
              ),
            ),
          ],
        );

        final radius = borderRadius;
        if (radius != null) {
          return ClipRRect(borderRadius: radius, child: stack);
        }
        return ClipRect(child: stack);
      },
    );
  }
}

class SftpConflictDialog extends StatefulWidget {
  const SftpConflictDialog({
    super.key,
    required this.prompt,
    required this.onResolve,
    this.queuedCount = 0,
  });

  final SftpConflictPromptModel prompt;
  final void Function(String decision, bool applyAll) onResolve;
  final int queuedCount;

  @override
  State<SftpConflictDialog> createState() => _SftpConflictDialogState();
}

class _SftpConflictDialogState extends State<SftpConflictDialog> {
  bool _applyAll = false;

  String _formatConflictTime(int? epochSec) {
    if (epochSec == null || epochSec <= 0) return '—';
    final dt = DateTime.fromMillisecondsSinceEpoch(epochSec * 1000).toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final p = widget.prompt;
    final hasMeta = p.sourceSize != null || p.targetSize != null;
    final dialogTheme = Theme.of(context).dialogTheme;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth.isFinite && constraints.maxWidth < 430;
        final stackedMeta = constraints.maxWidth.isFinite && constraints.maxWidth < 340;
        final cardPadding = compact
            ? const EdgeInsets.fromLTRB(14, 13, 14, 12)
            : const EdgeInsets.fromLTRB(20, 18, 20, 16);
        final btnPad = compact
            ? const EdgeInsets.symmetric(horizontal: 10, vertical: 7)
            : null;
        final btnMinSize = compact ? const Size(0, 32) : null;

        final sourceBox = _ConflictMetaBox(
          title: p.direction == 'upload' ? '本次上传 (本地)' : '本次下载 (远端)',
          sizeText: p.sourceSize != null ? formatBytes(p.sourceSize!) : '—',
          timeText: _formatConflictTime(p.sourceMtime),
          highlight: true,
        );
        final targetBox = _ConflictMetaBox(
          title: p.direction == 'upload' ? '已存在目标 (远端)' : '已存在目标 (本地)',
          sizeText: p.targetSize != null ? formatBytes(p.targetSize!) : '—',
          timeText: _formatConflictTime(p.targetMtime),
          highlight: false,
        );

        return Semantics(
          scopesRoute: true,
          explicitChildNodes: true,
          label: '目标文件已存在',
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Material(
              color: dialogTheme.backgroundColor ?? c.surface1,
              surfaceTintColor: Colors.transparent,
              elevation: dialogTheme.elevation ?? 16,
              shadowColor: dialogTheme.shadowColor ?? Colors.black87,
              shape: dialogTheme.shape ??
                  RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                    side: BorderSide(color: c.accentPrimaryRing),
                  ),
              child: Padding(
                padding: cardPadding,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(LucideIcons.fileWarning, size: compact ? 16 : 18, color: c.accentPrimary),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '目标文件已存在',
                            style: (dialogTheme.titleTextStyle ??
                                    Theme.of(context).textTheme.titleMedium)
                                ?.copyWith(
                              fontSize: compact ? 14.5 : 16,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        if (widget.queuedCount > 1)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: c.accentPrimarySoft,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: c.accentPrimaryRing),
                            ),
                            child: Text(
                              '+${widget.queuedCount - 1} 待处理',
                              style: TextStyle(color: c.accentPrimary, fontSize: 11),
                            ),
                          ),
                      ],
                    ),
                    SizedBox(height: compact ? 8 : 10),
                    Text(
                      '目标路径已存在同名文件，请对比属性后选择处理方式：',
                      style: TextStyle(
                        color: c.textSecondary,
                        fontSize: compact ? 12 : 12.5,
                      ),
                    ),
                    SizedBox(height: compact ? 8 : 10),
                    Container(
                      width: double.infinity,
                      padding: EdgeInsets.all(compact ? 8 : 10),
                      decoration: BoxDecoration(
                        color: c.appBg,
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(color: c.border),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            p.targetPath,
                            style: TextStyle(
                              color: c.textPrimary,
                              fontFamily: 'JetBrains Mono',
                              fontSize: compact ? 11.5 : 12,
                            ),
                          ),
                          if (hasMeta) ...[
                            const SizedBox(height: 8),
                            Divider(color: c.borderSubtle, height: 1),
                            const SizedBox(height: 8),
                            if (stackedMeta) ...[
                              SizedBox(width: double.infinity, child: sourceBox),
                              const SizedBox(height: 6),
                              SizedBox(width: double.infinity, child: targetBox),
                            ] else
                              Row(
                                children: [
                                  Expanded(child: sourceBox),
                                  const SizedBox(width: 8),
                                  Expanded(child: targetBox),
                                ],
                              ),
                          ],
                        ],
                      ),
                    ),
                    SizedBox(height: compact ? 6 : 10),
                    InkWell(
                      borderRadius: BorderRadius.circular(4),
                      onTap: () => setState(() => _applyAll = !_applyAll),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          children: [
                            Checkbox(
                              value: _applyAll,
                              visualDensity: compact
                                  ? VisualDensity.compact
                                  : VisualDensity.standard,
                              materialTapTargetSize: compact
                                  ? MaterialTapTargetSize.shrinkWrap
                                  : MaterialTapTargetSize.padded,
                              onChanged: (v) => setState(() => _applyAll = v ?? false),
                            ),
                            if (compact) const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                '对本次批量传输的后续冲突全部应用',
                                style: TextStyle(
                                  color: c.textSecondary,
                                  fontSize: compact ? 11.5 : 12,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    SizedBox(height: compact ? 10 : 14),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Wrap(
                        alignment: WrapAlignment.end,
                        spacing: compact ? 6 : 8,
                        runSpacing: compact ? 6 : 8,
                        children: [
                          TextButton(
                            style: btnPad != null
                                ? TextButton.styleFrom(
                                    padding: btnPad,
                                    minimumSize: btnMinSize,
                                  )
                                : null,
                            onPressed: () => widget.onResolve('skip', _applyAll),
                            child: const Text('跳过'),
                          ),
                          OutlinedButton(
                            style: btnPad != null
                                ? OutlinedButton.styleFrom(
                                    padding: btnPad,
                                    minimumSize: btnMinSize,
                                  )
                                : null,
                            onPressed: () => widget.onResolve('rename', _applyAll),
                            child: const Text('自动重命名'),
                          ),
                          if (p.canResume)
                            OutlinedButton.icon(
                              style: btnPad != null
                                  ? OutlinedButton.styleFrom(
                                      padding: btnPad,
                                      minimumSize: btnMinSize,
                                    )
                                  : null,
                              onPressed: () => widget.onResolve('resume', _applyAll),
                              icon: Icon(LucideIcons.play, size: 13, color: c.accentSecondary),
                              label: Text('断点续传', style: TextStyle(color: c.accentSecondary)),
                            ),
                          ElevatedButton(
                            style: btnPad != null
                                ? ElevatedButton.styleFrom(
                                    padding: btnPad,
                                    minimumSize: btnMinSize,
                                  )
                                : null,
                            onPressed: () => widget.onResolve('overwrite', _applyAll),
                            child: const Text('覆盖'),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ConflictMetaBox extends StatelessWidget {
  const _ConflictMetaBox({
    required this.title,
    required this.sizeText,
    required this.timeText,
    required this.highlight,
  });

  final String title;
  final String sizeText;
  final String timeText;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: highlight ? c.accentPrimarySoft : c.surface1,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: highlight ? c.accentPrimaryRing : c.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              color: highlight ? c.accentPrimary : c.textSecondary,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            sizeText,
            style: TextStyle(
              color: c.textPrimary,
              fontSize: 12,
              fontFamily: 'JetBrains Mono',
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            timeText,
            style: TextStyle(
              color: c.textMuted,
              fontSize: 10.5,
              fontFamily: 'JetBrains Mono',
            ),
          ),
        ],
      ),
    );
  }
}

class MultilinePasteDialog extends StatelessWidget {
  const MultilinePasteDialog({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final lines = text.split(RegExp(r'\r?\n')).length;
    return AlertDialog(
      title: const Text('确认多行粘贴'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '即将向终端粘贴包含 $lines 行的文本，换行符可能立即触发命令执行：',
              style: TextStyle(color: c.warning, fontSize: 12.5),
            ),
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              constraints: const BoxConstraints(maxHeight: 200),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: c.appBg,
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: c.border),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  text.length > 4000
                      ? '${text.substring(0, 4000)}\n... (已截断预览)'
                      : text,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontFamily: 'JetBrains Mono',
                    fontSize: 12,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('确认粘贴'),
        ),
      ],
    );
  }
}

class HostEditorDialog extends StatefulWidget {
  const HostEditorDialog({
    super.key,
    this.initial,
    required this.groups,
    this.sshKeys = const [],
    this.allHosts = const [],
    required this.encryptionAvailable,
    this.defaultKeepalive = 30,
    this.globalKeepaliveOverride = false,
    required this.onSave,
    this.onTestConnectivity,
    this.onCancelTestConnectivity,
  });

  final HostModel? initial;
  final List<HostGroupModel> groups;
  final List<SshKeyMetaModel> sshKeys;
  final List<HostModel> allHosts;
  final bool encryptionAvailable;
  final int defaultKeepalive;
  final bool globalKeepaliveOverride;
  final Future<void> Function(Map<String, dynamic> input) onSave;
  final Future<HostConnectivityTestResult> Function(Map<String, dynamic> input)?
      onTestConnectivity;
  final Future<void> Function(String probeId)? onCancelTestConnectivity;

  @override
  State<HostEditorDialog> createState() => _HostEditorDialogState();
}

enum _ProbeStatusKind { idle, testing, ok, warn, error }

class _ConnectivityProbeCardState {
  const _ConnectivityProbeCardState({
    required this.kind,
    required this.badge,
    required this.detail,
  });

  const _ConnectivityProbeCardState.idle(this.detail)
      : kind = _ProbeStatusKind.idle,
        badge = '待检测';

  const _ConnectivityProbeCardState.testing(this.detail)
      : kind = _ProbeStatusKind.testing,
        badge = '检测中';

  final _ProbeStatusKind kind;
  final String badge;
  final String detail;
}

class _HostEditorDialogState extends State<HostEditorDialog> {
  late final TextEditingController _name;
  late final TextEditingController _address;
  late final TextEditingController _port;
  late final TextEditingController _username;
  late final TextEditingController _keepalive;
  late final TextEditingController _group;
  late final TextEditingController _notes;
  final _password = TextEditingController();
  late final TextEditingController _proxyHost;
  late final TextEditingController _proxyPort;
  late final TextEditingController _proxyUser;
  final _proxyPass = TextEditingController();
  final _scrollCtrl = ScrollController();
  late final Listenable _previewListenable;

  late String _auth;
  String? _selectedKeyId;
  String? _jumpHostId;
  late String _proxyType;
  late bool _favorite;
  String? _selectedGroupId;
  bool _obscurePassword = true;
  bool _savePassword = true;
  bool _clearPassword = false;
  bool _saving = false;
  String? _error;

  bool _testingNode = false;
  bool _testingSftp = false;
  int _probeSeq = 0;
  String? _activeProbeId;
  _ConnectivityProbeCardState _nodeProbe =
      const _ConnectivityProbeCardState.idle('点击检测节点 TCP、SSH 握手与身份认证');
  _ConnectivityProbeCardState _sftpProbe =
      const _ConnectivityProbeCardState.idle('点击检测 SFTP 子系统与远端主目录访问');

  bool get _testingAny => _testingNode || _testingSftp;

  @override
  void initState() {
    super.initState();
    final h = widget.initial;
    _name = TextEditingController(text: h?.name ?? '');
    _address = TextEditingController(text: h?.address ?? '');
    _port = TextEditingController(text: '${h?.port ?? 22}');
    _username = TextEditingController(text: h?.username ?? 'root');
    _keepalive = TextEditingController(
      text: '${h?.keepalive ?? widget.defaultKeepalive.clamp(0, 3600)}',
    );
    _group = TextEditingController(text: h?.group ?? '');
    _selectedGroupId = h?.groupId;
    _notes = TextEditingController(text: h?.notes ?? '');
    _auth = h?.auth ?? 'password';
    _selectedKeyId = h?.privateKeyId;
    _jumpHostId = h?.jumpHostId;
    _proxyType = h?.proxyType ?? 'none';
    _proxyHost = TextEditingController(text: h?.proxyHost ?? '');
    _proxyPort = TextEditingController(
      text: (h?.proxyPort ?? 0) > 0 ? '${h!.proxyPort}' : '',
    );
    _proxyUser = TextEditingController(text: h?.proxyUsername ?? '');
    _favorite = h?.favorite ?? false;
    _savePassword = widget.encryptionAvailable;
    _previewListenable = Listenable.merge([_username, _address, _port]);
  }

  @override
  void dispose() {
    _cancelActiveProbe(updateUi: false);
    _name.dispose();
    _address.dispose();
    _port.dispose();
    _username.dispose();
    _keepalive.dispose();
    _group.dispose();
    _notes.dispose();
    _password.dispose();
    _proxyHost.dispose();
    _proxyPort.dispose();
    _proxyUser.dispose();
    _proxyPass.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _cancelActiveProbe({bool updateUi = true}) {
    final probeId = _activeProbeId;
    _activeProbeId = null;
    ++_probeSeq;
    if (probeId != null && widget.onCancelTestConnectivity != null) {
      unawaited(widget.onCancelTestConnectivity!(probeId).catchError((_) {}));
    }
    if (updateUi && mounted && _testingAny) {
      setState(() {
        if (_testingNode) {
          _nodeProbe = const _ConnectivityProbeCardState.idle('已取消节点连通性检测');
        }
        if (_testingSftp) {
          _sftpProbe = const _ConnectivityProbeCardState.idle('已取消 SFTP 连通性检测');
        }
        _testingNode = false;
        _testingSftp = false;
      });
    }
  }

  Future<void> _runConnectivityTest({
    required bool checkSftp,
    String? trustFingerprint,
  }) async {
    final tester = widget.onTestConnectivity;
    if (tester == null) return;

    final rawAddr = _address.text.trim();
    if (rawAddr.isEmpty) {
      setState(() => _error = '请输入主机地址（IP 或域名）');
      return;
    }
    final parsedAddr = parseHostPort(
      rawAddr,
      defaultPort: int.tryParse(_port.text.trim()) ?? 22,
    );
    final addr = parsedAddr.address;
    final port = parsedAddr.hadExplicitPort && (_port.text.trim().isEmpty || _port.text.trim() == '22')
        ? parsedAddr.port
        : int.tryParse(_port.text.trim());
    if (port == null || port < 1 || port > 65535) {
      setState(() => _error = '端口需为 1–65535 之间的整数');
      return;
    }

    _cancelActiveProbe(updateUi: false);
    final seq = ++_probeSeq;
    final probeId = 'host-probe-${DateTime.now().microsecondsSinceEpoch}-$seq';
    _activeProbeId = probeId;

    setState(() {
      _error = null;
      _testingNode = true;
      _testingSftp = checkSftp;
      _nodeProbe = const _ConnectivityProbeCardState.testing(
        '正在连接节点并验证 SSH 握手与身份凭据...',
      );
      if (checkSftp) {
        _sftpProbe = const _ConnectivityProbeCardState.testing(
          '等待 SSH 节点连通后初始化 SFTP 子系统...',
        );
      }
    });

    final payload = <String, dynamic>{
      'probeId': probeId,
      if (widget.initial != null) 'hostId': widget.initial!.id,
      'address': addr,
      'port': port,
      'username': _username.text.trim().isEmpty ? 'root' : _username.text.trim(),
      'auth': _auth,
      if (_auth == 'key' && _selectedKeyId != null && _selectedKeyId!.isNotEmpty)
        'privateKeyId': _selectedKeyId,
      if (_proxyType != 'none') ...{
        'proxyType': _proxyType,
        'proxyHost': normalizeSshHost(_proxyHost.text),
        'proxyPort': int.tryParse(_proxyPort.text.trim()) ?? 0,
        if (_proxyUser.text.trim().isNotEmpty) 'proxyUsername': _proxyUser.text.trim(),
        if (_proxyPass.text.isNotEmpty) 'proxyPassword': _proxyPass.text,
      },
      if (_password.text.isNotEmpty) 'password': _password.text,
      'clearPassword': _clearPassword,
      'checkSftp': checkSftp,
      'trustFingerprint': ?trustFingerprint,
    };

    try {
      final result = await tester(payload);
      if (!mounted || _probeSeq != seq) return;
      _activeProbeId = null;

      if (result.hostKeyStatus == 'untrusted' &&
          result.trustChallenge != null &&
          trustFingerprint == null) {
        setState(() {
          _testingNode = false;
          _testingSftp = false;
          _nodeProbe = _ConnectivityProbeCardState(
            kind: _ProbeStatusKind.warn,
            badge: result.nodeLatencyMs != null
                ? '待确认指纹 · ${result.nodeLatencyMs} ms'
                : '待确认指纹',
            detail: result.nodeMessage.isNotEmpty
                ? result.nodeMessage
                : '首次连接该主机，请确认服务器指纹后继续测试',
          );
          if (checkSftp) {
            _sftpProbe = const _ConnectivityProbeCardState(
              kind: _ProbeStatusKind.warn,
              badge: '等待指纹',
              detail: '确认服务器主机指纹后将自动继续检测 SFTP',
            );
          }
        });

        final accepted = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (dialogCtx) => HostTrustDialog(
            challenge: result.trustChallenge!,
            onDecision: (accept) => Navigator.of(dialogCtx).pop(accept),
          ),
        );
        if (!mounted || _probeSeq != seq) return;
        if (accepted == true) {
          await _runConnectivityTest(
            checkSftp: checkSftp,
            trustFingerprint: result.trustChallenge!.fingerprint,
          );
          return;
        }
        setState(() {
          _nodeProbe = _ConnectivityProbeCardState(
            kind: _ProbeStatusKind.warn,
            badge: result.nodeLatencyMs != null
                ? '端口可达 · ${result.nodeLatencyMs} ms'
                : '指纹未信任',
            detail: '节点 SSH 端口可达，但您拒绝了未知主机指纹，已中止后续认证。',
          );
          if (checkSftp) {
            _sftpProbe = const _ConnectivityProbeCardState(
              kind: _ProbeStatusKind.error,
              badge: '已跳过',
              detail: '主机指纹未信任，已跳过 SFTP 检测',
            );
          }
        });
        return;
      }

      setState(() {
        _testingNode = false;
        _testingSftp = false;
        final nodeLatency = result.nodeLatencyMs != null ? ' · ${result.nodeLatencyMs} ms' : '';
        if (result.nodeOk) {
          _nodeProbe = _ConnectivityProbeCardState(
            kind: _ProbeStatusKind.ok,
            badge: '已连通$nodeLatency',
            detail: result.nodeMessage.isNotEmpty ? result.nodeMessage : 'SSH 握手与身份认证通过',
          );
        } else if (result.hostKeyStatus == 'mismatch') {
          _nodeProbe = _ConnectivityProbeCardState(
            kind: _ProbeStatusKind.error,
            badge: '指纹不匹配',
            detail: result.nodeMessage.isNotEmpty
                ? result.nodeMessage
                : '服务器主机指纹与历史记录不一致，已中止连接',
          );
        } else if (result.tcpReachable) {
          _nodeProbe = _ConnectivityProbeCardState(
            kind: _ProbeStatusKind.error,
            badge: '端口可达 · 认证失败',
            detail: result.nodeMessage.isNotEmpty ? result.nodeMessage : '节点端口可达，但 SSH 身份认证未通过',
          );
        } else {
          _nodeProbe = _ConnectivityProbeCardState(
            kind: _ProbeStatusKind.error,
            badge: '连接失败',
            detail: result.nodeMessage.isNotEmpty ? result.nodeMessage : '无法连接到目标节点',
          );
        }

        if (checkSftp || result.sftpChecked) {
          final sftpLatency = result.sftpLatencyMs != null ? ' · ${result.sftpLatencyMs} ms' : '';
          if (result.sftpOk) {
            _sftpProbe = _ConnectivityProbeCardState(
              kind: _ProbeStatusKind.ok,
              badge: '可用$sftpLatency',
              detail: result.sftpMessage.isNotEmpty
                  ? result.sftpMessage
                  : (result.sftpHome != null
                      ? 'SFTP 子系统可用，主目录：${result.sftpHome}'
                      : 'SFTP 子系统可用'),
            );
          } else {
            _sftpProbe = _ConnectivityProbeCardState(
              kind: _ProbeStatusKind.error,
              badge: '不可用',
              detail: result.sftpMessage.isNotEmpty
                  ? result.sftpMessage
                  : 'SFTP 子系统连接失败',
            );
          }
        }
      });
    } catch (e) {
      if (!mounted || _probeSeq != seq) return;
      _activeProbeId = null;
      final msg = e.toString().replaceFirst('Exception: ', '').trim();
      setState(() {
        _testingNode = false;
        _testingSftp = false;
        _nodeProbe = _ConnectivityProbeCardState(
          kind: _ProbeStatusKind.error,
          badge: '检测失败',
          detail: msg.isNotEmpty ? msg : '连通性检测发生异常',
        );
        if (checkSftp) {
          _sftpProbe = _ConnectivityProbeCardState(
            kind: _ProbeStatusKind.error,
            badge: '检测失败',
            detail: msg.isNotEmpty ? msg : 'SFTP 连通性检测失败',
          );
        }
      });
    }
  }

  String _buildCommandPreview() {
    final user = _username.text.trim().isEmpty ? 'root' : _username.text.trim();
    final rawAddr = _address.text.trim();
    final parsed = rawAddr.isEmpty
        ? (address: 'host', port: int.tryParse(_port.text.trim()) ?? 22, hadExplicitPort: false)
        : parseHostPort(rawAddr, defaultPort: int.tryParse(_port.text.trim()) ?? 22);
    final addr = parsed.address.isEmpty ? 'host' : parsed.address;
    final port = parsed.hadExplicitPort && (_port.text.trim().isEmpty || _port.text.trim() == '22')
        ? parsed.port
        : (int.tryParse(_port.text.trim()) ?? 22);
    return port == 22 ? 'ssh $user@$addr' : 'ssh -p $port $user@$addr';
  }

  Future<void> _submit() async {
    final rawAddr = _address.text.trim();
    if (rawAddr.isEmpty) {
      setState(() => _error = '请输入主机地址（IP 或域名）');
      return;
    }
    final parsedAddr = parseHostPort(
      rawAddr,
      defaultPort: int.tryParse(_port.text.trim()) ?? 22,
    );
    final addr = parsedAddr.address;
    final port = parsedAddr.hadExplicitPort && (_port.text.trim().isEmpty || _port.text.trim() == '22')
        ? parsedAddr.port
        : int.tryParse(_port.text.trim());
    if (port == null || port < 1 || port > 65535) {
      setState(() => _error = '端口需为 1–65535 之间的整数');
      return;
    }
    final rawKeepalive = _keepalive.text.trim();
    final keepalive = rawKeepalive.isEmpty
        ? widget.defaultKeepalive.clamp(0, 3600)
        : int.tryParse(rawKeepalive);
    if (keepalive == null || keepalive < 0 || keepalive > 3600) {
      setState(() => _error = '保活心跳间隔需为 0–3600 之间的整数（0 表示关闭）');
      return;
    }
    _cancelActiveProbe(updateUi: false);
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final trimmedGroup = _group.text.trim();
      String? resolvedGroupId;
      if (trimmedGroup.isNotEmpty) {
        for (final g in widget.groups) {
          if (g.id == _selectedGroupId && g.name.trim() == trimmedGroup) {
            resolvedGroupId = g.id;
            break;
          }
        }
        if (resolvedGroupId == null) {
          for (final g in widget.groups) {
            if (g.name.trim() == trimmedGroup) {
              resolvedGroupId = g.id;
              break;
            }
          }
        }
      }
      await widget.onSave({
        if (widget.initial != null) 'id': widget.initial!.id,
        'name': _name.text.trim(),
        'address': addr,
        'port': port,
        'username': _username.text.trim().isEmpty ? 'root' : _username.text.trim(),
        'auth': _auth,
        if (_auth == 'key' && _selectedKeyId != null && _selectedKeyId!.isNotEmpty)
          'privateKeyId': _selectedKeyId,
        if (_jumpHostId != null && _jumpHostId!.isNotEmpty)
          'jumpHostId': _jumpHostId,
        'proxyType': _proxyType,
        'proxyHost': _proxyType == 'none' ? '' : normalizeSshHost(_proxyHost.text),
        'proxyPort': _proxyType == 'none'
            ? 0
            : (int.tryParse(_proxyPort.text.trim()) ?? 0),
        'proxyUsername': _proxyType == 'none' ? '' : _proxyUser.text.trim(),
        if (_proxyType != 'none' && _proxyPass.text.isNotEmpty)
          'proxyPassword': _proxyPass.text,
        'saveProxyPassword':
            _proxyType != 'none' && _proxyPass.text.isNotEmpty && widget.encryptionAvailable,
        'clearProxyPassword': _proxyType == 'none',
        'keepalive': keepalive,
        'groupId': ?resolvedGroupId,
        'group': trimmedGroup,
        'notes': _notes.text,
        'favorite': _favorite,
        if (_password.text.isNotEmpty) 'password': _password.text,
        'savePassword': _savePassword && _password.text.isNotEmpty,
        'clearPassword': _clearPassword,
      });
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final media = MediaQuery.sizeOf(context);
    final isEdit = widget.initial != null;
    final isNarrowScreen = media.width < 720;
    final seenGroupNames = <String>{};
    final groupSuggestions = <HostGroupModel>[];
    for (final g in widget.groups) {
      final trimmed = g.name.trim();
      if (trimmed.isNotEmpty && seenGroupNames.add(trimmed)) {
        groupSuggestions.add(g);
      }
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.enter, control: true): () {
          if (!_saving) _submit();
        },
        const SingleActivator(LogicalKeyboardKey.enter, meta: true): () {
          if (!_saving) _submit();
        },
      },
      child: Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: EdgeInsets.symmetric(
          horizontal: isNarrowScreen ? 12 : 24,
          vertical: isNarrowScreen ? 14 : 20,
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: 300,
            maxWidth: 680,
            maxHeight: 780,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final dialogWidth = math.min(680.0, constraints.maxWidth);
              final compact = dialogWidth < 520;
              final bodyPadH = compact ? 16.0 : 22.0;

              return SizedBox(
                key: const ValueKey('host-editor-dialog-surface'),
                width: dialogWidth,
                child: Container(
                  decoration: BoxDecoration(
                    color: c.surface1,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: c.accentPrimaryRing),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0xB8000000),
                        blurRadius: 32,
                        spreadRadius: 2,
                        offset: Offset(0, 14),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(9.5),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Header bar with icon badge, live SSH preview, and auth badge
                        Container(
                          padding: EdgeInsets.fromLTRB(bodyPadH, 13, bodyPadH - 6, 13),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              c.surface2,
                              c.surface1,
                            ],
                          ),
                          border: Border(bottom: BorderSide(color: c.border)),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Container(
                              width: 38,
                              height: 38,
                              decoration: BoxDecoration(
                                color: c.accentPrimarySoft,
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: c.accentPrimaryRing),
                              ),
                              child: Icon(
                                isEdit ? LucideIcons.serverCog : LucideIcons.terminal,
                                size: 18,
                                color: c.accentPrimary,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    isEdit ? '编辑 SSH 主机' : '新建 SSH 主机',
                                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                          fontSize: 15.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                  ),
                                  const SizedBox(height: 3),
                                  ListenableBuilder(
                                    listenable: _previewListenable,
                                    builder: (_, _) => Row(
                                      children: [
                                        Container(
                                          width: 6,
                                          height: 6,
                                          decoration: BoxDecoration(
                                            color: _address.text.trim().isNotEmpty
                                                ? c.accentSecondary
                                                : c.textMuted,
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Flexible(
                                          child: Text(
                                            _buildCommandPreview(),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: c.textMuted,
                                              fontSize: 11.5,
                                              fontFamily: 'JetBrains Mono',
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            if (!compact)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                                decoration: BoxDecoration(
                                  color: _auth == 'agent'
                                      ? c.accentSecondarySoft
                                      : c.accentPrimarySoft,
                                  borderRadius: BorderRadius.circular(5),
                                  border: Border.all(
                                    color: _auth == 'agent'
                                        ? c.accentSecondary.withValues(alpha: 0.4)
                                        : c.accentPrimaryRing,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      _auth == 'agent'
                                          ? LucideIcons.fingerprintPattern
                                          : LucideIcons.keyRound,
                                      size: 12,
                                      color: _auth == 'agent'
                                          ? c.accentSecondary
                                          : c.accentPrimary,
                                    ),
                                    const SizedBox(width: 5),
                                    Text(
                                      _auth == 'agent'
                                          ? 'Agent 认证'
                                          : (_auth == 'key' ? '私钥库认证' : '密码认证'),
                                      style: TextStyle(
                                        color: _auth == 'agent'
                                            ? c.accentSecondary
                                            : c.accentPrimaryHover,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            const SizedBox(width: 6),
                            OrbitIconAction(
                              icon: LucideIcons.x,
                              tooltip: '关闭',
                              danger: true,
                              onTap: () {
                                if (!_saving) Navigator.of(context).pop(false);
                              },
                            ),
                          ],
                        ),
                      ),

                      // Scrollable sectioned form body
                      Flexible(
                        child: Scrollbar(
                          controller: _scrollCtrl,
                          thumbVisibility: true,
                          child: SingleChildScrollView(
                            controller: _scrollCtrl,
                            padding: EdgeInsets.fromLTRB(bodyPadH, 13, bodyPadH, 14),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                // Section 1: Connection Details
                                _DialogSection(
                                  icon: LucideIcons.network,
                                  title: '连接配置',
                                  subtitle: '主机地址、端口与登录身份',
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      if (compact) ...[
                                        _FieldLabel(
                                          '显示名称',
                                          _name,
                                          hint: '例如：生产主库 prod-db（留空自动命名）',
                                          prefixIcon: LucideIcons.tag,
                                        ),
                                        const SizedBox(height: 12),
                                        _FieldLabel(
                                          '分组',
                                          _group,
                                          hint: '例如：Production',
                                          prefixIcon: LucideIcons.folder,
                                        ),
                                      ] else
                                        Row(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Expanded(
                                              flex: 3,
                                              child: _FieldLabel(
                                                '显示名称',
                                                _name,
                                                hint: '例如：生产主库 prod-db（留空自动命名）',
                                                prefixIcon: LucideIcons.tag,
                                              ),
                                            ),
                                            const SizedBox(width: 12),
                                            Expanded(
                                              flex: 2,
                                              child: _FieldLabel(
                                                '分组',
                                                _group,
                                                hint: '例如：Production',
                                                prefixIcon: LucideIcons.folder,
                                              ),
                                            ),
                                          ],
                                        ),
                                      if (groupSuggestions.isNotEmpty) ...[
                                        const SizedBox(height: 8),
                                        ListenableBuilder(
                                          listenable: _group,
                                          builder: (_, _) {
                                            final cur = _group.text.trim();
                                            return Wrap(
                                              spacing: 6,
                                              runSpacing: 6,
                                              children: [
                                                for (final g in groupSuggestions.take(8))
                                                  _QuickPickChip(
                                                    label: g.name.trim(),
                                                    selected: cur == g.name.trim(),
                                                    onTap: () {
                                                      _selectedGroupId = g.id;
                                                      _group.text = g.name.trim();
                                                    },
                                                  ),
                                              ],
                                            );
                                          },
                                        ),
                                      ],
                                      const SizedBox(height: 12),
                                      if (compact) ...[
                                        Row(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Expanded(
                                              flex: 3,
                                              child: _FieldLabel(
                                                '主机地址 (IP / 域名)',
                                                _address,
                                                required: true,
                                                mono: true,
                                                hint: '10.0.1.12 / 2001:db8::1',
                                                prefixIcon: LucideIcons.globe,
                                                autofocus: !isEdit,
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: _FieldLabel(
                                                '端口',
                                                _port,
                                                mono: true,
                                                hint: '22',
                                                keyboardType: TextInputType.number,
                                                inputFormatters: [
                                                  FilteringTextInputFormatter.digitsOnly,
                                                ],
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 12),
                                        _FieldLabel(
                                          '用户名',
                                          _username,
                                          mono: true,
                                          hint: 'root',
                                          prefixIcon: LucideIcons.user,
                                        ),
                                      ] else
                                        Row(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Expanded(
                                              flex: 6,
                                              child: _FieldLabel(
                                                '主机地址 (IP / 域名)',
                                                _address,
                                                required: true,
                                                mono: true,
                                                hint: '10.0.1.12 / 2001:db8::1 / server.example.com',
                                                prefixIcon: LucideIcons.globe,
                                                autofocus: !isEdit,
                                              ),
                                            ),
                                            const SizedBox(width: 12),
                                            Expanded(
                                              flex: 2,
                                              child: _FieldLabel(
                                                '端口',
                                                _port,
                                                mono: true,
                                                hint: '22',
                                                keyboardType: TextInputType.number,
                                                inputFormatters: [
                                                  FilteringTextInputFormatter.digitsOnly,
                                                ],
                                              ),
                                            ),
                                            const SizedBox(width: 12),
                                            Expanded(
                                              flex: 4,
                                              child: _FieldLabel(
                                                '用户名',
                                                _username,
                                                mono: true,
                                                hint: 'root',
                                                prefixIcon: LucideIcons.user,
                                              ),
                                            ),
                                          ],
                                        ),
                                    ],
                                  ),
                                ),

                                const SizedBox(height: 14),

                                // Section 2: Authentication
                                _DialogSection(
                                  icon: LucideIcons.shieldCheck,
                                  title: '身份认证',
                                  subtitle: '选择登录凭据与密钥托管方式',
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: [
                                      if (compact) ...[
                                        _AuthModeCard(
                                          icon: LucideIcons.keyRound,
                                          title: '密码认证',
                                          subtitle: '支持凭据库加密保存或临时输入',
                                          selected: _auth == 'password',
                                          onTap: () => setState(() => _auth = 'password'),
                                        ),
                                        const SizedBox(height: 8),
                                        _AuthModeCard(
                                          icon: LucideIcons.fileKey2,
                                          title: '私钥库',
                                          subtitle: '使用本地加密保管的 SSH 私钥',
                                          selected: _auth == 'key',
                                          onTap: () => setState(() => _auth = 'key'),
                                        ),
                                        const SizedBox(height: 8),
                                        _AuthModeCard(
                                          icon: LucideIcons.fingerprintPattern,
                                          title: 'OpenSSH Agent',
                                          subtitle: '通过本机 ssh-agent 公私钥登录',
                                          selected: _auth == 'agent',
                                          onTap: () => setState(() => _auth = 'agent'),
                                        ),
                                      ] else
                                        Row(
                                          children: [
                                            Expanded(
                                              child: _AuthModeCard(
                                                icon: LucideIcons.keyRound,
                                                title: '密码认证',
                                                subtitle: '加密保存或临时输入',
                                                selected: _auth == 'password',
                                                onTap: () => setState(() => _auth = 'password'),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              child: _AuthModeCard(
                                                icon: LucideIcons.fileKey2,
                                                title: '私钥库',
                                                subtitle: '本地加密私钥直连',
                                                selected: _auth == 'key',
                                                onTap: () => setState(() => _auth = 'key'),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              child: _AuthModeCard(
                                                icon: LucideIcons.fingerprintPattern,
                                                title: 'OpenSSH Agent',
                                                subtitle: '系统 ssh-agent 签名',
                                                selected: _auth == 'agent',
                                                onTap: () => setState(() => _auth = 'agent'),
                                              ),
                                            ),
                                          ],
                                        ),
                                      AnimatedSize(
                                        duration: OrbitMotion.durationOf(
                                          context,
                                          OrbitMotion.normal,
                                        ),
                                        curve: OrbitMotion.out,
                                        alignment: Alignment.topCenter,
                                        child: _auth == 'password'
                                            ? Column(
                                                crossAxisAlignment: CrossAxisAlignment.start,
                                                children: [
                                                  const SizedBox(height: 12),
                                                  _FieldLabel(
                                                    widget.initial?.hasPassword == true
                                                        ? '更新密码（留空保持已保存密码）'
                                                        : '登录密码（可选）',
                                                    _password,
                                                    obscure: _obscurePassword,
                                                    hint: '可留空，在建立连接时临时输入',
                                                    prefixIcon: LucideIcons.lock,
                                                    suffixIcon: IconButton(
                                                      tooltip: _obscurePassword
                                                          ? '显示密码'
                                                          : '隐藏密码',
                                                      icon: Icon(
                                                        _obscurePassword
                                                            ? LucideIcons.eye
                                                            : LucideIcons.eyeOff,
                                                        size: 15,
                                                      ),
                                                      onPressed: () => setState(
                                                        () => _obscurePassword =
                                                            !_obscurePassword,
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(height: 8),
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                      vertical: 6,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color: c.surface1.withValues(alpha: 0.72),
                                                      borderRadius: BorderRadius.circular(6),
                                                      border: Border.all(color: c.borderSubtle),
                                                    ),
                                                    child: Column(
                                                      children: [
                                                        Row(
                                                          children: [
                                                            Checkbox(
                                                              value: _savePassword &&
                                                                  widget.encryptionAvailable,
                                                              onChanged: widget
                                                                      .encryptionAvailable
                                                                  ? (v) => setState(() {
                                                                        _savePassword = v ?? false;
                                                                        if (_savePassword) {
                                                                          _clearPassword = false;
                                                                        }
                                                                      })
                                                                  : null,
                                                            ),
                                                            const SizedBox(width: 4),
                                                            Expanded(
                                                              child: Text(
                                                                widget.encryptionAvailable
                                                                    ? '使用系统安全凭据库加密保存密码'
                                                                    : '系统凭据加密不可用，密码将不会被本地保存',
                                                                style: TextStyle(
                                                                  color: widget.encryptionAvailable
                                                                      ? c.textSecondary
                                                                      : c.textMuted,
                                                                  fontSize: 12,
                                                                ),
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                        if (widget.initial?.hasPassword == true)
                                                          Padding(
                                                            padding: const EdgeInsets.only(top: 2),
                                                            child: Row(
                                                              children: [
                                                                Checkbox(
                                                                  value: _clearPassword,
                                                                  onChanged: (v) => setState(() {
                                                                    _clearPassword = v ?? false;
                                                                    if (_clearPassword) {
                                                                      _password.clear();
                                                                    }
                                                                  }),
                                                                ),
                                                                const SizedBox(width: 4),
                                                                Expanded(
                                                                  child: Text(
                                                                    '清除已保存的密码',
                                                                    style: TextStyle(
                                                                      color: c.error,
                                                                      fontSize: 12,
                                                                    ),
                                                                  ),
                                                                ),
                                                              ],
                                                            ),
                                                          ),
                                                      ],
                                                    ),
                                                  ),
                                                ],
                                              )
                                            : _auth == 'key'
                                                ? Padding(
                                                    padding: const EdgeInsets.only(top: 12),
                                                    child: widget.sshKeys.isEmpty
                                                        ? Container(
                                                            padding: const EdgeInsets.symmetric(
                                                              horizontal: 12,
                                                              vertical: 10,
                                                            ),
                                                            decoration: BoxDecoration(
                                                              color: c.warning.withValues(alpha: 0.12),
                                                              borderRadius: BorderRadius.circular(6),
                                                              border: Border.all(
                                                                color: c.warning.withValues(alpha: 0.35),
                                                              ),
                                                            ),
                                                            child: Text(
                                                              '私钥库为空，请先前往左侧「密钥与分组」页面导入或生成 Ed25519 私钥。',
                                                              style: TextStyle(
                                                                color: c.textSecondary,
                                                                fontSize: 12,
                                                              ),
                                                            ),
                                                          )
                                                        : Column(
                                                            crossAxisAlignment: CrossAxisAlignment.start,
                                                            children: [
                                                              Text(
                                                                '选择关联私钥',
                                                                style: TextStyle(
                                                                  color: c.textSecondary,
                                                                  fontSize: 12,
                                                                ),
                                                              ),
                                                              const SizedBox(height: 6),
                                                              OrbitDropdown<String?>(
                                                                isExpanded: true,
                                                                value: widget.sshKeys.any((k) => k.id == _selectedKeyId)
                                                                    ? _selectedKeyId
                                                                    : null,
                                                                items: [
                                                                  const DropdownMenuItem<String?>(
                                                                    value: null,
                                                                    child: Text('请选择私钥...'),
                                                                  ),
                                                                  for (final k in widget.sshKeys)
                                                                    DropdownMenuItem<String?>(
                                                                      value: k.id,
                                                                      child: Text(
                                                                        '${k.name} (${k.shortAlgo})',
                                                                        overflow: TextOverflow.ellipsis,
                                                                      ),
                                                                    ),
                                                                ],
                                                                onChanged: (v) =>
                                                                    setState(() => _selectedKeyId = v),
                                                              ),
                                                            ],
                                                          ),
                                                  )
                                                : Padding(
                                                padding: const EdgeInsets.only(top: 12),
                                                child: Container(
                                                  padding: const EdgeInsets.symmetric(
                                                    horizontal: 12,
                                                    vertical: 10,
                                                  ),
                                                  decoration: BoxDecoration(
                                                    color: c.accentSecondarySoft,
                                                    borderRadius: BorderRadius.circular(6),
                                                    border: Border.all(
                                                      color: c.accentSecondary.withValues(
                                                        alpha: 0.35,
                                                      ),
                                                    ),
                                                  ),
                                                  child: Row(
                                                    children: [
                                                      Icon(
                                                        LucideIcons.info,
                                                        size: 15,
                                                        color: c.accentSecondary,
                                                      ),
                                                      const SizedBox(width: 9),
                                                      Expanded(
                                                        child: Text(
                                                          '连接时将自动请求系统运行中的 OpenSSH Agent 代理完成免密密钥签名。',
                                                          style: TextStyle(
                                                            color: c.textSecondary,
                                                            fontSize: 12,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                      ),
                                    ],
                                  ),
                                ),

                                if (widget.onTestConnectivity != null) ...[
                                  const SizedBox(height: 14),
                                  _buildConnectivitySection(c, compact: compact),
                                ],

                                const SizedBox(height: 14),

                                // Section 2.5: ProxyJump & Proxy
                                _DialogSection(
                                  icon: LucideIcons.route,
                                  title: '跳板机与代理',
                                  subtitle: 'ProxyJump 中转或 SOCKS5 / HTTP 代理',
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '跳板机 (ProxyJump)',
                                        style: TextStyle(color: c.textSecondary, fontSize: 12),
                                      ),
                                      const SizedBox(height: 6),
                                      OrbitDropdown<String?>(
                                        isExpanded: true,
                                        value: widget.allHosts.any(
                                          (h) => h.id == _jumpHostId && h.id != widget.initial?.id,
                                        )
                                            ? _jumpHostId
                                            : null,
                                        items: [
                                          const DropdownMenuItem<String?>(
                                            value: null,
                                            child: Text('直连（不使用跳板机）'),
                                          ),
                                          for (final h in widget.allHosts)
                                            if (h.id != widget.initial?.id)
                                              DropdownMenuItem<String?>(
                                                value: h.id,
                                                child: Text(
                                                  '${h.name} (${formatUserHostPort(h.username, h.address, h.port)})',
                                                  overflow: TextOverflow.ellipsis,
                                                ),
                                              ),
                                        ],
                                        onChanged: (v) => setState(() => _jumpHostId = v),
                                      ),
                                      const SizedBox(height: 12),
                                      Text(
                                        '前置代理（未设置跳板机时生效）',
                                        style: TextStyle(color: c.textSecondary, fontSize: 12),
                                      ),
                                      const SizedBox(height: 6),
                                      OrbitDropdown<String>(
                                        isExpanded: true,
                                        value: _proxyType,
                                        items: const [
                                          DropdownMenuItem(value: 'none', child: Text('无代理')),
                                          DropdownMenuItem(value: 'socks5', child: Text('SOCKS5 代理')),
                                          DropdownMenuItem(value: 'http', child: Text('HTTP CONNECT 代理')),
                                        ],
                                        onChanged: (v) {
                                          if (v != null) setState(() => _proxyType = v);
                                        },
                                      ),
                                      if (_proxyType != 'none') ...[
                                        const SizedBox(height: 10),
                                        Row(
                                          children: [
                                            Expanded(
                                              flex: 3,
                                              child: _FieldLabel(
                                                '代理地址',
                                                _proxyHost,
                                                mono: true,
                                                hint: '127.0.0.1',
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: _FieldLabel(
                                                '代理端口',
                                                _proxyPort,
                                                mono: true,
                                                hint: _proxyType == 'socks5' ? '1080' : '8080',
                                                keyboardType: TextInputType.number,
                                                inputFormatters: [
                                                  FilteringTextInputFormatter.digitsOnly,
                                                ],
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 8),
                                        Row(
                                          children: [
                                            Expanded(
                                              child: _FieldLabel(
                                                '代理用户名（可选）',
                                                _proxyUser,
                                                mono: true,
                                              ),
                                            ),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: _FieldLabel(
                                                widget.initial?.hasProxyPassword == true
                                                    ? '更新代理密码（留空保持）'
                                                    : '代理密码（可选）',
                                                _proxyPass,
                                                obscure: true,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ],
                                  ),
                                ),

                                const SizedBox(height: 14),

                                // Section 3: Advanced & Notes
                                _DialogSection(
                                  icon: LucideIcons.slidersHorizontal,
                                  title: '会话选项与备注',
                                  subtitle: '保活心跳间隔与运维备注信息',
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      if (compact) ...[
                                        _buildKeepaliveField(c),
                                        const SizedBox(height: 12),
                                        _buildFavoriteToggleCard(c),
                                      ] else
                                        Row(
                                          crossAxisAlignment: CrossAxisAlignment.end,
                                          children: [
                                            Expanded(
                                              flex: 3,
                                              child: _buildKeepaliveField(c),
                                            ),
                                            const SizedBox(width: 12),
                                            Expanded(
                                              flex: 2,
                                              child: _buildFavoriteToggleCard(c),
                                            ),
                                          ],
                                        ),
                                      const SizedBox(height: 12),
                                      _FieldLabel(
                                        '备注',
                                        _notes,
                                        maxLines: 3,
                                        minLines: 2,
                                        hint: '用途、跳板机链路、所属环境或维护窗口说明...',
                                      ),
                                    ],
                                  ),
                                ),

                                if (_error != null) ...[
                                  const SizedBox(height: 12),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 9,
                                    ),
                                    decoration: BoxDecoration(
                                      color: c.sealSoft,
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(
                                        color: c.seal.withValues(alpha: 0.65),
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(
                                          LucideIcons.circleAlert,
                                          size: 15,
                                          color: c.error,
                                        ),
                                        const SizedBox(width: 8),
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
                      ),

                      // Footer bar
                      Container(
                        padding: EdgeInsets.symmetric(horizontal: bodyPadH, vertical: 11),
                        decoration: BoxDecoration(
                          color: c.surfaceChrome,
                          border: Border(top: BorderSide(color: c.border)),
                        ),
                        child: Row(
                          children: [
                            if (!compact)
                              Expanded(
                                child: Row(
                                  children: [
                                    Icon(
                                      LucideIcons.sparkles,
                                      size: 13,
                                      color: c.textMuted,
                                    ),
                                    const SizedBox(width: 6),
                                    Flexible(
                                      child: Text(
                                        isEdit
                                            ? '修改后将立即同步至主机列表'
                                            : '留空显示名称时将自动使用 用户名@主机',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(color: c.textMuted, fontSize: 11.5),
                                      ),
                                    ),
                                  ],
                                ),
                              )
                            else
                              const Spacer(),
                            const SizedBox(width: 10),
                            OutlinedButton(
                              onPressed: _saving ? null : () => Navigator.of(context).pop(false),
                              child: const Text('取消'),
                            ),
                            const SizedBox(width: 10),
                            ElevatedButton.icon(
                              onPressed: _saving ? null : _submit,
                              icon: _saving
                                  ? OrbitMini3dIndicator(
                                      size: 14,
                                      color: c.textOnAccent,
                                      coreColor: c.textOnAccent,
                                    )
                                  : const Icon(LucideIcons.check, size: 15),
                              label: Text(_saving ? '保存中...' : '保存主机'),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildConnectivitySection(OrbitColorTokens c, {required bool compact}) {
    final nodeCard = _ConnectivityStatusCard(
      key: const ValueKey('host-node-probe-card'),
      icon: LucideIcons.server,
      title: '节点连通性',
      state: _nodeProbe,
    );
    final sftpCard = _ConnectivityStatusCard(
      key: const ValueKey('host-sftp-probe-card'),
      icon: LucideIcons.folderSync,
      title: 'SFTP 连通性',
      state: _sftpProbe,
    );

    return _DialogSection(
      icon: LucideIcons.radar,
      title: '连通性检测',
      subtitle: '验证节点 SSH 握手、身份认证以及 SFTP 子系统可用性',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('host-test-node-btn'),
                onPressed: _saving
                    ? null
                    : () => unawaited(_runConnectivityTest(checkSftp: false)),
                icon: _testingNode && !_testingSftp
                    ? const OrbitMini3dIndicator(size: 13)
                    : const Icon(LucideIcons.activity, size: 14),
                label: Text(_testingNode && !_testingSftp ? '检测节点中...' : '测试节点连通性'),
              ),
              OutlinedButton.icon(
                key: const ValueKey('host-test-sftp-btn'),
                onPressed: _saving
                    ? null
                    : () => unawaited(_runConnectivityTest(checkSftp: true)),
                icon: _testingSftp
                    ? const OrbitMini3dIndicator(size: 13, authenticating: true)
                    : const Icon(LucideIcons.folderSync, size: 14),
                label: Text(_testingSftp ? '检测 SFTP 中...' : '测试 SFTP 连通性'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: c.accentSecondary,
                  side: BorderSide(color: c.accentSecondary.withValues(alpha: 0.5)),
                ),
              ),
              if (_testingAny)
                TextButton.icon(
                  key: const ValueKey('host-test-cancel-btn'),
                  onPressed: () => _cancelActiveProbe(updateUi: true),
                  icon: Icon(LucideIcons.x, size: 13, color: c.textMuted),
                  label: Text(
                    '取消检测',
                    style: TextStyle(color: c.textMuted, fontSize: 12),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (compact) ...[
            nodeCard,
            const SizedBox(height: 8),
            sftpCard,
          ] else
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: nodeCard),
                  const SizedBox(width: 10),
                  Expanded(child: sftpCard),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildKeepaliveField(OrbitColorTokens c) {
    final defaultSec = widget.defaultKeepalive.clamp(0, 3600);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            Text(
              '保活心跳间隔 (0–3600 秒，0=关闭)',
              style: TextStyle(color: c.textSecondary, fontSize: 12),
            ),
            ListenableBuilder(
              listenable: _keepalive,
              builder: (_, _) {
                final cur = _keepalive.text.trim();
                return Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    for (final sec in const ['0', '15', '30', '60', '120'])
                      _QuickPickChip(
                        label: sec == '0' ? '关闭' : '${sec}s',
                        selected: cur == sec,
                        onTap: () => _keepalive.text = sec,
                      ),
                  ],
                );
              },
            ),
          ],
        ),
        const SizedBox(height: 6),
        OrbitFocusRing(
          child: TextField(
            key: const ValueKey('host-editor-keepalive-input'),
            controller: _keepalive,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            style: TextStyle(
              color: c.textPrimary,
              fontSize: 13,
              fontFamily: 'JetBrains Mono',
            ),
            decoration: InputDecoration(
              hintText: '$defaultSec',
              prefixIcon: const Icon(LucideIcons.activity, size: 14),
              prefixIconConstraints: const BoxConstraints(minWidth: 34, minHeight: 34),
              suffixText: '秒',
              suffixStyle: TextStyle(color: c.textMuted, fontSize: 12),
            ),
          ),
        ),
        ListenableBuilder(
          listenable: _keepalive,
          builder: (_, _) {
            final parsed = int.tryParse(_keepalive.text.trim());
            final hint = parsed != null && parsed >= 60 && parsed <= 3600
                ? (parsed % 60 == 0
                    ? '约 ${parsed ~/ 60} 分钟发送一次心跳'
                    : '约 ${parsed ~/ 60} 分 ${parsed % 60} 秒发送一次心跳')
                : null;
            if (hint == null && !widget.globalKeepaliveOverride) {
              return const SizedBox.shrink();
            }
            return Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Text(
                widget.globalKeepaliveOverride
                    ? '当前设置已开启全局保活覆盖（${defaultSec == 0 ? "关闭" : "${defaultSec}s"}），关闭覆盖后将使用此处间隔'
                    : hint!,
                style: TextStyle(
                  color: widget.globalKeepaliveOverride ? c.warning : c.textMuted,
                  fontSize: 11,
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildFavoriteToggleCard(OrbitColorTokens c) {
    return OrbitPressable(
      onTap: () => setState(() => _favorite = !_favorite),
      builder: (_, hovered, _) => AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        height: 40,
        padding: const EdgeInsets.symmetric(horizontal: 11),
        decoration: BoxDecoration(
          color: _favorite
              ? c.accentPrimarySoft
              : hovered
                  ? c.surface2
                  : c.appBg,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(
            color: _favorite
                ? c.accentPrimaryRing
                : hovered
                    ? c.accentPrimary.withValues(alpha: 0.4)
                    : c.borderControl,
          ),
        ),
        child: Row(
          children: [
            Icon(
              LucideIcons.star,
              size: 14.5,
              color: _favorite ? c.accentPrimary : c.textMuted,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '收藏置顶',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: _favorite ? c.accentPrimaryHover : c.textSecondary,
                  fontSize: 12.5,
                  fontWeight: _favorite ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            SizedBox(
              height: 22,
              child: Switch(
                value: _favorite,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                onChanged: (v) => setState(() => _favorite = v),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DialogSection extends StatelessWidget {
  const _DialogSection({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 12),
      decoration: BoxDecoration(
        color: c.appBg.withValues(alpha: 0.46),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: c.accentPrimary),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.2,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: c.textMuted, fontSize: 11.5),
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          child,
        ],
      ),
    );
  }
}

class _AuthModeCard extends StatelessWidget {
  const _AuthModeCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      onTap: onTap,
      builder: (_, hovered, _) => AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: selected
              ? c.accentPrimarySoft
              : hovered
                  ? c.surface2
                  : c.surface1.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: selected
                ? c.accentPrimaryRing
                : hovered
                    ? c.borderControl
                    : c.borderSubtle,
            width: selected ? 1.2 : 1.0,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                color: selected ? c.accentPrimary.withValues(alpha: 0.18) : c.appBg,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: selected ? c.accentPrimaryRing : c.borderSubtle,
                ),
              ),
              child: Icon(
                icon,
                size: 14.5,
                color: selected ? c.accentPrimary : c.textMuted,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: selected ? c.accentPrimaryHover : c.textPrimary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.textMuted, fontSize: 11),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            Icon(
              selected ? LucideIcons.circleCheck : LucideIcons.circle,
              size: 15,
              color: selected ? c.accentPrimary : c.borderControl,
            ),
          ],
        ),
      ),
    );
  }
}

class _QuickPickChip extends StatelessWidget {
  const _QuickPickChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      onTap: onTap,
      pressScale: 0.94,
      builder: (_, hovered, _) => AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
        decoration: BoxDecoration(
          color: selected
              ? c.accentPrimarySoft
              : hovered
                  ? c.surface2
                  : c.surface1,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: selected
                ? c.accentPrimaryRing
                : hovered
                    ? c.borderControl
                    : c.borderSubtle,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? c.accentPrimaryHover : c.textMuted,
            fontSize: 11,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}

class ChmodDialog extends StatefulWidget {
  const ChmodDialog({super.key, required this.entry});

  final SftpEntryModel entry;

  @override
  State<ChmodDialog> createState() => _ChmodDialogState();
}

class _ChmodDialogState extends State<ChmodDialog> {
  late int _mode;
  late final TextEditingController _octalCtrl;
  String? _octalError;

  static const _presets = <(String label, int mode)>[
    ('0644 文件默认', 0x1A4), // 0644
    ('0755 可执行/目录', 0x1ED), // 0755
    ('0600 仅所有者', 0x180), // 0600
    ('0700 私有目录', 0x1C0), // 0700
  ];

  @override
  void initState() {
    super.initState();
    _mode = widget.entry.mode & 0xFFF; // 0o7777
    _octalCtrl = TextEditingController(text: _formatOctal(_mode));
  }

  @override
  void dispose() {
    _octalCtrl.dispose();
    super.dispose();
  }

  String _formatOctal(int m) => m.toRadixString(8).padLeft(4, '0');

  String _formatSymbolic(int m) {
    final buf = StringBuffer();
    for (final shift in const [6, 3, 0]) {
      final bits = (m >> shift) & 7;
      buf
        ..write((bits & 4) != 0 ? 'r' : '-')
        ..write((bits & 2) != 0 ? 'w' : '-')
        ..write((bits & 1) != 0 ? 'x' : '-');
    }
    return buf.toString();
  }

  void _setMode(int next) {
    setState(() {
      _mode = next & 0xFFF;
      _octalError = null;
      _octalCtrl.text = _formatOctal(_mode);
    });
  }

  void _toggleBit(int shift) => _setMode(_mode ^ (1 << shift));

  void _onOctalChanged(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      setState(() => _octalError = '请输入 3–4 位八进制权限值（如 0755）');
      return;
    }
    final parsed = int.tryParse(trimmed, radix: 8);
    if (parsed == null || parsed < 0 || parsed > 0xFFF) {
      setState(() => _octalError = '仅支持 0000 – 7777 范围内的八进制数字');
      return;
    }
    setState(() {
      _mode = parsed;
      _octalError = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final octalText = _formatOctal(_mode);
    final symText = _formatSymbolic(_mode);

    return OrbitDialogShell(
      icon: LucideIcons.shield,
      title: '修改远端权限',
      subtitle: widget.entry.path,
      subtitleMono: true,
      maxWidth: 468,
      footerHint: 'chmod $octalText',
      onClose: () => Navigator.of(context).pop(),
      headerBadge: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
        decoration: BoxDecoration(
          color: c.accentSecondarySoft,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: c.accentSecondary.withValues(alpha: 0.4)),
        ),
        child: Text(
          '$symText · $octalText',
          style: TextStyle(
            color: c.accentSecondary,
            fontSize: 11,
            fontFamily: 'JetBrains Mono',
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            decoration: BoxDecoration(
              color: c.appBg,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: c.borderSubtle),
            ),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    children: [
                      Expanded(
                        flex: 4,
                        child: Text(
                          '权限对象',
                          style: TextStyle(
                            color: c.textMuted,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      for (final col in const ['读 (4)', '写 (2)', '执行 (1)'])
                        Expanded(
                          flex: 2,
                          child: Center(
                            child: Text(
                              col,
                              style: TextStyle(
                                color: c.textMuted,
                                fontSize: 11,
                                fontFamily: 'JetBrains Mono',
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                Divider(height: 1, color: c.borderSubtle),
                const SizedBox(height: 6),
                _PermRow('所有者', 'Owner', _mode, 8, 7, 6, _toggleBit),
                const SizedBox(height: 6),
                _PermRow('用户组', 'Group', _mode, 5, 4, 3, _toggleBit),
                const SizedBox(height: 6),
                _PermRow('其他人', 'Other', _mode, 2, 1, 0, _toggleBit),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final preset in _presets)
                _QuickPickChip(
                  label: preset.$1,
                  selected: _mode == preset.$2,
                  onTap: () => _setMode(preset.$2),
                ),
            ],
          ),
          const SizedBox(height: 14),
          OrbitDialogField(
            label: '八进制权限值',
            controller: _octalCtrl,
            hint: '例如 0755 或 0644',
            prefixIcon: LucideIcons.hash,
            mono: true,
            allowClear: false,
            errorText: _octalError,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[0-7]')),
              LengthLimitingTextInputFormatter(4),
            ],
            onChanged: _onOctalChanged,
            onSubmitted: (_) {
              if (_octalError == null) Navigator.of(context).pop(_mode);
            },
          ),
        ],
      ),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        ElevatedButton.icon(
          onPressed: _octalError != null ? null : () => Navigator.of(context).pop(_mode),
          icon: const Icon(LucideIcons.check, size: 14),
          label: const Text('应用权限'),
        ),
      ],
    );
  }
}

class _PermRow extends StatelessWidget {
  const _PermRow(
    this.label,
    this.enLabel,
    this.mode,
    this.rBit,
    this.wBit,
    this.xBit,
    this.onToggle,
  );

  final String label;
  final String enLabel;
  final int mode;
  final int rBit;
  final int wBit;
  final int xBit;
  final ValueChanged<int> onToggle;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    Widget toggleCell(String code, int bit) {
      final active = (mode & (1 << bit)) != 0;
      return Expanded(
        flex: 2,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3),
          child: OrbitPressable(
            pressScale: 0.94,
            haptic: OrbitHaptic.selection,
            onTap: () => onToggle(bit),
            builder: (_, hovered, _) => AnimatedContainer(
              duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
              curve: OrbitMotion.out,
              height: 30,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: active
                    ? c.accentPrimarySoft
                    : (hovered ? c.surface2 : c.surface1),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(
                  color: active
                      ? c.accentPrimary
                      : (hovered ? c.accentPrimaryRing : c.borderControl),
                ),
              ),
              child: Text(
                code,
                style: TextStyle(
                  color: active ? c.accentPrimaryHover : c.textMuted,
                  fontSize: 12,
                  fontFamily: 'JetBrains Mono',
                  fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        Expanded(
          flex: 4,
          child: Row(
            children: [
              Text(
                label,
                style: TextStyle(
                  color: c.textPrimary,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(width: 5),
              Text(
                enLabel,
                style: TextStyle(
                  color: c.textMuted,
                  fontSize: 10.5,
                  fontFamily: 'JetBrains Mono',
                ),
              ),
            ],
          ),
        ),
        toggleCell('r', rBit),
        toggleCell('w', wBit),
        toggleCell('x', xBit),
      ],
    );
  }
}

class _FieldLabel extends StatelessWidget {
  const _FieldLabel(
    this.label,
    this.controller, {
    this.hint,
    this.obscure = false,
    this.maxLines = 1,
    this.minLines,
    this.required = false,
    this.mono = false,
    this.autofocus = false,
    this.prefixIcon,
    this.suffixIcon,
    this.keyboardType,
    this.inputFormatters,
  });

  final String label;
  final TextEditingController controller;
  final String? hint;
  final bool obscure;
  final int maxLines;
  final int? minLines;
  final bool required;
  final bool mono;
  final bool autofocus;
  final IconData? prefixIcon;
  final Widget? suffixIcon;
  final TextInputType? keyboardType;
  final List<TextInputFormatter>? inputFormatters;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: c.textSecondary, fontSize: 12),
              ),
            ),
            if (required) ...[
              const SizedBox(width: 3),
              Text(
                '*',
                style: TextStyle(
                  color: c.accentPrimary,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 6),
        OrbitFocusRing(
          child: TextField(
            controller: controller,
            obscureText: obscure,
            autofocus: autofocus,
            keyboardType: keyboardType,
            inputFormatters: inputFormatters,
            maxLines: obscure ? 1 : maxLines,
            minLines: obscure ? 1 : minLines,
            textAlignVertical: maxLines == 1 ? TextAlignVertical.center : TextAlignVertical.top,
            style: TextStyle(
              color: c.textPrimary,
              fontSize: 13,
              fontFamily: mono ? 'JetBrains Mono' : null,
            ),
            decoration: InputDecoration(
              hintText: hint,
              prefixIcon: prefixIcon != null ? Icon(prefixIcon, size: 14.5) : null,
              prefixIconConstraints: prefixIcon != null
                  ? const BoxConstraints(minWidth: 34, minHeight: 34)
                  : null,
              suffixIcon: suffixIcon,
              suffixIconConstraints: suffixIcon != null
                  ? const BoxConstraints(minWidth: 34, minHeight: 34)
                  : null,
            ),
          ),
        ),
      ],
    );
  }
}

class _InfoLine extends StatelessWidget {
  const _InfoLine({
    required this.label,
    required this.value,
    this.mono = false,
    this.danger = false,
  });

  final String label;
  final String value;
  final bool mono;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(label, style: TextStyle(color: c.textMuted, fontSize: 12)),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: TextStyle(
                color: danger ? c.error : c.textPrimary,
                fontFamily: mono ? 'JetBrains Mono' : null,
                fontSize: 12,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ConnectivityStatusCard extends StatelessWidget {
  const _ConnectivityStatusCard({
    super.key,
    required this.icon,
    required this.title,
    required this.state,
  });

  final IconData icon;
  final String title;
  final _ConnectivityProbeCardState state;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final (bg, border, accent, statusIcon) = switch (state.kind) {
      _ProbeStatusKind.ok => (
          c.accentSecondarySoft,
          c.accentSecondary.withValues(alpha: 0.45),
          c.accentSecondary,
          LucideIcons.circleCheck,
        ),
      _ProbeStatusKind.warn => (
          c.accentPrimarySoft,
          c.warning.withValues(alpha: 0.55),
          c.warning,
          LucideIcons.triangleAlert,
        ),
      _ProbeStatusKind.error => (
          c.sealSoft,
          c.seal.withValues(alpha: 0.6),
          c.error,
          LucideIcons.circleAlert,
        ),
      _ProbeStatusKind.testing => (
          c.accentPrimarySoft,
          c.accentPrimaryRing,
          c.accentPrimary,
          null,
        ),
      _ProbeStatusKind.idle => (
          c.surface1.withValues(alpha: 0.72),
          c.borderSubtle,
          c.textMuted,
          LucideIcons.circleDashed,
        ),
    };

    return AnimatedContainer(
      duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
      curve: OrbitMotion.out,
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(icon, size: 13.5, color: accent),
              const SizedBox(width: 6),
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: c.textPrimary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (state.kind == _ProbeStatusKind.testing)
                        const OrbitMini3dIndicator(size: 12, authenticating: true)
                      else if (statusIcon != null)
                        Icon(statusIcon, size: 12.5, color: accent),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          state.badge,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: accent,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            state.detail,
            style: TextStyle(
              color: state.kind == _ProbeStatusKind.error
                  ? c.error
                  : (state.kind == _ProbeStatusKind.idle ? c.textMuted : c.textSecondary),
              fontSize: 11.5,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }
}

class AppUpdateDialog extends StatelessWidget {
  const AppUpdateDialog({
    super.key,
    required this.controller,
    this.onInstallAndQuit,
  });

  final WorkbenchController controller;
  final Future<void> Function()? onInstallAndQuit;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final c = context.orbit;
        final s = controller.strings;
        final state = controller.updateState;
        final release = state.latestRelease;
        final asset = release?.installerAsset;
        final isWindowsMsi = Platform.isWindows &&
            (asset?.name.toLowerCase().endsWith('.msi') ?? false);
        final hasActiveWork =
            controller.activeSessionCount > 0 || controller.activeTransferCount > 0;

        return AlertDialog(
          title: Row(
            children: [
              Icon(LucideIcons.sparkles, size: 17, color: c.accentPrimary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  release != null
                      ? '${s.t('updates.foundTitle')} · v${release.version}'
                      : s.t('settings.updates'),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _UpdateVersionPill(
                      label: 'v${state.currentVersion}',
                      color: c.textSecondary,
                      borderColor: c.border,
                      background: c.surface1,
                    ),
                    Icon(LucideIcons.arrowRight, size: 13, color: c.textMuted),
                    if (release != null)
                      _UpdateVersionPill(
                        label: 'v${release.version}',
                        color: c.accentPrimaryHover,
                        borderColor: c.accentPrimaryRing,
                        background: c.accentPrimarySoft,
                      ),
                    if (asset != null && asset.size > 0)
                      Text(
                        '${asset.name} (${formatBytes(asset.size)})',
                        style: TextStyle(
                          color: c.textMuted,
                          fontSize: 11.5,
                          fontFamily: 'JetBrains Mono',
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  s.t('updates.releaseNotes'),
                  style: TextStyle(
                    color: c.textSecondary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Container(
                  width: double.infinity,
                  constraints: const BoxConstraints(maxHeight: 200),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: c.appBg,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: c.border),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      (release?.notes.isNotEmpty ?? false)
                          ? release!.notes
                          : s.t('updates.noNotes'),
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: 12,
                        height: 1.48,
                      ),
                    ),
                  ),
                ),
                if (state.phase == AppUpdatePhase.downloading) ...[
                  const SizedBox(height: 12),
                  LinearProgressIndicator(
                    value: state.progress,
                    minHeight: 5,
                    borderRadius: BorderRadius.circular(999),
                    backgroundColor: c.surface2,
                    color: c.accentPrimary,
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Text(
                        s.t('updates.downloading'),
                        style: TextStyle(color: c.textSecondary, fontSize: 11.5),
                      ),
                      const Spacer(),
                      Text(
                        state.totalBytes > 0
                            ? '${formatBytes(state.downloadedBytes)} / ${formatBytes(state.totalBytes)} (${((state.progress ?? 0) * 100).round()}%)'
                            : formatBytes(state.downloadedBytes),
                        style: TextStyle(
                          color: c.accentPrimary,
                          fontSize: 11.5,
                          fontFamily: 'JetBrains Mono',
                        ),
                      ),
                    ],
                  ),
                ] else if (state.phase == AppUpdatePhase.readyToInstall) ...[
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Icon(LucideIcons.circleCheck, size: 14, color: c.success),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          s.t('updates.readyToInstall'),
                          style: TextStyle(color: c.success, fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                  if (hasActiveWork && isWindowsMsi) ...[
                    const SizedBox(height: 6),
                    Text(
                      s.t('updates.activeWarning'),
                      style: TextStyle(color: c.warning, fontSize: 11.5),
                    ),
                  ],
                ] else if (state.phase == AppUpdatePhase.error &&
                    (state.errorMessage?.isNotEmpty ?? false)) ...[
                  const SizedBox(height: 10),
                  Text(
                    state.errorMessage!,
                    style: TextStyle(color: c.error, fontSize: 12),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            if (release != null && state.phase != AppUpdatePhase.downloading)
              TextButton(
                onPressed: () {
                  unawaited(
                    controller.openExternalLink(
                      release.htmlUrl.isNotEmpty
                          ? release.htmlUrl
                          : controller.updateReleasesUrl,
                    ),
                  );
                },
                child: Text(s.t('updates.openReleasePage')),
              ),
            if (release != null && state.phase == AppUpdatePhase.available)
              TextButton(
                onPressed: () async {
                  await controller.skipAvailableUpdate();
                  if (context.mounted) Navigator.of(context).pop();
                },
                child: Text(s.t('updates.skipVersion')),
              ),
            if (state.phase == AppUpdatePhase.downloading)
              OutlinedButton(
                onPressed: controller.cancelUpdateDownload,
                child: Text(s.t('updates.cancelDownload')),
              )
            else
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(s.t('updates.later')),
              ),
            if (state.phase == AppUpdatePhase.readyToInstall) ...[
              OutlinedButton(
                onPressed: () => unawaited(controller.revealDownloadedUpdateFolder()),
                child: Text(s.t('updates.openFolder')),
              ),
              ElevatedButton.icon(
                onPressed: () async {
                  final ok = await controller.launchDownloadedUpdateInstaller();
                  if (ok && isWindowsMsi && onInstallAndQuit != null) {
                    if (context.mounted) Navigator.of(context).pop();
                    await onInstallAndQuit!();
                  }
                },
                icon: const Icon(LucideIcons.rocket, size: 14),
                label: Text(
                  isWindowsMsi ? s.t('updates.installNow') : s.t('updates.openInstaller'),
                ),
              ),
            ] else if (release != null && state.phase != AppUpdatePhase.downloading)
              ElevatedButton.icon(
                onPressed: () => unawaited(controller.downloadUpdate()),
                icon: const Icon(LucideIcons.download, size: 14),
                label: Text(
                  asset != null ? s.t('updates.download') : s.t('updates.openReleasePage'),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _UpdateVersionPill extends StatelessWidget {
  const _UpdateVersionPill({
    required this.label,
    required this.color,
    required this.borderColor,
    required this.background,
  });

  final String label;
  final Color color;
  final Color borderColor;
  final Color background;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: borderColor),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 11.5,
          fontFamily: 'JetBrains Mono',
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
