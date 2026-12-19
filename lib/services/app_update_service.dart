// Phase 1 Android update system (sideload channel).
//
// The backend's GET /api/v1/app/update manifest is the only source of
// the download URL, expected size and SHA-256. A downloaded APK is
// never handed to Android's installer until both checks match the
// manifest. Installing stays user-initiated: this service only opens
// Android's own package installer; the user confirms there.
//
// The Play flavor will use Google Play In-App Updates in a later phase
// and must not include the sideload download/install path.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import 'api_service.dart';

/// Compile-time channel selected by the build flavor.
///
/// `sideload` (default) is Uptodown/website/other-store builds. `play`
/// builds must never self-install APKs; their update path is added in
/// Phase 3.
const String kAppUpdateChannel = String.fromEnvironment(
  'APP_CHANNEL',
  defaultValue: 'sideload',
);

const String kAppUpdateCheckFailed = "Couldn't check for updates — Try again.";
const String kAppUpdateDownloadFailed = 'Download failed — Try again.';
const String kAppUpdateVerificationFailed =
    'Verification failed — Try again.';
const String kAppUpdateInstallFailed =
    "Couldn't open the Android installer — Try again.";
const String kAppUpdateFileUnusable =
    'The update file on this phone is no longer usable — download it again.';

final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

// Resumable APK transfer budget (see downloadUpdateFile). The 69 MB
// sideload APK is fetched over a phone connection, where a half-open
// socket is normal; these bounds keep a stuck transfer from looping
// forever while leaving slow-but-moving downloads alone.
const Duration _kApkConnectTimeout = Duration(seconds: 20);
const Duration _kApkStallTimeout = Duration(minutes: 2);
const int _kApkMaxAttempts = 40;
const int _kApkMaxNoProgressAttempts = 5;
const Duration _kApkRetryBaseDelay = Duration(milliseconds: 300);

/// The installed app version read from the platform.
class AppVersion {
  const AppVersion(this.versionName, this.versionCode);

  final String versionName;
  final int versionCode;
}

/// One release from the backend manifest.
class AppUpdateInfo {
  const AppUpdateInfo({
    required this.versionCode,
    required this.versionName,
    required this.apkUrl,
    required this.sha256,
    required this.sizeBytes,
    required this.releaseNotes,
    required this.publishedAt,
  });

  final int versionCode;
  final String versionName;
  final String apkUrl;
  final String sha256;
  final int sizeBytes;
  final String releaseNotes;
  final String publishedAt;

  /// Parses `{"update": {...} | null}` from GET /api/v1/app/update.
  ///
  /// Returns null when no release is published, and throws
  /// [FormatException] for a malformed manifest so a bad response can
  /// never enable an install.
  static AppUpdateInfo? fromManifestResponse(Object? decoded) {
    if (decoded is! Map) {
      throw const FormatException('Malformed release manifest');
    }
    final raw = decoded['update'];
    if (raw == null) return null;
    if (raw is! Map) {
      throw const FormatException('Malformed release manifest');
    }

    final versionCode = raw['version_code'];
    final versionName = raw['version_name'];
    final apkUrl = raw['apk_url'];
    final sha256 = raw['sha256'];
    final sizeBytes = raw['size_bytes'];
    final releaseNotes = raw['release_notes'];
    final publishedAt = raw['published_at'];

    if (versionCode is! int || versionCode < 1) {
      throw const FormatException('Malformed release version_code');
    }
    if (versionName is! String || versionName.trim().isEmpty) {
      throw const FormatException('Malformed release version_name');
    }
    if (apkUrl is! String || !apkUrl.startsWith('https://')) {
      throw const FormatException('Malformed release apk_url');
    }
    if (sha256 is! String || !_sha256Pattern.hasMatch(sha256)) {
      throw const FormatException('Malformed release sha256');
    }
    if (sizeBytes is! int || sizeBytes < 1) {
      throw const FormatException('Malformed release size_bytes');
    }

    return AppUpdateInfo(
      versionCode: versionCode,
      versionName: versionName.trim(),
      apkUrl: apkUrl,
      sha256: sha256,
      sizeBytes: sizeBytes,
      releaseNotes: releaseNotes is String ? releaseNotes : '',
      publishedAt: publishedAt is String ? publishedAt : '',
    );
  }
}

