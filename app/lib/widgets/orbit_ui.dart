import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';

enum OrbitHaptic { none, selection, light }

/// Recognizes consecutive row taps without delaying single-tap selection.
class OrbitTapSerialTracker {
  final _clock = Stopwatch()..start();
  Object? _lastTarget;
  Duration _lastTap = Duration.zero;

  bool isDoubleTap(
    Object target, {
    Duration threshold = const Duration(milliseconds: 320),
  }) {
    final hw = HardwareKeyboard.instance;
    if (hw.isShiftPressed || hw.isControlPressed || hw.isMetaPressed) {
      reset();
      return false;
    }
    final now = _clock.elapsed;
    if (_lastTarget == target && now - _lastTap <= threshold) {
      reset();
      return true;
    }

    _lastTarget = target;
    _lastTap = now;
    return false;
  }

  void reset() {
    _lastTarget = null;
  }
}

/// Shared physical motion durations, curves, and haptic helpers for Graphite Orbit.
abstract final class OrbitMotion {
  static const Duration fast = Duration(milliseconds: 125);
  static const Duration normal = Duration(milliseconds: 185);
  static const Duration page = Duration(milliseconds: 210);
  static const Duration modal = Duration(milliseconds: 200);

  /// Silky quintic-out deceleration curve strictly bounded within [0.0, 1.0].
  static const Curve out = Cubic(0.18, 1.0, 0.32, 1.0);

  /// Subtle damped spring curve for [AnimatedScale] / [ScaleTransition] / [AnimatedSlide] ONLY.
  static const Curve spring = Cubic(0.22, 1.14, 0.36, 1.0);

  /// Clean acceleration curve for exiting overlays/sheets.
  static const Curve inCurve = Cubic(0.4, 0.0, 1.0, 1.0);

  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  static Duration durationOf(BuildContext context, Duration duration) =>
      reduced(context) ? Duration.zero : duration;

  static AnimationStyle? animationStyleOf(BuildContext context) =>
      reduced(context) ? AnimationStyle.noAnimation : null;

  static AnimatedSwitcherLayoutBuilder switcherLayoutOf(BuildContext context) =>
      reduced(context) ? _currentChildLayout : AnimatedSwitcher.defaultLayoutBuilder;

  static Widget _currentChildLayout(Widget? current, List<Widget> _) =>
      AnimatedSwitcher.defaultLayoutBuilder(current, const []);

  static AnimatedSwitcherTransitionBuilder fadeTransitionOf(BuildContext context) =>
      reduced(context) ? _instantFadeTransition : AnimatedSwitcher.defaultTransitionBuilder;

  static Widget _instantFadeTransition(Widget child, Animation<double> _) =>
      AnimatedSwitcher.defaultTransitionBuilder(child, kAlwaysCompleteAnimation);

  static void triggerHaptic(OrbitHaptic kind) {
    if (kind == OrbitHaptic.none) return;
    if (!Platform.isAndroid && !Platform.isIOS) return;
    try {
      switch (kind) {
        case OrbitHaptic.selection:
          unawaited(HapticFeedback.selectionClick());
          break;
        case OrbitHaptic.light:
          unawaited(HapticFeedback.lightImpact());
          break;
        case OrbitHaptic.none:
          break;
      }
    } catch (_) {}
  }
}

/// Custom scroll behavior providing crisp bouncing physics on touch devices
/// and smooth trackpad/mouse wheel scrolling on desktop.
class OrbitScrollBehavior extends MaterialScrollBehavior {
  const OrbitScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
        PointerDeviceKind.touch,
        PointerDeviceKind.stylus,
        PointerDeviceKind.invertedStylus,
        PointerDeviceKind.trackpad,
      };

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) {
    final platform = getPlatform(context);
    if (!OrbitMotion.reduced(context) &&
        (platform == TargetPlatform.android || platform == TargetPlatform.iOS)) {
      return const BouncingScrollPhysics(
        decelerationRate: ScrollDecelerationRate.fast,
        parent: AlwaysScrollableScrollPhysics(),
      );
    }
    return const ClampingScrollPhysics();
  }
}

/// Gives quick taps a visible press and release using a single animation controller.
class OrbitPressable extends StatefulWidget {
  const OrbitPressable({
    super.key,
    required this.builder,
    this.onTap,
    this.onDoubleTap,
    this.onSecondaryTapDown,
    this.onLongPress,
    this.onLongPressStart,
    this.enabled = true,
    this.pressScale = 0.965,
    this.haptic = OrbitHaptic.selection,
    this.cursor,
    this.behavior = HitTestBehavior.opaque,
  });

