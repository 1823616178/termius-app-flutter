import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show Float32List, Int32List, Uint16List;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../theme/flutter_material.dart';
import '../models/clipboard_entry.dart';
import '../models/orbit_models.dart';
import '../models/typography_preferences.dart';
import '../state/workbench_controller.dart';
import '../theme/orbit_fonts.dart' show typographyColor;
import '../theme/orbit_theme.dart';
import '../utils/platform_file_io.dart';
import '../utils/terminal_link_detector.dart';
import '../utils/terminal_mouse.dart';
import 'dialogs.dart';
import 'orbit_ui.dart';
import 'terminal_block_glyphs.dart';
import 'terminal_glyph_atlas.dart';

/// High-FPS custom-painted terminal viewport backed by Rust `orbit-vt` headless
/// binary snapshots. Uses strict cell-grid positioning (1-cell ASCII, 2-cell CJK)
/// and integrates Windows/macOS/Linux IME composition via [TextInputClient].
class TerminalViewport extends StatefulWidget {
  const TerminalViewport({
    super.key,
    required this.controller,
    required this.pane,
    required this.focused,
    required this.onRequestFocus,
    this.resizeActive = true,
    this.onSecondaryTapDown,
    this.virtualCtrl = false,
    this.virtualAlt = false,
    this.touchSelectMode = false,
    this.localSelectMode = false,
    this.forwardTmuxClicks = false,
    this.onConsumeVirtualModifiers,
  });

  final WorkbenchController controller;
  final TerminalPaneState pane;
  final bool focused;
  final bool resizeActive;
  final VoidCallback onRequestFocus;
  final GestureTapDownCallback? onSecondaryTapDown;
  final bool virtualCtrl;
  final bool virtualAlt;
  final bool touchSelectMode;
  final bool localSelectMode;
  final bool forwardTmuxClicks;
  final VoidCallback? onConsumeVirtualModifiers;

  @override
  State<TerminalViewport> createState() => TerminalViewportState();
}

class TerminalViewportState extends State<TerminalViewport> with TextInputClient {
  static const String _imeSentinel = '\u200B';
  static const TextEditingValue _desktopIdleImeValue = TextEditingValue(
    text: '',
    selection: TextSelection.collapsed(offset: 0),
  );
  static const TextEditingValue _mobileIdleImeValue = TextEditingValue(
    text: _imeSentinel,
    selection: TextSelection.collapsed(offset: 1),
  );
  static const Duration _desktopImeResetDelay = Duration(milliseconds: 2000);
  static const int _desktopImeResetThreshold = 256;

  final FocusNode _focusNode = FocusNode();
  TextInputConnection? _imeConnection;
  String _composingText = '';
  String _desktopImeBuffer = '';
  bool _imeComposing = false;
  Timer? _desktopImeResetTimer;
  bool _keyboardDismissed = false;

  ViewportSnapshot? _snapshot;
  int _lastGeneration = 0;
  String? _snapshotSessionId;
  int? _scheduledFrame;
  (int, int)? _pendingResize;
  Size? _lastLayoutSize;
  final _overlayTick = ValueNotifier<int>(0);
  final _rowPictures = RowPictures();
  final ValueNotifier<int> _paintTick = ValueNotifier<int>(0);
  final ValueNotifier<int> _scrollbackOffset = ValueNotifier<int>(0);

  // Cached IME geometry to avoid redundant PlatformChannel round-trips on unchanged frames.
  Size? _lastImeSize;
  Matrix4? _lastImeTransform;
  Rect? _lastImeCaretRect;
  int _lastImeSyncMicros = 0;
  int _lastUserInputMicros = 0;

  double _cellWidth = 8.4;
  double _cellHeight = 18.0;
  Timer? _resizeDebounce;

  // Drag selection coordinates in viewport space (desktop mouse & mobile touch-select).
  int? _selStartRow;
  int? _selStartCol;
  int? _selLastRow;
  int? _selLastCol;
  Offset? _pointerDownLocalPos;
  Offset? _lastDragLocalPos;
  bool _draggingSelection = false;
  bool _dragAnchorSent = false;
  bool _dragExtendingMultiClick = false;
  bool _dragSelectionUpdated = false;
  bool _draggingTouchSelection = false;
  Timer? _edgeAutoScrollTimer;
  int _edgeAutoScrollDir = 0;
  int _edgeAutoScrollLines = 1;
  bool _hasLocalSelection = false;
  bool _localSelectionCopied = false;
  bool _sawSelectionInSnapshot = false;
  int _selectionVersion = 0;
  bool _suppressCtrlCRepeat = false;
  bool _pendingClearSelection = false;
  int _clearSelectionSeq = 0;
  String? _lastAutoCopiedWordText;
  int _lastAutoCopiedWordMicros = 0;
  int? _absorbedSelectionPointer;
  int? _localBypassPointer;
  (int, int)? _pointerDownCell;
  final Map<int, int> _reportedMouseButtons = {};
  final Map<int, (int, int)> _reportedMouseCells = {};
  bool _reportedMouseGesture = false;
  bool _shiftModifierPressed = false;
  PointerDeviceKind? _lastPointerDownKind;
  (int, int)? _lastPointerHoverCell;
  static const double _wheelStepPx = 20.0;
  double _wheelAccumY = 0.0;
  double _wheelAccumX = 0.0;
  int _lastWheelMicros = 0;
  double _panZoomAccumY = 0.0;
  double _panZoomAccumX = 0.0;

  // Multi-click (double-click word / triple-click line) tracking without delaying single clicks.
  static const int _multiClickWindowMicros = 380000;
  int _clickCount = 0;
  int _lastClickMicros = 0;
  (int, int)? _lastClickCell;
  bool _multiClickSelectionPending = false;
  int _multiClickDragKind = 0; // 0: none, 2: word, 3: line
  bool _pendingLinkClick = false;

  // Link sniffing & hover preview state.
  TerminalLinkMatch? _hoveredLink;
  int _hoveredLinkGen = -1;
  (int, int)? _hoveredCell;
  int _linkResolveSeq = 0;
  bool _linkModifierPressed = false;
  List<TerminalLinkMatch> _visibleLinks = const [];
  Timer? _visibleLinksTimer;
  late bool _sniffLinks;

  // Touch vertical scrollback accumulator (mobile touch).
  bool _touchScrolling = false;
  double _touchScrollAccum = 0.0;

  TerminalGlyphLayout? _glyphLayout;
  TerminalGlyphAtlas? _atlas;
  TerminalParagraphs? _paragraphs;
  final TerminalPaintBuffers _paintBuffers = TerminalPaintBuffers();

  double _resolveDevicePixelRatio([BuildContext? ctx]) {
    if (ctx != null) {
      final view = View.maybeOf(ctx);
      if (view != null && view.devicePixelRatio > 0) {
        return view.devicePixelRatio;
      }
    }
    final implicit = WidgetsBinding.instance.platformDispatcher.implicitView;
    final dpr = implicit?.devicePixelRatio ?? 1.0;
    return dpr > 0 ? dpr : 1.0;
  }

