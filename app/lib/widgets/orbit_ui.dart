import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show defaultTargetPlatform, listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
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
  static const Duration normal = Duration(milliseconds: 200);
  static const Duration page = Duration(milliseconds: 230);
  static const Duration mobilePage = Duration(milliseconds: 180);
  static const Duration mobilePageReverse = Duration(milliseconds: 135);
  static const Duration modal = Duration(milliseconds: 200);

  /// Bounded ease-out for colors, opacity and short entrances.
  static const Curve out = Cubic(0.22, 0.68, 0.28, 1.0);

  /// Ease into and out of a change in position.
  static const Curve travel = Cubic(0.35, 0.0, 0.2, 1.0);

  /// Subtle damped spring curve for [AnimatedScale] / [ScaleTransition] / [AnimatedSlide] ONLY.
  static const Curve spring = Cubic(0.24, 0.8, 0.32, 1.06);

  /// Clean acceleration curve for exiting overlays/sheets.
  static const Curve inCurve = Cubic(0.4, 0.0, 1.0, 1.0);

  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  static Duration durationOf(BuildContext context, Duration duration) =>
      reduced(context) ? Duration.zero : duration;

  static AnimationStyle? animationStyleOf(BuildContext context) =>
      reduced(context) ? AnimationStyle.noAnimation : null;

  static AnimatedSwitcherLayoutBuilder switcherLayoutOf(BuildContext context) =>
      reduced(context)
      ? _currentChildLayout
      : AnimatedSwitcher.defaultLayoutBuilder;

  static Widget _currentChildLayout(Widget? current, List<Widget> _) =>
      AnimatedSwitcher.defaultLayoutBuilder(current, const []);

  static AnimatedSwitcherTransitionBuilder fadeTransitionOf(
    BuildContext context,
  ) => reduced(context)
      ? _instantFadeTransition
      : AnimatedSwitcher.defaultTransitionBuilder;

  static Widget _instantFadeTransition(Widget child, Animation<double> _) =>
      AnimatedSwitcher.defaultTransitionBuilder(
        child,
        kAlwaysCompleteAnimation,
      );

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
        (platform == TargetPlatform.android ||
            platform == TargetPlatform.iOS)) {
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

  final Widget Function(
    BuildContext context,
    bool hovered,
    double pressProgress,
  )
  builder;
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
    final interactive =
        widget.enabled &&
        (widget.onTap != null ||
            widget.onDoubleTap != null ||
            widget.onLongPress != null ||
            widget.onLongPressStart != null);
    final effectiveCursor =
        widget.cursor ??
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
    _curve = Interval(delayMs / totalMs, 1.0, curve: OrbitMotion.out);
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
    if (oldWidget.staggerKey != widget.staggerKey) {
      _playEntrance();
    } else if (widget.index >= widget.maxIndex &&
        oldWidget.index < oldWidget.maxIndex) {
      // If an item is pushed past the animation cap while still entering, finish it visibly.
      _ctrl?.value = 1.0;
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

/// Vertically lays out keyed children and smoothly slides surviving items to
/// their new positions (FLIP) whenever the order or membership changes, without
/// unmounting widgets or causing entrance-opacity flicker.
class OrbitAnimatedReorderList extends StatelessWidget {
  const OrbitAnimatedReorderList({
    super.key,
    required this.children,
    this.spacing = 0.0,
    this.animationResetKey,
    this.curve = OrbitMotion.travel,
    this.movingBackdropColor,
    this.movingBackdropRadius = 0.0,
  });

  final List<Widget> children;
  final double spacing;
  final Object? animationResetKey;
  final Curve curve;
  final Color? movingBackdropColor;
  final double movingBackdropRadius;

  @override
  Widget build(BuildContext context) {
    return _OrbitReorderLayout(
      animationResetKey: animationResetKey,
      curve: curve,
      spacing: spacing,
      movingBackdropColor: movingBackdropColor,
      movingBackdropRadius: movingBackdropRadius,
      children: children,
    );
  }
}

/// 2D responsive grid equivalent of [OrbitAnimatedReorderList], matching
/// [SliverGridDelegateWithMaxCrossAxisExtent] layout geometry while smoothly
/// gliding reordered cards across rows and columns without remount flicker.
class OrbitAnimatedReorderGrid extends StatelessWidget {
  const OrbitAnimatedReorderGrid({
    super.key,
    required this.children,
    required this.maxCrossAxisExtent,
    required this.mainAxisExtent,
    this.crossAxisSpacing = 0.0,
    this.mainAxisSpacing = 0.0,
    this.animationResetKey,
    this.curve = OrbitMotion.travel,
    this.movingBackdropColor,
    this.movingBackdropRadius = 0.0,
  });

  final List<Widget> children;
  final double maxCrossAxisExtent;
  final double mainAxisExtent;
  final double crossAxisSpacing;
  final double mainAxisSpacing;
  final Object? animationResetKey;
  final Curve curve;
  final Color? movingBackdropColor;
  final double movingBackdropRadius;

  @override
  Widget build(BuildContext context) {
    return _OrbitReorderLayout(
      animationResetKey: animationResetKey,
      curve: curve,
      spacing: mainAxisSpacing,
      crossAxisSpacing: crossAxisSpacing,
      maxCrossAxisExtent: maxCrossAxisExtent,
      mainAxisExtent: mainAxisExtent,
      movingBackdropColor: movingBackdropColor,
      movingBackdropRadius: movingBackdropRadius,
      children: children,
    );
  }
}

class _ReorderSlotKey extends ValueKey<Key> {
  const _ReorderSlotKey(super.value);
}

class _OrbitReorderParentData extends ContainerBoxParentData<RenderBox> {
  Object? itemKey;
}

class _OrbitReorderSlot extends ParentDataWidget<_OrbitReorderParentData> {
  const _OrbitReorderSlot({
    super.key,
    required this.itemKey,
    required super.child,
  });

  final Object itemKey;

  @override
  void applyParentData(RenderObject renderObject) {
    final parentData = renderObject.parentData! as _OrbitReorderParentData;
    if (parentData.itemKey != itemKey) {
      parentData.itemKey = itemKey;
      renderObject.parent?.markNeedsLayout();
    }
  }

  @override
  Type get debugTypicalAncestorWidgetClass => _OrbitReorderRenderObjectWidget;
}

class _OrbitReorderLayout extends StatefulWidget {
  const _OrbitReorderLayout({
    required this.children,
    required this.curve,
    required this.spacing,
    this.crossAxisSpacing = 0.0,
    this.maxCrossAxisExtent,
    this.mainAxisExtent,
    this.animationResetKey,
    this.movingBackdropColor,
    this.movingBackdropRadius = 0.0,
  });

  final List<Widget> children;
  final Curve curve;
  final double spacing;
  final double crossAxisSpacing;
  final double? maxCrossAxisExtent;
  final double? mainAxisExtent;
  final Object? animationResetKey;
  final Color? movingBackdropColor;
  final double movingBackdropRadius;

  @override
  State<_OrbitReorderLayout> createState() => _OrbitReorderLayoutState();
}

class _OrbitReorderLayoutState extends State<_OrbitReorderLayout>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, value: 1.0);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (OrbitMotion.reduced(context) && !_ctrl.isCompleted) {
      _ctrl.value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant _OrbitReorderLayout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animationResetKey != widget.animationResetKey &&
        !_ctrl.isCompleted) {
      _ctrl.value = 1.0;
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _handleStartReorder(Duration duration) {
    if (!mounted || OrbitMotion.reduced(context)) return;
    _ctrl.duration = duration;
    unawaited(_ctrl.forward(from: 0.0));
  }

  @override
  Widget build(BuildContext context) {
    final slotted = <Widget>[
      for (final child in widget.children)
        if (child.key case final key?)
          _OrbitReorderSlot(
            key: _ReorderSlotKey(key),
            itemKey: key,
            child: child,
          )
        else
          _OrbitReorderSlot(itemKey: Object(), child: child),
    ];

    return _OrbitReorderRenderObjectWidget(
      animation: _ctrl,
      curve: widget.curve,
      reducedMotion: OrbitMotion.reduced(context),
      resetKey: widget.animationResetKey,
      spacing: widget.spacing,
      crossAxisSpacing: widget.crossAxisSpacing,
      maxCrossAxisExtent: widget.maxCrossAxisExtent,
      mainAxisExtent: widget.mainAxisExtent,
      movingBackdropColor: widget.movingBackdropColor,
      movingBackdropRadius: widget.movingBackdropRadius,
      onStartReorder: _handleStartReorder,
      children: slotted,
    );
  }
}

class _OrbitReorderRenderObjectWidget extends MultiChildRenderObjectWidget {
  const _OrbitReorderRenderObjectWidget({
    required this.animation,
    required this.curve,
    required this.reducedMotion,
    required this.resetKey,
    required this.spacing,
    required this.crossAxisSpacing,
    required this.maxCrossAxisExtent,
    required this.mainAxisExtent,
    required this.movingBackdropColor,
    required this.movingBackdropRadius,
    required this.onStartReorder,
    required super.children,
  });

  final Animation<double> animation;
  final Curve curve;
  final bool reducedMotion;
  final Object? resetKey;
  final double spacing;
  final double crossAxisSpacing;
  final double? maxCrossAxisExtent;
  final double? mainAxisExtent;
  final Color? movingBackdropColor;
  final double movingBackdropRadius;
  final ValueChanged<Duration> onStartReorder;

  @override
  _RenderOrbitReorderBox createRenderObject(BuildContext context) {
    return _RenderOrbitReorderBox(
      animation: animation,
      curve: curve,
      reducedMotion: reducedMotion,
      resetKey: resetKey,
      spacing: spacing,
      crossAxisSpacing: crossAxisSpacing,
      maxCrossAxisExtent: maxCrossAxisExtent,
      mainAxisExtent: mainAxisExtent,
      movingBackdropColor: movingBackdropColor,
      movingBackdropRadius: movingBackdropRadius,
      onStartReorder: onStartReorder,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderOrbitReorderBox renderObject,
  ) {
    renderObject
      ..animation = animation
      ..curve = curve
      ..reducedMotion = reducedMotion
      ..resetKey = resetKey
      ..spacing = spacing
      ..crossAxisSpacing = crossAxisSpacing
      ..maxCrossAxisExtent = maxCrossAxisExtent
      ..mainAxisExtent = mainAxisExtent
      ..movingBackdropColor = movingBackdropColor
      ..movingBackdropRadius = movingBackdropRadius
      ..onStartReorder = onStartReorder;
  }
}

class _RenderOrbitReorderBox extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _OrbitReorderParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _OrbitReorderParentData> {
  _RenderOrbitReorderBox({
    required Animation<double> animation,
    required Curve curve,
    required bool reducedMotion,
    required Object? resetKey,
    required double spacing,
    required double crossAxisSpacing,
    required double? maxCrossAxisExtent,
    required double? mainAxisExtent,
    required Color? movingBackdropColor,
    required double movingBackdropRadius,
    required ValueChanged<Duration> onStartReorder,
  }) : _animation = animation,
       _curve = curve,
       _reducedMotion = reducedMotion,
       _resetKey = resetKey,
       _spacing = spacing,
       _crossAxisSpacing = crossAxisSpacing,
       _maxCrossAxisExtent = maxCrossAxisExtent,
       _mainAxisExtent = mainAxisExtent,
       _movingBackdropColor = movingBackdropColor,
       _movingBackdropRadius = movingBackdropRadius,
       _onStartReorder = onStartReorder;

  Animation<double> _animation;
  Curve _curve;
  bool _reducedMotion;
  Object? _resetKey;
  double _spacing;
  double _crossAxisSpacing;
  double? _maxCrossAxisExtent;
  double? _mainAxisExtent;
  Color? _movingBackdropColor;
  double _movingBackdropRadius;
  ValueChanged<Duration> _onStartReorder;

  bool _hasLaidOut = false;
  bool _pendingReset = false;
  bool _inPerformLayout = false;
  bool _hadPaintedDeltas = false;
  double? _lastMaxWidth;
  List<Object> _lastKeys = const [];
  final Map<Object, Offset> _committedOffsets = {};
  final Map<Object, Offset> _activeDeltas = {};
  final Map<Object, int> _activeIndexDeltas = {};

  bool get _isGrid => _maxCrossAxisExtent != null && _mainAxisExtent != null;

  double get _effectiveProgress => _animation.value.clamp(0.0, 1.0);

  set animation(Animation<double> value) {
    if (_animation == value) return;
    if (attached) _animation.removeListener(_handleAnimationTick);
    _animation = value;
    if (attached) _animation.addListener(_handleAnimationTick);
    markNeedsPaint();
  }

  set curve(Curve value) {
    if (_curve == value) return;
    _curve = value;
    if (_activeDeltas.isNotEmpty) markNeedsPaint();
  }

  set reducedMotion(bool value) {
    if (_reducedMotion == value) return;
    _reducedMotion = value;
    if (_reducedMotion) {
      if (_activeDeltas.isNotEmpty || _hadPaintedDeltas) {
        _activeDeltas.clear();
        _activeIndexDeltas.clear();
        markNeedsPaint();
      }
    }
  }

  set resetKey(Object? value) {
    if (_resetKey == value) return;
    _resetKey = value;
    _pendingReset = true;
    _activeDeltas.clear();
    _activeIndexDeltas.clear();
    markNeedsLayout();
  }

  set spacing(double value) {
    if (_spacing == value) return;
    _spacing = value;
    markNeedsLayout();
  }

  set crossAxisSpacing(double value) {
    if (_crossAxisSpacing == value) return;
    _crossAxisSpacing = value;
    markNeedsLayout();
  }

  set maxCrossAxisExtent(double? value) {
    if (_maxCrossAxisExtent == value) return;
    _maxCrossAxisExtent = value;
    markNeedsLayout();
  }

  set mainAxisExtent(double? value) {
    if (_mainAxisExtent == value) return;
    _mainAxisExtent = value;
    markNeedsLayout();
  }

  set movingBackdropColor(Color? value) {
    if (_movingBackdropColor == value) return;
    _movingBackdropColor = value;
    if (_activeDeltas.isNotEmpty) markNeedsPaint();
  }

  set movingBackdropRadius(double value) {
    if (_movingBackdropRadius == value) return;
    _movingBackdropRadius = value;
    if (_activeDeltas.isNotEmpty) markNeedsPaint();
  }

  set onStartReorder(ValueChanged<Duration> value) {
    _onStartReorder = value;
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _animation.addListener(_handleAnimationTick);
  }

  @override
  void detach() {
    _animation.removeListener(_handleAnimationTick);
    super.detach();
  }

  void _handleAnimationTick() {
    if (_inPerformLayout) return;
    if (_animation.value >= 1.0 && _activeDeltas.isNotEmpty) {
      _activeDeltas.clear();
      _activeIndexDeltas.clear();
    }
    if (_activeDeltas.isNotEmpty || _hadPaintedDeltas) {
      markNeedsPaint();
    }
  }

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! _OrbitReorderParentData) {
      child.parentData = _OrbitReorderParentData();
    }
  }

  int _gridCrossAxisCount(double maxWidth) {
    final maxExtent = _maxCrossAxisExtent!;
    if (!maxWidth.isFinite || maxWidth <= 0) return 1;
    return math.max(
      1,
      ((maxWidth + _crossAxisSpacing) / (maxExtent + _crossAxisSpacing)).ceil(),
    );
  }

  Size _layoutChildren(List<Object> outKeys, Map<Object, Offset> outOffsets) {
    if (_isGrid) {
      final crossAxisExtent = constraints.hasBoundedWidth
          ? constraints.maxWidth
          : _maxCrossAxisExtent!;
      final crossAxisCount = _gridCrossAxisCount(crossAxisExtent);
      final childWidth = math.max(
        0.0,
        (crossAxisExtent - _crossAxisSpacing * (crossAxisCount - 1)) /
            crossAxisCount,
      );
      final childHeight = _mainAxisExtent!;
      final childConstraints = BoxConstraints.tightFor(
        width: childWidth,
        height: childHeight,
      );

      var index = 0;
      var child = firstChild;
      while (child != null) {
        final pd = child.parentData! as _OrbitReorderParentData;
        child.layout(childConstraints, parentUsesSize: true);
        final col = index % crossAxisCount;
        final row = index ~/ crossAxisCount;
        final target = Offset(
          col * (childWidth + _crossAxisSpacing),
          row * (childHeight + _spacing),
        );
        pd.offset = target;
        final key = pd.itemKey ?? child;
        outKeys.add(key);
        outOffsets[key] = target;
        index++;
        child = pd.nextSibling;
      }

      final rows = index == 0
          ? 0
          : (index + crossAxisCount - 1) ~/ crossAxisCount;
      final totalHeight = rows == 0
          ? 0.0
          : rows * childHeight + (rows - 1) * _spacing;
      return Size(crossAxisExtent, totalHeight);
    }

    final boundedWidth = constraints.hasBoundedWidth;
    final childConstraints = boundedWidth
        ? BoxConstraints(
            minWidth: constraints.maxWidth,
            maxWidth: constraints.maxWidth,
          )
        : BoxConstraints(maxWidth: constraints.maxWidth);

    var y = 0.0;
    var maxChildWidth = 0.0;
    var index = 0;
    var child = firstChild;
    while (child != null) {
      final pd = child.parentData! as _OrbitReorderParentData;
      child.layout(childConstraints, parentUsesSize: true);
      if (index > 0) y += _spacing;
      final target = Offset(0.0, y);
      pd.offset = target;
      final key = pd.itemKey ?? child;
      outKeys.add(key);
      outOffsets[key] = target;
      y += child.size.height;
      if (child.size.width > maxChildWidth) maxChildWidth = child.size.width;
      index++;
      child = pd.nextSibling;
    }

    return Size(boundedWidth ? constraints.maxWidth : maxChildWidth, y);
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    if (_isGrid) {
      final crossAxisExtent = constraints.hasBoundedWidth
          ? constraints.maxWidth
          : _maxCrossAxisExtent!;
      final crossAxisCount = _gridCrossAxisCount(crossAxisExtent);
      final rows = childCount == 0
          ? 0
          : (childCount + crossAxisCount - 1) ~/ crossAxisCount;
      final totalHeight = rows == 0
          ? 0.0
          : rows * _mainAxisExtent! + (rows - 1) * _spacing;
      return constraints.constrain(Size(crossAxisExtent, totalHeight));
    }

    final boundedWidth = constraints.hasBoundedWidth;
    final childConstraints = boundedWidth
        ? BoxConstraints(
            minWidth: constraints.maxWidth,
            maxWidth: constraints.maxWidth,
          )
        : BoxConstraints(maxWidth: constraints.maxWidth);
    var y = 0.0;
    var maxChildWidth = 0.0;
    var index = 0;
    var child = firstChild;
    while (child != null) {
      final pd = child.parentData! as _OrbitReorderParentData;
      final childSize = child.getDryLayout(childConstraints);
      if (index > 0) y += _spacing;
      y += childSize.height;
      if (childSize.width > maxChildWidth) maxChildWidth = childSize.width;
      index++;
      child = pd.nextSibling;
    }
    return constraints.constrain(
      Size(boundedWidth ? constraints.maxWidth : maxChildWidth, y),
    );
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    if (_isGrid) return 0.0;
    var width = 0.0;
    var child = firstChild;
    while (child != null) {
      width = math.max(width, child.getMinIntrinsicWidth(double.infinity));
      child = childAfter(child);
    }
    return width;
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    if (_isGrid) return _maxCrossAxisExtent!;
    var width = 0.0;
    var child = firstChild;
    while (child != null) {
      width = math.max(width, child.getMaxIntrinsicWidth(double.infinity));
      child = childAfter(child);
    }
    return width;
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    if (_isGrid) {
      final crossAxisCount = _gridCrossAxisCount(width);
      final rows = childCount == 0
          ? 0
          : (childCount + crossAxisCount - 1) ~/ crossAxisCount;
      return rows == 0 ? 0.0 : rows * _mainAxisExtent! + (rows - 1) * _spacing;
    }
    var height = 0.0;
    var index = 0;
    var child = firstChild;
    while (child != null) {
      if (index > 0) height += _spacing;
      height += child.getMinIntrinsicHeight(width);
      index++;
      child = childAfter(child);
    }
    return height;
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    if (_isGrid) return computeMinIntrinsicHeight(width);
    var height = 0.0;
    var index = 0;
    var child = firstChild;
    while (child != null) {
      if (index > 0) height += _spacing;
      height += child.getMaxIntrinsicHeight(width);
      index++;
      child = childAfter(child);
    }
    return height;
  }

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) =>
      defaultComputeDistanceToFirstActualBaseline(baseline);

  @override
  void performLayout() {
    _inPerformLayout = true;
    try {
      final maxWidth = constraints.hasBoundedWidth
          ? constraints.maxWidth
          : null;
      final widthChanged =
          _lastMaxWidth != null &&
          maxWidth != null &&
          (maxWidth - _lastMaxWidth!).abs() > 0.5;
      _lastMaxWidth = maxWidth;

      final newKeys = <Object>[];
      final newOffsets = <Object, Offset>{};
      final totalSize = _layoutChildren(newKeys, newOffsets);
      size = constraints.constrain(totalSize);

      if (!_hasLaidOut || _pendingReset || _reducedMotion || widthChanged) {
        _pendingReset = false;
        _hasLaidOut = true;
        _activeDeltas.clear();
        _activeIndexDeltas.clear();
        _committedOffsets
          ..clear()
          ..addAll(newOffsets);
        _lastKeys = newKeys;
        return;
      }

      if (listEquals(_lastKeys, newKeys)) {
        _committedOffsets
          ..clear()
          ..addAll(newOffsets);
        return;
      }

      final oldProgress = _effectiveProgress;
      final oldT = _curve.transform(oldProgress);
      final oldIndexByKey = <Object, int>{
        for (var i = 0; i < _lastKeys.length; i++) _lastKeys[i]: i,
      };

      final nextDeltas = <Object, Offset>{};
      final nextIndexDeltas = <Object, int>{};
      var maxDistance = 0.0;

      for (var newIndex = 0; newIndex < newKeys.length; newIndex++) {
        final key = newKeys[newIndex];
        final oldCommitted = _committedOffsets[key];
        if (oldCommitted == null) continue;
        final oldDelta = _activeDeltas[key];
        final prevVisual = (oldDelta != null && oldProgress < 1.0)
            ? oldCommitted + oldDelta * (1.0 - oldT)
            : oldCommitted;
        final target = newOffsets[key]!;
        final delta = prevVisual - target;
        if (delta.distanceSquared > 0.25) {
          nextDeltas[key] = delta;
          final dist = delta.distance;
          if (dist > maxDistance) maxDistance = dist;
          final oldIndex = oldIndexByKey[key];
          if (oldIndex != null) {
            nextIndexDeltas[key] = oldIndex - newIndex;
          }
        }
      }

      _committedOffsets
        ..clear()
        ..addAll(newOffsets);
      _lastKeys = newKeys;

      if (nextDeltas.isNotEmpty) {
        _activeDeltas
          ..clear()
          ..addAll(nextDeltas);
        _activeIndexDeltas
          ..clear()
          ..addAll(nextIndexDeltas);
        final durationMs = (240 + (maxDistance * 0.35)).round().clamp(260, 380);
        // Start synchronously during persistentCallbacks so Ticker latches the
        // current frame timestamp and advances on the very next vsync with zero stall.
        _onStartReorder(Duration(milliseconds: durationMs));
      } else {
        _activeDeltas.clear();
        _activeIndexDeltas.clear();
      }
    } finally {
      _inPerformLayout = false;
    }
  }

  Offset _visualOffsetForChild(RenderBox child) {
    final pd = child.parentData! as _OrbitReorderParentData;
    final key = pd.itemKey ?? child;
    final delta = _activeDeltas[key];
    final progress = _effectiveProgress;
    if (delta == null || progress >= 1.0) return pd.offset;
    return pd.offset + delta * (1.0 - _curve.transform(progress));
  }

  (List<RenderBox>, Set<Object>) _orderedChildrenForPaint() {
    final children = <RenderBox>[];
    var child = firstChild;
    while (child != null) {
      children.add(child);
      child = childAfter(child);
    }
    final progress = _effectiveProgress;
    if (_activeDeltas.isEmpty || progress >= 1.0 || children.length < 2) {
      return (children, const <Object>{});
    }

    var hasPositive = false;
    var hasNegative = false;
    var maxAbsIndexDelta = 0;
    var hasPositiveAtMax = false;
    for (final indexDelta in _activeIndexDeltas.values) {
      if (indexDelta > 0) hasPositive = true;
      if (indexDelta < 0) hasNegative = true;
      final absDelta = indexDelta.abs();
      if (absDelta > maxAbsIndexDelta) {
        maxAbsIndexDelta = absDelta;
        hasPositiveAtMax = indexDelta > 0;
      } else if (absDelta == maxAbsIndexDelta && indexDelta > 0) {
        hasPositiveAtMax = true;
      }
    }

    if (!hasPositive || !hasNegative || maxAbsIndexDelta == 0) {
      return (children, const <Object>{});
    }

    final stationary = <RenderBox>[];
    final displaced = <RenderBox>[];
    final heroes = <RenderBox>[];
    final heroKeys = <Object>{};

    for (final box in children) {
      final pd = box.parentData! as _OrbitReorderParentData;
      final key = pd.itemKey ?? box;
      if (!_activeDeltas.containsKey(key)) {
        stationary.add(box);
        continue;
      }
      final indexDelta = _activeIndexDeltas[key] ?? 0;
      final isHero =
          indexDelta.abs() == maxAbsIndexDelta &&
          (indexDelta > 0 || !hasPositiveAtMax);
      if (isHero) {
        heroes.add(box);
        heroKeys.add(key);
      } else {
        displaced.add(box);
      }
    }

    return (<RenderBox>[...stationary, ...displaced, ...heroes], heroKeys);
  }

  void _paintElevatedBackdrop(Canvas canvas, Rect rect, double progress) {
    final rrect = RRect.fromRectAndRadius(
      rect,
      Radius.circular(_movingBackdropRadius),
    );
    final lift = math.sin(math.pi * progress).clamp(0.0, 1.0);
    if (lift > 0.001) {
      final shadowPaint = Paint()
        ..color = Colors.black.withValues(alpha: 0.34 * lift)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 7.0 * lift + 1.0);
      canvas.drawRRect(rrect.shift(Offset(0, 3.0 * lift)), shadowPaint);
    }
    final backdrop = _movingBackdropColor;
    if (backdrop != null) {
      canvas.drawRRect(rrect, Paint()..color = backdrop);
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final progress = _effectiveProgress;
    if (_activeDeltas.isEmpty || progress >= 1.0) {
      _hadPaintedDeltas = false;
      defaultPaint(context, offset);
      return;
    }

    _hadPaintedDeltas = true;
    final (ordered, heroKeys) = _orderedChildrenForPaint();
    for (final box in ordered) {
      final pd = box.parentData! as _OrbitReorderParentData;
      final key = pd.itemKey ?? box;
      final visualOrigin = offset + _visualOffsetForChild(box);
      if (heroKeys.contains(key)) {
        _paintElevatedBackdrop(
          context.canvas,
          visualOrigin & box.size,
          progress,
        );
      }
      context.paintChild(box, visualOrigin);
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final (ordered, _) = _orderedChildrenForPaint();
    for (var i = ordered.length - 1; i >= 0; i--) {
      final box = ordered[i];
      final visualOffset = _visualOffsetForChild(box);
      final isHit = result.addWithPaintOffset(
        offset: visualOffset,
        position: position,
        hitTest: (BoxHitTestResult result, Offset transformed) =>
            box.hitTest(result, position: transformed),
      );
      if (isHit) return true;
    }
    return false;
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final offset = _visualOffsetForChild(child);
    transform.translateByDouble(offset.dx, offset.dy, 0.0, 1.0);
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
    this.duration = OrbitMotion.normal,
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
        final offset = widget.axis == Axis.horizontal
            ? Offset(shift, 0)
            : Offset(0, shift);
        return Opacity(
          opacity: ui.lerpDouble(0.90, 1.0, t)!,
          child: Transform.translate(offset: offset, child: child),
        );
      },
    );
  }
}

