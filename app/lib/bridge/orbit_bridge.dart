import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../models/orbit_models.dart';

class _PingPongSnapshotRing {
  _PingPongSnapshotRing(int initialBytes) {
    final cap = (initialBytes + 3) & ~3;
    _slots = [
      ViewportSnapshot(Uint8List(cap)),
      ViewportSnapshot(Uint8List(cap)),
    ];
  }

  late List<ViewportSnapshot> _slots;
  int _next = 0;

  ViewportSnapshot write(Uint8List src, int len) {
    final idx = _next;
    _next = idx ^ 1;
    var snap = _slots[idx];
    if (snap.bytes.length < len) {
      final newCap = (len + 4099) & ~3;
      snap = ViewportSnapshot(Uint8List(newCap));
      _slots[idx] = snap;
    }
    snap.bytes.setRange(0, len, src);
    snap.rebind(len);
    return snap;
  }
}

typedef _UpdateNative = Int32 Function(Pointer<Utf8>, Uint64, Pointer<Uint8>, UintPtr, Pointer<Uint8>, IntPtr);
typedef _UpdateDart = int Function(Pointer<Utf8>, int, Pointer<Uint8>, int, Pointer<Uint8>, int);

class _NativeSnapshotSlot {
  _NativeSnapshotSlot(int capacity) : pointer = calloc<Uint8>(capacity) {
    // The typed view owns the allocation even if a viewport outlives its session.
    snapshot = ViewportSnapshot(pointer.asTypedList(capacity, finalizer: calloc.nativeFree));
  }

  final Pointer<Uint8> pointer;
  late final ViewportSnapshot snapshot;
}

class _NativeSnapshotRing {
  _NativeSnapshotSlot? current;
  _NativeSnapshotSlot? spare;

  ViewportSnapshot? read(_UpdateDart update, Pointer<Utf8> sid, int generation, void Function() onBusy) {
    final previous = current;
    var target = spare ??= _NativeSnapshotSlot(previous?.snapshot.bytes.length ?? 65536);
    int fill() => update(
          sid,
          generation,
          previous?.pointer ?? nullptr,
          previous == null ? 0 : previous.snapshot.byteLength + ViewportSnapshot.damageTrailerBytes,
          target.pointer,
          target.snapshot.bytes.length,
        );
    var written = fill();
    if (written < -2) {
      target = spare = _NativeSnapshotSlot((-written + 4099) & ~3);
      written = fill();
    }
    if (written <= 0) {
      if (written <= -2) onBusy();
      return null;
    }
    target.snapshot.bindNativeUpdate(written);
    spare = previous;
    current = target;
    return target.snapshot;
  }
}

typedef _NativeEventCb = Void Function(Pointer<Uint8> ptr, IntPtr len);
typedef _NativeResponseCb = Void Function(Uint64 reqId, Int32 ok, Pointer<Uint8> ptr, IntPtr len);

typedef _OrbitSetDeviceVaultKeyNative = Int32 Function(
  Pointer<Utf8> backend,
  Pointer<Uint8> keyPtr,
  IntPtr keyLen,
);
typedef _OrbitSetDeviceVaultKeyDart = int Function(
  Pointer<Utf8> backend,
  Pointer<Uint8> keyPtr,
  int keyLen,
);

typedef _OrbitInitNative = Int32 Function(
  Pointer<Utf8> appDataDir,
  Pointer<NativeFunction<_NativeEventCb>> eventCb,
  Pointer<NativeFunction<_NativeResponseCb>> respCb,
);
typedef _OrbitInitDart = int Function(
  Pointer<Utf8> appDataDir,
  Pointer<NativeFunction<_NativeEventCb>> eventCb,
  Pointer<NativeFunction<_NativeResponseCb>> respCb,
);

typedef _OrbitCallNative = Void Function(
  Uint64 reqId,
  Pointer<Utf8> method,
  Pointer<Uint8> payloadPtr,
  IntPtr payloadLen,
);
typedef _OrbitCallDart = void Function(
  int reqId,
  Pointer<Utf8> method,
  Pointer<Uint8> payloadPtr,
  int payloadLen,
);

typedef _OrbitGetSnapshotNative = Int32 Function(
  Pointer<Utf8> sessionId,
  Uint64 lastGeneration,
  Pointer<Uint8> outBuf,
  IntPtr outCap,
);
typedef _OrbitGetSnapshotDart = int Function(
  Pointer<Utf8> sessionId,
  int lastGeneration,
  Pointer<Uint8> outBuf,
  int outCap,
);