  final Widget Function(BuildContext context, bool hovered, double pressProgress) builder;
  final VoidCallback? onTap;
  final VoidCallback? onDoubleTap;
  final GestureTapDownCallback? onSecondaryTapDown;
  final VoidCallback? onLongPress;
  final GestureLongPressStartCallback? onLongPressStart;
  final bool enabled;
  final double pressScale;
  final OrbitHaptic haptic;
  final MouseCursor? cursor;
  final HitTestBehavior behavior;

  @override
  State<OrbitPressable> createState() => _OrbitPressableState();
}

class _OrbitPressableState extends State<OrbitPressable>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pressCtrl;
  bool _hovered = false;
  bool _pointerDown = false;
  bool _reducedMotion = false;

  @override
  void initState() {
    super.initState();
    _pressCtrl = AnimationController(vsync: this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = OrbitMotion.reduced(context);
    if (reduced == _reducedMotion) return;
    _reducedMotion = reduced;
    _pressCtrl.value = _pointerDown ? 1.0 : 0.0;
  }

  @override
  void dispose() {
    _pressCtrl.dispose();
    super.dispose();
  }

  void _handleTapDown(TapDownDetails _) {
    if (!widget.enabled) return;
    _pointerDown = true;
    if (_reducedMotion) {
      _pressCtrl.value = 1.0;
      return;
    }
    _pressCtrl.animateTo(
      1.0,
      duration: const Duration(milliseconds: 65),
      curve: OrbitMotion.out,
    );
  }

  void _releasePress() {
    _pointerDown = false;
    if (!mounted) return;
    if (_reducedMotion) {
      _pressCtrl.value = 0.0;
      return;
    }
    // Guarantee a crisp visible press dip even on ultra-fast (<35ms) taps.
    if (_pressCtrl.value < 0.68) {
      _pressCtrl
          .animateTo(
            0.90,
            duration: const Duration(milliseconds: 50),
            curve: OrbitMotion.out,
          )
          .then((_) {
            if (mounted && !_pointerDown) {
              _pressCtrl.animateBack(
                0.0,
                duration: const Duration(milliseconds: 175),
                curve: OrbitMotion.out,
              );
            }
          });
    } else {
      _pressCtrl.animateBack(
        0.0,
        duration: const Duration(milliseconds: 175),
        curve: OrbitMotion.out,
      );
    }
  }

  void _handleTap() {
    if (!widget.enabled || widget.onTap == null) return;
    OrbitMotion.triggerHaptic(widget.haptic);
    widget.onTap!();
  }

  @override
  Widget build(BuildContext context) {
    final interactive = widget.enabled &&
        (widget.onTap != null ||
            widget.onDoubleTap != null ||
            widget.onLongPress != null ||
            widget.onLongPressStart != null);
    final effectiveCursor = widget.cursor ??
        (interactive ? SystemMouseCursors.click : SystemMouseCursors.basic);

    return MouseRegion(
      cursor: effectiveCursor,
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered || _pointerDown) {
          setState(() => _hovered = false);
          if (_pointerDown) _releasePress();
        }
      },
      child: GestureDetector(
        behavior: widget.behavior,
        onTapDown: interactive ? _handleTapDown : null,
        onTapUp: interactive ? (_) => _releasePress() : null,
        onTapCancel: interactive ? _releasePress : null,
        onTap: interactive && widget.onTap != null ? _handleTap : null,
        onDoubleTap: interactive ? widget.onDoubleTap : null,
        onLongPress: interactive ? widget.onLongPress : null,
        onLongPressStart: interactive ? widget.onLongPressStart : null,
        onSecondaryTapDown: widget.enabled ? widget.onSecondaryTapDown : null,
        child: AnimatedBuilder(
          animation: _pressCtrl,
          builder: (context, _) {
            final t = _pressCtrl.value.clamp(0.0, 1.0);
            final built = widget.builder(context, _hovered, t);
            if (widget.pressScale == 1.0) return built;
            final scale = _reducedMotion
                ? 1.0
                : ui.lerpDouble(1.0, widget.pressScale, t)!;
            return Transform.scale(
              scale: scale,
              alignment: Alignment.center,
              child: built,
            );
          },
        ),
      ),
    );
  }
}

