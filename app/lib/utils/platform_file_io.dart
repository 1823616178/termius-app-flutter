import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'terminal_link_detector.dart';

bool get isDesktopPlatform =>
    Platform.isWindows || Platform.isLinux || Platform.isMacOS;

bool get isMobilePlatform => Platform.isAndroid || Platform.isIOS;

const _uploadStagingFolderName = 'orbit_sftp_uploads';
const _externalEditFolderName = 'orbit_sftp_edit';

/// Picks one or more local files and returns real filesystem paths readable by
/// the Rust `orbit-sftp` core.
///
/// On Android/iOS, `file_selector` returns `content://` URIs; this streams them
/// via chunked `openRead()` into a temporary staging directory (zero whole-file
/// heap allocation, preventing large-file OOMs).
Future<List<String>> pickSftpUploadFiles() async {
  final files = await openFiles();
  if (files.isEmpty) return const [];

  if (!isMobilePlatform) {
    return files
        .map((f) => f.path)
        .where((path) => path.isNotEmpty)
        .toList(growable: false);
  }

  final tempRoot = await getTemporaryDirectory();
  final batchDir = Directory(
    p.join(
      tempRoot.path,
      _uploadStagingFolderName,
      'batch_${DateTime.now().microsecondsSinceEpoch}',
    ),
  );

  final resolved = <String>[];
  for (var i = 0; i < files.length; i++) {
    final file = files[i];
    if (file.path.isNotEmpty &&
        !file.path.startsWith('content://') &&
        File(file.path).existsSync()) {
      resolved.add(file.path);
      continue;
    }
    if (!batchDir.existsSync()) {
      batchDir.createSync(recursive: true);
    }
    final safeName = _sanitizeFileName(file.name, fallback: 'upload_$i');
    var target = File(p.join(batchDir.path, safeName));
    if (target.existsSync()) {
      final subDir = Directory(p.join(batchDir.path, 'item_$i'));
      subDir.createSync(recursive: true);
      target = File(p.join(subDir.path, safeName));
    }
    final sink = target.openWrite();
    try {
      await sink.addStream(file.openRead());
      await sink.flush();
    } finally {
      await sink.close();
    }
    resolved.add(target.path);
  }
  return resolved;
}

/// Removes a staged mobile upload file (and its empty batch directory) once a
/// transfer finishes or is cancelled.
Future<void> cleanupStagedUploadFile(String localPath) async {
  if (localPath.isEmpty || !localPath.contains(_uploadStagingFolderName)) {
    return;
  }
  try {
    final f = File(localPath);
    if (await f.exists()) {
      await f.delete();
    }
    final parent = f.parent;
    if (parent.path.contains(_uploadStagingFolderName) &&
        await parent.exists()) {
      final remaining = await parent.list().isEmpty;
      if (remaining) {
        await parent.delete();
      }
    }
  } catch (_) {
    // Best-effort temp cleanup.
  }
}

/// Sweeps stale SFTP staging & external-edit temporary directories on startup.
Future<void> cleanupStaleSftpTempDirs({
  Duration maxAge = const Duration(hours: 6),
}) async {
  try {
    final tempRoot = await getTemporaryDirectory();
    final cutoff = DateTime.now().subtract(maxAge);
    for (final folder in [_uploadStagingFolderName, _externalEditFolderName]) {
      final root = Directory(p.join(tempRoot.path, folder));
      if (!await root.exists()) continue;
      await for (final entity in root.list(followLinks: false)) {
        try {
          final stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) {
            await entity.delete(recursive: true);
          }
        } catch (_) {}
      }
    }
  } catch (_) {
    // Non-fatal on restricted environments or tests.
  }
}

/// Creates an isolated local file path for desktop "Edit in External Editor".
Future<File> allocateExternalEditTempFile(
  String sessionTag,
  String remoteName,
) async {
  final tempRoot = await getTemporaryDirectory();
  final safeSession = _sanitizeFileName(sessionTag, fallback: 'session');
  final dir = Directory(
    p.join(
      tempRoot.path,
      _externalEditFolderName,
      '${safeSession}_${DateTime.now().millisecondsSinceEpoch}',
    ),
  );
  await dir.create(recursive: true);
  final safeName = _sanitizeFileName(remoteName, fallback: 'remote_file.txt');
  return File(p.join(dir.path, safeName));
}