typedef _OrbitFreeBytesNative = Void Function(Pointer<Uint8> ptr, IntPtr len);
typedef _OrbitFreeBytesDart = void Function(Pointer<Uint8> ptr, int len);

typedef _OrbitShutdownNative = Void Function();
typedef _OrbitShutdownDart = void Function();

/// In-process zero-IPC-port FFI bridge into Rust `orbit_ffi`.
class OrbitBridge {
  OrbitBridge._(DynamicLibrary lib)
      : _setDeviceVaultKey = lib.providesSymbol('orbit_set_device_vault_key')
            ? lib.lookupFunction<_OrbitSetDeviceVaultKeyNative, _OrbitSetDeviceVaultKeyDart>(
                'orbit_set_device_vault_key',
              )
            : null,
        _init = lib.lookupFunction<_OrbitInitNative, _OrbitInitDart>('orbit_init'),
        _call = lib.lookupFunction<_OrbitCallNative, _OrbitCallDart>('orbit_call'),
        _getSnapshot = lib.lookupFunction<_OrbitGetSnapshotNative, _OrbitGetSnapshotDart>(
          'orbit_get_viewport_snapshot',
        ),
        _trySnapshot = lib.providesSymbol('orbit_try_get_viewport_snapshot')
            ? lib.lookupFunction<_OrbitGetSnapshotNative, _OrbitGetSnapshotDart>('orbit_try_get_viewport_snapshot')
            : null,
        _updateViewport = lib.providesSymbol('orbit_try_update_viewport')
            ? lib.lookupFunction<_UpdateNative, _UpdateDart>('orbit_try_update_viewport') : null,
        _freeBytes = lib.lookupFunction<_OrbitFreeBytesNative, _OrbitFreeBytesDart>('orbit_free_bytes'),
        _shutdown = lib.lookupFunction<_OrbitShutdownNative, _OrbitShutdownDart>('orbit_shutdown');

  static const _androidVaultChannel = MethodChannel('com.graphite.orbit/android_vault');
  static const _linuxVaultChannel = MethodChannel('com.graphite.orbit/linux_vault');

  final _OrbitSetDeviceVaultKeyDart? _setDeviceVaultKey;
  final _OrbitInitDart _init;
  final _OrbitCallDart _call;
  final _OrbitGetSnapshotDart _getSnapshot;
  final _OrbitGetSnapshotDart? _trySnapshot;
  final _UpdateDart? _updateViewport;
  final _nativeSnapshots = <String, _NativeSnapshotRing>{};
  final _OrbitFreeBytesDart _freeBytes;
  final _OrbitShutdownDart _shutdown;

  late final NativeCallable<_NativeEventCb> _eventCallable;
  late final NativeCallable<_NativeResponseCb> _respCallable;

  final _eventsController = StreamController<Map<String, dynamic>>.broadcast();
  final _pending = <int, Completer<dynamic>>{};
  final _snapshotRings = <String, _PingPongSnapshotRing>{};
  int _nextReqId = 1;
  bool _initialized = false;
  bool _disposed = false;

  /// Optional zero-JSON direct callback for high-frequency `FrameDirty` ticks.
  void Function(String sessionId, int generation)? onFrameDirty;

  Pointer<Uint8> _snapshotBuf = calloc<Uint8>(256 * 1024);
  int _snapshotBufCap = 256 * 1024;
  final _sessionIds = <String, Pointer<Utf8>>{};

  Pointer<Utf8> _sessionPointer(String sid) =>
      _sessionIds.putIfAbsent(sid, () => sid.toNativeUtf8());

  Stream<Map<String, dynamic>> get events => _eventsController.stream;

  static OrbitBridge open() {
    final lib = _loadDynamicLibrary();
    return lib.providesSymbol('orbit_send_terminal_input')
        ? _BinaryOrbitBridge(lib)
        : OrbitBridge._(lib);
  }

