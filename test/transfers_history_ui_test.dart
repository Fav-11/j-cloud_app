// test/transfers_history_ui_test.dart
//
// Feature 1 / Feature 7 (Parts B and C): the Transfers screen's durable
// history section.
//
// The screen is the real widget. History is seeded through the real
// store (or, for a legacy record, the real stored JSON shape), and the
// account is represented through the same in-memory token seam the app
// uses in tests.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/transfers_screen.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/transfer_history_store.dart';
import 'package:my_cloud_app/services/transfer_manager.dart';

const String _token = 'opaque-access-token';

Future<void> _signIn(String accountId) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString('last_signed_in_online_user_id', accountId);
  ApiService.setAuthStateForTesting(
    onlineToken: _token,
    accountId: accountId,
  );
}

Future<void> _signOut() async {
  ApiService.setAuthStateForTesting();
  // The screen listens to this, exactly as it does for a real logout.
  ApiService.notificationSessionChanges.value++;
}

Future<void> _record(
  String accountId, {
  required String id,
  required String fileName,
  TransferStatus status = TransferStatus.completed,
  DateTime? finishedAt,
  String? error,
  String? notice,
  TransferType? type,
}) async {
  final task = TransferTask(
    id: id,
    direction: TransferDirection.download,
    fileName: fileName,
    status: status,
    transferType: type,
    sourcePath: '/phone/$fileName',
    destinationPath: status == TransferStatus.completed
        ? '/laptop/$fileName'
        : '/data/app/$fileName',
    destinationSaved: status == TransferStatus.completed,
  );

  task.totalBytes = 2048;
  task.finishedAt = finishedAt ?? DateTime(2026, 11, 19, 10, 30);
  task.error = error;
  task.notice = notice;

  await TransferHistoryStore.instance.recordTerminal(
    task,
    accountId: accountId,
  );
}

