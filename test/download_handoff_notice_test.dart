// download_handoff_notice_test.dart
//
// Task A: Share / Save as download into app storage and do NOT require a
// chosen download folder. When the copy into the chosen folder does not
// happen, the transfer must stay completed, keep the app-storage copy,
// and report exactly 'Downloaded to app storage only'.
//
// The real TransferManager engine is driven against a loopback HTTP
// server, so the download path is production code. The Android folder
// copy is the existing method-channel seam; no production behaviour is
// introduced for tests.

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/transfer_manager.dart';
import 'package:my_cloud_app/widgets/active_transfer_card.dart';

const MethodChannel _channel =
    MethodChannel('com.jcloud.mycloud/download_location');

/// Waits until the task with [id] leaves queued/running.
Future<TransferTask> _waitForFinish(String id) async {
  final notifier = TransferManager.instance.tasks;
  final completer = Completer<TransferTask>();

  void check() {
    final task = TransferManager.instance.taskById(id);
    if (task == null || !task.isFinished || completer.isCompleted) return;
    notifier.removeListener(check);
    completer.complete(task);
  }

  notifier.addListener(check);
  check();
  return completer.future.timeout(const Duration(seconds: 15));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late HttpServer server;
  late Directory tempDir;
  late int downloadRequests;
  late int copyRequests;
  HttpOverrides? previousOverrides;

  setUp(() async {
    downloadRequests = 0;
    copyRequests = 0;

    // flutter_test installs a mock HttpClient that answers 400 for every
    // request. These tests use a real loopback server for the production
    // download path, so the override is removed for the duration and
    // restored afterwards.
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest request) async {
      if (request.uri.path == '/api/v1/files/download') {
        downloadRequests += 1;
        request.response
          ..statusCode = 200
          ..add(List<int>.filled(2048, 7));
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });

    ApiService.setBaseUrlsForTesting(
      laptop: 'http://127.0.0.1:${server.port}',
    );

    tempDir = Directory.systemTemp.createTempSync('jcloud_handoff_test_');
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(_channel, null);
    TransferManager.instance.clearFinished();
    HttpOverrides.global = previousOverrides;
    await server.close(force: true);
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {
      // best effort
    }
  });

  void mockCopyToFolder(String? result) {
    messenger.setMockMethodCallHandler(_channel, (MethodCall call) async {
      if (call.method == 'copyToFolder') {
        copyRequests += 1;
        return result;
      }
      return null;
    });
  }

  void selectFolder() {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'download_location_tree_uri': 'content://tree/downloads',
      'download_location_tree_name': 'Download',
    });
  }

  Future<TransferTask> runHandOff({required String savePath}) async {
    final id = TransferManager.instance.enqueueDownload(
      filePath: r'C:\laptop\file.zip',
      fileName: 'file.zip',
      savePath: savePath,
      keepTempCopy: true,
    );

    return _waitForFinish(id);
  }

  test('no selected folder: completes, keeps the file, and says app storage only',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    mockCopyToFolder('file.zip');

    final savePath = '${tempDir.path}/file.zip';
    final task = await runHandOff(savePath: savePath);

    expect(task.status, TransferStatus.completed);
    expect(task.notice, 'Downloaded to app storage only');
    expect(File(savePath).existsSync(), isTrue,
        reason: 'Share / Save as read from the app-storage copy');
    expect(downloadRequests, 1,
        reason: 'the download happens once; no copy re-download');
    expect(copyRequests, 0,
        reason: 'there is no chosen folder to copy into');
  });

  test('failed folder copy: stays completed and reports app storage only',
      () async {
    selectFolder();
    mockCopyToFolder(null); // the SAF copy refused/failed

    final savePath = '${tempDir.path}/file.zip';
    final task = await runHandOff(savePath: savePath);

    expect(task.status, TransferStatus.completed);
    expect(task.notice, 'Downloaded to app storage only');
    expect(File(savePath).existsSync(), isTrue,
        reason: 'a failed copy must not lose the downloaded file');
    expect(downloadRequests, 1);
    expect(copyRequests, 1);
  });

  test('successful folder copy: reports the folder and keeps the app copy',
      () async {
    selectFolder();
    mockCopyToFolder('file (1).zip');

    final savePath = '${tempDir.path}/file.zip';
    final task = await runHandOff(savePath: savePath);

    expect(task.status, TransferStatus.completed);
    expect(task.notice, 'Saved to Download');
    expect(File(savePath).existsSync(), isTrue,
        reason: 'the hand-off keeps its local source copy');
    expect(downloadRequests, 1);
    expect(copyRequests, 1);
  });

  testWidgets('the completed-transfer card renders the exact app-storage notice',
      (WidgetTester tester) async {
    final task = TransferTask(
      id: 't-card',
      direction: TransferDirection.download,
      fileName: 'file.zip',
      status: TransferStatus.completed,
    )..notice = TransferManager.appStorageOnlyNotice;

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ActiveTransferCard(task: task))),
    );
    await tester.pump();

    expect(find.text('Downloaded to app storage only'), findsOneWidget);
  });

  test('ordinary Download File keeps its existing copy-failure notice',
      () async {
    selectFolder();
    mockCopyToFolder(null);

    final savePath = '${tempDir.path}/file.zip';
    final id = TransferManager.instance.enqueueDownload(
      filePath: r'C:\laptop\file.zip',
      fileName: 'file.zip',
      savePath: savePath,
    );

    final task = await _waitForFinish(id);

    expect(task.status, TransferStatus.completed);
    expect(
      task.notice,
      'Could not save to Download. The file is still in the app folder.',
      reason: 'ordinary downloads keep their more specific failure note',
    );
    expect(File(savePath).existsSync(), isTrue);
    expect(downloadRequests, 1);
  });
}