/// Animates the first [maxIndex] list or grid items, staggered by 16 ms per item.
class OrbitStaggeredItem extends StatefulWidget {
  const OrbitStaggeredItem({
    super.key,
    required this.index,
    required this.child,
    this.staggerKey,
    this.maxIndex = 10,
    this.offset = const Offset(0, 8),
    this.axis = Axis.vertical,
  });

  final int index;
  final Widget child;
  final Object? staggerKey;
  final int maxIndex;
  final Offset offset;
  final Axis axis;

  @override
  State<OrbitStaggeredItem> createState() => _OrbitStaggeredItemState();
}

class _OrbitStaggeredItemState extends State<OrbitStaggeredItem>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  Curve _curve = OrbitMotion.out;
  bool? _reducedMotion;

  void _playEntrance() {
    if (_reducedMotion == true || widget.index >= widget.maxIndex) {
      _ctrl?.value = 1.0;
      return;
    }
    final delayMs = widget.index * 16;
    const itemMs = 200;
    final totalMs = delayMs + itemMs;
    _curve = Interval(
      delayMs / totalMs,
      1.0,
      curve: OrbitMotion.out,
    );
    // A keyed row can move outside the cap and return on a later filter change.
    // Keep the same ticker for its lifetime.
    final controller = _ctrl ??= AnimationController(vsync: this);
    controller.duration = Duration(milliseconds: totalMs);
    controller.forward(from: 0.0);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final firstBuild = _reducedMotion == null;
    _reducedMotion = OrbitMotion.reduced(context);
    if (firstBuild) {
      _playEntrance();
    } else if (_reducedMotion == true) {
      _ctrl?.value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant OrbitStaggeredItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    final crossedCap = (oldWidget.index < oldWidget.maxIndex) !=
        (widget.index < widget.maxIndex);
    if (crossedCap || oldWidget.staggerKey != widget.staggerKey) {
      _playEntrance();
    }
  }

  @override
  void dispose() {
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl ?? kAlwaysCompleteAnimation,
      child: widget.child,
      builder: (context, child) {
        final v = _curve.transform(_ctrl?.value ?? 1.0);
        return Opacity(
          opacity: v,
          child: Transform.translate(
            offset: widget.offset * (1.0 - v),
            child: child,
          ),
        );
      },
    );
  }
}

/// Plays a crisp directional micro-glide (`Slide + Fade`) whenever [contentKey] changes,
/// WITHOUT keeping duplicate outgoing subtrees onstage or changing tree depth when settled.
class OrbitDirectionalEntrance extends StatefulWidget {
  const OrbitDirectionalEntrance({
    super.key,
    required this.contentKey,
    required this.child,
    this.direction = 1,
    this.axis = Axis.horizontal,
    this.distance = 10.0,
    this.duration = const Duration(milliseconds: 185),
    this.enabled = true,
  });

  final Object? contentKey;
  final Widget child;
  final int direction; // -1, 0, +1
  final Axis axis;
  final double distance;
  final Duration duration;
  final bool enabled;

  @override
  State<OrbitDirectionalEntrance> createState() =>
      _OrbitDirectionalEntranceState();
}

class _OrbitDirectionalEntranceState extends State<OrbitDirectionalEntrance>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _curved;
  int _activeDir = 0;
  bool _reducedMotion = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: widget.duration,
      value: 1.0,
    );
    _curved = _ctrl.drive(CurveTween(curve: OrbitMotion.out));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reducedMotion = OrbitMotion.reduced(context);
    if (_reducedMotion && !_ctrl.isCompleted) {
      _ctrl.value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant OrbitDirectionalEntrance oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.duration != widget.duration) {
      _ctrl.duration = widget.duration;
    }
    if (!widget.enabled || _reducedMotion) {
      if (!_ctrl.isCompleted) _ctrl.value = 1.0;
    } else if (oldWidget.contentKey != widget.contentKey) {
      _activeDir = widget.direction;
      _ctrl.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _curved,
      child: widget.child,
      builder: (context, child) {
        final t = _curved.value;
        final shift = (1.0 - t) * widget.distance * _activeDir.sign;
        final offset =
            widget.axis == Axis.horizontal ? Offset(shift, 0) : Offset(0, shift);
        return Opacity(
          opacity: ui.lerpDouble(0.82, 1.0, t)!,
          child: Transform.translate(
            offset: offset,
            child: child,
          ),
        );
      },
    );
  }
}

