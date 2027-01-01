import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'platform_file_io.dart';

const String kDefaultAppVersion = '2.2.3';
const String kAppVersion = String.fromEnvironment(
  'ORBIT_APP_VERSION',
  defaultValue: kDefaultAppVersion,
);

const String kDefaultUpdateRepo = '1823616178/termius-app-flutter';
const String kUpdateRepo = String.fromEnvironment(
  'ORBIT_UPDATE_REPO',
  defaultValue: kDefaultUpdateRepo,
);

class AppUpdateException implements Exception {
  const AppUpdateException(this.message);
  final String message;

  @override
  String toString() => message;
}

class AppUpdateCancelToken {
  bool _cancelled = false;
  void Function()? _onCancel;

  bool get isCancelled => _cancelled;

  void attach(void Function() onCancel) {
    _onCancel = onCancel;
    if (_cancelled) {
      onCancel();
    }
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final cb = _onCancel;
    _onCancel = null;
    cb?.call();
  }
}

class AppReleaseAsset {
  const AppReleaseAsset({
    required this.name,
    required this.downloadUrl,
    required this.size,
    this.sha256,
  });

  final String name;
  final String downloadUrl;
  final int size;
  final String? sha256;

  factory AppReleaseAsset.fromGitHubJson(Map<String, dynamic> j) =>
      AppReleaseAsset(
        name: j['name'] as String? ?? '',
        downloadUrl: j['browser_download_url'] as String? ?? '',
        size: (j['size'] as num?)?.toInt() ?? 0,
      );
}

class AppReleaseInfo {
  const AppReleaseInfo({
    required this.tagName,
    required this.version,
    required this.title,
    required this.notes,
    required this.htmlUrl,
    required this.publishedAt,
    this.prerelease = false,
    this.installerAsset,
    this.checksumAsset,
    this.manifestAsset,
  });

  final String tagName;
  final String version;
  final String title;
  final String notes;
  final String htmlUrl;
  final String publishedAt;
  final bool prerelease;
  final AppReleaseAsset? installerAsset;
  final AppReleaseAsset? checksumAsset;
  final AppReleaseAsset? manifestAsset;

