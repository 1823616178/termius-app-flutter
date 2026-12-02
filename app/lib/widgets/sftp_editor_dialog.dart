import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';
import 'ssh_connecting_3d.dart';

const _binaryArchiveExts = <String>{
  'zip',
  'tar',
  'gz',
  'tgz',
  'bz2',
  'xz',
  'zst',
  '7z',
  'rar',
  'iso',
  'dmg',
  'msi',
  'exe',
  'dll',
  'so',
  'dylib',
  'apk',
  'aab',
  'deb',
  'rpm',
  'mp4',
  'mkv',
  'mov',
  'avi',
  'mp3',
  'flac',
  'wav',
  'ogg',
  'pdf',
  'parquet',
  'sqlite',
  'db',
  'pyc',
  'class',
  'jar',
  'war',
  'woff',
  'woff2',
  'ttf',
  'otf',
};

const _imageExts = <String>{'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp', 'ico'};
const _logLikeExts = <String>{'log', 'out', 'err', 'trace'};

/// Determines whether double-clicking [entry] should open the built-in preview/editor
/// (including tail mode for large logs) rather than triggering a blind download.
bool shouldOpenInPreviewOnDoubleTap(SftpEntryModel entry) {
  if (entry.isDirLike) return false;
  final dot = entry.name.lastIndexOf('.');
  final ext = dot > 0 ? entry.name.substring(dot + 1).toLowerCase() : '';
  if (_imageExts.contains(ext)) {
    return entry.size <= 8 * 1024 * 1024;
  }
  if (_binaryArchiveExts.contains(ext)) {
    return false;
  }
  if (entry.size <= 2 * 1024 * 1024) {
    return true;
  }
  if (_logLikeExts.contains(ext) || entry.name.endsWith('.log')) {
    return true;
  }
  return false;
}

Future<void> openSftpPreviewEditorDialog(
  BuildContext context, {
  required WorkbenchController controller,
  required String sftpSessionId,
  required SftpEntryModel entry,
  required VoidCallback onDownload,
  bool initialTailMode = false,
}) async {
  final autoTail = initialTailMode ||
      (entry.size > 2 * 1024 * 1024 &&
          (_logLikeExts.contains(entry.name.split('.').last.toLowerCase()) ||
              entry.name.endsWith('.log')));
  await showDialog<void>(
    context: context,
    animationStyle: OrbitMotion.animationStyleOf(context),
    barrierDismissible: false,
    builder: (_) => SftpPreviewEditorDialog(
      controller: controller,
      sftpSessionId: sftpSessionId,
      entry: entry,
      initialTailMode: autoTail,
      onDownload: onDownload,
    ),
  );
}

Future<String?> promptSftpTextDialog(
  BuildContext context, {
  required String title,
  required String hint,
  String initialValue = '',
  required String confirmLabel,
  IconData icon = LucideIcons.filePenLine,
  String? subtitle,
  String? fieldLabel,
  bool mono = true,
  bool disallowPathSeparators = true,
}) {
  return showDialog<String>(
    context: context,
    animationStyle: OrbitMotion.animationStyleOf(context),
    builder: (_) => _SftpTextPromptDialog(
      title: title,
      hint: hint,
      initialValue: initialValue,
      confirmLabel: confirmLabel,
      icon: icon,
      subtitle: subtitle,
      fieldLabel: fieldLabel,
      mono: mono,
      disallowPathSeparators: disallowPathSeparators,
    ),
  );
}

class _SftpTextPromptDialog extends StatefulWidget {
  const _SftpTextPromptDialog({
    required this.title,
    required this.hint,
    required this.initialValue,
    required this.confirmLabel,
    required this.icon,
    this.subtitle,
    this.fieldLabel,
    required this.mono,
    required this.disallowPathSeparators,
  });

  final String title;
  final String hint;
  final String initialValue;
  final String confirmLabel;
  final IconData icon;
  final String? subtitle;
  final String? fieldLabel;
  final bool mono;
  final bool disallowPathSeparators;

