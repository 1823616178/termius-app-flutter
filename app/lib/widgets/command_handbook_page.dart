import 'dart:async';

import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../l10n/strings.dart';
import '../models/command_manual.dart';
import '../state/workbench_controller.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

typedef _ManualFocus = ({String command, int? option, int? example});

class CommandHandbookPage extends StatefulWidget {
  const CommandHandbookPage({super.key, required this.controller});

  final WorkbenchController controller;

  @override
  State<CommandHandbookPage> createState() => _CommandHandbookPageState();
}

class _CommandHandbookPageState extends State<CommandHandbookPage> {
  AssetBundle? _bundle;
  late Future<List<CommandManual>> _manuals;
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  String? _selectedCategory;
  _ManualFocus? _focus;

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
      _selectedCategory = null;
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bundle = DefaultAssetBundle.of(context);
    if (bundle != _bundle) {
      _bundle = bundle;
      _manuals = CommandManual.loadAll(bundle);
    }
  }

  void _openManual(CommandManual manual) {
    _focus = null;
    widget.controller.selectManual(manual);
  }

  void _openManualAtOption(CommandManual manual, int index) {
    _focus = (command: manual.command, option: index, example: null);
    widget.controller.selectManual(manual);
  }

  void _openManualAtExample(CommandManual manual, int index) {
    _focus = (command: manual.command, option: null, example: index);
    widget.controller.selectManual(manual);
  }

  Future<void> _copyCode(String code) async {
    await Clipboard.setData(ClipboardData(text: code));
    widget.controller.showNotice(widget.controller.strings.t('handbook.copiedNotice'));
  }

  Future<void> _insertToTerminal(String code) async {
    final pane = widget.controller.focusedPane;
    if (pane == null || pane.state != 'running') return;
    await widget.controller.sendInput(pane.sessionId, code);
    widget.controller.setPage(OrbitPage.workspace);
    widget.controller.showNotice(widget.controller.strings.t('handbook.sentNotice'));
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final strings = controller.strings;
    final selected = controller.selectedManual;
    final c = context.orbit;
    final reduced = OrbitMotion.reduced(context);
    final activePane = controller.focusedPane;
    final canSendToTerminal = activePane != null && activePane.state == 'running';
    final focus = _focus;
    final focusOption =
        focus != null && focus.command == selected?.command ? focus.option : null;
    final focusExample =
        focus != null && focus.command == selected?.command ? focus.example : null;

    return ColoredBox(
      color: c.appBg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 680;
          final horizontalPad = compact ? 14.0 : 28.0;
          final verticalPad = compact ? 12.0 : 20.0;

          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 980),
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
                          begin: const Offset(0, 0.015),
                          end: Offset.zero,
                        ).animate(animation),
                        child: child,
                      ),
                    );
                  },
                  child: selected != null
                      ? _ManualDetail(
                          key: ValueKey('manual-detail-${selected.command}'),
                          manual: selected,
                          strings: strings,
                          compact: compact,
                          activeTerminalLabel:
                              canSendToTerminal ? activePane.title : null,
                          focusOptionIndex: focusOption,
                          focusExampleIndex: focusExample,
                          onBack: () => controller.selectManual(null),
                          onCopy: _copyCode,
                          onInsertToTerminal:
                              canSendToTerminal ? _insertToTerminal : null,
                        )
                      : _ManualCatalog(
                          key: const ValueKey('manual-catalog'),
                          manualsFuture: _manuals,
                          strings: strings,
                          compact: compact,
                          searchController: _searchCtrl,
                          query: _query,
                          selectedCategory: _selectedCategory,
                          onSelectCategory: (cat) =>
                              setState(() => _selectedCategory = cat),
                          onResetFilters: _resetFilters,
                          onOpenManual: _openManual,
                          onOpenManualAtOption: _openManualAtOption,
                          onOpenManualAtExample: _openManualAtExample,
                          onCopySyntax: _copyCode,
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

const _codeStyle = TextStyle(fontFamily: 'JetBrains Mono');

typedef _CategoryStyle = ({IconData icon, Color accent});

_CategoryStyle _styleForCategory(String category, OrbitColorTokens c) {
  if (category.contains('诊断')) {
    return (icon: LucideIcons.radar, accent: const Color(0xFF4FB3C4));
  }
  if (category.contains('网络') || category.toLowerCase().contains('net')) {
    return (icon: LucideIcons.network, accent: c.accentPrimary);
  }
  if (category.contains('连接') ||
      category.contains('端口') ||
      category.toLowerCase().contains('port')) {
    return (icon: LucideIcons.plugZap, accent: c.accentSecondary);
  }
  if (category.contains('进程') || category.toLowerCase().contains('proc')) {
    return (icon: LucideIcons.cpu, accent: const Color(0xFF67A8E5));
  }
  if (category.contains('密钥') || category.contains('安全')) {
    return (icon: LucideIcons.keyRound, accent: c.warning);
  }
  if (category.contains('服务') || category.contains('日志')) {
    return (icon: LucideIcons.server, accent: const Color(0xFF9C8CE0));
  }
  if (category.contains('文件') ||
      category.contains('磁盘') ||
      category.contains('存储')) {
    return (icon: LucideIcons.hardDrive, accent: const Color(0xFF8FB573));
  }
  return (icon: LucideIcons.terminal, accent: c.accentPrimary);
}

class _ManualCatalog extends StatelessWidget {
  const _ManualCatalog({
    super.key,
    required this.manualsFuture,
    required this.strings,
    required this.compact,
    required this.searchController,
    required this.query,
    required this.selectedCategory,
    required this.onSelectCategory,
    required this.onResetFilters,
    required this.onOpenManual,
    required this.onOpenManualAtOption,
    required this.onOpenManualAtExample,
    required this.onCopySyntax,
  });

  final Future<List<CommandManual>> manualsFuture;
  final OrbitStrings strings;
  final bool compact;
  final TextEditingController searchController;
  final String query;
  final String? selectedCategory;
  final ValueChanged<String?> onSelectCategory;
  final VoidCallback onResetFilters;
  final ValueChanged<CommandManual> onOpenManual;
  final void Function(CommandManual manual, int index) onOpenManualAtOption;
  final void Function(CommandManual manual, int index) onOpenManualAtExample;
  final Future<void> Function(String) onCopySyntax;

  Widget _buildCatalogList(
    BuildContext context,
    List<CommandManual> filtered,
  ) {
    if (filtered.isEmpty) {
      return _HandbookStatusState(
        icon: LucideIcons.searchX,
        accent: context.orbit.textMuted,
        message: strings.t('handbook.noMatch'),
        actionLabel: strings.t('handbook.resetFilter'),
        onAction: onResetFilters,
      );
    }
    return ListView(
      key: const PageStorageKey('command-handbook-list'),
      primary: false,
      padding: const EdgeInsets.only(top: 6, bottom: 20),
      children: [
        for (var i = 0; i < filtered.length; i++) ...[
          if (i == 0 || filtered[i].category != filtered[i - 1].category)
            _CategorySectionHeader(
              title: filtered[i].category,
              count: filtered
                  .where((m) => m.category == filtered[i].category)
                  .length,
              strings: strings,
              first: i == 0,
            ),
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _CommandCatalogCard(
              manual: filtered[i],
              strings: strings,
              compact: compact,
              onTap: () => onOpenManual(filtered[i]),
              onCopySyntax: () => onCopySyntax(filtered[i].syntax),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSearchResults(
    BuildContext context,
    List<CommandManual> scoped,
  ) {
    final c = context.orbit;
    final needle = query.trim().toLowerCase();
    final commandMatches = <CommandManual>[];
    final optionMatches = <(CommandManual, int)>[];
    final exampleMatches = <(CommandManual, int)>[];
    for (final manual in scoped) {
      if (manual.command.toLowerCase().contains(needle) ||
          manual.summary.toLowerCase().contains(needle) ||
          manual.category.toLowerCase().contains(needle) ||
          manual.platform.toLowerCase().contains(needle) ||
          manual.syntax.toLowerCase().contains(needle)) {
        commandMatches.add(manual);
      }
      for (var i = 0; i < manual.options.length; i++) {
        final option = manual.options[i];
        if (option.flag.toLowerCase().contains(needle) ||
            option.description.toLowerCase().contains(needle) ||
            (option.example?.toLowerCase().contains(needle) ?? false)) {
          optionMatches.add((manual, i));
        }
      }
      for (var i = 0; i < manual.examples.length; i++) {
        final example = manual.examples[i];
        if (example.title.toLowerCase().contains(needle) ||
            example.code.toLowerCase().contains(needle) ||
            example.explanation.toLowerCase().contains(needle) ||
            (example.note?.toLowerCase().contains(needle) ?? false)) {
          exampleMatches.add((manual, i));
        }
      }
    }
    if (commandMatches.isEmpty &&
        optionMatches.isEmpty &&
        exampleMatches.isEmpty) {
      return _HandbookStatusState(
        icon: LucideIcons.searchX,
        accent: c.textMuted,
        message: strings.t('handbook.noMatch'),
        actionLabel: strings.t('handbook.resetFilter'),
        onAction: onResetFilters,
      );
    }
    return ListView(
      key: const ValueKey('handbook-search-results'),
      primary: false,
      padding: const EdgeInsets.only(top: 6, bottom: 20),
      children: [
        if (commandMatches.isNotEmpty) ...[
          _SearchSectionHeader(
            icon: LucideIcons.terminal,
            accent: c.accentPrimary,
            title: strings.t('handbook.searchCommands'),
            count: commandMatches.length,
            first: true,
          ),
          for (final manual in commandMatches)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _CommandCatalogCard(
                manual: manual,
                strings: strings,
                compact: compact,
                onTap: () => onOpenManual(manual),
                onCopySyntax: () => onCopySyntax(manual.syntax),
              ),
            ),
        ],
        if (optionMatches.isNotEmpty) ...[
          _SearchSectionHeader(
            icon: LucideIcons.slidersHorizontal,
            accent: c.accentSecondary,
            title: strings.t('handbook.searchOptions'),
            count: optionMatches.length,
            first: commandMatches.isEmpty,
          ),
          for (final (manual, index) in optionMatches)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _SearchResultRow(
                key: ValueKey('search-option-${manual.command}-$index'),
                command: manual.command,
                title: manual.options[index].flag,
                titleStyle: _codeStyle.copyWith(
                  color: c.accentPrimary,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                ),
                subtitle: manual.options[index].description,
                code: manual.options[index].example,
                accent: c.accentSecondary,
                onTap: () => onOpenManualAtOption(manual, index),
              ),
            ),
        ],
        if (exampleMatches.isNotEmpty) ...[
          _SearchSectionHeader(
            icon: LucideIcons.codeXml,
            accent: c.warning,
            title: strings.t('handbook.searchExamples'),
            count: exampleMatches.length,
            first: commandMatches.isEmpty && optionMatches.isEmpty,
          ),
          for (final (manual, index) in exampleMatches)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _SearchResultRow(
                key: ValueKey('search-example-${manual.command}-$index'),
                command: manual.command,
                title: manual.examples[index].title,
                subtitle: manual.examples[index].explanation,
                code: manual.examples[index].code,
                accent: c.warning,
                onTap: () => onOpenManualAtExample(manual, index),
              ),
            ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;

    return FutureBuilder<List<CommandManual>>(
      future: manualsFuture,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return _HandbookStatusState(
            icon: LucideIcons.triangleAlert,
            accent: c.error,
            message: strings.t('handbook.error'),
          );
        }
        final manuals = snapshot.data;
        if (manuals == null) {
          return Center(
            child: SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: c.accentPrimary,
              ),
            ),
          );
        }
        if (manuals.isEmpty) {
          return _HandbookStatusState(
            icon: LucideIcons.bookOpen,
            accent: c.accentPrimary,
            message: strings.t('handbook.empty'),
          );
        }

        // Preserve category order from sorted manuals.
        final categoryCounts = <String, int>{};
        for (final m in manuals) {
          categoryCounts[m.category] = (categoryCounts[m.category] ?? 0) + 1;
        }
        final categories = categoryCounts.keys.toList(growable: false);

        final scoped = selectedCategory == null
            ? manuals
            : manuals
                .where((m) => m.category == selectedCategory)
                .toList(growable: false);
        final isSearching = query.trim().isNotEmpty;

        final searchField = SizedBox(
          width: compact ? double.infinity : 290,
          child: OrbitFocusRing(
            child: TextField(
              controller: searchController,
              textAlignVertical: TextAlignVertical.center,
              style: TextStyle(color: c.textPrimary, fontSize: 13),
              decoration: InputDecoration(
                hintText: strings.t('handbook.searchHint'),
                prefixIcon: Icon(
                  LucideIcons.search,
                  size: 14,
                  color: c.textMuted,
                ),
                prefixIconConstraints:
                    const BoxConstraints(minWidth: 36, minHeight: 36),
                suffixIcon: query.isNotEmpty
                    ? Center(
                        widthFactor: 1.0,
                        child: OrbitClearButton(onTap: searchController.clear),
                      )
                    : null,
                suffixIconConstraints:
                    const BoxConstraints(minWidth: 32, minHeight: 36),
                isDense: true,
              ),
            ),
          ),
        );

        final headerIdentity = Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    c.accentPrimarySoft,
                    c.surface2,
                  ],
                ),
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: c.accentPrimaryRing),
                boxShadow: [
                  BoxShadow(
                    color: c.accentPrimary.withValues(alpha: 0.14),
                    blurRadius: 12,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Icon(
                LucideIcons.bookOpenText,
                size: 18,
                color: c.accentPrimary,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          strings.t('nav.handbook'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: c.surface2,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: c.borderSubtle),
                        ),
                        child: Text(
                          '${manuals.length} ${strings.t('handbook.commandsCount')}',
                          style: TextStyle(
                            color: c.textSecondary,
                            fontSize: 10.5,
                            fontFamily: 'JetBrains Mono',
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    strings.t('handbook.subtitle'),
                    maxLines: compact ? 2 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.textMuted, fontSize: 12),
                  ),
                ],
              ),
            ),
          ],
        );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Editorial header + search bar
            if (compact) ...[
              headerIdentity,
              const SizedBox(height: 10),
              searchField,
            ] else
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(child: headerIdentity),
                  const SizedBox(width: 16),
                  searchField,
                ],
              ),
            const SizedBox(height: 12),
            // Category filter pills
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _CategoryChip(
                  label: strings.t('handbook.allCategories'),
                  count: manuals.length,
                  icon: LucideIcons.layoutGrid,
                  accent: c.accentPrimary,
                  selected: selectedCategory == null,
                  onTap: () => onSelectCategory(null),
                ),
                for (final cat in categories)
                  _CategoryChip(
                    label: cat,
                    count: categoryCounts[cat] ?? 0,
                    icon: _styleForCategory(cat, c).icon,
                    accent: _styleForCategory(cat, c).accent,
                    selected: selectedCategory == cat,
                    onTap: () => onSelectCategory(
                      selectedCategory == cat ? null : cat,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Divider(height: 1, thickness: 1, color: c.borderSubtle),
            const SizedBox(height: 6),
            // Global search results or grouped command catalog list
            Expanded(
              child: isSearching
                  ? _buildSearchResults(context, scoped)
                  : _buildCatalogList(context, scoped),
            ),
          ],
        );
      },
    );
  }
}

