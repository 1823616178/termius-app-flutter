import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

/// Native GPU-accelerated 3D SSH connecting stage for Graphite Orbit.
///
/// Renders a true perspective-projected 3D dual-polyhedron core (translucent
/// obsidian-gold icosahedron enclosing a counter-rotating jade/gold octahedron
/// energy core), three precessing 3D gyroscopic orbital rings with real
/// front/back depth occlusion, orbiting 3D signal satellites with tapered
/// trails, per-vertex Blinn-Phong specular lighting via [Canvas.drawVertices],
/// and interactive cursor-driven 3D camera parallax.
class SshConnecting3dOverlay extends StatefulWidget {
  const SshConnecting3dOverlay({
    super.key,
    required this.title,
    required this.endpoint,
    required this.state,
    required this.statusMessage,
    this.protocol = 'SSH',
    this.surfaceColor,
  });

  final String title;
  final String endpoint;
  final String state; // 'connecting' | 'verifying' | 'authenticating' | 'initializing'
  final String statusMessage;
  final String protocol; // 'SSH' | 'SFTP'
  final Color? surfaceColor;

  @override
  State<SshConnecting3dOverlay> createState() => _SshConnecting3dOverlayState();
}

class _SshConnecting3dOverlayState extends State<SshConnecting3dOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ticker;
  double _phase = 0.0;
  Duration? _lastElapsed;
  double _targetYaw = 0.0;
  double _targetPitch = 0.0;
  double _camYaw = 0.0;
  double _camPitch = 0.0;
  double _authBlend = 0.0;
  bool _reduced = false;

  bool get _isElevatedPhase =>
      widget.state == 'authenticating' ||
      widget.state == 'verifying' ||
      widget.state == 'initializing';

  @override
  void initState() {
    super.initState();
    _authBlend = _isElevatedPhase ? 1.0 : 0.0;
    _ticker = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 12),
    )..addListener(_onTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextReduced = OrbitMotion.reduced(context);
    if (nextReduced != _reduced || (!_ticker.isAnimating && !nextReduced)) {
      _reduced = nextReduced;
      if (_reduced) {
        _ticker.stop();
        _lastElapsed = null;
        _phase = 0.85;
        _camYaw = 0.14;
        _camPitch = -0.10;
      } else if (!_ticker.isAnimating) {
        _lastElapsed = null;
        _ticker.repeat();
      }
    }
  }

  @override
  void didUpdateWidget(covariant SshConnecting3dOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_reduced && oldWidget.state != widget.state) {
      _authBlend = _isElevatedPhase ? 1.0 : 0.0;
    }
  }

  @override
  void dispose() {
    _ticker.removeListener(_onTick);
    _ticker.dispose();
    super.dispose();
  }

  void _onTick() {
    final elapsed = _ticker.lastElapsedDuration;
    final dt = _lastElapsed == null || elapsed == null
        ? 0.016
        : ((elapsed - _lastElapsed!).inMicroseconds / 1e6).clamp(0.0, 0.05);
    _lastElapsed = elapsed;

    final authTarget = _isElevatedPhase ? 1.0 : 0.0;
    final lerpFactor = 1.0 - math.exp(-dt * 6.5);
    _authBlend += (authTarget - _authBlend) * lerpFactor;
    _camYaw += (_targetYaw - _camYaw) * lerpFactor;
    _camPitch += (_targetPitch - _camPitch) * lerpFactor;

    final speed = 1.0 + _authBlend * 0.55;
    _phase = (_phase + dt * speed) % (math.pi * 200.0);
  }

  void _onHover(PointerEvent event, Size size) {
    if (_reduced || size.width <= 0 || size.height <= 0) return;
    final nx = ((event.localPosition.dx / size.width) * 2.0 - 1.0).clamp(-1.0, 1.0);
    final ny = ((event.localPosition.dy / size.height) * 2.0 - 1.0).clamp(-1.0, 1.0);
    _targetYaw = nx * 0.34;
    _targetPitch = ny * 0.26;
  }

  void _onExit(PointerEvent _) {
    _targetYaw = 0.0;
    _targetPitch = 0.0;
  }

  String _defaultStatusMessage() {
    if (widget.protocol == 'SFTP') {
      return switch (widget.state) {
        'verifying' => '等待确认服务器主机指纹...',
        'authenticating' => '正在校验 SSH 身份凭据...',
        'initializing' => '正在初始化 SFTP 子系统与目录...',
        _ => '正在建立 SFTP 安全通道...',
      };
    }
    return switch (widget.state) {
      'verifying' => '等待确认服务器主机指纹...',
      'authenticating' => '正在校验 SSH 身份凭据...',
      _ => '正在建立安全加密通道...',
    };
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final elevated = _isElevatedPhase;
    final baseSurface = widget.surfaceColor ?? c.terminalBg;

    return LayoutBuilder(
      builder: (context, constraints) {
        final shortPane = constraints.maxHeight < 270;
        final veryCompact = constraints.maxHeight < 185 || constraints.maxWidth < 290;
        final orbSize = veryCompact
            ? 84.0
            : shortPane
                ? 116.0
                : 152.0;

        return MouseRegion(
          onHover: (e) => _onHover(e, constraints.biggest),
          onExit: _onExit,
          child: Container(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: const Alignment(0, -0.18),
                radius: 0.92,
                colors: [
                  Color.lerp(
                    baseSurface,
                    elevated ? c.accentSecondary : c.accentPrimary,
                    0.075,
                  )!.withValues(alpha: 0.94),
                  baseSurface.withValues(alpha: 0.96),
                ],
              ),
            ),
            alignment: Alignment.center,
            padding: EdgeInsets.symmetric(
              horizontal: veryCompact ? 12 : 20,
              vertical: veryCompact ? 8 : 16,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 380),
              child: SingleChildScrollView(
                physics: const ClampingScrollPhysics(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Native 3D Graphite Orbit Core
                    SizedBox(
                      width: orbSize,
                      height: orbSize,
                      child: RepaintBoundary(
                        child: CustomPaint(
                          painter: _GraphiteOrbit3dPainter(
                            repaint: _ticker,
                            getPhase: () => _phase,
                            getAuthBlend: () => _authBlend,
                            getCamYaw: () => _camYaw,
                            getCamPitch: () => _camPitch,
                            stateKey: widget.state,
                            tokens: c,
                          ),
                        ),
                      ),
                    ),
                    SizedBox(height: veryCompact ? 6 : 12),
                    // Target host badge
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5.5),
                      decoration: BoxDecoration(
                        color: c.surface1.withValues(alpha: 0.92),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: elevated
                              ? c.accentSecondary.withValues(alpha: 0.45)
                              : c.accentPrimaryRing,
                        ),
                        boxShadow: const [
                          BoxShadow(
                            color: Colors.black45,
                            blurRadius: 12,
                            offset: Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1.5),
                            decoration: BoxDecoration(
                              color: elevated
                                  ? c.accentSecondarySoft
                                  : c.accentPrimarySoft,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              widget.protocol,
                              style: TextStyle(
                                color: elevated ? c.accentSecondary : c.accentPrimary,
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                fontFamily: 'JetBrains Mono',
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              widget.title.isNotEmpty ? widget.title : widget.endpoint,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: c.textPrimary,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (!veryCompact &&
                              widget.endpoint.isNotEmpty &&
                              widget.endpoint != widget.title) ...[
                            const SizedBox(width: 7),
                            Flexible(
                              child: Text(
                                widget.endpoint,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: c.textMuted,
                                  fontSize: 11,
                                  fontFamily: 'JetBrains Mono',
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (!veryCompact) ...[
                      SizedBox(height: shortPane ? 8 : 12),
                      // 3-step handshake stepper
                      _HandshakeStepper(
                        state: widget.state,
                        finalStepLabel: widget.protocol == 'SFTP' ? 'SFTP' : '终端',
                        tokens: c,
                      ),
                    ],
                    SizedBox(height: veryCompact ? 5 : 8),
                    Text(
                      widget.statusMessage.isNotEmpty
                          ? widget.statusMessage
                          : _defaultStatusMessage(),
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: c.textSecondary,
                        fontSize: 11.5,
                        fontFamily: 'JetBrains Mono',
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _HandshakeStepper extends StatelessWidget {
  const _HandshakeStepper({
    required this.state,
    required this.finalStepLabel,
    required this.tokens,
  });

  final String state;
  final String finalStepLabel;
  final OrbitColorTokens tokens;

  @override
  Widget build(BuildContext context) {
    final c = tokens;
    final authActive = state == 'authenticating' || state == 'verifying';
    final finalActive = state == 'initializing';
    final handshakeDone = authActive || finalActive;
    final authDone = finalActive;

    Widget step(String label, {required bool done, required bool active}) {
      final dotColor = done
          ? c.accentSecondary
          : active
              ? c.accentPrimary
              : c.textDisabled;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 15,
            height: 15,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: done
                  ? c.accentSecondarySoft
                  : active
                      ? c.accentPrimarySoft
                      : c.surface1,
              shape: BoxShape.circle,
              border: Border.all(
                color: done
                    ? c.accentSecondary
                    : active
                        ? c.accentPrimary
                        : c.borderControl,
              ),
            ),
            child: done
                ? Icon(LucideIcons.check, size: 9.5, color: c.accentSecondary)
                : Container(
                    width: 5,
                    height: 5,
                    decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
                  ),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              color: active
                  ? c.textPrimary
                  : done
                      ? c.accentSecondary
                      : c.textMuted,
              fontSize: 11,
              fontWeight: active || done ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ],
      );
    }

    Widget connector(bool lit) => Container(
          width: 18,
          height: 1.2,
          margin: const EdgeInsets.symmetric(horizontal: 6),
          color: lit ? c.accentSecondary.withValues(alpha: 0.7) : c.borderControl,
        );

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        step('握手', done: handshakeDone, active: !handshakeDone),
        connector(handshakeDone),
        step('认证', done: authDone, active: authActive),
        connector(authDone),
        step(finalStepLabel, done: false, active: finalActive),
      ],
    );
  }
}

/// Compact centered 3D dual-polyhedron orb loader for SFTP directory listings
/// and async loading panels.
class Orbit3dLoadingIndicator extends StatefulWidget {
  const Orbit3dLoadingIndicator({
    super.key,
    this.size = 76,
    this.label,
    this.accentPulse = true,
  });

  final double size;
  final String? label;
  final bool accentPulse;

  @override
  State<Orbit3dLoadingIndicator> createState() => _Orbit3dLoadingIndicatorState();
}

class _Orbit3dLoadingIndicatorState extends State<Orbit3dLoadingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ticker;
  double _phase = 0.0;
  Duration? _lastElapsed;
  bool _reduced = false;

  @override
  void initState() {
    super.initState();
    _ticker = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 12),
    )..addListener(_onTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextReduced = OrbitMotion.reduced(context);
    if (nextReduced != _reduced || (!_ticker.isAnimating && !nextReduced)) {
      _reduced = nextReduced;
      if (_reduced) {
        _ticker.stop();
        _lastElapsed = null;
        _phase = 0.85;
      } else if (!_ticker.isAnimating) {
        _lastElapsed = null;
        _ticker.repeat();
      }
    }
  }

  @override
  void dispose() {
    _ticker.removeListener(_onTick);
    _ticker.dispose();
    super.dispose();
  }

  void _onTick() {
    final elapsed = _ticker.lastElapsedDuration;
    final dt = _lastElapsed == null || elapsed == null
        ? 0.016
        : ((elapsed - _lastElapsed!).inMicroseconds / 1e6).clamp(0.0, 0.05);
    _lastElapsed = elapsed;
    final speed = widget.accentPulse ? 1.3 : 1.0;
    _phase = (_phase + dt * speed) % (math.pi * 200.0);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: widget.size,
          height: widget.size,
          child: RepaintBoundary(
            child: CustomPaint(
              painter: _GraphiteOrbit3dPainter(
                repaint: _ticker,
                getPhase: () => _phase,
                getAuthBlend: () => widget.accentPulse ? 1.0 : 0.0,
                getCamYaw: () => 0.10,
                getCamPitch: () => -0.08,
                stateKey: widget.accentPulse ? 'initializing' : 'connecting',
                tokens: c,
              ),
            ),
          ),
        ),
        if (widget.label != null && widget.label!.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            widget.label!,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: c.textSecondary,
              fontSize: 12,
              fontFamily: 'JetBrains Mono',
            ),
          ),
        ],
      ],
    );
  }
}

