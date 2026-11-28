import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/orbit_models.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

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
                      value: '${challenge.address}:${challenge.port}',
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
  bool _obscure = true;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return AlertDialog(
      title: Text('输入密码 · ${widget.title}'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.subtitle,
              style: TextStyle(color: c.textSecondary, fontSize: 12),
            ),
            const SizedBox(height: 12),
            OrbitFocusRing(
              child: TextField(
                controller: _ctrl,
                obscureText: _obscure,
                autofocus: true,
                onSubmitted: (v) => widget.onSubmit(v),
                decoration: InputDecoration(
                  hintText: 'SSH 登录密码',
                  suffixIcon: IconButton(
                    icon: Icon(
                      _obscure ? LucideIcons.eye : LucideIcons.eyeOff,
                      size: 15,
                    ),
                    onPressed: () => setState(() => _obscure = !_obscure),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: widget.onCancel, child: const Text('取消')),
        ElevatedButton(
          onPressed: () => widget.onSubmit(_ctrl.text),
          child: const Text('连接'),
        ),
      ],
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

    return AlertDialog(
      title: Row(
        children: [
          Icon(LucideIcons.fileWarning, size: 18, color: c.accentPrimary),
          const SizedBox(width: 8),
          const Expanded(child: Text('目标文件已存在')),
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
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '目标路径已存在同名文件，请对比属性后选择处理方式：',
              style: TextStyle(color: c.textSecondary, fontSize: 12.5),
            ),
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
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
                      fontSize: 12,
                    ),
                  ),
                  if (hasMeta) ...[
                    const SizedBox(height: 8),
                    Divider(color: c.borderSubtle, height: 1),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _ConflictMetaBox(
                            title: p.direction == 'upload' ? '本次上传 (本地)' : '本次下载 (远端)',
                            sizeText: p.sourceSize != null ? formatBytes(p.sourceSize!) : '—',
                            timeText: _formatConflictTime(p.sourceMtime),
                            highlight: true,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _ConflictMetaBox(
                            title: p.direction == 'upload' ? '已存在目标 (远端)' : '已存在目标 (本地)',
                            sizeText: p.targetSize != null ? formatBytes(p.targetSize!) : '—',
                            timeText: _formatConflictTime(p.targetMtime),
                            highlight: false,
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 10),
            InkWell(
              borderRadius: BorderRadius.circular(4),
              onTap: () => setState(() => _applyAll = !_applyAll),
              child: Row(
                children: [
                  Checkbox(
                    value: _applyAll,
                    onChanged: (v) => setState(() => _applyAll = v ?? false),
                  ),
                  Expanded(
                    child: Text(
                      '对本次批量传输的后续冲突全部应用',
                      style: TextStyle(color: c.textSecondary, fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => widget.onResolve('skip', _applyAll),
          child: const Text('跳过'),
        ),
        OutlinedButton(
          onPressed: () => widget.onResolve('rename', _applyAll),
          child: const Text('自动重命名'),
        ),
        if (p.canResume)
          OutlinedButton.icon(
            onPressed: () => widget.onResolve('resume', _applyAll),
            icon: Icon(LucideIcons.play, size: 13, color: c.accentSecondary),
            label: Text('断点续传', style: TextStyle(color: c.accentSecondary)),
          ),
        ElevatedButton(
          onPressed: () => widget.onResolve('overwrite', _applyAll),
          child: const Text('覆盖'),
        ),
      ],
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
    required this.encryptionAvailable,
    required this.onSave,
  });

  final HostModel? initial;
  final List<HostGroupModel> groups;
  final bool encryptionAvailable;
  final Future<void> Function(Map<String, dynamic> input) onSave;

  @override
  State<HostEditorDialog> createState() => _HostEditorDialogState();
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

  late String _auth;
  late bool _favorite;
  bool _savePassword = true;
  bool _clearPassword = false;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final h = widget.initial;
    _name = TextEditingController(text: h?.name ?? '');
    _address = TextEditingController(text: h?.address ?? '');
    _port = TextEditingController(text: '${h?.port ?? 22}');
    _username = TextEditingController(text: h?.username ?? 'root');
    _keepalive = TextEditingController(text: '${h?.keepalive ?? 30}');
    _group = TextEditingController(text: h?.group ?? '');
    _notes = TextEditingController(text: h?.notes ?? '');
    _auth = h?.auth ?? 'password';
    _favorite = h?.favorite ?? false;
    _savePassword = widget.encryptionAvailable;
  }

  @override
  void dispose() {
    _name.dispose();
    _address.dispose();
    _port.dispose();
    _username.dispose();
    _keepalive.dispose();
    _group.dispose();
    _notes.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final port = int.tryParse(_port.text.trim()) ?? 22;
      final keepalive = int.tryParse(_keepalive.text.trim()) ?? 30;
      await widget.onSave({
        if (widget.initial != null) 'id': widget.initial!.id,
        'name': _name.text.trim(),
        'address': _address.text.trim(),
        'port': port,
        'username': _username.text.trim(),
        'auth': _auth,
        'keepalive': keepalive,
        'group': _group.text.trim(),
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
    return AlertDialog(
      title: Text(widget.initial == null ? '新建 SSH 主机' : '编辑 SSH 主机'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _FieldLabel('显示名称', _name, hint: '例如：生产主库 prod-db'),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: _FieldLabel(
                      '主机地址 (IP / 域名)',
                      _address,
                      hint: '10.0.1.12',
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _FieldLabel('端口', _port, hint: '22'),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(child: _FieldLabel('用户名', _username, hint: 'root')),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _FieldLabel('分组', _group, hint: 'Production'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '认证方式：',
                    style: TextStyle(color: c.textSecondary, fontSize: 12.5),
                  ),
                  ChoiceChip(
                    label: const Text('密码'),
                    selected: _auth == 'password',
                    onSelected: (_) => setState(() => _auth = 'password'),
                  ),
                  ChoiceChip(
                    label: const Text('OpenSSH Agent'),
                    selected: _auth == 'agent',
                    onSelected: (_) => setState(() => _auth = 'agent'),
                  ),
                ],
              ),
              AnimatedSize(
                duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                curve: OrbitMotion.out,
                alignment: Alignment.topCenter,
                child: _auth == 'password'
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 10),
                          _FieldLabel(
                            widget.initial?.hasPassword == true
                                ? '更新密码（留空保持已保存密码）'
                                : '登录密码（可选）',
                            _password,
                            obscure: true,
                            hint: '可留空并在连接时临时输入',
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              Checkbox(
                                value: _savePassword && widget.encryptionAvailable,
                                onChanged: widget.encryptionAvailable
                                    ? (v) => setState(() {
                                          _savePassword = v ?? false;
                                          if (_savePassword) _clearPassword = false;
                                        })
                                    : null,
                              ),
                              Expanded(
                                child: Text(
                                  widget.encryptionAvailable
                                      ? '使用系统安全凭据库加密保存密码'
                                      : '系统凭据加密不可用',
                                  style: TextStyle(
                                    color: c.textSecondary,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (widget.initial?.hasPassword == true)
                            Row(
                              children: [
                                Checkbox(
                                  value: _clearPassword,
                                  onChanged: (v) => setState(() {
                                    _clearPassword = v ?? false;
                                    if (_clearPassword) _password.clear();
                                  }),
                                ),
                                Text(
                                  '清除已保存的密码',
                                  style: TextStyle(color: c.error, fontSize: 12),
                                ),
                              ],
                            ),
                        ],
                      )
                    : const SizedBox.shrink(),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: _FieldLabel('保活间隔 (秒，0=关闭)', _keepalive, hint: '30'),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 18),
                      child: Row(
                        children: [
                          Checkbox(
                            value: _favorite,
                            onChanged: (v) => setState(() => _favorite = v ?? false),
                          ),
                          Text(
                            '收藏置顶',
                            style: TextStyle(
                              color: c.textSecondary,
                              fontSize: 12.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _FieldLabel('备注', _notes, maxLines: 2, hint: '用途、跳板机说明等'),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!, style: TextStyle(color: c.error, fontSize: 12)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        ElevatedButton(
          onPressed: _saving ? null : _submit,
          child: Text(_saving ? '保存中...' : '保存主机'),
        ),
      ],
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

  void _toggleBit(int shift) {
    setState(() {
      _mode ^= (1 << shift);
      _octalCtrl.text = _formatOctal(_mode);
    });
  }

  void _onOctalChanged(String raw) {
    final parsed = int.tryParse(raw.trim(), radix: 8);
    if (parsed != null && parsed >= 0 && parsed <= 0xFFF) {
      setState(() => _mode = parsed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return AlertDialog(
      title: Text('修改权限 · ${widget.entry.name}'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _PermRow('所有者 (Owner)', _mode, 8, 7, 6, _toggleBit),
            _PermRow('用户组 (Group)', _mode, 5, 4, 3, _toggleBit),
            _PermRow('其他人 (Other)', _mode, 2, 1, 0, _toggleBit),
            const SizedBox(height: 12),
            OrbitFocusRing(
              child: TextField(
                controller: _octalCtrl,
                onChanged: _onOctalChanged,
                style: TextStyle(
                  fontFamily: 'JetBrains Mono',
                  color: c.textPrimary,
                ),
                decoration: const InputDecoration(
                  labelText: '八进制权限 (例如 0755 / 0644)',
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.of(context).pop(_mode),
          child: const Text('应用权限'),
        ),
      ],
    );
  }
}

class _PermRow extends StatelessWidget {
  const _PermRow(
    this.label,
    this.mode,
    this.rBit,
    this.wBit,
    this.xBit,
    this.onToggle,
  );

  final String label;
  final int mode;
  final int rBit;
  final int wBit;
  final int xBit;
  final ValueChanged<int> onToggle;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Row(
      children: [
        SizedBox(
          width: 118,
          child: Text(
            label,
            style: TextStyle(color: c.textSecondary, fontSize: 12),
          ),
        ),
        Checkbox(
          value: (mode & (1 << rBit)) != 0,
          onChanged: (_) => onToggle(rBit),
        ),
        const Text('读', style: TextStyle(fontSize: 12)),
        Checkbox(
          value: (mode & (1 << wBit)) != 0,
          onChanged: (_) => onToggle(wBit),
        ),
        const Text('写', style: TextStyle(fontSize: 12)),
        Checkbox(
          value: (mode & (1 << xBit)) != 0,
          onChanged: (_) => onToggle(xBit),
        ),
        const Text('执行', style: TextStyle(fontSize: 12)),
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
  });

  final String label;
  final TextEditingController controller;
  final String? hint;
  final bool obscure;
  final int maxLines;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(color: c.textSecondary, fontSize: 12)),
        const SizedBox(height: 5),
        OrbitFocusRing(
          child: TextField(
            controller: controller,
            obscureText: obscure,
            maxLines: obscure ? 1 : maxLines,
            decoration: InputDecoration(hintText: hint),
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