enum AppUpdatePhase {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  verifying,
  readyToInstall,
  installing,
  failed,
}

enum AppInstallOutcome { started, needsPermission, unsupported, failed }

typedef InstalledVersionReader = Future<AppVersion> Function();
typedef SelfUpdateSupportProbe = Future<bool?> Function();
typedef ReleaseFetcher = Future<AppUpdateInfo?> Function();
typedef UpdateFileDownloader = Future<void> Function({
  required String url,
  required String destinationPath,
  required void Function(int received, int total) onProgress,
  required CancelToken cancelToken,
});
typedef UpdateInstaller = Future<AppInstallOutcome> Function(String path);
typedef TempDirectoryReader = Future<Directory> Function();

/// Fetches GET /api/v1/app/update from the configured online backend.
Future<AppUpdateInfo?> fetchLatestAppRelease({http.Client? client}) async {
  final base = ApiService.onlineBaseUrl.replaceFirst(RegExp(r'/+$'), '');
  final ownsClient = client == null;
  final httpClient = client ?? http.Client();
  try {
    final response = await httpClient
        .get(Uri.parse('$base/api/v1/app/update'))
        .timeout(const Duration(seconds: 10));
    if (response.statusCode != 200) {
      throw HttpException(
        'Release manifest request failed: ${response.statusCode}',
      );
    }
    return AppUpdateInfo.fromManifestResponse(jsonDecode(response.body));
  } finally {
    if (ownsClient) httpClient.close();
  }
}

Future<AppVersion> _defaultReadInstalledVersion() async {
  final info = await PackageInfo.fromPlatform();
  final code = int.tryParse(info.buildNumber.trim());
  if (code == null || code < 0) {
    throw StateError('Unreadable installed build number');
  }
  return AppVersion(info.version.trim(), code);
}