  static DynamicLibrary _loadDynamicLibrary() {
    if (Platform.isAndroid) {
      return DynamicLibrary.open('liborbit_ffi.so');
    }
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final fileName = Platform.isWindows
        ? 'orbit_ffi.dll'
        : Platform.isMacOS
            ? 'liborbit_ffi.dylib'
            : 'liborbit_ffi.so';

    final candidates = <String>[
      p.join(exeDir, fileName),
      if (Platform.isLinux) p.join(exeDir, 'lib', fileName),
      p.join(Directory.current.path, 'rust', 'target', 'release', fileName),
      if (Platform.isLinux) ...[
        p.join(Directory.current.path, 'rust', 'target', 'x86_64-unknown-linux-gnu', 'release', fileName),
        p.join(Directory.current.path, 'rust', 'target', 'aarch64-unknown-linux-gnu', 'release', fileName),
      ],
      p.join(Directory.current.path, 'rust', 'target', 'debug', fileName),
      if (Platform.isLinux) ...[
        p.join(Directory.current.path, 'rust', 'target', 'x86_64-unknown-linux-gnu', 'debug', fileName),
        p.join(Directory.current.path, 'rust', 'target', 'aarch64-unknown-linux-gnu', 'debug', fileName),
      ],
      p.join(p.dirname(Directory.current.path), 'rust', 'target', 'release', fileName),
      if (Platform.isLinux) ...[
        p.join(p.dirname(Directory.current.path), 'rust', 'target', 'x86_64-unknown-linux-gnu', 'release', fileName),
        p.join(p.dirname(Directory.current.path), 'rust', 'target', 'aarch64-unknown-linux-gnu', 'release', fileName),
      ],
      p.join(p.dirname(Directory.current.path), 'rust', 'target', 'debug', fileName),
      if (Platform.isLinux) ...[
        p.join(p.dirname(Directory.current.path), 'rust', 'target', 'x86_64-unknown-linux-gnu', 'debug', fileName),
        p.join(p.dirname(Directory.current.path), 'rust', 'target', 'aarch64-unknown-linux-gnu', 'debug', fileName),
      ],
      fileName,
    ];
    for (final path in candidates) {
      if (path == fileName || File(path).existsSync()) {
        try {
          return DynamicLibrary.open(path);
        } catch (_) {
          // Try next candidate.
        }
      }
    }
    throw StateError('Unable to locate native library $fileName. Checked: ${candidates.join(", ")}');
  }

  Future<void> _configureDeviceVaultKey() async {
    final setter = _setDeviceVaultKey;
    if (setter == null) return;
    if (Platform.isAndroid) {
      try {
        final keyBytes = await _androidVaultChannel.invokeMethod<Uint8List>('getOrCreateMasterKey');
        if (keyBytes == null || keyBytes.length != 32) return;
        _installDeviceVaultKey(setter, 'android-keystore', keyBytes);
      } catch (_) {
        // Fallback to unavailable encryption backend if Android Keystore is unavailable.
      }
      return;
    }
    if (Platform.isLinux) {
      try {
        final raw = await _linuxVaultChannel.invokeMethod<dynamic>('getOrCreateMasterKey');
        String backend = 'secret-service';
        Uint8List? keyBytes;
        if (raw is Uint8List) {
          keyBytes = raw;
        } else if (raw is Map) {
          final maybeBackend = raw['backend'];
          if (maybeBackend is String && maybeBackend.trim().isNotEmpty) {
            backend = maybeBackend.trim();
          }
          final maybeKey = raw['key'];
          if (maybeKey is Uint8List) {
            keyBytes = maybeKey;
          }
        }
        if (keyBytes == null || keyBytes.length != 32) return;
        _installDeviceVaultKey(setter, backend, keyBytes);
      } catch (_) {
        // Fallback to unavailable encryption backend when no unlocked Secret Service exists.
      }
    }
  }

  static void _installDeviceVaultKey(
    _OrbitSetDeviceVaultKeyDart setter,
    String backend,
    Uint8List keyBytes,
  ) {
    final backendPtr = backend.toNativeUtf8();
    final keyPtr = calloc<Uint8>(32);
    try {
      keyPtr.asTypedList(32).setAll(0, keyBytes);
      setter(backendPtr, keyPtr, 32);
    } finally {
      keyBytes.fillRange(0, keyBytes.length, 0);
      keyPtr.asTypedList(32).fillRange(0, 32, 0);
      calloc.free(keyPtr);
      calloc.free(backendPtr);
    }
  }

  Future<BootstrapModel> initialize(String appDataDir) async {
    if (_initialized) {
      final raw = await invoke('bootstrap', const {});
      return BootstrapModel.fromJson(raw as Map<String, dynamic>);
    }
    await _configureDeviceVaultKey();
    final eventCallable = NativeCallable<_NativeEventCb>.listener(_onNativeEvent);
    final respCallable = NativeCallable<_NativeResponseCb>.listener(_onNativeResponse);

    final dirPtr = appDataDir.toNativeUtf8();
    try {
      final code = _init(dirPtr, eventCallable.nativeFunction, respCallable.nativeFunction);
      if (code != 0) {
        throw StateError('orbit_init failed with code $code');
      }
    } catch (_) {
      eventCallable.close();
      respCallable.close();
      rethrow;
    } finally {
      calloc.free(dirPtr);
    }
    _eventCallable = eventCallable;
    _respCallable = respCallable;
    _initialized = true;
    final raw = await invoke('bootstrap', const {});
    return BootstrapModel.fromJson(raw as Map<String, dynamic>);
  }