  TerminalAtlasFontSpec _currentAtlasSpec(double dpr) {
    final prefs = widget.controller.preferences;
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

  @override
  void initState() {
    super.initState();
    _sniffLinks = widget.controller.preferences.terminalLinkSniffing;
    PaintingBinding.instance.systemFonts.addListener(_onFontsChanged);
    _configureRendering(_resolveDevicePixelRatio());
    widget.pane.frameTick.addListener(_onFrameTick);
    _focusNode.addListener(_onFocusChanged);
    HardwareKeyboard.instance.addHandler(_onHardwareModifierKey);
    _pullSnapshot();
    if (widget.focused) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.focused && !_focusNode.hasFocus && !_keyboardDismissed) {
          _focusNode.requestFocus();
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant TerminalViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    final paneChanged = oldWidget.pane != widget.pane;
    if (paneChanged) {
      oldWidget.pane.frameTick.removeListener(_onFrameTick);
      widget.pane.frameTick.addListener(_onFrameTick);
      _lastGeneration = 0;
      _keyboardDismissed = false;
      _desktopImeResetTimer?.cancel();
      _desktopImeResetTimer = null;
      _imeComposing = false;
      _desktopImeBuffer = '';
      if (_composingText.isNotEmpty) {
        _composingText = '';
      }
      if (_imeConnection?.attached == true) {
        _imeConnection!.setEditingState(_idleImeValue);
      }
      _clearHoverLinkState();
      _lastPointerHoverCell = null;
      _visibleLinks = const [];
      _clickCount = 0;
      _multiClickSelectionPending = false;
      _multiClickDragKind = 0;
      _pendingLinkClick = false;
      _stopEdgeAutoScroll();
      _draggingSelection = false;
      _dragAnchorSent = false;
      _dragExtendingMultiClick = false;
      _dragSelectionUpdated = false;
      _draggingTouchSelection = false;
      _selStartRow = null;
      _selStartCol = null;
      _selLastRow = null;
      _selLastCol = null;
      _pointerDownCell = null;
      _pointerDownLocalPos = null;
      _lastDragLocalPos = null;
      _reportedMouseButtons.clear();
      _reportedMouseCells.clear();
      _reportedMouseGesture = false;
      _hasLocalSelection = false;
      _localSelectionCopied = false;
      _sawSelectionInSnapshot = false;
      _selectionVersion++;
      _suppressCtrlCRepeat = false;
      _pendingClearSelection = false;
      _clearSelectionSeq++;
      _lastAutoCopiedWordText = null;
      _absorbedSelectionPointer = null;
      _localBypassPointer = null;
      _lastPointerDownKind = null;
      _wheelAccumY = 0.0;
      _wheelAccumX = 0.0;
      _lastWheelMicros = 0;
      _panZoomAccumY = 0.0;
      _panZoomAccumX = 0.0;
      _resizeDebounce?.cancel();
      _pendingResize = null;
      _pullSnapshot();
      if (widget.resizeActive && _lastLayoutSize != null) {
        _scheduleResize(_lastLayoutSize!);
      }
    }
    if (oldWidget.resizeActive && !widget.resizeActive) {
      _resizeDebounce?.cancel();
      _pendingResize = null;
    } else if (!oldWidget.resizeActive && widget.resizeActive && _lastLayoutSize != null) {
      _scheduleResize(_lastLayoutSize!);
    }
    final sniffLinks = widget.controller.preferences.terminalLinkSniffing;
    if (sniffLinks && !_sniffLinks && isMobilePlatform) _scheduleVisibleLinksScan();
    _sniffLinks = sniffLinks;
    if (!sniffLinks && (_hoveredLink != null || _visibleLinks.isNotEmpty)) {
      _clearHoverLinkState();
      _visibleLinks = const [];
      _overlayTick.value++;
    }
    if (oldWidget.localSelectMode != widget.localSelectMode) {
      if (!widget.localSelectMode &&
          (_snapshot?.mouseReport ?? false) &&
          !_shiftModifierPressed &&
          _hoveredLink != null) {
        _clearHoverLinkState();
      } else if (widget.localSelectMode && _lastPointerHoverCell != null) {
        _refreshHoverLink(_lastPointerHoverCell!.$1, _lastPointerHoverCell!.$2);
      }
    }
    final focusBecameTrue = !oldWidget.focused && widget.focused;
    if ((focusBecameTrue || (paneChanged && widget.focused)) &&
        !_focusNode.hasFocus &&
        !_keyboardDismissed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.focused && !_focusNode.hasFocus && !_keyboardDismissed) {
          _focusNode.requestFocus();
        }
      });
    }
  }

  @override
  void dispose() {
    PaintingBinding.instance.systemFonts.removeListener(_onFontsChanged);
    _resizeDebounce?.cancel();
    _visibleLinksTimer?.cancel();
    _desktopImeResetTimer?.cancel();
    _stopEdgeAutoScroll();
    if (_scheduledFrame case final id?) WidgetsBinding.instance.cancelFrameCallbackWithId(id);
    HardwareKeyboard.instance.removeHandler(_onHardwareModifierKey);
    widget.pane.frameTick.removeListener(_onFrameTick);
    widget.controller.setTerminalFocus(_focusNode, false);
    _focusNode.removeListener(_onFocusChanged);
    _closeIme();
    _focusNode.dispose();
    _paintTick.dispose();
    _overlayTick.dispose();
    _scrollbackOffset.dispose();
    _rowPictures.clear();
    _atlas?.dispose();
    _paragraphs?.dispose();
    super.dispose();
  }

  void _onFontsChanged() {
    setState(() => _glyphLayout = null);
  }

  TerminalGlyphLayout _configureRendering(double dpr) {
    final spec = _currentAtlasSpec(dpr);
    final useAtlas = widget.controller.preferences.terminalGpuRendering;
    final previousLayout = _glyphLayout;
    final layout = previousLayout?.spec == spec ? previousLayout! : TerminalGlyphLayout(spec);
    if (identical(layout, previousLayout) && useAtlas == (_atlas != null)) return layout;

    _rowPictures.clear();
    _atlas?.dispose();
    _paragraphs?.dispose();
    _atlas = useAtlas ? TerminalGlyphAtlas.withLayout(layout) : null;
    _paragraphs = useAtlas ? null : TerminalParagraphs(layout);
    _glyphLayout = layout;
    _cellWidth = layout.cellWidth;
    _cellHeight = layout.cellHeight;
    if (!identical(previousLayout, layout)) _lastImeCaretRect = null;
    return layout;
  }

  void _onFrameTick() {
    _scheduledFrame ??= WidgetsBinding.instance.scheduleFrameCallback((_) {
      _scheduledFrame = null;
      if (mounted && widget.controller.windowVisible) _pullSnapshot();
    });
  }

  void _pullSnapshot() {
    if (_snapshotSessionId != widget.pane.sessionId) {
      _rowPictures.clear();
      _visibleLinksTimer?.cancel();
      _visibleLinks = const [];
      _clearHoverLinkState();
      _lastPointerHoverCell = null;
      _snapshotSessionId = widget.pane.sessionId;
      _paintTick.value++;
      _overlayTick.value++;
      _lastGeneration = 0;
      _snapshot = null;
      _scrollbackOffset.value = 0;
      _hasLocalSelection = false;
      _localSelectionCopied = false;
      _sawSelectionInSnapshot = false;
      _selectionVersion++;
      _pendingClearSelection = false;
      _clearSelectionSeq++;
      _absorbedSelectionPointer = null;
      _localBypassPointer = null;
    }
    final previousGeneration = _lastGeneration;
    final prevCursorRow = _snapshot?.cursorRow;
    final prevCursorCol = _snapshot?.cursorCol;
    final prevCols = _snapshot?.cols;
    final prevRows = _snapshot?.rows;
    final prevMouseReport = _snapshot?.mouseReport ?? false;
    final wasAltScreen = _snapshot?.altScreen ?? false;
    final prevHasSelection = _snapshot?.hasSelection ?? false;
    final snap = widget.controller.bridge.getViewportSnapshot(
      widget.pane.sessionId,
      _lastGeneration,
      onBusy: () {
        if (widget.controller.windowVisible) _onFrameTick();
      },
    );
    if (snap != null) {
      _snapshot = snap;
      if (wasAltScreen && !snap.altScreen) widget.pane.tmuxDestination = null;
      _lastGeneration = snap.generation;
      _syncMouseReportNotifier(snap.mouseReport);
      if (snap.hasSelection) {
        _sawSelectionInSnapshot = true;
      } else {
        _pendingClearSelection = false;
        final clearedExternally = prevHasSelection ||
            _sawSelectionInSnapshot ||
            wasAltScreen != snap.altScreen ||
            (prevCols != null && (prevCols != snap.cols || prevRows != snap.rows));
        if (clearedExternally) {
          _hasLocalSelection = false;
          _localSelectionCopied = false;
          _sawSelectionInSnapshot = false;
        }
      }
      _scrollbackOffset.value = snap.displayOffset;
      _syncImeCaretRect();
      if (!mounted) return;
      final rowsChanged = snap.damageBase == 0 ||
          snap.damageBase != previousGeneration ||
          snap.firstChangedRow != snap.endChangedRow;
      final mouseReportChanged = prevMouseReport != snap.mouseReport;
      if (mouseReportChanged && snap.mouseReport && !_bypassRemoteMouse && _hoveredLink != null) {
        _clearHoverLinkState();
      } else if (_hoveredCell != null && _hoveredLink != null &&
          (rowsChanged || mouseReportChanged || hasExplicitHyperlinkAt(snap, _hoveredCell!.$1, _hoveredCell!.$2))) {
        _refreshHoverLink(_hoveredCell!.$1, _hoveredCell!.$2);
      } else if (mouseReportChanged && !snap.mouseReport && _lastPointerHoverCell != null) {
        _refreshHoverLink(_lastPointerHoverCell!.$1, _lastPointerHoverCell!.$2);
      }
      if (rowsChanged && isMobilePlatform && widget.controller.preferences.terminalLinkSniffing) {
        _scheduleVisibleLinksScan();
      }
      _overlayTick.value++;
      if (rowsChanged) {
        _paintTick.value++;
      } else {
        _rowPictures.advanceCursor(previousGeneration, snap.generation);
      }
      if (mouseReportChanged ||
          (_composingText.isNotEmpty &&
              (prevCursorRow != snap.cursorRow || prevCursorCol != snap.cursorCol))) {
        setState(() {});
      }
    }
  }

  void _onFocusChanged() {
    widget.controller.setTerminalFocus(_focusNode, _focusNode.hasFocus);
    if (_focusNode.hasFocus) {
      _openIme();
    } else {
      _suppressCtrlCRepeat = false;
      _closeIme();
    }
    if (mounted) setState(() {});
  }

  bool get _useSentinelIme => isMobilePlatform;

  TextEditingValue get _idleImeValue =>
      _useSentinelIme ? _mobileIdleImeValue : _desktopIdleImeValue;

  bool get _isSoftKeyboardVisible {
    if (!mounted) return false;
    final view = View.maybeOf(context);
    final viewBottom = view != null && view.devicePixelRatio > 0
        ? view.viewInsets.bottom / view.devicePixelRatio
        : 0.0;
    final mediaBottom = MediaQuery.maybeViewInsetsOf(context)?.bottom ?? 0.0;
    return (viewBottom > mediaBottom ? viewBottom : mediaBottom) > 100;
  }

  bool get isKeyboardVisible => _isSoftKeyboardVisible;

  bool get isAppCursorMode => _snapshot?.appCursor ?? false;

  void focusTerminal() {
    _keyboardDismissed = false;
    widget.onRequestFocus();
    if (!_focusNode.hasFocus) {
      _focusNode.requestFocus();
    } else {
      _openIme();
    }
  }

  void showKeyboard() {
    _keyboardDismissed = false;
    widget.onRequestFocus();
    if (!_focusNode.hasFocus) {
      _focusNode.requestFocus();
    }
    _openIme(forceShow: true);
  }

  void hideKeyboard() {
    _keyboardDismissed = true;
    _closeIme(hidePlatformKeyboard: true);
    if (_focusNode.hasFocus) {
      _focusNode.unfocus();
    }
  }

  void toggleKeyboard() {
    if (_isSoftKeyboardVisible) {
      hideKeyboard();
    } else {
      showKeyboard();
    }
  }

  void sendDirectInput(String raw) {
    if (widget.pane.state != 'running' || raw.isEmpty) return;
    _lastUserInputMicros = DateTime.now().microsecondsSinceEpoch;
    if (_imeComposing || _composingText.isNotEmpty) {
      _desktopImeResetTimer?.cancel();
      _desktopImeResetTimer = null;
      _imeComposing = false;
      _desktopImeBuffer = '';
      if (_composingText.isNotEmpty) {
        setState(() => _composingText = '');
      }
      if (_imeConnection?.attached == true) {
        _imeConnection!.setEditingState(_idleImeValue);
      }
    }
    unawaited(_sendInputClearingSelection(widget.pane.sessionId, raw));
  }

  void _openIme({bool forceShow = false}) {
    if (!mounted) return;
    if (_imeConnection != null && _imeConnection!.attached) {
      if (forceShow) {
        if (isMobilePlatform && !_isSoftKeyboardVisible) {
          // On Android/HyperOS, the system may hide the soft keyboard without
          // detaching Dart's TextInputConnection. Re-attaching ensures
          // InputMethodManager restarts and shows the IME reliably.
          _imeConnection!.close();
          _imeConnection = null;
        } else {
          // On desktop, avoid calling setEditingState on an already-attached
          // connection: doing so during or around Windows IME composition can
          // clear TextInputModel::composing_ and cause preedit duplication.
          if (_useSentinelIme) {
            _imeConnection!.setEditingState(currentTextEditingValue ?? _idleImeValue);
          }
          _syncImeCaretRect();
          _imeConnection!.show();
          return;
        }
      } else {
        return;
      }
    }
    final viewId = View.maybeOf(context)?.viewId;
    if (viewId == null) return;
    _desktopImeResetTimer?.cancel();
    _desktopImeResetTimer = null;
    _imeComposing = false;
    _desktopImeBuffer = '';
    if (_composingText.isNotEmpty) {
      _composingText = '';
    }
    _imeConnection = TextInput.attach(
      this,
      TextInputConfiguration(
        viewId: viewId,
        inputType: isMobilePlatform ? TextInputType.visiblePassword : TextInputType.text,
        inputAction: TextInputAction.newline,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
      ),
    );
    _lastImeSize = null;
    _lastImeTransform = null;
    _lastImeCaretRect = null;
    _imeConnection!.setEditingState(_idleImeValue);
    _syncImeCaretRect(forceTransform: true);
    _imeConnection!.show();
  }

  void _closeIme({bool hidePlatformKeyboard = false}) {
    _desktopImeResetTimer?.cancel();
    _desktopImeResetTimer = null;
    final conn = _imeConnection;
    _imeConnection = null;
    _lastImeSize = null;
    _lastImeTransform = null;
    _lastImeCaretRect = null;
    if (conn != null && conn.attached) {
      conn.close();
    }
    if (hidePlatformKeyboard) {
      unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide').catchError((_) {}));
    }
    _imeComposing = false;
    _desktopImeBuffer = '';
    if (_composingText.isNotEmpty) {
      _composingText = '';
    }
  }

  void _syncImeCaretRect({bool forceTransform = false}) {
    final conn = _imeConnection;
    final snap = _snapshot;
    if (conn == null || !conn.attached || snap == null || !mounted) return;
    if (!forceTransform && !snap.cursorVisible && _composingText.isEmpty && _lastImeCaretRect != null) {
      return;
    }
    final caretX = (snap.cursorCol.clamp(0, snap.cols) * _cellWidth) + 8.0;
    final caretY = (snap.cursorRow.clamp(0, snap.rows) * _cellHeight) + 6.0;
    final caretRect = Rect.fromLTWH(caretX, caretY, _cellWidth, _cellHeight);
    if (!forceTransform && caretRect == _lastImeCaretRect) {
      return;
    }
    // While remote output floods the screen and the user is neither composing nor typing,
    // throttle Win32/Android IME caret IPC to ~15Hz instead of 120Hz.
    final nowMicros = DateTime.now().microsecondsSinceEpoch;
    final activelyTyping =
        _imeComposing || _composingText.isNotEmpty || (nowMicros - _lastUserInputMicros) < 250000;
    if (!forceTransform && !activelyTyping && _lastImeCaretRect != null && (nowMicros - _lastImeSyncMicros) < 66000) {
      return;
    }
    final renderBox = context.findRenderObject() as RenderBox?;
    if (renderBox == null || !renderBox.hasSize) return;
    final size = renderBox.size;
    if (forceTransform || size != _lastImeSize || _lastImeTransform == null) {
      final transform = renderBox.getTransformTo(null);
      if (forceTransform || size != _lastImeSize || transform != _lastImeTransform) {
        conn.setEditableSizeAndTransform(size, transform);
        _lastImeSize = size;
        _lastImeTransform = transform;
      }
    }
    if (caretRect != _lastImeCaretRect) {
      conn.setComposingRect(caretRect);
      conn.setCaretRect(caretRect);
      _lastImeCaretRect = caretRect;
      _lastImeSyncMicros = nowMicros;
    }
  }

  String _applyVirtualModifiers(String input) {
    final ctrl = widget.virtualCtrl;
    final alt = widget.virtualAlt;
    if (!ctrl && !alt) return input;

    widget.onConsumeVirtualModifiers?.call();

    if (ctrl && input.length == 1) {
      if (input == ' ') return alt ? '\x1b\x00' : '\x00';
      final unit = input.toUpperCase().codeUnitAt(0);
      if (unit >= 65 && unit <= 90) {
        final ctrlByte = String.fromCharCode(unit - 64);
        return alt ? '\x1b$ctrlByte' : ctrlByte;
      }
      if (input == '[') return '\x1b';
      if (input == '\\') return '\x1c';
      if (input == ']') return '\x1d';
      if (input == '^' || input == '6') return '\x1e';
      if (input == '_' || input == '-') return '\x1f';
    }
    return alt ? '\x1b$input' : input;
  }

  // ---- TextInputClient implementation (IME for Chinese / CJK / mobile keyboards) ----

  String _consumeDesktopCommittedText(String currentCommitted) {
    final prev = _desktopImeBuffer;
    if (currentCommitted.isEmpty) {
      _desktopImeBuffer = '';
      return '';
    }
    if (currentCommitted == prev) {
      return '';
    }
    if (currentCommitted.startsWith(prev)) {
      final delta = currentCommitted.substring(prev.length);
      _desktopImeBuffer = currentCommitted;
      return delta;
    }
    if (prev.startsWith(currentCommitted)) {
      _desktopImeBuffer = currentCommitted;
      return '';
    }
    var common = 0;
    final minLen = prev.length < currentCommitted.length ? prev.length : currentCommitted.length;
    while (common < minLen && prev.codeUnitAt(common) == currentCommitted.codeUnitAt(common)) {
      common++;
    }
    final delta = currentCommitted.substring(common);
    _desktopImeBuffer = currentCommitted;
    return delta;
  }

  void _sendDesktopCommittedText(String committed) {
    if (committed.isEmpty) return;
    _lastUserInputMicros = DateTime.now().microsecondsSinceEpoch;
    if (widget.pane.state == 'running') {
      final normalized = committed.replaceAll('\r\n', '\r').replaceAll('\n', '\r');
      final payload = _applyVirtualModifiers(normalized);
      unawaited(
        _sendInputClearingSelection(widget.pane.sessionId, payload),
      );
    }
  }

  void _scheduleDesktopImeResetIfNeeded() {
    if (_useSentinelIme || _imeComposing || _composingText.isNotEmpty) return;
    if (_desktopImeBuffer.length < _desktopImeResetThreshold) return;
    _desktopImeResetTimer?.cancel();
    _desktopImeResetTimer = Timer(_desktopImeResetDelay, () {
      _desktopImeResetTimer = null;
      if (!mounted ||
          _useSentinelIme ||
          _imeComposing ||
          _composingText.isNotEmpty ||
          _desktopImeBuffer.isEmpty ||
          _imeConnection?.attached != true) {
        return;
      }
      _desktopImeBuffer = '';
      _imeConnection!.setEditingState(_desktopIdleImeValue);
    });
  }

  @override
  TextEditingValue? get currentTextEditingValue {
    if (_useSentinelIme) {
      if (_composingText.isEmpty) return _mobileIdleImeValue;
      final text = '$_imeSentinel$_composingText';
      return TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
        composing: TextRange(start: _imeSentinel.length, end: text.length),
      );
    }
    final text = '$_desktopImeBuffer$_composingText';
    final composing = _imeComposing
        ? TextRange(start: _desktopImeBuffer.length, end: text.length)
        : TextRange.empty;
    return TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
      composing: composing,
    );
  }

  @override
  AutofillScope? get currentAutofillScope => null;

  @override
  void updateEditingValue(TextEditingValue value) {
    final raw = value.text;

    if (_useSentinelIme) {
      if (value.composing.isValid && !value.composing.isCollapsed) {
        _imeComposing = true;
        final preview = raw.replaceAll(_imeSentinel, '');
        if (preview.isNotEmpty && _composingText != preview && (_snapshot?.displayOffset ?? 0) > 0) {
          unawaited(widget.controller.scrollTerminalToBottom(widget.pane.sessionId));
        }
        if (_composingText != preview) {
          setState(() => _composingText = preview);
        }
        return;
      }
      if (value.composing.isValid && value.composing.isCollapsed && raw == _imeSentinel) {
        _imeComposing = true;
        if (_composingText.isNotEmpty) {
          setState(() => _composingText = '');
        }
        return;
      }

      final hadComposing = _composingText.isNotEmpty || _imeComposing;
      _imeComposing = false;
      if (_composingText.isNotEmpty) {
        setState(() => _composingText = '');
      }

      if (raw.isEmpty) {
        // Mobile soft keyboard Backspace deleted the sentinel character.
        if (!hadComposing) {
          final seq = widget.virtualAlt ? '\x1b\x7f' : '\x7f';
          if (widget.virtualCtrl || widget.virtualAlt) {
            widget.onConsumeVirtualModifiers?.call();
          }
          sendDirectInput(seq);
        }
        if (_imeConnection?.attached == true) {
          _imeConnection!.setEditingState(_mobileIdleImeValue);
        }
        return;
      }
      final committed = raw.replaceAll(_imeSentinel, '');
      if (committed.isNotEmpty) {
        final normalized = committed.replaceAll('\r\n', '\r').replaceAll('\n', '\r');
        sendDirectInput(_applyVirtualModifiers(normalized));
      }
      if (_imeConnection?.attached == true && value != _mobileIdleImeValue) {
        _imeConnection!.setEditingState(_mobileIdleImeValue);
      }
      return;
    }

    // Desktop IME (Windows / macOS / Linux):
    // Keep the platform's TextInputModel composing session intact whenever
    // `value.composing.isValid` — including collapsed composing ranges such as
    // Windows `WM_IME_STARTCOMPOSITION` (`ComposeBeginHook` -> `TextRange(n, n)`).
    // Calling `setEditingState(_desktopIdleImeValue)` here (or immediately after a
    // commit while the next composition starts) resets `TextInputModel::composing_`
    // to `false` in Flutter's desktop embedder, causing `ComposeChangeHook` to
    // duplicate uncommitted Pinyin and emit it with an invalid composing range.
    _desktopImeResetTimer?.cancel();
    _desktopImeResetTimer = null;

    if (value.composing.isValid) {
      final rawStart = value.composing.start.clamp(0, raw.length);
      final rawEnd = value.composing.end.clamp(0, raw.length);
      final compStart = rawStart <= rawEnd ? rawStart : rawEnd;
      final compEnd = rawStart <= rawEnd ? rawEnd : rawStart;
      final committedPrefix = raw.substring(0, compStart);
      final preview = raw.substring(compStart, compEnd);

      final prefixDelta = _consumeDesktopCommittedText(committedPrefix);
      if (prefixDelta.isNotEmpty) {
        _sendDesktopCommittedText(prefixDelta);
      }

      // Microsoft Pinyin can leave a collapsed range after cancellation or
      // commit. Keep the native session intact, but only block terminal input
      // while the range contains preedit text.
      _imeComposing = preview.isNotEmpty;
      if (preview.isNotEmpty && _composingText != preview && (_snapshot?.displayOffset ?? 0) > 0) {
        unawaited(widget.controller.scrollTerminalToBottom(widget.pane.sessionId));
      }
      if (_composingText != preview) {
        setState(() => _composingText = preview);
      }
      return;
    }

    _imeComposing = false;
    if (_composingText.isNotEmpty) {
      setState(() => _composingText = '');
    }

    // Desktop IME committed text (including space / punctuation via WM_CHAR or CJK IME).
    final committed = _consumeDesktopCommittedText(raw);
    if (committed.isNotEmpty) {
      _sendDesktopCommittedText(committed);
    }

    if (_imeConnection?.attached == true && !value.selection.isValid && raw.isEmpty) {
      _desktopImeBuffer = '';
      _imeConnection!.setEditingState(_desktopIdleImeValue);
    } else {
      _scheduleDesktopImeResetIfNeeded();
    }
  }

  @override
  void performAction(TextInputAction action) {
    if (action == TextInputAction.done ||
        action == TextInputAction.newline ||
        action == TextInputAction.send ||
        action == TextInputAction.go ||
        action == TextInputAction.next ||
        action == TextInputAction.search ||
        action == TextInputAction.unspecified) {
      if (!_useSentinelIme && (_imeComposing || _composingText.isNotEmpty)) {
        // On desktop, Enter during active IME composition commits the IME
        // preedit rather than submitting a raw CR to the terminal.
        return;
      }
      _desktopImeResetTimer?.cancel();
      _desktopImeResetTimer = null;
      _imeComposing = false;
      final pending = _composingText;
      if (pending.isNotEmpty) {
        setState(() => _composingText = '');
      }
      if (widget.pane.state == 'running') {
        final payload = pending.isNotEmpty ? '${_applyVirtualModifiers(pending)}\r' : '\r';
        unawaited(_sendInputClearingSelection(widget.pane.sessionId, payload));
      }
      if (_useSentinelIme && _imeConnection?.attached == true) {
        _imeConnection!.setEditingState(_mobileIdleImeValue);
      } else if (!_useSentinelIme && _desktopImeBuffer.isNotEmpty) {
        _scheduleDesktopImeResetIfNeeded();
      }
    }
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void connectionClosed() {
    _desktopImeResetTimer?.cancel();
    _desktopImeResetTimer = null;
    _imeConnection = null;
    _lastImeSize = null;
    _lastImeTransform = null;
    _lastImeCaretRect = null;
    _imeComposing = false;
    _desktopImeBuffer = '';
    if (_composingText.isNotEmpty) {
      _composingText = '';
      if (mounted) setState(() {});
    }
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void insertContent(KeyboardInsertedContent content) {}

  @override
  void showToolbar() {}

  // ---- Keyboard handling ----

  Future<void> pasteFromClipboard() => _handlePaste();

  Future<void> _handlePaste() async {
    final sessionId = widget.pane.sessionId;
    if (widget.pane.state != 'running') return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.isEmpty || !mounted) return;
    if (text.length > 1024 * 1024 || utf8.encode(text).length > 1024 * 1024) {
      widget.controller.showNotice('剪贴板文本超过 1 MiB 上限，已拦截粘贴');
      return;
    }
    var approved = true;
    if (widget.controller.preferences.confirmMultilinePaste &&
        (text.contains('\n') || text.contains('\r'))) {
      approved = await showDialog<bool>(
            context: context,
            animationStyle: OrbitMotion.animationStyleOf(context),
            builder: (_) => MultilinePasteDialog(text: text),
          ) ??
          false;
    }
    if (!approved || !mounted || widget.pane.sessionId != sessionId) return;
    final normalized = text.replaceAll('\r\n', '\r').replaceAll('\n', '\r');
    final bracketed = _snapshot?.bracketedPaste ?? false;
    final sanitized = bracketed
        ? normalized.replaceAll('\x1b[200~', '').replaceAll('\x1b[201~', '')
        : normalized;
    final payload = bracketed ? '\x1b[200~$sanitized\x1b[201~' : sanitized;
    await _sendInputClearingSelection(sessionId, payload);
  }

  Future<void> selectAll() {
    if (widget.pane.state == 'connecting' || widget.pane.state == 'authenticating') {
      return Future.value();
    }
    _markLocalSelectionActive();
    return widget.controller.selectAllTerminal(widget.pane.sessionId);
  }

  Future<void> copySelection() => _handleCopy();

  Future<void> _handleCopy({
    bool clearSelectionAfterCopy = false,
    bool allowOsc52Fallback = true,
    bool isWordAutoCopy = false,
    bool isLineAutoCopy = false,
    int? expectedSelectionVersion,
  }) async {
    final expectedVer = expectedSelectionVersion ?? _selectionVersion;
    final hadSelectionAtCall =
        _hasActiveLocalSelection || expectedSelectionVersion != null;
    final sessionId = widget.pane.sessionId;
    final text = await widget.controller.extractSelection(sessionId);
    if (!mounted || widget.pane.sessionId != sessionId) return;
    if (text.isNotEmpty) {
      widget.controller.dismissPendingOsc52(widget.pane);
      String? replaceTransient;
      final nowMicros = DateTime.now().microsecondsSinceEpoch;
      if (isLineAutoCopy &&
          _lastAutoCopiedWordText != null &&
          (nowMicros - _lastAutoCopiedWordMicros) <= _multiClickWindowMicros * 2 &&
          text.contains(_lastAutoCopiedWordText!)) {
        replaceTransient = _lastAutoCopiedWordText;
      }
      final copied = await widget.controller.copyText(
        text,
        source: ClipboardEntrySource.terminal,
        notice: widget.controller.strings.copiedCharsNotice(text.length),
        replaceTransientText: replaceTransient,
      );
      if (!mounted || widget.pane.sessionId != sessionId) return;
      if (copied) {
        if (isWordAutoCopy) {
          _lastAutoCopiedWordText = text;
          _lastAutoCopiedWordMicros = nowMicros;
        } else {
          _lastAutoCopiedWordText = null;
        }
        if (_selectionVersion == expectedVer) {
          _localSelectionCopied = true;
        }
      } else if (_selectionVersion == expectedVer && !clearSelectionAfterCopy) {
        _localSelectionCopied = false;
      }
      if (clearSelectionAfterCopy && _selectionVersion == expectedVer) {
        _clearLocalSelection();
      }
      return;
    }
    if (clearSelectionAfterCopy) {
      if (_selectionVersion == expectedVer) {
        _clearLocalSelection();
      }
      return;
    }
    if (allowOsc52Fallback && !hadSelectionAtCall) {
      await widget.controller.copyPendingOsc52(widget.pane);
    }
  }

  bool get _bypassRemoteMouse =>
      widget.localSelectMode || HardwareKeyboard.instance.isShiftPressed;

  void _syncMouseReportNotifier(bool active) {
    final pane = widget.pane;
    if (pane.mouseReportActive.value == active) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.idle ||
        phase == SchedulerPhase.transientCallbacks ||
        phase == SchedulerPhase.postFrameCallbacks) {
      pane.mouseReportActive.value = active;
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.pane == pane) {
          pane.mouseReportActive.value = active;
        }
      });
    }
  }

  bool _matchesAsciiShortcutKey(
    LogicalKeyboardKey key,
    PhysicalKeyboardKey physicalKey,
    LogicalKeyboardKey targetLogical,
    PhysicalKeyboardKey targetPhysical,
  ) {
    if (key == targetLogical) return true;
    final label = key.keyLabel;
    final isDifferentAsciiLetter = label.length == 1 &&
        ((label.codeUnitAt(0) >= 65 && label.codeUnitAt(0) <= 90) ||
            (label.codeUnitAt(0) >= 97 && label.codeUnitAt(0) <= 122));
    return !isDifferentAsciiLetter && physicalKey == targetPhysical;
  }

  bool _isLinkOpenModifierPressed() {
    final hw = HardwareKeyboard.instance;
    return Platform.isMacOS ? hw.isMetaPressed : hw.isControlPressed;
  }

  bool _onHardwareModifierKey(KeyEvent event) {
    final shiftPressed = HardwareKeyboard.instance.isShiftPressed;
    final effectiveMouseReport =
        (_snapshot?.mouseReport ?? false) && !widget.localSelectMode;
    final shiftChanged = shiftPressed != _shiftModifierPressed;
    var needsRebuild = shiftChanged && effectiveMouseReport;
    _shiftModifierPressed = shiftPressed;
    final pressed = _isLinkOpenModifierPressed();
    if (pressed != _linkModifierPressed) {
      _linkModifierPressed = pressed;
      if (_hoveredLink != null) {
        _overlayTick.value++;
        needsRebuild = true;
      }
    }
    if (shiftChanged && effectiveMouseReport) {
      if (!shiftPressed && _hoveredLink != null) {
        _clearHoverLinkState();
        needsRebuild = true;
      } else if (shiftPressed && _lastPointerHoverCell != null) {
        _refreshHoverLink(_lastPointerHoverCell!.$1, _lastPointerHoverCell!.$2);
      }
    }
    if (needsRebuild && mounted) setState(() {});
    return false;
  }

  void _clearHoverLinkState() {
    _linkResolveSeq++;
    _hoveredCell = null;
    _hoveredLinkGen = -1;
    if (_hoveredLink != null) {
      _hoveredLink = null;
      _overlayTick.value++;
    }
  }

  void _scheduleVisibleLinksScan() {
    if (_visibleLinksTimer?.isActive ?? false) return;
    _visibleLinksTimer = Timer(const Duration(milliseconds: 140), () {
      if (!mounted || !widget.controller.preferences.terminalLinkSniffing) return;
      final snap = _snapshot;
      if (snap == null) return;
      final next = detectVisibleLinks(snap);
      if (!listEquals(next, _visibleLinks)) {
        _visibleLinks = next;
        _overlayTick.value++;
      }
    });
  }

  void _refreshHoverLink(int row, int col) {
    _lastPointerHoverCell = (row, col);
    if (!widget.controller.preferences.terminalLinkSniffing) {
      if (_hoveredLink != null) {
        _clearHoverLinkState();
        if (mounted) setState(() {});
      }
      return;
    }
    final snap = _snapshot;
    if (snap == null || (snap.mouseReport && !_bypassRemoteMouse)) {
      if (_hoveredLink != null || _hoveredCell != null) {
        _clearHoverLinkState();
        if (mounted) setState(() {});
      }
      return;
    }
    if (_hoveredCell == (row, col) && _hoveredLinkGen == snap.generation) return;
    _hoveredCell = (row, col);
    _hoveredLinkGen = snap.generation;

    final modifierNow = _isLinkOpenModifierPressed();
    if (modifierNow != _linkModifierPressed) {
      _linkModifierPressed = modifierNow;
    }

    if (hasExplicitHyperlinkAt(snap, row, col)) {
      final seq = ++_linkResolveSeq;
      final sid = widget.pane.sessionId;
      unawaited(
        widget.controller.getTerminalLinkAt(sid, row, col).then((resolved) {
          if (!mounted || seq != _linkResolveSeq) return;
          if (_hoveredLink != resolved) {
            _hoveredLink = resolved;
            _overlayTick.value++;
            setState(() {});
          }
        }),
      );
      return;
    }

    _linkResolveSeq++;
    final next = detectLinkAt(snap, row, col);
    if (next != _hoveredLink) {
      _hoveredLink = next;
      _overlayTick.value++;
      if (mounted) setState(() {});
    }
  }

  /// Resolves a sniffed plain-text URL or OSC 8 hyperlink at [localPosition].
  Future<TerminalLinkMatch?> resolveLinkAtLocalPosition(Offset localPosition) async {
    if (!widget.controller.preferences.terminalLinkSniffing) return null;
    final snap = _snapshot;
    if (snap == null) return null;
    final (row, col) = _posToCell(localPosition);
    final explicit = hasExplicitHyperlinkAt(snap, row, col);
    final syncMatch = detectLinkAt(snap, row, col);
    final touchesEdge = row == 0 || row == snap.rows - 1;
    if (explicit || (syncMatch != null && touchesEdge)) {
      final nativeHit = await widget.controller.getTerminalLinkAt(widget.pane.sessionId, row, col);
      if (nativeHit != null) return nativeHit;
    }
    return syncMatch;
  }

  Future<void> _openLinkAt(Offset localPosition) async {
    final link = await resolveLinkAtLocalPosition(localPosition);
    if (link == null || !mounted) return;
    await widget.controller.openExternalLink(link.url);
  }

  int _advanceClickCount(int row, int col) {
    final now = DateTime.now().microsecondsSinceEpoch;
    final prev = _lastClickCell;
    final sameSpot = prev != null && prev.$1 == row && (prev.$2 - col).abs() <= 1;
    if (sameSpot && (now - _lastClickMicros) <= _multiClickWindowMicros) {
      _clickCount = (_clickCount % 3) + 1;
    } else {
      _clickCount = 1;
    }
    _lastClickMicros = now;
    _lastClickCell = (row, col);
    return _clickCount;
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) {
      if (_suppressCtrlCRepeat &&
          (_matchesAsciiShortcutKey(
                event.logicalKey,
                event.physicalKey,
                LogicalKeyboardKey.keyC,
                PhysicalKeyboardKey.keyC,
              ) ||
              !HardwareKeyboard.instance.isControlPressed)) {
        _suppressCtrlCRepeat = false;
      }
      return KeyEventResult.ignored;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    _lastUserInputMicros = DateTime.now().microsecondsSinceEpoch;
    if (_desktopImeResetTimer != null) {
      _scheduleDesktopImeResetIfNeeded();
    }

    final hwCtrl = HardwareKeyboard.instance.isControlPressed;
    final ctrl = hwCtrl || widget.virtualCtrl;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    final alt = HardwareKeyboard.instance.isAltPressed || widget.virtualAlt;
    final meta = HardwareKeyboard.instance.isMetaPressed;
    final key = event.logicalKey;
    final physicalKey = event.physicalKey;
    final isKeyDown = event is KeyDownEvent;
    final isKeyA = _matchesAsciiShortcutKey(
      key,
      physicalKey,
      LogicalKeyboardKey.keyA,
      PhysicalKeyboardKey.keyA,
    );
    final isKeyC = _matchesAsciiShortcutKey(
      key,
      physicalKey,
      LogicalKeyboardKey.keyC,
      PhysicalKeyboardKey.keyC,
    );
    final isKeyV = _matchesAsciiShortcutKey(
      key,
      physicalKey,
      LogicalKeyboardKey.keyV,
      PhysicalKeyboardKey.keyV,
    );
    final isKeyF = _matchesAsciiShortcutKey(
      key,
      physicalKey,
      LogicalKeyboardKey.keyF,
      PhysicalKeyboardKey.keyF,
    );
    final isInsert =
        key == LogicalKeyboardKey.insert || physicalKey == PhysicalKeyboardKey.insert;

    if (isKeyDown && !(hwCtrl && !shift && !alt && !meta && isKeyC)) {
      _suppressCtrlCRepeat = false;
    }

    // Terminal clipboard & search shortcuts must still fire when Windows IME
    // leaves a collapsed composing range (no visible preedit text).
    if (_composingText.isEmpty) {
      if (hwCtrl && shift && !alt && !meta && isKeyA) {
        if (isKeyDown) unawaited(selectAll());
        return KeyEventResult.handled;
      }
      if (hwCtrl && shift && !alt && !meta && isKeyC) {
        if (isKeyDown) unawaited(_handleCopy());
        return KeyEventResult.handled;
      }
      if (hwCtrl && shift && !alt && !meta && isKeyV) {
        if (isKeyDown) unawaited(_handlePaste());
        return KeyEventResult.handled;
      }
      if (hwCtrl && shift && !alt && !meta && isKeyF) {
        if (isKeyDown) {
          widget.controller.setPaneSearchOpen(widget.pane, !widget.pane.searchOpen);
        }
        return KeyEventResult.handled;
      }
      if (hwCtrl && !shift && !alt && !meta && isInsert) {
        if (isKeyDown) unawaited(_handleCopy());
        return KeyEventResult.handled;
      }
      if (!hwCtrl && shift && !alt && !meta && isInsert) {
        if (isKeyDown) unawaited(_handlePaste());
        return KeyEventResult.handled;
      }
      if (!Platform.isMacOS && hwCtrl && !shift && !alt && !meta && isKeyC) {
        if (_shouldCtrlCCopySelection) {
          if (isKeyDown) {
            _suppressCtrlCRepeat = true;
            final copyVer = _selectionVersion;
            _localSelectionCopied = true;
            _hasLocalSelection = false;
            _pendingClearSelection = true;
            unawaited(
              _handleCopy(
                clearSelectionAfterCopy: true,
                allowOsc52Fallback: false,
                expectedSelectionVersion: copyVer,
              ),
            );
          }
          return KeyEventResult.handled;
        }
        if (_suppressCtrlCRepeat && !isKeyDown) {
          return KeyEventResult.handled;
        }
      }
      if (Platform.isMacOS && meta && !hwCtrl && !alt && !shift) {
        if (isKeyA) {
          if (isKeyDown) unawaited(selectAll());
          return KeyEventResult.handled;
        }
        if (isKeyC) {
          if (isKeyDown) unawaited(_handleCopy());
          return KeyEventResult.handled;
        }
        if (isKeyV) {
          if (isKeyDown) unawaited(_handlePaste());
          return KeyEventResult.handled;
        }
        if (isKeyF) {
          if (isKeyDown) {
            widget.controller.setPaneSearchOpen(widget.pane, !widget.pane.searchOpen);
          }
          return KeyEventResult.handled;
        }
      }
    }

    // Leave Space and Enter to the IME while selecting a candidate.
    if (_composingText.isNotEmpty || (_useSentinelIme && _imeComposing)) {
      return KeyEventResult.ignored;
    }

    // Let workbench-level shortcuts bubble to CallbackShortcuts in main.dart
    // (Ctrl+Shift+E SFTP drawer, Ctrl+Tab / Ctrl+Shift+Tab cycle tab).
    if (hwCtrl && !alt && !meta && shift && key == LogicalKeyboardKey.keyE) {
      return KeyEventResult.ignored;
    }
    if (hwCtrl && !alt && !meta && key == LogicalKeyboardKey.tab) {
      return KeyEventResult.ignored;
    }

    // Never swallow OS Meta/Win/Cmd chords (e.g. Win+Space IME switch, Cmd+Space Spotlight).
    if (meta) {
      return KeyEventResult.ignored;
    }

    // Do not send keystrokes to a session that is still connecting or already closed,
    // and prevent Ctrl+A / Ctrl+C from bubbling into an outer panel SelectionArea.
    if (widget.pane.state != 'running') {
      if (hwCtrl && !alt && (isKeyA || isKeyC)) {
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    final ch = event.character;
    final hasPrintableChar =
        ch != null && ch.isNotEmpty && ch.codeUnitAt(0) >= 0x20 && ch.codeUnitAt(0) != 0x7F;

    // Prefer the layout's AltGr character before encoding Space as a terminal control sequence.
    final pressedKeys = HardwareKeyboard.instance.logicalKeysPressed;
    final isAltGr = pressedKeys.contains(LogicalKeyboardKey.altGraph) ||
        (hwCtrl && pressedKeys.contains(LogicalKeyboardKey.altRight) &&
            !pressedKeys.contains(LogicalKeyboardKey.altLeft));
    if (isAltGr && hasPrintableChar && ch.toLowerCase() != key.keyLabel.toLowerCase()) {
      unawaited(_sendInputClearingSelection(widget.pane.sessionId, ch));
      return KeyEventResult.handled;
    }

    final appCursor = _snapshot?.appCursor ?? false;
    final seq = _encodeSpecialKey(key, ctrl: ctrl, alt: alt, shift: shift, appCursor: appCursor);
    if (seq != null) {
      if (widget.virtualCtrl || widget.virtualAlt) {
        widget.onConsumeVirtualModifiers?.call();
      }
      unawaited(_sendInputClearingSelection(widget.pane.sessionId, seq));
      return KeyEventResult.handled;
    }

    // Ctrl / Ctrl+Alt control bytes (0x00..0x1F)
    if (ctrl) {
      final ctrlByte = _encodeCtrlKey(key);
      if (ctrlByte != null) {
        if (widget.virtualCtrl || widget.virtualAlt) {
          widget.onConsumeVirtualModifiers?.call();
        }
        final out = alt ? '\x1b$ctrlByte' : ctrlByte;
        unawaited(_sendInputClearingSelection(widget.pane.sessionId, out));
        return KeyEventResult.handled;
      }
    }

    // Direct printable characters (when IME isn't active or English keyboard)
    if (!ctrl && hasPrintableChar) {
      final out = alt ? '\x1b$ch' : ch;
      if (widget.virtualAlt) {
        widget.onConsumeVirtualModifiers?.call();
      }
      unawaited(_sendInputClearingSelection(widget.pane.sessionId, out));
      return KeyEventResult.handled;
    }

    // Fallback for Alt + ASCII key when the OS/embedder omits event.character
    // (e.g. Linux GTK Alt+B/Alt+F or Windows WM_SYSKEYDOWN without WM_SYSCHAR).
    if (alt && !ctrl) {
      final fallback = _encodeAltAsciiFallback(key, shift: shift);
      if (fallback != null) {
        if (widget.virtualAlt) {
          widget.onConsumeVirtualModifiers?.call();
        }
        unawaited(_sendInputClearingSelection(widget.pane.sessionId, '\x1b$fallback'));
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  String? _encodeCtrlKey(LogicalKeyboardKey key) {
    final label = key.keyLabel;
    if (label.length == 1) {
      final upper = label.toUpperCase().codeUnitAt(0);
      if (upper >= 65 && upper <= 90) {
        return String.fromCharCode(upper - 64);
      }
    }
    if (key == LogicalKeyboardKey.digit2 || key == LogicalKeyboardKey.at) return '\x00';
    if (key == LogicalKeyboardKey.bracketLeft) return '\x1b';
    if (key == LogicalKeyboardKey.backslash) return '\x1c';
    if (key == LogicalKeyboardKey.bracketRight) return '\x1d';
    if (key == LogicalKeyboardKey.digit6 || key == LogicalKeyboardKey.caret) return '\x1e';
    if (key == LogicalKeyboardKey.minus ||
        key == LogicalKeyboardKey.underscore ||
        key == LogicalKeyboardKey.slash) {
      return '\x1f';
    }
    return null;
  }

  String? _encodeAltAsciiFallback(LogicalKeyboardKey key, {required bool shift}) {
    final label = key.keyLabel;
    if (label.length != 1) return null;
    final code = label.codeUnitAt(0);
    if (code >= 65 && code <= 90) {
      return shift ? label : label.toLowerCase();
    }
    if (code >= 0x21 && code <= 0x7E) {
      return label;
    }
    return null;
  }

  String? _encodeSpecialKey(
    LogicalKeyboardKey key, {
    required bool ctrl,
    required bool alt,
    required bool shift,
    required bool appCursor,
  }) {
    final prefix = alt ? '\x1b' : '';
    if (key == LogicalKeyboardKey.space) {
      return ctrl ? '$prefix\x00' : '$prefix ';
    }
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      return '$prefix\r';
    }
    if (key == LogicalKeyboardKey.backspace) {
      return ctrl ? '$prefix\x08' : '$prefix\x7f';
    }
    if (key == LogicalKeyboardKey.tab) {
      return shift ? '$prefix\x1b[Z' : '$prefix\t';
    }
    if (key == LogicalKeyboardKey.escape) return '$prefix\x1b';

    final mod = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0);
    String csiLetter(String code, {bool allowAppCursor = false}) {
      if (mod > 1) return '\x1b[1;$mod$code';
      return allowAppCursor && appCursor ? '\x1bO$code' : '\x1b[$code';
    }

    String csiTilde(int num) => mod > 1 ? '\x1b[$num;$mod~' : '\x1b[$num~';
    String ss3Func(String code) => mod > 1 ? '\x1b[1;$mod$code' : '\x1bO$code';

    if (key == LogicalKeyboardKey.arrowUp) return csiLetter('A', allowAppCursor: true);
    if (key == LogicalKeyboardKey.arrowDown) return csiLetter('B', allowAppCursor: true);
    if (key == LogicalKeyboardKey.arrowRight) return csiLetter('C', allowAppCursor: true);
    if (key == LogicalKeyboardKey.arrowLeft) return csiLetter('D', allowAppCursor: true);
    if (key == LogicalKeyboardKey.home) return csiLetter('H');
    if (key == LogicalKeyboardKey.end) return csiLetter('F');
    if (key == LogicalKeyboardKey.insert) return csiTilde(2);
    if (key == LogicalKeyboardKey.delete) return csiTilde(3);
    if (key == LogicalKeyboardKey.pageUp) return csiTilde(5);
    if (key == LogicalKeyboardKey.pageDown) return csiTilde(6);
    if (key == LogicalKeyboardKey.f1) return ss3Func('P');
    if (key == LogicalKeyboardKey.f2) return ss3Func('Q');
    if (key == LogicalKeyboardKey.f3) return ss3Func('R');
    if (key == LogicalKeyboardKey.f4) return ss3Func('S');
    if (key == LogicalKeyboardKey.f5) return csiTilde(15);
    if (key == LogicalKeyboardKey.f6) return csiTilde(17);
    if (key == LogicalKeyboardKey.f7) return csiTilde(18);
    if (key == LogicalKeyboardKey.f8) return csiTilde(19);
    if (key == LogicalKeyboardKey.f9) return csiTilde(20);
    if (key == LogicalKeyboardKey.f10) return csiTilde(21);
    if (key == LogicalKeyboardKey.f11) return csiTilde(23);
    if (key == LogicalKeyboardKey.f12) return csiTilde(24);
    return null;
  }

  // ---- Mouse selection & scrolling ----

  bool get _hasActiveLocalSelection {
    if (_hasLocalSelection) return true;
    if (_pendingClearSelection) return false;
    return _snapshot?.hasSelection ?? false;
  }

  bool get _shouldCtrlCCopySelection =>
      _hasActiveLocalSelection && !_localSelectionCopied;

  void _markLocalSelectionActive() {
    _hasLocalSelection = true;
    _localSelectionCopied = false;
    _sawSelectionInSnapshot = false;
    _pendingClearSelection = false;
    _selectionVersion++;
    _clearSelectionSeq++;
  }

  void _clearLocalSelection() {
    final hadSelection =
        _hasLocalSelection || _pendingClearSelection || (_snapshot?.hasSelection ?? false);
    _hasLocalSelection = false;
    _localSelectionCopied = false;
    _sawSelectionInSnapshot = false;
    _selectionVersion++;
    final seq = ++_clearSelectionSeq;
    _pendingClearSelection = hadSelection;
    unawaited(
      widget.controller.clearSelection(widget.pane.sessionId).whenComplete(() {
        if (mounted && _clearSelectionSeq == seq && !(_snapshot?.hasSelection ?? false)) {
          _pendingClearSelection = false;
        }
      }),
    );
  }

  Future<void> _sendInputClearingSelection(String sessionId, String data) {
    final hadSelection = _hasLocalSelection || (_snapshot?.hasSelection ?? false);
    _hasLocalSelection = false;
    _localSelectionCopied = false;
    _sawSelectionInSnapshot = false;
    _selectionVersion++;
    final seq = hadSelection ? ++_clearSelectionSeq : _clearSelectionSeq;
    if (hadSelection) {
      _pendingClearSelection = true;
    }
    return widget.controller.sendInput(sessionId, data, clearSelection: true).whenComplete(() {
      if (mounted && _clearSelectionSeq == seq && !(_snapshot?.hasSelection ?? false)) {
        _pendingClearSelection = false;
      }
    });
  }

  void _stopEdgeAutoScroll() {
    _edgeAutoScrollTimer?.cancel();
    _edgeAutoScrollTimer = null;
    _edgeAutoScrollDir = 0;
  }

  void _updateEdgeAutoScroll(Offset localPos) {
    if (!_draggingSelection || !_dragAnchorSent) {
      _stopEdgeAutoScroll();
      return;
    }
    final rows = _snapshot?.rows ?? widget.pane.rows;
    if (rows <= 0) {
      _stopEdgeAutoScroll();
      return;
    }
    const topEdge = 6.0;
    final bottomEdge = topEdge + rows * _cellHeight;
    int dir = 0;
    double overshoot = 0.0;
    if (localPos.dy < topEdge) {
      dir = 1;
      overshoot = topEdge - localPos.dy;
    } else if (localPos.dy > bottomEdge) {
      dir = -1;
      overshoot = localPos.dy - bottomEdge;
    }
    if (dir == 0) {
      _stopEdgeAutoScroll();
      return;
    }
    _edgeAutoScrollDir = dir;
    _edgeAutoScrollLines = overshoot > _cellHeight * 3
        ? 3
        : overshoot > _cellHeight
            ? 2
            : 1;
    _edgeAutoScrollTimer ??= Timer.periodic(
      const Duration(milliseconds: 55),
      (_) {
        if (!mounted || !_draggingSelection || !_dragAnchorSent || _edgeAutoScrollDir == 0) {
          _stopEdgeAutoScroll();
          return;
        }
        final sid = widget.pane.sessionId;
        final pos = _lastDragLocalPos;
        final (edgeRow, edgeCol) = pos != null
            ? _posToCell(pos)
            : (_edgeAutoScrollDir > 0 ? 0 : (rows - 1).clamp(0, 300), _selLastCol ?? 0);
        _selLastRow = edgeRow;
        _selLastCol = edgeCol;
        _dragSelectionUpdated = true;
        _markLocalSelectionActive();
        unawaited(
          widget.controller
              .scrollTerminal(sid, _edgeAutoScrollDir * _edgeAutoScrollLines)
              .then((_) async {
            if (mounted && _draggingSelection && _dragAnchorSent && widget.pane.sessionId == sid) {
              await widget.controller.extendSelection(sid, edgeRow, edgeCol);
            }
          }),
        );
      },
    );
  }

  bool _exceedsDragThreshold(Offset currentLocal, int startR, int startC, int curR, int curC) {
    final down = _pointerDownLocalPos;
    if (down == null) {
      return startR != curR || startC != curC;
    }
    final delta = currentLocal - down;
    final minX = _cellWidth * 0.55;
    final thresholdX = minX > 5.0 ? minX : 5.0;
    return delta.dx.abs() >= thresholdX ||
        delta.dy.abs() >= _cellHeight * 0.5 ||
        delta.distance >= thresholdX;
  }

  (int row, int col) _posToCell(Offset local) {
    final snap = _snapshot;
    final maxRow = (snap?.rows ?? widget.pane.rows) - 1;
    final maxCol = (snap?.cols ?? widget.pane.cols) - 1;
    final col = ((local.dx - 8.0) / _cellWidth).floor().clamp(0, maxCol.clamp(0, 500));
    final row = ((local.dy - 6.0) / _cellHeight).floor().clamp(0, maxRow.clamp(0, 300));
    return (row, col);
  }

  bool _isDesktopPointer(PointerDeviceKind? kind) =>
      kind == PointerDeviceKind.mouse || kind == PointerDeviceKind.trackpad;

  bool _shouldReportMouse(PointerDeviceKind? kind) {
    return _isDesktopPointer(kind) &&
        widget.pane.state == 'running' &&
        (_snapshot?.mouseReport ?? false) &&
        !_bypassRemoteMouse;
  }

  bool _blockLocalMouseGesture(PointerDeviceKind? kind) {
    if (!_isDesktopPointer(kind)) return false;
    if (_localBypassPointer != null) return false;
    return _reportedMouseButtons.isNotEmpty ||
        _absorbedSelectionPointer != null ||
        _reportedMouseGesture ||
        _shouldReportMouse(kind);
  }

  int? _mouseButtonFromMask(int buttons) {
    if ((buttons & kPrimaryMouseButton) != 0) return 0;
    if ((buttons & kMiddleMouseButton) != 0) return 1;
    if ((buttons & kSecondaryMouseButton) != 0) return 2;
    return null;
  }

  int _mouseModifiers(int button) {
    final hw = HardwareKeyboard.instance;
    if (hw.isAltPressed || widget.virtualAlt) button |= 8;
    if (hw.isControlPressed || widget.virtualCtrl) button |= 16;
    return button;
  }

  void _sendMouseEvent(int button, int row, int col, {bool release = false}) {
    final snap = _snapshot;
    if (snap == null || !snap.mouseReport) return;
    final encoding = snap.mouseSgr
        ? TerminalMouseEncoding.sgr
        : snap.mouseUtf8
            ? TerminalMouseEncoding.utf8
            : TerminalMouseEncoding.normal;
    final bytes = encodeTerminalMouse(
      button: _mouseModifiers(button),
      column: col + 1,
      row: row + 1,
      encoding: encoding,
      release: release,
    );
    if (bytes == null) return;
    unawaited(widget.controller.sendInputBytes(widget.pane.sessionId, bytes));
  }

  void _focusReportedMouse() {
    _keyboardDismissed = false;
    widget.onRequestFocus();
    if (_focusNode.hasFocus) {
      _openIme(forceShow: true);
    } else {
      _focusNode.requestFocus();
    }
  }

  // Shell-launched tmux has no attach metadata. Recognize its default
  // "[session] 0:bash*" status line only on click, never on every repaint.
  static final _tmuxStatus = RegExp(r'^\[[^\]]+\]\s+.*?\d+:([^\s*]+)\*');
  static const _mouseApplications = {'vi', 'vim', 'nvim', 'htop', 'btop', 'mc', 'nano', 'emacs'};

  bool _hasLocalTmuxSelectableSurface(ViewportSnapshot snap) {
    if (widget.forwardTmuxClicks || !snap.altScreen || snap.rows < 2) {
      return false;
    }
    for (final edge in [snap.rows - 1, 0]) {
      final start = edge * snap.cols;
      if (snap.codepointAt(start) != 0x5b) continue;
      final line = String.fromCharCodes(
        Iterable.generate(snap.cols, (i) => snap.codepointAt(start + i)),
      );
      final match = _tmuxStatus.firstMatch(line);
      if (match != null) {
        return !_mouseApplications.contains(match[1]);
      }
    }
    return widget.pane.tmuxAttached;
  }

  bool _selectTmuxTextLocally(PointerDownEvent event) {
    final snap = _snapshot!;
    if (widget.forwardTmuxClicks ||
        event.buttons != kPrimaryMouseButton ||
        _mouseModifiers(0) != 0 ||
        !snap.altScreen ||
        snap.rows < 2) {
      return false;
    }
    final row = _posToCell(event.localPosition).$1;
    for (final edge in [snap.rows - 1, 0]) {
      final start = edge * snap.cols;
      if (snap.codepointAt(start) != 0x5b) continue;
      final line = String.fromCharCodes(
        Iterable.generate(snap.cols, (i) => snap.codepointAt(start + i)),
      );
      final match = _tmuxStatus.firstMatch(line);
      if (match != null) {
        return row != edge && !_mouseApplications.contains(match[1]);
      }
    }
    return widget.pane.tmuxAttached;
  }

  void _handleTerminalPointerDown(PointerDownEvent event) {
    _lastPointerDownKind = event.kind;
    _localBypassPointer = null;
    if (_shouldReportMouse(event.kind) && !_selectTmuxTextLocally(event)) {
      _focusReportedMouse();
      final button = _mouseButtonFromMask(event.buttons);
      if (button == null) {
        if (_reportedMouseButtons.isEmpty && _absorbedSelectionPointer == null) {
          _reportedMouseGesture = false;
        }
        return;
      }
      if (_hasActiveLocalSelection) {
        if (button == 0) {
          // Clicking once after a local Shift-selection dismisses the highlight without
          // forwarding a click to the remote TUI (e.g. tmux copy-mode).
          _clearLocalSelection();
          _absorbedSelectionPointer = event.pointer;
          _reportedMouseGesture = true;
          return;
        }
        if (button == 2 && widget.onSecondaryTapDown != null) {
          if (_reportedMouseButtons.isEmpty && _absorbedSelectionPointer == null) {
            _reportedMouseGesture = false;
          }
          return;
        }
      }
      _reportedMouseGesture = true;
      final cell = _posToCell(event.localPosition);
      _reportedMouseButtons[event.pointer] = button;
      _reportedMouseCells[event.pointer] = cell;
      _sendMouseEvent(button, cell.$1, cell.$2);
      return;
    }
    if (_isDesktopPointer(event.kind) &&
        widget.pane.state == 'running' &&
        (_snapshot?.mouseReport ?? false)) {
      _localBypassPointer = event.pointer;
    }
    if (_reportedMouseButtons.isEmpty && _absorbedSelectionPointer == null) {
      _reportedMouseGesture = false;
    }
    if (event.kind == PointerDeviceKind.touch || (event.buttons & kPrimaryButton) != 0) {
      _pointerDownCell = _posToCell(event.localPosition);
      _pointerDownLocalPos = event.localPosition;
    }
  }

  void _handleTerminalPointerMotion(PointerEvent event) {
    if (!_isDesktopPointer(event.kind)) return;
    if (_draggingSelection ||
        event.pointer == _absorbedSelectionPointer ||
        event.pointer == _localBypassPointer) {
      return;
    }
    final snap = _snapshot;
    if (snap == null) return;
    final button = _reportedMouseButtons[event.pointer];
    if (button != null) {
      if (!snap.mouseDrag && !snap.mouseMotion) return;
    } else if (!_shouldReportMouse(event.kind) || !snap.mouseMotion) {
      return;
    }
    final cell = _posToCell(event.localPosition);
    if (_reportedMouseCells[event.pointer] == cell) return;
    _reportedMouseCells[event.pointer] = cell;
    _sendMouseEvent((button ?? 3) + 32, cell.$1, cell.$2);
  }

  void _handleTerminalPointerRelease(PointerEvent event) {
    if (_localBypassPointer == event.pointer) {
      final releasedPointer = event.pointer;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_localBypassPointer == releasedPointer) {
          _localBypassPointer = null;
        }
      });
    }
    if (_absorbedSelectionPointer == event.pointer) {
      _absorbedSelectionPointer = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_reportedMouseButtons.isEmpty && _absorbedSelectionPointer == null) {
          _reportedMouseGesture = false;
        }
      });
      return;
    }
    final button = _reportedMouseButtons.remove(event.pointer);
    if (button == null) {
      if (_reportedMouseButtons.isEmpty &&
          _absorbedSelectionPointer == null &&
          _reportedMouseGesture) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_reportedMouseButtons.isEmpty && _absorbedSelectionPointer == null) {
            _reportedMouseGesture = false;
          }
        });
      }
      return;
    }
    final cell = _posToCell(event.localPosition);
    _reportedMouseCells.remove(event.pointer);
    _sendMouseEvent(button, cell.$1, cell.$2, release: true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_reportedMouseButtons.isEmpty && _absorbedSelectionPointer == null) {
        _reportedMouseGesture = false;
      }
    });
  }

  void _dispatchScrollStep({
    required PointerDeviceKind kind,
    required Offset localPosition,
    required double dy,
    required double dx,
  }) {
    if (!_draggingSelection && _shouldReportMouse(kind)) {
      final button = dy < 0
          ? 64
          : dy > 0
              ? 65
              : dx < 0
                  ? 66
                  : dx > 0
                      ? 67
                      : null;
      if (button == null) return;
      if (_hasActiveLocalSelection) {
        _clearLocalSelection();
      }
      final (row, col) = _posToCell(localPosition);
      _sendMouseEvent(button, row, col);
      return;
    }
    if (dy == 0) return;
    final lines = dy > 0 ? -3 : 3;
    final snap = _snapshot;
    if (!_draggingSelection &&
        snap != null &&
        snap.altScreen &&
        snap.alternateScroll &&
        !_bypassRemoteMouse) {
      final key = dy < 0 ? 'A' : 'B';
      final sequence = snap.appCursor ? '\x1bO$key' : '\x1b[$key';
      unawaited(
        widget.controller.sendInput(
          widget.pane.sessionId,
          sequence * 3,
          scrollToBottom: false,
        ),
      );
      return;
    }
    final sid = widget.pane.sessionId;
    final extendDuringDrag = _draggingSelection && _dragAnchorSent;
    final dragPos = _lastDragLocalPos ?? localPosition;
    unawaited(
      widget.controller.scrollTerminal(sid, lines).then((_) async {
        if (extendDuringDrag && mounted && _draggingSelection && widget.pane.sessionId == sid) {
          final (r, c) = _posToCell(dragPos);
          _selLastRow = r;
          _selLastCol = c;
          _dragSelectionUpdated = true;
          _markLocalSelectionActive();
          await widget.controller.extendSelection(sid, r, c);
        }
      }),
    );
  }

  void _handleTerminalPointerSignal(PointerSignalEvent signal) {
    if (signal is! PointerScrollEvent) return;
    final delta = signal.scrollDelta;
    if (delta.dy == 0 && delta.dx == 0) return;
    final nowMicros = DateTime.now().microsecondsSinceEpoch;
    if (_lastWheelMicros != 0 && (nowMicros - _lastWheelMicros) > 250000) {
      _wheelAccumY = 0.0;
      _wheelAccumX = 0.0;
    }
    _lastWheelMicros = nowMicros;

    if (delta.dy != 0) {
      _wheelAccumX = 0.0;
      if (delta.dy.abs() >= _wheelStepPx) {
        _wheelAccumY = 0.0;
        _dispatchScrollStep(
          kind: signal.kind,
          localPosition: signal.localPosition,
          dy: delta.dy,
          dx: 0,
        );
        return;
      }
      if (_wheelAccumY != 0.0 && (_wheelAccumY > 0) != (delta.dy > 0)) {
        _wheelAccumY = 0.0;
      }
      _wheelAccumY += delta.dy;
      if (_wheelAccumY.abs() >= _wheelStepPx) {
        final dir = _wheelAccumY.sign;
        _wheelAccumY -= dir * _wheelStepPx;
        _dispatchScrollStep(
          kind: signal.kind,
          localPosition: signal.localPosition,
          dy: dir * _wheelStepPx,
          dx: 0,
        );
      }
      return;
    }

    _wheelAccumY = 0.0;
    if (delta.dx.abs() >= _wheelStepPx) {
      _wheelAccumX = 0.0;
      _dispatchScrollStep(
        kind: signal.kind,
        localPosition: signal.localPosition,
        dy: 0,
        dx: delta.dx,
      );
      return;
    }
    if (_wheelAccumX != 0.0 && (_wheelAccumX > 0) != (delta.dx > 0)) {
      _wheelAccumX = 0.0;
    }
    _wheelAccumX += delta.dx;
    if (_wheelAccumX.abs() >= _wheelStepPx) {
      final dir = _wheelAccumX.sign;
      _wheelAccumX -= dir * _wheelStepPx;
      _dispatchScrollStep(
        kind: signal.kind,
        localPosition: signal.localPosition,
        dy: 0,
        dx: dir * _wheelStepPx,
      );
    }
  }

  void _handleTerminalPointerPanZoomStart(PointerPanZoomStartEvent event) {
    _panZoomAccumY = 0.0;
    _panZoomAccumX = 0.0;
  }

  void _handleTerminalPointerPanZoomUpdate(PointerPanZoomUpdateEvent event) {
    if ((event.scale - 1.0).abs() > 0.02) return;
    final delta = -event.panDelta;
    if (delta.dy == 0 && delta.dx == 0) return;
    final step = _cellHeight.clamp(_wheelStepPx, 48.0);
    if (delta.dy.abs() >= delta.dx.abs()) {
      _panZoomAccumX = 0.0;
      if (_panZoomAccumY != 0.0 && (_panZoomAccumY > 0) != (delta.dy > 0)) {
        _panZoomAccumY = 0.0;
      }
      _panZoomAccumY += delta.dy;
      while (_panZoomAccumY.abs() >= step) {
        final dir = _panZoomAccumY.sign;
        _panZoomAccumY -= dir * step;
        _dispatchScrollStep(
          kind: event.kind,
          localPosition: event.localPosition,
          dy: dir * step,
          dx: 0,
        );
      }
    } else {
      _panZoomAccumY = 0.0;
      if (_panZoomAccumX != 0.0 && (_panZoomAccumX > 0) != (delta.dx > 0)) {
        _panZoomAccumX = 0.0;
      }
      _panZoomAccumX += delta.dx;
      while (_panZoomAccumX.abs() >= step) {
        final dir = _panZoomAccumX.sign;
        _panZoomAccumX -= dir * step;
        _dispatchScrollStep(
          kind: event.kind,
          localPosition: event.localPosition,
          dy: 0,
          dx: dir * step,
        );
      }
    }
  }

  void _handleTerminalPointerPanZoomEnd(PointerPanZoomEndEvent event) {
    _panZoomAccumY = 0.0;
    _panZoomAccumX = 0.0;
  }

  void _scheduleResize(Size size) {
    _lastLayoutSize = size;
    if (!widget.resizeActive) {
      _resizeDebounce?.cancel();
      _pendingResize = null;
      return;
    }
    final innerW = (size.width - 16.0).clamp(20.0, 10000.0);
    final innerH = (size.height - 12.0).clamp(20.0, 10000.0);
    final cols = (innerW / _cellWidth).floor().clamp(2, 500);
    final rows = (innerH / _cellHeight).floor().clamp(1, 300);
    if (_pendingResize == (cols, rows)) return;
    _resizeDebounce?.cancel();
    _pendingResize = null;
    if (cols == widget.pane.cols && rows == widget.pane.rows) return;
    _pendingResize = (cols, rows);
    _resizeDebounce = Timer(const Duration(milliseconds: 40), () {
      _pendingResize = null;
      if (!mounted || !widget.resizeActive) return;
      unawaited(widget.controller.resizePane(widget.pane, cols, rows));
    });
  }

  @override
  Widget build(BuildContext context) {
    final previousLayout = _glyphLayout;
    final glyphLayout = _configureRendering(_resolveDevicePixelRatio(context));
    if (!identical(previousLayout, glyphLayout) &&
        _lastLayoutSize != null &&
        widget.resizeActive) {
      _scheduleResize(_lastLayoutSize!);
    }
    final c = context.orbit;
    final typography = widget.controller.preferences.terminalTypography;
    final background = typography.colorsEnabled
        ? typographyColor(typography.colors['background'] ?? TerminalTypography.defaultColors['background']!)
        : c.terminalBg;
    final cursor = typography.colorsEnabled
        ? typographyColor(typography.colors['cursor'] ?? TerminalTypography.defaultColors['cursor']!)
        : c.accentPrimary;
    final linkColor = c.accentPrimary;
    final showClickableCursor =
        widget.controller.preferences.terminalLinkSniffing &&
        _hoveredLink != null &&
        _linkModifierPressed;
    final viewport = LayoutBuilder(
      builder: (context, constraints) {
        _scheduleResize(constraints.biggest);
        return Stack(
          children: [
            Positioned.fill(
              child: Actions(
                actions: <Type, Action<Intent>>{
                  DoNothingAndStopPropagationTextIntent: DoNothingAction(consumesKey: false),
                },
                child: Focus(
                  focusNode: _focusNode,
                  onKeyEvent: _onKeyEvent,
                  child: Listener(
            onPointerDown: _handleTerminalPointerDown,
            onPointerMove: _handleTerminalPointerMotion,
            onPointerHover: _handleTerminalPointerMotion,
            onPointerUp: _handleTerminalPointerRelease,
            onPointerCancel: _handleTerminalPointerRelease,
            onPointerSignal: _handleTerminalPointerSignal,
            onPointerPanZoomStart: _handleTerminalPointerPanZoomStart,
            onPointerPanZoomUpdate: _handleTerminalPointerPanZoomUpdate,
            onPointerPanZoomEnd: _handleTerminalPointerPanZoomEnd,
            child: MediaQuery(
              data: MediaQuery.of(context).copyWith(
                gestureSettings: widget.touchSelectMode
                    ? const DeviceGestureSettings(touchSlop: 4.0)
                    : MediaQuery.of(context).gestureSettings,
              ),
              child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (details) {
                final isTouch = details.kind == PointerDeviceKind.touch;
                if (isTouch) return;
                if (_blockLocalMouseGesture(details.kind)) return;
                _keyboardDismissed = false;
                widget.onRequestFocus();
                if (_focusNode.hasFocus) {
                  _openIme(forceShow: true);
                } else {
                  _focusNode.requestFocus();
                }
                final (row, col) = _posToCell(details.localPosition);
                if (widget.controller.preferences.terminalLinkSniffing &&
                    _isLinkOpenModifierPressed()) {
                  final snap = _snapshot;
                  final hasLink = snap != null &&
                      (hasExplicitHyperlinkAt(snap, row, col) ||
                          detectLinkAt(snap, row, col) != null);
                  if (hasLink) {
                    _pendingLinkClick = true;
                    _multiClickSelectionPending = false;
                    _multiClickDragKind = 0;
                    _clickCount = 0;
                    return;
                  }
                }
                _pendingLinkClick = false;
                if (widget.pane.state == 'connecting' ||
                    widget.pane.state == 'authenticating') {
                  return;
                }
                if (HardwareKeyboard.instance.isShiftPressed && _hasActiveLocalSelection) {
                  _clickCount = 0;
                  _multiClickDragKind = 0;
                  _multiClickSelectionPending = true;
                  _markLocalSelectionActive();
                  final ver = _selectionVersion;
                  final sid = widget.pane.sessionId;
                  unawaited(
                    widget.controller
                        .extendSelection(sid, row, col, coalesce: false)
                        .then((selected) {
                      if (!selected && mounted && _selectionVersion == ver) {
                        _hasLocalSelection = false;
                        _localSelectionCopied = false;
                        _multiClickSelectionPending = false;
                      }
                    }),
                  );
                  return;
                }
                final count = _advanceClickCount(row, col);
                if (count == 1) {
                  _multiClickSelectionPending = false;
                  _multiClickDragKind = 0;
                  _clearLocalSelection();
                } else if (count == 2) {
                  _multiClickSelectionPending = true;
                  _multiClickDragKind = 2;
                  _markLocalSelectionActive();
                  final ver = _selectionVersion;
                  final sid = widget.pane.sessionId;
                  unawaited(
                    widget.controller.selectTerminalWord(sid, row, col).then((selected) {
                      if (!selected && mounted && _selectionVersion == ver) {
                        _hasLocalSelection = false;
                        _localSelectionCopied = false;
                        _multiClickSelectionPending = false;
                        _multiClickDragKind = 0;
                      }
                    }),
                  );
                } else {
                  _multiClickSelectionPending = true;
                  _multiClickDragKind = 3;
                  _markLocalSelectionActive();
                  unawaited(widget.controller.selectTerminalLine(widget.pane.sessionId, row));
                }
              },
              onTapUp: (details) {
                if (_blockLocalMouseGesture(details.kind)) {
                  if (_reportedMouseButtons.isEmpty && _absorbedSelectionPointer == null) {
                    _reportedMouseGesture = false;
                  }
                  return;
                }
                final isTouch = details.kind == PointerDeviceKind.touch;
                final (row, col) = _posToCell(details.localPosition);
                if (isTouch) {
                  if (widget.touchSelectMode) {
                    final count = _advanceClickCount(row, col);
                    if (count == 1) {
                      _clearLocalSelection();
                    } else if (count == 2) {
                      _markLocalSelectionActive();
                      final ver = _selectionVersion;
                      final sid = widget.pane.sessionId;
                      final autoCopy = widget.controller.preferences.terminalCopyMode ==
                          TerminalCopyMode.selectToCopy;
                      unawaited(
                        widget.controller.selectTerminalWord(sid, row, col).then((selected) {
                          if (!mounted || _selectionVersion != ver) return;
                          if (!selected) {
                            _hasLocalSelection = false;
                            _localSelectionCopied = false;
                            return;
                          }
                          if (autoCopy) {
                            OrbitMotion.triggerHaptic(OrbitHaptic.light);
                            unawaited(
                              _handleCopy(
                                allowOsc52Fallback: false,
                                isWordAutoCopy: true,
                                expectedSelectionVersion: ver,
                              ),
                            );
                          }
                        }),
                      );
                    } else {
                      _markLocalSelectionActive();
                      final ver = _selectionVersion;
                      unawaited(widget.controller.selectTerminalLine(widget.pane.sessionId, row));
                      if (widget.controller.preferences.terminalCopyMode ==
                          TerminalCopyMode.selectToCopy) {
                        OrbitMotion.triggerHaptic(OrbitHaptic.light);
                        unawaited(
                          _handleCopy(
                            allowOsc52Fallback: false,
                            isLineAutoCopy: true,
                            expectedSelectionVersion: ver,
                          ),
                        );
                      }
                    }
                    return;
                  }
                  if (widget.controller.preferences.terminalLinkSniffing) {
                    final snap = _snapshot;
                    final hasLink = snap != null &&
                        (hasExplicitHyperlinkAt(snap, row, col) ||
                            detectLinkAt(snap, row, col) != null);
                    if (hasLink) {
                      OrbitMotion.triggerHaptic(OrbitHaptic.selection);
                      unawaited(_openLinkAt(details.localPosition));
                      return;
                    }
                  }
                  if (isMobilePlatform) {
                    showKeyboard();
                  } else {
                    focusTerminal();
                  }
                  _clearLocalSelection();
                  return;
                }
                if (_pendingLinkClick) {
                  _pendingLinkClick = false;
                  unawaited(_openLinkAt(details.localPosition));
                  return;
                }
                final multiKind = _multiClickDragKind;
                _multiClickDragKind = 0;
                if (_multiClickSelectionPending) {
                  _multiClickSelectionPending = false;
                  if (widget.controller.preferences.terminalCopyMode ==
                      TerminalCopyMode.selectToCopy) {
                    unawaited(
                      _handleCopy(
                        allowOsc52Fallback: false,
                        isWordAutoCopy: multiKind == 2,
                        isLineAutoCopy: multiKind == 3,
                        expectedSelectionVersion: _selectionVersion,
                      ),
                    );
                  }
                }
              },
              onTapCancel: () {
                _pendingLinkClick = false;
                _multiClickSelectionPending = false;
                if (_reportedMouseButtons.isEmpty && _absorbedSelectionPointer == null) {
                  _reportedMouseGesture = false;
                }
              },
              onSecondaryTapDown: widget.onSecondaryTapDown == null
                  ? null
                  : (details) {
                      if (_hasActiveLocalSelection &&
                          _isDesktopPointer(details.kind) &&
                          _reportedMouseButtons.isEmpty &&
                          _absorbedSelectionPointer == null) {
                        widget.onRequestFocus();
                        widget.onSecondaryTapDown!(details);
                        return;
                      }
                      if (_blockLocalMouseGesture(details.kind)) return;
                      widget.onRequestFocus();
                      widget.onSecondaryTapDown!(details);
                    },
              onLongPressStart: widget.onSecondaryTapDown == null
                  ? null
                  : (details) {
                      if (_reportedMouseButtons.isNotEmpty ||
                          _absorbedSelectionPointer != null ||
                          _reportedMouseGesture ||
                          _blockLocalMouseGesture(_lastPointerDownKind)) {
                        return;
                      }
                      widget.onRequestFocus();
                      widget.onSecondaryTapDown!(
                        TapDownDetails(
                          globalPosition: details.globalPosition,
                          localPosition: details.localPosition,
                        ),
                      );
                    },
              onPanStart: (details) {
                _pendingLinkClick = false;
                _multiClickSelectionPending = false;
                final isTouch = details.kind == PointerDeviceKind.touch;
                if (!isTouch && _blockLocalMouseGesture(details.kind)) {
                  _multiClickDragKind = 0;
                  return;
                }
                if (isTouch && !widget.touchSelectMode) {
                  _multiClickDragKind = 0;
                  _touchScrolling = true;
                  _touchScrollAccum = 0.0;
                  _draggingSelection = false;
                  _dragAnchorSent = false;
                  _dragExtendingMultiClick = false;
                  _dragSelectionUpdated = false;
                  _draggingTouchSelection = false;
                  return;
                }
                if (widget.pane.state == 'connecting' ||
                    widget.pane.state == 'authenticating') {
                  _multiClickDragKind = 0;
                  return;
                }
                widget.onRequestFocus();
                if (!isTouch) {
                  _focusNode.requestFocus();
                }
                final (startR, startC) = _pointerDownCell ?? _posToCell(details.localPosition);
                final (curR, curC) = _posToCell(details.localPosition);
                _lastDragLocalPos = details.localPosition;
                _selStartRow = startR;
                _selStartCol = startC;
                _selLastRow = curR;
                _selLastCol = curC;
                _draggingSelection = true;
                _draggingTouchSelection = isTouch;
                _touchScrolling = false;

                if (!isTouch && _multiClickDragKind >= 2 && _hasLocalSelection) {
                  _dragAnchorSent = true;
                  _dragExtendingMultiClick = true;
                  _dragSelectionUpdated = true;
                  _markLocalSelectionActive();
                  unawaited(
                    widget.controller.extendSelection(widget.pane.sessionId, curR, curC),
                  );
                  _updateEdgeAutoScroll(details.localPosition);
                  return;
                }

                // If the user started dragging immediately on click 2 or click 3
                // (before TapGestureRecognizer's 100ms kPressTimeout fired onTapDown),
                // promote this drag to word-by-word or line-by-line selection.
                if (!isTouch && _multiClickDragKind == 0 && _clickCount >= 1) {
                  final now = DateTime.now().microsecondsSinceEpoch;
                  final prev = _lastClickCell;
                  final sameSpot =
                      prev != null && prev.$1 == startR && (prev.$2 - startC).abs() <= 1;
                  if (sameSpot && (now - _lastClickMicros) <= _multiClickWindowMicros) {
                    final promotedKind = _clickCount == 1 ? 2 : 3;
                    _clickCount = promotedKind;
                    _lastClickMicros = now;
                    _multiClickDragKind = promotedKind;
                    _dragAnchorSent = true;
                    _dragExtendingMultiClick = true;
                    _dragSelectionUpdated = true;
                    _markLocalSelectionActive();
                    final sid = widget.pane.sessionId;
                    final ver = _selectionVersion;
                    if (promotedKind == 2) {
                      unawaited(
                        widget.controller.selectTerminalWord(sid, startR, startC).then((selected) async {
                          if (!mounted || widget.pane.sessionId != sid) return;
                          if (!selected) {
                            if (_draggingSelection && _dragExtendingMultiClick) {
                              // Blank start cell: fall back to normal character drag.
                              _dragExtendingMultiClick = false;
                              _multiClickDragKind = 0;
                              await widget.controller.setSelection(
                                sid,
                                startR,
                                startC,
                                _selLastRow ?? curR,
                                _selLastCol ?? curC,
                              );
                            } else if (_selectionVersion == ver) {
                              _hasLocalSelection = false;
                              _localSelectionCopied = false;
                            }
                            return;
                          }
                          if (_selectionVersion == ver) {
                            await widget.controller.extendSelection(sid, curR, curC);
                          }
                        }),
                      );
                    } else {
                      unawaited(
                        widget.controller.selectTerminalLine(sid, startR).then((_) async {
                          if (mounted && widget.pane.sessionId == sid && _selectionVersion == ver) {
                            await widget.controller.extendSelection(sid, curR, curC);
                          }
                        }),
                      );
                    }
                    _updateEdgeAutoScroll(details.localPosition);
                    return;
                  }
                }

                _multiClickDragKind = 0;
                _dragExtendingMultiClick = false;
                final movedEnough = isTouch ||
                    _exceedsDragThreshold(details.localPosition, startR, startC, curR, curC);
                if (movedEnough) {
                  _dragAnchorSent = true;
                  _dragSelectionUpdated = true;
                  _markLocalSelectionActive();
                  unawaited(
                    widget.controller.setSelection(
                      widget.pane.sessionId,
                      startR,
                      startC,
                      curR,
                      curC,
                    ),
                  );
                  _updateEdgeAutoScroll(details.localPosition);
                } else {
                  _dragAnchorSent = false;
                  _dragSelectionUpdated = false;
                }
              },
              onPanUpdate: (details) {
                if (_reportedMouseButtons.isNotEmpty ||
                    _absorbedSelectionPointer != null ||
                    _reportedMouseGesture) {
                  return;
                }
                if (_touchScrolling) {
                  _touchScrollAccum += details.delta.dy;
                  final lines = (_touchScrollAccum / _cellHeight).truncate();
                  if (lines != 0) {
                    _touchScrollAccum -= lines * _cellHeight;
                    unawaited(widget.controller.scrollTerminal(widget.pane.sessionId, lines));
                  }
                  return;
                }
                if (!_draggingSelection || _selStartRow == null || _selStartCol == null) return;
                _lastDragLocalPos = details.localPosition;
                final (r, col) = _posToCell(details.localPosition);
                if (!_dragAnchorSent) {
                  final movedEnough = _exceedsDragThreshold(
                    details.localPosition,
                    _selStartRow!,
                    _selStartCol!,
                    r,
                    col,
                  );
                  if (!movedEnough) return;
                  _dragAnchorSent = true;
                  _selLastRow = r;
                  _selLastCol = col;
                  _dragSelectionUpdated = true;
                  _markLocalSelectionActive();
                  unawaited(
                    widget.controller.setSelection(
                      widget.pane.sessionId,
                      _selStartRow!,
                      _selStartCol!,
                      r,
                      col,
                    ),
                  );
                  _updateEdgeAutoScroll(details.localPosition);
                  return;
                }
                _updateEdgeAutoScroll(details.localPosition);
                if (r == _selLastRow && col == _selLastCol) return;
                _selLastRow = r;
                _selLastCol = col;
                _dragSelectionUpdated = true;
                _markLocalSelectionActive();
                unawaited(
                  widget.controller.extendSelection(widget.pane.sessionId, r, col),
                );
              },
              onPanEnd: (_) {
                _stopEdgeAutoScroll();
                if (_reportedMouseButtons.isNotEmpty ||
                    _absorbedSelectionPointer != null ||
                    _reportedMouseGesture) {
                  if (_reportedMouseButtons.isEmpty && _absorbedSelectionPointer == null) {
                    _reportedMouseGesture = false;
                  }
                  _multiClickDragKind = 0;
                  return;
                }
                if (_touchScrolling) {
                  _touchScrolling = false;
                  _touchScrollAccum = 0.0;
                  _multiClickDragKind = 0;
                  return;
                }
                final shouldCopy = _draggingSelection &&
                    _dragAnchorSent &&
                    _dragSelectionUpdated &&
                    widget.controller.preferences.terminalCopyMode == TerminalCopyMode.selectToCopy;
                final wasTouch = _draggingTouchSelection;
                final wasLineDrag = _dragExtendingMultiClick && _multiClickDragKind == 3;
                final copyVer = _selectionVersion;
                _draggingSelection = false;
                _dragAnchorSent = false;
                _dragExtendingMultiClick = false;
                _dragSelectionUpdated = false;
                _draggingTouchSelection = false;
                _multiClickDragKind = 0;
                _lastDragLocalPos = null;
                if (shouldCopy) {
                  if (wasTouch) OrbitMotion.triggerHaptic(OrbitHaptic.light);
                  unawaited(
                    _handleCopy(
                      allowOsc52Fallback: false,
                      isLineAutoCopy: wasLineDrag,
                      expectedSelectionVersion: copyVer,
                    ),
                  );
                }
              },
              onPanCancel: () {
                _stopEdgeAutoScroll();
                if (_reportedMouseButtons.isEmpty && _absorbedSelectionPointer == null) {
                  _reportedMouseGesture = false;
                }
                _touchScrolling = false;
                _touchScrollAccum = 0.0;
                _draggingSelection = false;
                _dragAnchorSent = false;
                _dragExtendingMultiClick = false;
                _dragSelectionUpdated = false;
                _draggingTouchSelection = false;
                _multiClickDragKind = 0;
                _lastDragLocalPos = null;
              },
              child: Container(
                color: background,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: RepaintBoundary(
                        child: CustomPaint(
                          willChange: true,
                          painter: TerminalCanvasPainter(
                            repaint: _paintTick,
                            getSnapshot: () => _snapshot,
                            layout: glyphLayout,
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
                    Positioned.fill(
                      child: RepaintBoundary(
                        child: CustomPaint(
                          painter: _TerminalOverlayPainter(
                            repaint: _overlayTick,
                            getSnapshot: () => _snapshot,
                            getHoveredLink: () => _hoveredLink,
                            getVisibleLinks: () => _visibleLinks,
                            isLinkModifierActive: () => _linkModifierPressed,
                            atlas: _atlas,
                            paragraphs: _paragraphs,
                            cellWidth: _cellWidth,
                            cellHeight: _cellHeight,
                            dpr: glyphLayout.spec.devicePixelRatio,
                            focused: _focusNode.hasFocus,
                            cursorColor: cursor,
                            defaultBg: background,
                            linkColor: linkColor,
                          ),
                        ),
                      ),
                    ),
                    // Desktop hover preview pill for sniffed terminal links.
                    if (_hoveredLink != null && widget.controller.preferences.terminalLinkSniffing)
                      Positioned(
                        left: 10,
                        top: (_snapshot != null &&
                                _hoveredLink!.spans.any((s) => s.row >= _snapshot!.rows - 2))
                            ? 8
                            : null,
                        bottom: (_snapshot != null &&
                                _hoveredLink!.spans.any((s) => s.row >= _snapshot!.rows - 2))
                            ? null
                            : 8,
                        child: IgnorePointer(
                          child: Container(
                            constraints: BoxConstraints(
                              maxWidth: (constraints.maxWidth - 20).clamp(160.0, 480.0),
                            ),
                            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                            decoration: BoxDecoration(
                              color: c.surface1.withValues(alpha: 0.96),
                              borderRadius: BorderRadius.circular(5),
                              border: Border.all(
                                color: _linkModifierPressed ? c.accentPrimary : c.borderControl,
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Colors.black54,
                                  blurRadius: 10,
                                  offset: Offset(0, 3),
                                ),
                              ],
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  LucideIcons.externalLink,
                                  size: 12,
                                  color: _linkModifierPressed ? c.accentPrimary : c.textSecondary,
                                ),
                                const SizedBox(width: 6),
                                Flexible(
                                  child: Text(
                                    _hoveredLink!.url,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: c.textPrimary,
                                      fontSize: 11.5,
                                      fontFamily: 'JetBrains Mono',
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  '${(_snapshot?.mouseReport ?? false) && !widget.localSelectMode ? 'Shift + ' : ''}${widget.controller.strings.t(
                                    Platform.isMacOS
                                        ? 'terminal.linkHintMac'
                                        : 'terminal.linkHintDesktop',
                                  )}',
                                  style: TextStyle(
                                    color: _linkModifierPressed ? c.accentPrimary : c.textMuted,
                                    fontSize: 10.5,
                                    fontWeight:
                                        _linkModifierPressed ? FontWeight.w600 : FontWeight.w400,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    // Inline IME composing preview anchored on the terminal cursor and clamped to viewport bounds.
                    if (_composingText.isNotEmpty && _snapshot != null)
                      ...() {
                        final snap = _snapshot!;
                        final maxRow = snap.rows > 0 ? snap.rows - 1 : 0;
                        final maxLeft = (constraints.maxWidth - 48.0).clamp(8.0, double.infinity);
                        final maxTop =
                            (constraints.maxHeight - _cellHeight - 6.0).clamp(6.0, double.infinity);
                        final previewLeft =
                            ((snap.cursorCol.clamp(0, snap.cols) * _cellWidth) + 8.0)
                                .clamp(8.0, maxLeft);
                        final previewTop =
                            ((snap.cursorRow.clamp(0, maxRow) * _cellHeight) + 6.0)
                                .clamp(6.0, maxTop);
                        final previewMaxWidth =
                            (constraints.maxWidth - previewLeft - 8.0).clamp(40.0, double.infinity);
                        return [
                          Positioned(
                            left: previewLeft,
                            top: previewTop,
                            child: IgnorePointer(
                              child: Container(
                                constraints: BoxConstraints(maxWidth: previewMaxWidth),
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                decoration: BoxDecoration(
                                  color: c.surface2,
                                  border: Border(
                                    bottom: BorderSide(color: c.accentPrimary, width: 1.5),
                                  ),
                                ),
                                child: Text(
                                  _composingText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: c.textPrimary,
                                    fontSize: widget.controller.preferences.terminalFontSize,
                                    fontFamily: glyphLayout.fontFamily,
                                    fontFamilyFallback: glyphLayout.fontFallback,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ];
                      }(),
                  ],
                ),
              ),
            ),
            ),
          ),
        ),
        ),
            ),
            // Floating bottom-right action pills (OSC 52 manual-copy prompt + scroll-to-bottom),
            // placed outside the terminal Listener/GestureDetector so clicks never leak to tmux.
            Positioned(
              right: 14,
              bottom: 12,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  ValueListenableBuilder<String?>(
                    valueListenable: widget.pane.pendingOsc52Text,
                    builder: (context, pendingText, _) {
                      if (pendingText == null || pendingText.isEmpty) {
                        return const SizedBox.shrink();
                      }
                      final s = widget.controller.strings;
                      final shortcut = Platform.isMacOS ? '⌘C' : 'Ctrl+Shift+C';
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Container(
                          decoration: BoxDecoration(
                            color: c.surface1.withValues(alpha: 0.96),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(color: c.accentPrimaryRing),
                            boxShadow: const [
                              BoxShadow(
                                color: Colors.black54,
                                blurRadius: 12,
                                offset: Offset(0, 4),
                              ),
                            ],
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              OrbitPressable(
                                pressScale: 0.97,
                                haptic: OrbitHaptic.selection,
                                onTap: () {
                                  unawaited(
                                    widget.controller.copyPendingOsc52(widget.pane),
                                  );
                                  if (!isMobilePlatform) focusTerminal();
                                },
                                builder: (context, hovered, _) => AnimatedContainer(
                                  duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                                  curve: OrbitMotion.out,
                                  padding: const EdgeInsets.only(
                                    left: 10,
                                    right: 6,
                                    top: 5.5,
                                    bottom: 5.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: hovered
                                        ? c.surface2.withValues(alpha: 0.98)
                                        : Colors.transparent,
                                    borderRadius: const BorderRadius.horizontal(
                                      left: Radius.circular(999),
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        LucideIcons.copy,
                                        size: 12.5,
                                        color: c.accentPrimary,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        '${s.t('terminal.osc52Ready')} (${pendingText.length})',
                                        style: TextStyle(
                                          color: c.textPrimary,
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        shortcut,
                                        style: TextStyle(
                                          color: c.accentPrimaryHover,
                                          fontSize: 10.5,
                                          fontFamily: 'JetBrains Mono',
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              Tooltip(
                                message: s.t('terminal.osc52Dismiss'),
                                child: InkWell(
                                  onTap: () {
                                    widget.controller.dismissPendingOsc52(widget.pane);
                                    if (!isMobilePlatform) focusTerminal();
                                  },
                                  borderRadius: const BorderRadius.horizontal(
                                    right: Radius.circular(999),
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.only(
                                      left: 4,
                                      right: 8,
                                      top: 5.5,
                                      bottom: 5.5,
                                    ),
                                    child: Icon(
                                      LucideIcons.x,
                                      size: 12,
                                      color: c.textMuted,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                  ValueListenableBuilder<int>(
                    valueListenable: _scrollbackOffset,
                    builder: (context, offset, _) {
                      if (offset <= 0) return const SizedBox.shrink();
                      return OrbitPressable(
                        pressScale: 0.96,
                        haptic: OrbitHaptic.selection,
                        onTap: () {
                          unawaited(
                            widget.controller.scrollTerminalToBottom(widget.pane.sessionId),
                          );
                          if (!isMobilePlatform) focusTerminal();
                        },
                        builder: (context, hovered, _) => AnimatedContainer(
                          duration: OrbitMotion.durationOf(context, OrbitMotion.fast),
                          curve: OrbitMotion.out,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5.5),
                          decoration: BoxDecoration(
                            color: hovered
                                ? c.surface2.withValues(alpha: 0.98)
                                : c.surface1.withValues(alpha: 0.94),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: hovered ? c.accentPrimary : c.accentPrimaryRing,
                            ),
                            boxShadow: const [
                              BoxShadow(
                                color: Colors.black54,
                                blurRadius: 12,
                                offset: Offset(0, 4),
                              ),
                            ],
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                LucideIcons.arrowDownToLine,
                                size: 13,
                                color: c.accentPrimary,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                widget.controller.strings.t('terminal.scrollToBottom'),
                                style: TextStyle(
                                  color: c.textPrimary,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '↑$offset',
                                style: TextStyle(
                                  color: c.accentPrimaryHover,
                                  fontSize: 10.5,
                                  fontFamily: 'JetBrains Mono',
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
    final snapForCursor = _snapshot;
    final remoteMouseCursor = (snapForCursor?.mouseReport ?? false) &&
        !_bypassRemoteMouse &&
        !(snapForCursor != null && _hasLocalTmuxSelectableSurface(snapForCursor));
    return SelectionContainer.disabled(
      child: MouseRegion(
        cursor: remoteMouseCursor
            ? SystemMouseCursors.basic
            : showClickableCursor
                ? SystemMouseCursors.click
                : SystemMouseCursors.text,
        onHover: (event) {
          if (!widget.controller.preferences.terminalLinkSniffing) return;
          final (row, col) = _posToCell(event.localPosition);
          _refreshHoverLink(row, col);
        },
        onExit: (event) {
          _reportedMouseCells.remove(event.pointer);
          _lastPointerHoverCell = null;
          if (_hoveredLink != null || _hoveredCell != null) {
            _clearHoverLinkState();
            if (mounted) setState(() {});
          }
        },
        child: viewport,
      ),
    );
  }
}

final class QuadBatch {
  QuadBatch(int initialQuads) {
    _growTo(initialQuads);
  }

  static const int _maxQuadsPerChunk = 16380;

  late Float32List _positions;
  late Int32List _colors;
  late Uint16List _indices;
  int _cap = 0;
  int count = 0;
  final Paint _paint = Paint();

  void _growTo(int targetCap) {
    final nextCap = targetCap.clamp(64, _maxQuadsPerChunk);
    if (nextCap <= _cap) return;
    final nextPos = Float32List(nextCap * 8);
    final nextCol = Int32List(nextCap * 4);
    final nextIdx = Uint16List(nextCap * 6);
    if (count > 0) {
      nextPos.setRange(0, count * 8, _positions);
      nextCol.setRange(0, count * 4, _colors);
    }
    for (var q = 0; q < nextCap; q++) {
      final vi = q * 4;
      final ii = q * 6;
      nextIdx[ii] = vi;
      nextIdx[ii + 1] = vi + 1;
      nextIdx[ii + 2] = vi + 2;
      nextIdx[ii + 3] = vi;
      nextIdx[ii + 4] = vi + 2;
      nextIdx[ii + 5] = vi + 3;
    }
    _positions = nextPos;
    _colors = nextCol;
    _indices = nextIdx;
    _cap = nextCap;
  }

  @pragma('vm:prefer-inline')
  void addRect(Canvas canvas, double l, double t, double r, double b, int argb, {required bool batched}) {
    if (count >= _cap) {
      if (_cap >= _maxQuadsPerChunk) {
        flush(canvas, batched: batched);
      } else {
        _growTo(_cap * 2);
      }
    }
    final p = count << 3;
    _positions[p] = l;
    _positions[p + 1] = t;
    _positions[p + 2] = r;
    _positions[p + 3] = t;
    _positions[p + 4] = r;
    _positions[p + 5] = b;
    _positions[p + 6] = l;
    _positions[p + 7] = b;

    final c = count << 2;
    _colors[c] = argb;
    _colors[c + 1] = argb;
    _colors[c + 2] = argb;
    _colors[c + 3] = argb;
    count++;
  }

  void flush(Canvas canvas, {required bool batched}) {
    final n = count;
    if (n == 0) return;
    count = 0;
    if (!batched || n == 1) {
      for (var i = 0; i < n; i++) {
        final p = i << 3;
        _paint.color = Color(_colors[i << 2]);
        canvas.drawRect(
          Rect.fromLTRB(_positions[p], _positions[p + 1], _positions[p + 4], _positions[p + 5]),
          _paint,
        );
      }
      return;
    }
    final vertices = ui.Vertices.raw(
      VertexMode.triangles,
      Float32List.sublistView(_positions, 0, n << 3),
      colors: Int32List.sublistView(_colors, 0, n << 2),
      indices: Uint16List.sublistView(_indices, 0, n * 6),
    );
    canvas.drawVertices(vertices, BlendMode.src, _paint);
    vertices.dispose();
  }
}

final class SpritePageBatch {
  SpritePageBatch(int initialCap) {
    _growTo(initialCap);
  }

  late Float32List transforms;
  late Float32List rects;
  late Int32List colors;
  int _cap = 0;
  int count = 0;

  void _growTo(int nextCap) {
    final nextT = Float32List(nextCap << 2);
    final nextR = Float32List(nextCap << 2);
    final nextC = Int32List(nextCap);
    if (count > 0) {
      nextT.setRange(0, count << 2, transforms);
      nextR.setRange(0, count << 2, rects);
      nextC.setRange(0, count, colors);
    }
    transforms = nextT;
    rects = nextR;
    colors = nextC;
    _cap = nextCap;
  }

  @pragma('vm:prefer-inline')
  void add(double scale, double x, double y, GlyphSprite sp, int fgArgb) {
    if (count >= _cap) {
      _growTo(_cap << 1);
    }
    final i4 = count << 2;
    transforms[i4] = scale;
    transforms[i4 + 1] = 0.0;
    transforms[i4 + 2] = x;
    transforms[i4 + 3] = y;
    rects[i4] = sp.srcLeft;
    rects[i4 + 1] = sp.srcTop;
    rects[i4 + 2] = sp.srcRight;
    rects[i4 + 3] = sp.srcBottom;
    colors[count] = fgArgb;
    count++;
  }

  void flush(Canvas canvas, ui.Image atlasImage, Paint paint, {required bool tinted}) {
    final n = count;
    if (n == 0) return;
    count = 0;
    canvas.drawRawAtlas(
      atlasImage,
      Float32List.sublistView(transforms, 0, n << 2),
      Float32List.sublistView(rects, 0, n << 2),
      tinted ? Int32List.sublistView(colors, 0, n) : null,
      tinted ? BlendMode.modulate : null,
      null,
      paint,
    );
  }
}

final class TerminalPaintBuffers {
  final QuadBatch bgQuads = QuadBatch(256);
  final QuadBatch decoQuads = QuadBatch(128);
  late final List<SpritePageBatch> tintedPages = List<SpritePageBatch>.generate(
    TerminalGlyphAtlas.maxPages,
    (i) => SpritePageBatch(i == 0 ? 4096 : 1024),
    growable: false,
  );
  late final List<SpritePageBatch?> colorPages =
      List<SpritePageBatch?>.filled(TerminalGlyphAtlas.maxPages, null, growable: false);
  // Glyphs in TerminalGlyphAtlas are baked at exact physical-pixel size and placed on
  // physical-pixel-snapped coordinates, so FilterQuality.none fetches 1:1 texels crisply
  // with 4x lower texture bandwidth and zero bilinear blur.
  final Paint atlasPaint = Paint()..filterQuality = FilterQuality.none;

  void resetGlyphCounts() {
    for (var i = 0; i < TerminalGlyphAtlas.maxPages; i++) {
      tintedPages[i].count = 0;
      colorPages[i]?.count = 0;
    }
  }
}

/// Bounded cache for individual glyphs and operator runs in the direct drawing path.
final class TerminalParagraphs {
  TerminalParagraphs(this.layout);

  static const _capacity = 2048;
  final TerminalGlyphLayout layout;
  final _cache = <(Object, int, int), (ui.Paragraph, double)>{};

  void draw(Canvas canvas, Object glyph, int flags, int color, double x, double y, double spanWidth) {
    final style = flags & (ViewportSnapshot.flagBold | ViewportSnapshot.flagItalic);
    final key = (glyph, style, color);
    var entry = _cache.remove(key);
    if (entry == null) {
      if (_cache.length == _capacity) {
        _cache.remove(_cache.keys.first)!.$1.dispose();
      }
      final text = glyph is int ? String.fromCharCode(glyph) : glyph as String;
      final paragraph = layout.layoutParagraph(text, style, color: Color(color));
      entry = (paragraph, paragraph.maxIntrinsicWidth);
    }
    _cache[key] = entry;
    TerminalGlyphLayout.drawParagraph(canvas, entry.$1, x, y, entry.$2, spanWidth);
  }

  void dispose() {
    for (final (paragraph, _) in _cache.values) {
      paragraph.dispose();
    }
    _cache.clear();
  }
}

// Keep recorded text for eight-row bands while the terminal sends sparse updates.
class RowPictures {
  static const bandHeight = ViewportSnapshot.rowsPerDamageByte;
  final pictures = <ui.Picture>[];
  int generation = 0;
  int? background;

  void advanceCursor(int base, int next) {
    if (generation == base) generation = next;
  }

  void clear() {
    for (final picture in pictures) {
      picture.dispose();
    }
    pictures.clear();
    generation = 0;
  }
}

class TerminalCanvasPainter extends CustomPainter {
  TerminalCanvasPainter({
    required Listenable repaint,
    required this.getSnapshot,
    required this.layout,
    required this.atlas,
    required this.paragraphs,
    required this.batches,
    required this.cellWidth,
    required this.cellHeight,
    required this.rowPictures,
    required this.defaultBg,
  }) : super(repaint: repaint);

  final ViewportSnapshot? Function() getSnapshot;
  final TerminalGlyphLayout layout;
  final TerminalGlyphAtlas? atlas;
  final TerminalParagraphs? paragraphs;
  final TerminalPaintBuffers batches;
  final double cellWidth;
  final double cellHeight;
  final RowPictures rowPictures;
  final Color defaultBg;

  static final Uint8List _operatorLut = () {
    final lut = Uint8List(128);
    for (final unit in r'!#$%&*+-./:<=>?@\^_|~'.codeUnits) {
      lut[unit] = 1;
    }
    return lut;
  }();

  @pragma('vm:prefer-inline')
  static bool _operator(int cp) => cp > 0x20 && cp < 0x7f && _operatorLut[cp] != 0;

  static const double _padX = 8.0;
  static const double _padY = 6.0;

  @override
  void paint(Canvas canvas, Size size) {
    final bgPaint = Paint()..color = defaultBg;
    canvas.drawRect(Offset.zero & size, bgPaint);

    final snap = getSnapshot();
    if (snap == null || snap.cols == 0 || snap.rows == 0) return;

    if (snap.prefersFullPaint) {
      rowPictures.clear();
      _paintRows(canvas, snap, 0, snap.rows);
      return;
    }
    final bandCount = snap.damageBandCount;
    final reuse = rowPictures.pictures.length == bandCount &&
        rowPictures.background == defaultBg.toARGB32() &&
        (rowPictures.generation == snap.damageBase || rowPictures.generation == snap.generation);
    if (!reuse) rowPictures.clear();
    for (var band = 0; band < bandCount; band++) {
      final first = band * RowPictures.bandHeight;
      final end = (first + RowPictures.bandHeight).clamp(0, snap.rows);
      if (!reuse || (rowPictures.generation != snap.generation && snap.bandChanged(band))) {
        final recorder = ui.PictureRecorder();
        _paintRows(Canvas(recorder), snap, first, end);
        final picture = recorder.endRecording();
        if (reuse) {
          rowPictures.pictures[band].dispose();
          rowPictures.pictures[band] = picture;
        } else {
          rowPictures.pictures.add(picture);
        }
      }
      canvas.drawPicture(rowPictures.pictures[band]);
    }
    rowPictures.generation = snap.generation;
    rowPictures.background = defaultBg.toARGB32();
  }

  void _paintRows(Canvas canvas, ViewportSnapshot snap, int firstRow, int endRow) {
    final atlas = this.atlas;
    final batched = atlas != null;
    final bgQuads = batches.bgQuads;
    final decoQuads = batches.decoQuads;
    if (batched) batches.resetGlyphCounts();
    final tintedPages = batched ? batches.tintedPages : null;
    final colorPages = batched ? batches.colorPages : null;

    final defaultBgValue = defaultBg.toARGB32();
    final cols = snap.cols;
    final dpr = layout.spec.devicePixelRatio;
    final scale = atlas?.scaleToLogical ?? 1.0;
    final ligatures = layout.spec.ligatures;

    // Pass 1: Coalesce horizontal background runs snapped to the physical-pixel
    // cell grid so adjacent cells share exact edges without subpixel seams or bleed.
    for (var row = firstRow; row < endRow; row++) {
      final y = ((_padY + row * cellHeight) * dpr).roundToDouble() / dpr;
      final yBottom = ((_padY + (row + 1) * cellHeight) * dpr).roundToDouble() / dpr;
      final rowBase = row * cols;
      var runStart = -1;
      var runColor = defaultBgValue;
      for (var col = 0; col < cols; col++) {
        final bg = snap.bgArgbAt(rowBase + col);
        if (bg != runColor) {
          if (runStart >= 0 && runColor != defaultBgValue) {
            final x0 = ((_padX + runStart * cellWidth) * dpr).roundToDouble() / dpr;
            final x1 = ((_padX + col * cellWidth) * dpr).roundToDouble() / dpr;
            bgQuads.addRect(canvas, x0, y, x1, yBottom, runColor, batched: batched);
          }
          runStart = bg == defaultBgValue ? -1 : col;
          runColor = bg;
        }
      }
      if (runStart >= 0 && runColor != defaultBgValue) {
        final x0 = ((_padX + runStart * cellWidth) * dpr).roundToDouble() / dpr;
        final x1 = ((_padX + cols * cellWidth) * dpr).roundToDouble() / dpr;
        bgQuads.addRect(canvas, x0, y, x1, yBottom, runColor, batched: batched);
      }
    }
    bgQuads.flush(canvas, batched: batched);

    // Submit queued sprites before an atlas page index can be reused.
    var anyColorSprite = false;
    void flushGlyphs() {
      if (atlas == null) return;
      atlas.flushPending();

      final pageCount = atlas.pageCount;
      final atlasPaint = batches.atlasPaint;
      for (var p = 0; p < pageCount; p++) {
        final pageImg = atlas.pageImage(p);
        if (pageImg == null) continue;
        if (tintedPages![p].count > 0) {
          tintedPages[p].flush(canvas, pageImg, atlasPaint, tinted: true);
        }
        if (anyColorSprite) {
          final colorBatch = colorPages![p];
          if (colorBatch != null && colorBatch.count > 0) {
            colorBatch.flush(canvas, pageImg, atlasPaint, tinted: false);
          }
        }
      }
    }

    void emitBlockQuad(double l, double t, double r, double b, int color) {
      decoQuads.addRect(canvas, l, t, r, b, color, batched: batched);
    }

    List<(int cp, double x0, double y0, double x1, double y1, int fg)>? boxPaths;

    var row = firstRow;
    while (row < endRow) {
      final rawY = _padY + row * cellHeight;
      final snappedY = (rawY * dpr).roundToDouble() / dpr;
      final snappedY1 = ((_padY + (row + 1) * cellHeight) * dpr).roundToDouble() / dpr;
      final rowBase = row * cols;

      for (var col = 0; col < cols; col++) {
        final idx = rowBase + col;
        final flags = snap.flagsAt(idx);
        if ((flags & ViewportSnapshot.flagWideSpacer) != 0) continue;
        final cp = snap.codepointAt(idx);
        final fg = snap.fgArgbAt(idx);
        final rawX = _padX + col * cellWidth;
        final snappedX = (rawX * dpr).roundToDouble() / dpr;

        if (ligatures &&
            (flags & ~(ViewportSnapshot.flagBold | ViewportSnapshot.flagItalic)) == 0 &&
            _operator(cp)) {
          final background = snap.bgArgbAt(idx);
          var end = col + 1;
          while (end < cols && end - col < 12) {
            final next = rowBase + end;
            if (!_operator(snap.codepointAt(next)) ||
                snap.flagsAt(next) != flags ||
                snap.fgArgbAt(next) != fg ||
                snap.bgArgbAt(next) != background) {
              break;
            }
            end++;
          }
          if (end > col + 1) {
            if (atlas != null) {
              final sp = atlas.resolveOperatorRun(snap, idx, end - col, flags, beforeRecycle: flushGlyphs);
              tintedPages![sp.pageIndex].add(scale, snappedX, snappedY, sp, fg);
            } else {
              final run = String.fromCharCodes([
                for (var i = idx; i < rowBase + end; i++) snap.codepointAt(i),
              ]);
              paragraphs!.draw(canvas, run, flags, fg, snappedX, snappedY, cellWidth * (end - col));
            }
            col = end - 1;
            continue;
          }
        }

        final spanCells = (flags & ViewportSnapshot.flagWide) != 0 ? 2 : 1;
        final spanW = spanCells == 2 ? cellWidth * 2.0 : cellWidth;
        if (cp > 0x20) {
          if (TerminalBlockGlyphs.canPaint(cp)) {
            final snappedX1 = ((_padX + (col + spanCells) * cellWidth) * dpr).roundToDouble() / dpr;
            final handled = TerminalBlockGlyphs.emitRects(
              cp,
              snappedX,
              snappedY,
              snappedX1,
              snappedY1,
              fg,
              snap.bgArgbAt(idx),
              dpr,
              emitBlockQuad,
            );
            if (!handled) {
              (boxPaths ??= []).add((cp, snappedX, snappedY, snappedX1, snappedY1, fg));
            }
          } else if (atlas == null) {
            paragraphs!.draw(canvas, cp, flags, fg, snappedX, snappedY, spanW);
          } else {
            final sp = atlas.resolveCodepoint(cp, flags, beforeRecycle: flushGlyphs);
            if (sp.isColor) {
              final batch = colorPages![sp.pageIndex] ??= SpritePageBatch(64);
              batch.add(scale, snappedX, snappedY, sp, 0xFFFFFFFF);
              anyColorSprite = true;
            } else {
              tintedPages![sp.pageIndex].add(scale, snappedX, snappedY, sp, fg);
            }
          }
        }

        if ((flags & ViewportSnapshot.flagUnderline) != 0) {
          final uy = rawY + cellHeight - 2.0;
          decoQuads.addRect(canvas, rawX, uy - 0.55, rawX + spanW, uy + 0.55, fg, batched: batched);
        }
        if ((flags & ViewportSnapshot.flagStrikeout) != 0) {
          final sy = rawY + cellHeight * 0.52;
          decoQuads.addRect(canvas, rawX, sy - 0.55, rawX + spanW, sy + 0.55, fg, batched: batched);
        }
      }
      row++;
    }

    flushGlyphs();
    decoQuads.flush(canvas, batched: batched);
    if (boxPaths != null) {
      for (final (cp, x0, y0, x1, y1, fg) in boxPaths) {
        TerminalBlockGlyphs.paintPath(canvas, cp, x0, y0, x1, y1, fg, dpr);
      }
    }
  }

  @override
  bool shouldRepaint(covariant TerminalCanvasPainter oldDelegate) =>
      oldDelegate.atlas != atlas ||
      oldDelegate.paragraphs != paragraphs ||
      oldDelegate.defaultBg != defaultBg;
}

class _TerminalOverlayPainter extends CustomPainter {
  _TerminalOverlayPainter({
    required Listenable repaint,
    required this.getSnapshot,
    required this.getHoveredLink,
    required this.getVisibleLinks,
    required this.isLinkModifierActive,
    required this.atlas,
    required this.paragraphs,
    required this.cellWidth,
    required this.cellHeight,
    required this.dpr,
    required this.focused,
    required this.cursorColor,
    required this.defaultBg,
    required this.linkColor,
  }) : super(repaint: repaint);

  final ViewportSnapshot? Function() getSnapshot;
  final TerminalLinkMatch? Function() getHoveredLink;
  final List<TerminalLinkMatch> Function() getVisibleLinks;
  final bool Function() isLinkModifierActive;
  final TerminalGlyphAtlas? atlas;
  final TerminalParagraphs? paragraphs;
  final double cellWidth;
  final double cellHeight;
  final double dpr;
  final bool focused;
  final Color cursorColor;
  final Color defaultBg;
  final Color linkColor;

  @override
  void paint(Canvas canvas, Size size) {
    final snap = getSnapshot();
    if (snap == null) return;
    final rows = snap.rows;
    final cols = snap.cols;
    const padX = TerminalCanvasPainter._padX;
    const padY = TerminalCanvasPainter._padY;

    // Pass 2.5: Subtle underlines for visible links on mobile + active hover link highlight on desktop.
    final visibleLinks = getVisibleLinks();
    if (visibleLinks.isNotEmpty) {
      final subtleLine = Paint()
        ..color = linkColor.withValues(alpha: 0.42)
        ..strokeWidth = 1.0;
      for (final link in visibleLinks) {
        for (final span in link.spans) {
          if (span.row < 0 || span.row >= rows) continue;
          final x0 = padX + span.startCol * cellWidth;
          final x1 = padX + (span.endCol + 1) * cellWidth;
          final y = padY + (span.row + 1) * cellHeight - 1.5;
          canvas.drawLine(Offset(x0, y), Offset(x1, y), subtleLine);
        }
      }
    }

    final hoveredLink = getHoveredLink();
    if (hoveredLink != null) {
      final armed = isLinkModifierActive();
      final underlinePaint = Paint()
        ..color = linkColor.withValues(alpha: armed ? 0.98 : 0.72)
        ..strokeWidth = armed ? 1.6 : 1.2;
      final fillPaint = armed ? (Paint()..color = linkColor.withValues(alpha: 0.14)) : null;
      for (final span in hoveredLink.spans) {
        if (span.row < 0 || span.row >= rows) continue;
        final x0 = padX + span.startCol * cellWidth;
        final x1 = padX + (span.endCol + 1) * cellWidth;
        final top = padY + span.row * cellHeight;
        if (fillPaint != null) {
          canvas.drawRect(Rect.fromLTRB(x0, top, x1, top + cellHeight), fillPaint);
        }
        final y = top + cellHeight - 1.5;
        canvas.drawLine(Offset(x0, y), Offset(x1, y), underlinePaint);
      }
    }

    // Pass 3: Cursor rendering with wide-char sizing, contrast backing, and inverted block glyph.
    if (snap.cursorVisible &&
        snap.cursorRow >= 0 &&
        snap.cursorRow < rows &&
        snap.cursorCol >= 0 &&
        snap.cursorCol < cols) {
      final cellIndex = snap.cursorRow * cols + snap.cursorCol;
      final inBounds = cellIndex >= 0 && cellIndex < snap.cellCount;
      final cellFlags = inBounds ? snap.flagsAt(cellIndex) : 0;
      final cellCp = inBounds ? snap.codepointAt(cellIndex) : 0x20;
      final isWideCell =
          (cellFlags & ViewportSnapshot.flagWide) != 0 && snap.cursorCol + 1 < cols;
      final cursorW = isWideCell ? cellWidth * 2.0 : cellWidth;
      final cx = padX + snap.cursorCol * cellWidth;
      final cy = padY + snap.cursorRow * cellHeight;

      if (!focused || snap.cursorShape == 3) {
        final rect = Rect.fromLTWH(cx + 0.75, cy + 0.75, cursorW - 1.5, cellHeight - 1.5);
        canvas.drawRect(rect, Paint()..color = cursorColor.withValues(alpha: 0.10));
        canvas.drawRect(
          rect,
          Paint()
            ..color = defaultBg.withValues(alpha: 0.70)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.8,
        );
        canvas.drawRect(
          rect,
          Paint()
            ..color = cursorColor.withValues(alpha: 0.88)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5,
        );
      } else if (snap.cursorShape == 1) {
        canvas.drawRect(
          Rect.fromLTWH(cx - 0.5, cy + cellHeight - 3.6, cursorW + 1.0, 4.0),
          Paint()..color = defaultBg.withValues(alpha: 0.72),
        );
        canvas.drawRect(
          Rect.fromLTWH(cx, cy + cellHeight - 2.8, cursorW, 2.6),
          Paint()..color = cursorColor.withValues(alpha: 0.96),
        );
      } else if (snap.cursorShape == 2) {
        canvas.drawRect(
          Rect.fromLTWH(cx - 0.7, cy + 0.5, 3.6, cellHeight - 1.0),
          Paint()..color = defaultBg.withValues(alpha: 0.72),
        );
        canvas.drawRect(
          Rect.fromLTWH(cx, cy + 1.0, 2.2, cellHeight - 2.0),
          Paint()..color = cursorColor.withValues(alpha: 0.96),
        );
      } else {
        final rect = Rect.fromLTWH(cx, cy, cursorW, cellHeight);
        canvas.drawRect(
          rect.inflate(0.5),
          Paint()
            ..color = defaultBg.withValues(alpha: 0.65)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.0,
        );
        canvas.drawRect(rect, Paint()..color = cursorColor.withValues(alpha: 0.96));
        if (cellCp > 0x20 && (cellFlags & ViewportSnapshot.flagWideSpacer) == 0) {
          final contrastFg = cursorColor.computeLuminance() > 0.35
              ? const Color(0xFF0A0D0C)
              : const Color(0xFFFBF7ED);
          final snappedX = (cx * dpr).roundToDouble() / dpr;
          final snappedY = (cy * dpr).roundToDouble() / dpr;
          if (TerminalBlockGlyphs.canPaint(cellCp)) {
            final snappedX1 = ((cx + cursorW) * dpr).roundToDouble() / dpr;
            final snappedY1 = ((cy + cellHeight) * dpr).roundToDouble() / dpr;
            final blockPaint = Paint();
            final handled = TerminalBlockGlyphs.emitRects(
              cellCp,
              snappedX,
              snappedY,
              snappedX1,
              snappedY1,
              contrastFg.toARGB32(),
              cursorColor.toARGB32(),
              dpr,
              (l, t, r, b, color) {
                blockPaint.color = Color(color);
                canvas.drawRect(Rect.fromLTRB(l, t, r, b), blockPaint);
              },
            );
            if (!handled) {
              TerminalBlockGlyphs.paintPath(
                canvas,
                cellCp,
                snappedX,
                snappedY,
                snappedX1,
                snappedY1,
                contrastFg.toARGB32(),
                dpr,
              );
            }
          } else {
            final localAtlas = atlas;
            if (localAtlas != null) {
              final sp = localAtlas.resolveCodepoint(cellCp, cellFlags);
              localAtlas.flushPending();
              final pageImg = localAtlas.pageImage(sp.pageIndex);
              if (pageImg != null) {
                final src = Rect.fromLTRB(sp.srcLeft, sp.srcTop, sp.srcRight, sp.srcBottom);
                final dst = Rect.fromLTWH(
                  snappedX,
                  snappedY,
                  (sp.srcRight - sp.srcLeft) / dpr,
                  (sp.srcBottom - sp.srcTop) / dpr,
                );
                final glyphPaint = Paint()..filterQuality = FilterQuality.none;
                if (!sp.isColor) {
                  glyphPaint.colorFilter = ColorFilter.mode(contrastFg, BlendMode.modulate);
                }
                canvas.drawImageRect(pageImg, src, dst, glyphPaint);
              }
            } else {
              paragraphs?.draw(
                canvas,
                cellCp,
                cellFlags,
                contrastFg.toARGB32(),
                snappedX,
                snappedY,
                cursorW,
              );
            }
          }
        }
      }
    }

    // Pass 4: Subtle scrollback indicator bar on the right edge when scrolled up.
    if (snap.totalLines > rows) {
      final trackH = size.height - 12;
      final ratio = (rows / snap.totalLines).clamp(0.05, 1.0);
      final thumbH = (trackH * ratio).clamp(24.0, trackH);
      final maxOffset = (snap.totalLines - rows).clamp(1, 1000000);
      final progress = 1.0 - (snap.displayOffset / maxOffset).clamp(0.0, 1.0);
      final thumbTop = 6.0 + (trackH - thumbH) * progress;
      final barPaint = Paint()
        ..color = cursorColor.withValues(alpha: snap.displayOffset > 0 ? 0.55 : 0.18);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(size.width - 6, thumbTop, 4, thumbH),
          const Radius.circular(2),
        ),
        barPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _TerminalOverlayPainter oldDelegate) =>
      oldDelegate.atlas != atlas ||
      oldDelegate.paragraphs != paragraphs ||
      oldDelegate.cellWidth != cellWidth ||
      oldDelegate.cellHeight != cellHeight ||
      oldDelegate.dpr != dpr ||
      oldDelegate.focused != focused ||
      oldDelegate.cursorColor != cursorColor ||
      oldDelegate.defaultBg != defaultBg ||
      oldDelegate.linkColor != linkColor;
}