/// Crossfades navigation pages with a short, fixed-distance entrance.
class OrbitSharedAxisPageSwitcher extends StatefulWidget {
  const OrbitSharedAxisPageSwitcher({
    super.key,
    required this.pageIndex,
    required this.child,
    this.axis = Axis.vertical,
    this.compact = false,
  });

  final int pageIndex;
  final Widget child;
  final Axis axis;
  final bool compact;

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

  Widget _transition(Widget child, Animation<double> animation) {
    // Each page keeps its entrance direction if navigation reverses mid-flight.
    final shift = (widget.compact ? 5.0 : 8.0) * _direction;
    final offset = widget.axis == Axis.vertical
        ? Offset(0, shift)
        : Offset(shift, 0);
    return AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (context, child) {
        final t = OrbitMotion.reduced(context) ? 1.0 : animation.value;
        return Opacity(
          opacity: t,
          child: Transform.translate(offset: offset * (1.0 - t), child: child),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final reduced = OrbitMotion.reduced(context);
    return AnimatedSwitcher(
      duration: reduced
          ? Duration.zero
          : (widget.compact ? OrbitMotion.mobilePage : OrbitMotion.page),
      reverseDuration: reduced
          ? Duration.zero
          : (widget.compact
                ? OrbitMotion.mobilePageReverse
                : const Duration(milliseconds: 145)),
      switchInCurve: OrbitMotion.out,
      switchOutCurve: Curves.linear,
      layoutBuilder: (current, previous) => Stack(
        alignment: Alignment.center,
        children: [
          for (final page in [if (!reduced) ...previous, ?current])
            IgnorePointer(
              key: page.key,
              ignoring: page != current,
              child: ExcludeFocus(excluding: page != current, child: page),
            ),
        ],
      ),
      transitionBuilder: _transition,
      child: widget.child,
    );
  }
}

/// Wraps an input widget (e.g. [TextField]) and renders a tactile hover contour
/// plus a dual-layer burnished-gold focus halo when any descendant has focus.
class OrbitFocusRing extends StatefulWidget {
  const OrbitFocusRing({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(7)),
  });

  final Widget child;
  final BorderRadius borderRadius;

  @override
  State<OrbitFocusRing> createState() => _OrbitFocusRingState();
}

class _OrbitFocusRingState extends State<OrbitFocusRing> {
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return MouseRegion(
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: Focus(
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
                      color: c.accentPrimary.withValues(alpha: 0.24),
                      blurRadius: 0,
                      spreadRadius: 1.5,
                    ),
                    BoxShadow(
                      color: c.accentPrimary.withValues(alpha: 0.14),
                      blurRadius: 12,
                      spreadRadius: 0.5,
                    ),
                  ]
                : _hovered
                ? [
                    BoxShadow(
                      color: c.accentPrimary.withValues(alpha: 0.14),
                      blurRadius: 0,
                      spreadRadius: 1.0,
                    ),
                  ]
                : const [],
          ),
          child: widget.child,
        ),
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
            ? Color.lerp(
                activeVisual ? c.seal : c.sealSoft,
                c.seal,
                press * 0.6,
              )!
            : active
            ? Color.lerp(
                c.accentPrimarySoft,
                c.accentPrimary.withValues(alpha: 0.28),
                press,
              )!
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
              ? Color.lerp(
                  c.accentPrimarySoft,
                  c.accentPrimary.withValues(alpha: 0.28),
                  press,
                )!
              : (lit
                    ? Color.lerp(c.surface2, c.accentPrimarySoft, press * 0.65)!
                    : Colors.transparent);
          final border = active
              ? c.accentPrimaryRing
              : (lit
                    ? (danger
                          ? c.seal.withValues(alpha: 0.65)
                          : c.borderControl)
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
          : (_hovered
                ? (widget.hoverColor ?? c.surface2)
                : (widget.baseColor ?? c.surface1));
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
                lit
                    ? (widget.hoverColor ?? c.surface2)
                    : (widget.baseColor ?? c.surface1),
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
                      ? Color.lerp(
                          c.surface2,
                          c.accentPrimarySoft,
                          press * 0.5,
                        )!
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

/// Compact circular clear button for input fields (search, filter, path, dialogs).
class OrbitClearButton extends StatelessWidget {
  const OrbitClearButton({super.key, required this.onTap, this.tooltip = '清空'});

  final VoidCallback onTap;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Tooltip(
      message: tooltip,
      child: OrbitPressable(
        pressScale: 0.88,
        haptic: OrbitHaptic.selection,
        onTap: onTap,
        builder: (context, hovered, _) => AnimatedContainer(
          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
          curve: OrbitMotion.out,
          width: 18,
          height: 18,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: hovered ? c.surface2 : c.surface1.withValues(alpha: 0.8),
            shape: BoxShape.circle,
            border: Border.all(
              color: hovered ? c.accentPrimaryRing : c.borderSubtle,
            ),
          ),
          child: Icon(
            LucideIcons.x,
            size: 11,
            color: hovered ? c.textPrimary : c.textMuted,
          ),
        ),
      ),
    );
  }
}