/// Shared-axis switcher for top-level navigation pages (Fade + directional micro-slide + subtle scale).
class OrbitSharedAxisPageSwitcher extends StatefulWidget {
  const OrbitSharedAxisPageSwitcher({
    super.key,
    required this.pageIndex,
    required this.child,
    this.axis = Axis.vertical,
  });

  final int pageIndex;
  final Widget child;
  final Axis axis;

  @override
  State<OrbitSharedAxisPageSwitcher> createState() =>
      _OrbitSharedAxisPageSwitcherState();
}

class _OrbitSharedAxisPageSwitcherState
    extends State<OrbitSharedAxisPageSwitcher> {
  int _direction = 1;

  @override
  void didUpdateWidget(covariant OrbitSharedAxisPageSwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.pageIndex != oldWidget.pageIndex) {
      _direction = widget.pageIndex > oldWidget.pageIndex ? 1 : -1;
    }
  }

  @override
  Widget build(BuildContext context) {
    final reduced = OrbitMotion.reduced(context);
    final incomingKey = widget.child.key;
    return AnimatedSwitcher(
      duration: reduced ? Duration.zero : OrbitMotion.page,
      reverseDuration: reduced ? Duration.zero : const Duration(milliseconds: 145),
      switchInCurve: OrbitMotion.out,
      switchOutCurve: OrbitMotion.inCurve,
      layoutBuilder: OrbitMotion.switcherLayoutOf(context),
      transitionBuilder: (child, animation) {
        final isIncoming =
            child.key == incomingKey && animation.status != AnimationStatus.reverse;
        final progress = reduced ? kAlwaysCompleteAnimation : animation;
        final shift = (isIncoming ? 0.022 : -0.016) * _direction;
        final slideOffset = widget.axis == Axis.vertical
            ? Offset(0, shift)
            : Offset(shift, 0);
        return IgnorePointer(
          ignoring: !isIncoming,
          child: ExcludeFocus(
            excluding: !isIncoming,
            child: FadeTransition(
              opacity: progress.drive(CurveTween(
                curve: isIncoming
                    ? const Interval(0.12, 1.0, curve: Curves.easeOut)
                    : const Interval(0.45, 1.0, curve: Curves.easeOut),
              )),
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: slideOffset,
                  end: Offset.zero,
                ).animate(progress),
                child: ScaleTransition(
                  scale: Tween<double>(
                    begin: isIncoming ? 0.992 : 0.996,
                    end: 1.0,
                  ).animate(progress),
                  child: child,
                ),
              ),
            ),
          ),
        );
      },
      child: widget.child,
    );
  }
}

/// Wraps an input widget (e.g. [TextField]) and renders a subtle animated
/// burnished-gold halo when any descendant gains keyboard focus.
class OrbitFocusRing extends StatefulWidget {
  const OrbitFocusRing({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(5)),
  });

  final Widget child;
  final BorderRadius borderRadius;

  @override
  State<OrbitFocusRing> createState() => _OrbitFocusRingState();
}

class _OrbitFocusRingState extends State<OrbitFocusRing> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (hasFocus) {
        if (_focused != hasFocus) setState(() => _focused = hasFocus);
      },
      child: AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        decoration: BoxDecoration(
          borderRadius: widget.borderRadius,
          boxShadow: _focused
              ? [
                  BoxShadow(
                    color: c.accentPrimary.withValues(alpha: 0.20),
                    blurRadius: 10,
                    spreadRadius: 0.5,
                  ),
                ]
              : const [],
        ),
        child: widget.child,
      ),
    );
  }
}

/// Styled Obsidian-Gold wrapper around [DropdownButton] that eliminates the
/// legacy Material underline while keeping [DropdownButton] in the widget tree.
class OrbitDropdown<T> extends StatefulWidget {
  const OrbitDropdown({
    super.key,
    required this.value,
    required this.items,
    required this.onChanged,
    this.isExpanded = false,
    this.width,
  });

  final T value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;
  final bool isExpanded;
  final double? width;

  @override
  State<OrbitDropdown<T>> createState() => _OrbitDropdownState<T>();
}