  @override
  State<_SftpTextPromptDialog> createState() => _SftpTextPromptDialogState();
}

class _SftpTextPromptDialogState extends State<_SftpTextPromptDialog> {
  late final TextEditingController _ctrl;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialValue);
    if (widget.initialValue.isNotEmpty) {
      final dot = widget.initialValue.lastIndexOf('.');
      _ctrl.selection = TextSelection(
        baseOffset: 0,
        extentOffset: dot > 0 ? dot : widget.initialValue.length,
      );
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final v = _ctrl.text.trim();
    if (v.isEmpty) {
      setState(() => _errorText = '名称不能为空');
      return;
    }
    if (widget.disallowPathSeparators && (v.contains('/') || v.contains('\\'))) {
      setState(() => _errorText = '名称不能包含 / 或 \\ 路径分隔符');
      return;
    }
    Navigator.of(context).pop(v);
  }

  @override
  Widget build(BuildContext context) {
    return OrbitDialogShell(
      icon: widget.icon,
      title: widget.title,
      subtitle: widget.subtitle,
      subtitleMono: true,
      maxWidth: 430,
      footerHint: 'Enter 确认 · Esc 取消',
      onClose: () => Navigator.of(context).pop(),
      body: OrbitDialogField(
        label: widget.fieldLabel ?? '名称',
        controller: _ctrl,
        hint: widget.hint,
        prefixIcon: widget.icon,
        required: true,
        mono: widget.mono,
        autofocus: true,
        errorText: _errorText,
        onChanged: (_) {
          if (_errorText != null) setState(() => _errorText = null);
        },
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        ListenableBuilder(
          listenable: _ctrl,
          builder: (_, _) => ElevatedButton(
            onPressed: _ctrl.text.trim().isEmpty ? null : _submit,
            child: Text(widget.confirmLabel),
          ),
        ),
      ],
    );
  }
}

Future<({String linkName, String targetPath})?> promptSftpSymlinkDialog(
  BuildContext context, {
  String initialTarget = '',
  String? currentDir,
}) async {
  final result = await showDialog<({String linkName, String targetPath})>(
    context: context,
    animationStyle: OrbitMotion.animationStyleOf(context),
    builder: (_) => _SftpSymlinkPromptDialog(
      initialTarget: initialTarget,
      currentDir: currentDir,
    ),
  );
  if (result == null || result.linkName.isEmpty || result.targetPath.isEmpty) {
    return null;
  }
  return result;
}

class _SftpSymlinkPromptDialog extends StatefulWidget {
  const _SftpSymlinkPromptDialog({
    required this.initialTarget,
    this.currentDir,
  });

  final String initialTarget;
  final String? currentDir;

  @override
  State<_SftpSymlinkPromptDialog> createState() => _SftpSymlinkPromptDialogState();
}

class _SftpSymlinkPromptDialogState extends State<_SftpSymlinkPromptDialog> {
  final _nameCtrl = TextEditingController();
  late final TextEditingController _targetCtrl;
  late final Listenable _previewListenable;
  String? _nameError;
  String? _targetError;