/// Default resumable downloader for the sideload APK.
///
/// The rules are the ones ApiService.downloadFileStreamed proved for the
/// laptop transfer path (RELAY_DOWNLOAD_STABILITY_FIX_DESIGN.md §4.3):
/// the bytes already on disk are the resume offset, a continuation must
/// be a 206 that starts exactly at that offset, and a 200 on a
/// continuation means the Range was ignored or the file changed, so the
/// partial is truncated and the transfer restarts from zero. Without
/// this a dropped 69 MB download restarts from the beginning (the Phase
/// 1 gap in APP_UPDATE_ROLLOUT.md §4).
Future<void> downloadUpdateFile({
  required String url,
  required String destinationPath,
  required void Function(int received, int total) onProgress,
  required CancelToken cancelToken,
}) async {
  final client = http.Client();
  try {
    final file = File(destinationPath);
    var received = 0;
    if (await file.exists()) {
      received = await file.length();
    }
    var attempts = 0;
    var noProgress = 0;
    var lastProgressAt = received;

    void recordFailure() {
      if (received > lastProgressAt) {
        lastProgressAt = received;
        noProgress = 0;
      } else {
        noProgress++;
      }
    }

    bool exhausted() =>
        attempts >= _kApkMaxAttempts ||
        noProgress >= _kApkMaxNoProgressAttempts;

    while (true) {
      if (cancelToken.isCancelled) {
        // The partial stays as the resume point for a later attempt.
        throw HttpException('Update download cancelled');
      }
      if (exhausted()) {
        throw HttpException('Update download could not be completed');
      }
      attempts++;

      final canResume = received > 0;
      final request = http.Request('GET', Uri.parse(url));
      if (canResume) {
        request.headers[HttpHeaders.rangeHeader] = 'bytes=$received-';
      }

      final http.StreamedResponse response;
      try {
        response = await client.send(request).timeout(
          _kApkConnectTimeout,
        );
      } catch (_) {
        // Never reached the server. A continuation is worth retrying
        // with backoff; a fresh transfer fails as it always did.
        recordFailure();
        if (canResume && !exhausted()) {
          await Future.delayed(_kApkRetryBaseDelay * attempts);
          continue;
        }
        if (canResume) {
          // The retry budget is spent: report it as the download
          // failure it is, not the raw socket error underneath.
          throw HttpException('Update download could not be completed');
        }
        rethrow;
      }

      if (response.statusCode != 200 && response.statusCode != 206) {
        await response.stream.drain().catchError((_) {});
        throw HttpException(
          'Update download failed: ${response.statusCode}',
        );
      }

      // A 200 on a continuation means the Range was ignored or the file
      // changed: this body is a fresh transfer, truncate first. A 206
      // must start exactly at `received` or it cannot be appended.
      var append = false;
      var total = -1;
      if (response.statusCode == 206) {
        final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(
          response.headers[HttpHeaders.contentRangeHeader] ?? '',
        );
        if (match == null || int.parse(match.group(1)!) != received) {
          // Body does not line up with what we hold: drop the partial
          // and let the loop restart without a Range.
          received = 0;
          await response.stream.drain().catchError((_) {});
          continue;
        }
        append = true;
        final rangeTotal = int.parse(match.group(3)!);
        if (rangeTotal > 0) {
          total = rangeTotal;
          onProgress(received, total);
        }
      } else {
        if (canResume) {
          received = 0;
        }
        total = response.contentLength ?? -1;
        if (total > 0) {
          onProgress(received, total);
        }
      }

      final sink = file.openWrite(
        mode: append ? FileMode.append : FileMode.write,
      );

      try {
        // A half-open connection never closes the stream. The timer
        // resets on every chunk, so a slow but moving transfer is
        // unaffected.
        await for (final chunk in
            response.stream.timeout(_kApkStallTimeout)) {
          if (cancelToken.isCancelled) {
            await sink.close();
            throw HttpException('Update download cancelled');
          }

          sink.add(chunk);
          received += chunk.length;

          if (total > 0) {
            onProgress(received, total);
          }
        }
      } catch (_) {
        // Mid-body drop (lost connection or the stall watchdog): keep
        // what was written and retry from `received`.
        try {
          await sink.close();
        } catch (_) {
          // Closing a broken pipe must not mask the transfer error.
        }
        if (cancelToken.isCancelled) rethrow;
        recordFailure();
        // Spent retries fall through to the loop-head check, which
        // reports the failed transfer rather than the socket error.
        if (!exhausted()) {
          await Future.delayed(_kApkRetryBaseDelay * attempts);
        }
        continue;
      }
      await sink.close();

      if (total > 0 && received < total) {
        // Clean EOF but short: the transfer is incomplete, fetch the
        // rest from `received`.
        recordFailure();
        if (!exhausted()) {
          await Future.delayed(_kApkRetryBaseDelay * attempts);
          continue;
        }
        throw HttpException('Update download ended early');
      }

      return;
    }
  } finally {
    client.close();
  }
}

Future<AppInstallOutcome> installUpdateFile(String path) async {
  const channel = MethodChannel('com.jcloud.mycloud/hand_over');
  try {
    final outcome = await channel.invokeMethod<String>(
      'installApk',
      <String, Object>{'path': path},
    );
    switch (outcome) {
      case 'started':
        return AppInstallOutcome.started;
      case 'needs_permission':
        return AppInstallOutcome.needsPermission;
      case 'unsupported':
        return AppInstallOutcome.unsupported;
      default:
        return AppInstallOutcome.failed;
    }
  } on PlatformException catch (e) {
    if (e.code == 'unsupported') return AppInstallOutcome.unsupported;
    return AppInstallOutcome.failed;
  }  on MissingPluginException {
    return AppInstallOutcome.unsupported;
  }
}