Future<void> _pumpScreen(WidgetTester tester) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(),
      home: const TransfersScreen(),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TransferManager.instance.tasks.value = <TransferTask>[];
    ApiService.setAuthStateForTesting();
  });

  tearDown(() {
    TransferManager.instance.tasks.value = <TransferTask>[];
    ApiService.setAuthStateForTesting();
  });

  group('history visibility', () {
    testWidgets('signed-in history is listed and opens the shared details sheet',
        (tester) async {
      await _record(
        'acc-a',
        id: 'completed-1',
        fileName: 'report.pdf',
      );
      await _signIn('acc-a');

      await _pumpScreen(tester);

      expect(find.text('History'), findsOneWidget);
      expect(find.text('November 2026'), findsOneWidget);
      expect(find.text('report.pdf'), findsOneWidget);
      expect(find.text('Completed'), findsOneWidget);

      await tester.tap(find.text('report.pdf'));
      await tester.pumpAndSettle();

      expect(find.text('Transfer details'), findsOneWidget);
      expect(find.text('/phone/report.pdf'), findsOneWidget);
      expect(find.text('/laptop/report.pdf'), findsOneWidget);
      expect(find.text('19 Nov 2026, 10:30'), findsOneWidget);
      expect(find.text('Cancel'), findsNothing);
      expect(find.text('Retry'), findsNothing);

      Navigator.of(tester.element(find.text('Transfer details'))).pop();
      await tester.pumpAndSettle();
    });

    testWidgets('a failed history record opens details with its error',
        (tester) async {
      await _record(
        'acc-a',
        id: 'failed-1',
        fileName: 'failed.pdf',
        status: TransferStatus.failed,
        error: 'The laptop could not be reached.',
      );
      await _signIn('acc-a');

      await _pumpScreen(tester);

      await tester.tap(find.text('failed.pdf'));
      await tester.pumpAndSettle();

      expect(find.text('Transfer details'), findsOneWidget);
      expect(find.text('The laptop could not be reached.'), findsWidgets);
      expect(find.text('Failed'), findsWidgets);
    });

    testWidgets('a cancelled history record opens details', (tester) async {
      await _record(
        'acc-a',
        id: 'cancelled-1',
        fileName: 'cancelled.pdf',
        status: TransferStatus.cancelled,
      );
      await _signIn('acc-a');

      await _pumpScreen(tester);

      await tester.tap(find.text('cancelled.pdf'));
      await tester.pumpAndSettle();

      expect(find.text('Transfer details'), findsOneWidget);
      expect(find.text('Cancelled'), findsWidgets);
    });

    testWidgets('a legacy record with missing fields shows Not recorded',
        (tester) async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'transfer_history_v1_acc-a_2026_11',
        jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'i': 'legacy-1',
            'f': 'legacy.bin',
            'st': 'completed',
            'ra': DateTime(2026, 11, 1).millisecondsSinceEpoch,
          },
        ]),
      );
      await _signIn('acc-a');

      await _pumpScreen(tester);

      await tester.tap(find.text('legacy.bin'));
      await tester.pumpAndSettle();

      expect(find.text('Not recorded'), findsNWidgets(5));
      expect(find.text('Completed'), findsWidgets);
    });

    testWidgets('a restored cloud record with no time is not given a month',
        (tester) async {
      final task = TransferTask(
        id: 'restored-ui',
        direction: TransferDirection.download,
        fileName: 'restored-ui.zip',
        status: TransferStatus.completed,
        cloudProvider: 'onedrive',
        destinationLabel: 'OneDrive › My files',
        restoredFromLaptop: true,
      );
      task.cloudJobId = 'restored-job-ui';

      await TransferHistoryStore.instance.recordTerminal(
        task,
        accountId: 'acc-a',
      );
      await _signIn('acc-a');

      await _pumpScreen(tester);

      expect(find.text('Date not recorded'), findsOneWidget);
      expect(find.text('November 2026'), findsNothing);

      await tester.tap(find.text('restored-ui.zip'));
      await tester.pumpAndSettle();

      expect(find.text('Transfer details'), findsOneWidget);
      expect(find.text('Date and time'), findsOneWidget);
      expect(find.text('Not recorded'), findsWidgets);
    });

    testWidgets('history is grouped by month, newest first', (tester) async {
      await _record(
        'acc-a',
        id: 'nov',
        fileName: 'november.pdf',
        finishedAt: DateTime(2026, 11, 19, 10),
      );
      await _record(
        'acc-a',
        id: 'oct',
        fileName: 'october.pdf',
        finishedAt: DateTime(2026, 10, 2, 9),
      );
      await _signIn('acc-a');

      await _pumpScreen(tester);

      expect(find.text('November 2026'), findsOneWidget);
      expect(find.text('October 2026'), findsOneWidget);

      final novemberY = tester.getTopLeft(find.text('November 2026')).dy;
      final octoberY = tester.getTopLeft(find.text('October 2026')).dy;

      expect(novemberY, lessThan(octoberY));
    });

    testWidgets('history stays hidden while signed out', (tester) async {
      await _record(
        'acc-a',
        id: 'hidden-1',
        fileName: 'hidden.pdf',
      );

      // The account id is still saved locally, but there is no session.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('last_signed_in_online_user_id', 'acc-a');
      ApiService.setAuthStateForTesting();

      await _pumpScreen(tester);

      expect(find.text('History'), findsNothing);
      expect(find.text('hidden.pdf'), findsNothing);
      expect(find.text('Clear history'), findsNothing);
      expect(find.text('No transfers yet'), findsOneWidget);
    });

    testWidgets('logout hides history and re-login restores it',
        (tester) async {
      await _record(
        'acc-a',
        id: 'restore-1',
        fileName: 'restore.pdf',
      );
      await _signIn('acc-a');

      await _pumpScreen(tester);
      expect(find.text('restore.pdf'), findsOneWidget);

      await _signOut();
      await tester.pumpAndSettle();

      expect(find.text('History'), findsNothing);
      expect(find.text('restore.pdf'), findsNothing);

      // The stored records were not deleted by logging out.
      final stored = await TransferHistoryStore.instance.load(
        accountId: 'acc-a',
      );
      expect(stored, hasLength(1));

      await _signIn('acc-a');
      ApiService.notificationSessionChanges.value++;
      await tester.pumpAndSettle();

      expect(find.text('History'), findsOneWidget);
      expect(find.text('restore.pdf'), findsOneWidget);
    });

    testWidgets('switching accounts shows only the new account\'s history',
        (tester) async {
      await _record(
        'acc-a',
        id: 'a-1',
        fileName: 'account-a.pdf',
      );
      await _record(
        'acc-b',
        id: 'b-1',
        fileName: 'account-b.pdf',
      );

      await _signIn('acc-a');
      await _pumpScreen(tester);

      expect(find.text('account-a.pdf'), findsOneWidget);
      expect(find.text('account-b.pdf'), findsNothing);

      await _signOut();
      await tester.pumpAndSettle();

      await _signIn('acc-b');
      ApiService.notificationSessionChanges.value++;
      await tester.pumpAndSettle();

      expect(find.text('account-b.pdf'), findsOneWidget);
      expect(find.text('account-a.pdf'), findsNothing);
    });
  });

  group('account ownership', () {
    test('enqueue captures the signed-in account as the owner', () async {
      await _signIn('acc-a');

      final gate = Completer<String>();
      final id = TransferManager.instance.enqueueCloudSave(
        filePath: '/phone/owned.pdf',
        fileName: 'owned.pdf',
        totalBytes: 128,
        provider: 'onedrive',
        destinationLabel: 'OneDrive › My files',
        createSession: () => gate.future,
      );

      final task = TransferManager.instance.taskById(id)!;

      expect(task.ownerAccountId, 'acc-a');

      gate.completeError(const CloudSaveException('stop'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('a transfer finishing after a switch is recorded only under its owner',
        () async {
      await _signIn('acc-a');

      final gate = Completer<String>();
      final id = TransferManager.instance.enqueueCloudSave(
        filePath: '/phone/switch.pdf',
        fileName: 'switch.pdf',
        totalBytes: 256,
        provider: 'onedrive',
        destinationLabel: 'OneDrive › My files',
        createSession: () => gate.future,
      );

      final task = TransferManager.instance.taskById(id)!;
      expect(task.ownerAccountId, 'acc-a');

      // Logging out must not stop the underlying transfer.
      await _signOut();
      expect(task.isActive, isTrue);
      expect(task.cancelRequested, isFalse);

      await _signIn('acc-b');

      gate.completeError(const CloudSaveException('laptop offline'));

      // Let the terminal write reach SharedPreferences.
      List<TransferHistoryRecord> owner = const <TransferHistoryRecord>[];
      for (var i = 0; i < 20 && owner.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        owner = await TransferHistoryStore.instance.load(accountId: 'acc-a');
      }

      expect(owner, hasLength(1));
      expect(owner.single.fileName, 'switch.pdf');
      expect(
        await TransferHistoryStore.instance.load(accountId: 'acc-b'),
        isEmpty,
      );
    });

    testWidgets('account B cannot see A\'s live, completed or detail data',
        (tester) async {
      await _signIn('acc-a');

      final live = TransferTask(
        id: 'a-live',
        direction: TransferDirection.upload,
        fileName: 'a-secret.pdf',
        status: TransferStatus.running,
        sourcePath: '/phone/a-secret.pdf',
        destinationPath: r'C:\laptop\a-secret.pdf',
        ownerAccountId: 'acc-a',
      )..progress = 0.4;

      final done = TransferTask(
        id: 'a-done',
        direction: TransferDirection.download,
        fileName: 'a-done.pdf',
        status: TransferStatus.completed,
        sourcePath: '/laptop/a-done.pdf',
        destinationPath: '/data/app/a-done.pdf',
        ownerAccountId: 'acc-a',
      );

      TransferManager.instance.tasks.value = <TransferTask>[live, done];

      await _signOut();
      await _signIn('acc-b');
      await _pumpScreen(tester);

      expect(find.text('a-secret.pdf'), findsNothing);
      expect(find.text('a-done.pdf'), findsNothing);
      expect(find.byType(TransferTile), findsNothing);
      expect(find.text('No transfers yet'), findsOneWidget);

      // A signed-out view must not show account-owned details either.
      await _signOut();
      await tester.pumpAndSettle();

      expect(find.text('a-secret.pdf'), findsNothing);
      expect(find.text('a-done.pdf'), findsNothing);
    });

    testWidgets('the owner sees its own cards again after signing back in',
        (tester) async {
      final live = TransferTask(
        id: 'own-live',
        direction: TransferDirection.download,
        fileName: 'owner.pdf',
        status: TransferStatus.running,
        ownerAccountId: 'acc-a',
      )..progress = 0.4;

      TransferManager.instance.tasks.value = <TransferTask>[live];

      await _pumpScreen(tester); // signed out: anonymous only
      expect(find.text('owner.pdf'), findsNothing);

      await _signIn('acc-a');
      ApiService.notificationSessionChanges.value++;
      await tester.pumpAndSettle();

      expect(find.text('owner.pdf'), findsOneWidget);
    });

    testWidgets('a signed-out task is not inherited by a later account',
        (tester) async {
      final anonymous = TransferTask(
        id: 'anon',
        direction: TransferDirection.upload,
        fileName: 'anonymous.bin',
        status: TransferStatus.running,
        ownerAccountId: null,
      )..progress = 0.4;

      TransferManager.instance.tasks.value = <TransferTask>[anonymous];

      await _pumpScreen(tester);
      expect(find.text('anonymous.bin'), findsOneWidget);

      await _signIn('acc-a');
      ApiService.notificationSessionChanges.value++;
      await tester.pumpAndSettle();

      expect(find.text('anonymous.bin'), findsNothing);
    });

    test('active cloud saves are scoped to the signed-in owner', () async {
      await _signIn('acc-b');

      final a = TransferTask(
        id: 'cloud-a',
        direction: TransferDirection.download,
        fileName: 'cloud-a.zip',
        status: TransferStatus.running,
        cloudProvider: 'onedrive',
        ownerAccountId: 'acc-a',
      );
      final b = TransferTask(
        id: 'cloud-b',
        direction: TransferDirection.download,
        fileName: 'cloud-b.zip',
        status: TransferStatus.running,
        cloudProvider: 'onedrive',
        ownerAccountId: 'acc-b',
      );

      TransferManager.instance.tasks.value = <TransferTask>[a, b];

      final visible = TransferManager.instance.activeCloudSaves('onedrive');

      expect(visible.map((t) => t.id), <String>['cloud-b']);
    });

    testWidgets('Clear finished removes only the visible account\'s cards',
        (tester) async {
      await _signIn('acc-a');

      final a = TransferTask(
        id: 'a-finished',
        direction: TransferDirection.download,
        fileName: 'a-finished.pdf',
        status: TransferStatus.completed,
        ownerAccountId: 'acc-a',
      );
      final b = TransferTask(
        id: 'b-finished',
        direction: TransferDirection.download,
        fileName: 'b-finished.pdf',
        status: TransferStatus.completed,
        ownerAccountId: 'acc-b',
      );

      TransferManager.instance.tasks.value = <TransferTask>[a, b];

      await _pumpScreen(tester);

      expect(find.text('a-finished.pdf'), findsOneWidget);
      expect(find.text('b-finished.pdf'), findsNothing);

      await tester.tap(find.text('Clear finished'));
      await tester.pumpAndSettle();

      final remaining = TransferManager.instance.tasks.value;
      expect(remaining.any((t) => t.id == 'a-finished'), isFalse);
      expect(remaining.any((t) => t.id == 'b-finished'), isTrue);
    });
  });

  group('history load identity guard', () {
    test('publishes only while the same account is still active', () {
      expect(
        historyLoadIsCurrent(
          hasOnlineToken: true,
          loadedAccountId: 'acc-a',
          activeAccountId: 'acc-a',
        ),
        isTrue,
      );
      expect(
        historyLoadIsCurrent(
          hasOnlineToken: true,
          loadedAccountId: 'acc-a',
          activeAccountId: 'acc-b',
        ),
        isFalse,
      );
      expect(
        historyLoadIsCurrent(
          hasOnlineToken: false,
          loadedAccountId: 'acc-a',
          activeAccountId: 'acc-a',
        ),
        isFalse,
      );
      expect(
        historyLoadIsCurrent(
          hasOnlineToken: true,
          loadedAccountId: 'acc-a',
          activeAccountId: null,
        ),
        isFalse,
      );
    });
  });

  group('clear history', () {
    testWidgets('confirmation clears history but leaves live transfers',
        (tester) async {
      await _record(
        'acc-a',
        id: 'clear-1',
        fileName: 'history.pdf',
      );
      await _signIn('acc-a');

      final live = TransferTask(
        id: 'live-1',
        direction: TransferDirection.upload,
        fileName: 'uploading.bin',
        status: TransferStatus.running,
        ownerAccountId: 'acc-a',
      )..progress = 0.4;

      TransferManager.instance.tasks.value = <TransferTask>[live];

      await _pumpScreen(tester);

      expect(find.text('history.pdf'), findsOneWidget);
      expect(find.text('uploading.bin'), findsOneWidget);

      await tester.tap(find.text('Clear history'));
      await tester.pumpAndSettle();

      expect(find.text('Clear transfer history?'), findsOneWidget);

      await tester.tap(find.text('Clear'));
      await tester.pumpAndSettle();

      expect(find.text('history.pdf'), findsNothing);
      expect(find.text('History'), findsNothing);

      // The live transfer is untouched.
      expect(find.text('uploading.bin'), findsOneWidget);

      final stored = await TransferHistoryStore.instance.load(
        accountId: 'acc-a',
      );
      expect(stored, isEmpty);
    });

    testWidgets('cancelling the confirmation keeps history', (tester) async {
      await _record(
        'acc-a',
        id: 'keep-1',
        fileName: 'keep.pdf',
      );
      await _signIn('acc-a');

      await _pumpScreen(tester);

      await tester.tap(find.text('Clear history'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(find.text('keep.pdf'), findsOneWidget);
      expect(find.text('History'), findsOneWidget);

      final stored = await TransferHistoryStore.instance.load(
        accountId: 'acc-a',
      );
      expect(stored, hasLength(1));
    });
  });
}
