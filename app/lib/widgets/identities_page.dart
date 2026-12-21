import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/clipboard_entry.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import 'orbit_ui.dart';

class IdentitiesPage extends StatefulWidget {
  const IdentitiesPage({super.key, required this.controller});

  final WorkbenchController controller;

  @override
  State<IdentitiesPage> createState() => _IdentitiesPageState();
}

class _IdentitiesPageState extends State<IdentitiesPage> {
  final _groupCtrl = TextEditingController();
  final _khSearchCtrl = TextEditingController();
  String _selectedColor = '#d4af63';
  String _khFilter = '';

  static const _swatches = ['#d4af63', '#5ec4a6', '#67a8e5', '#b88ae0', '#e06a64'];

  @override
  void dispose() {
    _groupCtrl.dispose();
    _khSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _openImportKeyDialog() async {
    final nameCtrl = TextEditingController();
    final pemCtrl = TextEditingController();
    final passCtrl = TextEditingController();
    final notesCtrl = TextEditingController();
    String? err;
    try {
      await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.orbit;
            return OrbitDialogShell(
              icon: LucideIcons.keyRound,
              title: '导入 SSH 私钥',
              subtitle: '支持 OpenSSH / PEM (Ed25519 / RSA / ECDSA)，将以系统密钥库加密存储',
              maxWidth: 520,
              onClose: () => Navigator.of(ctx).pop(false),
              body: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  OrbitDialogField(
                    label: '密钥名称',
                    controller: nameCtrl,
                    hint: '例如：prod-ed25519',
                    prefixIcon: LucideIcons.tag,
                    autofocus: true,
                    required: true,
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Text('私钥内容 (PEM / OpenSSH)', style: TextStyle(color: c.textSecondary, fontSize: 12)),
                      const Spacer(),
                      OutlinedButton.icon(
                        onPressed: () async {
                          final file = await openFile();
                          if (file == null) return;
                          final content = await file.readAsString();
                          pemCtrl.text = content;
                          if (nameCtrl.text.trim().isEmpty) {
                            nameCtrl.text = file.name;
                          }
                          setDialogState(() => err = null);
                        },
                        icon: const Icon(LucideIcons.folderOpen, size: 13),
                        label: const Text('从文件读取', style: TextStyle(fontSize: 11.5)),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                          minimumSize: const Size(0, 28),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  OrbitFocusRing(
                    child: TextField(
                      controller: pemCtrl,
                      maxLines: 6,
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: 11.5,
                        fontFamily: 'JetBrains Mono',
                      ),
                      decoration: const InputDecoration(
                        hintText: '-----BEGIN OPENSSH PRIVATE KEY-----\n...',
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  OrbitDialogField(
                    label: '私钥口令 Passphrase（如无口令可留空）',
                    controller: passCtrl,
                    prefixIcon: LucideIcons.lock,
                    obscure: true,
                  ),
                  const SizedBox(height: 10),
                  OrbitDialogField(
                    label: '备注（可选）',
                    controller: notesCtrl,
                    prefixIcon: LucideIcons.fileText,
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                OutlinedButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text('取消'),
                ),
                ElevatedButton(
                  onPressed: () async {
                    if (nameCtrl.text.trim().isEmpty) {
                      setDialogState(() => err = '请输入密钥名称');
                      return;
                    }
                    if (pemCtrl.text.trim().isEmpty) {
                      setDialogState(() => err = '请粘贴或选择私钥文件内容');
                      return;
                    }
                    try {
                      await widget.controller.saveSshKey(
                        name: nameCtrl.text.trim(),
                        privateKeyPem: pemCtrl.text.trim(),
                        passphrase: passCtrl.text.isEmpty ? null : passCtrl.text,
                        notes: notesCtrl.text.trim(),
                      );
                      if (ctx.mounted) Navigator.of(ctx).pop(true);
                    } catch (e) {
                      setDialogState(
                        () => err = e.toString().replaceFirst('Exception: ', ''),
                      );
                    }
                  },
                  child: const Text('校验并加密保存'),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      nameCtrl.dispose();
      pemCtrl.dispose();
      passCtrl.dispose();
      notesCtrl.dispose();
    }
  }

  Future<void> _openGenerateKeyDialog() async {
    final nameCtrl = TextEditingController(text: 'orbit-ed25519');
    final commentCtrl = TextEditingController(text: 'graphite-orbit');
    final passCtrl = TextEditingController();
    String? err;
    try {
      final created = await showDialog<SshKeyMetaModel?>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.orbit;
            return OrbitDialogShell(
              icon: LucideIcons.sparkles,
              title: '生成 Ed25519 SSH 密钥对',
              subtitle: '私钥自动加密存入本地安全凭据库，生成后可直接复制公钥部署至服务器',
              maxWidth: 440,
              onClose: () => Navigator.of(ctx).pop(null),
              body: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  OrbitDialogField(
                    label: '密钥名称',
                    controller: nameCtrl,
                    prefixIcon: LucideIcons.keyRound,
                    autofocus: true,
                    required: true,
                  ),
                  const SizedBox(height: 10),
                  OrbitDialogField(
                    label: '公钥注释 Comment',
                    controller: commentCtrl,
                    prefixIcon: LucideIcons.atSign,
                  ),
                  const SizedBox(height: 10),
                  OrbitDialogField(
                    label: '保护口令 Passphrase（可选）',
                    controller: passCtrl,
                    prefixIcon: LucideIcons.lock,
                    obscure: true,
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                OutlinedButton(
                  onPressed: () => Navigator.of(ctx).pop(null),
                  child: const Text('取消'),
                ),
                ElevatedButton(
                  onPressed: () async {
                    if (nameCtrl.text.trim().isEmpty) {
                      setDialogState(() => err = '请输入密钥名称');
                      return;
                    }
                    try {
                      final key = await widget.controller.generateSshKey(
                        name: nameCtrl.text.trim(),
                        comment: commentCtrl.text.trim(),
                        passphrase: passCtrl.text.isEmpty ? null : passCtrl.text,
                      );
                      if (ctx.mounted) Navigator.of(ctx).pop(key);
                    } catch (e) {
                      setDialogState(
                        () => err = e.toString().replaceFirst('Exception: ', ''),
                      );
                    }
                  },
                  child: const Text('立即生成'),
                ),
              ],
            );
          },
        ),
      );
      if (created != null && mounted) {
        await widget.controller.copyText(
          created.publicKey,
          source: ClipboardEntrySource.app,
          notice: '已生成密钥并复制公钥到剪贴板',
        );
      }
    } finally {
      nameCtrl.dispose();
      commentCtrl.dispose();
      passCtrl.dispose();
    }
  }

  Future<void> _openEditGroupDialog(HostGroupModel group) async {
    final nameCtrl = TextEditingController(text: group.name);
    var color = group.color.isNotEmpty ? group.color : '#d4af63';
    String? err;
    try {
      final saved = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.orbit;
            return OrbitDialogShell(
              icon: LucideIcons.folderPen,
              title: '编辑分组',
              subtitle: '重命名分组将自动同步更新所有归属主机',
              maxWidth: 420,
              onClose: () => Navigator.of(ctx).pop(false),
              body: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OrbitDialogField(
                    label: '分组名称',
                    controller: nameCtrl,
                    hint: '例如：生产环境',
                    prefixIcon: LucideIcons.folder,
                    autofocus: true,
                    required: true,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '标识颜色',
                    style: TextStyle(color: c.textSecondary, fontSize: 12),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      for (final hex in _swatches)
                        _ColorSwatchDot(
                          hex: hex,
                          selected: color.toLowerCase() == hex.toLowerCase(),
                          onTap: () => setDialogState(() => color = hex),
                        ),
                    ],
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                OutlinedButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text('取消'),
                ),
                ElevatedButton(
                  onPressed: () async {
                    final nextName = nameCtrl.text.trim();
                    if (nextName.isEmpty) {
                      setDialogState(() => err = '分组名称不能为空');
                      return;
                    }
                    try {
                      await widget.controller.saveGroup(
                        id: group.id,
                        name: nextName,
                        color: color,
                      );
                      if (ctx.mounted) Navigator.of(ctx).pop(true);
                    } catch (e) {
                      setDialogState(
                        () => err = e.toString().replaceFirst('Exception: ', ''),
                      );
                    }
                  },
                  child: const Text('保存分组'),
                ),
              ],
            );
          },
        ),
      );
      if (saved == true && mounted) {
        widget.controller.showNotice('分组已更新');
      }
    } finally {
      nameCtrl.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ctrl = widget.controller;
    final s = ctrl.strings;
    final filteredKh = ctrl.knownHosts.where((k) {
      if (_khFilter.isEmpty) return true;
      final q = _khFilter.toLowerCase();
      return k.hostKey.toLowerCase().contains(q) ||
          k.fingerprint.toLowerCase().contains(q);
    }).toList();

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 680;
        final agentCard = _StatusBadgeCard(
          icon: LucideIcons.keyRound,
          title: ctrl.agentAvailable
              ? s.t('identities.agentReady')
              : s.t('identities.agentMissing'),
          subtitle: ctrl.agentAvailable
              ? '主机认证方式选择 OpenSSH Agent 即可自动免密登录'
              : isMobilePlatform
                  ? '移动端建议使用加密保存密码或云同步保管库'
                  : Platform.isWindows
                      ? 'Windows 可启动 ssh-agent 服务并执行 ssh-add 添加私钥'
                      : '可执行 eval "\$(ssh-agent -s)" && ssh-add 添加私钥',
          ok: ctrl.agentAvailable,
        );
        final vaultCard = _StatusBadgeCard(
          icon: LucideIcons.shieldCheck,
          title: ctrl.encryptionAvailable
              ? '凭据加密就绪 (${ctrl.encryptionBackend})'
              : '凭据加密不可用',
          subtitle: !ctrl.encryptionAvailable && Platform.isLinux
              ? '未检测到已解锁的系统密钥环（GNOME Keyring / KWallet），暂不支持加密保存密码'
              : '密码仅以系统原生加密密文落盘，绝不明文保存',
          ok: ctrl.encryptionAvailable,
        );

        return Container(
          color: c.appBg,
          padding: EdgeInsets.all(compact ? 14 : 24),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.t('identities.title'),
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 14),
                // Agent & Vault status
                if (compact) ...[
                  agentCard,
                  const SizedBox(height: 10),
                  vaultCard,
                ] else
                  Row(
                    children: [
                      Expanded(child: agentCard),
                      const SizedBox(width: 12),
                      Expanded(child: vaultCard),
                    ],
                  ),
                const SizedBox(height: 20),
                // Private Keys Vault section
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: c.surface1,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: c.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 3,
                            height: 15,
                            decoration: BoxDecoration(
                              color: c.accentSecondary,
                              borderRadius: BorderRadius.circular(1.5),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'SSH 私钥库 (${ctrl.sshKeys.length})',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ),
                          OutlinedButton.icon(
                            onPressed: _openGenerateKeyDialog,
                            icon: const Icon(LucideIcons.sparkles, size: 13),
                            label: const Text('生成 Ed25519'),
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              minimumSize: const Size(0, 30),
                            ),
                          ),
                          const SizedBox(width: 8),
                          ElevatedButton.icon(
                            onPressed: _openImportKeyDialog,
                            icon: const Icon(LucideIcons.plus, size: 13),
                            label: const Text('导入私钥'),
                            style: ElevatedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              minimumSize: const Size(0, 30),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      if (ctrl.sshKeys.isEmpty)
                        Text(
                          '尚未导入或生成私钥。添加后可在主机配置中选择「私钥库」认证，桌面与移动端均支持免密登录。',
                          style: TextStyle(color: c.textMuted, fontSize: 12),
                        )
                      else
                        Column(
                          children: [
                            for (final k in ctrl.sshKeys)
                              Container(
                                margin: const EdgeInsets.only(bottom: 8),
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                                decoration: BoxDecoration(
                                  color: c.surface2.withValues(alpha: 0.7),
                                  borderRadius: BorderRadius.circular(5),
                                  border: Border.all(color: c.borderSubtle),
                                ),
                                child: Row(
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: c.accentSecondarySoft,
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        k.shortAlgo,
                                        style: TextStyle(
                                          color: c.accentSecondary,
                                          fontSize: 10,
                                          fontWeight: FontWeight.w700,
                                          fontFamily: 'JetBrains Mono',
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              Text(
                                                k.name,
                                                style: TextStyle(
                                                  color: c.textPrimary,
                                                  fontSize: 13,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                              if (k.hasPassphrase) ...[
                                                const SizedBox(width: 6),
                                                Icon(LucideIcons.lock, size: 11, color: c.accentPrimary),
                                              ],
                                            ],
                                          ),
                                          Text(
                                            k.fingerprint,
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
                                    ),
                                    OrbitIconAction(
                                      icon: LucideIcons.copy,
                                      tooltip: '复制 OpenSSH 公钥',
                                      onTap: () => ctrl.copyText(
                                        k.publicKey,
                                        source: ClipboardEntrySource.app,
                                        notice: '已复制公钥 (${k.name})',
                                      ),
                                    ),
                                    OrbitIconAction(
                                      icon: LucideIcons.trash2,
                                      tooltip: '删除私钥',
                                      danger: true,
                                      onTap: () => ctrl.deleteSshKey(k.id),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                // Groups section
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: c.surface1,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: c.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 3,
                            height: 15,
                            decoration: BoxDecoration(
                              color: c.accentPrimary,
                              borderRadius: BorderRadius.circular(1.5),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              s.t('identities.groups'),
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          SizedBox(
                            width: compact ? 220 : 250,
                            child: ListenableBuilder(
                              listenable: _groupCtrl,
                              builder: (_, _) => OrbitFocusRing(
                                child: TextField(
                                  controller: _groupCtrl,
                                  textAlignVertical: TextAlignVertical.center,
                                  onSubmitted: (_) async {
                                    if (_groupCtrl.text.trim().isEmpty) return;
                                    await ctrl.saveGroup(
                                      name: _groupCtrl.text.trim(),
                                      color: _selectedColor,
                                    );
                                    _groupCtrl.clear();
                                  },
                                  decoration: InputDecoration(
                                    hintText: '新分组名称',
                                    prefixIcon: const Icon(LucideIcons.folderPlus, size: 14),
                                    prefixIconConstraints:
                                        const BoxConstraints(minWidth: 34, minHeight: 34),
                                    suffixIcon: _groupCtrl.text.isNotEmpty
                                        ? Center(
                                            widthFactor: 1.0,
                                            child: OrbitClearButton(onTap: _groupCtrl.clear),
                                          )
                                        : null,
                                    suffixIconConstraints:
                                        const BoxConstraints(minWidth: 30, minHeight: 34),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final hex in _swatches)
                                _ColorSwatchDot(
                                  hex: hex,
                                  selected: _selectedColor == hex,
                                  onTap: () => setState(() => _selectedColor = hex),
                                ),
                            ],
                          ),
                          ElevatedButton.icon(
                            onPressed: () async {
                              if (_groupCtrl.text.trim().isEmpty) return;
                              await ctrl.saveGroup(
                                name: _groupCtrl.text.trim(),
                                color: _selectedColor,
                              );
                              _groupCtrl.clear();
                            },
                            icon: const Icon(LucideIcons.plus, size: 14),
                            label: const Text('添加分组'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final g in ctrl.groups)
                            InputChip(
                              backgroundColor: c.surface2,
                              side: BorderSide(color: c.borderControl),
                              avatar: CircleAvatar(
                                radius: 5,
                                backgroundColor: Color(
                                  int.tryParse(g.color.replaceFirst('#', '0xFF')) ??
                                      0xFFD4AF63,
                                ),
                              ),
                              label: Text(
                                g.name,
                                style: TextStyle(color: c.textPrimary, fontSize: 12),
                              ),
                              tooltip: '点击重命名或修改分组颜色',
                              onPressed: () => _openEditGroupDialog(g),
                              onDeleted: () => ctrl.deleteGroup(g.id),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                // Known Hosts table
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: c.surface1,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: c.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 3,
                                height: 15,
                                decoration: BoxDecoration(
                                  color: c.accentPrimary,
                                  borderRadius: BorderRadius.circular(1.5),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Text(
                                  '${s.t('identities.knownHosts')} (${filteredKh.length})',
                                  style: Theme.of(context).textTheme.titleMedium,
                                ),
                              ),
                            ],
                          ),
                          SizedBox(
                            width: compact ? 220 : 256,
                            child: OrbitFocusRing(
                              child: TextField(
                                controller: _khSearchCtrl,
                                onChanged: (v) => setState(() => _khFilter = v.trim()),
                                textAlignVertical: TextAlignVertical.center,
                                decoration: InputDecoration(
                                  hintText: '搜索主机或指纹...',
                                  prefixIcon: const Icon(LucideIcons.search, size: 14),
                                  prefixIconConstraints:
                                      const BoxConstraints(minWidth: 34, minHeight: 34),
                                  suffixIcon: _khFilter.isNotEmpty
                                      ? Center(
                                          widthFactor: 1.0,
                                          child: OrbitClearButton(
                                            onTap: () {
                                              _khSearchCtrl.clear();
                                              setState(() => _khFilter = '');
                                            },
                                          ),
                                        )
                                      : null,
                                  suffixIconConstraints:
                                      const BoxConstraints(minWidth: 30, minHeight: 34),
                                ),
                              ),
                            ),
                          ),
                          OrbitIconAction(
                            icon: LucideIcons.refreshCw,
                            tooltip: '刷新已知主机',
                            onTap: ctrl.refreshKnownHosts,
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      if (filteredKh.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          child: Text(
                            '暂无已信任主机指纹记录',
                            style: TextStyle(color: c.textMuted),
                          ),
                        )
                      else
                        for (var i = 0; i < filteredKh.length && i < 100; i++)
                          OrbitStaggeredItem(
                            key: ValueKey('kh-${filteredKh[i].hostKey}'),
                            index: i,
                            staggerKey: _khFilter.isNotEmpty,
                            maxIndex: 10,
                            offset: const Offset(0, 6),
                            child: _KnownHostRow(
                              kh: filteredKh[i],
                              compact: compact,
                              onRemove: () => ctrl.removeKnownHost(filteredKh[i].hostKey),
                            ),
                          ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ColorSwatchDot extends StatelessWidget {
  const _ColorSwatchDot({
    required this.hex,
    required this.selected,
    required this.onTap,
  });

  final String hex;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = Color(int.parse(hex.replaceFirst('#', '0xFF')));
    return OrbitPressable(
      pressScale: 0.86,
      haptic: OrbitHaptic.selection,
      onTap: onTap,
      builder: (context, hovered, _) => AnimatedScale(
        scale: OrbitMotion.reduced(context) ? 1.0 : (selected ? 1.15 : (hovered ? 1.06 : 1.0)),
        duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
        curve: OrbitMotion.spring,
        child: AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          width: 22,
          height: 22,
          margin: const EdgeInsets.only(right: 7),
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(
              color: selected ? Colors.white : Colors.transparent,
              width: 2,
            ),
            boxShadow: selected
                ? [
                    BoxShadow(
                      color: color.withValues(alpha: 0.55),
                      blurRadius: 8,
                    ),
                  ]
                : const [],
          ),
        ),
      ),
    );
  }
}

class _KnownHostRow extends StatefulWidget {
  const _KnownHostRow({
    required this.kh,
    required this.compact,
    required this.onRemove,
  });

  final KnownHostModel kh;
  final bool compact;
  final VoidCallback onRemove;

  @override
  State<_KnownHostRow> createState() => _KnownHostRowState();
}

class _KnownHostRowState extends State<_KnownHostRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final kh = widget.kh;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
        decoration: BoxDecoration(
          color: _hovered ? c.surface2 : Colors.transparent,
          borderRadius: BorderRadius.circular(4),
          border: Border(top: BorderSide(color: c.borderSubtle)),
        ),
        child: widget.compact
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          kh.hostKey,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: c.textPrimary,
                            fontFamily: 'JetBrains Mono',
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${kh.algorithm} · ${kh.source}',
                          style: TextStyle(color: c.textMuted, fontSize: 11),
                        ),
                        const SizedBox(height: 2),
                        SelectableText(
                          kh.fingerprint,
                          style: TextStyle(
                            color: c.textSecondary,
                            fontFamily: 'JetBrains Mono',
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                  ),
                  OrbitIconAction(
                    icon: LucideIcons.trash2,
                    tooltip: '移除指纹',
                    danger: true,
                    onTap: widget.onRemove,
                  ),
                ],
              )
            : Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: Text(
                      kh.hostKey,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.textPrimary,
                        fontFamily: 'JetBrains Mono',
                        fontSize: 12,
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 110,
                    child: Text(
                      kh.algorithm,
                      style: TextStyle(color: c.textMuted, fontSize: 11.5),
                    ),
                  ),
                  Expanded(
                    flex: 3,
                    child: SelectableText(
                      kh.fingerprint,
                      style: TextStyle(
                        color: c.textSecondary,
                        fontFamily: 'JetBrains Mono',
                        fontSize: 11.5,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: c.appBg,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: c.borderSubtle),
                    ),
                    child: Text(
                      kh.source,
                      style: TextStyle(color: c.textMuted, fontSize: 10.5),
                    ),
                  ),
                  const SizedBox(width: 6),
                  OrbitIconAction(
                    icon: LucideIcons.trash2,
                    tooltip: '移除指纹',
                    danger: true,
                    onTap: widget.onRemove,
                  ),
                ],
              ),
      ),
    );
  }
}

class _StatusBadgeCard extends StatelessWidget {
  const _StatusBadgeCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.ok,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool ok;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.surface1,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: ok ? c.accentSecondary.withValues(alpha: 0.4) : c.border,
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: ok ? c.accentSecondarySoft : c.warning.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: ok
                    ? c.accentSecondary.withValues(alpha: 0.4)
                    : c.warning.withValues(alpha: 0.4),
              ),
            ),
            child: Icon(icon, size: 18, color: ok ? c.accentSecondary : c.warning),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(color: c.textMuted, fontSize: 11.5),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
