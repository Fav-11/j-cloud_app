import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/services/app_update_service.dart';

/// Finding A from APP_UPDATE_DOWNLOAD_RESUME_REVIEW.md §3.
///
/// `check()` preserves a readyToInstall state across a backgrounded
/// period without re-reading the file. The APK lives in the temporary
/// directory, which Android may evict, so the file that justified
/// "ready to install" can be gone by the time the user taps Install.
///
/// The service must re-verify size + SHA-256 before handing the path to
/// the platform. Otherwise InstallBridge's `error("missing", ...)` is
/// mapped to AppInstallOutcome.failed and the user is told the Android
/// installer could not be opened, which is never the real problem.
AppUpdateInfo _info({
  required String sha256,
  required int sizeBytes,
  int versionCode = 2,
}) =>
    AppUpdateInfo(
      versionCode: versionCode,
      versionName: '1.0.1',
      apkUrl:
          'https://github.com/Fav-11/j-cloud-releases/releases/download/v1.0.1/jcloud-1.0.1.apk',
      sha256: sha256,
      sizeBytes: sizeBytes,
      releaseNotes: 'Bug fixes.',
      publishedAt: '2026-12-16T10:00:00+00:00',
    );

void main() {
  late Directory tempDir;
  late List<int> bytes;
  late List<String> installedPaths;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('app_update_unusable_');
    bytes = utf8.encode('verified-apk-contents');
    installedPaths = <String>[];
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  /// Writes the verified APK to the destination, as a successful
  /// download does. Deliberately not shared with the other app-update
  /// tests: that helper deletes the file on failure, which is the state
  /// this test needs to construct by other means.
  AppUpdateService serviceFor(AppUpdateInfo release) {
    final service = AppUpdateService(
      readInstalledVersion: () async => const AppVersion('1.0.0', 1),
      fetchRelease: () async => release,
      readTempDirectory: () async => tempDir,
      downloadFile: ({
        required String url,
        required String destinationPath,
        required void Function(int received, int total) onProgress,
        required CancelToken cancelToken,
      }) async {
        await File(destinationPath).writeAsBytes(bytes);
        onProgress(bytes.length, bytes.length);
      },
      installFile: (String path) async {
        installedPaths.add(path);
        return AppInstallOutcome.started;
      },
    );
    addTearDown(service.dispose);
    return service;
  }

  AppUpdateInfo verifiedRelease() => _info(
        sha256: sha256.convert(bytes).toString(),
        sizeBytes: bytes.length,
      );

  test('a vanished verified file is a download problem, not an installer one',
      () async {
    final service = serviceFor(verifiedRelease());
    await service.check();
    await service.download();
    expect(service.phase, AppUpdatePhase.readyToInstall);

    // The realistic path: a re-check kept the ready state, and Android
    // evicted the temp file in between.
    await service.check();
    expect(service.phase, AppUpdatePhase.readyToInstall);
    final path = service.availableUpdate != null
        ? '${tempDir.path}${Platform.pathSeparator}jcloud-update-2.apk'
        : null;
    expect(await File(path!).exists(), isTrue);
    await File(path).delete();
    expect(await File(path).exists(), isFalse);

    await service.install();

    expect(service.phase, AppUpdatePhase.available,
        reason: 'must fall back to a retryable download state');
    expect(service.errorMessage, kAppUpdateFileUnusable);
    expect(service.needsInstallPermission, isFalse);
    // The installer must never have been handed the dead path.
    expect(installedPaths, isEmpty);
    expect(service.progress, 0);
  });

  test('an altered verified file is refused the same way', () async {
    final service = serviceFor(verifiedRelease());
    await service.check();
    await service.download();
    expect(service.phase, AppUpdatePhase.readyToInstall);

    final path =
        '${tempDir.path}${Platform.pathSeparator}jcloud-update-2.apk';
    await File(path).writeAsBytes(utf8.encode('tampered-bytes'));

    await service.install();

    expect(service.phase, AppUpdatePhase.available);
    expect(service.errorMessage, kAppUpdateFileUnusable);
    expect(installedPaths, isEmpty);
  });

  test('the guard does not disturb a still-valid install', () async {
    final service = serviceFor(verifiedRelease());
    await service.check();
    await service.download();

    await service.install();

    expect(service.phase, AppUpdatePhase.readyToInstall);
    expect(service.errorMessage, isNull);
    expect(installedPaths.length, 1);
    expect(await File(installedPaths.single).exists(), isTrue,
        reason: 'the verified APK must survive a successful install');
  });
}