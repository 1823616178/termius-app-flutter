import 'dart:async';

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../l10n/strings.dart';
import '../models/clipboard_entry.dart';
import '../state/workbench_controller.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

const _monoStyle = TextStyle(fontFamily: 'JetBrains Mono');

enum _ClipboardFilterKind { all, pinned, multiline, source }

typedef _ClipboardFilter = ({
  _ClipboardFilterKind kind,
  ClipboardEntrySource? source,
});

const _allFilter = (kind: _ClipboardFilterKind.all, source: null);

class ClipboardHistoryPage extends StatefulWidget {
  const ClipboardHistoryPage({super.key, required this.controller});

  final WorkbenchController controller;

  @override
  State<ClipboardHistoryPage> createState() => _ClipboardHistoryPageState();
}

class _ClipboardHistoryPageState extends State<ClipboardHistoryPage> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  _ClipboardFilter _filter = _allFilter;

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(_onSearchChanged);
  }

  @override
  void dispose() {
    _searchCtrl.removeListener(_onSearchChanged);
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    final next = _searchCtrl.text.trim();
    if (next == _query) return;
    setState(() => _query = next);
  }

  void _resetFilters() {
    _searchCtrl.clear();
    setState(() {
      _query = '';
      _filter = _allFilter;
    });
  }

  Future<void> _confirmClearUnpinned() async {
    final ctrl = widget.controller;
    final s = ctrl.strings;
    final confirmed = await showDialog<bool>(
      context: context,
      animationStyle: OrbitMotion.animationStyleOf(context),
      builder: (dialogCtx) => AlertDialog(
        title: Text(s.t('clipboard.clearConfirmTitle')),
        content: Text(s.t('clipboard.clearConfirmDesc')),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: Text(s.t('common.cancel')),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: Text(s.t('common.confirm')),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      ctrl.clearUnpinnedClipboardHistory();
    }
  }

  Future<void> _insertToTerminal(String text) async {
    final ctrl = widget.controller;
    final pane = ctrl.focusedPane;
    if (pane == null || pane.state != 'running') return;
    await ctrl.sendInput(pane.sessionId, text);
    ctrl.setPage(OrbitPage.workspace);
    ctrl.showNotice(ctrl.strings.t('clipboard.sentNotice'));
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final strings = ctrl.strings;
    final selected = ctrl.selectedClipboardEntry;
    final c = context.orbit;
    final reduced = OrbitMotion.reduced(context);
    final activePane = ctrl.focusedPane;
    final canSendToTerminal = activePane != null && activePane.state == 'running';

    return ColoredBox(
      color: c.appBg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 680;
          final horizontalPad = compact ? 10.0 : 18.0;
          final verticalPad = compact ? 8.0 : 12.0;

          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1080),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: horizontalPad,
                  vertical: verticalPad,
                ),
                child: AnimatedSwitcher(
                  duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
                  reverseDuration:
                      OrbitMotion.durationOf(context, OrbitMotion.fast),
                  layoutBuilder: OrbitMotion.switcherLayoutOf(context),
                  switchInCurve: OrbitMotion.out,
                  switchOutCurve: OrbitMotion.inCurve,
                  transitionBuilder: (child, animation) {
                    if (reduced) return child;
                    return FadeTransition(
                      opacity: animation,
                      child: SlideTransition(
                        position: Tween<Offset>(
                          begin: const Offset(0, 0.012),
                          end: Offset.zero,
                        ).animate(animation),
                        child: child,
                      ),
                    );
                  },
                  child: selected != null
                      ? _ClipboardDetail(
                          key: ValueKey('clipboard-detail-${selected.id}'),
                          entry: selected,
                          strings: strings,
                          compact: compact,
                          activeTerminalLabel:
                              canSendToTerminal ? activePane.title : null,
                          onBack: () => ctrl.selectClipboardEntry(null),
                          onCopy: () => ctrl.copyClipboardEntry(selected),
                          onTogglePin: () => ctrl.toggleClipboardPin(selected.id),
                          onDelete: () => ctrl.deleteClipboardEntry(selected.id),
                          onInsertToTerminal: canSendToTerminal
                              ? () => _insertToTerminal(selected.text)
                              : null,
                        )
                      : _ClipboardCatalog(
                          key: const ValueKey('clipboard-catalog'),
                          entries: ctrl.clipboardHistory,
                          strings: strings,
                          compact: compact,
                          searchController: _searchCtrl,
                          query: _query,
                          filter: _filter,
                          onFilterChanged: (next) =>
                              setState(() => _filter = next),
                          onResetFilters: _resetFilters,
                          onSyncSystem: () =>
                              unawaited(ctrl.syncSystemClipboard(silent: false)),
                          onClearUnpinned: _confirmClearUnpinned,
                          onOpenEntry: (entry) =>
                              ctrl.selectClipboardEntry(entry.id),
                          onCopyEntry: ctrl.copyClipboardEntry,
                          onTogglePin: (entry) =>
                              ctrl.toggleClipboardPin(entry.id),
                          onDeleteEntry: (entry) =>
                              ctrl.deleteClipboardEntry(entry.id),
                        ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

typedef _SourceMeta = ({IconData icon, Color accent, String labelKey});

_SourceMeta _metaForSource(ClipboardEntrySource source, OrbitColorTokens c) {
  return switch (source) {
    ClipboardEntrySource.terminal => (
        icon: LucideIcons.terminal,
        accent: c.accentSecondary,
        labelKey: 'clipboard.source.terminal',
      ),
    ClipboardEntrySource.handbook => (
        icon: LucideIcons.bookOpen,
        accent: c.accentPrimary,
        labelKey: 'clipboard.source.handbook',
      ),
    ClipboardEntrySource.sftp => (
        icon: LucideIcons.folderOpen,
        accent: const Color(0xFF67A8E5),
        labelKey: 'clipboard.source.sftp',
      ),
    ClipboardEntrySource.system => (
        icon: LucideIcons.clipboard,
        accent: const Color(0xFF9C8CE0),
        labelKey: 'clipboard.source.system',
      ),
    ClipboardEntrySource.app => (
        icon: LucideIcons.sparkles,
        accent: c.warning,
        labelKey: 'clipboard.source.app',
      ),
  };
}

String _formatCopiedTime(DateTime copiedAt, OrbitStrings strings) {
  final now = DateTime.now();
  final diff = now.difference(copiedAt);
  if (diff.inSeconds < 45) return strings.t('clipboard.justNow');
  if (diff.inMinutes < 60) {
    return strings.isEn
        ? '${diff.inMinutes}${strings.t('clipboard.minutesAgo')}'
        : '${diff.inMinutes} ${strings.t('clipboard.minutesAgo')}';
  }
  if (diff.inHours < 24 && now.day == copiedAt.day) {
    return strings.isEn
        ? '${diff.inHours}${strings.t('clipboard.hoursAgo')}'
        : '${diff.inHours} ${strings.t('clipboard.hoursAgo')}';
  }
  String two(int v) => v.toString().padLeft(2, '0');
  if (now.year == copiedAt.year) {
    return '${two(copiedAt.month)}-${two(copiedAt.day)} ${two(copiedAt.hour)}:${two(copiedAt.minute)}';
  }
  return '${copiedAt.year}-${two(copiedAt.month)}-${two(copiedAt.day)}';
}

String _formatEntryStats(ClipboardEntryModel entry, OrbitStrings strings) {
  final chars = '${entry.charCount} ${strings.t('clipboard.charsUnit')}';
  if (!entry.isMultiline) return chars;
  return '${entry.lineCount} ${strings.t('clipboard.linesUnit')} · $chars';
}

class _ClipboardCatalog extends StatelessWidget {
  const _ClipboardCatalog({
    super.key,
    required this.entries,
    required this.strings,
    required this.compact,
    required this.searchController,
    required this.query,
    required this.filter,
    required this.onFilterChanged,
    required this.onResetFilters,
    required this.onSyncSystem,
    required this.onClearUnpinned,
    required this.onOpenEntry,
    required this.onCopyEntry,
    required this.onTogglePin,
    required this.onDeleteEntry,
  });

  final List<ClipboardEntryModel> entries;
  final OrbitStrings strings;
  final bool compact;
  final TextEditingController searchController;
  final String query;
  final _ClipboardFilter filter;
  final ValueChanged<_ClipboardFilter> onFilterChanged;
  final VoidCallback onResetFilters;
  final VoidCallback onSyncSystem;
  final VoidCallback onClearUnpinned;
  final ValueChanged<ClipboardEntryModel> onOpenEntry;
  final Future<void> Function(ClipboardEntryModel) onCopyEntry;
  final ValueChanged<ClipboardEntryModel> onTogglePin;
  final ValueChanged<ClipboardEntryModel> onDeleteEntry;

  List<ClipboardEntryModel> _applyFilters() {
    final needle = query.trim().toLowerCase();
    return entries.where((entry) {
      final matchesFilter = switch (filter.kind) {
        _ClipboardFilterKind.all => true,
        _ClipboardFilterKind.pinned => entry.pinned,
        _ClipboardFilterKind.multiline => entry.isMultiline,
        _ClipboardFilterKind.source => entry.source == filter.source,
      };
      if (!matchesFilter) return false;
      if (needle.isEmpty) return true;
      return entry.text.toLowerCase().contains(needle);
    }).toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final pinnedCount = entries.where((e) => e.pinned).length;
    final multilineCount = entries.where((e) => e.isMultiline).length;
    final unpinnedCount = entries.length - pinnedCount;
    final sourceCounts = <ClipboardEntrySource, int>{};
    for (final e in entries) {
      sourceCounts[e.source] = (sourceCounts[e.source] ?? 0) + 1;
    }

    final filtered = _applyFilters();
    final hasActiveFilter = query.isNotEmpty || filter.kind != _ClipboardFilterKind.all;

    final searchField = SizedBox(
      height: 32,
      width: compact ? null : 240,
      child: OrbitFocusRing(
        child: TextField(
          controller: searchController,
          textAlignVertical: TextAlignVertical.center,
          style: TextStyle(color: c.textPrimary, fontSize: 12.5),
          decoration: InputDecoration(
            hintText: strings.t('clipboard.searchHint'),
            prefixIcon: Icon(LucideIcons.search, size: 13.5, color: c.textMuted),
            prefixIconConstraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            suffixIcon: query.isNotEmpty
                ? Center(
                    widthFactor: 1.0,
                    child: OrbitClearButton(onTap: searchController.clear),
                  )
                : null,
            suffixIconConstraints: const BoxConstraints(minWidth: 28, minHeight: 32),
            contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
            isDense: true,
          ),
        ),
      ),
    );

    final actionButtons = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        OrbitToolbarButton(
          key: const ValueKey('clipboard-sync-btn'),
          icon: LucideIcons.refreshCw,
          label: compact ? null : strings.t('clipboard.syncSystem'),
          tooltip: strings.t('clipboard.syncSystem'),
          height: 30,
          onTap: onSyncSystem,
        ),
        if (unpinnedCount > 0) ...[
          const SizedBox(width: 6),
          OrbitToolbarButton(
            key: const ValueKey('clipboard-clear-btn'),
            icon: LucideIcons.trash2,
            tooltip: strings.t('clipboard.clearUnpinned'),
            danger: true,
            height: 30,
            onTap: onClearUnpinned,
          ),
        ],
      ],
    );

    final headerIdentity = Row(
      children: [
        Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            color: c.accentPrimarySoft,
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: c.accentPrimaryRing),
          ),
          child: Icon(
            LucideIcons.clipboardList,
            size: 15,
            color: c.accentPrimary,
          ),
        ),
        const SizedBox(width: 9),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      strings.t('clipboard.title'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                    ),
                  ),
                  const SizedBox(width: 7),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                    decoration: BoxDecoration(
                      color: c.surface2,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: c.borderSubtle),
                    ),
                    child: Text(
                      '${entries.length} ${strings.t('clipboard.countUnit')}',
                      style: _monoStyle.copyWith(
                        color: c.textSecondary,
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              if (!compact) ...[
                const SizedBox(height: 1),
                Text(
                  strings.t('clipboard.subtitle'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: c.textMuted, fontSize: 11.5),
                ),
              ],
            ],
          ),
        ),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (compact) ...[
          Row(
            children: [
              Expanded(child: headerIdentity),
              const SizedBox(width: 8),
              actionButtons,
            ],
          ),
          const SizedBox(height: 7),
          searchField,
        ] else
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(child: headerIdentity),
              const SizedBox(width: 10),
              searchField,
              const SizedBox(width: 8),
              actionButtons,
            ],
          ),
        if (entries.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 5,
            runSpacing: 5,
            children: [
              _CompactFilterChip(
                label: strings.t('clipboard.filterAll'),
                count: entries.length,
                icon: LucideIcons.layers,
                accent: c.accentPrimary,
                selected: filter.kind == _ClipboardFilterKind.all,
                onTap: () => onFilterChanged(_allFilter),
              ),
              if (pinnedCount > 0)
                _CompactFilterChip(
                  label: strings.t('clipboard.filterPinned'),
                  count: pinnedCount,
                  icon: LucideIcons.pin,
                  accent: c.accentPrimary,
                  selected: filter.kind == _ClipboardFilterKind.pinned,
                  onTap: () => onFilterChanged(
                    filter.kind == _ClipboardFilterKind.pinned
                        ? _allFilter
                        : (kind: _ClipboardFilterKind.pinned, source: null),
                  ),
                ),
              if (multilineCount > 0)
                _CompactFilterChip(
                  label: strings.t('clipboard.filterMultiline'),
                  count: multilineCount,
                  icon: LucideIcons.alignLeft,
                  accent: c.accentSecondary,
                  selected: filter.kind == _ClipboardFilterKind.multiline,
                  onTap: () => onFilterChanged(
                    filter.kind == _ClipboardFilterKind.multiline
                        ? _allFilter
                        : (kind: _ClipboardFilterKind.multiline, source: null),
                  ),
                ),
              for (final src in ClipboardEntrySource.values)
                if ((sourceCounts[src] ?? 0) > 0)
                  _CompactFilterChip(
                    label: strings.t(_metaForSource(src, c).labelKey),
                    count: sourceCounts[src]!,
                    icon: _metaForSource(src, c).icon,
                    accent: _metaForSource(src, c).accent,
                    selected: filter.kind == _ClipboardFilterKind.source &&
                        filter.source == src,
                    onTap: () => onFilterChanged(
                      filter.kind == _ClipboardFilterKind.source &&
                              filter.source == src
                          ? _allFilter
                          : (kind: _ClipboardFilterKind.source, source: src),
                    ),
                  ),
            ],
          ),
        ],
        const SizedBox(height: 8),
        Divider(height: 1, thickness: 1, color: c.borderSubtle),
        const SizedBox(height: 6),
        Expanded(
          child: entries.isEmpty
              ? _ClipboardEmptyState(
                  icon: LucideIcons.clipboardList,
                  accent: c.accentPrimary,
                  title: strings.t('clipboard.empty'),
                  subtitle: strings.t('clipboard.emptyHint'),
                  actionIcon: LucideIcons.refreshCw,
                  actionLabel: strings.t('clipboard.syncSystem'),
                  onAction: onSyncSystem,
                )
              : filtered.isEmpty
                  ? _ClipboardEmptyState(
                      icon: LucideIcons.searchX,
                      accent: c.textMuted,
                      title: strings.t('clipboard.noMatch'),
                      actionIcon: LucideIcons.rotateCcw,
                      actionLabel:
                          hasActiveFilter ? strings.t('clipboard.resetFilter') : null,
                      onAction: hasActiveFilter ? onResetFilters : null,
                    )
                  : ListView.separated(
                      key: const PageStorageKey('clipboard-history-list'),
                      primary: false,
                      padding: const EdgeInsets.only(top: 2, bottom: 14),
                      itemCount: filtered.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 5),
                      itemBuilder: (context, idx) {
                        final entry = filtered[idx];
                        return _ClipboardRowCard(
                          key: ValueKey('clipboard-item-${entry.id}'),
                          entry: entry,
                          strings: strings,
                          compact: compact,
                          onTap: () => onOpenEntry(entry),
                          onCopy: () => onCopyEntry(entry),
                          onTogglePin: () => onTogglePin(entry),
                          onDelete: () => onDeleteEntry(entry),
                        );
                      },
                    ),
        ),
      ],
    );
  }
}

