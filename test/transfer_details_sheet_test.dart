// test/transfer_details_sheet_test.dart
//
// Feature 7 (Part A): live transfer details.
//
// These tests render the real sheet and the real live tile, and check
// that the metadata the sheet displays is populated at the enqueue
// points rather than invented by the UI.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lucide_icons_flutter/lucide_icons.dart';

import 'package:my_cloud_app/screens/transfer_details_sheet.dart';
import 'package:my_cloud_app/screens/transfers_screen.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/transfer_history_store.dart';
import 'package:my_cloud_app/services/transfer_manager.dart';

/// Fails every request immediately so enqueue tests never touch a
/// network socket. The manager still populates metadata first.
class _FailingClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    throw const SocketException('offline in test');
  }
}

Future<void> _pumpSheet(
  WidgetTester tester,
  TransferDetails details,
) {
  return tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(body: TransferDetailsSheet(details: details)),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    ApiService.setHttpClientForTesting(_FailingClient());
  });

  tearDown(() {
    TransferManager.instance.tasks.value = <TransferTask>[];
  });

  group('sheet content', () {
    testWidgets('an upload shows name, size, type, time, paths and status',
        (tester) async {
      await _pumpSheet(
        tester,
        TransferDetails(
          fileName: 'notes.txt',
          sizeBytes: 1536,
          transferType: TransferType.upload,
          status: TransferStatus.completed,
          startedAt: DateTime(2026, 11, 19, 14, 5),
          finishedAt: DateTime(2026, 11, 19, 14, 6),
          sourcePath: '/storage/emulated/0/Download/notes.txt',
          destinationPath: r'C:\Users\FAV\Documents\notes.txt',
          destinationSaved: true,
        ),
      );

      expect(find.text('Transfer details'), findsOneWidget);
      expect(find.text('notes.txt'), findsOneWidget);
      expect(find.text('1.5 KB'), findsOneWidget);
      expect(find.text('Upload'), findsOneWidget);
      expect(find.text('19 Nov 2026, 14:06'), findsOneWidget);
      expect(
        find.text('/storage/emulated/0/Download/notes.txt'),
        findsOneWidget,
      );
      expect(find.text(r'C:\Users\FAV\Documents\notes.txt'), findsOneWidget);
      expect(find.text('Completed'), findsOneWidget);
      expect(find.text('Yes'), findsOneWidget);
    });

    testWidgets('a failed download shows the exact error and status',
        (tester) async {
      await _pumpSheet(
        tester,
        TransferDetails(
          fileName: 'plan.pdf',
          sizeBytes: -1,
          transferType: TransferType.download,
          status: TransferStatus.failed,
          finishedAt: DateTime(2026, 11, 19, 9),
          sourcePath: '/laptop/docs/plan.pdf',
          destinationPath: '/data/user/0/app/files/plan.pdf',
          destinationSaved: false,
          error: 'The laptop could not be reached.',
        ),
      );

      expect(find.text('Failed'), findsOneWidget);
      expect(find.text('No'), findsOneWidget);
      expect(find.text('The laptop could not be reached.'), findsOneWidget);
      expect(find.text('Not recorded'), findsOneWidget); // size unknown
    });

    testWidgets('a cloud save shows its provider and destination', (tester) async {
      await _pumpSheet(
        tester,
        TransferDetails(
          fileName: 'photos.zip',
          sizeBytes: 5 * 1024 * 1024,
          transferType: TransferType.cloudSave,
          status: TransferStatus.completed,
          finishedAt: DateTime(2026, 11, 19, 10, 30),
          sourcePath: '/phone/photos.zip',
          destinationPath: 'OneDrive › My files',
          destinationSaved: true,
          notice: 'Saved to OneDrive › My files',
          cloudProvider: 'onedrive',
          destinationLabel: 'OneDrive › My files',
        ),
      );

      expect(find.text('Cloud save'), findsOneWidget);
      expect(find.text('onedrive'), findsOneWidget);
      expect(find.text('OneDrive › My files'), findsWidgets);
      expect(find.text('Saved to OneDrive › My files'), findsOneWidget);
    });

    testWidgets('missing historical fields show exactly Not recorded',
        (tester) async {
      final record = TransferHistoryRecord(
        id: 'legacy-1',
        fileName: 'legacy.bin',
        status: TransferStatus.completed,
        recordedAt: DateTime(2026, 10, 1),
      );

      await _pumpSheet(tester, TransferDetails.fromRecord(record));

      expect(find.text('legacy.bin'), findsOneWidget);
      // Size, transfer type, date, source path and destination path.
      expect(find.text('Not recorded'), findsNWidgets(5));
      expect(find.text('Completed'), findsOneWidget);
    });

    testWidgets('a restored cloud save keeps unknown times as Not recorded',
        (tester) async {
      final task = TransferTask(
        id: 'restored-cloud',
        direction: TransferDirection.download,
        fileName: 'restored.zip',
        status: TransferStatus.completed,
        cloudProvider: 'onedrive',
        destinationLabel: 'OneDrive › My files',
        restoredFromLaptop: true,
      );

      // The laptop job list has no timestamp. Restoring it must not
      // manufacture either end of the transfer.
      task.recordLocalFinishTime();

      expect(task.startedAt, isNull);
      expect(task.finishedAt, isNull);

      final record = TransferHistoryRecord.fromTask(task);
      expect(record, isNotNull);
      expect(record!.transferTime, isNull);

      await _pumpSheet(tester, TransferDetails.fromTask(task));

      expect(find.text('Date and time'), findsOneWidget);
      expect(find.text('Not recorded'), findsWidgets);
    });

    testWidgets('the sheet has no Cancel or Retry action', (tester) async {
      await _pumpSheet(
        tester,
        TransferDetails(
          fileName: 'active.bin',
          transferType: TransferType.download,
          status: TransferStatus.running,
          startedAt: DateTime(2026, 11, 19, 10),
        ),
      );

      expect(find.text('Cancel'), findsNothing);
      expect(find.text('Retry'), findsNothing);
      expect(find.byType(TextButton), findsNothing);
    });
  });

  group('live tile', () {
    testWidgets('tapping the card opens details; cancel still cancels',
        (tester) async {
      var cancelled = 0;

      final task = TransferTask(
        id: 'live-1',
        direction: TransferDirection.download,
        fileName: 'live.pdf',
        status: TransferStatus.running,
        sourcePath: '/laptop/live.pdf',
        destinationPath: '/data/app/live.pdf',
      );
      // Determinate progress: an indeterminate bar animates forever and
      // would make pumpAndSettle time out.
      task.progress = 0.4;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: TransferTile(
              task: task,
              onCancel: () => cancelled++,
            ),
          ),
        ),
      );

      await tester.tap(find.text('live.pdf'));
      await tester.pumpAndSettle();

      expect(find.byType(TransferDetailsSheet), findsOneWidget);
      expect(find.text('Transfer details'), findsOneWidget);
      expect(find.text('/laptop/live.pdf'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(TransferDetailsSheet),
          matching: find.byIcon(LucideIcons.x),
        ),
        findsNothing,
      );

      // Close the sheet, then use the card's own cancel affordance.
      Navigator.of(
        tester.element(find.byType(TransferDetailsSheet)),
      ).pop();
      await tester.pumpAndSettle();

      expect(find.byIcon(LucideIcons.x), findsOneWidget);
      await tester.tap(find.byIcon(LucideIcons.x));

      expect(cancelled, 1);
      expect(find.byType(TransferDetailsSheet), findsNothing);
    });
  });

  group('metadata population', () {
    test('enqueueUpload records source, destination and type', () async {
      final directory = Directory.systemTemp.createTempSync('stage2a_upload_');
      addTearDown(() => directory.deleteSync(recursive: true));

      final file = File(
        '${directory.path}${Platform.pathSeparator}upload.txt',
      )..writeAsStringSync('hello');

      final id = TransferManager.instance.enqueueUpload(
        file: file,
        destinationDirectory: r'C:\Users\FAV\Documents',
      );

      final task = TransferManager.instance.taskById(id)!;

      expect(task.transferType, TransferType.upload);
      expect(task.sourcePath, file.path);
      expect(
        task.destinationPath,
        r'C:\Users\FAV\Documents\upload.txt',
      );

      TransferManager.instance.cancel(id);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });

    test('enqueueDownload records source, destination and type', () async {
      final id = TransferManager.instance.enqueueDownload(
        filePath: 'docs/report.pdf',
        fileName: 'report.pdf',
        savePath: '/data/user/0/app/files/report.pdf',
        moveToDownloadFolder: false,
      );

      final task = TransferManager.instance.taskById(id)!;

      expect(task.transferType, TransferType.download);
      expect(task.sourcePath, 'docs/report.pdf');
      expect(
        task.destinationPath,
        '/data/user/0/app/files/report.pdf',
      );

      TransferManager.instance.cancel(id);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });

    test('enqueueCloudSave records source, destination and cloud type',
        () async {
      final id = TransferManager.instance.enqueueCloudSave(
        filePath: '/phone/photos.zip',
        fileName: 'photos.zip',
        totalBytes: 4096,
        provider: 'onedrive',
        destinationLabel: 'OneDrive › My files',
        createSession: () async =>
            throw const CloudSaveException('no cloud in test'),
      );

      final task = TransferManager.instance.taskById(id)!;

      expect(task.transferType, TransferType.cloudSave);
      expect(task.sourcePath, '/phone/photos.zip');
      expect(task.destinationPath, 'OneDrive › My files');
      expect(task.cloudProvider, 'onedrive');

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(task.isFinished, isTrue);
    });
  });
}