Future<bool> _startFirstAvailableDetached(
  List<(String executable, List<String> arguments)> candidates,
) async {
  for (final (executable, arguments) in candidates) {
    try {
      await Process.start(
        executable,
        arguments,
        mode: ProcessStartMode.detached,
      );
      return true;
    } catch (_) {
      // Try the next desktop launcher candidate.
    }
  }
  return false;
}

Future<bool> _revealLinuxFileManagerDbus(String filePath) async {
  try {
    // Percent-encode single quotes so the URI cannot break GVariant literal syntax.
    final uri = Uri.file(filePath).toString().replaceAll("'", '%27');
    final result = await Process.run('gdbus', [
      'call',
      '--session',
      '--dest',
      'org.freedesktop.FileManager1',
      '--object-path',
      '/org/freedesktop/FileManager1',
      '--method',
      'org.freedesktop.FileManager1.ShowItems',
      "['$uri']",
      '',
    ]).timeout(const Duration(seconds: 2));
    return result.exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// Launches the OS default editor/viewer for [filePath] without shell-injection risk.
Future<bool> openWithSystemDefaultApp(String filePath) async {
  if (!isDesktopPlatform || filePath.isEmpty) return false;
  try {
    if (Platform.isWindows) {
      await Process.start('rundll32.exe', [
        'url.dll,FileProtocolHandler',
        filePath,
      ], mode: ProcessStartMode.detached);
      return true;
    } else if (Platform.isMacOS) {
      await Process.start('open', [filePath], mode: ProcessStartMode.detached);
      return true;
    } else if (Platform.isLinux) {
      return await _startFirstAvailableDetached([
        ('xdg-open', [filePath]),
        ('gio', ['open', filePath]),
      ]);
    }
  } catch (_) {}
  return false;
}

enum LocalFolderRevealResult {
  /// Opened the system file manager (and highlighted the file when supported).
  opened,

  /// Mobile platform fallback: copied the local path to clipboard.
  copiedOnMobile,

  /// The path is empty or neither the target nor its containing folder exists.
  notFound,

  /// Launching the system file manager failed.
  failed,
}

typedef LocalFolderTarget = ({String path, bool selectTarget});

/// Resolves the existing local file or folder to reveal in the system file manager.
///
/// - Existing file -> `(path: normalized, selectTarget: true)`
/// - Existing directory -> `(path: normalized, selectTarget: false)`
/// - Missing file whose parent directory exists (e.g. still downloading) ->
///   `(path: parentDir, selectTarget: false)`
/// - Otherwise -> `null`
Future<LocalFolderTarget?> resolveRevealLocalTarget(String localPath) async {
  final trimmed = localPath.trim();
  if (trimmed.isEmpty) return null;
  final normalized = p.normalize(p.absolute(trimmed));
  final type = await FileSystemEntity.type(normalized, followLinks: true);
  if (type == FileSystemEntityType.file) {
    return (path: normalized, selectTarget: true);
  }
  if (type == FileSystemEntityType.directory) {
    return (path: normalized, selectTarget: false);
  }
  final parentDir = p.dirname(normalized);
  if (parentDir.isNotEmpty &&
      parentDir != normalized &&
      await Directory(parentDir).exists()) {
    return (path: parentDir, selectTarget: false);
  }
  return null;
}

bool _revealWindowsNativeSync(String filePath) {
  final ole32 = DynamicLibrary.open('ole32.dll');
  final coInitializeEx = ole32
      .lookupFunction<
        Int32 Function(Pointer<Void>, Uint32),
        int Function(Pointer<Void>, int)
      >('CoInitializeEx');
  final coUninitialize = ole32.lookupFunction<Void Function(), void Function()>(
    'CoUninitialize',
  );

  final shell32 = DynamicLibrary.open('shell32.dll');
  final ilCreateFromPathW = shell32
      .lookupFunction<
        Pointer<Void> Function(Pointer<Utf16>),
        Pointer<Void> Function(Pointer<Utf16>)
      >('ILCreateFromPathW');
  final shOpenFolderAndSelectItems = shell32
      .lookupFunction<
        Int32 Function(Pointer<Void>, Uint32, Pointer<Void>, Uint32),
        int Function(Pointer<Void>, int, Pointer<Void>, int)
      >('SHOpenFolderAndSelectItems');
  final ilFree = shell32
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('ILFree');

  const coInitApartmentThreaded = 0x2;
  final coHr = coInitializeEx(nullptr, coInitApartmentThreaded);
  if (coHr < 0) return false;
  final shouldUninit = coHr == 0 || coHr == 1;
  final pathPtr = filePath.toNativeUtf16();
  Pointer<Void> pidl = nullptr;
  try {
    pidl = ilCreateFromPathW(pathPtr);
    if (pidl == nullptr) return false;
    final hr = shOpenFolderAndSelectItems(pidl, 0, nullptr, 0);
    return hr >= 0;
  } finally {
    if (pidl != nullptr) ilFree(pidl);
    calloc.free(pathPtr);
    if (shouldUninit) coUninitialize();
  }
}

/// Opens the system file manager at [localPath]'s folder (highlighting the file
/// when supported). On mobile platforms, copies [localPath] to the clipboard.
Future<LocalFolderRevealResult> revealLocalPathInFolder(
  String localPath, {
  Future<bool> Function(String executable, List<String> arguments)?
  processStarter,
}) async {
  final trimmed = localPath.trim();
  if (trimmed.isEmpty) return LocalFolderRevealResult.notFound;
  if (isMobilePlatform) {
    await Clipboard.setData(ClipboardData(text: trimmed));
    return LocalFolderRevealResult.copiedOnMobile;
  }
  if (!isDesktopPlatform) return LocalFolderRevealResult.failed;

  final target = await resolveRevealLocalTarget(trimmed);
  if (target == null) return LocalFolderRevealResult.notFound;

  final start =
      processStarter ??
      (executable, arguments) async {
        await Process.start(
          executable,
          arguments,
          mode: ProcessStartMode.detached,
        );
        return true;
      };

  try {
    if (Platform.isWindows) {
      if (target.selectTarget) {
        if (processStarter == null) {
          try {
            if (await Isolate.run(
              () => _revealWindowsNativeSync(target.path),
            )) {
              return LocalFolderRevealResult.opened;
            }
          } catch (_) {
            // Fall back to explorer.exe if native shell reveal fails.
          }
        }
        final ok = await start('explorer.exe', ['/select,', target.path]);
        return ok
            ? LocalFolderRevealResult.opened
            : LocalFolderRevealResult.failed;
      }
      final ok = await start('explorer.exe', [target.path]);
      return ok
          ? LocalFolderRevealResult.opened
          : LocalFolderRevealResult.failed;
    } else if (Platform.isMacOS) {
      final args = target.selectTarget ? ['-R', target.path] : [target.path];
      final ok = await start('open', args);
      return ok
          ? LocalFolderRevealResult.opened
          : LocalFolderRevealResult.failed;
    } else if (Platform.isLinux) {
      if (target.selectTarget && processStarter == null) {
        if (await _revealLinuxFileManagerDbus(target.path)) {
          return LocalFolderRevealResult.opened;
        }
      }
      final folderPath = target.selectTarget
          ? p.dirname(target.path)
          : target.path;
      if (processStarter == null) {
        final ok = await _startFirstAvailableDetached([
          ('xdg-open', [folderPath]),
          ('gio', ['open', folderPath]),
        ]);
        return ok
            ? LocalFolderRevealResult.opened
            : LocalFolderRevealResult.failed;
      }
      final ok = await start('xdg-open', [folderPath]);
      return ok
          ? LocalFolderRevealResult.opened
          : LocalFolderRevealResult.failed;
    }
  } catch (_) {
    return LocalFolderRevealResult.failed;
  }
  return LocalFolderRevealResult.failed;
}

const _androidSystemChannel = MethodChannel(
  'com.graphite.orbit/android_system',
);

Future<bool> openAndroidApkInstaller(String filePath) async {
  if (!Platform.isAndroid || filePath.trim().isEmpty) return false;
  try {
    final ok = await _androidSystemChannel.invokeMethod<bool>('installApk', {
      'path': filePath.trim(),
    });
    return ok == true;
  } catch (_) {
    return false;
  }
}

typedef _ShellExecuteWNative =
    IntPtr Function(
      IntPtr hwnd,
      Pointer<Utf16> lpOperation,
      Pointer<Utf16> lpFile,
      Pointer<Utf16> lpParameters,
      Pointer<Utf16> lpDirectory,
      Int32 nShowCmd,
    );
typedef _ShellExecuteWDart =
    int Function(
      int hwnd,
      Pointer<Utf16> lpOperation,
      Pointer<Utf16> lpFile,
      Pointer<Utf16> lpParameters,
      Pointer<Utf16> lpDirectory,
      int nShowCmd,
    );

_ShellExecuteWDart? _shellExecuteWFn;

bool _openUrlWindowsNative(String safeUrl) {
  final fn = _shellExecuteWFn ??= DynamicLibrary.open(
    'shell32.dll',
  ).lookupFunction<_ShellExecuteWNative, _ShellExecuteWDart>('ShellExecuteW');
  final opPtr = 'open'.toNativeUtf16();
  final urlPtr = safeUrl.toNativeUtf16();
  try {
    // SW_SHOWNORMAL = 1; return value > 32 indicates success per Win32 docs.
    return fn(0, opPtr, urlPtr, nullptr, nullptr, 1) > 32;
  } finally {
    calloc.free(opPtr);
    calloc.free(urlPtr);
  }
}

/// Safely opens an external HTTP/HTTPS/FTP/MAILTO URL in the system browser/handler.
Future<bool> openExternalUrl(String rawUrl) async {
  final safeUrl = sanitizeExternalUrl(rawUrl);
  if (safeUrl == null) return false;
  try {
    if (Platform.isWindows) {
      try {
        if (_openUrlWindowsNative(safeUrl)) return true;
      } catch (_) {
        // Fall back to rundll32 if ShellExecuteW lookup fails.
      }
      await Process.start('rundll32.exe', [
        'url.dll,FileProtocolHandler',
        safeUrl,
      ], mode: ProcessStartMode.detached);
      return true;
    } else if (Platform.isMacOS) {
      await Process.start('open', [safeUrl], mode: ProcessStartMode.detached);
      return true;
    } else if (Platform.isLinux) {
      return await _startFirstAvailableDetached([
        ('xdg-open', [safeUrl]),
        ('gio', ['open', safeUrl]),
        ('wslview', [safeUrl]),
      ]);
    } else if (Platform.isAndroid) {
      final ok = await _androidSystemChannel.invokeMethod<bool>('openUrl', {
        'url': safeUrl,
      });
      return ok == true;
    }
  } catch (_) {}
  return false;
}

/// Picks a local folder path for SFTP upload on desktop platforms.
/// Returns `null` on mobile where SAF tree URIs cannot be walked via `std::fs`.
Future<String?> pickSftpUploadFolder() async {
  if (isMobilePlatform) return null;
  final dir = await getDirectoryPath();
  if (dir == null || dir.isEmpty) return null;
  return dir;
}

/// Resolves a writable local directory for SFTP downloads.
Future<String?> resolveSftpDownloadDirectory() async {
  if (!isMobilePlatform) {
    final dir = await getDirectoryPath(confirmButtonText: '保存到此目录');
    if (dir == null || dir.isEmpty) return null;
    return dir;
  }

  Directory? baseDir;
  if (Platform.isAndroid) {
    try {
      final dirs = await getExternalStorageDirectories(
        type: StorageDirectory.downloads,
      );
      if (dirs != null && dirs.isNotEmpty) {
        baseDir = dirs.first;
      }
    } catch (_) {
      // Fallback to application documents directory below.
    }
  }
  baseDir ??= await getApplicationDocumentsDirectory();

  final targetDir = Directory(p.join(baseDir.path, 'GraphiteOrbit'));
  await targetDir.create(recursive: true);
  return targetDir.path;
}

// GetLogicalDrives returns assigned letters without opening the volumes.
List<String> windowsDriveRoots() {
  if (!Platform.isWindows) return const [];
  final mask = _getLogicalDrives();
  return [
    for (var i = 0; i < 26; i++)
      if ((mask & (1 << i)) != 0) '${String.fromCharCode(65 + i)}:\\',
  ];
}

final _getLogicalDrives = DynamicLibrary.open(
  'kernel32.dll',
).lookupFunction<Uint32 Function(), int Function()>('GetLogicalDrives');

typedef _PosixChmod32Native = Int32 Function(Pointer<Utf8>, Uint32);
typedef _PosixChmod16Native = Int32 Function(Pointer<Utf8>, Uint16);
typedef _PosixChmodDart = int Function(Pointer<Utf8>, int);

_PosixChmodDart? _posixChmodFn;
bool _posixChmodResolved = false;

_PosixChmodDart? _resolvePosixChmod() {
  if (_posixChmodResolved) return _posixChmodFn;
  _posixChmodResolved = true;
  try {
    final lib = DynamicLibrary.process();
    if (Platform.isMacOS || Platform.isIOS) {
      _posixChmodFn = lib.lookupFunction<_PosixChmod16Native, _PosixChmodDart>(
        'chmod',
      );
    } else {
      _posixChmodFn = lib.lookupFunction<_PosixChmod32Native, _PosixChmodDart>(
        'chmod',
      );
    }
  } catch (_) {
    _posixChmodFn = null;
  }
  return _posixChmodFn;
}

/// Restricts [filePath] to owner read/write (`0600`) on POSIX systems using a
/// direct `chmod(2)` syscall so UI-thread saves avoid spawning a subprocess.
bool restrictFileToOwnerSync(String filePath) {
  if (Platform.isWindows || filePath.isEmpty) return false;
  final chmod = _resolvePosixChmod();
  if (chmod != null) {
    final ptr = filePath.toNativeUtf8();
    try {
      return chmod(ptr, 0x180) == 0;
    } finally {
      calloc.free(ptr);
    }
  }
  try {
    return Process.runSync('chmod', ['600', filePath]).exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// Common quick-jump directories shown in the POSIX local file explorer.
List<({String label, String path})> posixQuickJumpRoots() {
  if (Platform.isWindows || !isDesktopPlatform) return const [];
  final roots = <({String label, String path})>[];
  final seen = <String>{};
  void addIfExists(String label, String? path) {
    if (path == null || path.isEmpty) return;
    final normalized = p.normalize(path);
    if (!seen.add(normalized)) return;
    try {
      if (Directory(normalized).existsSync()) {
        roots.add((label: label, path: normalized));
      }
    } catch (_) {}
  }

  addIfExists('主目录 ~', Platform.environment['HOME']);
  addIfExists('根目录 /', '/');
  addIfExists('/tmp', '/tmp');
  addIfExists('/mnt', '/mnt');
  addIfExists('/media', '/media');
  return roots;
}

/// Returns default initial local directory for Dual-Pane Local Explorer.
Future<String> resolveDefaultLocalExplorerPath() async {
  try {
    if (isDesktopPlatform) {
      final home = Platform.isWindows
          ? (Platform.environment['USERPROFILE'] ??
                Platform.environment['HOME'])
          : (Platform.environment['HOME'] ??
                Platform.environment['USERPROFILE']);
      if (home != null && home.isNotEmpty && await Directory(home).exists()) {
        return home;
      }
    }
    final docs = await getApplicationDocumentsDirectory();
    if (await docs.exists()) return docs.path;
  } catch (_) {}
  return Directory.current.path;
}

String _sanitizeFileName(String raw, {required String fallback}) {
  final base = p.basename(raw.trim());
  final cleaned = base.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_');
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
    return fallback;
  }
  return cleaned;
}
