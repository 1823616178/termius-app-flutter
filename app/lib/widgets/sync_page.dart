import 'dart:async';

import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';
import 'ssh_connecting_3d.dart';

class SyncPage extends StatefulWidget {
  const SyncPage({super.key, required this.controller});

  final WorkbenchController controller;

  @override
  State<SyncPage> createState() => _SyncPageState();
}

class _SyncPageState extends State<SyncPage> {
  // Auth form state
  String _authMode = 'login'; // 'login' | 'register'
  final _serverUrlCtrl = TextEditingController();
  final _emailCtrl = TextEditingController();
  final _authPasswordCtrl = TextEditingController();
  final _inviteCodeCtrl = TextEditingController();
  bool _allowInsecureHttp = false;
  bool _rememberEmail = true;
  bool _keepSignedIn = false;
  bool _defaultsLoaded = false;

  // Vault form state
  String _vaultMode = 'unlock'; // 'unlock' | 'recover'
  final _masterPasswordCtrl = TextEditingController();
  final _confirmMasterPasswordCtrl = TextEditingController();
  final _recoveryKeyCtrl = TextEditingController();
  final _resetMasterPasswordCtrl = TextEditingController();
  final _recoverAccountPasswordCtrl = TextEditingController();

  // Disable password sync -> vault key rotation confirmation
  bool _showRotateBox = false;
  final _rotateAccountPasswordCtrl = TextEditingController();
  final _rotateMasterPasswordCtrl = TextEditingController();

  // Conflict choices
  final Map<String, String> _conflictChoices = {};

  // Manage tab
  String _manageTab = 'devices'; // 'devices' | 'revisions'