/// Shows an Obsidian Gold context menu at [position] with consistent sizing
/// and motion curves.
Future<T?> showOrbitContextMenu<T>({
  required BuildContext context,
  required Offset position,
  required List<PopupMenuEntry<T>> items,
  double minWidth = 168,
  double maxWidth = 168,
}) {
  return showMenu<T>(
    context: context,
    popUpAnimationStyle: OrbitMotion.animationStyleOf(context),
    clipBehavior: Clip.antiAlias,
    constraints: BoxConstraints(minWidth: minWidth, maxWidth: maxWidth),
    position: RelativeRect.fromLTRB(
      position.dx,
      position.dy,
      position.dx + 1,
      position.dy + 1,
    ),
    items: items,
  );
}

double _contextMenuItemHeight(TargetPlatform platform) =>
    platform == TargetPlatform.android || platform == TargetPlatform.iOS
    ? 34
    : 28;

/// Tactile Obsidian Gold popup/context menu row with rounded pill hover fill,
/// leading icon, optional badge, plain shortcut, and selected checkmark.
class OrbitPopupMenuItem<T> extends PopupMenuEntry<T> {
  const OrbitPopupMenuItem({
    super.key,
    required this.value,
    required this.label,
    this.icon,
    this.shortcut,
    this.badge,
    this.selected = false,
    this.danger = false,
    this.accent = false,
    this.mono = false,
    this.enabled = true,
  });

