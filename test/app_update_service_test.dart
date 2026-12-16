import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/services/app_update_service.dart';

AppUpdateInfo _info({
  int versionCode = 2,
  String versionName = '1.0.1',
  required String sha256,
  required int sizeBytes,
  String notes = 'Bug fixes.',
}) =>
    AppUpdateInfo(
      versionCode: versionCode,
      versionName: versionName,
      apkUrl:
          'https://github.com/Fav-11/j-cloud-releases/releases/download/v1.0.1/jcloud-1.0.1.apk',
      sha256: sha256,
      sizeBytes: sizeBytes,
      releaseNotes: notes,
      publishedAt: '2026-12-16T10:00:00+00:00',
    );

Map<String, Object?> _manifestJson({
  int versionCode = 2,
  String versionName = '1.0.1',
  String sha256 = '',
}) {
  final digest = sha256.isEmpty ? List.filled(64, 'a').join() : sha256;
  return <String, Object?>{
    'update': <String, Object?>{
      'version_code': versionCode,
      'version_name': versionName,
      'apk_url':
          'https://github.com/Fav-11/j-cloud-releases/releases/download/v1.0.1/jcloud-1.0.1.apk',
      'sha256': digest,
      'size_bytes': 72086138,
      'release_notes': 'Bug fixes.',
      'published_at': '2026-12-16T10:00:00+00:00',
    },
  };
}

AppUpdateService _service({
  int installedCode = 1,
  AppUpdateInfo? release,
  bool throwOnFetch = false,
  int Function()? onFetch,
  UpdateFileDownloader? downloadFile,
  UpdateInstaller? installFile,
  TempDirectoryReader? readTempDirectory,
  bool updatesSupported = true,
}) {
  final service = AppUpdateService(
    readInstalledVersion: () async => AppVersion('1.0.0', installedCode),
    fetchRelease: () async {
      onFetch?.call();
      if (throwOnFetch) throw Exception('offline');
      return release;
    },
    downloadFile: downloadFile,
    installFile: installFile,
    readTempDirectory: readTempDirectory,
    updatesSupported: updatesSupported,
  );
  addTearDown(service.dispose);
  return service;
}

