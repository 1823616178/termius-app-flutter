import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

class SshConfigImportDialog extends StatefulWidget {
  const SshConfigImportDialog({super.key, required this.controller});

  final WorkbenchController controller;

  @override
  State<SshConfigImportDialog> createState() => _SshConfigImportDialogState();
}

class _SshConfigImportDialogState extends State<SshConfigImportDialog> {
  final _groupCtrl = TextEditingController(text: 'SSH Config');
  SshConfigScanResultModel? _scan;
  final Set<int> _selected = {};
  bool _loading = true;
  bool _importing = false;
  bool _importKeys = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadConfig();
  }

  @override
  void dispose() {
    _groupCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadConfig({String? path}) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await widget.controller.scanSshConfig(path: path);
      if (!mounted) return;
      _selected.clear();
      for (var i = 0; i < res.candidates.length; i++) {
        if (!res.candidates[i].alreadyExists) {
          _selected.add(i);
        }
      }
      setState(() {
        _scan = res;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _doImport() async {
    final scan = _scan;
    if (scan == null || _selected.isEmpty) return;
    setState(() {
      _importing = true;
      _error = null;
    });
    try {
      final chosen = [
        for (final idx in _selected.toList()..sort()) scan.candidates[idx],
      ];
      final result = await widget.controller.importSshConfig(
        entries: chosen,
        importKeys: _importKeys,
        group: _groupCtrl.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop(result);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _importing = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final scan = _scan;
    final candidates = scan?.candidates ?? const <SshConfigCandidateModel>[];

    return OrbitDialogShell(
      icon: LucideIcons.fileCode2,
      title: '导入 ~/.ssh/config',
      subtitle: scan?.path ?? '扫描本机 OpenSSH 客户端配置',
      subtitleMono: true,
      maxWidth: 580,
      onClose: () {
        if (!_importing) Navigator.of(context).pop();
      },
      body: _loading
          ? const Padding(
              padding: EdgeInsets.symmetric(vertical: 32),
              child: Center(
                child: SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          : _error != null && scan == null
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Text(_error!, style: TextStyle(color: c.error, fontSize: 12.5)),
                )
              : scan != null && !scan.exists
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 18),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(LucideIcons.fileX2, size: 32, color: c.textMuted),
                          const SizedBox(height: 8),
                          Text(
                            '未找到配置文件 ${scan.path}',
                            style: TextStyle(color: c.textPrimary, fontSize: 13),
                          ),
                        ],
                      ),
                    )
                  : candidates.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 18),
                          child: Text(
                            '配置文件中未检测到可导入的具体 Host 条目（通配符 Host * 会自动作为默认值应用）。',
                            style: TextStyle(color: c.textSecondary, fontSize: 12.5),
                          ),
                        )
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: OrbitDialogField(
                                    label: '导入至分组（留空不分组）',
                                    controller: _groupCtrl,
                                    prefixIcon: LucideIcons.folder,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Padding(
                                  padding: const EdgeInsets.only(top: 18),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Checkbox(
                                        value: _importKeys,
                                        onChanged: (v) =>
                                            setState(() => _importKeys = v ?? true),
                                      ),
                                      Text(
                                        '自动导入私钥文件',
                                        style: TextStyle(
                                          color: c.textSecondary,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Text(
                                  '共发现 ${candidates.length} 台主机，已选 ${_selected.length} 台',
                                  style: TextStyle(color: c.textMuted, fontSize: 11.5),
                                ),
                                const Spacer(),
                                TextButton(
                                  onPressed: () => setState(() {
                                    if (_selected.length == candidates.length) {
                                      _selected.clear();
                                    } else {
                                      _selected.addAll(
                                        List.generate(candidates.length, (i) => i),
                                      );
                                    }
                                  }),
                                  child: Text(
                                    _selected.length == candidates.length ? '全不选' : '全选',
                                    style: const TextStyle(fontSize: 11.5),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 280),
                              child: ListView.separated(
                                shrinkWrap: true,
                                itemCount: candidates.length,
                                separatorBuilder: (_, _) => const SizedBox(height: 5),
                                itemBuilder: (context, idx) {
                                  final item = candidates[idx];
                                  final checked = _selected.contains(idx);
                                  return InkWell(
                                    onTap: () => setState(() {
                                      if (checked) {
                                        _selected.remove(idx);
                                      } else {
                                        _selected.add(idx);
                                      }
                                    }),
                                    borderRadius: BorderRadius.circular(5),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 7,
                                      ),
                                      decoration: BoxDecoration(
                                        color: checked
                                            ? c.accentPrimarySoft.withValues(alpha: 0.4)
                                            : c.surface2,
                                        borderRadius: BorderRadius.circular(5),
                                        border: Border.all(
                                          color: checked
                                              ? c.accentPrimaryRing
                                              : c.borderSubtle,
                                        ),
                                      ),
                                      child: Row(
                                        children: [
                                          Checkbox(
                                            value: checked,
                                            onChanged: (_) => setState(() {
                                              if (checked) {
                                                _selected.remove(idx);
                                              } else {
                                                _selected.add(idx);
                                              }
                                            }),
                                          ),
                                          const SizedBox(width: 4),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment: CrossAxisAlignment.start,
                                              children: [
                                                Row(
                                                  children: [
                                                    Text(
                                                      item.alias,
                                                      style: TextStyle(
                                                        color: c.textPrimary,
                                                        fontSize: 12.5,
                                                        fontWeight: FontWeight.w600,
                                                      ),
                                                    ),
                                                    if (item.alreadyExists) ...[
                                                      const SizedBox(width: 6),
                                                      Container(
                                                        padding: const EdgeInsets.symmetric(
                                                          horizontal: 5,
                                                          vertical: 1,
                                                        ),
                                                        decoration: BoxDecoration(
                                                          color: c.warning.withValues(alpha: 0.16),
                                                          borderRadius: BorderRadius.circular(3),
                                                        ),
                                                        child: Text(
                                                          '已存在',
                                                          style: TextStyle(
                                                            color: c.warning,
                                                            fontSize: 9.5,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                    if (item.proxyJump != null) ...[
                                                      const SizedBox(width: 6),
                                                      Text(
                                                        '↳ Jump: ${item.proxyJump}',
                                                        style: TextStyle(
                                                          color: c.accentSecondary,
                                                          fontSize: 10.5,
                                                          fontFamily: 'JetBrains Mono',
                                                        ),
                                                      ),
                                                    ],
                                                  ],
                                                ),
                                                Text(
                                                  '${formatUserHostPort(item.username, item.address, item.port)}'
                                                  '${item.identityFile != null ? ' · Key${item.identityFileExists ? '✓' : '?'}' : ''}',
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
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                            if (_error != null) ...[
                              const SizedBox(height: 8),
                              Text(_error!, style: TextStyle(color: c.error, fontSize: 12)),
                            ],
                          ],
                        ),
      actions: [
        OutlinedButton(
          onPressed: _importing ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        ElevatedButton.icon(
          onPressed: (_importing || _selected.isEmpty) ? null : _doImport,
          icon: const Icon(LucideIcons.download, size: 14),
          label: Text(_importing ? '导入中...' : '导入已选 (${_selected.length})'),
        ),
      ],
    );
  }
}
