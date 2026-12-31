import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/orbit_models.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import 'local_shell_picker.dart';
import 'orbit_ui.dart';
import 'saved_workspaces.dart';
import 'sword_cat.dart';

/// Lightweight 2D quick-connect workspace welcome view (zero 3D/WebGL overhead).
class WorkspaceWelcomeView extends StatefulWidget {
  const WorkspaceWelcomeView({
    super.key,
    required this.controller,
    required this.onNewHost,
    this.compactShell = false,
  });

  final WorkbenchController controller;
  final VoidCallback onNewHost;
  final bool compactShell;

  @override
  State<WorkspaceWelcomeView> createState() => _WorkspaceWelcomeViewState();
}

class _WorkspaceWelcomeViewState extends State<WorkspaceWelcomeView> {
  final _quickCtrl = TextEditingController();
  String? _quickError;
  bool _catExpanded = false;

  @override
  void dispose() {
    _quickCtrl.dispose();
    super.dispose();
  }

  void _submitQuickConnect() {
    final raw = _quickCtrl.text.trim();
    if (raw.isEmpty) return;
    final atIdx = raw.lastIndexOf('@');
    if (atIdx <= 0 || atIdx == raw.length - 1) {
      setState(
        () => _quickError = widget.controller.strings.t('mobile.invalid'),
      );
      return;
    }
    final user = raw.substring(0, atIdx).trim();
    final hostPort = raw.substring(atIdx + 1).trim();
    final parsed = parseHostPort(hostPort);
    if (user.isEmpty || parsed.address.isEmpty) {
      setState(
        () => _quickError = widget.controller.strings.t('mobile.invalid'),
      );
      return;
    }
    setState(() => _quickError = null);
    widget.controller.openQuickConnect(
      username: user,
      address: parsed.address,
      port: parsed.port,
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = widget.controller.strings;
    final recents = widget.controller.hosts
        .where((h) => h.lastUsedAt != null)
        .take(6)
        .toList();
    final favorites = widget.controller.hosts
        .where((h) => h.favorite)
        .take(6)
        .toList();

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = widget.compactShell || constraints.maxWidth < 640;
        const catGap = 8.0;
        const minDesktopMargin = SwordCat.collapsedWidth + catGap;
        final margin = ((constraints.maxWidth - 820) / 2).clamp(
          compact ? 14.0 : minDesktopMargin,
          double.infinity,
        );
        final catMotionEnabled =
            !OrbitMotion.reduced(context) &&
            TickerMode.valuesOf(context).enabled;
        final catToggleDuration = catMotionEnabled
            ? SwordCat.toggleDuration
            : Duration.zero;
        return Container(
          color: c.appBg,
          alignment: compact ? Alignment.topCenter : Alignment.center,
          child: _WelcomeScrollView(
            compact: compact,
            cat: SwordCat(
              label: s.t('welcome.pet'),
              typing: _quickCtrl.text.isNotEmpty,
              invalid: _quickError != null,
              initialExpanded: _catExpanded,
              onExpandedChanged: (expanded) {
                if (_catExpanded != expanded) {
                  setState(() => _catExpanded = expanded);
                }
              },
            ),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: margin),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (!compact)
                    Row(
                      children: [
                        TweenAnimationBuilder<double>(
                          tween: Tween(end: _catExpanded ? 1.0 : 0.0),
                          duration: catToggleDuration,
                          curve: SwordCat.toggleCurve,
                          builder: (context, reveal, _) {
                            final petSpace =
                                SwordCat.widthForReveal(reveal) + catGap;
                            final titleInset = (petSpace - margin).clamp(
                              0.0,
                              SwordCat.expandedWidth + catGap,
                            );
                            return SizedBox(
                              width: titleInset,
                              height: SwordCat.height,
                            );
                          },
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          child: Container(
                            key: const ValueKey('welcome-brand-icon'),
                            width: 42,
                            height: 42,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(8),
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [c.surface2, c.surfaceChrome],
                              ),
                              border: Border.all(color: c.accentPrimaryRing),
                              boxShadow: [
                                BoxShadow(
                                  color: c.accentPrimary.withValues(
                                    alpha: 0.14,
                                  ),
                                  blurRadius: 12,
                                  offset: const Offset(0, 5),
                                ),
                              ],
                            ),
                            child: Icon(
                              LucideIcons.terminal,
                              color: c.accentPrimary,
                              size: 22,
                            ),
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  s.t('app.name'),
                                  style: Theme.of(context).textTheme.titleLarge
                                      ?.copyWith(fontSize: 22),
                                ),
                                Text(
                                  s.t('welcome.subtitle'),
                                  style: TextStyle(
                                    color: c.textMuted,
                                    fontSize: 12.5,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  // Quick Connect Bar
                  Container(
                    key: const ValueKey('welcome-quick-connect'),
                    padding: compact
                        ? const EdgeInsets.fromLTRB(12, 4, 12, 14)
                        : const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: compact
                            ? [
                                c.surface2,
                                Color.alphaBlend(
                                  c.accentSecondarySoft,
                                  c.surfaceChrome,
                                ),
                              ]
                            : [c.surface1, c.surfaceChrome],
                      ),
                      borderRadius: BorderRadius.circular(compact ? 16 : 6),
                      border: Border.all(
                        color: compact ? c.accentPrimaryRing : c.border,
                      ),
                      boxShadow: compact
                          ? [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.16),
                                blurRadius: 16,
                                offset: const Offset(0, 6),
                              ),
                            ]
                          : null,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (compact)
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              TweenAnimationBuilder<double>(
                                tween: Tween(end: _catExpanded ? 1.0 : 0.0),
                                duration: catToggleDuration,
                                curve: SwordCat.toggleCurve,
                                builder: (context, reveal, _) {
                                  final petSpace =
                                      SwordCat.widthForReveal(reveal) + catGap;
                                  final compactInset =
                                      (petSpace - margin - 12).clamp(
                                        0.0,
                                        SwordCat.expandedWidth + catGap,
                                      );
                                  return SizedBox(
                                    width: compactInset,
                                    height: SwordCat.height,
                                  );
                                },
                              ),
                              Expanded(
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    4,
                                    10,
                                    0,
                                    14,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '>_ SSH',
                                        style: TextStyle(
                                          color: c.accentSecondary,
                                          fontFamily: 'JetBrains Mono',
                                          fontWeight: FontWeight.w700,
                                          fontSize: 13,
                                        ),
                                      ),
                                      Text(
                                        s.t('mobile.quick'),
                                        style: Theme.of(
                                          context,
                                        ).textTheme.titleLarge,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        Row(
                          children: [
                            Expanded(
                              child: OrbitFocusRing(
                                child: TextField(
                                  controller: _quickCtrl,
                                  autocorrect: false,
                                  enableSuggestions: false,
                                  keyboardType: compact
                                      ? TextInputType.emailAddress
                                      : null,
                                  textInputAction: compact
                                      ? TextInputAction.go
                                      : null,
                                  onChanged: (_) =>
                                      setState(() => _quickError = null),
                                  onSubmitted: (_) => _submitQuickConnect(),
                                  textAlignVertical: TextAlignVertical.center,
                                  style: TextStyle(
                                    color: c.textPrimary,
                                    fontFamily: 'JetBrains Mono',
                                    fontFamilyFallback: const [
                                      'Cascadia Mono',
                                      'Consolas',
                                      'monospace',
                                    ],
                                    fontSize: 13,
                                  ),
                                  decoration: InputDecoration(
                                    contentPadding: compact
                                        ? const EdgeInsets.symmetric(
                                            horizontal: 12,
                                            vertical: 14,
                                          )
                                        : null,
                                    hintStyle: compact
                                        ? TextStyle(
                                            color: c.textSecondary,
                                            fontSize: 13,
                                          )
                                        : null,
                                    hintText: compact
                                        ? 'user@host[:port]'
                                        : s.t('welcome.quickConnectHint'),
                                    prefixIcon: compact
                                        ? null
                                        : Icon(
                                            LucideIcons.zap,
                                            size: 15,
                                            color: c.accentPrimary,
                                          ),
                                    prefixIconConstraints: const BoxConstraints(
                                      minWidth: 36,
                                      minHeight: 36,
                                    ),
                                    suffixIcon: _quickCtrl.text.isEmpty
                                        ? null
                                        : compact
                                        ? IconButton(
                                            tooltip: s.t('mobile.clear'),
                                            icon: const Icon(
                                              LucideIcons.x,
                                              size: 18,
                                            ),
                                            onPressed: () {
                                              _quickCtrl.clear();
                                              setState(
                                                () => _quickError = null,
                                              );
                                            },
                                          )
                                        : Center(
                                            widthFactor: 1.0,
                                            child: OrbitClearButton(
                                              onTap: () {
                                                _quickCtrl.clear();
                                                setState(
                                                  () => _quickError = null,
                                                );
                                              },
                                            ),
                                          ),
                                    constraints: compact
                                        ? const BoxConstraints(minHeight: 50)
                                        : null,
                                    suffixIconConstraints: compact
                                        ? const BoxConstraints.tightFor(
                                            width: 48,
                                            height: 48,
                                          )
                                        : const BoxConstraints(
                                            minWidth: 32,
                                            minHeight: 36,
                                          ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            if (compact)
                              IconButton.filled(
                                tooltip: s.t('welcome.connect'),
                                onPressed: _submitQuickConnect,
                                style: IconButton.styleFrom(
                                  backgroundColor: c.accentPrimary,
                                  foregroundColor: c.textOnAccent,
                                  minimumSize: const Size.square(50),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(14),
                                  ),
                                ),
                                icon: const Icon(
                                  LucideIcons.arrowRight,
                                  size: 24,
                                ),
                              )
                            else
                              ElevatedButton.icon(
                                onPressed: _submitQuickConnect,
                                icon: const Icon(
                                  LucideIcons.arrowRight,
                                  size: 15,
                                ),
                                label: Text(s.t('welcome.connect')),
                                style: ElevatedButton.styleFrom(
                                  minimumSize: const Size(0, 36),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        AnimatedSize(
                          duration: OrbitMotion.durationOf(
                            context,
                            OrbitMotion.fast,
                          ),
                          curve: OrbitMotion.out,
                          alignment: Alignment.topLeft,
                          child: _quickError == null
                              ? const SizedBox.shrink()
                              : Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: Row(
                                    children: [
                                      Icon(
                                        LucideIcons.alertCircle,
                                        size: 13,
                                        color: c.error,
                                      ),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          _quickError!,
                                          style: TextStyle(
                                            color: c.error,
                                            fontSize: 12,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                        ),
                      ],
                    ),
                  ),
                  if (widget.controller.localShells.isNotEmpty ||
                      widget.controller.localShellsLoading) ...[
                    SizedBox(height: compact ? 12 : 16),
                    LocalShellEnvironmentsCard(
                      controller: widget.controller,
                      compact: compact,
                    ),
                  ],
                  if (widget.controller.workspaces.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    WorkspaceCards(controller: widget.controller, compact: widget.compactShell || isMobilePlatform),
                  ],
                  SizedBox(height: compact ? 16 : 20),
                  if (compact) ...[
                    if (favorites.isNotEmpty)
                      _HostCardSection(
                        title: s.t('welcome.favorites'),
                        icon: LucideIcons.star,
                        hosts: favorites,
                        controller: widget.controller,
                        compact: true,
                      ),
                    if (favorites.isNotEmpty && recents.isNotEmpty)
                      const SizedBox(height: 14),
                    if (recents.isNotEmpty)
                      _HostCardSection(
                        title: s.t('welcome.recents'),
                        icon: LucideIcons.clock,
                        hosts: recents,
                        controller: widget.controller,
                        compact: true,
                      )
                    else if (favorites.isEmpty)
                      _HostCardSection(
                        title: s.t('mobile.saved'),
                        icon: LucideIcons.server,
                        hosts: widget.controller.hosts.take(6).toList(),
                        emptyText: s.t('mobile.empty'),
                        controller: widget.controller,
                        compact: true,
                        trailing: IconButton(
                          tooltip: s.t('hosts.new'),
                          icon: Icon(LucideIcons.plus, color: c.accentPrimary),
                          onPressed: widget.onNewHost,
                        ),
                      ),
                  ] else
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: _HostCardSection(
                            title: s.t('welcome.recents'),
                            icon: LucideIcons.clock,
                            hosts: recents,
                            emptyText: s.t('welcome.noRecents'),
                            controller: widget.controller,
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: _HostCardSection(
                            title: s.t('welcome.favorites'),
                            icon: LucideIcons.star,
                            hosts: favorites,
                            emptyText: '标记主机为收藏后会固定显示在此处',
                            controller: widget.controller,
                            trailing: OrbitToolbarButton(
                              icon: LucideIcons.plus,
                              label: s.t('hosts.new'),
                              active: true,
                              height: 27,
                              onTap: widget.onNewHost,
                            ),
                          ),
                        ),
                      ],
                    ),
                  SizedBox(height: compact ? 16 : 20),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: compact
                          ? c.surface1.withValues(alpha: 0.86)
                          : c.surface1,
                      borderRadius: BorderRadius.circular(compact ? 12 : 5),
                      border: Border.all(color: c.borderSubtle),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          compact || isMobilePlatform
                              ? LucideIcons.smartphone
                              : LucideIcons.keyboard,
                          size: 14,
                          color: c.accentPrimary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            compact || isMobilePlatform
                                ? s.t('mobile.hint')
                                : s.t('welcome.shortcuts'),
                            style: TextStyle(color: c.textMuted, fontSize: 12),
                          ),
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
}

/// Keep the pet flush with the sidebar even when the form is centered.
class _WelcomeScrollView extends StatelessWidget {
  const _WelcomeScrollView({
    required this.compact,
    required this.cat,
    required this.child,
  });

  final bool compact;
  final Widget cat;
  final Widget child;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    keyboardDismissBehavior: compact
        ? ScrollViewKeyboardDismissBehavior.onDrag
        : ScrollViewKeyboardDismissBehavior.manual,
    padding: compact
        ? const EdgeInsets.symmetric(vertical: 14)
        : const EdgeInsets.fromLTRB(0, 14, 0, 32),
    child: Stack(
      children: [
        child,
        Positioned(left: 0, top: compact ? 5 : 0, child: cat),
      ],
    ),
  );
}

class _HostCardSection extends StatelessWidget {
  const _HostCardSection({
    required this.title,
    required this.icon,
    required this.hosts,
    this.emptyText = '',
    required this.controller,
    this.compact = false,
    this.trailing,
  });

  final String title;
  final IconData icon;
  final List<HostModel> hosts;
  final String emptyText;
  final WorkbenchController controller;
  final bool compact;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final radius = compact ? 14.0 : 6.0;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: compact
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [c.surface1, c.surfaceChrome],
              )
            : null,
        color: compact ? null : c.surface1,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: compact ? c.borderControl : c.border),
        boxShadow: compact
            ? [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.14),
                  blurRadius: 14,
                  offset: const Offset(0, 5),
                ),
              ]
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: compact ? 28 : 24,
                height: compact ? 28 : 24,
                decoration: BoxDecoration(
                  color: c.accentPrimarySoft,
                  borderRadius: BorderRadius.circular(compact ? 9 : 5),
                  border: Border.all(color: c.accentPrimaryRing),
                ),
                child: Icon(
                  icon,
                  size: compact ? 15 : 13,
                  color: c.accentPrimary,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: compact ? 14 : 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              ?trailing,
            ],
          ),
          const SizedBox(height: 12),
          if (hosts.isEmpty)
            Padding(
              padding: EdgeInsets.symmetric(vertical: compact ? 4 : 18),
              child: Text(
                emptyText,
                style: TextStyle(
                  color: compact ? c.textSecondary : c.textMuted,
                  fontSize: compact ? 14 : 12,
                ),
              ),
            )
          else
            OrbitAnimatedReorderList(
              spacing: compact ? 8 : 6,
              movingBackdropColor: c.surface1,
              movingBackdropRadius: compact ? 10 : 5,
              children: [
                for (final (i, host) in hosts.indexed)
                  OrbitStaggeredItem(
                    key: ValueKey('welcome-host-${host.id}'),
                    index: i,
                    maxIndex: 6,
                    offset: const Offset(0, 6),
                    child: _WelcomeHostRow(
                      host: host,
                      sftpLabel: controller.strings.t('hosts.openSftp'),
                      onConnect: () => controller.openHostTab(host),
                      onOpenSftp: () => controller.openSftpHostTab(host),
                      compact: compact,
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _WelcomeHostRow extends StatelessWidget {
  const _WelcomeHostRow({
    required this.host,
    required this.onConnect,
    required this.onOpenSftp,
    required this.sftpLabel,
    this.compact = false,
  });

  final HostModel host;
  final VoidCallback onConnect;
  final VoidCallback onOpenSftp;
  final String sftpLabel;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final radius = compact ? 10.0 : 5.0;
    return OrbitPressable(
      pressScale: 0.98,
      haptic: OrbitHaptic.light,
      onTap: onConnect,
      builder: (context, hovered, press) {
        final lit = hovered || press > 0.12;
        return AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          padding: EdgeInsets.symmetric(
            horizontal: 11,
            vertical: compact ? 10 : 8,
          ),
          decoration: BoxDecoration(
            color: lit
                ? Color.lerp(
                    c.accentPrimarySoft,
                    c.accentPrimary.withValues(alpha: 0.26),
                    press,
                  )!
                : c.surface2,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(
              color: lit ? c.accentPrimaryRing : c.borderSubtle,
            ),
          ),
          child: Row(
            children: [
              Icon(
                LucideIcons.terminal,
                size: 14,
                color: lit ? c.accentPrimary : c.textMuted,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      host.name,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: compact ? 14 : 12.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    Text(
                      formatUserHostPort(
                        host.username,
                        host.address,
                        host.port,
                      ),
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: compact ? c.textSecondary : c.textMuted,
                        fontSize: compact ? 12 : 11,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  ],
                ),
              ),
              if (compact)
                IconButton(
                  icon: Icon(
                    LucideIcons.folderOpen,
                    size: 20,
                    color: c.accentSecondary,
                  ),
                  tooltip: sftpLabel,
                  onPressed: onOpenSftp,
                )
              else
                OrbitIconAction(
                  icon: LucideIcons.folderOpen,
                  tooltip: sftpLabel,
                  onTap: onOpenSftp,
                ),
            ],
          ),
        );
      },
    );
  }
}