/// Compact native 3D tilted orbital ring indicator for pane headers and tab bars
/// while an SSH session is connecting or authenticating.
class OrbitMini3dIndicator extends StatefulWidget {
  const OrbitMini3dIndicator({
    super.key,
    this.size = 12,
    this.authenticating = false,
  });

  final double size;
  final bool authenticating;

  @override
  State<OrbitMini3dIndicator> createState() => _OrbitMini3dIndicatorState();
}

class _OrbitMini3dIndicatorState extends State<OrbitMini3dIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  bool _reduced = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextReduced = OrbitMotion.reduced(context);
    if (nextReduced != _reduced || (!_ctrl.isAnimating && !nextReduced)) {
      _reduced = nextReduced;
      if (_reduced) {
        _ctrl.stop();
        _ctrl.value = 0.25;
      } else if (!_ctrl.isAnimating) {
        _ctrl.repeat();
      }
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _MiniOrbit3dPainter(
            repaint: _ctrl,
            getProgress: () => _ctrl.value,
            color: widget.authenticating ? c.accentSecondary : c.accentPrimary,
            coreColor: widget.authenticating ? c.accentPrimaryHover : c.accentSecondary,
          ),
        ),
      ),
    );
  }
}

class _MiniOrbit3dPainter extends CustomPainter {
  _MiniOrbit3dPainter({
    required Listenable repaint,
    required this.getProgress,
    required this.color,
    required this.coreColor,
  }) : super(repaint: repaint);