  final T value;
  final String label;
  final IconData? icon;
  final String? shortcut;
  final String? badge;
  final bool selected;
  final bool danger;
  final bool accent;
  final bool mono;
  final bool enabled;

  @override
  double get height => _contextMenuItemHeight(defaultTargetPlatform);

  @override
  bool represents(T? value) => value == this.value;

  @override
  State<OrbitPopupMenuItem<T>> createState() => _OrbitPopupMenuItemState<T>();
}

class _OrbitPopupMenuItemState<T> extends State<OrbitPopupMenuItem<T>> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final enabled = widget.enabled;
    final itemHeight = _contextMenuItemHeight(Theme.of(context).platform);
    final compact = itemHeight == 28;
    final activeColor = widget.danger
        ? c.error
        : widget.accent || widget.selected
        ? c.accentPrimaryHover
        : c.textPrimary;
    final iconColor = !enabled
        ? c.textDisabled
        : widget.danger
        ? c.error
        : (widget.accent || widget.selected || _hovered)
        ? c.accentPrimary
        : c.textSecondary;
    final bgColor = !enabled
        ? Colors.transparent
        : _hovered
        ? (widget.danger ? c.sealSoft : c.accentPrimarySoft)
        : widget.selected
        ? c.accentPrimarySoft.withValues(alpha: 0.45)
        : Colors.transparent;
    final borderColor = !enabled
        ? Colors.transparent
        : _hovered
        ? (widget.danger
              ? c.seal.withValues(alpha: 0.5)
              : c.accentPrimaryRing.withValues(alpha: 0.65))
        : Colors.transparent;

    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) {
        if (enabled && !_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled
            ? () => Navigator.of(context).pop<T>(widget.value)
            : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 1),
          child: AnimatedContainer(
            duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
            curve: OrbitMotion.out,
            height: itemHeight - 2,
            padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 9),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: borderColor),
            ),
            child: Row(
              children: [
                if (widget.icon != null) ...[
                  Icon(widget.icon, size: compact ? 13 : 14, color: iconColor),
                  SizedBox(width: compact ? 7 : 9),
                ],
                Expanded(
                  child: Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: !enabled ? c.textDisabled : activeColor,
                      fontSize: compact ? 12 : 12.5,
                      fontWeight: widget.selected || widget.accent
                          ? FontWeight.w600
                          : FontWeight.w400,
                      fontFamily: widget.mono ? 'JetBrains Mono' : null,
                    ),
                  ),
                ),
                if (widget.badge != null && widget.badge!.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5.5,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: widget.danger ? c.sealSoft : c.surface1,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: widget.danger
                            ? c.seal.withValues(alpha: 0.45)
                            : c.borderControl,
                      ),
                    ),
                    child: Text(
                      widget.badge!,
                      style: TextStyle(
                        color: widget.danger ? c.error : c.textSecondary,
                        fontSize: 10.5,
                        fontFamily: 'JetBrains Mono',
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
                if (widget.shortcut != null && widget.shortcut!.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    flex: 2,
                    child: Text(
                      widget.shortcut!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.textMuted,
                        fontSize: 10,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  ),
                ],
                if (widget.selected) ...[
                  const SizedBox(width: 8),
                  Icon(LucideIcons.check, size: 13.5, color: c.accentPrimary),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Hairline horizontal divider inside Obsidian Gold context/popup menus.
class OrbitPopupMenuDivider extends PopupMenuEntry<Never> {
  const OrbitPopupMenuDivider({super.key});

  @override
  double get height =>
      _contextMenuItemHeight(defaultTargetPlatform) == 28 ? 7 : 9;

  @override
  bool represents(void value) => false;

  @override
  State<OrbitPopupMenuDivider> createState() => _OrbitPopupMenuDividerState();
}

class _OrbitPopupMenuDividerState extends State<OrbitPopupMenuDivider> {
  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final compact = _contextMenuItemHeight(Theme.of(context).platform) == 28;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 7, vertical: compact ? 3 : 4),
      child: Divider(height: 1, thickness: 1, color: c.borderSubtle),
    );
  }
}

