import 'dart:async';

import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../l10n/strings.dart';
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
  OrbitStrings get _s => widget.controller.strings;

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
        h != '[::1]' &&
        !h.endsWith('.localhost');
  }

  String _phaseLabel(String phase) {
    switch (phase) {
      case 'synced':
        return _s.t('sync.phase.synced');
      case 'syncing':
        return _s.t('sync.phase.syncing');
      case 'vault-locked':
        return _s.t('sync.phase.vaultLocked');
      case 'signed-out':
        return _s.t('sync.phase.signedOut');
      case 'conflict':
        return _s.t('sync.phase.conflict');
      case 'offline':
        return _s.t('sync.phase.offline');
      case 'read-only-schema':
        return _s.t('sync.phase.readOnly');
      case 'error':
        return _s.t('sync.phase.error');
      default:
        return _s.t('sync.phase.unconfigured');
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
      widget.controller.syncActionError = _s.t('sync.errVaultPasswordTooShort');
      setState(() {});
      return;
    }
    if (pw != confirm) {
      widget.controller.syncActionError = _s.t('sync.errVaultPasswordMismatch');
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
    widget.controller.showNotice(_s.t('sync.recoveryKeyCopied'));
  }

  Future<void> _probeServerMeta() async {
    final url = _serverUrlCtrl.text.trim();
    if (url.isEmpty) return;
    await widget.controller.fetchSyncServerMeta(
      url,
      allowInsecureHttp: _allowInsecureHttp,
      silent: false,
    );
  }

  Future<void> _showRenameDeviceDialog(SyncDeviceModel dev) async {
    final nameCtrl = TextEditingController(text: dev.name);
    String? err;
    try {
      await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.orbit;
            return OrbitDialogShell(
              icon: LucideIcons.pencil,
              title: _s.t('sync.renameDevice'),
              subtitle: '${dev.platform} · v${dev.appVersion}',
              maxWidth: 420,
              onClose: () => Navigator.of(ctx).pop(),
              body: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OrbitDialogField(
                    label: _s.t('sync.deviceName'),
                    controller: nameCtrl,
                    hint: _s.t('sync.deviceNameHint'),
                    prefixIcon: LucideIcons.laptop,
                    autofocus: true,
                    required: true,
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                OutlinedButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(_s.t('sync.cancel')),
                ),
                ElevatedButton(
                  onPressed: () async {
                    final next = nameCtrl.text.trim();
                    if (next.isEmpty) {
                      setDialogState(() => err = _s.t('sync.errDeviceNameEmpty'));
                      return;
                    }
                    final ok = await widget.controller.syncRenameDevice(dev.id, next);
                    if (ok && ctx.mounted) {
                      Navigator.of(ctx).pop();
                    } else if (ctx.mounted) {
                      setDialogState(() => err = widget.controller.syncActionError);
                    }
                  },
                  child: Text(_s.t('sync.saveName')),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      nameCtrl.dispose();
    }
  }

  Future<void> _showChangePasswordDialog() async {
    final curCtrl = TextEditingController();
    final nextCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    String? err;
    try {
      await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.orbit;
            return OrbitDialogShell(
              icon: LucideIcons.keyRound,
              title: _s.t('sync.changePasswordTitle'),
              subtitle: _s.t('sync.changePasswordSubtitle'),
              maxWidth: 440,
              onClose: () => Navigator.of(ctx).pop(),
              body: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OrbitDialogField(
                    label: _s.t('sync.currentPassword'),
                    controller: curCtrl,
                    hint: _s.t('sync.currentPasswordHint'),
                    prefixIcon: LucideIcons.lock,
                    obscure: true,
                    autofocus: true,
                    required: true,
                  ),
                  const SizedBox(height: 10),
                  OrbitDialogField(
                    label: _s.t('sync.newPasswordLabel'),
                    controller: nextCtrl,
                    hint: _s.t('sync.newPasswordHint'),
                    prefixIcon: LucideIcons.shield,
                    obscure: true,
                    required: true,
                  ),
                  const SizedBox(height: 10),
                  OrbitDialogField(
                    label: _s.t('sync.confirmPasswordLabel'),
                    controller: confirmCtrl,
                    hint: _s.t('sync.confirmPasswordHint'),
                    prefixIcon: LucideIcons.shieldCheck,
                    obscure: true,
                    required: true,
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                OutlinedButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(_s.t('sync.cancel')),
                ),
                ElevatedButton(
                  onPressed: () async {
                    if (curCtrl.text.isEmpty) {
                      setDialogState(() => err = _s.t('sync.errCurrentPasswordRequired'));
                      return;
                    }
                    if (nextCtrl.text.length < 10) {
                      setDialogState(() => err = _s.t('sync.errNewPasswordTooShort'));
                      return;
                    }
                    if (nextCtrl.text != confirmCtrl.text) {
                      setDialogState(() => err = _s.t('sync.errNewPasswordMismatch'));
                      return;
                    }
                    final ok = await widget.controller.syncChangePassword(
                      currentPassword: curCtrl.text,
                      newPassword: nextCtrl.text,
                    );
                    if (ok && ctx.mounted) {
                      Navigator.of(ctx).pop();
                    } else if (ctx.mounted) {
                      setDialogState(() => err = widget.controller.syncActionError);
                    }
                  },
                  child: Text(_s.t('sync.confirmChange')),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      curCtrl.dispose();
      nextCtrl.dispose();
      confirmCtrl.dispose();
    }
  }

  Future<void> _showLogoutAllConfirmDialog() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_s.t('sync.logoutAllTitle')),
        content: Text(_s.t('sync.logoutAllBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(_s.t('sync.cancel')),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(_s.t('sync.confirmLogoutAll')),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await widget.controller.syncLogoutAll();
    }
  }

  Future<void> _showDeleteAccountDialog() async {
    final pwCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    String? err;
    try {
      await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.orbit;
            return OrbitDialogShell(
              icon: LucideIcons.trash2,
              title: _s.t('sync.deleteAccountTitle'),
              subtitle: _s.t('sync.deleteAccountSubtitle'),
              maxWidth: 440,
              onClose: () => Navigator.of(ctx).pop(),
              body: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OrbitDialogField(
                    label: _s.t('sync.accountPassword'),
                    controller: pwCtrl,
                    hint: _s.t('sync.accountPasswordHint'),
                    prefixIcon: LucideIcons.lock,
                    obscure: true,
                    autofocus: true,
                    required: true,
                  ),
                  const SizedBox(height: 10),
                  OrbitDialogField(
                    label: _s.t('sync.deleteConfirmWordLabel'),
                    controller: confirmCtrl,
                    hint: 'DELETE',
                    prefixIcon: LucideIcons.triangleAlert,
                    mono: true,
                    required: true,
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                OutlinedButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(_s.t('sync.cancel')),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: c.error,
                    foregroundColor: Colors.white,
                  ),
                  onPressed: () async {
                    if (pwCtrl.text.isEmpty) {
                      setDialogState(() => err = _s.t('sync.errAccountPasswordRequired'));
                      return;
                    }
                    if (confirmCtrl.text.trim() != 'DELETE') {
                      setDialogState(() => err = _s.t('sync.errDeleteConfirmWord'));
                      return;
                    }
                    final ok = await widget.controller.syncDeleteAccount(
                      currentPassword: pwCtrl.text,
                      confirmation: confirmCtrl.text.trim(),
                    );
                    if (ok && ctx.mounted) {
                      Navigator.of(ctx).pop();
                    } else if (ctx.mounted) {
                      setDialogState(() => err = widget.controller.syncActionError);
                    }
                  },
                  child: Text(_s.t('sync.confirmDeleteAccount')),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      pwCtrl.dispose();
      confirmCtrl.dispose();
    }
  }

  Future<void> _showChangeVaultPasswordDialog() async {
    final accountPwCtrl = TextEditingController();
    final masterPwCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    String? err;
    try {
      await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.orbit;
            return OrbitDialogShell(
              icon: LucideIcons.shield,
              title: _s.t('sync.changeVaultPasswordTitle'),
              subtitle: _s.t('sync.changeVaultPasswordSubtitle'),
              maxWidth: 440,
              onClose: () => Navigator.of(ctx).pop(),
              body: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OrbitDialogField(
                    label: _s.t('sync.accountPassword'),
                    controller: accountPwCtrl,
                    hint: _s.t('sync.forServerAuth'),
                    prefixIcon: LucideIcons.lock,
                    obscure: true,
                    autofocus: true,
                    required: true,
                  ),
                  const SizedBox(height: 10),
                  OrbitDialogField(
                    label: _s.t('sync.newVaultPasswordLabel'),
                    controller: masterPwCtrl,
                    hint: _s.t('sync.newVaultPasswordHint'),
                    prefixIcon: LucideIcons.shield,
                    obscure: true,
                    required: true,
                  ),
                  const SizedBox(height: 10),
                  OrbitDialogField(
                    label: _s.t('sync.confirmNewVaultPasswordLabel'),
                    controller: confirmCtrl,
                    hint: _s.t('sync.confirmNewVaultPasswordHint'),
                    prefixIcon: LucideIcons.shieldCheck,
                    obscure: true,
                    required: true,
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                OutlinedButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(_s.t('sync.cancel')),
                ),
                ElevatedButton(
                  onPressed: () async {
                    if (accountPwCtrl.text.isEmpty) {
                      setDialogState(() => err = _s.t('sync.errAccountPasswordRequired'));
                      return;
                    }
                    if (masterPwCtrl.text.length < 8) {
                      setDialogState(() => err = _s.t('sync.errNewVaultPasswordTooShort'));
                      return;
                    }
                    if (masterPwCtrl.text != confirmCtrl.text) {
                      setDialogState(() => err = _s.t('sync.errNewVaultPasswordMismatch'));
                      return;
                    }
                    final ok = await widget.controller.syncChangeVaultPassword(
                      currentAccountPassword: accountPwCtrl.text,
                      newMasterPassword: masterPwCtrl.text,
                    );
                    if (ok && ctx.mounted) {
                      Navigator.of(ctx).pop();
                    } else if (ctx.mounted) {
                      setDialogState(() => err = widget.controller.syncActionError);
                    }
                  },
                  child: Text(_s.t('sync.updateMasterPassword')),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      accountPwCtrl.dispose();
      masterPwCtrl.dispose();
      confirmCtrl.dispose();
    }
  }

  Future<void> _showRotateVaultDialog() async {
    final accountPwCtrl = TextEditingController();
    final masterPwCtrl = TextEditingController();
    String? err;
    final st = widget.controller.syncStatus;
    try {
      await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.orbit;
            return OrbitDialogShell(
              icon: LucideIcons.refreshCcw,
              title: _s.t('sync.rotateVaultKeyTitle').replaceAll('{from}', '${st.keyVersion}').replaceAll('{to}', '${st.keyVersion + 1}'),
              subtitle: _s.t('sync.rotateVaultSubtitle'),
              maxWidth: 440,
              onClose: () => Navigator.of(ctx).pop(),
              body: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OrbitDialogField(
                    label: _s.t('sync.accountPassword'),
                    controller: accountPwCtrl,
                    hint: _s.t('sync.forServerAuth'),
                    prefixIcon: LucideIcons.lock,
                    obscure: true,
                    autofocus: true,
                    required: true,
                  ),
                  const SizedBox(height: 10),
                  OrbitDialogField(
                    label: _s.t('sync.vaultPasswordLabel'),
                    controller: masterPwCtrl,
                    hint: _s.t('sync.wrapNewVaultKeyHint'),
                    prefixIcon: LucideIcons.shield,
                    obscure: true,
                    required: true,
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                OutlinedButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(_s.t('sync.cancel')),
                ),
                ElevatedButton(
                  onPressed: () async {
                    if (accountPwCtrl.text.isEmpty) {
                      setDialogState(() => err = _s.t('sync.errAccountPasswordRequired'));
                      return;
                    }
                    if (masterPwCtrl.text.length < 8) {
                      setDialogState(() => err = _s.t('sync.errVaultPasswordTooShort'));
                      return;
                    }
                    final ok = await widget.controller.syncRotateVault(
                      currentAccountPassword: accountPwCtrl.text,
                      newMasterPassword: masterPwCtrl.text,
                    );
                    if (ok && ctx.mounted) {
                      Navigator.of(ctx).pop();
                    } else if (ctx.mounted) {
                      setDialogState(() => err = widget.controller.syncActionError);
                    }
                  },
                  child: Text(_s.t('sync.confirmRotateKey')),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      accountPwCtrl.dispose();
      masterPwCtrl.dispose();
    }
  }

  Future<void> _showDeleteVaultDialog() async {
    final accountPwCtrl = TextEditingController();
    String? err;
    try {
      await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.orbit;
            return OrbitDialogShell(
              icon: LucideIcons.trash2,
              title: _s.t('sync.deleteVaultTitle'),
              subtitle: _s.t('sync.deleteVaultSubtitle'),
              maxWidth: 440,
              onClose: () => Navigator.of(ctx).pop(),
              body: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OrbitDialogField(
                    label: _s.t('sync.accountPassword'),
                    controller: accountPwCtrl,
                    hint: _s.t('sync.deleteVaultConfirmHint'),
                    prefixIcon: LucideIcons.lock,
                    obscure: true,
                    autofocus: true,
                    required: true,
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 8),
                    Text(err!, style: TextStyle(color: c.error, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                OutlinedButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(_s.t('sync.cancel')),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: c.error,
                    foregroundColor: Colors.white,
                  ),
                  onPressed: () async {
                    if (accountPwCtrl.text.isEmpty) {
                      setDialogState(() => err = _s.t('sync.errAccountPasswordRequired'));
                      return;
                    }
                    final ok = await widget.controller.syncDeleteVault(
                      currentAccountPassword: accountPwCtrl.text,
                    );
                    if (ok && ctx.mounted) {
                      Navigator.of(ctx).pop();
                    } else if (ctx.mounted) {
                      setDialogState(() => err = widget.controller.syncActionError);
                    }
                  },
                  child: Text(_s.t('sync.confirmDeleteVault')),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      accountPwCtrl.dispose();
    }
  }

  Future<void> _showClearRevisionsConfirmDialog() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_s.t('sync.clearRevisionsTitle')),
        content: Text(_s.t('sync.clearRevisionsBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(_s.t('sync.cancel')),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(_s.t('sync.confirmClearRevisions')),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await widget.controller.syncClearRevisions();
    }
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
                                  _s.t('sync.title'),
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
                                  ? _s.t('sync.lastSynced').replaceAll('{at}', _formatIso(st.lastSyncAt!)).replaceAll('{rev}', st.lastRevision?.toString() ?? '0').replaceAll('{pending}', st.pendingChanges ? _s.t('sync.pendingSuffix') : '')
                                  : _s.t('sync.e2eeDescription'),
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
                            st.phase == 'syncing' ? _s.t('sync.phase.syncing') : _s.t('sync.syncNow'),
                          ),
                        )
                      else if (!st.signedIn &&
                          st.phase == 'offline' &&
                          st.serverUrl.isNotEmpty)
                        ElevatedButton.icon(
                          onPressed: busy ? null : ctrl.syncNow,
                          icon: const Icon(LucideIcons.refreshCw, size: 14),
                          label: Text(_s.t('sync.retryConnect')),
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),

                  // Server meta banners (GET /api/v1/meta)
                  if (ctrl.syncServerMeta?.maintenanceMode == true) ...[
                    _BannerBox(
                      color: c.warning,
                      icon: LucideIcons.wrench,
                      title: _s.t('sync.maintenanceTitle'),
                      body: _s.t('sync.maintenanceBody'),
                    ),
                    const SizedBox(height: 12),
                  ],
                  if ((ctrl.syncServerMeta?.clientAnnouncement.trim().isNotEmpty ?? false)) ...[
                    _BannerBox(
                      color: c.accentSecondary,
                      icon: LucideIcons.megaphone,
                      title: _s.t('sync.serverAnnouncement'),
                      body: ctrl.syncServerMeta!.clientAnnouncement.trim(),
                    ),
                    const SizedBox(height: 12),
                  ],

                  // Error banner
                  if (errorMsg != null && errorMsg.isNotEmpty) ...[
                    _BannerBox(
                      color: c.error,
                      icon: LucideIcons.shieldAlert,
                      title: _s.t('sync.noticeTitle'),
                      body: errorMsg,
                      trailing: OrbitIconAction(
                        icon: LucideIcons.x,
                        tooltip: _s.t('sync.noticeTooltip'),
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
                      title: _s.t('sync.readOnlyBannerTitle'),
                      body:
                          _s.t('sync.highSchemaBannerBody').replaceAll('{version}', '${st.remoteSchemaVersion ?? '?'}'),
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
                                  _s.t('sync.recoveryKeyBannerTitle'),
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
                            _s.t('sync.recoveryKeyBannerBody'),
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
                                label: Text(_s.t('sync.copyKey')),
                              ),
                              OutlinedButton(
                                onPressed: ctrl.dismissRecoveryKey,
                                child: Text(_s.t('sync.savedIt')),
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
                            _s.t('sync.scopeSummary').replaceAll('{version}', st.supportedSchemaVersion.toString()).replaceAll('{hosts}', '${ctrl.hosts.length}').replaceAll('{saved}', '$savedPasswordCount').replaceAll('{groups}', '${ctrl.groups.length}').replaceAll('{tunnels}', '${ctrl.tunnels.length}'),
                            style: TextStyle(
                              color: c.textSecondary,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        OutlinedButton(
                          onPressed: () => ctrl.setPage(OrbitPage.hosts),
                          child: Text(_s.t('sync.manageHosts')),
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
      title: _s.t('sync.serverAndAccountTitle'),
      child: !st.signedIn
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    _SegmentButton(
                      label: _s.t('sync.loginExisting'),
                      active: _authMode == 'login',
                      onTap: () => setState(() => _authMode = 'login'),
                    ),
                    const SizedBox(width: 8),
                    _SegmentButton(
                      label: _s.t('sync.registerNew'),
                      active: _authMode == 'register',
                      onTap: () => setState(() => _authMode = 'register'),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: OrbitDialogField(
                        label: _s.t('sync.serverUrlLabel'),
                        controller: _serverUrlCtrl,
                        hint: 'https://sync.example.com',
                        prefixIcon: LucideIcons.globe,
                        mono: true,
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: (busy || _serverUrlCtrl.text.trim().isEmpty)
                          ? null
                          : _probeServerMeta,
                      icon: const Icon(LucideIcons.radar, size: 13.5),
                      label: Text(_s.t('sync.probe')),
                    ),
                  ],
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
                                      _s.t('sync.insecureWarnTitle'),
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
                                  _s.t('sync.insecureWarnBody'),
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
                                      _s.t('sync.insecureAck'),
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
                  label: _s.t('sync.emailLabel'),
                  controller: _emailCtrl,
                  hint: 'name@example.com',
                  prefixIcon: LucideIcons.mail,
                ),
                const SizedBox(height: 12),
                OrbitDialogField(
                  label: _authMode == 'register' ? _s.t('sync.passwordRegisterLabel') : _s.t('sync.passwordLabel'),
                  controller: _authPasswordCtrl,
                  hint: _s.t('sync.passwordHint'),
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
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (ctrl.syncServerMeta != null &&
                                  !ctrl.syncServerMeta!.registrationEnabled) ...[
                                _BannerBox(
                                  color: c.warning,
                                  icon: LucideIcons.ban,
                                  title: _s.t('sync.registerClosedTitle'),
                                  body: _s.t('sync.registerClosedBody'),
                                ),
                                const SizedBox(height: 10),
                              ],
                              OrbitDialogField(
                                label: ctrl.syncServerMeta?.invitationRequired == true
                                    ? _s.t('sync.inviteRequired')
                                    : _s.t('sync.inviteOptional'),
                                controller: _inviteCodeCtrl,
                                hint: ctrl.syncServerMeta?.invitationRequired == true
                                    ? _s.t('sync.inviteHint')
                                    : _s.t('sync.invitePlaceholder'),
                                prefixIcon: LucideIcons.ticket,
                                mono: true,
                                required: ctrl.syncServerMeta?.invitationRequired == true,
                              ),
                            ],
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
                    _s.t('sync.rememberEmail'),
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
                        ? _s.t('sync.keepSignedInEncrypted').replaceAll('{backend}', ctrl.encryptionBackend.toUpperCase())
                        : _s.t('sync.keepSignedInUnavailable'),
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
                              Text(_s.t('sync.connecting')),
                            ],
                          )
                        : Text(
                            _authMode == 'register' ? _s.t('sync.registerAndConnect') : _s.t('sync.loginAndConnect'),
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
                    title: _s.t('sync.insecureConnectedTitle'),
                    body: _s.t('sync.insecureConnectedBody'),
                  ),
                  const SizedBox(height: 10),
                ],
                _MetaRow(_s.t('sync.server'), st.serverUrl),
                _MetaRow(_s.t('sync.loginEmail'), st.email),
                _MetaRow(
                  _s.t('sync.currentDevice'),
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
                    _s.t('sync.autoSyncAfterChange'),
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
                    _s.t('sync.keepSignedInBackend').replaceAll('{backend}', ctrl.encryptionBackend.toUpperCase()),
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
                      _s.t('sync.writePolicy'),
                      style: TextStyle(color: c.textSecondary, fontSize: 12.5),
                    ),
                    _SegmentButton(
                      label: _s.t('sync.writeRealtime'),
                      active: st.writeMode == 'realtime',
                      onTap: busy
                          ? null
                          : () => ctrl.syncUpdatePreferences(
                                writeMode: 'realtime',
                              ),
                    ),
                    _SegmentButton(
                      label: _s.t('sync.writeLocalOnly'),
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
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: busy ? null : () => ctrl.syncLogout(revokeDevice: true),
                      icon: const Icon(LucideIcons.logOut, size: 14),
                      label: Text(_s.t('sync.signOut')),
                    ),
                    OutlinedButton.icon(
                      onPressed: busy ? null : _showLogoutAllConfirmDialog,
                      icon: const Icon(LucideIcons.monitorOff, size: 14),
                      label: Text(_s.t('sync.signOutAll')),
                    ),
                    OutlinedButton.icon(
                      onPressed: busy ? null : _showChangePasswordDialog,
                      icon: const Icon(LucideIcons.keyRound, size: 14),
                      label: Text(_s.t('sync.changePassword')),
                    ),
                    OutlinedButton.icon(
                      onPressed: busy ? null : _showDeleteAccountDialog,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: c.error,
                        side: BorderSide(color: c.error.withValues(alpha: 0.45)),
                      ),
                      icon: Icon(LucideIcons.trash2, size: 14, color: c.error),
                      label: Text(_s.t('sync.deleteAccount')),
                    ),
                  ],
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
      title: _s.t('sync.vaultTitle'),
      child: !st.signedIn
          ? Text(
              _s.t('sync.vaultLoginHint'),
              style: TextStyle(color: c.textMuted, fontSize: 12.5),
            )
          : !st.vaultConfigured
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _s.t('sync.vaultFirstHint'),
                      style: TextStyle(color: c.textSecondary, fontSize: 12.5),
                    ),
                    const SizedBox(height: 12),
                    OrbitDialogField(
                      label: _s.t('sync.vaultPasswordLabel'),
                      controller: _masterPasswordCtrl,
                      hint: _s.t('sync.vaultPasswordHint'),
                      prefixIcon: LucideIcons.shield,
                      obscure: true,
                    ),
                    const SizedBox(height: 12),
                    OrbitDialogField(
                      label: _s.t('sync.vaultConfirmHint'),
                      controller: _confirmMasterPasswordCtrl,
                      hint: _s.t('sync.vaultConfirmAgainHint'),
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
                        label: Text(_s.t('sync.createVault')),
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
                              label: _s.t('sync.unlockWithPassword'),
                              active: _vaultMode == 'unlock',
                              onTap: () =>
                                  setState(() => _vaultMode = 'unlock'),
                            ),
                            const SizedBox(width: 8),
                            _SegmentButton(
                              label: _s.t('sync.unlockWithRecoveryKey'),
                              active: _vaultMode == 'recover',
                              onTap: () =>
                                  setState(() => _vaultMode = 'recover'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        if (_vaultMode == 'unlock') ...[
                          OrbitDialogField(
                            label: _s.t('sync.vaultPasswordVersionLabel').replaceAll('{version}', '${st.keyVersion}'),
                            controller: _masterPasswordCtrl,
                            hint: _s.t('sync.vaultPasswordHint'),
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
                              label: Text(_s.t('sync.unlockVaultAction')),
                            ),
                          ),
                        ] else ...[
                          OrbitDialogField(
                            label: _s.t('sync.recoveryKeyLabel'),
                            controller: _recoveryKeyCtrl,
                            hint: 'SPM1-XXXX...-XXXXXXXXXXXX',
                            prefixIcon: LucideIcons.keyRound,
                            mono: true,
                          ),
                          const SizedBox(height: 12),
                          OrbitDialogField(
                            label: _s.t('sync.resetVaultPasswordLabel'),
                            controller: _resetMasterPasswordCtrl,
                            hint: _s.t('sync.resetVaultPasswordHint'),
                            prefixIcon: LucideIcons.shield,
                            obscure: true,
                            onChanged: (_) => setState(() {}),
                          ),
                          if (_resetMasterPasswordCtrl.text.isNotEmpty) ...[
                            const SizedBox(height: 12),
                            OrbitDialogField(
                              label: _s.t('sync.resetAccountPasswordLabel'),
                              controller: _recoverAccountPasswordCtrl,
                              hint: _s.t('sync.accountPasswordInputHint'),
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
                              label: Text(_s.t('sync.unlockWithRecoveryKeyAction')),
                            ),
                          ),
                        ],
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _MetaRow(_s.t('sync.vaultId'), st.vaultId ?? '—'),
                        _MetaRow(
                          _s.t('sync.keyVersion'),
                          'v${st.keyVersion} (AES-256-GCM + Argon2id)',
                        ),
                        _MetaRow(
                          _s.t('sync.syncProtocol'),
                          _s.t('sync.protocolDocument').replaceAll('{version}', '${st.supportedSchemaVersion}'),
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
                                      _s.t('sync.syncPasswordsTitle'),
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
                                    ? _s.t('sync.passwordSyncOn').replaceAll('{count}', '$savedPasswordCount')
                                    : _s.t('sync.passwordSyncOff').replaceAll('{count}', '$savedPasswordCount'),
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
                                                _s.t('sync.disablePasswordSyncWarn').replaceAll('{from}', '${st.keyVersion}').replaceAll('{to}', '${st.keyVersion + 1}'),
                                                style: TextStyle(
                                                  color: c.warning,
                                                  fontSize: 12,
                                                ),
                                              ),
                                              const SizedBox(height: 10),
                                              OrbitDialogField(
                                                label: _s.t('sync.accountPassword'),
                                                controller:
                                                    _rotateAccountPasswordCtrl,
                                                hint: _s.t('sync.forServerAuth'),
                                                prefixIcon: LucideIcons.lock,
                                                obscure: true,
                                                onChanged: (_) =>
                                                    setState(() {}),
                                              ),
                                              const SizedBox(height: 10),
                                              OrbitDialogField(
                                                label: _s.t('sync.vaultPasswordLabel'),
                                                controller:
                                                    _rotateMasterPasswordCtrl,
                                                hint: _s.t('sync.wrapVaultKeyHint'),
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
                                                    child: Text(
                                                      _s.t('sync.confirmDisablePasswordSync'),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  TextButton(
                                                    onPressed: () => setState(
                                                      () => _showRotateBox =
                                                          false,
                                                    ),
                                                    child: Text(_s.t('sync.cancel')),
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
                                '${st.keySyncReason.isNotEmpty ? st.keySyncReason : _s.t('sync.desktopAgentKeyNote')}${_s.t('sync.localCredProtection').replaceAll('{backend}', ctrl.encryptionAvailable ? ctrl.encryptionBackend.toUpperCase() : _s.t('sync.unavailable'))}',
                                style: TextStyle(
                                  color: c.textMuted,
                                  fontSize: 11.5,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            OutlinedButton.icon(
                              onPressed: busy ? null : ctrl.syncLockVault,
                              icon: const Icon(LucideIcons.lock, size: 14),
                              label: Text(_s.t('sync.lockNow')),
                            ),
                            OutlinedButton.icon(
                              onPressed: busy ? null : _showChangeVaultPasswordDialog,
                              icon: const Icon(LucideIcons.shield, size: 14),
                              label: Text(_s.t('sync.changeMasterPassword')),
                            ),
                            OutlinedButton.icon(
                              onPressed: busy ? null : _showRotateVaultDialog,
                              icon: const Icon(LucideIcons.refreshCcw, size: 14),
                              label: Text(_s.t('sync.rotateKey')),
                            ),
                            OutlinedButton.icon(
                              onPressed: busy ? null : _showDeleteVaultDialog,
                              style: OutlinedButton.styleFrom(
                                foregroundColor: c.error,
                                side: BorderSide(color: c.error.withValues(alpha: 0.45)),
                              ),
                              icon: Icon(LucideIcons.trash2, size: 14, color: c.error),
                              label: Text(_s.t('sync.deleteCloudVault')),
                            ),
                          ],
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
                  _s.t('sync.conflictBanner').replaceAll('{count}', '${conflicts.length}'),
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
                label: Text(_s.t('sync.applyAndSync')),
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
                          label: _s.t('sync.keepLocal').replaceAll('{name}', item.localDisplay),
                          selected: _conflictChoices[item.id] == 'local',
                          onTap: () =>
                              setState(() => _conflictChoices[item.id] = 'local'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _ChoiceTile(
                          label: _s.t('sync.useCloud').replaceAll('{name}', item.remoteDisplay),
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
                label: _s.t('sync.devicesTab').replaceAll('{count}', '${ctrl.syncDevices.length}'),
                active: _manageTab == 'devices',
                onTap: () {
                  setState(() => _manageTab = 'devices');
                  ctrl.loadSyncManageData();
                },
              ),
              _SegmentButton(
                label: _s.t('sync.revisionsTab').replaceAll('{count}', '${ctrl.syncRevisions.length}'),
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
                label: Text(_s.t('sync.refresh')),
              ),
              if (_manageTab == 'revisions' && ctrl.syncRevisions.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: busy ? null : _showClearRevisionsConfirmDialog,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: c.error,
                    side: BorderSide(color: c.error.withValues(alpha: 0.45)),
                  ),
                  icon: Icon(LucideIcons.trash2, size: 13, color: c.error),
                  label: Text(_s.t('sync.clearHistory')),
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (ctrl.syncManageLoading &&
              ((_manageTab == 'devices' && ctrl.syncDevices.isEmpty) ||
                  (_manageTab != 'devices' && ctrl.syncRevisions.isEmpty)))
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Orbit3dLoadingIndicator(
                  key: const ValueKey('sync-manage-loading-3d'),
                  size: 100,
                  label: _s.t('sync.loadingManage'),
                ),
              ),
            )
          else if (_manageTab == 'devices')
            ctrl.syncDevices.isEmpty
                ? Text(
                    _s.t('sync.noDevices'),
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
                                      '${dev.name}${dev.current ? _s.t('sync.currentDeviceSuffix') : ''}',
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                    Text(
                                      _s.t('sync.deviceMeta').replaceAll('{platform}', dev.platform).replaceAll('{version}', dev.appVersion).replaceAll('{at}', _formatIso(dev.lastSeenAt)),
                                      style: TextStyle(
                                        color: c.textMuted,
                                        fontSize: 11.5,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                icon: Icon(
                                  LucideIcons.pencil,
                                  size: 15,
                                  color: busy ? c.textMuted : c.textSecondary,
                                ),
                                tooltip: _s.t('sync.renameDevice'),
                                visualDensity: VisualDensity.compact,
                                onPressed: busy
                                    ? null
                                    : () => _showRenameDeviceDialog(dev),
                              ),
                              const SizedBox(width: 4),
                              OutlinedButton(
                                onPressed: busy
                                    ? null
                                    : () => dev.current
                                        ? ctrl.syncLogout(revokeDevice: true)
                                        : ctrl.syncRevokeDevice(dev.id),
                                child: Text(dev.current ? _s.t('sync.signOut') : _s.t('sync.revokeSession')),
                              ),
                            ],
                          ),
                        ),
                    ],
                  )
          else
            ctrl.syncRevisions.isEmpty
                ? Text(
                    _s.t('sync.noRevisions'),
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
                                      _s.t('sync.revisionMeta').replaceAll('{revision}', rev.revision.toString()).replaceAll('{schema}', rev.schemaVersion.toString()).replaceAll('{key}', rev.keyVersion.toString()),
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                    Text(
                                      '${_formatIso(rev.createdAt)}${rev.createdByDeviceName != null ? _s.t('sync.revisionDeviceSuffix').replaceAll('{name}', rev.createdByDeviceName!) : ''}',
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
                                child: Text(_s.t('sync.restoreRevision')),
                              ),
                            ],
                          ),
                        ),
                      if (ctrl.syncRevisionsHasMore)
                        Align(
                          alignment: Alignment.center,
                          child: Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: OutlinedButton.icon(
                              onPressed: ctrl.syncRevisionsLoadingMore
                                  ? null
                                  : ctrl.loadMoreSyncRevisions,
                              icon: ctrl.syncRevisionsLoadingMore
                                  ? const OrbitMini3dIndicator(size: 13)
                                  : const Icon(LucideIcons.chevronsDown, size: 13.5),
                              label: Text(
                                ctrl.syncRevisionsLoadingMore ? _s.t('sync.loadingMore') : _s.t('sync.loadMoreRevisions'),
                              ),
                            ),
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
        return _s.t('sync.entityHost');
      case 'group':
        return _s.t('sync.entityGroup');
      case 'tunnel':
        return _s.t('sync.entityTunnel');
      case 'preferences':
        return _s.t('sync.entityPrefs');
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
