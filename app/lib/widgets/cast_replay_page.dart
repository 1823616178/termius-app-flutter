import 'dart:async';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../l10n/strings.dart';
import '../models/orbit_models.dart';
import '../models/typography_preferences.dart';
import '../state/workbench_controller.dart';
import '../theme/flutter_material.dart';
import '../theme/orbit_fonts.dart' show typographyColor;
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';
import 'terminal_glyph_atlas.dart';
import 'terminal_viewport.dart';

/// In-app player for asciinema v2 (.cast) recordings. Playback feeds the raw
/// byte stream back through the Rust headless VT and renders binary viewport
/// snapshots with the same painter as live terminals.
class CastReplayPage extends StatefulWidget {
  const CastReplayPage({super.key, required this.controller});

  final WorkbenchController controller;

  @override
  State<CastReplayPage> createState() => _CastReplayPageState();
}

class _CastReplayPageState extends State<CastReplayPage> {
  static const List<double> _speeds = [0.5, 1, 2, 4, 8];
  static const Duration _tickInterval = Duration(milliseconds: 16);
  // Same viewport padding as TerminalCanvasPainter so cells align identically.
  static const double _padX = 8.0;
  static const double _padY = 6.0;

  String? _replayId;
  String _title = '';
  String _fileName = '';
  int _cols = 80;
  int _rows = 24;
  double _duration = 0;
  int _eventCount = 0;
  int _skippedLines = 0;
  bool _opening = false;
  bool _playing = false;
  double _speed = 1;
  double _position = 0;
  bool _scrubbing = false;
  int _appliedEvents = 0;
  int _lastGeneration = 0;
  int? _scheduledFrame;
  ViewportSnapshot? _snapshot;
  Timer? _playTimer;
  int _lastTickMicros = 0;
  bool _seekBusy = false;
  double? _pendingSeek;
  double? _nextEventAt;

  final ValueNotifier<int> _paintTick = ValueNotifier<int>(0);
  final RowPictures _rowPictures = RowPictures();
  final TerminalPaintBuffers _paintBuffers = TerminalPaintBuffers();
  TerminalGlyphLayout? _glyphLayout;
  TerminalGlyphAtlas? _atlas;
  TerminalParagraphs? _paragraphs;
  double _cellWidth = 8.4;
  double _cellHeight = 18.0;

  WorkbenchController get _ctrl => widget.controller;

  @override
  void initState() {
    super.initState();
    PaintingBinding.instance.systemFonts.addListener(_onFontsChanged);
    _configureRendering(_resolveDevicePixelRatio());
  }

  @override
  void dispose() {
    _playTimer?.cancel();
    if (_scheduledFrame case final id?) {
      WidgetsBinding.instance.cancelFrameCallbackWithId(id);
    }
    PaintingBinding.instance.systemFonts.removeListener(_onFontsChanged);
    final id = _replayId;
    if (id != null) {
      unawaited(
        _ctrl.bridge.invoke('closeCastReplay', {'replayId': id}).catchError((_) {}),
      );
    }
    _paintTick.dispose();
    _rowPictures.clear();
    _atlas?.dispose();
    _paragraphs?.dispose();
    super.dispose();
  }

  void _onFontsChanged() {
    setState(() => _glyphLayout = null);
  }

  double _resolveDevicePixelRatio([BuildContext? ctx]) {
    if (ctx != null) {
      final view = View.maybeOf(ctx);
      if (view != null && view.devicePixelRatio > 0) return view.devicePixelRatio;
    }
    final implicit = WidgetsBinding.instance.platformDispatcher.implicitView;
    final dpr = implicit?.devicePixelRatio ?? 1.0;
    return dpr > 0 ? dpr : 1.0;
  }

  TerminalAtlasFontSpec _currentAtlasSpec(double dpr) {
    final prefs = _ctrl.preferences;
    final typography = prefs.terminalTypography;
    return (
      font: typography.font,
      cjkFont: typography.cjkFont,
      size: prefs.terminalFontSize,
      height: prefs.terminalLineHeight,
      spacing: typography.letterSpacing,
      weight: typography.weight,
      boldWeight: typography.boldWeight,
      ligatures: prefs.terminalLigatures,
      devicePixelRatio: dpr,
    );
  }