  @override
  void initState() {
    super.initState();
    _targetCtrl = TextEditingController(text: widget.initialTarget);
    _previewListenable = Listenable.merge([_nameCtrl, _targetCtrl]);
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _targetCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final linkName = _nameCtrl.text.trim();
    final targetPath = _targetCtrl.text.trim();
    String? nextNameErr;
    String? nextTargetErr;
    if (linkName.isEmpty) {
      nextNameErr = '请输入符号链接名称';
    } else if (linkName.contains('/') || linkName.contains('\\')) {
      nextNameErr = '链接名称不能包含路径分隔符';
    }
    if (targetPath.isEmpty) {
      nextTargetErr = '请输入指向的目标路径';
    }
    if (nextNameErr != null || nextTargetErr != null) {
      setState(() {
        _nameError = nextNameErr;
        _targetError = nextTargetErr;
      });
      return;
    }
    Navigator.of(context).pop((linkName: linkName, targetPath: targetPath));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitDialogShell(
      icon: LucideIcons.link2,
      title: '新建远端符号链接',
      subtitle: widget.currentDir != null && widget.currentDir!.isNotEmpty
          ? '当前目录：${widget.currentDir}'
          : 'Symlink · 指向远端相对或绝对路径',
      subtitleMono: widget.currentDir != null && widget.currentDir!.isNotEmpty,
      maxWidth: 468,
      footerHint: 'Enter 创建 · Esc 取消',
      onClose: () => Navigator.of(context).pop(),
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OrbitDialogField(
            label: '链接名称',
            controller: _nameCtrl,
            hint: '例如 current 或 latest.log',
            prefixIcon: LucideIcons.tag,
            required: true,
            mono: true,
            autofocus: true,
            errorText: _nameError,
            onChanged: (_) {
              if (_nameError != null) setState(() => _nameError = null);
            },
          ),
          const SizedBox(height: 14),
          OrbitDialogField(
            label: '目标路径（相对或绝对路径）',
            controller: _targetCtrl,
            hint: '例如 /srv/releases/v2.1.0',
            prefixIcon: LucideIcons.cornerDownRight,
            required: true,
            mono: true,
            errorText: _targetError,
            onChanged: (_) {
              if (_targetError != null) setState(() => _targetError = null);
            },
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 12),
          ListenableBuilder(
            listenable: _previewListenable,
            builder: (_, _) {
              final link = _nameCtrl.text.trim();
              final target = _targetCtrl.text.trim();
              return Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: c.appBg,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: c.borderSubtle),
                ),
                child: Row(
                  children: [
                    Icon(LucideIcons.link2, size: 12.5, color: c.accentSecondary),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        '${link.isEmpty ? '<link-name>' : link}  →  ${target.isEmpty ? '<target-path>' : target}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: link.isEmpty && target.isEmpty
                              ? c.textMuted
                              : c.textSecondary,
                          fontSize: 11.5,
                          fontFamily: 'JetBrains Mono',
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ],
      ),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        ListenableBuilder(
          listenable: _previewListenable,
          builder: (_, _) => ElevatedButton.icon(
            onPressed: _nameCtrl.text.trim().isEmpty || _targetCtrl.text.trim().isEmpty
                ? null
                : _submit,
            icon: const Icon(LucideIcons.link2, size: 14),
            label: const Text('创建链接'),
          ),
        ),
      ],
    );
  }
}

Future<bool> confirmSftpDeleteDialog(
  BuildContext context, {
  required List<SftpEntryModel> targets,
  required String confirmLabel,
}) async {
  if (targets.isEmpty) return false;
  final ok = await showDialog<bool>(
    context: context,
    animationStyle: OrbitMotion.animationStyleOf(context),
    builder: (ctx) {
      final c = ctx.orbit;
      final single = targets.length == 1 ? targets.first : null;
      return OrbitDialogShell(
        icon: LucideIcons.trash2,
        title: single != null ? '确认删除远端项' : '确认批量删除远端项',
        subtitle: single != null
            ? (single.isDirLike ? '目录将递归删除其下全部内容' : '删除后不可恢复')
            : '已选中 ${targets.length} 个项目 · 删除后不可恢复',
        danger: true,
        maxWidth: 440,
        onClose: () => Navigator.of(ctx).pop(false),
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(11),
              decoration: BoxDecoration(
                color: c.appBg,
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: c.seal.withValues(alpha: 0.45)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final entry in targets.take(5))
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2.5),
                      child: Row(
                        children: [
                          Icon(
                            entry.isDirLike
                                ? LucideIcons.folder
                                : entry.kind == 'symlink'
                                    ? LucideIcons.link2
                                    : LucideIcons.file,
                            size: 13.5,
                            color: entry.isDirLike ? c.accentPrimary : c.error,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              single != null ? entry.path : entry.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: c.textPrimary,
                                fontSize: 12,
                                fontFamily: 'JetBrains Mono',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (targets.length > 5) ...[
                    const SizedBox(height: 4),
                    Text(
                      '... 还有 ${targets.length - 5} 个项目',
                      style: TextStyle(color: c.textMuted, fontSize: 11.5),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1.5),
                  child: Icon(LucideIcons.triangleAlert, size: 13.5, color: c.warning),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    single != null && single.isDirLike
                        ? '将递归删除目录 "${single.name}" 及其内部全部文件与子目录，此操作无法撤销。'
                        : '远端 SFTP 删除不经过回收站，确认后将立即生效且无法撤销。',
                    style: TextStyle(color: c.textSecondary, fontSize: 12, height: 1.45),
                  ),
                ),
              ],
            ),
          ],
        ),
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: c.seal,
              foregroundColor: c.textPrimary,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(LucideIcons.trash2, size: 14),
            label: Text(targets.length > 1 ? '$confirmLabel (${targets.length})' : confirmLabel),
          ),
        ],
      );
    },
  );
  return ok == true;
}