  final double Function() getProgress;
  final Color color;
  final Color coreColor;

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width * 0.5;
    final cy = size.height * 0.5;
    final radius = math.min(cx, cy) * 0.88;
    final angle = getProgress() * math.pi * 2.0;

    // Project a 3D tilted ring + orbiting bead in front/behind the central core.
    const segments = 20;
    const tiltX = 0.95;
    final spinY = angle;
    final cosTx = math.cos(tiltX);
    final sinTx = math.sin(tiltX);
    final cosSy = math.cos(spinY);
    final sinSy = math.sin(spinY);

    (double x, double y, double z) project(double a) {
      final lx = math.cos(a);
      final ly = math.sin(a);
      // Tilt around X, then precess around Y.
      final y1 = ly * cosTx;
      final z1 = ly * sinTx;
      final x2 = lx * cosSy + z1 * sinSy;
      final z2 = -lx * sinSy + z1 * cosSy;
      final persp = 3.2 / (3.2 - z2);
      return (cx + x2 * radius * persp, cy - y1 * radius * persp, z2);
    }

    // Back ring half (z <= 0)
    final backPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1
      ..strokeCap = StrokeCap.round
      ..color = color.withValues(alpha: 0.35);
    final frontPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.45
      ..strokeCap = StrokeCap.round
      ..color = color.withValues(alpha: 0.95);