  TerminalGlyphLayout _configureRendering(double dpr) {
    final spec = _currentAtlasSpec(dpr);
    final useAtlas = _ctrl.preferences.terminalGpuRendering;
    final previousLayout = _glyphLayout;
    final layout =
        previousLayout?.spec == spec ? previousLayout! : TerminalGlyphLayout(spec);
    if (identical(layout, previousLayout) && useAtlas == (_atlas != null)) {
      return layout;
    }
    _rowPictures.clear();
    _atlas?.dispose();
    _paragraphs?.dispose();
    _atlas = useAtlas ? TerminalGlyphAtlas.withLayout(layout) : null;
    _paragraphs = useAtlas ? null : TerminalParagraphs(layout);
    _glyphLayout = layout;
    _cellWidth = layout.cellWidth;
    _cellHeight = layout.cellHeight;
    return layout;
  }

  Future<void> _pickAndOpen() async {
    if (_opening) return;
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Asciinema Cast', extensions: ['cast']),
      ],
    );
    if (file == null || !mounted) return;
    await _openRecording(file.path, file.name);
  }

  Future<void> _openRecording(String path, String name) async {
    setState(() => _opening = true);
    try {
      final previousId = _replayId;
      final res = await _ctrl.bridge.invoke('openCastReplay', {'path': path});
      if (!mounted) return;
      if (previousId != null) {
        unawaited(
          _ctrl.bridge
              .invoke('closeCastReplay', {'replayId': previousId})
              .catchError((_) {}),
        );
      }
      _playTimer?.cancel();
      _playTimer = null;
      _rowPictures.clear();
      _snapshot = null;
      _lastGeneration = 0;
      _replayId = res['replayId'] as String;
      _title = (res['title'] as String?) ?? '';
      _fileName = name;
      _cols = (res['cols'] as num).toInt();
      _rows = (res['rows'] as num).toInt();
      _duration = (res['duration'] as num).toDouble();
      _eventCount = (res['eventCount'] as num).toInt();
      _skippedLines = (res['skippedLines'] as num).toInt();
      _position = (res['positionSec'] as num).toDouble();
      _appliedEvents = 0;
      _nextEventAt = (res['nextEventAt'] as num?)?.toDouble();
      _playing = false;
      _pendingSeek = null;
      setState(() {});
      _schedulePull();
    } catch (error) {
      if (mounted) {
        _ctrl.showNotice('${_ctrl.strings.t('replay.loadFailed')}: $error');
      }
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  void _schedulePull() {
    _scheduledFrame ??= WidgetsBinding.instance.scheduleFrameCallback((_) {
      _scheduledFrame = null;
      if (mounted) _pullSnapshot();
    });
  }

  void _pullSnapshot() {
    final id = _replayId;
    if (id == null) return;
    final snap = _ctrl.bridge.getViewportSnapshot(
      id,
      _lastGeneration,
      onBusy: _schedulePull,
    );
    if (snap != null) {
      _snapshot = snap;
      _lastGeneration = snap.generation;
      _paintTick.value++;
    }
  }

  void _togglePlay() {
    if (_replayId == null || _duration <= 0) return;
    if (_playing) {
      _pause();
      return;
    }
    if (_position >= _duration) {
      // Replay finished: restart from the beginning.
      _position = 0;
      unawaited(_applySeek(0));
    }
    setState(() => _playing = true);
    _lastTickMicros = DateTime.now().microsecondsSinceEpoch;
    _playTimer = Timer.periodic(_tickInterval, _onTick);
  }

  void _pause() {
    _playTimer?.cancel();
    _playTimer = null;
    if (_playing && mounted) setState(() => _playing = false);
  }

  void _onTick(Timer timer) {
    if (!mounted || !_playing || _scrubbing) return;
    final now = DateTime.now().microsecondsSinceEpoch;
    final dt = (now - _lastTickMicros) / 1e6;
    _lastTickMicros = now;
    final next = _position + dt * _speed;
    if (next >= _duration) {
      _position = _duration;
      _pause();
      unawaited(_applySeek(_duration));
      _ctrl.showNotice(_ctrl.strings.t('replay.finished'));
      return;
    }
    _position = next;
    // Only cross the FFI boundary when the playhead passes another event.
    final boundary = _nextEventAt;
    if (boundary != null && next >= boundary) {
      unawaited(_applySeek(next));
    }
    setState(() {});
  }

  Future<void> _applySeek(double target) async {
    final id = _replayId;
    if (id == null) return;
    if (_seekBusy) {
      _pendingSeek = target;
      return;
    }
    _seekBusy = true;
    try {
      final res = await _ctrl.bridge.invoke('seekCastReplay', {
        'replayId': id,
        'positionSec': target,
      });
      if (!mounted || _replayId != id) return;
      _appliedEvents = (res['appliedEvents'] as num).toInt();
      _position = (res['positionSec'] as num).toDouble();
      _nextEventAt = (res['nextEventAt'] as num?)?.toDouble();
      _schedulePull();
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) {
        _pause();
        _ctrl.showNotice('${_ctrl.strings.t('replay.seekFailed')}: $error');
      }
    } finally {
      _seekBusy = false;
      final pending = _pendingSeek;
      _pendingSeek = null;
      if (pending != null && mounted && _replayId == id) {
        unawaited(_applySeek(pending));
      }
    }
  }

  void _restart() {
    if (_replayId == null) return;
    _position = 0;
    unawaited(_applySeek(0));
    if (!_playing) _togglePlay();
  }

  void _closeReplay() {
    final id = _replayId;
    _pause();
    _replayId = null;
    _snapshot = null;
    _lastGeneration = 0;
    _rowPictures.clear();
    _paintTick.value++;
    setState(() {});
    if (id != null) {
      unawaited(
        _ctrl.bridge.invoke('closeCastReplay', {'replayId': id}).catchError((_) {}),
      );
    }
  }

  String _formatClock(double seconds) {
    final total = seconds.clamp(0, double.maxFinite).floor();
    final m = total ~/ 60;
    final s = total % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final s = _ctrl.strings;
    final typography = _ctrl.preferences.terminalTypography;
    final background = typography.colorsEnabled
        ? typographyColor(
            typography.colors['background'] ??
                TerminalTypography.defaultColors['background']!,
          )
        : c.terminalBg;
    final layout = _configureRendering(_resolveDevicePixelRatio(context));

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
                child: _replayId == null
                    ? _buildEmpty(c, s)
                    : _buildPlayer(c, s, layout, background, compact),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildEmpty(dynamic c, dynamic s) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(LucideIcons.film, size: 42, color: c.textMuted),
          const SizedBox(height: 14),
          Text(
            s.t('replay.title'),
            style: TextStyle(
              color: c.textPrimary,
              fontSize: 16,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            s.t('replay.subtitle'),
            textAlign: TextAlign.center,
            style: TextStyle(color: c.textSecondary, fontSize: 12.5),
          ),
          const SizedBox(height: 18),
          ElevatedButton.icon(
            onPressed: _opening ? null : () => unawaited(_pickAndOpen()),
            icon: _opening
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(LucideIcons.folderOpen, size: 16),
            label: Text(s.t('replay.openFile')),
          ),
          const SizedBox(height: 12),
          Text(
            s.t('replay.emptyHint'),
            textAlign: TextAlign.center,
            style: TextStyle(color: c.textMuted, fontSize: 11.5),
          ),
        ],
      ),
    );
  }

  Widget _buildPlayer(
    dynamic c,
    dynamic s,
    TerminalGlyphLayout layout,
    Color background,
    bool compact,
  ) {
    final gridWidth = _padX * 2 + _cols * _cellWidth;
    final gridHeight = _padY * 2 + _rows * _cellHeight;
    final displayTitle = _title.isNotEmpty ? _title : _fileName;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(LucideIcons.film, size: 16, color: c.accentPrimary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: c.textPrimary,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Text(
              '${s.t('replay.sizeLabel')} $_cols×$_rows · '
              '${s.t('replay.events')} $_eventCount'
              '${_skippedLines > 0 ? ' · ${s.t('replay.skipped')} $_skippedLines' : ''}',
              style: TextStyle(color: c.textMuted, fontSize: 11),
            ),
            const SizedBox(width: 8),
            IconButton(
              tooltip: s.t('replay.openAnother'),
              onPressed: _opening ? null : () => unawaited(_pickAndOpen()),
              icon: Icon(LucideIcons.folderOpen, size: 16, color: c.textSecondary),
            ),
            IconButton(
              tooltip: s.t('replay.close'),
              onPressed: _closeReplay,
              icon: Icon(LucideIcons.x, size: 16, color: c.textSecondary),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: ColoredBox(
              color: background,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final scale = math.min(
                    1.0,
                    math.min(
                      constraints.maxWidth / gridWidth,
                      constraints.maxHeight / gridHeight,
                    ),
                  );
                  return Center(
                    child: FittedBox(
                      fit: BoxFit.contain,
                      child: SizedBox(
                        width: gridWidth,
                        height: gridHeight,
                        child: RepaintBoundary(
                          child: CustomPaint(
                            willChange: true,
                            painter: TerminalCanvasPainter(
                              repaint: _paintTick,
                              getSnapshot: () => _snapshot,
                              layout: layout,
                              atlas: _atlas,
                              paragraphs: _paragraphs,
                              batches: _paintBuffers,
                              cellWidth: _cellWidth,
                              cellHeight: _cellHeight,
                              rowPictures: _rowPictures,
                              defaultBg: background,
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        _buildControls(c, s, compact),
      ],
    );
  }

  Widget _buildControls(dynamic c, dynamic s, bool compact) {
    final max = _duration > 0 ? _duration : 1.0;
    final sliderValue = _position.clamp(0.0, max);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: c.surface1,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        children: [
          Row(
            children: [
              IconButton(
                tooltip: _playing ? s.t('replay.pause') : s.t('replay.play'),
                onPressed: _togglePlay,
                icon: Icon(
                  _playing ? LucideIcons.pause : LucideIcons.play,
                  size: 18,
                  color: c.accentPrimary,
                ),
              ),
              IconButton(
                tooltip: s.t('replay.restart'),
                onPressed: _restart,
                icon: Icon(LucideIcons.rotateCcw, size: 15, color: c.textSecondary),
              ),
              const SizedBox(width: 4),
              Text(
                _formatClock(_position),
                style: TextStyle(
                  color: c.textPrimary,
                  fontSize: 12,
                  fontFamily: 'JetBrains Mono',
                ),
              ),
              Expanded(
                child: Slider(
                  value: sliderValue,
                  max: max,
                  onChangeStart: (_) {
                    _scrubbing = true;
                  },
                  onChanged: (v) {
                    setState(() => _position = v);
                  },
                  onChangeEnd: (v) {
                    _scrubbing = false;
                    unawaited(_applySeek(v));
                  },
                ),
              ),
              Text(
                _formatClock(_duration),
                style: TextStyle(
                  color: c.textMuted,
                  fontSize: 12,
                  fontFamily: 'JetBrains Mono',
                ),
              ),
            ],
          ),
          Row(
            children: [
              Text(
                s.t('replay.speed'),
                style: TextStyle(color: c.textMuted, fontSize: 11.5),
              ),
              const SizedBox(width: 8),
              for (final speed in _speeds) ...[
                _SpeedChip(
                  label: '${speed}x',
                  active: _speed == speed,
                  onTap: () => setState(() => _speed = speed),
                ),
                const SizedBox(width: 6),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _SpeedChip extends StatelessWidget {
  const _SpeedChip({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return OrbitPressable(
      onTap: onTap,
      builder: (context, hovered, _) => AnimatedContainer(
        duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
        curve: OrbitMotion.out,
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
        decoration: BoxDecoration(
          color: active
              ? c.accentPrimary.withValues(alpha: 0.16)
              : hovered
                  ? c.surface2
                  : Colors.transparent,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: active ? c.accentPrimary : c.borderSubtle,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? c.accentPrimary : c.textSecondary,
            fontSize: 11,
            fontWeight: active ? FontWeight.w600 : FontWeight.w500,
            fontFamily: 'JetBrains Mono',
          ),
        ),
      ),
    );
  }
}