  static AppReleaseInfo fromGitHubJson(
    Map<String, dynamic> j, {
    String? operatingSystem,
  }) {
    final tagName = (j['tag_name'] as String? ?? '').trim();
    final version = normalizeVersion(tagName);
    final rawName = (j['name'] as String? ?? '').trim();
    final title = rawName.isNotEmpty
        ? rawName
        : (tagName.isNotEmpty ? tagName : 'v$version');
    final notes = (j['body'] as String? ?? '').trim();
    final htmlUrl = (j['html_url'] as String? ?? '').trim();
    final publishedAt = (j['published_at'] as String? ?? '').trim();
    final prerelease = j['prerelease'] as bool? ?? false;

    final rawAssets = (j['assets'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(AppReleaseAsset.fromGitHubJson)
        .where((a) => a.name.isNotEmpty && a.downloadUrl.isNotEmpty)
        .toList(growable: false);

    final installer = selectPlatformReleaseAsset(
      rawAssets,
      operatingSystem: operatingSystem,
    );

    AppReleaseAsset? checksum;
    if (installer != null) {
      final exactName = '${installer.name}.sha256'.toLowerCase();
      checksum = rawAssets
          .where((a) => a.name.toLowerCase() == exactName)
          .firstOrNull;
      checksum ??= rawAssets
          .where(
            (a) =>
                a.name.toLowerCase().endsWith('.sha256') ||
                a.name.toLowerCase().contains('sha256sums'),
          )
          .firstOrNull;
    }

    final manifest = rawAssets
        .where((a) => a.name.toLowerCase() == 'latest.json')
        .firstOrNull;

    return AppReleaseInfo(
      tagName: tagName.isNotEmpty ? tagName : 'v$version',
      version: version,
      title: title,
      notes: notes,
      htmlUrl: htmlUrl,
      publishedAt: publishedAt,
      prerelease: prerelease,
      installerAsset: installer,
      checksumAsset: checksum,
      manifestAsset: manifest,
    );
  }
}

enum AppUpdatePhase {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  readyToInstall,
  error,
}

class AppUpdateState {
  const AppUpdateState({
    required this.currentVersion,
    this.phase = AppUpdatePhase.idle,
    this.latestRelease,
    this.downloadedPath,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.errorMessage,
    this.checkedAt,
  });

  final String currentVersion;
  final AppUpdatePhase phase;
  final AppReleaseInfo? latestRelease;
  final String? downloadedPath;
  final int downloadedBytes;
  final int totalBytes;
  final String? errorMessage;
  final DateTime? checkedAt;

  double? get progress =>
      totalBytes > 0 ? (downloadedBytes / totalBytes).clamp(0.0, 1.0) : null;

  bool get hasUpdate =>
      latestRelease != null &&
      (phase == AppUpdatePhase.available ||
          phase == AppUpdatePhase.downloading ||
          phase == AppUpdatePhase.readyToInstall);

  bool get isBusy =>
      phase == AppUpdatePhase.checking || phase == AppUpdatePhase.downloading;

  AppUpdateState copyWith({
    String? currentVersion,
    AppUpdatePhase? phase,
    AppReleaseInfo? latestRelease,
    bool clearLatestRelease = false,
    String? downloadedPath,
    bool clearDownloadedPath = false,
    int? downloadedBytes,
    int? totalBytes,
    String? errorMessage,
    bool clearErrorMessage = false,
    DateTime? checkedAt,
  }) => AppUpdateState(
    currentVersion: currentVersion ?? this.currentVersion,
    phase: phase ?? this.phase,
    latestRelease: clearLatestRelease
        ? null
        : (latestRelease ?? this.latestRelease),
    downloadedPath: clearDownloadedPath
        ? null
        : (downloadedPath ?? this.downloadedPath),
    downloadedBytes: downloadedBytes ?? this.downloadedBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    errorMessage: clearErrorMessage
        ? null
        : (errorMessage ?? this.errorMessage),
    checkedAt: checkedAt ?? this.checkedAt,
  );
}

/// Strips a leading `v`/`V` prefix and whitespace from a release tag or version string.
String normalizeVersion(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '0.0.0';
  return trimmed.startsWith('v') || trimmed.startsWith('V')
      ? trimmed.substring(1).trim()
      : trimmed;
}

/// Compares two semantic version strings (`v1.2.3`, `1.2.3+4`, `1.2.3-beta.1`).
///
/// Returns `< 0` if [a] < [b], `0` if equal, `> 0` if [a] > [b].
int compareSemanticVersions(String a, String b) {
  final pa = _ParsedSemVer.parse(a);
  final pb = _ParsedSemVer.parse(b);

  final maxLen = pa.core.length > pb.core.length
      ? pa.core.length
      : pb.core.length;
  for (var i = 0; i < maxLen; i++) {
    final va = i < pa.core.length ? pa.core[i] : 0;
    final vb = i < pb.core.length ? pb.core[i] : 0;
    if (va != vb) return va.compareTo(vb);
  }

  if (pa.prerelease.isEmpty && pb.prerelease.isEmpty) return 0;
  if (pa.prerelease.isEmpty) return 1;
  if (pb.prerelease.isEmpty) return -1;

  final preLen = pa.prerelease.length < pb.prerelease.length
      ? pa.prerelease.length
      : pb.prerelease.length;
  for (var i = 0; i < preLen; i++) {
    final sa = pa.prerelease[i];
    final sb = pb.prerelease[i];
    if (sa == sb) continue;
    final na = int.tryParse(sa);
    final nb = int.tryParse(sb);
    if (na != null && nb != null) return na.compareTo(nb);
    if (na != null) return -1;
    if (nb != null) return 1;
    return sa.compareTo(sb);
  }
  return pa.prerelease.length.compareTo(pb.prerelease.length);
}

class _ParsedSemVer {
  const _ParsedSemVer(this.core, this.prerelease);
  final List<int> core;
  final List<String> prerelease;

  factory _ParsedSemVer.parse(String raw) {
    final clean = normalizeVersion(raw).split('+').first;
    final dashIdx = clean.indexOf('-');
    final corePart = dashIdx >= 0 ? clean.substring(0, dashIdx) : clean;
    final prePart = dashIdx >= 0 ? clean.substring(dashIdx + 1) : '';
    final core = corePart
        .split('.')
        .map((seg) => int.tryParse(seg.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0)
        .toList(growable: false);
    final pre = prePart.isEmpty
        ? const <String>[]
        : prePart.split('.').where((s) => s.isNotEmpty).toList(growable: false);
    return _ParsedSemVer(core, pre);
  }
}

/// Selects the most appropriate installer asset for [operatingSystem].
AppReleaseAsset? selectPlatformReleaseAsset(
  List<AppReleaseAsset> assets, {
  String? operatingSystem,
  String? platformVersion,
}) {
  if (assets.isEmpty) return null;
  final os = (operatingSystem ?? Platform.operatingSystem).toLowerCase();

  if (os == 'windows') {
    final msis = assets
        .where((a) => a.name.toLowerCase().endsWith('.msi'))
        .toList(growable: false);
    if (msis.isNotEmpty) {
      return msis
              .where(
                (a) =>
                    a.name.toLowerCase().contains('x64') ||
                    a.name.toLowerCase().contains('amd64'),
              )
              .firstOrNull ??
          msis.first;
    }
    return assets
        .where((a) => a.name.toLowerCase().endsWith('.exe'))
        .firstOrNull;
  }

  if (os == 'linux') {
    final isArm64 =
        Platform.version.toLowerCase().contains('arm64') ||
        Platform.version.toLowerCase().contains('aarch64');
    bool matchesArch(AppReleaseAsset a) {
      final lower = a.name.toLowerCase();
      return isArm64
          ? (lower.contains('arm64') || lower.contains('aarch64'))
          : (lower.contains('amd64') ||
                lower.contains('x86_64') ||
                lower.contains('x64'));
    }

    final debs = assets
        .where((a) => a.name.toLowerCase().endsWith('.deb'))
        .toList(growable: false);
    if (debs.isNotEmpty) {
      return debs.where(matchesArch).firstOrNull ?? debs.first;
    }
    final appImages = assets
        .where((a) => a.name.toLowerCase().endsWith('.appimage'))
        .toList(growable: false);
    if (appImages.isNotEmpty) {
      return appImages.where(matchesArch).firstOrNull ?? appImages.first;
    }
    return null;
  }

  if (os == 'android') {
    final apks = assets
        .where((a) => a.name.toLowerCase().endsWith('.apk'))
        .toList(growable: false);
    if (apks.isEmpty) return null;
    final version = (platformVersion ?? Platform.version).toLowerCase();
    final isX64 = version.contains('x64') || version.contains('x86_64');
    bool matchesArch(AppReleaseAsset a) {
      final lower = a.name.toLowerCase();
      if (isX64) {
        return (lower.contains('x86_64') || lower.contains('x64')) &&
            !lower.contains('arm64');
      }
      return lower.contains('arm64-v8a') ||
          (lower.contains('arm64') && !lower.contains('x86_64'));
    }

    return apks.where(matchesArch).firstOrNull ??
        apks
            .where((a) => a.name.toLowerCase().contains('arm64'))
            .firstOrNull ??
        apks.first;
  }

  if (os == 'macos') {
    return assets
            .where((a) => a.name.toLowerCase().endsWith('.dmg'))
            .firstOrNull ??
        assets.where((a) => a.name.toLowerCase().endsWith('.zip')).firstOrNull;
  }

  return null;
}

bool _isLoopbackHost(String host) {
  final h = host.toLowerCase();
  if (h == 'localhost' || h == '::1' || h == '[::1]') return true;
  final addr = InternetAddress.tryParse(h);
  return addr != null && addr.isLoopback;
}

/// Only `https://` is accepted; plain HTTP is limited to loopback hosts so
/// local test servers still work without weakening the real update channel.
bool _isSecureDownloadUri(Uri? uri) {
  if (uri == null || !uri.hasScheme) return false;
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'https') return true;
  if (scheme != 'http') return false;
  return _isLoopbackHost(uri.host);
}

/// Extracts a 64-character lowercase SHA-256 hex digest from checksum file text.
///
/// When [expectedFileName] is given, only a matching file name is accepted;
/// a single unnamed digest (for example `sha256sum` output without a file
/// name) is also accepted. Other entries' digests are never returned.
String? parseSha256Checksum(String raw, {String? expectedFileName}) {
  final target = expectedFileName?.trim().toLowerCase();
  final hexRegex = RegExp(r'^([0-9a-fA-F]{64})(?:\s+\*?(.+))?$');
  String? unnamed;
  String? first;
  for (final rawLine in raw.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final match = hexRegex.firstMatch(line);
    if (match == null) continue;
    final hash = match.group(1)!.toLowerCase();
    final name = match.group(2)?.trim().toLowerCase();
    if (name == null || name.isEmpty) {
      unnamed ??= hash;
      first ??= hash;
      continue;
    }
    first ??= hash;
    if (target == null) continue;
    final base = name.split(RegExp(r'[/\\]')).last;
    if (base == target || name == target) {
      return hash;
    }
  }
  if (target == null) return first;
  return unnamed;
}

/// Computes the lowercase hex SHA-256 digest of [bytes] (FIPS 180-4, zero external deps).
String sha256Hex(List<int> bytes) {
  final hasher = _Sha256Hasher();
  hasher.add(bytes);
  return hasher.finalizeHex();
}

/// Streams [file] in 64 KiB chunks and returns its lowercase hex SHA-256 digest.
Future<String> computeFileSha256(File file) async {
  final hasher = _Sha256Hasher();
  await for (final chunk in file.openRead()) {
    hasher.add(chunk);
  }
  return hasher.finalizeHex();
}

class _Sha256Hasher {
  static const List<int> _k = [
    0x428a2f98,
    0x71374491,
    0xb5c0fbcf,
    0xe9b5dba5,
    0x3956c25b,
    0x59f111f1,
    0x923f82a4,
    0xab1c5ed5,
    0xd807aa98,
    0x12835b01,
    0x243185be,
    0x550c7dc3,
    0x72be5d74,
    0x80deb1fe,
    0x9bdc06a7,
    0xc19bf174,
    0xe49b69c1,
    0xefbe4786,
    0x0fc19dc6,
    0x240ca1cc,
    0x2de92c6f,
    0x4a7484aa,
    0x5cb0a9dc,
    0x76f988da,
    0x983e5152,
    0xa831c66d,
    0xb00327c8,
    0xbf597fc7,
    0xc6e00bf3,
    0xd5a79147,
    0x06ca6351,
    0x14292967,
    0x27b70a85,
    0x2e1b2138,
    0x4d2c6dfc,
    0x53380d13,
    0x650a7354,
    0x766a0abb,
    0x81c2c92e,
    0x92722c85,
    0xa2bfe8a1,
    0xa81a664b,
    0xc24b8b70,
    0xc76c51a3,
    0xd192e819,
    0xd6990624,
    0xf40e3585,
    0x106aa070,
    0x19a4c116,
    0x1e376c08,
    0x2748774c,
    0x34b0bcb5,
    0x391c0cb3,
    0x4ed8aa4a,
    0x5b9cca4f,
    0x682e6ff3,
    0x748f82ee,
    0x78a5636f,
    0x84c87814,
    0x8cc70208,
    0x90befffa,
    0xa4506ceb,
    0xbef9a3f7,
    0xc67178f2,
  ];

  final Uint32List _h = Uint32List.fromList([
    0x6a09e667,
    0xbb67ae85,
    0x3c6ef372,
    0xa54ff53a,
    0x510e527f,
    0x9b05688c,
    0x1f83d9ab,
    0x5be0cd19,
  ]);
  final Uint8List _block = Uint8List(64);
  final Uint32List _w = Uint32List(64);
  int _blockLen = 0;
  int _totalBytes = 0;

  void add(List<int> data) {
    var offset = 0;
    final len = data.length;
    _totalBytes += len;
    if (_blockLen > 0) {
      final take = (64 - _blockLen).clamp(0, len);
      for (var i = 0; i < take; i++) {
        _block[_blockLen + i] = data[i];
      }
      _blockLen += take;
      offset += take;
      if (_blockLen == 64) {
        _compress(_block, 0);
        _blockLen = 0;
      }
    }
    while (offset + 64 <= len) {
      _compress(data, offset);
      offset += 64;
    }
    while (offset < len) {
      _block[_blockLen++] = data[offset++];
    }
  }

  String finalizeHex() {
    final bitLen = _totalBytes * 8;
    _block[_blockLen++] = 0x80;
    if (_blockLen > 56) {
      while (_blockLen < 64) {
        _block[_blockLen++] = 0;
      }
      _compress(_block, 0);
      _blockLen = 0;
    }
    while (_blockLen < 56) {
      _block[_blockLen++] = 0;
    }
    final high = (bitLen ~/ 0x100000000) & 0xffffffff;
    final low = bitLen & 0xffffffff;
    _block[56] = (high >> 24) & 0xff;
    _block[57] = (high >> 16) & 0xff;
    _block[58] = (high >> 8) & 0xff;
    _block[59] = high & 0xff;
    _block[60] = (low >> 24) & 0xff;
    _block[61] = (low >> 16) & 0xff;
    _block[62] = (low >> 8) & 0xff;
    _block[63] = low & 0xff;
    _compress(_block, 0);
    _blockLen = 0;

    final sb = StringBuffer();
    for (var i = 0; i < 8; i++) {
      sb.write(_h[i].toRadixString(16).padLeft(8, '0'));
    }
    return sb.toString();
  }

  @pragma('vm:prefer-inline')
  static int _rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xffffffff;

  void _compress(List<int> src, int offset) {
    for (var i = 0; i < 16; i++) {
      final j = offset + i * 4;
      _w[i] =
          ((src[j] & 0xff) << 24) |
          ((src[j + 1] & 0xff) << 16) |
          ((src[j + 2] & 0xff) << 8) |
          (src[j + 3] & 0xff);
    }
    for (var i = 16; i < 64; i++) {
      final s0 =
          _rotr(_w[i - 15], 7) ^ _rotr(_w[i - 15], 18) ^ (_w[i - 15] >>> 3);
      final s1 =
          _rotr(_w[i - 2], 17) ^ _rotr(_w[i - 2], 19) ^ (_w[i - 2] >>> 10);
      _w[i] = (_w[i - 16] + s0 + _w[i - 7] + s1) & 0xffffffff;
    }

    var a = _h[0];
    var b = _h[1];
    var c = _h[2];
    var d = _h[3];
    var e = _h[4];
    var f = _h[5];
    var g = _h[6];
    var h = _h[7];

    for (var i = 0; i < 64; i++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 = (h + s1 + ch + _k[i] + _w[i]) & 0xffffffff;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }

    _h[0] = (_h[0] + a) & 0xffffffff;
    _h[1] = (_h[1] + b) & 0xffffffff;
    _h[2] = (_h[2] + c) & 0xffffffff;
    _h[3] = (_h[3] + d) & 0xffffffff;
    _h[4] = (_h[4] + e) & 0xffffffff;
    _h[5] = (_h[5] + f) & 0xffffffff;
    _h[6] = (_h[6] + g) & 0xffffffff;
    _h[7] = (_h[7] + h) & 0xffffffff;
  }
}

typedef UpdateHttpClientFactory = HttpClient Function();
typedef UpdateDirResolver = Future<Directory> Function();
typedef UpdateInstallerLauncher = Future<bool> Function(String filePath);

class AppUpdateService {
  AppUpdateService({
    String? repo,
    String? currentVersion,
    String? operatingSystem,
    Uri? latestReleaseEndpoint,
    UpdateHttpClientFactory? httpClientFactory,
    UpdateDirResolver? updatesDirResolver,
    UpdateInstallerLauncher? installerLauncher,
  }) : repo = (repo ?? kUpdateRepo).trim().isNotEmpty
           ? (repo ?? kUpdateRepo).trim()
           : kDefaultUpdateRepo,
       currentVersion = normalizeVersion(currentVersion ?? kAppVersion),
       operatingSystem = operatingSystem ?? Platform.operatingSystem,
       _latestReleaseEndpoint = latestReleaseEndpoint,
       _httpClientFactory = httpClientFactory ?? HttpClient.new,
       _updatesDirResolver = updatesDirResolver ?? _defaultUpdatesDir,
       _installerLauncher = installerLauncher ?? _defaultLaunchInstaller;

  final String repo;
  final String currentVersion;
  final String operatingSystem;
  final Uri? _latestReleaseEndpoint;
  final UpdateHttpClientFactory _httpClientFactory;
  final UpdateDirResolver _updatesDirResolver;
  final UpdateInstallerLauncher _installerLauncher;

  Uri get latestReleaseApiUri =>
      _latestReleaseEndpoint ??
      Uri.parse('https://api.github.com/repos/$repo/releases/latest');

  String get releasesPageUrl => 'https://github.com/$repo/releases';

  static const int _maxRedirects = 5;

  /// Performs a GET request while manually validating every redirect hop so an
  /// `https://` release or checksum URL can never silently downgrade to plain
  /// HTTP on a non-loopback host.
  Future<HttpClientResponse> _getFollowingSecureRedirects(
    HttpClient client,
    Uri initialUri, {
    required Duration requestTimeout,
    required Duration responseTimeout,
    Map<String, String>? headers,
  }) async {
    var currentUri = initialUri;
    for (var hop = 0; hop <= _maxRedirects; hop++) {
      if (!_isSecureDownloadUri(currentUri)) {
        throw const AppUpdateException('安装包下载地址无效：仅支持 HTTPS 下载');
      }
      final req = await client.getUrl(currentUri).timeout(requestTimeout);
      req.followRedirects = false;
      req.headers.set(
        HttpHeaders.userAgentHeader,
        'JianLai-Orbit/$currentVersion',
      );
      headers?.forEach(req.headers.set);
      final res = await req.close().timeout(responseTimeout);
      final isRedirect =
          res.statusCode == HttpStatus.movedPermanently ||
          res.statusCode == HttpStatus.found ||
          res.statusCode == HttpStatus.seeOther ||
          res.statusCode == HttpStatus.temporaryRedirect ||
          res.statusCode == HttpStatus.permanentRedirect;
      if (!isRedirect) {
        return res;
      }
      final location = res.headers.value(HttpHeaders.locationHeader);
      await res.drain<void>().catchError((_) {});
      if (location == null || location.trim().isEmpty) {
        throw AppUpdateException('下载重定向缺少目标地址（HTTP ${res.statusCode}）');
      }
      if (hop == _maxRedirects) {
        throw const AppUpdateException('下载重定向次数过多');
      }
      final nextUri = currentUri.resolve(location.trim());
      if (!_isSecureDownloadUri(nextUri)) {
        throw const AppUpdateException('下载重定向到不安全的非 HTTPS 地址，已拒绝');
      }
      currentUri = nextUri;
    }
    throw const AppUpdateException('下载重定向次数过多');
  }

  Future<AppReleaseInfo?> fetchLatestRelease() async {
    final client = _httpClientFactory();
    client.connectionTimeout = const Duration(seconds: 15);
    try {
      final res = await _getFollowingSecureRedirects(
        client,
        latestReleaseApiUri,
        requestTimeout: const Duration(seconds: 15),
        responseTimeout: const Duration(seconds: 15),
        headers: const {
          HttpHeaders.acceptHeader: 'application/vnd.github+json',
        },
      );
      final body = await utf8
          .decodeStream(res)
          .timeout(const Duration(seconds: 15));

      if (res.statusCode == 404) {
        return null;
      }
      if (res.statusCode == 403) {
        throw const AppUpdateException('GitHub API 请求频率受限，请稍后重试或前往发布页手动下载');
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw AppUpdateException('检查更新失败（HTTP ${res.statusCode}）');
      }

      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        throw const AppUpdateException('更新元数据格式无效');
      }
      return AppReleaseInfo.fromGitHubJson(
        decoded,
        operatingSystem: operatingSystem,
      );
    } on AppUpdateException {
      rethrow;
    } on TimeoutException {
      throw const AppUpdateException('检查更新超时，请检查网络连接后重试');
    } on SocketException catch (e) {
      throw AppUpdateException('无法连接更新服务器：${e.message}');
    } catch (e) {
      throw AppUpdateException('检查更新失败：$e');
    } finally {
      client.close(force: true);
    }
  }

  Future<String?> _resolveExpectedSha256(AppReleaseInfo release) async {
    final asset = release.installerAsset;
    if (asset == null) return null;
    if (asset.sha256 != null && asset.sha256!.length == 64) {
      return asset.sha256!.toLowerCase();
    }
    if (release.checksumAsset != null) {
      final text = await _fetchSmallText(release.checksumAsset!.downloadUrl);
      if (text != null) {
        final parsed = parseSha256Checksum(text, expectedFileName: asset.name);
        if (parsed != null) return parsed;
      }
    }
    if (release.manifestAsset != null) {
      final text = await _fetchSmallText(release.manifestAsset!.downloadUrl);
      if (text != null) {
        try {
          final decoded = jsonDecode(text);
          if (decoded is Map<String, dynamic>) {
            final manifestKeys = switch (operatingSystem.toLowerCase()) {
              'windows' => const ['windowsX64'],
              'linux' => const ['linuxAmd64', 'linuxArm64', 'linux'],
              'macos' => const ['macosArm64', 'macosX64', 'macos'],
              'android' => const ['androidArm64', 'android'],
              _ => const <String>[],
            };
            for (final key in manifestKeys) {
              final entry = decoded[key];
              if (entry is Map<String, dynamic>) {
                final sha = (entry['sha256'] as String? ?? '')
                    .trim()
                    .toLowerCase();
                final name = (entry['fileName'] as String? ?? '')
                    .trim()
                    .toLowerCase();
                if (sha.length == 64 &&
                    (name.isEmpty || name == asset.name.toLowerCase())) {
                  return sha;
                }
              }
            }
          }
        } catch (_) {}
      }
    }
    return null;
  }

  Future<String?> _fetchSmallText(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !_isSecureDownloadUri(uri)) {
      return null;
    }
    final client = _httpClientFactory();
    client.connectionTimeout = const Duration(seconds: 12);
    try {
      final res = await _getFollowingSecureRedirects(
        client,
        uri,
        requestTimeout: const Duration(seconds: 12),
        responseTimeout: const Duration(seconds: 12),
      );
      if (res.statusCode < 200 || res.statusCode >= 300) return null;
      return await utf8.decodeStream(res).timeout(const Duration(seconds: 12));
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<String> downloadInstaller(
    AppReleaseInfo release, {
    void Function(int receivedBytes, int totalBytes)? onProgress,
    AppUpdateCancelToken? cancelToken,
  }) async {
    final asset = release.installerAsset;
    if (asset == null || asset.downloadUrl.isEmpty) {
      throw const AppUpdateException('当前平台暂无可自动下载的安装包，请前往发布页手动下载');
    }
    final uri = Uri.tryParse(asset.downloadUrl);
    if (uri == null || !_isSecureDownloadUri(uri)) {
      throw const AppUpdateException('安装包下载地址无效：仅支持 HTTPS 下载');
    }

    final expectedSha256 = await _resolveExpectedSha256(release);
    if (expectedSha256 == null) {
      throw const AppUpdateException(
        '未找到安装包的 SHA-256 校验值，已拒绝自动安装，请前往发布页手动下载',
      );
    }
    if (cancelToken?.isCancelled == true) {
      throw const AppUpdateException('已取消下载更新');
    }

    final dir = await _updatesDirResolver();
    await dir.create(recursive: true);
    final safeName = asset.name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final finalFile = File(p.join(dir.path, safeName));
    final partFile = File('${finalFile.path}.part');

    // Reuse an already-downloaded file when its SHA-256 matches the release checksum.
    if (await finalFile.exists()) {
      final existingHash = await computeFileSha256(finalFile);
      if (existingHash == expectedSha256) {
        final len = await finalFile.length();
        onProgress?.call(len, len);
        return finalFile.path;
      }
    }

    final client = _httpClientFactory();
    client.connectionTimeout = const Duration(seconds: 20);
    cancelToken?.attach(() => client.close(force: true));

    IOSink? sink;
    try {
      final res = await _getFollowingSecureRedirects(
        client,
        uri,
        requestTimeout: const Duration(seconds: 20),
        responseTimeout: const Duration(seconds: 30),
      );
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw AppUpdateException('下载安装包失败（HTTP ${res.statusCode}）');
      }

      final total = res.contentLength > 0 ? res.contentLength : asset.size;
      var received = 0;
      final hasher = _Sha256Hasher();
      sink = partFile.openWrite();

      await for (final chunk in res) {
        if (cancelToken?.isCancelled == true) {
          throw const AppUpdateException('已取消下载更新');
        }
        sink.add(chunk);
        hasher.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }

      await sink.flush();
      await sink.close();
      sink = null;

      if (cancelToken?.isCancelled == true) {
        throw const AppUpdateException('已取消下载更新');
      }

      final actualHash = hasher.finalizeHex();
      if (actualHash != expectedSha256) {
        throw const AppUpdateException('安装包 SHA-256 校验失败，文件可能已损坏，已终止安装');
      }

      if (await finalFile.exists()) {
        await finalFile.delete();
      }
      await partFile.rename(finalFile.path);
      return finalFile.path;
    } on AppUpdateException {
      await _safeCleanup(sink, partFile);
      rethrow;
    } catch (e) {
      await _safeCleanup(sink, partFile);
      if (cancelToken?.isCancelled == true) {
        throw const AppUpdateException('已取消下载更新');
      }
      throw AppUpdateException('下载安装包失败：$e');
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> launchInstaller(String filePath) => _installerLauncher(filePath);

  static Future<void> _safeCleanup(IOSink? sink, File partFile) async {
    try {
      await sink?.close();
    } catch (_) {}
    try {
      if (await partFile.exists()) {
        await partFile.delete();
      }
    } catch (_) {}
  }

  static Future<Directory> _defaultUpdatesDir() async {
    final temp = await getTemporaryDirectory();
    return Directory(p.join(temp.path, 'orbit_updates'));
  }

  static Future<bool> _defaultLaunchInstaller(String filePath) async {
    final trimmed = filePath.trim();
    if (trimmed.isEmpty || !File(trimmed).existsSync()) return false;
    try {
      if (Platform.isWindows && trimmed.toLowerCase().endsWith('.msi')) {
        await Process.start('msiexec.exe', [
          '/i',
          trimmed,
        ], mode: ProcessStartMode.detached);
        return true;
      }
      if (Platform.isLinux && trimmed.toLowerCase().endsWith('.appimage')) {
        await Process.run('chmod', ['+x', trimmed]);
        await Process.start(trimmed, const [], mode: ProcessStartMode.detached);
        return true;
      }
      if (Platform.isAndroid && trimmed.toLowerCase().endsWith('.apk')) {
        return await openAndroidApkInstaller(trimmed);
      }
      return await openWithSystemDefaultApp(trimmed);
    } catch (_) {
      return false;
    }
  }
}