    var prev = project(0);
    final frontSegs = <(Offset, Offset)>[];
    for (var i = 1; i <= segments; i++) {
      final cur = project((i / segments) * math.pi * 2.0);
      final midZ = (prev.$3 + cur.$3) * 0.5;
      final p0 = Offset(prev.$1, prev.$2);
      final p1 = Offset(cur.$1, cur.$2);
      if (midZ <= 0) {
        canvas.drawLine(p0, p1, backPaint);
      } else {
        frontSegs.add((p0, p1));
      }
      prev = cur;
    }

    // Central 3D core node
    canvas.drawCircle(
      Offset(cx, cy),
      radius * 0.34,
      Paint()..color = coreColor.withValues(alpha: 0.95),
    );

    // Front ring half (z > 0) occluding the core
    for (final seg in frontSegs) {
      canvas.drawLine(seg.$1, seg.$2, frontPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _MiniOrbit3dPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.coreColor != coreColor;
}

// ---- Native 3D Math, Geometry & Depth-Sorted GPU Mesh Painter ----

final class _Vec3 {
  const _Vec3(this.x, this.y, this.z);
  final double x;
  final double y;
  final double z;

  _Vec3 operator +(_Vec3 o) => _Vec3(x + o.x, y + o.y, z + o.z);
  _Vec3 operator -(_Vec3 o) => _Vec3(x - o.x, y - o.y, z - o.z);
  _Vec3 operator *(double s) => _Vec3(x * s, y * s, z * s);

  double dot(_Vec3 o) => x * o.x + y * o.y + z * o.z;

  _Vec3 cross(_Vec3 o) => _Vec3(
        y * o.z - z * o.y,
        z * o.x - x * o.z,
        x * o.y - y * o.x,
      );

  _Vec3 normalized() {
    final len = math.sqrt(x * x + y * y + z * z);
    if (len <= 1e-9) return const _Vec3(0, 0, 1);
    return _Vec3(x / len, y / len, z / len);
  }
}

final class _Mesh3d {
  _Mesh3d(this.vertices, List<(int, int, int)> rawFaces) : faces = _ensureOutward(vertices, rawFaces);

  final List<_Vec3> vertices;
  final List<(int, int, int)> faces;

  static List<(int, int, int)> _ensureOutward(
    List<_Vec3> verts,
    List<(int, int, int)> raw,
  ) {
    final fixed = <(int, int, int)>[];
    for (final (a, b, c) in raw) {
      final v0 = verts[a];
      final v1 = verts[b];
      final v2 = verts[c];
      final n = (v1 - v0).cross(v2 - v0);
      final centroid = (v0 + v1 + v2) * (1.0 / 3.0);
      if (n.dot(centroid) < 0) {
        fixed.add((a, c, b));
      } else {
        fixed.add((a, b, c));
      }
    }
    return List.unmodifiable(fixed);
  }

  static final _Mesh3d icosahedron = _buildIcosahedron();
  static final _Mesh3d octahedron = _buildOctahedron();

  static _Mesh3d _buildIcosahedron() {
    final phi = (1.0 + math.sqrt(5.0)) * 0.5;
    final rawVerts = <_Vec3>[
      _Vec3(-1, phi, 0),
      _Vec3(1, phi, 0),
      _Vec3(-1, -phi, 0),
      _Vec3(1, -phi, 0),
      _Vec3(0, -1, phi),
      _Vec3(0, 1, phi),
      _Vec3(0, -1, -phi),
      _Vec3(0, 1, -phi),
      _Vec3(phi, 0, -1),
      _Vec3(phi, 0, 1),
      _Vec3(-phi, 0, -1),
      _Vec3(-phi, 0, 1),
    ].map((v) => v.normalized()).toList(growable: false);

    const rawFaces = <(int, int, int)>[
      (0, 11, 5), (0, 5, 1), (0, 1, 7), (0, 7, 10), (0, 10, 11),
      (1, 5, 9), (5, 11, 4), (11, 10, 2), (10, 7, 6), (7, 1, 8),
      (3, 9, 4), (3, 4, 2), (3, 2, 6), (3, 6, 8), (3, 8, 9),
      (4, 9, 5), (2, 4, 11), (6, 2, 10), (8, 6, 7), (9, 8, 1),
    ];
    return _Mesh3d(rawVerts, rawFaces);
  }

  static _Mesh3d _buildOctahedron() {
    const verts = <_Vec3>[
      _Vec3(1, 0, 0),
      _Vec3(-1, 0, 0),
      _Vec3(0, 1, 0),
      _Vec3(0, -1, 0),
      _Vec3(0, 0, 1),
      _Vec3(0, 0, -1),
    ];
    const faces = <(int, int, int)>[
      (0, 2, 4), (2, 1, 4), (1, 3, 4), (3, 0, 4),
      (2, 0, 5), (1, 2, 5), (3, 1, 5), (0, 3, 5),
    ];
    return _Mesh3d(verts, faces);
  }
}

sealed class _DepthPrimitive {
  _DepthPrimitive(this.depth);
  final double depth;
}

final class _TriPrimitive extends _DepthPrimitive {
  _TriPrimitive({
    required double depth,
    required this.p0,
    required this.p1,
    required this.p2,
    required this.c0,
    required this.c1,
    required this.c2,
    required this.edgeColor,
    required this.edgeWidth,
  }) : super(depth);

  final Offset p0;
  final Offset p1;
  final Offset p2;
  final Color c0;
  final Color c1;
  final Color c2;
  final Color edgeColor;
  final double edgeWidth;
}

final class _LinePrimitive extends _DepthPrimitive {
  _LinePrimitive({
    required double depth,
    required this.p0,
    required this.p1,
    required this.color,
    required this.strokeWidth,
    this.glowColor,
  }) : super(depth);

  final Offset p0;
  final Offset p1;
  final Color color;
  final double strokeWidth;
  final Color? glowColor;
}

final class _NodePrimitive extends _DepthPrimitive {
  _NodePrimitive({
    required double depth,
    required this.center,
    required this.radius,
    required this.color,
    required this.coreColor,
  }) : super(depth);

  final Offset center;
  final double radius;
  final Color color;
  final Color coreColor;
}

class _GraphiteOrbit3dPainter extends CustomPainter {
  _GraphiteOrbit3dPainter({
    required Listenable repaint,
    required this.getPhase,
    required this.getAuthBlend,
    required this.getCamYaw,
    required this.getCamPitch,
    required this.stateKey,
    required this.tokens,
  }) : super(repaint: repaint);

  final double Function() getPhase;
  final double Function() getAuthBlend;
  final double Function() getCamYaw;
  final double Function() getCamPitch;
  final String stateKey;
  final OrbitColorTokens tokens;

  static final _Vec3 _keyLight = const _Vec3(-0.55, 0.72, 0.85).normalized();
  static final _Vec3 _rimLight = const _Vec3(0.76, -0.42, 0.38).normalized();
  static const _Vec3 _viewDir = _Vec3(0, 0, 1);
  static final _Vec3 _halfKey = (_keyLight + _viewDir).normalized();

  static _Vec3 _rotateEuler(_Vec3 v, double rx, double ry, double rz) {
    final sx = math.sin(rx);
    final cx = math.cos(rx);
    final y1 = v.y * cx - v.z * sx;
    final z1 = v.y * sx + v.z * cx;

    final sy = math.sin(ry);
    final cy = math.cos(ry);
    final x2 = v.x * cy + z1 * sy;
    final z2 = -v.x * sy + z1 * cy;

    final sz = math.sin(rz);
    final cz = math.cos(rz);
    final x3 = x2 * cz - y1 * sz;
    final y3 = x2 * sz + y1 * cz;
    return _Vec3(x3, y3, z2);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width * 0.5;
    final cy = size.height * 0.5;
    final scaleBase = math.min(size.width, size.height) * 0.245;
    const camDist = 4.6;
    final focal = scaleBase * 3.1;

    final t = getPhase();
    final auth = getAuthBlend();
    final camYaw = getCamYaw();
    final camPitch = getCamPitch();

    final gold = tokens.accentPrimary;
    final goldHi = tokens.accentPrimaryHover;
    final jade = tokens.accentSecondary;
    final obsidian = tokens.surface1;

    Offset project(_Vec3 p) {
      final inv = focal / (camDist - p.z).clamp(1.2, 12.0);
      return Offset(cx + p.x * inv, cy - p.y * inv);
    }

    double perspScale(_Vec3 p) => (camDist / (camDist - p.z).clamp(1.2, 12.0));

    _Vec3 toCamera(_Vec3 world) => _rotateEuler(world, camPitch, camYaw, 0);

    // 0. Subtle ambient 3D volumetric core aura behind everything.
    final auraRadius = scaleBase * 2.05;
    final auraColor = Color.lerp(gold, jade, auth * 0.55)!;
    canvas.drawCircle(
      Offset(cx, cy),
      auraRadius,
      Paint()
        ..shader = ui.Gradient.radial(
          Offset(cx, cy),
          auraRadius,
          [
            auraColor.withValues(alpha: 0.16 + 0.04 * math.sin(t * 2.2)),
            auraColor.withValues(alpha: 0.05),
            Colors.transparent,
          ],
          const [0.0, 0.45, 1.0],
        ),
    );

    // 1. Subtle 3D perspective floor ring below the core for grounded spatial depth.
    _paintPerspectiveFloorRing(canvas, toCamera, project, t, gold, jade, auth);

    final primitives = <_DepthPrimitive>[];

    // 2. Inner energy core (counter-rotating 3D Octahedron).
    final innerPulse = 0.44 + 0.035 * math.sin(t * 3.2);
    final innerMesh = _Mesh3d.octahedron;
    final innerTransformed = [
      for (final v in innerMesh.vertices)
        toCamera(_rotateEuler(v * innerPulse, -t * 1.15, t * 1.45, t * 0.4)),
    ];
    final innerBase = Color.lerp(gold, jade, 0.35 + auth * 0.55)!;
    for (final (a, b, cIdx) in innerMesh.faces) {
      final v0 = innerTransformed[a];
      final v1 = innerTransformed[b];
      final v2 = innerTransformed[cIdx];
      final n = (v1 - v0).cross(v2 - v0).normalized();
      if (n.z <= -0.05) continue; // Back-face cull solid inner core
      final diff = n.dot(_keyLight).clamp(0.0, 1.0);
      final spec = math.pow(n.dot(_halfKey).clamp(0.0, 1.0), 12).toDouble();
      final rim = n.dot(_rimLight).clamp(0.0, 1.0);
      Color shadeVertex(_Vec3 vert) {
        final vn = (n * 0.72 + vert.normalized() * 0.28).normalized();
        final vd = vn.dot(_keyLight).clamp(0.0, 1.0);
        final vs = math.pow(vn.dot(_halfKey).clamp(0.0, 1.0), 14).toDouble();
        final base = Color.lerp(
          obsidian,
          innerBase,
          (0.45 + vd * 0.55 + rim * 0.18).clamp(0.0, 1.0),
        )!;
        return Color.lerp(base, Colors.white, (vs * 0.65).clamp(0.0, 0.75))!
            .withValues(alpha: 0.92);
      }

      primitives.add(
        _TriPrimitive(
          depth: (v0.z + v1.z + v2.z) / 3.0,
          p0: project(v0),
          p1: project(v1),
          p2: project(v2),
          c0: shadeVertex(v0),
          c1: shadeVertex(v1),
          c2: shadeVertex(v2),
          edgeColor: Color.lerp(goldHi, jade, auth * 0.6)!
              .withValues(alpha: 0.55 + diff * 0.35 + spec * 0.1),
          edgeWidth: 0.85,
        ),
      );
    }

    // 3. Outer faceted Obsidian-Gold Icosahedron crystal shell (translucent dual-sided 3D glass).
    final outerScale = 0.94 - auth * 0.04;
    final outerMesh = _Mesh3d.icosahedron;
    final outerTransformed = [
      for (final v in outerMesh.vertices)
        toCamera(_rotateEuler(v * outerScale, t * 0.48 + 0.32, t * 0.76, t * 0.22)),
    ];
    for (final (a, b, cIdx) in outerMesh.faces) {
      final v0 = outerTransformed[a];
      final v1 = outerTransformed[b];
      final v2 = outerTransformed[cIdx];
      final n = (v1 - v0).cross(v2 - v0).normalized();
      final depth = (v0.z + v1.z + v2.z) / 3.0;
      final front = n.z > 0;
      if (!front) {
        // Subtle translucent back facet for authentic 3D crystal volume.
        final backFill = obsidian.withValues(alpha: 0.18);
        primitives.add(
          _TriPrimitive(
            depth: depth,
            p0: project(v0),
            p1: project(v1),
            p2: project(v2),
            c0: backFill,
            c1: backFill,
            c2: backFill,
            edgeColor: gold.withValues(alpha: 0.14),
            edgeWidth: 0.65,
          ),
        );
        continue;
      }

      Color shadeOuter(_Vec3 vert) {
        final vn = (n * 0.80 + vert.normalized() * 0.20).normalized();
        final diff = vn.dot(_keyLight).clamp(0.0, 1.0);
        final rim = vn.dot(_rimLight).clamp(0.0, 1.0);
        final spec = math.pow(vn.dot(_halfKey).clamp(0.0, 1.0), 18).toDouble();
        var col = Color.lerp(
          const Color(0xFF0A0F0E),
          const Color(0xFF1F2825),
          (0.25 + diff * 0.75).clamp(0.0, 1.0),
        )!;
        col = Color.lerp(col, gold, (diff * 0.26 + spec * 0.55).clamp(0.0, 0.85))!;
        col = Color.lerp(col, jade, (rim * (0.20 + auth * 0.22)).clamp(0.0, 0.5))!;
        col = Color.lerp(col, goldHi, (spec * 0.72).clamp(0.0, 0.8))!;
        // Slight fresnel transparency so the glowing inner octahedron peeks through.
        final fresnel = (1.0 - vn.z.clamp(0.0, 1.0));
        final alpha = (0.48 + fresnel * 0.34 + spec * 0.16).clamp(0.45, 0.90);
        return col.withValues(alpha: alpha);
      }

      final faceHighlight = math.pow(n.dot(_halfKey).clamp(0.0, 1.0), 10).toDouble();
      primitives.add(
        _TriPrimitive(
          depth: depth,
          p0: project(v0),
          p1: project(v1),
          p2: project(v2),
          c0: shadeOuter(v0),
          c1: shadeOuter(v1),
          c2: shadeOuter(v2),
          edgeColor: Color.lerp(gold, goldHi, faceHighlight)!
              .withValues(alpha: 0.42 + faceHighlight * 0.45),
          edgeWidth: 0.95 + faceHighlight * 0.45,
        ),
      );
    }

    // 4. Three inclined 3D gyroscopic orbital rings + orbiting 3D satellites with trails.
    final tighten = 1.0 - auth * 0.08;
    final rings = <({
      double radius,
      double rx,
      double ry,
      double rz,
      Color color,
      Color satCore,
      double satSpeed,
      double satOffset,
      double baseWidth,
      bool dashed,
    })>[
      (
        radius: 1.44 * tighten,
        rx: 1.12 + 0.14 * math.sin(t * 0.55),
        ry: t * 0.38,
        rz: 0.28,
        color: gold,
        satCore: goldHi,
        satSpeed: 1.85,
        satOffset: 0.0,
        baseWidth: 1.55,
        dashed: false,
      ),
      (
        radius: 1.70 * tighten,
        rx: -0.96 + 0.12 * math.cos(t * 0.48),
        ry: -t * 0.32 + 1.05,
        rz: -0.52,
        color: jade,
        satCore: Colors.white,
        satSpeed: -1.45,
        satOffset: 2.2,
        baseWidth: 1.35,
        dashed: false,
      ),
      (
        radius: 1.94 * tighten,
        rx: 0.62,
        ry: t * 0.22 - 0.8,
        rz: 1.08 + 0.10 * math.sin(t * 0.4),
        color: Color.lerp(gold, jade, 0.35 + auth * 0.4)!,
        satCore: goldHi,
        satSpeed: 1.15,
        satOffset: 4.3,
        baseWidth: 1.05,
        dashed: true,
      ),
    ];

    const ringSegs = 44;
    for (final ring in rings) {
      _Vec3 ringPoint(double theta) {
        final local = _Vec3(math.cos(theta) * ring.radius, math.sin(theta) * ring.radius, 0);
        return toCamera(_rotateEuler(local, ring.rx, ring.ry, ring.rz));
      }

      var prev = ringPoint(0);
      for (var i = 1; i <= ringSegs; i++) {
        final theta = (i / ringSegs) * math.pi * 2.0;
        final cur = ringPoint(theta);
        if (!ring.dashed || i.isOdd) {
          final midZ = (prev.z + cur.z) * 0.5;
          final depthNorm = ((midZ + 2.0) / 4.0).clamp(0.0, 1.0);
          final alpha = ring.dashed
              ? (0.14 + depthNorm * 0.36)
              : (0.18 + depthNorm * 0.62);
          final w = ring.baseWidth * (0.65 + depthNorm * 0.55);
          primitives.add(
            _LinePrimitive(
              depth: midZ,
              p0: project(prev),
              p1: project(cur),
              color: ring.color.withValues(alpha: alpha),
              strokeWidth: w,
              glowColor: (!ring.dashed && midZ > 0.35)
                  ? ring.color.withValues(alpha: 0.22 * depthNorm)
                  : null,
            ),
          );
        }
        prev = cur;
      }

      // Orbiting 3D satellite + tapered 10-segment 3D comet trail.
      final satTheta = t * ring.satSpeed + ring.satOffset;
      final dir = ring.satSpeed >= 0 ? -1.0 : 1.0;
      const trailSteps = 10;
      var trailPrev = ringPoint(satTheta);
      for (var s = 1; s <= trailSteps; s++) {
        final frac = s / trailSteps;
        final trailCur = ringPoint(satTheta + dir * frac * 0.72);
        final midZ = (trailPrev.z + trailCur.z) * 0.5;
        final depthNorm = ((midZ + 2.0) / 4.0).clamp(0.0, 1.0);
        final fade = (1.0 - frac) * (1.0 - frac);
        primitives.add(
          _LinePrimitive(
            depth: midZ + 0.02,
            p0: project(trailPrev),
            p1: project(trailCur),
            color: ring.satCore.withValues(alpha: (0.85 * fade * (0.35 + depthNorm * 0.65))),
            strokeWidth: (2.4 * (1.0 - frac * 0.7)) * (0.7 + depthNorm * 0.45),
          ),
        );
        trailPrev = trailCur;
      }

      final satPos = ringPoint(satTheta);
      final satScale = perspScale(satPos);
      primitives.add(
        _NodePrimitive(
          depth: satPos.z + 0.03,
          center: project(satPos),
          radius: 3.1 * satScale,
          color: ring.color,
          coreColor: ring.satCore,
        ),
      );
    }

    // 5. Sort all 3D primitives back-to-front (true 3D occlusion!).
    primitives.sort((a, b) => a.depth.compareTo(b.depth));

    final triPaint = Paint()..isAntiAlias = true;
    final edgePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    final linePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;
    final posBuf = Float32List(6);
    final colBuf = Int32List(3);
    final edgePath = Path();

    for (final item in primitives) {
      switch (item) {
        case _TriPrimitive():
          posBuf[0] = item.p0.dx;
          posBuf[1] = item.p0.dy;
          posBuf[2] = item.p1.dx;
          posBuf[3] = item.p1.dy;
          posBuf[4] = item.p2.dx;
          posBuf[5] = item.p2.dy;
          colBuf[0] = item.c0.toARGB32();
          colBuf[1] = item.c1.toARGB32();
          colBuf[2] = item.c2.toARGB32();
          final verts = ui.Vertices.raw(
            ui.VertexMode.triangles,
            posBuf,
            colors: colBuf,
          );
          // BlendMode.dst renders the per-vertex Blinn-Phong colors directly
          // (ignoring triPaint.color, which is the source in drawVertices).
          canvas.drawVertices(verts, ui.BlendMode.dst, triPaint);
          verts.dispose();
          edgePaint
            ..color = item.edgeColor
            ..strokeWidth = item.edgeWidth;
          edgePath
            ..reset()
            ..moveTo(item.p0.dx, item.p0.dy)
            ..lineTo(item.p1.dx, item.p1.dy)
            ..lineTo(item.p2.dx, item.p2.dy)
            ..close();
          canvas.drawPath(edgePath, edgePaint);
        case _LinePrimitive():
          if (item.glowColor != null) {
            linePaint
              ..color = item.glowColor!
              ..strokeWidth = item.strokeWidth * 3.0;
            canvas.drawLine(item.p0, item.p1, linePaint);
          }
          linePaint
            ..color = item.color
            ..strokeWidth = item.strokeWidth;
          canvas.drawLine(item.p0, item.p1, linePaint);
        case _NodePrimitive():
          final haloR = item.radius * 3.2;
          canvas.drawCircle(
            item.center,
            haloR,
            Paint()
              ..shader = ui.Gradient.radial(
                item.center,
                haloR,
                [
                  item.color.withValues(alpha: 0.72),
                  item.color.withValues(alpha: 0.16),
                  Colors.transparent,
                ],
                const [0.0, 0.45, 1.0],
              ),
          );
          canvas.drawCircle(
            item.center,
            item.radius,
            Paint()..color = item.coreColor.withValues(alpha: 0.96),
          );
      }
    }
  }

  void _paintPerspectiveFloorRing(
    Canvas canvas,
    _Vec3 Function(_Vec3) toCamera,
    Offset Function(_Vec3) project,
    double t,
    Color gold,
    Color jade,
    double auth,
  ) {
    const segs = 32;
    final ringColor = Color.lerp(gold, jade, auth * 0.5)!;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.9
      ..color = ringColor.withValues(alpha: 0.14);

    for (final r in const [0.85, 1.38]) {
      final path = Path();
      for (var i = 0; i <= segs; i++) {
        final a = (i / segs) * math.pi * 2.0 + t * 0.18;
        final pt = project(toCamera(_Vec3(math.cos(a) * r, -1.58, math.sin(a) * r)));
        if (i == 0) {
          path.moveTo(pt.dx, pt.dy);
        } else {
          path.lineTo(pt.dx, pt.dy);
        }
      }
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _GraphiteOrbit3dPainter oldDelegate) =>
      oldDelegate.tokens != tokens || oldDelegate.stateKey != stateKey;
}