  @override
  void initState() {
    super.initState();
    _applyDefaults();
    if (widget.controller.syncStatus.signedIn) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            widget.controller.syncStatus.signedIn &&
            !widget.controller.syncManageLoading) {
          unawaited(widget.controller.loadSyncManageData());
        }
      });
    }
  }

  void _applyDefaults() {
    if (_defaultsLoaded) return;
    final d = widget.controller.syncDefaults;
    final s = widget.controller.syncStatus;
    _serverUrlCtrl.text = s.serverUrl.isNotEmpty ? s.serverUrl : d.serverUrl;
    _emailCtrl.text = s.email.isNotEmpty ? s.email : d.email;
    _allowInsecureHttp =
        s.serverUrl.isNotEmpty ? s.allowInsecureHttp : d.allowInsecureHttp;
    _rememberEmail = d.rememberEmail;
    _keepSignedIn = d.keepSignedIn && widget.controller.encryptionAvailable;
    _defaultsLoaded = true;
  }

  @override
  void dispose() {
    _serverUrlCtrl.dispose();
    _emailCtrl.dispose();
    _authPasswordCtrl.dispose();
    _inviteCodeCtrl.dispose();
    _masterPasswordCtrl.dispose();
    _confirmMasterPasswordCtrl.dispose();
    _recoveryKeyCtrl.dispose();
    _resetMasterPasswordCtrl.dispose();
    _recoverAccountPasswordCtrl.dispose();
    _rotateAccountPasswordCtrl.dispose();
    _rotateMasterPasswordCtrl.dispose();
    super.dispose();
  }

  bool _isInsecureHttpUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.scheme != 'http') return false;
    final h = uri.host.toLowerCase();
    return h.isNotEmpty &&
        h != 'localhost' &&
        h != '127.0.0.1' &&
        h != '::1' &&
        !h.endsWith('.localhost');
  }

  String _phaseLabel(String phase) {
    switch (phase) {
      case 'synced':
        return '已同步';
      case 'syncing':
        return '同步中...';
      case 'vault-locked':
        return '保管库未解锁';
      case 'signed-out':
        return '未登录';
      case 'conflict':
        return '存在冲突';
      case 'offline':
        return '离线模式';
      case 'read-only-schema':
        return '只读保护';
      case 'error':
        return '同步异常';
      default:
        return '未配置';
    }
  }

  Color _phaseColor(OrbitColorTokens c, String phase) {
    switch (phase) {
      case 'synced':
        return c.success;
      case 'syncing':
        return c.accentPrimary;
      case 'vault-locked':
      case 'offline':
      case 'read-only-schema':
        return c.warning;
      case 'conflict':
      case 'error':
        return c.error;
      default:
        return c.textMuted;
    }
  }

  Future<void> _submitAuth() async {
    final ctrl = widget.controller;
    final ok = _authMode == 'register'
        ? await ctrl.syncRegister(
            serverUrl: _serverUrlCtrl.text,
            allowInsecureHttp: _allowInsecureHttp,
            email: _emailCtrl.text,
            password: _authPasswordCtrl.text,
            inviteCode: _inviteCodeCtrl.text,
            rememberEmail: _rememberEmail,
            keepSignedIn: _keepSignedIn,
          )
        : await ctrl.syncLogin(
            serverUrl: _serverUrlCtrl.text,
            allowInsecureHttp: _allowInsecureHttp,
            email: _emailCtrl.text,
            password: _authPasswordCtrl.text,
            rememberEmail: _rememberEmail,
            keepSignedIn: _keepSignedIn,
          );
    if (ok) {
      _authPasswordCtrl.clear();
      _inviteCodeCtrl.clear();
    }
  }

  Future<void> _submitCreateVault() async {
    final pw = _masterPasswordCtrl.text;
    final confirm = _confirmMasterPasswordCtrl.text;
    if (pw.length < 8) {
      widget.controller.syncActionError = '保管库主密码至少需要 8 位';
      setState(() {});
      return;
    }
    if (pw != confirm) {
      widget.controller.syncActionError = '两次输入的主密码不一致';
      setState(() {});
      return;
    }
    final ok = await widget.controller.syncCreateVault(pw);
    if (ok) {
      _masterPasswordCtrl.clear();
      _confirmMasterPasswordCtrl.clear();
    }
  }

  Future<void> _submitUnlockVault() async {
    final ok = await widget.controller.syncUnlockVault(_masterPasswordCtrl.text);
    if (ok) {
      _masterPasswordCtrl.clear();
    }
  }

  Future<void> _submitRecoverVault() async {
    final ok = await widget.controller.syncRecoverVault(
      recoveryKey: _recoveryKeyCtrl.text,
      newMasterPassword: _resetMasterPasswordCtrl.text,
      currentAccountPassword: _recoverAccountPasswordCtrl.text,
    );
    if (ok) {
      _recoveryKeyCtrl.clear();
      _resetMasterPasswordCtrl.clear();
      _recoverAccountPasswordCtrl.clear();
    }
  }

  Future<void> _handlePasswordSyncToggle(bool nextValue) async {
    if (nextValue) {
      setState(() => _showRotateBox = false);
      await widget.controller.syncUpdatePreferences(syncPasswords: true);
    } else {
      setState(() => _showRotateBox = !_showRotateBox);
    }
  }

  Future<void> _confirmDisablePasswordSync() async {
    final ok = await widget.controller.syncUpdatePreferences(
      syncPasswords: false,
      masterPassword: _rotateMasterPasswordCtrl.text,
      currentAccountPassword: _rotateAccountPasswordCtrl.text,
    );
    if (ok && mounted) {
      _rotateAccountPasswordCtrl.clear();
      _rotateMasterPasswordCtrl.clear();
      setState(() => _showRotateBox = false);
    }
  }

  Future<void> _copyRecoveryKey(String key) async {
    await Clipboard.setData(ClipboardData(text: key));
    widget.controller.showNotice('恢复密钥已复制到剪贴板，请离线妥善保存');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final ctrl = widget.controller;
    final st = ctrl.syncStatus;
    final busy = ctrl.syncBusy;
    final savedPasswordCount = ctrl.hosts.where((h) => h.hasPassword).length;
    final errorMsg = ctrl.syncActionError ?? st.lastError;
    final phaseColor = _phaseColor(c, st.phase);

    // Keep conflict choice map trimmed to current conflicts
    final currentConflictIds = st.conflicts.map((e) => e.id).toSet();
    _conflictChoices.removeWhere((k, _) => !currentConflictIds.contains(k));

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 640;

        return Container(
          color: c.appBg,
          padding: EdgeInsets.all(compact ? 14 : 24),
          child: SingleChildScrollView(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1080),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Header
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'ZERO-KNOWLEDGE E2EE CLOUD SYNC',
                              style: TextStyle(
                                color: c.accentPrimary,
                                fontSize: 11,
                                letterSpacing: 1.4,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 10,
                              runSpacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  '云同步与加密密码库',
                                  style: Theme.of(context).textTheme.titleLarge,
                                ),
                                AnimatedContainer(
                                  duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                                  curve: OrbitMotion.out,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 9,
                                    vertical: 3.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: phaseColor.withValues(alpha: 0.14),
                                    borderRadius: BorderRadius.circular(5),
                                    border: Border.all(
                                      color: phaseColor.withValues(alpha: 0.55),
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        width: 6,
                                        height: 6,
                                        decoration: BoxDecoration(
                                          color: phaseColor,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        _phaseLabel(st.phase),
                                        style: TextStyle(
                                          color: phaseColor,
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              st.lastSyncAt != null
                                  ? '最近同步：${_formatIso(st.lastSyncAt!)} · 版本 rev-${st.lastRevision ?? '0'}${st.pendingChanges ? ' · 有本地待同步更改' : ''}'
                                  : '所有 SSH 主机、分组与可选密码均在本地通过 AES-256-GCM + Argon2id 加密后再上传，与 Electron / HarmonyOS 端完全兼容。',
                              style: TextStyle(
                                color: c.textSecondary,
                                fontSize: 12.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (st.signedIn && st.vaultUnlocked)
                        ElevatedButton.icon(
                          onPressed:
                              (busy || st.phase == 'syncing' || st.readOnlyRemoteSchema)
                                  ? null
                                  : ctrl.syncNow,
                          icon: st.phase == 'syncing'
                              ? OrbitMini3dIndicator(
                                  size: 14,
                                  authenticating: true,
                                  color: c.accentPrimary,
                                  coreColor: c.accentSecondary,
                                )
                              : const Icon(LucideIcons.refreshCw, size: 14),
                          label: Text(
                            st.phase == 'syncing' ? '同步中...' : '立即同步',
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),

                  // Error banner
                  if (errorMsg != null && errorMsg.isNotEmpty) ...[
                    _BannerBox(
                      color: c.error,
                      icon: LucideIcons.shieldAlert,
                      title: '同步提示',
                      body: errorMsg,
                      trailing: OrbitIconAction(
                        icon: LucideIcons.x,
                        tooltip: '关闭提示',
                        onTap: ctrl.clearSyncActionError,
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],

                  // Read-only schema banner
                  if (st.readOnlyRemoteSchema) ...[
                    _BannerBox(
                      color: c.warning,
                      icon: LucideIcons.triangleAlert,
                      title: '只读保护模式',
                      body:
                          '云端同步文档版本 v${st.remoteSchemaVersion ?? '?'} 高于当前客户端支持版本，已暂停写入以防止覆盖高版本数据。',
                    ),
                    const SizedBox(height: 12),
                  ],

                  // One-time Recovery Key banner
                  if (ctrl.pendingRecoveryKey != null) ...[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: c.accentPrimarySoft,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: c.accentPrimaryRing),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                LucideIcons.keyRound,
                                size: 16,
                                color: c.accentPrimary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  '请立即离线保存您的保管库恢复密钥（仅显示一次）',
                                  style: TextStyle(
                                    color: c.accentPrimary,
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '如果忘记保管库主密码，这是恢复端到端加密云端主机与密码的唯一凭证。服务器不保存明文主密码或恢复密钥。',
                            style: TextStyle(
                              color: c.textSecondary,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: c.appBg,
                                  borderRadius: BorderRadius.circular(5),
                                  border: Border.all(color: c.borderControl),
                                ),
                                child: SelectableText(
                                  ctrl.pendingRecoveryKey!,
                                  style: TextStyle(
                                    color: c.textPrimary,
                                    fontFamily: 'JetBrains Mono',
                                    fontSize: 12.5,
                                  ),
                                ),
                              ),
                              ElevatedButton.icon(
                                onPressed: () =>
                                    _copyRecoveryKey(ctrl.pendingRecoveryKey!),
                                icon: const Icon(LucideIcons.copy, size: 14),
                                label: const Text('复制密钥'),
                              ),
                              OutlinedButton(
                                onPressed: ctrl.dismissRecoveryKey,
                                child: const Text('我已保存'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],

                  // Conflict Resolution Section
                  if (st.conflicts.isNotEmpty) ...[
                    _buildConflictSection(c, st.conflicts, busy),
                    const SizedBox(height: 16),
                  ],

                  // Main 2-column cards: Account + Vault & Password Sync
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final wide = constraints.maxWidth >= 780;
                      final accountCard = _buildAccountCard(c, st, busy);
                      final vaultCard =
                          _buildVaultCard(c, st, busy, savedPasswordCount);
                      if (wide) {
                        return Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(child: accountCard),
                            const SizedBox(width: 16),
                            Expanded(child: vaultCard),
                          ],
                        );
                      }
                      return Column(
                        children: [
                          accountCard,
                          const SizedBox(height: 16),
                          vaultCard,
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 16),

                  // Devices & Revisions Management
                  if (st.signedIn) ...[
                    _buildManageSection(c, st, busy),
                    const SizedBox(height: 16),
                  ],

                  // Overview footer
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: c.surface1,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: c.border),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          LucideIcons.database,
                          size: 16,
                          color: c.accentPrimary,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            '当前同步范围（Phase 1 SSH / SFTP）：${ctrl.hosts.length} 台 SSH 主机（其中 $savedPasswordCount 台已保存密码）· ${ctrl.groups.length} 个分组。其他客户端的端口转发隧道与私钥字段将在同步时自动无损保留。',
                            style: TextStyle(
                              color: c.textSecondary,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        OutlinedButton(
                          onPressed: () => ctrl.setPage(OrbitPage.hosts),
                          child: const Text('主机管理'),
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
    );
  }

  Widget _buildAccountCard(OrbitColorTokens c, SyncStatusModel st, bool busy) {
    final ctrl = widget.controller;
    final insecureWarn =
        !st.signedIn && _isInsecureHttpUrl(_serverUrlCtrl.text);

    return _SyncCard(
      icon: LucideIcons.cloud,
      title: '同步服务器与账号',
      child: !st.signedIn
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    _SegmentButton(
                      label: '登录已有账号',
                      active: _authMode == 'login',
                      onTap: () => setState(() => _authMode = 'login'),
                    ),
                    const SizedBox(width: 8),
                    _SegmentButton(
                      label: '注册新账号',
                      active: _authMode == 'register',
                      onTap: () => setState(() => _authMode = 'register'),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                OrbitDialogField(
                  label: '同步服务器地址',
                  controller: _serverUrlCtrl,
                  hint: 'https://sync.example.com',
                  prefixIcon: LucideIcons.globe,
                  mono: true,
                  onChanged: (_) => setState(() {}),
                ),
                AnimatedSize(
                  duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                  curve: OrbitMotion.out,
                  alignment: Alignment.topCenter,
                  child: insecureWarn
                      ? Padding(
                          padding: const EdgeInsets.only(top: 10),
                          child: Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: c.warning.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(5),
                              border: Border.all(
                                color: c.warning.withValues(alpha: 0.5),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      LucideIcons.triangleAlert,
                                      size: 14,
                                      color: c.warning,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      '检测到非本机明文 HTTP 地址',
                                      style: TextStyle(
                                        color: c.warning,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '虽然保管库密文是端到端加密的，但明文 HTTP 仍可能暴露登录令牌或遭受中间人攻击。仅建议在受信任内网使用。',
                                  style: TextStyle(
                                    color: c.textSecondary,
                                    fontSize: 11.5,
                                  ),
                                ),
                                Material(
                                  type: MaterialType.transparency,
                                  child: CheckboxListTile(
                                    value: _allowInsecureHttp,
                                    onChanged: (v) => setState(
                                      () => _allowInsecureHttp = v ?? false,
                                    ),
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    controlAffinity:
                                        ListTileControlAffinity.leading,
                                    title: Text(
                                      '我了解明文 HTTP 风险，允许连接该地址',
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
                const SizedBox(height: 12),
                OrbitDialogField(
                  label: '账号邮箱',
                  controller: _emailCtrl,
                  hint: 'name@example.com',
                  prefixIcon: LucideIcons.mail,
                ),
                const SizedBox(height: 12),
                OrbitDialogField(
                  label: _authMode == 'register' ? '登录密码（至少 10 位）' : '登录密码',
                  controller: _authPasswordCtrl,
                  hint: '输入账号密码',
                  prefixIcon: LucideIcons.lock,
                  obscure: true,
                  onSubmitted: (_) => _submitAuth(),
                ),
                AnimatedSize(
                  duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                  curve: OrbitMotion.out,
                  alignment: Alignment.topCenter,
                  child: _authMode == 'register'
                      ? Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: OrbitDialogField(
                            label: '邀请码（如服务端开启）',
                            controller: _inviteCodeCtrl,
                            hint: '可选，8–64 位',
                            prefixIcon: LucideIcons.ticket,
                            mono: true,
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
                const SizedBox(height: 8),
                CheckboxListTile(
                  value: _rememberEmail,
                  onChanged: (v) =>
                      setState(() => _rememberEmail = v ?? true),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(
                    '记住登录邮箱',
                    style: TextStyle(color: c.textSecondary, fontSize: 12.5),
                  ),
                ),
                CheckboxListTile(
                  value: _keepSignedIn,
                  onChanged: ctrl.encryptionAvailable
                      ? (v) => setState(() => _keepSignedIn = v ?? false)
                      : null,
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(
                    ctrl.encryptionAvailable
                        ? '保持登录状态（刷新令牌经 ${ctrl.encryptionBackend.toUpperCase()} 加密持久化）'
                        : '系统安全加密不可用，无法保持登录状态',
                    style: TextStyle(color: c.textSecondary, fontSize: 12.5),
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: busy || (insecureWarn && !_allowInsecureHttp)
                        ? null
                        : _submitAuth,
                    child: busy
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              OrbitMini3dIndicator(
                                size: 14,
                                color: c.accentPrimary,
                                coreColor: c.accentSecondary,
                              ),
                              const SizedBox(width: 8),
                              const Text('正在连接...'),
                            ],
                          )
                        : Text(
                            _authMode == 'register' ? '注册并连接' : '登录并连接',
                          ),
                  ),
                ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_isInsecureHttpUrl(st.serverUrl)) ...[
                  _BannerBox(
                    color: c.warning,
                    icon: LucideIcons.triangleAlert,
                    title: '当前正通过明文 HTTP 连接',
                    body: '建议尽快为同步服务器启用 HTTPS 反向代理。',
                  ),
                  const SizedBox(height: 10),
                ],
                _MetaRow('服务器', st.serverUrl),
                _MetaRow('登录邮箱', st.email),
                _MetaRow(
                  '当前设备',
                  '${st.deviceName} (${st.deviceId.length > 8 ? st.deviceId.substring(0, 8) : st.deviceId})',
                ),
                const SizedBox(height: 10),
                Divider(height: 1, color: c.borderSubtle),
                const SizedBox(height: 6),
                SwitchListTile(
                  value: st.autoSync,
                  onChanged: busy
                      ? null
                      : (v) => ctrl.syncUpdatePreferences(autoSync: v),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    '本地增删改后自动同步',
                    style: TextStyle(color: c.textPrimary, fontSize: 13),
                  ),
                ),
                SwitchListTile(
                  value: st.keepSignedIn,
                  onChanged: (busy || !ctrl.encryptionAvailable)
                      ? null
                      : (v) => ctrl.syncUpdatePreferences(keepSignedIn: v),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    '保持登录状态（${ctrl.encryptionBackend.toUpperCase()} 加密）',
                    style: TextStyle(color: c.textPrimary, fontSize: 13),
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '写入策略',
                      style: TextStyle(color: c.textSecondary, fontSize: 12.5),
                    ),
                    _SegmentButton(
                      label: '实时写入云端',
                      active: st.writeMode == 'realtime',
                      onTap: busy
                          ? null
                          : () => ctrl.syncUpdatePreferences(
                                writeMode: 'realtime',
                              ),
                    ),
                    _SegmentButton(
                      label: '仅本地修改',
                      active: st.writeMode == 'local-only',
                      onTap: busy
                          ? null
                          : () => ctrl.syncUpdatePreferences(
                                writeMode: 'local-only',
                              ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                OutlinedButton.icon(
                  onPressed: busy ? null : ctrl.syncLogout,
                  icon: const Icon(LucideIcons.logOut, size: 14),
                  label: const Text('退出登录'),
                ),
              ],
            ),
    );
  }

  Widget _buildVaultCard(
    OrbitColorTokens c,
    SyncStatusModel st,
    bool busy,
    int savedPasswordCount,
  ) {
    final ctrl = widget.controller;
    return _SyncCard(
      icon: st.vaultUnlocked ? LucideIcons.lockOpen : LucideIcons.lock,
      title: '零知识保管库与云端密码同步',
      child: !st.signedIn
          ? Text(
              '请先在左侧登录同步账号，随后可创建或解锁端到端加密保管库并开启 SSH 密码同步。',
              style: TextStyle(color: c.textMuted, fontSize: 12.5),
            )
          : !st.vaultConfigured
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '首次启用同步需要设置独立的“保管库主密码”。主密码仅在本地经 Argon2id 派生加密密钥，永不上传服务器。',
                      style: TextStyle(color: c.textSecondary, fontSize: 12.5),
                    ),
                    const SizedBox(height: 12),
                    OrbitDialogField(
                      label: '保管库主密码（至少 8 位）',
                      controller: _masterPasswordCtrl,
                      hint: '输入保管库主密码',
                      prefixIcon: LucideIcons.shield,
                      obscure: true,
                    ),
                    const SizedBox(height: 12),
                    OrbitDialogField(
                      label: '确认保管库主密码',
                      controller: _confirmMasterPasswordCtrl,
                      hint: '再次输入主密码',
                      prefixIcon: LucideIcons.shieldCheck,
                      obscure: true,
                      onSubmitted: (_) => _submitCreateVault(),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        onPressed: busy ? null : _submitCreateVault,
                        icon: const Icon(LucideIcons.shieldCheck, size: 14),
                        label: const Text('创建加密保管库并生成恢复密钥'),
                      ),
                    ),
                  ],
                )
              : !st.vaultUnlocked
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            _SegmentButton(
                              label: '主密码解锁',
                              active: _vaultMode == 'unlock',
                              onTap: () =>
                                  setState(() => _vaultMode = 'unlock'),
                            ),
                            const SizedBox(width: 8),
                            _SegmentButton(
                              label: '恢复密钥解锁',
                              active: _vaultMode == 'recover',
                              onTap: () =>
                                  setState(() => _vaultMode = 'recover'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        if (_vaultMode == 'unlock') ...[
                          OrbitDialogField(
                            label: '输入保管库主密码（密钥版本 v${st.keyVersion}）',
                            controller: _masterPasswordCtrl,
                            hint: '输入保管库主密码',
                            prefixIcon: LucideIcons.lock,
                            obscure: true,
                            onSubmitted: (_) => _submitUnlockVault(),
                          ),
                          const SizedBox(height: 12),
                          SizedBox(
                            width: double.infinity,
                            child: ElevatedButton.icon(
                              onPressed: busy ? null : _submitUnlockVault,
                              icon: const Icon(LucideIcons.lockOpen, size: 14),
                              label: const Text('解锁保管库并拉取云端数据'),
                            ),
                          ),
                        ] else ...[
                          OrbitDialogField(
                            label: '恢复密钥（SPM1-...）',
                            controller: _recoveryKeyCtrl,
                            hint: 'SPM1-XXXX...-XXXXXXXXXXXX',
                            prefixIcon: LucideIcons.keyRound,
                            mono: true,
                          ),
                          const SizedBox(height: 12),
                          OrbitDialogField(
                            label: '重置新保管库主密码（可选，至少 8 位）',
                            controller: _resetMasterPasswordCtrl,
                            hint: '留空则保持原主密码',
                            prefixIcon: LucideIcons.shield,
                            obscure: true,
                            onChanged: (_) => setState(() {}),
                          ),
                          if (_resetMasterPasswordCtrl.text.isNotEmpty) ...[
                            const SizedBox(height: 12),
                            OrbitDialogField(
                              label: '当前账号登录密码（重置主密码需身份校验）',
                              controller: _recoverAccountPasswordCtrl,
                              hint: '输入账号登录密码',
                              prefixIcon: LucideIcons.lock,
                              obscure: true,
                            ),
                          ],
                          const SizedBox(height: 12),
                          SizedBox(
                            width: double.infinity,
                            child: ElevatedButton.icon(
                              onPressed: busy ? null : _submitRecoverVault,
                              icon: const Icon(LucideIcons.keyRound, size: 14),
                              label: const Text('使用恢复密钥解锁'),
                            ),
                          ),
                        ],
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _MetaRow('保管库 ID', st.vaultId ?? '—'),
                        _MetaRow(
                          '密钥版本',
                          'v${st.keyVersion} (AES-256-GCM + Argon2id)',
                        ),
                        const SizedBox(height: 10),
                        // Cloud Password Sync Highlight Box
                        AnimatedContainer(
                          duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                          curve: OrbitMotion.out,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: st.syncPasswords
                                ? c.accentPrimarySoft
                                : c.appBg,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: st.syncPasswords
                                  ? c.accentPrimaryRing
                                  : c.borderControl,
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    LucideIcons.keyRound,
                                    size: 16,
                                    color: st.syncPasswords
                                        ? c.accentPrimary
                                        : c.textSecondary,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      '云端加密同步 SSH 密码',
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  Switch(
                                    value: st.syncPasswords && !_showRotateBox,
                                    onChanged:
                                        busy ? null : _handlePasswordSyncToggle,
                                  ),
                                ],
                              ),
                              Text(
                                st.syncPasswords
                                    ? '已开启：当前本地已保存的 $savedPasswordCount 个 SSH 密码会端到端加密后随主机同步到其他设备；拉取到新设备后自动经系统原生加密入库。'
                                    : '未开启：仅同步主机地址、用户名与分组，SSH 密码仅保留在本机安全存储。开启后会立即加密上传当前保存的 $savedPasswordCount 个密码。',
                                style: TextStyle(
                                  color: c.textSecondary,
                                  fontSize: 12,
                                ),
                              ),
                              AnimatedSize(
                                duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                                curve: OrbitMotion.out,
                                alignment: Alignment.topCenter,
                                child: _showRotateBox
                                    ? Padding(
                                        padding: const EdgeInsets.only(top: 12),
                                        child: Container(
                                          padding: const EdgeInsets.all(10),
                                          decoration: BoxDecoration(
                                            color: c.surface1,
                                            borderRadius:
                                                BorderRadius.circular(5),
                                            border: Border.all(
                                              color: c.warning
                                                  .withValues(alpha: 0.5),
                                            ),
                                          ),
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                '关闭密码同步将触发保管库密钥轮换（v${st.keyVersion} → v${st.keyVersion + 1}），生成全新 Vault Key 与恢复密钥，并向云端上传剥离密码后的密文文档（本地已存密码不受影响）。',
                                                style: TextStyle(
                                                  color: c.warning,
                                                  fontSize: 12,
                                                ),
                                              ),
                                              const SizedBox(height: 10),
                                              OrbitDialogField(
                                                label: '当前账号登录密码',
                                                controller:
                                                    _rotateAccountPasswordCtrl,
                                                hint: '用于服务端身份校验',
                                                prefixIcon: LucideIcons.lock,
                                                obscure: true,
                                                onChanged: (_) =>
                                                    setState(() {}),
                                              ),
                                              const SizedBox(height: 10),
                                              OrbitDialogField(
                                                label: '保管库主密码（至少 8 位）',
                                                controller:
                                                    _rotateMasterPasswordCtrl,
                                                hint: '用于加密新密钥',
                                                prefixIcon: LucideIcons.shield,
                                                obscure: true,
                                                onChanged: (_) =>
                                                    setState(() {}),
                                              ),
                                              const SizedBox(height: 10),
                                              Row(
                                                children: [
                                                  ElevatedButton(
                                                    onPressed: (busy ||
                                                            _rotateAccountPasswordCtrl
                                                                .text.isEmpty ||
                                                            _rotateMasterPasswordCtrl
                                                                    .text
                                                                    .length <
                                                                8)
                                                        ? null
                                                        : _confirmDisablePasswordSync,
                                                    style: ElevatedButton
                                                        .styleFrom(
                                                      backgroundColor:
                                                          c.warning,
                                                      foregroundColor:
                                                          c.textOnAccent,
                                                      disabledBackgroundColor:
                                                          c.surface2,
                                                      disabledForegroundColor:
                                                          c.textDisabled,
                                                    ),
                                                    child: const Text(
                                                      '确认关闭并轮换密钥',
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  TextButton(
                                                    onPressed: () => setState(
                                                      () => _showRotateBox =
                                                          false,
                                                    ),
                                                    child: const Text('取消'),
                                                  ),
                                                ],
                                              ),
                                            ],
                                          ),
                                        ),
                                      )
                                    : const SizedBox.shrink(),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 10),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              LucideIcons.shieldCheck,
                              size: 14,
                              color: c.accentSecondary,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                '${st.keySyncReason.isNotEmpty ? st.keySyncReason : '桌面端通过 OpenSSH Agent 管理私钥，不上传私钥。'} · 本机凭据保护：${ctrl.encryptionAvailable ? ctrl.encryptionBackend.toUpperCase() : '不可用'}',
                                style: TextStyle(
                                  color: c.textMuted,
                                  fontSize: 11.5,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          onPressed: busy ? null : ctrl.syncLockVault,
                          icon: const Icon(LucideIcons.lock, size: 14),
                          label: const Text('立即锁定保管库'),
                        ),
                      ],
                    ),
    );
  }

  Widget _buildConflictSection(
    OrbitColorTokens c,
    List<SyncConflictModel> conflicts,
    bool busy,
  ) {
    final allChosen =
        conflicts.every((item) => _conflictChoices.containsKey(item.id));
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.surface1,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: c.error.withValues(alpha: 0.55)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(LucideIcons.gitCompare, size: 16, color: c.error),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '检测到 ${conflicts.length} 项并发修改冲突，请逐项选择保留本地或使用云端版本',
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              ElevatedButton.icon(
                onPressed: (busy || !allChosen)
                    ? null
                    : () => widget.controller.syncResolveConflicts(
                          conflicts
                              .map((e) => {
                                    'conflictId': e.id,
                                    'choice':
                                        _conflictChoices[e.id] ?? 'local',
                                  })
                              .toList(),
                        ),
                icon: const Icon(LucideIcons.check, size: 14),
                label: const Text('应用并同步'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          for (final item in conflicts) ...[
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: c.appBg,
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: c.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: c.surface2,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: c.borderControl),
                        ),
                        child: Text(
                          _entityLabel(item.entityType),
                          style: TextStyle(color: c.accentPrimary, fontSize: 11),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        item.entityName,
                        style: TextStyle(
                          color: c.textPrimary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        item.fieldLabel,
                        style: TextStyle(color: c.textMuted, fontSize: 12),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: _ChoiceTile(
                          label: '保留本地：${item.localDisplay}',
                          selected: _conflictChoices[item.id] == 'local',
                          onTap: () =>
                              setState(() => _conflictChoices[item.id] = 'local'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _ChoiceTile(
                          label: '使用云端：${item.remoteDisplay}',
                          selected: _conflictChoices[item.id] == 'remote',
                          onTap: () => setState(
                            () => _conflictChoices[item.id] = 'remote',
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildManageSection(
    OrbitColorTokens c,
    SyncStatusModel st,
    bool busy,
  ) {
    final ctrl = widget.controller;
    return Container(
      width: double.infinity,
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
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _SegmentButton(
                label: '已登录设备 (${ctrl.syncDevices.length})',
                active: _manageTab == 'devices',
                onTap: () {
                  setState(() => _manageTab = 'devices');
                  ctrl.loadSyncManageData();
                },
              ),
              _SegmentButton(
                label: '历史快照 (${ctrl.syncRevisions.length})',
                active: _manageTab == 'revisions',
                onTap: () {
                  setState(() => _manageTab = 'revisions');
                  ctrl.loadSyncManageData();
                },
              ),
              OutlinedButton.icon(
                onPressed:
                    ctrl.syncManageLoading ? null : ctrl.loadSyncManageData,
                icon: ctrl.syncManageLoading
                    ? const OrbitMini3dIndicator(size: 13)
                    : const Icon(LucideIcons.refreshCw, size: 13),
                label: const Text('刷新'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (ctrl.syncManageLoading &&
              ((_manageTab == 'devices' && ctrl.syncDevices.isEmpty) ||
                  (_manageTab != 'devices' && ctrl.syncRevisions.isEmpty)))
            const Center(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Orbit3dLoadingIndicator(
                  key: ValueKey('sync-manage-loading-3d'),
                  size: 100,
                  label: '正在加载同步记录...',
                ),
              ),
            )
          else if (_manageTab == 'devices')
            ctrl.syncDevices.isEmpty
                ? Text(
                    '暂无设备记录',
                    style: TextStyle(color: c.textMuted, fontSize: 12.5),
                  )
                : Column(
                    children: [
                      for (final dev in ctrl.syncDevices)
                        Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 9,
                          ),
                          decoration: BoxDecoration(
                            color: c.appBg,
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(color: c.border),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                LucideIcons.laptop,
                                size: 15,
                                color: c.accentPrimary,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '${dev.name}${dev.current ? '（当前设备）' : ''}',
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                    Text(
                                      '${dev.platform} · v${dev.appVersion} · 最近活跃 ${_formatIso(dev.lastSeenAt)}',
                                      style: TextStyle(
                                        color: c.textMuted,
                                        fontSize: 11.5,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              OutlinedButton(
                                onPressed: busy
                                    ? null
                                    : () => dev.current
                                        ? ctrl.syncLogout()
                                        : ctrl.syncRevokeDevice(dev.id),
                                child: Text(dev.current ? '退出登录' : '吊销会话'),
                              ),
                            ],
                          ),
                        ),
                    ],
                  )
          else
            ctrl.syncRevisions.isEmpty
                ? Text(
                    '暂无历史快照',
                    style: TextStyle(color: c.textMuted, fontSize: 12.5),
                  )
                : Column(
                    children: [
                      for (final rev in ctrl.syncRevisions)
                        Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 9,
                          ),
                          decoration: BoxDecoration(
                            color: c.appBg,
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(color: c.border),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                LucideIcons.history,
                                size: 15,
                                color: c.accentSecondary,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'rev-${rev.revision} (密钥 v${rev.keyVersion})',
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                    Text(
                                      '${_formatIso(rev.createdAt)}${rev.createdByDeviceName != null ? ' · 设备 ${rev.createdByDeviceName}' : ''}',
                                      style: TextStyle(
                                        color: c.textMuted,
                                        fontSize: 11.5,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              OutlinedButton(
                                onPressed: (busy || !st.vaultUnlocked)
                                    ? null
                                    : () =>
                                        ctrl.syncRestoreRevision(rev.revision),
                                child: const Text('恢复此版本'),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
        ],
      ),
    );
  }

  String _entityLabel(String type) {
    switch (type) {
      case 'server':
        return 'SSH 主机';
      case 'group':
        return '分组';
      case 'tunnel':
        return '隧道';
      case 'preferences':
        return '同步偏好';
      default:
        return type;
    }
  }

  String _formatIso(String iso) {
    final dt = DateTime.tryParse(iso)?.toLocal();
    if (dt == null) return iso;
    String pad(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}-${pad(dt.month)}-${pad(dt.day)} ${pad(dt.hour)}:${pad(dt.minute)}:${pad(dt.second)}';
  }
}

class _SyncCard extends StatelessWidget {
  const _SyncCard({
    required this.icon,
    required this.title,
    required this.child,
  });

  final IconData icon;
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.surface1,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: c.border),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: c.accentPrimarySoft,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: c.accentPrimaryRing),
                  ),
                  child: Icon(icon, size: 15, color: c.accentPrimary),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            child,
          ],
        ),
      ),
    );
  }
}

class _BannerBox extends StatelessWidget {
  const _BannerBox({
    required this.color,
    required this.icon,
    required this.title,
    required this.body,
    this.trailing,
  });

  final Color color;
  final IconData icon;
  final String title;
  final String body;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: color,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  body,
                  style: TextStyle(color: c.textPrimary, fontSize: 12),
                ),
              ],
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

class _MetaRow extends StatelessWidget {
  const _MetaRow(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          SizedBox(
            width: 78,
            child: Text(
              label,
              style: TextStyle(color: c.textMuted, fontSize: 12),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: TextStyle(color: c.textPrimary, fontSize: 12.5),
            ),
          ),
        ],
      ),
    );
  }
}

class _SegmentButton extends StatelessWidget {
  const _SegmentButton({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return OrbitSegmentButton(
      label: label,
      active: active,
      onTap: onTap,
    );
  }
}

class _ChoiceTile extends StatefulWidget {
  const _ChoiceTile({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_ChoiceTile> createState() => _ChoiceTileState();
}

class _ChoiceTileState extends State<_ChoiceTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: widget.selected
                ? c.accentPrimarySoft
                : (_hovered ? c.surface2 : c.surface1),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: widget.selected
                  ? c.accentPrimary
                  : (_hovered ? c.accentPrimaryRing : c.borderControl),
            ),
          ),
          child: Row(
            children: [
              Icon(
                widget.selected ? LucideIcons.circleCheck : LucideIcons.circle,
                size: 13.5,
                color: widget.selected ? c.accentPrimary : c.textMuted,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  widget.label,
                  style: TextStyle(
                    color: widget.selected ? c.textPrimary : c.textSecondary,
                    fontSize: 12,
                    fontWeight:
                        widget.selected ? FontWeight.w600 : FontWeight.w400,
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