  void _onNativeEvent(Pointer<Uint8> ptr, int len) {
    if (ptr == nullptr || len <= 0) return;
    try {
      final raw = ptr.asTypedList(len);
      // Fast-path binary FrameDirty envelope: [0x00, generation u64 LE, session_id UTF-8]
      if (raw[0] == 0 && len > 9) {
        final gen = ByteData.sublistView(raw, 1, 9).getUint64(0, Endian.little);
        var ascii = true;
        for (var i = 9; i < len; i++) {
          if (raw[i] >= 0x80) {
            ascii = false;
            break;
          }
        }
        final sid = ascii ? String.fromCharCodes(raw, 9, len) : utf8.decode(raw.sublist(9, len));
        final fastCb = onFrameDirty;
        if (fastCb != null) {
          fastCb(sid, gen);
        } else if (!_eventsController.isClosed) {
          _eventsController.add({'type': 'frameDirty', 'sessionId': sid, 'generation': gen});
        }
        return;
      }
      final text = utf8.decode(raw);
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic> && !_eventsController.isClosed) {
        _eventsController.add(decoded);
      }
    } catch (_) {
      // Ignore malformed event payloads.
    } finally {
      _freeBytes(ptr, len);
    }
  }

  void _onNativeResponse(int reqId, int ok, Pointer<Uint8> ptr, int len) {
    final completer = _pending.remove(reqId);
    try {
      if (completer == null || completer.isCompleted) return;
      final body = ptr == nullptr || len <= 0 ? '' : utf8.decode(ptr.asTypedList(len));
      if (ok == 1) {
        completer.complete(body.isEmpty ? null : jsonDecode(body));
      } else {
        completer.completeError(Exception(body.isEmpty ? 'Rust core error' : body));
      }
    } catch (error, stackTrace) {
      completer?.completeError(error, stackTrace);
    } finally {
      if (ptr != nullptr && len > 0) {
        _freeBytes(ptr, len);
      }
    }
  }

  Future<dynamic> invoke(String method, Map<String, dynamic> payload) {
    if (_disposed) {
      return Future.error(StateError('OrbitBridge already disposed'));
    }
    if (!_initialized) {
      return Future.error(StateError('OrbitBridge has not been initialized'));
    }
    if (method == 'closeSession' || method == 'closeCastReplay') {
      final sid = payload[method == 'closeSession' ? 'sessionId' : 'replayId'];
      if (sid is String) {
        _snapshotRings.remove(sid);
        _nativeSnapshots.remove(sid);
        final ptr = _sessionIds.remove(sid);
        if (ptr != null) malloc.free(ptr);
      }
    }
    final reqId = _nextReqId++;
    final completer = Completer<dynamic>();
    _pending[reqId] = completer;

    final methodPtr = method.toNativeUtf8();
    final jsonBytes = utf8.encode(jsonEncode(payload));
    final payloadPtr = jsonBytes.isEmpty ? nullptr : calloc<Uint8>(jsonBytes.length);
    try {
      if (jsonBytes.isNotEmpty) {
        payloadPtr.asTypedList(jsonBytes.length).setAll(0, jsonBytes);
      }
      _call(reqId, methodPtr, payloadPtr, jsonBytes.length);
    } finally {
      calloc.free(methodPtr);
      if (payloadPtr != nullptr) calloc.free(payloadPtr);
    }
    return completer.future;
  }

  /// Synchronous hot-path FFI call for 120fps CustomPainter rendering.
  /// Returns `null` if viewport generation has not changed since [lastGeneration].
  ViewportSnapshot? getViewportSnapshot(String sessionId, int lastGeneration, {void Function()? onBusy}) {
    if (_disposed || !_initialized) return null;
    final idPtr = _sessionPointer(sessionId);
    final update = _updateViewport;
    if (onBusy != null && update != null) {
      return _nativeSnapshots.putIfAbsent(sessionId, _NativeSnapshotRing.new)
          .read(update, idPtr, lastGeneration, onBusy);
    }
    final read = onBusy == null ? _getSnapshot : (_trySnapshot ?? _getSnapshot);
    var res = read(idPtr, lastGeneration, _snapshotBuf, _snapshotBufCap);
    if (res == -2) {
      onBusy?.call();
      return null;
    }
    if (res == 0 || res == -1) return null;
    if (res < -1) {
      final needed = -res;
      calloc.free(_snapshotBuf);
      _snapshotBufCap = needed + 4096;
      _snapshotBuf = calloc<Uint8>(_snapshotBufCap);
      res = read(idPtr, lastGeneration, _snapshotBuf, _snapshotBufCap);
      if (res <= 0) {
        // A concurrent resize can also outgrow the buffer between the two reads.
        if (res < -1) onBusy?.call();
        return null;
      }
    }
    // Reuse a per-session 2-slot ping-pong buffer so repainting allocates 0 Dart heap bytes/frame.
    final ring = _snapshotRings.putIfAbsent(
      sessionId,
      () => _PingPongSnapshotRing(res < 64 * 1024 ? 64 * 1024 : res + 4096),
    );
    return ring.write(_snapshotBuf.asTypedList(res), res);
  }

  bool _beginDispose() {
    if (_disposed) return false;
    _disposed = true;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError('Bridge disposed'));
    }
    _pending.clear();
    return true;
  }

  Future<void> shutdown() async {
    if (!_beginDispose()) return;
    try {
      if (_initialized) {
        try {
          await Isolate.run(_shutdownOnWorker);
        } catch (_) {
          // The native shutdown also has a deadline if starting an isolate fails.
          _shutdown();
        }
      }
    } finally {
      _releaseResources();
    }
  }

  static void _shutdownOnWorker() {
    _loadDynamicLibrary()
        .lookupFunction<_OrbitShutdownNative, _OrbitShutdownDart>('orbit_shutdown')();
  }

  void dispose() {
    if (!_beginDispose()) return;
    try {
      if (_initialized) _shutdown();
    } finally {
      _releaseResources();
    }
  }

  void _releaseResources() {
    onFrameDirty = null;
    _snapshotRings.clear();
    _nativeSnapshots.clear();
    if (_initialized) {
      _eventCallable.close();
      _respCallable.close();
    }
    for (final ptr in _sessionIds.values) {
      malloc.free(ptr);
    }
    _sessionIds.clear();
    calloc.free(_snapshotBuf);
    _eventsController.close();
  }
}

