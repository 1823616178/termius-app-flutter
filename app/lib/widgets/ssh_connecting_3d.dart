import 'dart:math' as math;

import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';
import 'sword_array_3d.dart';

export 'sword_array_3d.dart'
    show
        SwordArray3dLoadingIndicator,
        SwordArray3dPainter,
        SwordArrayMini3dIndicator,
        SwordArraySimulation,
        SwordMesh3d,
        kSwordArrayCount,
        kSwordArrayCycleSeconds,
        kSwordArrayInitialPhase,
        kSwordArrayReducedMotionPhase;

/// Native GPU-accelerated 3D SSH/SFTP connecting stage for 剑来.
///
/// Renders 100 individual sculpted 3D flying swords (百剑归宗) streaking in from
/// all 3D directions across the full stage to lock into an interlocking 4-tier
/// 3D Sword Array with luminous Bagua rune rings, central Zhen-Yan crystal,
/// volumetric sword-qi trails, per-triangle metallic Blinn-Phong + Fresnel
/// lighting via batched [Canvas.drawVertices], and interactive cursor-driven
/// 3D camera parallax.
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
  double _phase = kSwordArrayInitialPhase;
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
        _phase = kSwordArrayReducedMotionPhase;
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

    final speed = 1.0 + _authBlend * 0.35;
    _phase += dt * speed;
    if (_phase > kSwordArrayCycleSeconds * 1000.0) {
      _phase %= kSwordArrayCycleSeconds;
    }
  }

  void _onHover(PointerEvent event, Size size) {
    if (_reduced || size.width <= 0 || size.height <= 0) return;
    final nx = ((event.localPosition.dx / size.width) * 2.0 - 1.0).clamp(-1.0, 1.0);
    final ny = ((event.localPosition.dy / size.height) * 2.0 - 1.0).clamp(-1.0, 1.0);
    _targetYaw = nx * 0.38;
    _targetPitch = ny * 0.28;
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
    if (widget.protocol != 'SSH') {
      return '正在启动本地终端环境...';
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
        final w = constraints.maxWidth.isFinite ? constraints.maxWidth : 380.0;
        final h = constraints.maxHeight.isFinite ? constraints.maxHeight : 280.0;
        final shortPane = h < 270;
        final veryCompact = h < 185 || w < 290;

        // Size the formed 100-sword array generously while letting incoming
        // swords streak in from every edge of the full pane.
        final double stageRefSize;
        final double focalYFactor;
        final double hudTopSpacer;
        if (veryCompact) {
          stageRefSize = math.min(w * 0.44, h * 0.56).clamp(64.0, 114.0);
          focalYFactor = 0.36;
          hudTopSpacer = math.max(52.0, h * 0.42);
        } else if (shortPane) {
          stageRefSize = math.min(w * 0.52, (h - 92) * 0.88).clamp(96.0, 164.0);
          focalYFactor = 0.36;
          hudTopSpacer = math.max(88.0, h * 0.46);
        } else {
          stageRefSize = math.min(w * 0.64, (h - 118) * 0.90).clamp(142.0, 276.0);
          final arrayCenterY = (h - 108.0) * 0.50;
          focalYFactor = (arrayCenterY / h).clamp(0.32, 0.44);
          hudTopSpacer = (arrayCenterY + stageRefSize * 0.44).clamp(112.0, h - 108.0);
        }

        return MouseRegion(
          onHover: (e) => _onHover(e, constraints.biggest),
          onExit: _onExit,
          child: ClipRect(
            child: Container(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: Alignment(0, (focalYFactor * 2.0) - 1.0),
                  radius: 0.95,
                  colors: [
                    Color.lerp(
                      baseSurface,
                      elevated ? c.accentSecondary : c.accentPrimary,
                      0.075,
                    )!.withValues(alpha: 0.95),
                    baseSurface.withValues(alpha: 0.97),
                  ],
                ),
              ),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // Full-stage native 3D 100-Flying-Swords Sword Array canvas
                  Positioned.fill(
                    child: RepaintBoundary(
                      child: CustomPaint(
                        painter: SwordArray3dPainter(
                          repaint: _ticker,
                          getPhase: () => _phase,
                          getAuthBlend: () => _authBlend,
                          getCamYaw: () => _camYaw,
                          getCamPitch: () => _camPitch,
                          stateKey: widget.state,
                          tokens: c,
                          focalYFactor: focalYFactor,
                          stageRefSize: stageRefSize,
                        ),
                      ),
                    ),
                  ),
                  // Connection HUD cleanly anchored below the 3D Sword Array
                  Align(
                    alignment: Alignment.topCenter,
                    child: SingleChildScrollView(
                      physics: const ClampingScrollPhysics(),
                      padding: EdgeInsets.only(
                        left: veryCompact ? 12 : 20,
                        right: veryCompact ? 12 : 20,
                        top: veryCompact ? 8 : 12,
                        bottom: veryCompact ? 8 : 14,
                      ),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 380),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(height: hudTopSpacer),
                            // Target host badge
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 11,
                                vertical: 5.5,
                              ),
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
                                    color: Colors.black54,
                                    blurRadius: 14,
                                    offset: Offset(0, 4),
                                  ),
                                ],
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5.5,
                                      vertical: 1.5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: elevated
                                          ? c.accentSecondarySoft
                                          : c.accentPrimarySoft,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      widget.protocol,
                                      style: TextStyle(
                                        color: elevated
                                            ? c.accentSecondary
                                            : c.accentPrimary,
                                        fontSize: 10,
                                        fontWeight: FontWeight.w700,
                                        fontFamily: 'JetBrains Mono',
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      widget.title.isNotEmpty
                                          ? widget.title
                                          : widget.endpoint,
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
                            if (!veryCompact &&
                                (widget.protocol == 'SSH' || widget.protocol == 'SFTP')) ...[
                              SizedBox(height: shortPane ? 7 : 10),
                              // 3-step handshake stepper
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: baseSurface.withValues(alpha: 0.72),
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: _HandshakeStepper(
                                  state: widget.state,
                                  finalStepLabel:
                                      widget.protocol == 'SFTP' ? 'SFTP' : '终端',
                                  tokens: c,
                                ),
                              ),
                            ],
                            SizedBox(height: veryCompact ? 5 : 7),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 2.5,
                              ),
                              decoration: BoxDecoration(
                                color: baseSurface.withValues(alpha: 0.68),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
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
                            ),
                          ],
                        ),
                      ),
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

/// Global centered native 3D 100-Flying-Swords Sword Array loader used across
/// app initialization, SFTP directory listings, file previews, command
/// handbook, and async loading panels.
class Orbit3dLoadingIndicator extends StatelessWidget {
  const Orbit3dLoadingIndicator({
    super.key,
    this.size = 112,
    this.label,
    this.accentPulse = true,
  });

  final double size;
  final String? label;
  final bool accentPulse;

  @override
  Widget build(BuildContext context) {
    return SwordArray3dLoadingIndicator(
      size: size,
      label: label,
      accentPulse: accentPulse,
    );
  }
}

/// Compact native 3D miniature flying-sword ring indicator for pane headers,
/// tab bars, SFTP drawer headers, and loading action buttons.
class OrbitMini3dIndicator extends StatelessWidget {
  const OrbitMini3dIndicator({
    super.key,
    this.size = 12,
    this.authenticating = false,
    this.color,
    this.coreColor,
  });

  final double size;
  final bool authenticating;
  final Color? color;
  final Color? coreColor;

  @override
  Widget build(BuildContext context) {
    return SwordArrayMini3dIndicator(
      size: size,
      authenticating: authenticating,
      color: color,
      coreColor: coreColor,
    );
  }
}
