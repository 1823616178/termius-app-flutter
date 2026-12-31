import 'dart:async';
import 'dart:math' as math;

import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

/// The cat watches the address field and reacts to a tap or a format error.
class SwordCat extends StatefulWidget {
  static const double collapsedWidth = 48;
  static const double expandedWidth = 128;
  static const double height = 90;
  static const Duration toggleDuration = Duration(milliseconds: 380);
  static const Curve toggleCurve = Curves.easeInOutCubic;

  static double widthForReveal(double reveal) =>
      collapsedWidth + (expandedWidth - collapsedWidth) * reveal;

  const SwordCat({
    super.key,
    required this.label,
    required this.typing,
    required this.invalid,
    this.initialExpanded = false,
    this.onExpandedChanged,
  });

  final String label;
  final bool typing;
  final bool invalid;
  final bool initialExpanded;
  final ValueChanged<bool>? onExpandedChanged;

  @override
  State<SwordCat> createState() => _SwordCatState();
}

class _SwordCatState extends State<SwordCat>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  late final _hop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 560),
  );
  late final _idle = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2200),
  );
  Timer? _pause;
  Offset _look = Offset.zero;
  bool _enabled = false;
  bool _expanded = false;

  void _toggle() {
    final next = !_expanded;
    setState(() => _expanded = next);
    widget.onExpandedChanged?.call(next);
    if (_enabled && next) {
      _hop.forward(from: 0);
    } else {
      _hop.reset();
    }
  }

  @override
  void initState() {
    super.initState();
    _expanded = widget.initialExpanded;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateMotion();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setState(_updateMotion);
  }

  void _updateMotion() {
    final state = WidgetsBinding.instance.lifecycleState;
    final enabled =
        !OrbitMotion.reduced(context) &&
        TickerMode.valuesOf(context).enabled &&
        (state == null ||
            state == AppLifecycleState.resumed ||
            state == AppLifecycleState.inactive);
    if (enabled == _enabled) return;
    _enabled = enabled;
    if (enabled) {
      _scheduleIdle();
    } else {
      _pause?.cancel();
      _idle.reset();
      _hop.reset();
      _look = Offset.zero;
    }
  }

  // Let the renderer sleep between breaths, including on battery power.
  void _scheduleIdle() {
    _pause = Timer(const Duration(milliseconds: 1400), () {
      _idle.forward(from: 0).then((_) {
        if (mounted && _enabled) _scheduleIdle();
      });
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pause?.cancel();
    _idle.dispose();
    _hop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      expanded: _expanded,
      label: widget.label,
      child: RepaintBoundary(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onHover: _enabled
              ? (event) {
                  final size = context.size!;
                  final delta = event.localPosition - size.center(Offset.zero);
                  setState(
                    () => _look = Offset(
                      delta.dx * 2 / size.width,
                      delta.dy * 2 / size.height,
                    ),
                  );
                }
              : null,
          onExit: (_) => setState(() => _look = Offset.zero),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _toggle,
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: _expanded ? 1.0 : 0.0),
              duration: _enabled ? SwordCat.toggleDuration : Duration.zero,
              curve: SwordCat.toggleCurve,
              builder: (context, reveal, _) => TweenAnimationBuilder<Offset>(
                tween: Tween(end: _look),
                duration: _enabled ? OrbitMotion.fast : Duration.zero,
                curve: Curves.easeOut,
                builder: (context, look, _) => CustomPaint(
                  size: Size(SwordCat.widthForReveal(reveal), SwordCat.height),
                  painter: _SwordCatPainter(
                    reveal: reveal,
                    hop: _hop,
                    idle: _idle,
                    look: look,
                    typing: widget.typing,
                    invalid: widget.invalid,
                    colors: context.orbit,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SwordCatPainter extends CustomPainter {
  _SwordCatPainter({
    required this.reveal,
    required this.hop,
    required this.idle,
    required this.look,
    required this.typing,
    required this.invalid,
    required this.colors,
  }) : super(repaint: Listenable.merge([hop, idle]));

  final double reveal;
  final Animation<double> hop;
  final Animation<double> idle;
  final Offset look;
  final bool typing;
  final bool invalid;
  final OrbitColorTokens colors;

  static const _ink = Color(0xff341f1b);
  static const _cream = Color(0xfffff0cf);
  static const _fur = Color(0xffffb453);
  static const _ginger = Color(0xffbd5f2a);
  static const _pink = Color(0xffff8b82);

  @override
  void paint(Canvas canvas, Size size) {
    final scale = math.min(
      size.width / SwordCat.widthForReveal(reveal),
      size.height / SwordCat.height,
    );
    final hidden = 1 - reveal;
    final bounce = math.sin(hop.value * math.pi);
    final phase = idle.value * math.pi * 2;
    final breath = (1 - math.cos(phase)) / 2;
    final blink = (1 - (idle.value - .42).abs() / .055).clamp(0.0, 1.0);
    final target = typing ? const Offset(.75, .8) : look;
    final tilt = hidden * math.pi / 2;
    final gaze = Offset.fromDirection(target.direction - tilt, target.distance);
    final jade = colors.accentSecondary;
    final gold = colors.accentPrimaryHover;
    Paint fill(Color color) => Paint()..color = color;
    Paint line(Color color, double width) => fill(color)
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round;
    void oval(double x, double y, double w, double h, Color color) {
      canvas.drawOval(
        Rect.fromCenter(center: Offset(x, y), width: w, height: h),
        fill(color),
      );
    }

    void star(double x, double y, double radius, Color color) {
      canvas.save();
      canvas.translate(x, y);
      canvas.scale(radius * (1 + bounce * .5 + math.sin(phase) * x / 200));
      canvas.drawPath(
        Path()
          ..moveTo(0, -1.35)
          ..quadraticBezierTo(.1, -.1, 1, 0)
          ..quadraticBezierTo(.1, .1, 0, 1.35)
          ..quadraticBezierTo(-.1, .1, -1, 0)
          ..quadraticBezierTo(-.1, -.1, 0, -1.35),
        fill(color),
      );
      canvas.restore();
    }

    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(0, size.height / 2);
    canvas.scale(scale);
    // Pivot around the face center, keeping the chin behind the sidebar.
    canvas.translate(7 + 53 * reveal, 6 * reveal);
    canvas.rotate(tilt);
    canvas.save();
    canvas.scale(reveal);
    canvas.translate(0, -51);
    oval(0, 51, 76, 76, colors.accentPrimarySoft);
    star(-50, 34, 5, gold);
    star(-42, 21, 2.5, jade);
    star(60, 63, 4, gold);

    // Sword hilt, wrapped grip and hanging tassel.
    canvas.save();
    canvas.translate(34, 43);
    canvas.rotate(.63 + bounce * .18);
    canvas.drawLine(const Offset(0, 23), const Offset(0, -29), line(_ink, 10));
    canvas.drawLine(const Offset(0, 18), const Offset(0, -29), line(jade, 6));
    for (var y = -24.0; y < -4; y += 6) {
      canvas.drawLine(Offset(-3, y), Offset(3, y - 3), line(_ink, 2));
    }
    canvas.drawLine(const Offset(-11, 0), const Offset(11, 0), line(gold, 5));
    canvas.drawLine(const Offset(-3, -30), const Offset(3, -30), line(gold, 5));
    canvas.translate(3, -30);
    canvas.rotate(-.9 + bounce * .6 + .24 * math.sin(phase));
    canvas.drawLine(Offset.zero, const Offset(0, 11), line(gold, 1.4));
    oval(0, 16, 5, 12, colors.seal);
    canvas.restore();

    canvas.restore();
    canvas.save();
    canvas.translate(gaze.dx * 2, -7 * bounce * reveal - 2 * breath);
    canvas.rotate(.08 * gaze.dx + .035 * math.sin(phase));
    canvas.rotate(invalid ? -.18 : .09 * bounce);
    for (final sign in [-1.0, 1.0]) {
      canvas.save();
      canvas.scale(sign, 1);
      if (sign > 0) {
        canvas.translate(20, -17);
        canvas.rotate(.2 * blink);
        canvas.translate(-20, 17);
      }
      canvas.drawPath(
        Path()
          ..moveTo(7, -20)
          ..quadraticBezierTo(22, -36, 28, -35)
          ..quadraticBezierTo(33, -33, 31, -3)
          ..close(),
        fill(_fur),
      );
      canvas.drawPath(
        Path()
          ..moveTo(15, -19)
          ..quadraticBezierTo(24, -30, 26, -29)
          ..lineTo(27, -10)
          ..close(),
        fill(_pink),
      );
      canvas.restore();
    }
    const face = Rect.fromLTWH(-34, -24, 68, 52);
    canvas.drawRRect(
      RRect.fromRectAndRadius(face, const Radius.circular(26)),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [_fur, Color(0xffffcf83)],
        ).createShader(face),
    );
    oval(0, 13, 45, 26, _cream);
    canvas.drawLine(
      const Offset(0, -22),
      const Offset(0, -15),
      line(_ginger, 4),
    );
    for (final sign in [-1.0, 1.0]) {
      canvas.save();
      canvas.scale(sign, 1);
      canvas.drawLine(
        const Offset(8, -21),
        const Offset(7, -17),
        line(_ginger, 3),
      );
      oval(22, 7, 9, 5, _pink);
      for (final dy in [-1.0, 1.0]) {
        canvas.drawLine(
          Offset(29, 6 + dy * 2),
          Offset(39, 6 + dy * 5),
          line(_cream, 1.6),
        );
      }
      if (bounce > .4) {
        canvas.drawPath(
          Path()
            ..moveTo(8, 1)
            ..quadraticBezierTo(13, -7, 18, 1),
          line(_ink, 3),
        );
      } else {
        final x = 13 + sign * gaze.dx * 4;
        final y = -1.5 + gaze.dy * 4;
        oval(x, y, 8, 10 - 8 * blink, _ink);
        if (blink < .7) {
          oval(
            x - sign * 1.3,
            y - 2 + blink * 2,
            2.8,
            2.8 * (1 - blink),
            Colors.white,
          );
        }
        if (invalid) {
          canvas.drawLine(
            const Offset(9, -10),
            const Offset(16, -7),
            line(_ink, 2),
          );
        }
      }
      canvas.drawPath(
        Path()
          ..moveTo(0, 6)
          ..quadraticBezierTo(1, 13, 6, 8),
        line(_ink, 1.9),
      );
      canvas.restore();
    }
    oval(0, 5, 5, 3.6, _ink);
    canvas.restore();

    // Jade scarf and bell follow the body out.
    canvas.save();
    canvas.translate(0, -51);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-25, 72, 50, 14),
        const Radius.circular(8),
      ),
      fill(jade),
    );
    final bellX = 4 * math.sin(2 * math.pi * hop.value);
    oval(bellX, 81, 12, 12, gold);
    oval(bellX, 83, 3, 3, _ink);
    canvas.restore();

    // The two paws grip the edge above and below the face, then land
    // underneath the bell as the cat turns upright.
    for (final x in [-21.0, 21.0]) {
      canvas.save();
      canvas.translate(
        x + x.sign * 12 * hidden,
        32 * reveal - (x < 0 ? 4 : 9) * bounce,
      );
      canvas.rotate(-2 * tilt);
      oval(0, 0, 19, 14, _cream);
      for (final dx in [-2.5, 2.5]) {
        canvas.drawLine(Offset(dx, 3), Offset(dx, 6), line(_fur, 1.5));
      }
      canvas.restore();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SwordCatPainter old) =>
      old.reveal != reveal ||
      old.typing != typing ||
      old.invalid != invalid ||
      old.hop != hop ||
      old.idle != idle ||
      old.look != look ||
      old.colors != colors;
}