class _ClipboardRowCard extends StatefulWidget {
  const _ClipboardRowCard({
    super.key,
    required this.entry,
    required this.strings,
    required this.compact,
    required this.onTap,
    required this.onCopy,
    required this.onTogglePin,
    required this.onDelete,
  });

  final ClipboardEntryModel entry;
  final OrbitStrings strings;
  final bool compact;
  final VoidCallback onTap;
  final Future<void> Function() onCopy;
  final VoidCallback onTogglePin;
  final VoidCallback onDelete;

  @override
  State<_ClipboardRowCard> createState() => _ClipboardRowCardState();
}

class _ClipboardRowCardState extends State<_ClipboardRowCard> {
  bool _hovered = false;
  bool _copied = false;
  Timer? _copyTimer;

  @override
  void dispose() {
    _copyTimer?.cancel();
    super.dispose();
  }

  Future<void> _handleCopy() async {
    await widget.onCopy();
    if (!mounted) return;
    _copyTimer?.cancel();
    setState(() => _copied = true);
    _copyTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final entry = widget.entry;
    final s = widget.strings;
    final meta = _metaForSource(entry.source, c);
    final useMono = entry.source == ClipboardEntrySource.terminal ||
        entry.source == ClipboardEntrySource.handbook ||
        entry.source == ClipboardEntrySource.sftp;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: OrbitInteractiveCard(
        onTap: widget.onTap,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        borderRadius: 6,
        selected: entry.pinned,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (entry.pinned) ...[
                  Icon(LucideIcons.pin, size: 11.5, color: c.accentPrimary),
                  const SizedBox(width: 5),
                ],
                Expanded(
                  child: Text(
                    entry.preview,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: (useMono ? _monoStyle : const TextStyle()).copyWith(
                      color: _hovered ? c.accentPrimaryHover : c.textPrimary,
                      fontSize: useMono ? 12 : 12.5,
                      fontWeight: FontWeight.w500,
                      height: 1.25,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _InlineActionPill(
                  key: ValueKey('clipboard-copy-${entry.id}'),
                  icon: _copied ? LucideIcons.check : LucideIcons.copy,
                  label: widget.compact
                      ? null
                      : (_copied ? s.t('clipboard.copied') : s.t('clipboard.copy')),
                  tooltip: _copied ? s.t('clipboard.copied') : s.t('clipboard.copy'),
                  accent: _copied ? c.accentSecondary : c.accentPrimary,
                  highlighted: _copied,
                  onTap: () => unawaited(_handleCopy()),
                ),
                const SizedBox(width: 2),
                OrbitIconAction(
                  key: ValueKey('clipboard-pin-${entry.id}'),
                  icon: LucideIcons.pin,
                  tooltip: entry.pinned
                      ? s.t('clipboard.unpin')
                      : s.t('clipboard.pin'),
                  active: entry.pinned,
                  size: 12,
                  padding: 3.5,
                  onTap: widget.onTogglePin,
                ),
                OrbitIconAction(
                  key: ValueKey('clipboard-delete-${entry.id}'),
                  icon: LucideIcons.trash2,
                  tooltip: s.t('clipboard.delete'),
                  danger: true,
                  size: 12,
                  padding: 3.5,
                  onTap: widget.onDelete,
                ),
                const SizedBox(width: 2),
                Icon(
                  LucideIcons.chevronRight,
                  size: 13,
                  color: _hovered ? c.accentPrimary : c.textDisabled,
                ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1),
                  decoration: BoxDecoration(
                    color: meta.accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: meta.accent.withValues(alpha: 0.3)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(meta.icon, size: 9.5, color: meta.accent),
                      const SizedBox(width: 3.5),
                      Text(
                        s.t(meta.labelKey),
                        style: TextStyle(
                          color: meta.accent,
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 7),
                Text(
                  _formatCopiedTime(entry.copiedAt, s),
                  style: TextStyle(color: c.textMuted, fontSize: 10.5),
                ),
                const SizedBox(width: 7),
                Text(
                  '·',
                  style: TextStyle(color: c.textDisabled, fontSize: 10.5),
                ),
                const SizedBox(width: 7),
                Flexible(
                  child: Text(
                    _formatEntryStats(entry, s),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _monoStyle.copyWith(color: c.textMuted, fontSize: 10.5),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ClipboardDetail extends StatefulWidget {
  const _ClipboardDetail({
    super.key,
    required this.entry,
    required this.strings,
    required this.compact,
    required this.activeTerminalLabel,
    required this.onBack,
    required this.onCopy,
    required this.onTogglePin,
    required this.onDelete,
    required this.onInsertToTerminal,
  });

  final ClipboardEntryModel entry;
  final OrbitStrings strings;
  final bool compact;
  final String? activeTerminalLabel;
  final VoidCallback onBack;
  final Future<void> Function() onCopy;
  final VoidCallback onTogglePin;
  final VoidCallback onDelete;
  final Future<void> Function()? onInsertToTerminal;

  @override
  State<_ClipboardDetail> createState() => _ClipboardDetailState();
}

class _ClipboardDetailState extends State<_ClipboardDetail> {
  bool _copied = false;
  Timer? _resetTimer;

  @override
  void dispose() {
    _resetTimer?.cancel();
    super.dispose();
  }

  Future<void> _handleCopy() async {
    await widget.onCopy();
    if (!mounted) return;
    _resetTimer?.cancel();
    setState(() => _copied = true);
    _resetTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final entry = widget.entry;
    final s = widget.strings;
    final compact = widget.compact;
    final meta = _metaForSource(entry.source, c);

    final actionBar = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.onInsertToTerminal != null) ...[
          _InlineActionPill(
            key: const ValueKey('clipboard-detail-insert'),
            icon: LucideIcons.cornerDownLeft,
            label: compact ? null : s.t('clipboard.sendToTerminal'),
            tooltip: widget.activeTerminalLabel != null
                ? '${s.t('clipboard.sendToTerminal')} · ${widget.activeTerminalLabel}'
                : s.t('clipboard.sendToTerminal'),
            accent: c.accentSecondary,
            onTap: () => unawaited(widget.onInsertToTerminal!()),
          ),
          const SizedBox(width: 6),
        ],
        _InlineActionPill(
          key: const ValueKey('clipboard-detail-copy'),
          icon: _copied ? LucideIcons.check : LucideIcons.copy,
          label: _copied ? s.t('clipboard.copied') : s.t('clipboard.copy'),
          tooltip: s.t('clipboard.copy'),
          accent: _copied ? c.accentSecondary : c.accentPrimary,
          highlighted: true,
          onTap: () => unawaited(_handleCopy()),
        ),
        const SizedBox(width: 4),
        OrbitIconAction(
          key: const ValueKey('clipboard-detail-pin'),
          icon: LucideIcons.pin,
          tooltip: entry.pinned ? s.t('clipboard.unpin') : s.t('clipboard.pin'),
          active: entry.pinned,
          size: 13,
          padding: 4.5,
          onTap: widget.onTogglePin,
        ),
        OrbitIconAction(
          key: const ValueKey('clipboard-detail-delete'),
          icon: LucideIcons.trash2,
          tooltip: s.t('clipboard.delete'),
          danger: true,
          size: 13,
          padding: 4.5,
          onTap: widget.onDelete,
        ),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            _CompactBackButton(
              key: const ValueKey('clipboard-detail-back'),
              label: s.t('clipboard.back'),
              onTap: widget.onBack,
            ),
            if (!compact) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2.5),
                decoration: BoxDecoration(
                  color: meta.accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: meta.accent.withValues(alpha: 0.35)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(meta.icon, size: 11, color: meta.accent),
                    const SizedBox(width: 4),
                    Text(
                      s.t(meta.labelKey),
                      style: TextStyle(
                        color: meta.accent,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                _formatCopiedTime(entry.copiedAt, s),
                style: TextStyle(color: c.textMuted, fontSize: 11),
              ),
            ],
            const Spacer(),
            actionBar,
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: Container(
              decoration: BoxDecoration(
                color: c.terminalBg,
                borderRadius: BorderRadius.circular(7),
                border: Border.all(
                  color: _copied ? c.accentSecondary : c.borderControl,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: c.surface2.withValues(alpha: 0.78),
                      border: Border(bottom: BorderSide(color: c.borderSubtle)),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: _copied ? c.accentSecondary : meta.accent,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          _formatEntryStats(entry, s),
                          style: _monoStyle.copyWith(
                            color: c.textSecondary,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            s.t('clipboard.tapToCopyHint'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.right,
                            style: TextStyle(color: c.textMuted, fontSize: 10.5),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(12),
                      child: SelectionContainer.disabled(
                        child: MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: SelectableText(
                            entry.text,
                            key: const ValueKey('clipboard-detail-text'),
                            onTap: () => unawaited(_handleCopy()),
                            style: _monoStyle.copyWith(
                              color: c.textPrimary,
                              fontSize: 12.5,
                              height: 1.5,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _CompactFilterChip extends StatelessWidget {
  const _CompactFilterChip({
    required this.label,
    required this.count,
    required this.icon,
    required this.accent,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final int count;
  final IconData icon;
  final Color accent;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      onTap: onTap,
      builder: (context, hovered, _) {
        final bg = selected
            ? accent.withValues(alpha: 0.16)
            : (hovered ? c.surface2 : c.surface1);
        final border = selected
            ? accent.withValues(alpha: 0.55)
            : (hovered ? c.borderControl : c.borderSubtle);
        return AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 11.5,
                color: selected
                    ? accent
                    : (hovered ? c.textPrimary : c.textMuted),
              ),
              const SizedBox(width: 4.5),
              Text(
                label,
                style: TextStyle(
                  color: selected
                      ? c.textPrimary
                      : (hovered ? c.textPrimary : c.textSecondary),
                  fontSize: 11.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
              const SizedBox(width: 4.5),
              Text(
                '$count',
                style: _monoStyle.copyWith(
                  color: selected ? accent : c.textMuted,
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _InlineActionPill extends StatelessWidget {
  const _InlineActionPill({
    super.key,
    required this.icon,
    this.label,
    required this.tooltip,
    required this.accent,
    required this.onTap,
    this.highlighted = false,
  });

  final IconData icon;
  final String? label;
  final String tooltip;
  final Color accent;
  final VoidCallback onTap;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Tooltip(
      message: tooltip,
      child: OrbitPressable(
        pressScale: 0.94,
        onTap: onTap,
        builder: (context, hovered, _) {
          final active = highlighted || hovered;
          return AnimatedContainer(
            duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
            padding: EdgeInsets.symmetric(
              horizontal: label != null ? 7 : 5.5,
              vertical: 3.5,
            ),
            decoration: BoxDecoration(
              color: active
                  ? accent.withValues(alpha: 0.16)
                  : c.surface2.withValues(alpha: 0.85),
              borderRadius: BorderRadius.circular(5),
              border: Border.all(
                color: active ? accent.withValues(alpha: 0.5) : c.borderSubtle,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 11.5, color: active ? accent : c.textSecondary),
                if (label != null) ...[
                  const SizedBox(width: 4),
                  Text(
                    label!,
                    style: TextStyle(
                      color: active ? accent : c.textSecondary,
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

class _CompactBackButton extends StatelessWidget {
  const _CompactBackButton({super.key, required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      onTap: onTap,
      builder: (context, hovered, _) => AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
        decoration: BoxDecoration(
          color: hovered ? c.surface2 : c.surface1,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: hovered ? c.accentPrimaryRing : c.borderControl,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              LucideIcons.arrowLeft,
              size: 13,
              color: hovered ? c.accentPrimary : c.textSecondary,
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                color: hovered ? c.textPrimary : c.textSecondary,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ClipboardEmptyState extends StatelessWidget {
  const _ClipboardEmptyState({
    required this.icon,
    required this.accent,
    required this.title,
    this.subtitle,
    this.actionIcon,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final Color accent;
  final String title;
  final String? subtitle;
  final IconData? actionIcon;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Center(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 360),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 18),
        decoration: BoxDecoration(
          color: c.surface1,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: c.border),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: accent.withValues(alpha: 0.35)),
              ),
              child: Icon(icon, size: 16, color: accent),
            ),
            const SizedBox(height: 10),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: c.textPrimary,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (subtitle != null) ...[
              const SizedBox(height: 5),
              Text(
                subtitle!,
                textAlign: TextAlign.center,
                style: TextStyle(color: c.textMuted, fontSize: 11.5, height: 1.45),
              ),
            ],
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: onAction,
                icon: Icon(actionIcon ?? LucideIcons.rotateCcw, size: 13),
                label: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