class _OrbitDropdownState<T> extends State<OrbitDropdown<T>> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final enabled = widget.onChanged != null;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        height: 32,
        width: widget.width,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: _hovered && enabled ? c.surface2 : c.appBg,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(
            color: _hovered && enabled ? c.accentPrimaryRing : c.borderControl,
          ),
        ),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<T>(
            value: widget.value,
            items: widget.items,
            onChanged: widget.onChanged,
            isExpanded: widget.isExpanded,
            isDense: true,
            dropdownColor: c.surface2,
            borderRadius: BorderRadius.circular(6),
            icon: Padding(
              padding: const EdgeInsets.only(left: 6),
              child: Icon(
                LucideIcons.chevronDown,
                size: 14,
                color: _hovered && enabled ? c.accentPrimary : c.textMuted,
              ),
            ),
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: enabled ? c.textPrimary : c.textDisabled,
                  fontSize: 12.5,
                ),
          ),
        ),
      ),
    );
  }
}

/// Tactile compact toolbar/action button with min-hold press physics,
/// spring rebound, active gold highlight, and danger seal styling.
class OrbitToolbarButton extends StatelessWidget {
  const OrbitToolbarButton({
    super.key,
    this.icon,
    this.label,
    this.tooltip,
    required this.onTap,
    this.enabled = true,
    this.active = false,
    this.danger = false,
    this.height = 29,
  });

  final IconData? icon;
  final String? label;
  final String? tooltip;
  final VoidCallback onTap;
  final bool enabled;
  final bool active;
  final bool danger;
  final double height;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    Widget btn = OrbitPressable(
      enabled: enabled,
      pressScale: 0.955,
      haptic: OrbitHaptic.selection,
      onTap: onTap,
      builder: (context, hovered, press) {
        final activeVisual = hovered || press > 0.15;
        final fg = !enabled
            ? c.textDisabled
            : danger
                ? (activeVisual ? Colors.white : c.error)
                : active
                    ? c.accentPrimaryHover
                    : (activeVisual ? c.textPrimary : c.textSecondary);

        final bg = !enabled
            ? c.appBg.withValues(alpha: 0.4)
            : danger
                ? Color.lerp(activeVisual ? c.seal : c.sealSoft, c.seal, press * 0.6)!
                : active
                    ? Color.lerp(c.accentPrimarySoft, c.accentPrimary.withValues(alpha: 0.28), press)!
                    : Color.lerp(
                        hovered ? c.surface2 : c.appBg.withValues(alpha: 0.55),
                        c.accentPrimarySoft,
                        press * 0.75,
                      )!;

        final borderColor = !enabled
            ? c.borderSubtle
            : danger
                ? c.seal
                : active
                    ? c.accentPrimary
                    : (activeVisual ? c.accentPrimaryRing : c.borderControl);

        return AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          height: height,
          padding: EdgeInsets.symmetric(horizontal: label != null ? 10 : 8),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(color: borderColor),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) Icon(icon, size: 13.5, color: fg),
              if (icon != null && label != null) const SizedBox(width: 5),
              if (label != null)
                Text(
                  label!,
                  style: TextStyle(
                    color: fg,
                    fontSize: 12,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
            ],
          ),
        );
      },
    );

    if (tooltip != null && tooltip!.isNotEmpty) {
      btn = Tooltip(message: tooltip!, child: btn);
    }
    return btn;
  }
}

/// Compact icon-only header/toolbar button with smooth hover & spring press feedback.
class OrbitIconAction extends StatelessWidget {
  const OrbitIconAction({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.active = false,
    this.danger = false,
    this.size = 14,
    this.padding = 5.5,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool active;
  final bool danger;
  final double size;
  final double padding;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Tooltip(
      message: tooltip,
      child: OrbitPressable(
        pressScale: 0.90,
        haptic: OrbitHaptic.selection,
        onTap: onTap,
        builder: (context, hovered, press) {
          final lit = hovered || press > 0.12;
          final fg = danger
              ? (lit ? c.error : c.textSecondary)
              : active
                  ? c.accentPrimary
                  : (lit ? c.textPrimary : c.textSecondary);
          final bg = danger && lit
              ? Color.lerp(c.sealSoft, c.seal.withValues(alpha: 0.36), press)!
              : active
                  ? Color.lerp(c.accentPrimarySoft, c.accentPrimary.withValues(alpha: 0.28), press)!
                  : (lit
                      ? Color.lerp(c.surface2, c.accentPrimarySoft, press * 0.65)!
                      : Colors.transparent);
          final border = active
              ? c.accentPrimaryRing
              : (lit
                  ? (danger ? c.seal.withValues(alpha: 0.65) : c.borderControl)
                  : Colors.transparent);

          return AnimatedContainer(
            duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
            curve: OrbitMotion.out,
            margin: const EdgeInsets.symmetric(horizontal: 1),
            padding: EdgeInsets.all(padding),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: border),
            ),
            child: Icon(icon, size: size, color: fg),
          );
        },
      ),
    );
  }
}

