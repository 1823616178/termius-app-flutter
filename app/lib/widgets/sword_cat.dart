import 'dart:math' as math;

import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

/// The cat watches the address field and reacts to a tap or a format error.
class SwordCat extends StatefulWidget {
  const SwordCat({
    super.key,
    required this.label,
    required this.typing,
    required this.invalid,
  });

  final String label;
  final bool typing;
  final bool invalid;

  @override
  State<SwordCat> createState() => _SwordCatState();
}

class _SwordCatState extends State<SwordCat>
    with SingleTickerProviderStateMixin {
  late final _hop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 560),
  );

  @override
  void dispose() {
    _hop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = OrbitMotion.reduced(context);
    return Semantics(
      button: !reduced,
      label: widget.label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: reduced ? null : () => _hop.forward(from: 0),
        child: RepaintBoundary(
          child: CustomPaint(
            size: const Size(144, 90),
            painter: _SwordCatPainter(
              hop: _hop,
              typing: widget.typing,
              invalid: widget.invalid,
              colors: context.orbit,
            ),
          ),
        ),
      ),
    );
  }
}

class _SwordCatPainter extends CustomPainter {
  _SwordCatPainter({
    required this.hop,
    required this.typing,
    required this.invalid,
    required this.colors,
  }) : super(repaint: hop);

  final Animation<double> hop;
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
    final scale = math.min(size.width / 144, size.height / 90);
    final bounce = math.sin(hop.value * math.pi);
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
      canvas.scale(radius * (1 + bounce * .5));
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
    canvas.translate(size.width / 2, size.height);
    canvas.scale(scale);
    canvas.translate(-5, -90);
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
    canvas.rotate(-.9 + bounce * .6);
    canvas.drawLine(Offset.zero, const Offset(0, 11), line(gold, 1.4));
    oval(0, 16, 5, 12, colors.seal);
    canvas.restore();

    canvas.save();
    canvas.translate(0, 51 - 7 * bounce);
    canvas.rotate(
      invalid
          ? -.18
          : typing
          ? -.08
          : .09 * bounce,
    );
    for (final sign in [-1.0, 1.0]) {
      canvas.save();
      canvas.scale(sign, 1);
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
        final x = typing ? 13 - sign * 3 : 13.0;
        final y = typing ? 1.5 : -1.5;
        oval(x, y, 8, 10, _ink);
        oval(x - sign * 1.3, y - 2, 2.8, 2.8, Colors.white);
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

    // Jade scarf, bell and paws resting on the input.
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-25, 72, 50, 14),
        const Radius.circular(8),
      ),
      fill(jade),
    );
    oval(0, 81, 12, 12, gold);
    oval(0, 83, 3, 3, _ink);
    for (final x in [-21.0, 21.0]) {
      oval(x, 83, 19, 14, _cream);
      for (final dx in [-2.5, 2.5]) {
        canvas.drawLine(
          Offset(x + dx, 86),
          Offset(x + dx, 89),
          line(_fur, 1.5),
        );
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SwordCatPainter old) =>
      old.typing != typing ||
      old.invalid != invalid ||
      old.hop != hop ||
      old.colors != colors;
}