class SftpPreviewEditorDialog extends StatefulWidget {
  const SftpPreviewEditorDialog({
    super.key,
    required this.controller,
    required this.sftpSessionId,
    required this.entry,
    required this.initialTailMode,
    required this.onDownload,
  });

  final WorkbenchController controller;
  final String sftpSessionId;
  final SftpEntryModel entry;
  final bool initialTailMode;
  final VoidCallback onDownload;

  @override
  State<SftpPreviewEditorDialog> createState() => _SftpPreviewEditorDialogState();
}

class _SftpPreviewEditorDialogState extends State<SftpPreviewEditorDialog> {
  final _textCtrl = TextEditingController();
  final _searchCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();

  SftpFilePreviewModel? _preview;
  bool _loading = true;
  bool _saving = false;
  bool _tailMode = false;
  bool _wordWrap = false;
  bool _searchOpen = false;
  int _searchMatches = 0;
  bool _dirty = false;
  bool _remoteConflict = false;
  String? _error;
  String _savedBaseline = '';

  @override
  void initState() {
    super.initState();
    _tailMode = widget.initialTailMode;
    _textCtrl.addListener(_onTextChanged);
    _loadPreview();
  }

  @override
  void dispose() {
    _textCtrl.removeListener(_onTextChanged);
    _textCtrl.dispose();
    _searchCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _onTextChanged() {
    final nextDirty = _preview?.editable == true && _textCtrl.text != _savedBaseline;
    if (nextDirty != _dirty) {
      setState(() => _dirty = nextDirty);
    }
    if (_searchOpen && _searchCtrl.text.isNotEmpty) {
      _recountSearch(_searchCtrl.text);
    }
  }

  void _recountSearch(String query) {
    if (query.isEmpty) {
      setState(() => _searchMatches = 0);
      return;
    }
    final hay = _textCtrl.text.toLowerCase();
    final needle = query.toLowerCase();
    var count = 0;
    var pos = 0;
    while (true) {
      final idx = hay.indexOf(needle, pos);
      if (idx < 0) break;
      count++;
      pos = idx + needle.length;
    }
    setState(() => _searchMatches = count);
  }

  void _jumpToNextMatch() {
    final needle = _searchCtrl.text;
    if (needle.isEmpty) return;
    final text = _textCtrl.text;
    final lower = text.toLowerCase();
    final q = needle.toLowerCase();
    final curEnd = _textCtrl.selection.isValid ? _textCtrl.selection.end : 0;
    var idx = lower.indexOf(q, curEnd.clamp(0, text.length));
    if (idx < 0) {
      idx = lower.indexOf(q, 0);
    }
    if (idx >= 0) {
      _textCtrl.selection = TextSelection(baseOffset: idx, extentOffset: idx + needle.length);
    }
  }

  Future<void> _loadPreview({bool? tailOverride}) async {
    final nextTail = tailOverride ?? _tailMode;
    setState(() {
      _loading = true;
      _error = null;
      _remoteConflict = false;
      _tailMode = nextTail;
    });
    try {
      final res = await widget.controller.readSftpFilePreview(
        sftpSessionId: widget.sftpSessionId,
        path: widget.entry.path,
        tailMode: nextTail,
      );
      if (!mounted) return;
      _savedBaseline = res.content ?? '';
      _textCtrl.text = _savedBaseline;
      setState(() {
        _preview = res;
        _dirty = false;
        _loading = false;
      });
      if (nextTail) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scrollCtrl.hasClients) {
            _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
          }
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _loading = false;
      });
    }
  }

  Future<void> _save({bool force = false}) async {
    final p = _preview;
    if (p == null || !p.editable || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
      _remoteConflict = false;
    });
    try {
      final content = _textCtrl.text;
      final updated = await widget.controller.writeSftpFileAtomic(
        sftpSessionId: widget.sftpSessionId,
        path: p.path,
        content: content,
        expectedMtime: p.mtime,
        force: force,
      );
      if (!mounted) return;
      _savedBaseline = content;
      setState(() {
        _preview = SftpFilePreviewModel(
          path: p.path,
          name: p.name,
          size: updated.size,
          mtime: updated.mtime,
          mode: updated.mode,
          permissions: updated.permissions,
          kind: p.kind,
          truncated: false,
          tailMode: false,
          editable: true,
          content: content,
          mime: p.mime,
        );
        _dirty = _textCtrl.text != content;
        _saving = false;
      });
      widget.controller.showNotice(widget.controller.strings.t('sftp.editor.saved'));
    } catch (e) {
      if (!mounted) return;
      final msg = e.toString().replaceFirst('Exception: ', '');
      setState(() {
        _saving = false;
        _error = msg;
        _remoteConflict = msg.contains('远端修改冲突') || msg.contains('已在其他终端被修改');
      });
    }
  }

  Future<void> _tryClose() async {
    if (_dirty) {
      final discard = await showDialog<bool>(
        context: context,
        animationStyle: OrbitMotion.animationStyleOf(context),
        builder: (ctx) => AlertDialog(
          title: const Text('放弃未保存的修改？'),
          content: Text('文件 "${widget.entry.name}" 含有尚未写回远端的更改。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('继续编辑'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              style: ElevatedButton.styleFrom(
                backgroundColor: context.orbit.seal,
                foregroundColor: Colors.white,
              ),
              child: const Text('放弃并关闭'),
            ),
          ],
        ),
      );
      if (discard != true) return;
    }
    if (mounted) Navigator.of(context).pop();
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final hw = HardwareKeyboard.instance;
    final ctrl = hw.isControlPressed || hw.isMetaPressed;
    if (ctrl && event.logicalKey == LogicalKeyboardKey.keyS) {
      if (_preview?.editable == true) {
        _save();
        return KeyEventResult.handled;
      }
    }
    if (ctrl && event.logicalKey == LogicalKeyboardKey.keyF) {
      setState(() => _searchOpen = !_searchOpen);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = widget.controller.strings;
    final media = MediaQuery.sizeOf(context);
    final p = _preview;

    return Focus(
      onKeyEvent: _handleKeyEvent,
      child: Dialog(
        insetPadding: EdgeInsets.symmetric(
          horizontal: media.width < 700 ? 10 : 36,
          vertical: media.height < 640 ? 12 : 28,
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1060, maxHeight: 780),
          child: Column(
            children: [
              // Header bar
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
                  border: Border(bottom: BorderSide(color: c.border)),
                ),
                child: Row(
                  children: [
                    Icon(
                      p?.kind == 'image'
                          ? LucideIcons.image
                          : p?.editable == true
                              ? LucideIcons.fileCode
                              : LucideIcons.eye,
                      size: 16,
                      color: c.accentPrimary,
                    ),
                    const SizedBox(width: 8),
                    if (_dirty) ...[
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: c.warning,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.entry.name,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: c.textPrimary,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            '${widget.entry.path}  ·  ${formatBytes(p?.size ?? widget.entry.size)}  ·  ${p?.permissions ?? widget.entry.permissions}',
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
                    const SizedBox(width: 8),
                    if (p != null && p.kind == 'text') ...[
                      OrbitIconAction(
                        icon: LucideIcons.search,
                        tooltip: '页内查找 (Ctrl+F)',
                        active: _searchOpen,
                        onTap: () => setState(() => _searchOpen = !_searchOpen),
                      ),
                      OrbitIconAction(
                        icon: LucideIcons.wrapText,
                        tooltip: '自动换行',
                        active: _wordWrap,
                        onTap: () => setState(() => _wordWrap = !_wordWrap),
                      ),
                      if (p.size > 128 * 1024 && !_dirty)
                        OrbitToolbarButton(
                          icon: LucideIcons.scrollText,
                          label: _tailMode
                              ? s.t('sftp.editor.fullSwitch')
                              : s.t('sftp.editor.tailSwitch'),
                          active: _tailMode,
                          height: 27,
                          onTap: () => _loadPreview(tailOverride: !_tailMode),
                        ),
                      const SizedBox(width: 4),
                    ],
                    OrbitIconAction(
                      icon: LucideIcons.refreshCw,
                      tooltip: s.t('sftp.editor.reload'),
                      onTap: () => _loadPreview(),
                    ),
                    OrbitIconAction(
                      icon: LucideIcons.download,
                      tooltip: s.t('sftp.download'),
                      onTap: widget.onDownload,
                    ),
                    if (p?.editable == true) ...[
                      const SizedBox(width: 6),
                      ElevatedButton.icon(
                        onPressed: (_dirty && !_saving) ? () => _save() : null,
                        icon: const Icon(LucideIcons.save, size: 13.5),
                        label: Text(
                          _saving ? s.t('sftp.editor.saving') : s.t('sftp.editor.save'),
                          style: const TextStyle(fontSize: 12),
                        ),
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
                          minimumSize: const Size(0, 30),
                        ),
                      ),
                    ],
                    const SizedBox(width: 6),
                    OrbitIconAction(
                      icon: LucideIcons.x,
                      tooltip: s.t('common.close'),
                      danger: true,
                      onTap: _tryClose,
                    ),
                  ],
                ),
              ),
              // Status / Warning / Search bars
              if (_searchOpen && p?.kind == 'text')
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  decoration: BoxDecoration(
                    color: c.surface1,
                    border: Border(bottom: BorderSide(color: c.borderSubtle)),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 280,
                        height: 30,
                        child: OrbitFocusRing(
                          child: TextField(
                            controller: _searchCtrl,
                            autofocus: true,
                            onChanged: _recountSearch,
                            onSubmitted: (_) => _jumpToNextMatch(),
                            textAlignVertical: TextAlignVertical.center,
                            style: TextStyle(color: c.textPrimary, fontSize: 12),
                            decoration: InputDecoration(
                              hintText: '搜索文本内容...',
                              prefixIcon: const Icon(LucideIcons.search, size: 13.5),
                              prefixIconConstraints:
                                  const BoxConstraints(minWidth: 30, minHeight: 30),
                              suffixIcon: _searchCtrl.text.isNotEmpty
                                  ? Center(
                                      widthFactor: 1.0,
                                      child: OrbitClearButton(
                                        onTap: () {
                                          _searchCtrl.clear();
                                          _recountSearch('');
                                        },
                                      ),
                                    )
                                  : null,
                              suffixIconConstraints:
                                  const BoxConstraints(minWidth: 28, minHeight: 30),
                              contentPadding:
                                  const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '$_searchMatches 处匹配',
                        style: TextStyle(color: c.textMuted, fontSize: 11.5),
                      ),
                      const SizedBox(width: 8),
                      OrbitToolbarButton(
                        icon: LucideIcons.arrowDown,
                        label: '下一个',
                        height: 26,
                        onTap: _jumpToNextMatch,
                      ),
                    ],
                  ),
                ),
              if (p != null && p.truncated && p.kind == 'text')
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  color: c.accentPrimarySoft,
                  child: Row(
                    children: [
                      Icon(LucideIcons.info, size: 13.5, color: c.accentPrimary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.t('sftp.editor.truncatedBanner'),
                          style: TextStyle(color: c.accentPrimaryHover, fontSize: 11.5),
                        ),
                      ),
                    ],
                  ),
                ),
              if (p != null && p.kind == 'binary')
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  color: c.surface2,
                  child: Row(
                    children: [
                      Icon(LucideIcons.binary, size: 13.5, color: c.accentSecondary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.t('sftp.editor.binaryBanner'),
                          style: TextStyle(color: c.textSecondary, fontSize: 11.5),
                        ),
                      ),
                    ],
                  ),
                ),
              if (_error != null)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  color: c.sealSoft,
                  child: Row(
                    children: [
                      Icon(LucideIcons.alertTriangle, size: 14, color: c.error),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(_error!, style: TextStyle(color: c.error, fontSize: 12)),
                      ),
                      if (_remoteConflict) ...[
                        TextButton(
                          onPressed: () => _loadPreview(),
                          child: const Text('重新加载远端'),
                        ),
                        ElevatedButton(
                          onPressed: () => _save(force: true),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: c.seal,
                            foregroundColor: Colors.white,
                          ),
                          child: const Text('强制覆盖保存'),
                        ),
                      ],
                    ],
                  ),
                ),
              // Main body
              Expanded(
                child: _loading
                    ? const Center(
                        child: Orbit3dLoadingIndicator(
                          size: 116,
                          label: '正在加载文件预览...',
                        ),
                      )
                    : p == null
                        ? Center(
                            child: Text(
                              _error ?? '无法加载文件预览',
                              style: TextStyle(color: c.textMuted),
                            ),
                          )
                        : _buildPreviewContent(c, p),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPreviewContent(OrbitColorTokens c, SftpFilePreviewModel p) {
    if (p.kind == 'image' && p.base64Bytes != null) {
      final bytes = base64Decode(p.base64Bytes!);
      return Container(
        color: c.appBg,
        alignment: Alignment.center,
        child: InteractiveViewer(
          minScale: 0.2,
          maxScale: 6.0,
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Image.memory(
              bytes,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => Text(
                '图片解码失败',
                style: TextStyle(color: c.error),
              ),
            ),
          ),
        ),
      );
    }

    if (!p.editable) {
      return Container(
        width: double.infinity,
        color: c.appBg,
        child: Scrollbar(
          controller: _scrollCtrl,
          thumbVisibility: true,
          child: SingleChildScrollView(
            controller: _scrollCtrl,
            padding: const EdgeInsets.all(14),
            scrollDirection: Axis.vertical,
            child: _wordWrap
                ? SelectableText(
                    p.content ?? '',
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 12.5,
                      height: 1.48,
                      fontFamily: 'JetBrains Mono',
                    ),
                  )
                : SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SelectableText(
                      p.content ?? '',
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: 12.5,
                        height: 1.48,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  ),
          ),
        ),
      );
    }

    final lineCount = '\n'.allMatches(_textCtrl.text).length + 1;
    final gutterNums = List<String>.generate(
      lineCount.clamp(1, 20000),
      (i) => '${i + 1}',
    ).join('\n');

    return Container(
      color: c.appBg,
      child: Scrollbar(
        controller: _scrollCtrl,
        thumbVisibility: true,
        child: SingleChildScrollView(
          controller: _scrollCtrl,
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.fromLTRB(12, 0, 10, 0),
                decoration: BoxDecoration(
                  border: Border(right: BorderSide(color: c.borderSubtle)),
                ),
                child: Text(
                  gutterNums,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    color: c.textMuted.withValues(alpha: 0.65),
                    fontSize: 12.5,
                    height: 1.48,
                    fontFamily: 'JetBrains Mono',
                  ),
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: TextField(
                    controller: _textCtrl,
                    maxLines: null,
                    keyboardType: TextInputType.multiline,
                    style: TextStyle(
                      color: c.textPrimary,
                      fontSize: 12.5,
                      height: 1.48,
                      fontFamily: 'JetBrains Mono',
                    ),
                    decoration: const InputDecoration(
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      filled: false,
                      isDense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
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
