import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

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
}) async {
  final ctrl = TextEditingController(text: initialValue);
  if (initialValue.isNotEmpty) {
    final dot = initialValue.lastIndexOf('.');
    ctrl.selection = TextSelection(
      baseOffset: 0,
      extentOffset: dot > 0 ? dot : initialValue.length,
    );
  }
  final result = await showDialog<String>(
    context: context,
    animationStyle: OrbitMotion.animationStyleOf(context),
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: OrbitFocusRing(
          child: TextField(
            controller: ctrl,
            autofocus: true,
            onSubmitted: (v) => Navigator.of(ctx).pop(v),
            decoration: InputDecoration(hintText: hint),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('取消'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.of(ctx).pop(ctrl.text),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  ctrl.dispose();
  return result;
}

Future<({String linkName, String targetPath})?> promptSftpSymlinkDialog(
  BuildContext context, {
  String initialTarget = '',
}) async {
  final nameCtrl = TextEditingController();
  final targetCtrl = TextEditingController(text: initialTarget);
  final result = await showDialog<({String linkName, String targetPath})>(
    context: context,
    animationStyle: OrbitMotion.animationStyleOf(context),
    builder: (ctx) => AlertDialog(
      title: const Text('新建远端符号链接 (Symlink)'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            OrbitFocusRing(
              child: TextField(
                controller: nameCtrl,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: '当前目录下的链接名称',
                  hintText: '例如 current 或 latest.log',
                ),
              ),
            ),
            const SizedBox(height: 10),
            OrbitFocusRing(
              child: TextField(
                controller: targetCtrl,
                onSubmitted: (_) {
                  Navigator.of(ctx).pop((
                    linkName: nameCtrl.text.trim(),
                    targetPath: targetCtrl.text.trim(),
                  ));
                },
                decoration: const InputDecoration(
                  labelText: '指向的目标路径 (相对或绝对路径)',
                  hintText: '例如 /srv/releases/v2.1.0',
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('取消'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.of(ctx).pop((
            linkName: nameCtrl.text.trim(),
            targetPath: targetCtrl.text.trim(),
          )),
          child: const Text('创建链接'),
        ),
      ],
    ),
  );
  nameCtrl.dispose();
  targetCtrl.dispose();
  if (result == null || result.linkName.isEmpty || result.targetPath.isEmpty) {
    return null;
  }
  return result;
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
                        width: 260,
                        height: 28,
                        child: OrbitFocusRing(
                          child: TextField(
                            controller: _searchCtrl,
                            autofocus: true,
                            onChanged: _recountSearch,
                            onSubmitted: (_) => _jumpToNextMatch(),
                            style: TextStyle(color: c.textPrimary, fontSize: 12),
                            decoration: const InputDecoration(
                              hintText: '搜索文本内容...',
                              contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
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
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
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