/// Asks the compiled Android flavor whether this build may install its own
/// updates.
///
/// The flavor answers, so `--dart-define=APP_CHANNEL=...` is no longer the
/// only thing standing between a Play build and a 72 MB download it cannot
/// install: the play flavor compiles the permission and the installer path
/// out, and says so. A platform that does not implement the method (unit
/// tests, non-Android) answers null, which keeps the compile-time default
/// rather than overriding it.
Future<bool?> supportsSelfUpdateViaPlatform() async {
  const channel = MethodChannel('com.jcloud.mycloud/hand_over');
  try {
    return await channel.invokeMethod<bool>('supportsSelfUpdate');
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
}

/// Drives one update session for the update card.
class AppUpdateService extends ChangeNotifier {
  AppUpdateService({
    InstalledVersionReader? readInstalledVersion,
    ReleaseFetcher? fetchRelease,
    UpdateFileDownloader? downloadFile,
    UpdateInstaller? installFile,
    TempDirectoryReader? readTempDirectory,
    bool? updatesSupported,
    SelfUpdateSupportProbe? supportsSelfUpdate,
  })  : _readInstalledVersion =
            readInstalledVersion ?? _defaultReadInstalledVersion,
        _fetchRelease = fetchRelease ?? _defaultFetchRelease,
        _downloadFile = downloadFile ?? downloadUpdateFile,
        _installFile = installFile ?? installUpdateFile,
        _readTempDirectory = readTempDirectory ?? getTemporaryDirectory,
        _injectedUpdatesSupported = updatesSupported,
        _selfUpdateProbe =
            supportsSelfUpdate ?? supportsSelfUpdateViaPlatform;

  static Future<AppUpdateInfo?> _defaultFetchRelease() =>
      fetchLatestAppRelease();

  final InstalledVersionReader _readInstalledVersion;
  final ReleaseFetcher _fetchRelease;
  final UpdateFileDownloader _downloadFile;
  final UpdateInstaller _installFile;
  final TempDirectoryReader _readTempDirectory;
  final SelfUpdateSupportProbe _selfUpdateProbe;

  /// False on builds that must not self-update (the Play flavor in Phase 1).
  ///
  /// Starts at the compile-time channel and is refined from the platform by
  /// [resolveSelfUpdateSupport]: the compiled flavor owns the installer and
  /// the permission, so it decides. An injected value (tests, explicit
  /// callers) is never overridden, so a test double cannot be re-decided
  /// by a platform channel that does not exist under `flutter test`.
  bool get updatesSupported =>
      _flavorUpdatesSupported ??
      _injectedUpdatesSupported ??
      (kAppUpdateChannel == 'sideload');

  final bool? _injectedUpdatesSupported;
  bool? _flavorUpdatesSupported;

  /// Refines [updatesSupported] from the compiled flavor.
  ///
  /// Called once before the first [check]: the flavor's installer is the
  /// authority on whether this build may self-update, so a build made with
  /// the wrong `--dart-define` cannot offer a download that ends in "This
  /// build cannot install updates itself." after the bytes are already on
  /// the phone. An injected value wins, and a platform that answers null
  /// leaves the compile-time default alone.
  Future<void> resolveSelfUpdateSupport({
    SelfUpdateSupportProbe? probe,
  }) async {
    if (_injectedUpdatesSupported != null) return;
    if (_flavorUpdatesSupported != null) return;
    final supported = await (probe ?? _selfUpdateProbe)();
    if (_disposed) return;
    if (supported == null) return;
    final changed = supported != updatesSupported;
    _flavorUpdatesSupported = supported;
    if (changed) _notify();
  }

  AppUpdatePhase phase = AppUpdatePhase.idle;
  AppUpdateInfo? availableUpdate;
  AppVersion? installedVersion;
  double progress = 0;
  String? errorMessage;
  bool needsInstallPermission = false;

  String? _downloadedPath;
  CancelToken? _cancelToken;
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _cancelToken?.cancel('disposed');
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  bool _isBusy() =>
      phase == AppUpdatePhase.downloading ||
      phase == AppUpdatePhase.verifying ||
      phase == AppUpdatePhase.installing;

  /// Auto-check when Settings opens and manual "Check for updates".
  Future<void> check() async {
    if (!updatesSupported) return;
    if (phase == AppUpdatePhase.checking || _isBusy()) return;

    final wasReady =
        phase == AppUpdatePhase.readyToInstall && _downloadedPath != null;
    final readyVersion = availableUpdate?.versionCode;

    phase = AppUpdatePhase.checking;
    errorMessage = null;
    needsInstallPermission = false;
    progress = 0;
    _notify();

    try {
      final installed = await _readInstalledVersion();
      final release = await _fetchRelease();
      if (_disposed) return;

      installedVersion = installed;

      if (release == null || release.versionCode <= installed.versionCode) {
        availableUpdate = null;
        _downloadedPath = null;
        errorMessage = null;
        phase = AppUpdatePhase.upToDate;
      } else if (wasReady && release.versionCode == readyVersion) {
        availableUpdate = release;
        errorMessage = null;
        phase = AppUpdatePhase.readyToInstall;
      } else {
        availableUpdate = release;
        _downloadedPath = null;
        errorMessage = null;
        phase = AppUpdatePhase.available;
      }
    } catch (_) {
      if (_disposed) return;
      errorMessage = kAppUpdateCheckFailed;
      phase =
          (wasReady && _downloadedPath != null)
              ? AppUpdatePhase.readyToInstall
              : AppUpdatePhase.failed;
    }
    _notify();
  }

  /// Downloads the available APK and verifies size + SHA-256.
  Future<void> download() async {
    final info = availableUpdate;
    if (!updatesSupported || info == null) return;
    if (phase != AppUpdatePhase.available) return;

    errorMessage = null;
    needsInstallPermission = false;
    progress = 0;
    phase = AppUpdatePhase.downloading;
    _notify();

    final cancelToken = CancelToken();
    _cancelToken = cancelToken;
    String? destinationPath;

    try {
      final tempDir = await _readTempDirectory();
      destinationPath =
          '${tempDir.path}${Platform.pathSeparator}jcloud-update-${info.versionCode}.apk';
      await _cleanupStaleUpdateFiles(tempDir, keepPath: destinationPath);
      try {
        final existing = File(destinationPath);
        if (await existing.exists() &&
            await existing.length() > info.sizeBytes) {
          // A same-versionCode partial is always the same APK (rows are
          // immutable and keyed by version_code), so a usable prefix is
          // a resume point, not garbage. Only a partial longer than the
          // published size cannot be one.
          await existing.delete();
        }
      } catch (_) {
        // Best effort; the download truncates or fails cleanly.
      }

      await _downloadFile(
        url: info.apkUrl,
        destinationPath: destinationPath,
        onProgress: (received, total) {
          if (_disposed || _cancelToken != cancelToken) return;
          if (total > 0) {
            progress = (received / total).clamp(0.0, 1.0).toDouble();
            _notify();
          }
        },
        cancelToken: cancelToken,
      );

      if (_disposed) return;
      phase = AppUpdatePhase.verifying;
      _notify();

      final verified = await verifyApkFile(File(destinationPath), info);
      if (_disposed) return;

      if (!verified) {
        await _deleteQuietly(destinationPath);
        availableUpdate = info;
        _downloadedPath = null;
        progress = 0;
        errorMessage = kAppUpdateVerificationFailed;
        phase = AppUpdatePhase.available;
        _notify();
        return;
      }

      availableUpdate = info;
      _downloadedPath = destinationPath;
      progress = 1;
      errorMessage = null;
      phase = AppUpdatePhase.readyToInstall;
      _notify();
    } catch (_) {
      // A dropped transfer keeps its partial as the resume point: the
      // next attempt asks for `Range: bytes=<partial>-` instead of
      // restarting. Only a partial that cannot be a prefix of the
      // published APK is discarded.
      if (destinationPath != null) {
        await _deleteUnresumableQuietly(destinationPath, info.sizeBytes);
      }
      if (_disposed) return;
      availableUpdate = info;
      _downloadedPath = null;
      progress = 0;
      errorMessage =
          cancelToken.isCancelled ? null : kAppUpdateDownloadFailed;
      phase = AppUpdatePhase.available;
      _notify();
    } finally {
      if (_cancelToken == cancelToken) _cancelToken = null;
    }
  }

  void cancelDownload() {
    if (phase == AppUpdatePhase.downloading ||
        phase == AppUpdatePhase.verifying) {
      _cancelToken?.cancel('cancelled');
    }
  }

  /// Opens Android's installer for the verified APK.
  Future<void> install() async {
    final info = availableUpdate;
    final path = _downloadedPath;
    if (phase != AppUpdatePhase.readyToInstall ||
        info == null ||
        path == null) {
      return;
    }

    // A readyToInstall state can outlive the file that justified it. The
    // APK lives in the temporary directory, which Android may evict while
    // the app is backgrounded, and check() preserves the ready state
    // across that gap without re-reading the file. Re-run the same size +
    // SHA-256 check the download path used, so a vanished or altered file
    // is reported as a download problem instead of an installer failure.
    if (!await verifyApkFile(File(path), info)) {
      await _deleteQuietly(path);
      _downloadedPath = null;
      availableUpdate = info;
      progress = 0;
      errorMessage = kAppUpdateFileUnusable;
      phase = AppUpdatePhase.available;
      _notify();
      return;
    }

    errorMessage = null;
    needsInstallPermission = false;
    phase = AppUpdatePhase.installing;
    _notify();

    AppInstallOutcome outcome;
    try {
      outcome = await _installFile(path);
    } catch (_) {
      outcome = AppInstallOutcome.failed;
    }
    if (_disposed) return;

    phase = AppUpdatePhase.readyToInstall;
    switch (outcome) {
      case AppInstallOutcome.started:
        errorMessage = null;
        needsInstallPermission = false;
        break;
      case AppInstallOutcome.needsPermission:
        errorMessage = null;
        needsInstallPermission = true;
        break;
      case AppInstallOutcome.unsupported:
        errorMessage = 'This build cannot install updates itself.';
        needsInstallPermission = false;
        break;
      case AppInstallOutcome.failed:
        errorMessage = kAppUpdateInstallFailed;
        needsInstallPermission = false;
        break;
    }
    _notify();
  }

  /// True only when the file matches the manifest's byte size and hash.
  static Future<bool> verifyApkFile(File file, AppUpdateInfo info) async {
    try {
      if (!await file.exists()) return false;
      if (await file.length() != info.sizeBytes) return false;
      final digest = await sha256.bind(file.openRead()).first;
      return digest.toString() == info.sha256;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _cleanupStaleUpdateFiles(
    Directory dir, {
    required String keepPath,
  }) async {
    try {
      await for (final entity in dir.list()) {
        if (entity is! File || entity.path == keepPath) continue;
        final name = entity.uri.pathSegments.isNotEmpty
            ? entity.uri.pathSegments.last
            : '';
        if (name.startsWith('jcloud-update-') && name.endsWith('.apk')) {
          await _deleteQuietly(entity.path);
        }
      }
    } catch (_) {
      // Cleanup is best effort and must never block a download.
    }
  }

  /// Deletes [path] only when it cannot be a prefix of the published APK.
  ///
  /// Rows in `app_releases` are immutable and keyed by `version_code`, so
  /// a partial for the same version is always the same bytes; keeping it
  /// lets the next attempt resume. A file longer than `sizeBytes` fails
  /// that test and is dropped.
  static Future<void> _deleteUnresumableQuietly(
    String path,
    int sizeBytes,
  ) async {
    try {
      final file = File(path);
      if (!await file.exists()) return;
      if (await file.length() > sizeBytes) {
        await file.delete();
      }
    } catch (_) {
      // Ignore: a leftover temp file is cleaned on the next attempt.
    }
  }

  static Future<void> _deleteQuietly(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Ignore: a leftover temp file is cleaned on the next attempt.
    }
  }
}