/// Interactive card container that smoothly illuminates its border/halo on hover
/// and delivers spring tactile feedback when tapped.
class OrbitInteractiveCard extends StatefulWidget {
  const OrbitInteractiveCard({
    super.key,
    required this.child,
    this.onTap,
    this.onDoubleTap,
    this.padding = const EdgeInsets.all(14),
    this.margin,
    this.selected = false,
    this.baseColor,
    this.hoverColor,
    this.borderRadius = 6,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onDoubleTap;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;
  final bool selected;
  final Color? baseColor;
  final Color? hoverColor;
  final double borderRadius;

  @override
  State<OrbitInteractiveCard> createState() => _OrbitInteractiveCardState();
}

class _OrbitInteractiveCardState extends State<OrbitInteractiveCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final interactive = widget.onTap != null || widget.onDoubleTap != null;

    if (!interactive) {
      final bg = widget.selected
          ? c.accentPrimarySoft
          : (_hovered ? (widget.hoverColor ?? c.surface2) : (widget.baseColor ?? c.surface1));
      final border = widget.selected
          ? c.accentPrimary
          : (_hovered ? c.accentPrimaryRing : c.border);
      return MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
          curve: OrbitMotion.out,
          margin: widget.margin,
          padding: widget.padding,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(widget.borderRadius),
            border: Border.all(color: border),
            boxShadow: _hovered
                ? [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.34),
                      blurRadius: 14,
                      offset: const Offset(0, 4),
                    ),
                  ]
                : const [],
          ),
          child: widget.child,
        ),
      );
    }

    return OrbitPressable(
      pressScale: 0.985,
      haptic: OrbitHaptic.light,
      onTap: widget.onTap,
      onDoubleTap: widget.onDoubleTap,
      builder: (context, hovered, press) {
        final lit = hovered || press > 0.1;
        final bg = widget.selected
            ? c.accentPrimarySoft
            : Color.lerp(
                lit ? (widget.hoverColor ?? c.surface2) : (widget.baseColor ?? c.surface1),
                c.accentPrimarySoft,
                press * 0.45,
              )!;
        final border = widget.selected
            ? c.accentPrimary
            : (lit ? c.accentPrimaryRing : c.border);
        return AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.normal),
          curve: OrbitMotion.out,
          margin: widget.margin,
          padding: widget.padding,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(widget.borderRadius),
            border: Border.all(color: border),
            boxShadow: lit
                ? [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.34),
                      blurRadius: 14,
                      offset: const Offset(0, 4),
                    ),
                  ]
                : const [],
          ),
          child: widget.child,
        );
      },
    );
  }
}

/// Animated segmented pill button used across Sync, SFTP, and filter bars.
class OrbitSegmentButton extends StatelessWidget {
  const OrbitSegmentButton({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
    this.icon,
  });

  final String label;
  final bool active;
  final VoidCallback? onTap;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final enabled = onTap != null;
    return OrbitPressable(
      enabled: enabled,
      pressScale: 0.96,
      haptic: OrbitHaptic.selection,
      onTap: onTap,
      builder: (context, hovered, press) {
        final lit = hovered || press > 0.12;
        return AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6.5),
          decoration: BoxDecoration(
            color: active
                ? c.accentPrimarySoft
                : (lit && enabled
                    ? Color.lerp(c.surface2, c.accentPrimarySoft, press * 0.5)!
                    : c.appBg),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: active
                  ? c.accentPrimary
                  : (lit && enabled ? c.accentPrimaryRing : c.borderControl),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(
                  icon,
                  size: 13,
                  color: active
                      ? c.accentPrimaryHover
                      : (lit && enabled ? c.textPrimary : c.textSecondary),
                ),
                const SizedBox(width: 6),
              ],
              Text(
                label,
                style: TextStyle(
                  color: !enabled
                      ? c.textDisabled
                      : active
                          ? c.accentPrimaryHover
                          : (lit ? c.textPrimary : c.textSecondary),
                  fontSize: 12,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