class _CategoryChip extends StatelessWidget {
  const _CategoryChip({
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
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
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
                size: 13,
                color: selected
                    ? accent
                    : (hovered ? c.textPrimary : c.textMuted),
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: selected
                      ? c.textPrimary
                      : (hovered ? c.textPrimary : c.textSecondary),
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1),
                decoration: BoxDecoration(
                  color: selected ? accent.withValues(alpha: 0.22) : c.surface2,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '$count',
                  style: TextStyle(
                    color: selected ? accent : c.textMuted,
                    fontSize: 10,
                    fontFamily: 'JetBrains Mono',
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _CategorySectionHeader extends StatelessWidget {
  const _CategorySectionHeader({
    required this.title,
    required this.count,
    required this.strings,
    required this.first,
  });

  final String title;
  final int count;
  final OrbitStrings strings;
  final bool first;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final style = _styleForCategory(title, c);
    return Padding(
      padding: EdgeInsets.only(top: first ? 4 : 14, bottom: 10),
      child: Semantics(
        header: true,
        child: Row(
          children: [
            Container(
              width: 3,
              height: 15,
              decoration: BoxDecoration(
                color: style.accent,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 8),
            Icon(style.icon, size: 14, color: style.accent),
            const SizedBox(width: 6),
            Text(
              title,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    color: c.textPrimary,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.3,
                  ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Container(
                height: 1,
                color: c.borderSubtle.withValues(alpha: 0.7),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              '$count ${strings.t('handbook.commandsCount')}',
              style: TextStyle(
                color: c.textMuted,
                fontSize: 11,
                fontFamily: 'JetBrains Mono',
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SearchSectionHeader extends StatelessWidget {
  const _SearchSectionHeader({
    required this.icon,
    required this.accent,
    required this.title,
    required this.count,
    required this.first,
  });

  final IconData icon;
  final Color accent;
  final String title;
  final int count;
  final bool first;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Padding(
      padding: EdgeInsets.only(top: first ? 4 : 14, bottom: 10),
      child: Semantics(
        header: true,
        child: Row(
          children: [
            Container(
              width: 3,
              height: 15,
              decoration: BoxDecoration(
                color: accent,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 8),
            Icon(icon, size: 14, color: accent),
            const SizedBox(width: 6),
            Text(
              title,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    color: c.textPrimary,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.3,
                  ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Container(
                height: 1,
                color: c.borderSubtle.withValues(alpha: 0.7),
              ),
            ),
            const SizedBox(width: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
              decoration: BoxDecoration(
                color: c.surface2,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: c.borderSubtle),
              ),
              child: Text(
                '$count',
                style: TextStyle(
                  color: c.textMuted,
                  fontSize: 10.5,
                  fontFamily: 'JetBrains Mono',
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SearchResultRow extends StatelessWidget {
  const _SearchResultRow({
    super.key,
    required this.command,
    required this.title,
    this.titleStyle,
    this.subtitle,
    this.code,
    required this.accent,
    required this.onTap,
  });

  final String command;
  final String title;
  final TextStyle? titleStyle;
  final String? subtitle;
  final String? code;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitInteractiveCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      borderRadius: 7,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: titleStyle ??
                      TextStyle(
                        color: c.textPrimary,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
              const SizedBox(width: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: accent.withValues(alpha: 0.35)),
                ),
                child: Text(
                  command,
                  style: _codeStyle.copyWith(
                    color: accent,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Icon(LucideIcons.cornerDownLeft, size: 12, color: c.textMuted),
            ],
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 5),
            Text(
              subtitle!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: c.textSecondary,
                fontSize: 12.5,
                height: 1.4,
              ),
            ),
          ],
          if (code != null) ...[
            const SizedBox(height: 7),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
              decoration: BoxDecoration(
                color: c.terminalBg,
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: c.borderSubtle),
              ),
              child: Row(
                children: [
                  Text(
                    r'$',
                    style: _codeStyle.copyWith(
                      color: accent.withValues(alpha: 0.85),
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      code!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _codeStyle.copyWith(
                        color: c.textSecondary,
                        fontSize: 11.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _CommandCatalogCard extends StatefulWidget {
  const _CommandCatalogCard({
    required this.manual,
    required this.strings,
    required this.compact,
    required this.onTap,
    required this.onCopySyntax,
  });

  final CommandManual manual;
  final OrbitStrings strings;
  final bool compact;
  final VoidCallback onTap;
  final Future<void> Function() onCopySyntax;

  @override
  State<_CommandCatalogCard> createState() => _CommandCatalogCardState();
}

class _CommandCatalogCardState extends State<_CommandCatalogCard> {
  bool _hovered = false;
  bool _copied = false;
  Timer? _copyTimer;

  @override
  void dispose() {
    _copyTimer?.cancel();
    super.dispose();
  }

  Future<void> _handleCopySyntax() async {
    await widget.onCopySyntax();
    if (!mounted) return;
    _copyTimer?.cancel();
    setState(() => _copied = true);
    _copyTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final m = widget.manual;
    final s = widget.strings;
    final catStyle = _styleForCategory(m.category, c);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: OrbitInteractiveCard(
        onTap: widget.onTap,
        padding: const EdgeInsets.all(15),
        borderRadius: 8,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                // Prompt emblem
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: catStyle.accent.withValues(alpha: 0.13),
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(
                      color: catStyle.accent.withValues(
                        alpha: _hovered ? 0.55 : 0.32,
                      ),
                    ),
                  ),
                  child: Icon(
                    LucideIcons.terminal,
                    size: 15,
                    color: catStyle.accent,
                  ),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        m.command,
                        style: _codeStyle.copyWith(
                          color: _hovered ? c.accentPrimaryHover : c.textPrimary,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.2,
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: c.surface2,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: c.borderSubtle),
                        ),
                        child: Text(
                          m.platform,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: c.textMuted,
                            fontSize: 10.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                AnimatedContainer(
                  duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                  width: 26,
                  height: 26,
                  decoration: BoxDecoration(
                    color: _hovered ? c.accentPrimarySoft : c.surface2,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: _hovered ? c.accentPrimaryRing : c.borderSubtle,
                    ),
                  ),
                  child: Icon(
                    LucideIcons.chevronRight,
                    size: 14,
                    color: _hovered ? c.accentPrimary : c.textMuted,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              m.summary,
              style: TextStyle(
                color: c.textSecondary,
                fontSize: 13,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 12),
            // Syntax preview bar + meta badges
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: c.terminalBg,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: c.borderSubtle),
              ),
              child: Row(
                children: [
                  Text(
                    r'$',
                    style: _codeStyle.copyWith(
                      color: catStyle.accent.withValues(alpha: 0.85),
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      m.syntax,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _codeStyle.copyWith(
                        color: c.textSecondary,
                        fontSize: 11.5,
                      ),
                    ),
                  ),
                  if (!widget.compact) ...[
                    const SizedBox(width: 10),
                    _MiniStatTag(
                      icon: LucideIcons.slidersHorizontal,
                      text: '${m.options.length} ${s.t('handbook.optionsCount')}',
                    ),
                    const SizedBox(width: 6),
                    _MiniStatTag(
                      icon: LucideIcons.codeXml,
                      text: '${m.examples.length} ${s.t('handbook.examplesCount')}',
                    ),
                  ],
                  const SizedBox(width: 6),
                  Tooltip(
                    message: _copied ? s.t('handbook.copied') : s.t('handbook.copy'),
                    child: OrbitPressable(
                      onTap: _handleCopySyntax,
                      builder: (context, copyHovered, _) => AnimatedContainer(
                        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                        width: 22,
                        height: 22,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: _copied
                              ? c.accentSecondarySoft
                              : (copyHovered ? c.accentPrimarySoft : c.surface1),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: _copied
                                ? c.accentSecondary.withValues(alpha: 0.5)
                                : (copyHovered ? c.accentPrimaryRing : c.borderSubtle),
                          ),
                        ),
                        child: Icon(
                          _copied ? LucideIcons.check : LucideIcons.copy,
                          size: 11,
                          color: _copied
                              ? c.accentSecondary
                              : ((copyHovered || _hovered)
                                  ? c.accentPrimary
                                  : c.textMuted),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniStatTag extends StatelessWidget {
  const _MiniStatTag({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
      decoration: BoxDecoration(
        color: c.surface1,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 10.5, color: c.textMuted),
          const SizedBox(width: 4),
          Text(
            text,
            style: TextStyle(
              color: c.textMuted,
              fontSize: 10.5,
            ),
          ),
        ],
      ),
    );
  }
}

class _ManualDetail extends StatefulWidget {
  const _ManualDetail({
    super.key,
    required this.manual,
    required this.strings,
    required this.compact,
    required this.activeTerminalLabel,
    required this.onBack,
    required this.onCopy,
    required this.onInsertToTerminal,
    this.focusOptionIndex,
    this.focusExampleIndex,
  });

  final CommandManual manual;
  final OrbitStrings strings;
  final bool compact;
  final String? activeTerminalLabel;
  final VoidCallback onBack;
  final Future<void> Function(String) onCopy;
  final Future<void> Function(String)? onInsertToTerminal;
  final int? focusOptionIndex;
  final int? focusExampleIndex;

  @override
  State<_ManualDetail> createState() => _ManualDetailState();
}

class _ManualDetailState extends State<_ManualDetail> {
  late final List<GlobalKey> _optionKeys = List.generate(
    widget.manual.options.length,
    (_) => GlobalKey(),
  );
  late final List<GlobalKey> _exampleKeys = List.generate(
    widget.manual.examples.length,
    (_) => GlobalKey(),
  );
  int? _highlightedOption;
  int? _highlightedExample;
  Timer? _highlightTimer;

  @override
  void initState() {
    super.initState();
    _scheduleFocus();
  }

  @override
  void didUpdateWidget(covariant _ManualDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusOptionIndex != widget.focusOptionIndex ||
        oldWidget.focusExampleIndex != widget.focusExampleIndex) {
      _scheduleFocus();
    }
  }

  @override
  void dispose() {
    _highlightTimer?.cancel();
    super.dispose();
  }

  void _scheduleFocus() {
    final option = widget.focusOptionIndex;
    final example = widget.focusExampleIndex;
    if (option == null && example == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final GlobalKey? key;
      if (option != null) {
        key = option < _optionKeys.length ? _optionKeys[option] : null;
      } else {
        key = example! < _exampleKeys.length ? _exampleKeys[example] : null;
      }
      final ctx = key?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.08,
          duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
          curve: OrbitMotion.out,
        );
      }
      _highlightTimer?.cancel();
      setState(() {
        _highlightedOption = option;
        _highlightedExample = example;
      });
      _highlightTimer = Timer(const Duration(milliseconds: 2200), () {
        if (!mounted) return;
        setState(() {
          _highlightedOption = null;
          _highlightedExample = null;
        });
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final manual = widget.manual;
    final strings = widget.strings;
    final compact = widget.compact;
    final activeTerminalLabel = widget.activeTerminalLabel;
    final onBack = widget.onBack;
    final onCopy = widget.onCopy;
    final onInsertToTerminal = widget.onInsertToTerminal;
    final c = context.orbit;
    final catStyle = _styleForCategory(manual.category, c);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Top navigation breadcrumb bar
        Row(
          children: [
            _BackPillButton(
              label: strings.t('handbook.back'),
              onTap: onBack,
            ),
            if (!compact) ...[
              const SizedBox(width: 10),
              Icon(LucideIcons.chevronRight, size: 13, color: c.textDisabled),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: catStyle.accent.withValues(alpha: 0.13),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: catStyle.accent.withValues(alpha: 0.35),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(catStyle.icon, size: 12, color: catStyle.accent),
                    const SizedBox(width: 5),
                    Text(
                      manual.category,
                      style: TextStyle(
                        color: catStyle.accent,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              const Spacer(),
              if (activeTerminalLabel != null)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(
                    color: c.accentSecondarySoft,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: c.accentSecondary.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: c.accentSecondary,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 200),
                        child: Text(
                          activeTerminalLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: c.accentSecondary,
                            fontSize: 11,
                            fontFamily: 'JetBrains Mono',
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ],
        ),
        const SizedBox(height: 14),
        // Scrollable manual body (MUST remain the first Scrollable descendant).
        // A Column instead of a lazy list so option/example rows are always
        // laid out and can be scrolled to by key when jumping from search.
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
              // Hero Command Header Card
              Container(
                padding: EdgeInsets.all(compact ? 16 : 20),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Color.lerp(c.surface1, catStyle.accent, 0.08)!,
                      c.surface1,
                    ],
                  ),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: Color.lerp(c.border, catStyle.accent, 0.32)!,
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Colors.black26,
                      blurRadius: 14,
                      offset: Offset(0, 6),
                    ),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: compact ? 38 : 44,
                          height: compact ? 38 : 44,
                          decoration: BoxDecoration(
                            color: catStyle.accent.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: catStyle.accent.withValues(alpha: 0.45),
                            ),
                          ),
                          child: Icon(
                            catStyle.icon,
                            size: compact ? 18 : 21,
                            color: catStyle.accent,
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 10,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    manual.command,
                                    style: _codeStyle.copyWith(
                                      color: c.textPrimary,
                                      fontSize: compact ? 20 : 24,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: 0.3,
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 3,
                                    ),
                                    decoration: BoxDecoration(
                                      color: c.surface2,
                                      borderRadius: BorderRadius.circular(5),
                                      border: Border.all(color: c.borderControl),
                                    ),
                                    child: Text(
                                      manual.platform,
                                      style: TextStyle(
                                        color: c.textSecondary,
                                        fontSize: 11,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Text(
                                manual.summary,
                                style: TextStyle(
                                  color: c.textSecondary,
                                  fontSize: 13.5,
                                  height: 1.55,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        _MiniStatTag(
                          icon: catStyle.icon,
                          text: manual.category,
                        ),
                        _MiniStatTag(
                          icon: LucideIcons.slidersHorizontal,
                          text:
                              '${manual.options.length} ${strings.t('handbook.optionsCount')}',
                        ),
                        _MiniStatTag(
                          icon: LucideIcons.codeXml,
                          text:
                              '${manual.examples.length} ${strings.t('handbook.examplesCount')}',
                        ),
                      ],
                    ),
                  ],
                ),
              ),

              // Section 1: Syntax
              _DetailSectionHeading(
                icon: LucideIcons.terminal,
                title: strings.t('handbook.syntax'),
                accent: c.accentPrimary,
              ),
              _TerminalCodeBlock(
                code: manual.syntax,
                badge: 'SYNTAX',
                accent: c.accentPrimary,
                strings: strings,
                onCopy: () => onCopy(manual.syntax),
              ),

              // Section 2: Options & subcommands
              if (manual.options.isNotEmpty) ...[
                _DetailSectionHeading(
                  icon: LucideIcons.slidersHorizontal,
                  title: strings.t('handbook.options'),
                  accent: c.accentPrimary,
                  trailingCount: manual.options.length,
                ),
                Container(
                  decoration: BoxDecoration(
                    color: c.surface1,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: c.border),
                  ),
                  child: Column(
                    children: [
                      for (var i = 0; i < manual.options.length; i++) ...[
                        if (i > 0)
                          Divider(
                            height: 1,
                            thickness: 1,
                            color: c.borderSubtle,
                          ),
                        _OptionRow(
                          key: _optionKeys[i],
                          option: manual.options[i],
                          compact: compact,
                          strings: strings,
                          highlighted: _highlightedOption == i,
                          onCopyExample: onCopy,
                        ),
                      ],
                    ],
                  ),
                ),
              ],

              // Section 3: Examples
              _DetailSectionHeading(
                icon: LucideIcons.codeXml,
                title: strings.t('handbook.examples'),
                accent: c.accentSecondary,
                trailingCount: manual.examples.length,
              ),
              for (var i = 0; i < manual.examples.length; i++)
                Padding(
                  padding: EdgeInsets.only(
                    bottom: i == manual.examples.length - 1 ? 0 : 14,
                  ),
                  child: _ExampleCard(
                    key: _exampleKeys[i],
                    index: i + 1,
                    example: manual.examples[i],
                    strings: strings,
                    highlighted: _highlightedExample == i,
                    onCopy: () => onCopy(manual.examples[i].code),
                    onInsertToTerminal: onInsertToTerminal == null
                        ? null
                        : () => onInsertToTerminal(manual.examples[i].code),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _BackPillButton extends StatelessWidget {
  const _BackPillButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      onTap: onTap,
      builder: (context, hovered, _) => AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6.5),
        decoration: BoxDecoration(
          color: hovered ? c.surface2 : c.surface1,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: hovered ? c.accentPrimaryRing : c.borderControl,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              LucideIcons.arrowLeft,
              size: 14,
              color: hovered ? c.accentPrimary : c.textSecondary,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: hovered ? c.textPrimary : c.textSecondary,
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DetailSectionHeading extends StatelessWidget {
  const _DetailSectionHeading({
    required this.icon,
    required this.title,
    required this.accent,
    this.trailingCount,
  });

  final IconData icon;
  final String title;
  final Color accent;
  final int? trailingCount;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Padding(
      padding: const EdgeInsets.only(top: 22, bottom: 10),
      child: Semantics(
        header: true,
        child: Row(
          children: [
            Container(
              width: 3,
              height: 15,
              decoration: BoxDecoration(
                color: accent,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 8),
            Icon(icon, size: 15, color: accent),
            const SizedBox(width: 7),
            Text(
              title,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    color: c.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
            ),
            if (trailingCount != null) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: c.borderSubtle),
                ),
                child: Text(
                  '$trailingCount',
                  style: TextStyle(
                    color: c.textMuted,
                    fontSize: 10.5,
                    fontFamily: 'JetBrains Mono',
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _OptionRow extends StatelessWidget {
  const _OptionRow({
    super.key,
    required this.option,
    required this.compact,
    required this.strings,
    required this.highlighted,
    required this.onCopyExample,
  });

  final ManualOption option;
  final bool compact;
  final OrbitStrings strings;
  final bool highlighted;
  final Future<void> Function(String) onCopyExample;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final flagBadge = Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: c.accentPrimarySoft,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: c.accentPrimaryRing),
      ),
      child: Text(
        option.flag,
        style: _codeStyle.copyWith(
          color: c.accentPrimary,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
    );

    final desc = Text(
      option.description,
      style: TextStyle(
        color: c.textSecondary,
        fontSize: 13,
        height: 1.5,
      ),
    );

    final example = option.example == null
        ? null
        : _OptionExampleLine(
            code: option.example!,
            strings: strings,
            onCopy: () => onCopyExample(option.example!),
          );

    if (compact) {
      return AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        color: highlighted ? c.accentPrimarySoft : Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            flagBadge,
            const SizedBox(height: 6),
            desc,
            if (example != null) ...[
              const SizedBox(height: 8),
              example,
            ],
          ],
        ),
      );
    }

    return AnimatedContainer(
      duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
      curve: OrbitMotion.out,
      color: highlighted ? c.accentPrimarySoft : Colors.transparent,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 164, maxWidth: 210),
            child: Align(
              alignment: Alignment.centerLeft,
              child: flagBadge,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  desc,
                  if (example != null) ...[
                    const SizedBox(height: 8),
                    example,
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _OptionExampleLine extends StatelessWidget {
  const _OptionExampleLine({
    required this.code,
    required this.strings,
    required this.onCopy,
  });

  final String code;
  final OrbitStrings strings;
  final Future<void> Function() onCopy;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: c.terminalBg,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        children: [
          Text(
            r'$',
            style: _codeStyle.copyWith(
              color: c.accentSecondary.withValues(alpha: 0.9),
              fontSize: 11,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: SelectionArea(
              child: Text(
                code,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: _codeStyle.copyWith(
                  color: c.textSecondary,
                  fontSize: 11.5,
                  height: 1.35,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          Tooltip(
            message: strings.t('handbook.copy'),
            child: OrbitPressable(
              onTap: onCopy,
              builder: (context, hovered, _) => Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(
                  LucideIcons.copy,
                  size: 11.5,
                  color: hovered ? c.accentPrimary : c.textMuted,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ExampleCard extends StatelessWidget {
  const _ExampleCard({
    super.key,
    required this.index,
    required this.example,
    required this.strings,
    required this.highlighted,
    required this.onCopy,
    required this.onInsertToTerminal,
  });

  final int index;
  final ManualExample example;
  final OrbitStrings strings;
  final bool highlighted;
  final Future<void> Function() onCopy;
  final Future<void> Function()? onInsertToTerminal;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final badgeNum = index.toString().padLeft(2, '0');

    return AnimatedContainer(
      duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
      curve: OrbitMotion.out,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.surface1,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(
          color: highlighted ? c.accentSecondary : c.border,
        ),
        boxShadow: highlighted
            ? [
                BoxShadow(
                  color: c.accentSecondary.withValues(alpha: 0.18),
                  blurRadius: 16,
                  offset: const Offset(0, 3),
                ),
              ]
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                decoration: BoxDecoration(
                  color: c.accentSecondarySoft,
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(
                    color: c.accentSecondary.withValues(alpha: 0.42),
                  ),
                ),
                child: Text(
                  badgeNum,
                  style: _codeStyle.copyWith(
                    color: c.accentSecondary,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  example.title,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: c.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _TerminalCodeBlock(
            code: example.code,
            badge: 'SHELL',
            accent: c.accentSecondary,
            strings: strings,
            onCopy: onCopy,
            onInsertToTerminal: onInsertToTerminal,
          ),
          const SizedBox(height: 11),
          Text(
            example.explanation,
            style: TextStyle(
              color: c.textSecondary,
              fontSize: 13,
              height: 1.55,
            ),
          ),
          if (example.note != null) ...[
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(7),
              child: Container(
                decoration: BoxDecoration(
                  color: c.accentPrimarySoft,
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(color: c.accentPrimaryRing),
                ),
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Container(width: 3, color: c.accentPrimary),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(top: 1),
                                child: Icon(
                                  LucideIcons.triangleAlert,
                                  size: 15,
                                  color: c.accentPrimary,
                                ),
                              ),
                              const SizedBox(width: 9),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      strings.t('handbook.caution'),
                                      style: TextStyle(
                                        color: c.accentPrimary,
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      example.note!,
                                      style: TextStyle(
                                        color: c.textPrimary,
                                        fontSize: 12.5,
                                        height: 1.5,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TerminalCodeBlock extends StatefulWidget {
  const _TerminalCodeBlock({
    required this.code,
    required this.badge,
    required this.accent,
    required this.strings,
    required this.onCopy,
    this.onInsertToTerminal,
  });

  final String code;
  final String badge;
  final Color accent;
  final OrbitStrings strings;
  final Future<void> Function() onCopy;
  final Future<void> Function()? onInsertToTerminal;

  @override
  State<_TerminalCodeBlock> createState() => _TerminalCodeBlockState();
}

class _TerminalCodeBlockState extends State<_TerminalCodeBlock> {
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
    _resetTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return ClipRRect(
      borderRadius: BorderRadius.circular(7),
      child: Container(
        decoration: BoxDecoration(
          color: c.terminalBg,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: c.borderControl),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Terminal header bar
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
              decoration: BoxDecoration(
                color: c.surface2.withValues(alpha: 0.72),
                border: Border(bottom: BorderSide(color: c.borderSubtle)),
              ),
              child: Row(
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: widget.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Text(
                    widget.badge,
                    style: _codeStyle.copyWith(
                      color: c.textMuted,
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.9,
                    ),
                  ),
                  const Spacer(),
                  if (widget.onInsertToTerminal != null) ...[
                    _CodeActionButton(
                      icon: LucideIcons.cornerDownLeft,
                      label: widget.strings.t('handbook.sendToTerminal'),
                      accent: c.accentSecondary,
                      onTap: widget.onInsertToTerminal!,
                    ),
                    const SizedBox(width: 6),
                  ],
                  _CodeActionButton(
                    icon: _copied ? LucideIcons.check : LucideIcons.copy,
                    label: _copied
                        ? widget.strings.t('handbook.copied')
                        : widget.strings.t('handbook.copy'),
                    accent: _copied ? c.accentSecondary : c.accentPrimary,
                    highlighted: _copied,
                    onTap: _handleCopy,
                  ),
                ],
              ),
            ),
            // Code body with subtle left accent bar
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 12),
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(
                    color: widget.accent.withValues(alpha: 0.75),
                    width: 2.5,
                  ),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    r'$',
                    style: _codeStyle.copyWith(
                      color: widget.accent,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: SelectionArea(
                      child: Text(
                        widget.code,
                        style: _codeStyle.copyWith(
                          color: c.textPrimary,
                          fontSize: 13,
                          height: 1.45,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CodeActionButton extends StatelessWidget {
  const _CodeActionButton({
    required this.icon,
    required this.label,
    required this.accent,
    required this.onTap,
    this.highlighted = false,
  });

  final IconData icon;
  final String label;
  final Color accent;
  final VoidCallback onTap;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      onTap: onTap,
      builder: (context, hovered, _) {
        final active = highlighted || hovered;
        return AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
          decoration: BoxDecoration(
            color: active
                ? accent.withValues(alpha: 0.16)
                : c.surface1.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: active ? accent.withValues(alpha: 0.5) : c.borderSubtle,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 11.5,
                color: active ? accent : c.textMuted,
              ),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  color: active ? accent : c.textSecondary,
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _HandbookStatusState extends StatelessWidget {
  const _HandbookStatusState({
    required this.icon,
    required this.accent,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final Color accent;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Center(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 360),
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
        decoration: BoxDecoration(
          color: c.surface1,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: c.border),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: accent.withValues(alpha: 0.35)),
              ),
              child: Icon(icon, size: 18, color: accent),
            ),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(color: c.textSecondary, fontSize: 13),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 14),
              OutlinedButton.icon(
                onPressed: onAction,
                icon: const Icon(LucideIcons.rotateCcw, size: 13),
                label: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