typedef _SendInputNative = Int32 Function(
    Uint64, Pointer<Utf8>, Pointer<Uint8>, UintPtr, Uint8);
typedef _SendInputDart = int Function(
    int, Pointer<Utf8>, Pointer<Uint8>, int, int);

// Keep the public bridge interface compatible with older libraries and test doubles.
extension TerminalInputBridge on OrbitBridge {
  bool get supportsBinaryInput => this is _BinaryOrbitBridge;

  Future<dynamic> sendTerminalBytes(
    String sessionId,
    Uint8List bytes, {
    String? originalText,
    bool clearSelection = false,
    bool scrollToBottom = true,
  }) {
    final bridge = this;
    if (bridge is _BinaryOrbitBridge) {
      final flags = (clearSelection ? 1 : 0) | (scrollToBottom ? 2 : 0);
      return bridge._sendBytes(sessionId, bytes, flags);
    }
    return invoke('sendTerminalInput', {
      'sessionId': sessionId,
      if (originalText != null) 'data': originalText else 'dataBytes': bytes,
      if (clearSelection) 'clearSelection': true,
      'scrollToBottom': scrollToBottom,
    });
  }
}

class _BinaryOrbitBridge extends OrbitBridge {
  _BinaryOrbitBridge(super.lib)
      : _sendInput = lib.lookupFunction<_SendInputNative, _SendInputDart>(
          'orbit_send_terminal_input',
        ),
        super._();

  final _SendInputDart _sendInput;
  static const _scratchSize = 4096;
  final _scratch = malloc<Uint8>(_scratchSize);

  Future<dynamic> _sendBytes(String sid, Uint8List bytes, int flags) {
    if (_disposed || !_initialized) {
      return Future.error(StateError('OrbitBridge is unavailable'));
    }
    // Rust owns a copy before returning. No await or callback can reuse the
    // scratch space while it is borrowed by this synchronous call.
    final temporary = bytes.length > _scratchSize;
    final ptr = temporary ? malloc<Uint8>(bytes.length) : _scratch;
    final id = _nextReqId++;
    final completer = Completer<dynamic>();
    try {
      ptr.asTypedList(bytes.length).setAll(0, bytes);
      _pending[id] = completer;
      if (_sendInput(id, _sessionPointer(sid), ptr, bytes.length, flags) != 0) {
        throw StateError('Terminal input request rejected');
      }
    } catch (error, stack) {
      _pending.remove(id);
      completer.completeError(error, stack);
    } finally {
      if (temporary) malloc.free(ptr);
    }
    return completer.future;
  }

  @override
  void _releaseResources() {
    malloc.free(_scratch);
    super._releaseResources();
  }
}