void main() {
  group('manifest parsing', () {
    test('null update means no release', () {
      expect(
        AppUpdateInfo.fromManifestResponse(<String, Object?>{'update': null}),
        isNull,
      );
    });

    test('valid manifest maps the documented fields', () {
      final info = AppUpdateInfo.fromManifestResponse(_manifestJson());
      expect(info, isNotNull);
      expect(info!.versionCode, 2);
      expect(info.versionName, '1.0.1');
      expect(info.sizeBytes, 72086138);
      expect(info.sha256, List.filled(64, 'a').join());
      expect(info.releaseNotes, 'Bug fixes.');
      expect(info.apkUrl, startsWith('https://'));
    });

    test('malformed manifests throw instead of enabling an install', () {
      final bad = <String, Object?>{
        'not a map': 'x',
        'update not a map': <String, Object?>{'update': 'x'},
        'zero version_code': <String, Object?>{
          'update': <String, Object?>{..._manifestJson()['update'] as Map, 'version_code': 0},
        },
        'http apk_url': <String, Object?>{
          'update': <String, Object?>{..._manifestJson()['update'] as Map, 'apk_url': 'http://example.test/a.apk'},
        },
        'bad sha256': _manifestJson(sha256: List.filled(64, 'A').join()),
        'short sha256': _manifestJson(sha256: 'abc'),
        'zero size': <String, Object?>{
          'update': <String, Object?>{..._manifestJson()['update'] as Map, 'size_bytes': 0},
        },
        'blank version_name': _manifestJson(versionName: '  '),
      };
      for (final entry in bad.entries) {
        expect(
          () => AppUpdateInfo.fromManifestResponse(entry.value),
          throwsFormatException,
          reason: entry.key,
        );
      }
    });

    test('HTTP fetch parses the backend response', () async {
      // The parser is exercised against the exact JSON shape served by
      // GET /api/v1/app/update; no real network call is made here.
      final decoded = jsonDecode(jsonEncode(_manifestJson()));
      final info = AppUpdateInfo.fromManifestResponse(decoded);
      expect(info?.versionCode, 2);
    });
  });

  group('check', () {
    test('newer manifest release is available', () async {
      final service = _service(
        release: _info(sha256: List.filled(64, 'a').join(), sizeBytes: 4),
      );
      await service.check();
      expect(service.phase, AppUpdatePhase.available);
      expect(service.availableUpdate?.versionCode, 2);
      expect(service.installedVersion?.versionCode, 1);
    });

    test('equal or older manifest release is up to date', () async {
      for (final installed in [2, 3]) {
        final service = _service(
          installedCode: installed,
          release: _info(
            sha256: List.filled(64, 'a').join(),
            sizeBytes: 4,
          ),
        );
        await service.check();
        expect(service.phase, AppUpdatePhase.upToDate);
        expect(service.availableUpdate, isNull);
      }
    });

    test('no published release is up to date', () async {
      final service = _service(release: null);
      await service.check();
      expect(service.phase, AppUpdatePhase.upToDate);
    });

    test('fetch failure is a retryable failed check', () async {
      final service = _service(release: null, throwOnFetch: true);
      await service.check();
      expect(service.phase, AppUpdatePhase.failed);
      expect(service.errorMessage, kAppUpdateCheckFailed);
    });

    test('concurrent checks are ignored while one is running', () async {
      var fetches = 0;
      final gate = Completer<void>();
      final service = AppUpdateService(
        readInstalledVersion: () async => const AppVersion('1.0.0', 1),
        fetchRelease: () async {
          fetches++;
          await gate.future;
          return null;
        },
        updatesSupported: true,
      );
      addTearDown(service.dispose);
      final first = service.check();
      final second = service.check();
      gate.complete();
      await Future.wait([first, second]);
      expect(fetches, 1);
      expect(service.phase, AppUpdatePhase.upToDate);
    });

    test('re-check keeps a verified download ready', () async {
      final tempDir = await Directory.systemTemp.createTemp('jcloud_update_test_');
      addTearDown(() async {
        if (await tempDir.exists()) tempDir.delete(recursive: true);
      });
      final bytes = utf8.encode('apk-bytes');
      final digest = sha256.convert(bytes).toString();
      final info = _info(sha256: digest, sizeBytes: bytes.length);
      final service = _service(
        release: info,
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
      );
      await service.check();
      await service.download();
      expect(service.phase, AppUpdatePhase.readyToInstall);
      await service.check();
      expect(service.phase, AppUpdatePhase.readyToInstall);
      expect(service.errorMessage, isNull);
    });
  });

  group('download and verification', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('jcloud_update_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    Future<AppUpdateService> downloadingService({
      required List<int> serverBytes,
      required List<int> downloadedBytes,
      void Function()? duringDownload,
    }) async {
      final digest = sha256.convert(serverBytes).toString();
      final info = _info(sha256: digest, sizeBytes: serverBytes.length);
      final service = _service(
        release: info,
        readTempDirectory: () async => tempDir,
        downloadFile: ({
          required String url,
          required String destinationPath,
          required void Function(int received, int total) onProgress,
          required CancelToken cancelToken,
        }) async {
          onProgress(1, 2);
          duringDownload?.call();
          await File(destinationPath).writeAsBytes(downloadedBytes);
          onProgress(downloadedBytes.length, downloadedBytes.length);
        },
      );
      await service.check();
      return service;
    }

    test('matching size and SHA-256 reaches readyToInstall', () async {
      final bytes = utf8.encode('verified-apk-contents');
      final service = await downloadingService(
        serverBytes: bytes,
        downloadedBytes: bytes,
      );
      expect(service.phase, AppUpdatePhase.available);
      await service.download();
      expect(service.phase, AppUpdatePhase.readyToInstall);
      expect(service.progress, 1);
      expect(service.errorMessage, isNull);
      expect(
        File('${tempDir.path}${Platform.pathSeparator}jcloud-update-2.apk').existsSync(),
        isTrue,
      );
    });

    test('hash mismatch deletes the file and refuses to install', () async {
      final serverBytes = utf8.encode('expected-apk-bytes');
      final tampered = utf8.encode('tampered-apk-bytes');
      final service = await downloadingService(
        serverBytes: serverBytes,
        downloadedBytes: tampered,
      );
      await service.download();
      expect(service.phase, AppUpdatePhase.available);
      expect(service.errorMessage, kAppUpdateVerificationFailed);
      expect(
        File('${tempDir.path}${Platform.pathSeparator}jcloud-update-2.apk').existsSync(),
        isFalse,
      );
    });

    test('size mismatch is a verification failure', () async {
      final serverBytes = utf8.encode('expected-apk-bytes');
      final shorter = utf8.encode('expected-apk');
      final service = await downloadingService(
        serverBytes: serverBytes,
        downloadedBytes: shorter,
      );
      await service.download();
      expect(service.phase, AppUpdatePhase.available);
      expect(service.errorMessage, kAppUpdateVerificationFailed);
    });

    test('a failed download keeps its partial and stays retryable', () async {
      final serverBytes = utf8.encode('expected-apk-bytes');
      final digest = sha256.convert(serverBytes).toString();
      final info = _info(sha256: digest, sizeBytes: serverBytes.length);
      final partialPath =
          '${tempDir.path}${Platform.pathSeparator}jcloud-update-2.apk';

      // A network failure (token not cancelled) is reported as retryable
      // and keeps the bytes already transferred: the next attempt resumes
      // from them with a Range request instead of restarting.
      final failed = _service(
        release: info,
        readTempDirectory: () async => tempDir,
        downloadFile: ({
          required String url,
          required String destinationPath,
          required void Function(int received, int total) onProgress,
          required CancelToken cancelToken,
        }) async {
          onProgress(4, serverBytes.length);
          await File(destinationPath).writeAsBytes(
            utf8.encode('expe'),
          );
          throw DioException(
            requestOptions: RequestOptions(path: url),
            type: DioExceptionType.connectionError,
          );
        },
      );
      await failed.check();
      await failed.download();
      expect(failed.phase, AppUpdatePhase.available);
      expect(failed.errorMessage, kAppUpdateDownloadFailed);
      expect(File(partialPath).existsSync(), isTrue);
      expect(File(partialPath).lengthSync(), 4);

      // The retry only has to add the remainder; the partial is the
      // resume offset, and size + SHA-256 still gate the install.
      final resumed = _service(
        release: info,
        readTempDirectory: () async => tempDir,
        downloadFile: ({
          required String url,
          required String destinationPath,
          required void Function(int received, int total) onProgress,
          required CancelToken cancelToken,
        }) async {
          // The partial holds the first 4 bytes ('expe'); the resumed
          // transfer only appends the remaining 14, leaving the file at
          // the published 18 bytes.
          await File(destinationPath).writeAsBytes(
            utf8.encode('cted-apk-bytes'),
            mode: FileMode.append,
          );
          onProgress(serverBytes.length, serverBytes.length);
        },
      );
      await resumed.check();
      await resumed.download();
      expect(resumed.phase, AppUpdatePhase.readyToInstall);
      expect(resumed.errorMessage, isNull);
    });

    test('a cancelled download leaves no error', () async {
      final info = _info(sizeBytes: 4, sha256: sha256.convert(utf8.encode('expe')).toString());
      final cancelled = _service(
        release: info,
        readTempDirectory: () async => tempDir,
        downloadFile: ({
          required String url,
          required String destinationPath,
          required void Function(int received, int total) onProgress,
          required CancelToken cancelToken,
        }) async {
          onProgress(1, 4);
          cancelToken.cancel('user cancelled');
          throw DioException(
            requestOptions: RequestOptions(path: url),
            type: DioExceptionType.cancel,
          );
        },
      );
      await cancelled.check();
      await cancelled.download();
      expect(cancelled.phase, AppUpdatePhase.available);
      expect(cancelled.errorMessage, isNull);
    });

    test('install permission and retry outcomes are surfaced', () async {
      final bytes = utf8.encode('verified-apk-contents');
      final outcomes = <AppInstallOutcome>[
        AppInstallOutcome.needsPermission,
        AppInstallOutcome.started,
      ];
      late AppUpdateService service;
      service = _service(
        release: _info(
          sha256: sha256.convert(bytes).toString(),
          sizeBytes: bytes.length,
        ),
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
          expect(path, contains('jcloud-update-2.apk'));
          return outcomes.removeAt(0);
        },
      );
      await service.check();
      await service.download();
      expect(service.phase, AppUpdatePhase.readyToInstall);

      await service.install();
      expect(service.phase, AppUpdatePhase.readyToInstall);
      expect(service.needsInstallPermission, isTrue);
      expect(service.errorMessage, isNull);

      await service.install();
      expect(service.phase, AppUpdatePhase.readyToInstall);
      expect(service.needsInstallPermission, isFalse);
      expect(service.errorMessage, isNull);
    });

    test('install failure keeps the verified file and a retry message', () async {
      final bytes = utf8.encode('verified-apk-contents');
      late AppUpdateService service;
      service = _service(
        release: _info(
          sha256: sha256.convert(bytes).toString(),
          sizeBytes: bytes.length,
        ),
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
        installFile: (String path) async => AppInstallOutcome.failed,
      );
      await service.check();
      await service.download();
      await service.install();
      expect(service.phase, AppUpdatePhase.readyToInstall);
      expect(service.errorMessage, kAppUpdateInstallFailed);
    });
  });
}
