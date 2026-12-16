import 'dart:io';

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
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
