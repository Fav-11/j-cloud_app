// file_viewer_download_guard_test.dart
//
// Task C: the File Viewer's "Download instead" action must use the same
// destination guard as the File Details sheet:
//   * no folder chosen -> 'Select a download location', nothing queued;
//   * revoked permission -> the re-selection error, nothing queued;
//   * usable folder -> the normal download path still runs.
//
// Only existing seams are used: SharedPreferences mock values, the
// download-location MethodChannel and the path_provider MethodChannel.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/models/app_file.dart';
import 'package:my_cloud_app/screens/file_viewer_screen.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/transfer_manager.dart';

const MethodChannel _downloadChannel =
    MethodChannel('com.jcloud.mycloud/download_location');
const MethodChannel _pathProviderChannel =
    MethodChannel('plugins.flutter.io/path_provider');

const String _noFolderMessage = 'Select a download location';
const String _revokedMessage =
    'Your selected download folder is no longer available. '
    'Choose it again in Settings.';

AppFile _archive() => AppFile(
      name: 'archive.zip',
      path: r'C:\Users\Test\archive.zip',
      isFolder: false,
      size: 4096,
      modified: DateTime(2026, 11, 18),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('jcloud_viewer_test_');

    messenger.setMockMethodCallHandler(_pathProviderChannel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') {
        return tempDir.path;
      }
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_downloadChannel, null);
    messenger.setMockMethodCallHandler(_pathProviderChannel, null);

    for (final task in TransferManager.instance.tasks.value) {
      if (task.isActive) TransferManager.instance.cancel(task.id);
    }
    TransferManager.instance.clearFinished();

    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {
      // best effort
    }
  });

  Future<void> pumpViewer(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(home: FileViewerScreen(file: _archive())),
    );
    // .zip has no in-app viewer, so the screen settles immediately on the
    // Download offer without a network preview check.
    await tester.pump();
    expect(find.text('Download instead'), findsOneWidget);
  }

  void mockPermission(bool granted) {
    messenger.setMockMethodCallHandler(_downloadChannel, (call) async {
      if (call.method == 'hasFolderPermission') return granted;
      return null;
    });
  }

  void selectFolder() {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'download_location_tree_uri': 'content://tree/downloads',
      'download_location_tree_name': 'Download',
    });
  }

  testWidgets('no selected folder: nothing is queued and the exact message is shown',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    mockPermission(false);

    await pumpViewer(tester);

    final before = TransferManager.instance.tasks.value.length;

    await tester.tap(find.text('Download instead'));
    await tester.pumpAndSettle();

    expect(find.text(_noFolderMessage), findsOneWidget);
    expect(find.textContaining('no longer available'), findsNothing);
    expect(TransferManager.instance.tasks.value.length, before,
        reason: 'no download may be queued without a destination');
  });

  testWidgets('revoked folder permission: nothing is queued and re-selection is asked',
      (WidgetTester tester) async {
    selectFolder();
    mockPermission(false);

    await pumpViewer(tester);

    final before = TransferManager.instance.tasks.value.length;

    await tester.tap(find.text('Download instead'));
    await tester.pumpAndSettle();

    expect(find.text(_revokedMessage), findsOneWidget);
    expect(find.text(_noFolderMessage), findsNothing);
    expect(TransferManager.instance.tasks.value.length, before,
        reason: 'a revoked grant is not a usable destination');
  });

  testWidgets('usable folder: the normal download path is not blocked',
      (WidgetTester tester) async {
    selectFolder();
    mockPermission(true);

    // The transfer engine may start; point it at a closed loopback port
    // so the attempt fails immediately without reaching any real host.
    ApiService.setBaseUrlsForTesting(laptop: 'http://127.0.0.1:9');

    await pumpViewer(tester);

    final before = TransferManager.instance.tasks.value.length;

    await tester.tap(find.text('Download instead'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text(_noFolderMessage), findsNothing);
    expect(find.text(_revokedMessage), findsNothing);
    expect(find.text('Downloading archive.zip…'), findsOneWidget);
    expect(TransferManager.instance.tasks.value.length, before + 1,
        reason: 'a usable destination must reach the download queue');

    // Let the failed attempt settle, then clear it so no timer survives
    // the test.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });
}