/// Compact muted section heading inside multi-section context/popup menus.
class OrbitPopupMenuHeader extends PopupMenuEntry<Never> {
  const OrbitPopupMenuHeader(this.title, {super.key});

  final String title;

  @override
  double get height => 24;

  @override
  bool represents(void value) => false;

  @override
  State<OrbitPopupMenuHeader> createState() => _OrbitPopupMenuHeaderState();
}

class _OrbitPopupMenuHeaderState extends State<OrbitPopupMenuHeader> {
  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Container(
      height: 24,
      padding: const EdgeInsets.fromLTRB(9, 4, 9, 2),
      alignment: Alignment.centerLeft,
      child: Text(
        widget.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: c.textMuted,
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.35,
        ),
      ),
    );
  }
}

/// Branded Obsidian Gold modal shell matching [HostEditorDialog]'s layered header,
/// scrollable body, and crisp footer bar.
class OrbitDialogShell extends StatelessWidget {
  const OrbitDialogShell({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.subtitleMono = false,
    this.headerBadge,
    required this.body,
    required this.actions,
    this.footerHint,
    this.maxWidth = 440,
    this.danger = false,
    this.onClose,
    this.bodyPadding = const EdgeInsets.fromLTRB(20, 16, 20, 18),
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool subtitleMono;
  final Widget? headerBadge;
  final Widget body;
  final List<Widget> actions;
  final String? footerHint;
  final double maxWidth;
  final bool danger;
  final VoidCallback? onClose;
  final EdgeInsetsGeometry bodyPadding;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final accentBg = danger ? c.sealSoft : c.accentPrimarySoft;
    final accentBorder = danger
        ? c.seal.withValues(alpha: 0.55)
        : c.accentPrimaryRing;
    final accentFg = danger ? c.error : c.accentPrimary;

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final compact = constraints.maxWidth < 380;
            return Container(
              decoration: BoxDecoration(
                color: c.surface1,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: accentBorder),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.68),
                    blurRadius: 28,
                    offset: const Offset(0, 14),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Header
                  Container(
                    padding: const EdgeInsets.fromLTRB(18, 14, 12, 14),
                    decoration: BoxDecoration(
                      color: c.surfaceChrome,
                      border: Border(bottom: BorderSide(color: c.borderSubtle)),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 34,
                          height: 34,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: accentBg,
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(color: accentBorder),
                          ),
                          child: Icon(icon, size: 16.5, color: accentFg),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleMedium
                                    ?.copyWith(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                              if (subtitle != null && subtitle!.isNotEmpty) ...[
                                const SizedBox(height: 2.5),
                                Text(
                                  subtitle!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: c.textMuted,
                                    fontSize: 11.5,
                                    fontFamily: subtitleMono
                                        ? 'JetBrains Mono'
                                        : null,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (headerBadge != null && !compact) ...[
                          const SizedBox(width: 8),
                          headerBadge!,
                        ],
                        if (onClose != null) ...[
                          const SizedBox(width: 6),
                          OrbitIconAction(
                            icon: LucideIcons.x,
                            tooltip: '关闭',
                            danger: true,
                            onTap: onClose!,
                          ),
                        ],
                      ],
                    ),
                  ),
                  // Body
                  Flexible(
                    child: SingleChildScrollView(
                      padding: bodyPadding,
                      child: body,
                    ),
                  ),
                  // Footer
                  Container(
                    padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
                    decoration: BoxDecoration(
                      color: c.surfaceChrome,
                      border: Border(top: BorderSide(color: c.borderSubtle)),
                    ),
                    child: Row(
                      children: [
                        if (footerHint != null &&
                            footerHint!.isNotEmpty &&
                            !compact)
                          Expanded(
                            child: Text(
                              footerHint!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: c.textMuted,
                                fontSize: 11,
                                fontFamily: 'JetBrains Mono',
                              ),
                            ),
                          )
                        else
                          const Spacer(),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          alignment: WrapAlignment.end,
                          children: actions,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Above-field labeled Obsidian Gold input with icon, clear/obscure action,
/// monospace option, and tactile focus ring.
class OrbitDialogField extends StatefulWidget {
  const OrbitDialogField({
    super.key,
    required this.label,
    required this.controller,
    this.hint,
    this.prefixIcon,
    this.trailingLabel,
    this.suffixIcon,
    this.required = false,
    this.mono = false,
    this.autofocus = false,
    this.obscure = false,
    this.allowClear = true,
    this.maxLines = 1,
    this.keyboardType,
    this.inputFormatters,
    this.onChanged,
    this.onSubmitted,
    this.errorText,
  });

  final String label;
  final TextEditingController controller;
  final String? hint;
  final IconData? prefixIcon;
  final Widget? trailingLabel;
  final Widget? suffixIcon;
  final bool required;
  final bool mono;
  final bool autofocus;
  final bool obscure;
  final bool allowClear;
  final int maxLines;
  final TextInputType? keyboardType;
  final List<TextInputFormatter>? inputFormatters;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final String? errorText;

  @override
  State<OrbitDialogField> createState() => _OrbitDialogFieldState();
}

class _OrbitDialogFieldState extends State<OrbitDialogField> {
  late bool _obscured;

  @override
  void initState() {
    super.initState();
    _obscured = widget.obscure;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Expanded(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.textSecondary,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  if (widget.required) ...[
                    const SizedBox(width: 3),
                    Text(
                      '*',
                      style: TextStyle(
                        color: c.accentPrimary,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (widget.trailingLabel != null) widget.trailingLabel!,
          ],
        ),
        const SizedBox(height: 6),
        ListenableBuilder(
          listenable: widget.controller,
          builder: (context, _) {
            Widget? suffix = widget.suffixIcon;
            if (suffix == null && widget.obscure) {
              suffix = IconButton(
                tooltip: _obscured ? '显示密码' : '隐藏密码',
                icon: Icon(
                  _obscured ? LucideIcons.eye : LucideIcons.eyeOff,
                  size: 14.5,
                ),
                onPressed: () => setState(() => _obscured = !_obscured),
              );
            } else if (suffix == null &&
                widget.allowClear &&
                widget.controller.text.isNotEmpty) {
              suffix = Center(
                widthFactor: 1.0,
                child: OrbitClearButton(
                  onTap: () {
                    widget.controller.clear();
                    widget.onChanged?.call('');
                  },
                ),
              );
            }
            return OrbitFocusRing(
              child: TextField(
                controller: widget.controller,
                autofocus: widget.autofocus,
                obscureText: _obscured,
                maxLines: widget.obscure ? 1 : widget.maxLines,
                keyboardType: widget.keyboardType,
                inputFormatters: widget.inputFormatters,
                onChanged: widget.onChanged,
                onSubmitted: widget.onSubmitted,
                textAlignVertical: TextAlignVertical.center,
                style: TextStyle(
                  color: c.textPrimary,
                  fontSize: 13,
                  fontFamily: widget.mono ? 'JetBrains Mono' : null,
                ),
                decoration: InputDecoration(
                  hintText: widget.hint,
                  errorText: widget.errorText,
                  prefixIcon: widget.prefixIcon != null
                      ? Icon(widget.prefixIcon, size: 14.5)
                      : null,
                  prefixIconConstraints: widget.prefixIcon != null
                      ? const BoxConstraints(minWidth: 36, minHeight: 36)
                      : null,
                  suffixIcon: suffix,
                  suffixIconConstraints: suffix != null
                      ? const BoxConstraints(minWidth: 34, minHeight: 34)
                      : null,
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

/// Clickable single-line label (such as a transfer queue file name) that copies
/// [text] on tap with hover/copied visual feedback and a full-text tooltip.
class OrbitCopyableLabel extends StatefulWidget {
  const OrbitCopyableLabel({
    super.key,
    required this.text,
    required this.copyTooltip,
    required this.copiedTooltip,
    required this.onCopy,
    this.fontSize = 12,
  });

  final String text;
  final String copyTooltip;
  final String copiedTooltip;
  final Future<void> Function(String text) onCopy;
  final double fontSize;

  @override
  State<OrbitCopyableLabel> createState() => _OrbitCopyableLabelState();
}

class _OrbitCopyableLabelState extends State<OrbitCopyableLabel> {
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void didUpdateWidget(covariant OrbitCopyableLabel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) {
      _copiedTimer?.cancel();
      _copied = false;
    }
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  Future<void> _handleTap() async {
    final text = widget.text;
    if (text.isEmpty) return;
    await widget.onCopy(text);
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    if (widget.text.isEmpty) {
      return Text(
        '',
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: c.textPrimary, fontSize: widget.fontSize),
      );
    }

    final tooltip = _copied
        ? widget.copiedTooltip
        : '${widget.text}\n${widget.copyTooltip}';

    return Align(
      alignment: Alignment.centerLeft,
      child: SelectionContainer.disabled(
        child: Tooltip(
          message: tooltip,
          waitDuration: const Duration(milliseconds: 400),
          child: Semantics(
            button: true,
            label: '${widget.text}, ${widget.copyTooltip}',
            child: OrbitPressable(
              pressScale: 0.985,
              haptic: OrbitHaptic.selection,
              onTap: () => unawaited(_handleTap()),
              builder: (context, hovered, press) {
                final lit = hovered || press > 0.12;
                final bg = _copied
                    ? c.accentSecondarySoft
                    : (lit ? c.accentPrimarySoft : Colors.transparent);
                final textColor = _copied
                    ? c.accentSecondary
                    : (lit ? c.accentPrimary : c.textPrimary);
                final iconColor = _copied
                    ? c.accentSecondary
                    : (lit
                          ? c.accentPrimary
                          : c.textMuted.withValues(alpha: 0.72));

                return AnimatedContainer(
                  duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                  curve: OrbitMotion.out,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          widget.text,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: textColor,
                            fontSize: widget.fontSize,
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        _copied ? LucideIcons.check : LucideIcons.copy,
                        size: widget.fontSize - 1,
                        color: iconColor,
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
