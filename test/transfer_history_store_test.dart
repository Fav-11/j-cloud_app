// test/transfer_history_store_test.dart
//
// Feature 1: durable, per-account transfer history.
//
// These tests exercise the real store: the same key layout, JSON and
// serialized write path the app uses. SharedPreferences is in-memory
// through setMockInitialValues.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/relay_service.dart';
import 'package:my_cloud_app/services/transfer_history_store.dart';
import 'package:my_cloud_app/services/transfer_manager.dart'
    show TransferTask, TransferDirection, TransferStatus, TransferType;

import 'support/fake_secure_storage.dart';

String _indexKey(String accountId) => 'transfer_history_v1_${accountId}_index';

String _dayKey(String accountId, DateTime date) {
  final day = date.day.toString().padLeft(2, '0');
  return 'transfer_history_v1_${accountId}_'
      '${date.year.toString().padLeft(4, '0')}_'
      '${date.month.toString().padLeft(2, '0')}_$day';
}

/// A history key written with a literal suffix, so a test can seed a
/// pre-rewrite month key (`2026_11`) or a malformed one (`2026_13`).
String _rawKey(String accountId, String suffix) =>
    'transfer_history_v1_${accountId}_$suffix';

String _monthKeyString(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}_'
    '${date.month.toString().padLeft(2, '0')}';

/// Where `migrateToDayKeys` keeps the pre-rewrite month values.
String _backupKey() => 'transfer_history_v1_migration_backup';

TransferTask _task({
  String id = 't1',
  String fileName = 'report.pdf',
  TransferStatus status = TransferStatus.completed,
  TransferType? type,
  TransferDirection direction = TransferDirection.download,
  int totalBytes = 2048,
  String? sourcePath = '/phone/report.pdf',
  String? destinationPath = '/laptop/docs/report.pdf',
  bool? destinationSaved = true,
  String? error,
  String? notice,
  String? cloudJobId,
  String? cloudProvider,
  String? destinationLabel,
  DateTime? finishedAt,
}) {
  final task = TransferTask(
    id: id,
    direction: direction,
    fileName: fileName,
    status: status,
    cloudProvider: cloudProvider,
    destinationLabel: destinationLabel,
    transferType: type,
    sourcePath: sourcePath,
    destinationPath: destinationPath,
    destinationSaved: destinationSaved,
  );

  task.totalBytes = totalBytes;
  task.finishedAt = finishedAt ?? DateTime(2026, 11, 19, 10, 30);
  task.error = error;
  task.notice = notice;
  task.cloudJobId = cloudJobId;

  return task;
}

Map<String, dynamic> _recordJson(
  String id,
  DateTime finishedAt, {
  String status = 'completed',
}) {
  final ms = finishedAt.millisecondsSinceEpoch;

  return <String, dynamic>{
    'i': id,
    'f': '$id.txt',
    's': 10,
    'ty': 'download',
    'st': status,
    'sp': '/phone/$id.txt',
    'dp': '/laptop/$id.txt',
    'ds': true,
    'sa': ms,
    'fa': ms,
    'ra': ms,
  };
}

/// Seeds history the way the app writes it: one key per day.
Future<void> _seedDay(
  String accountId,
  DateTime date,
  List<Map<String, dynamic>> records,
) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(
    _dayKey(accountId, date),
    jsonEncode(records),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    setUpSecureStorageMock();
    RelayService.shutdownForTesting = () async {};
    ApiService.setAuthStateForTesting();
    ApiService.onSignedOut = null;
  });

  tearDown(() {
    ApiService.setAuthStateForTesting();
    ApiService.onSignedOut = null;
    RelayService.shutdownForTesting = null;
  });

  group('terminal recording', () {
    test('a completed transfer is recorded with its metadata', () async {
      final store = TransferHistoryStore();

      await store.recordTerminal(
        _task(notice: 'Daily limit now reached.'),
        accountId: 'acc-a',
      );

      final records = await store.load(accountId: 'acc-a');

      expect(records, hasLength(1));
      final record = records.single;

      expect(record.fileName, 'report.pdf');
      expect(record.sizeBytes, 2048);
      expect(record.transferType, TransferType.download);
      expect(record.status, TransferStatus.completed);
      expect(record.sourcePath, '/phone/report.pdf');
      expect(record.destinationPath, '/laptop/docs/report.pdf');
      expect(record.destinationSaved, isTrue);
      expect(record.notice, 'Daily limit now reached.');
      expect(record.finishedAt, DateTime(2026, 11, 19, 10, 30));
    });

    test('a failed transfer is recorded with its error', () async {
      final store = TransferHistoryStore();

      await store.recordTerminal(
        _task(
          status: TransferStatus.failed,
          destinationSaved: false,
          error: 'The laptop could not be reached.',
        ),
        accountId: 'acc-a',
      );

      final record = (await store.load(accountId: 'acc-a')).single;

      expect(record.status, TransferStatus.failed);
      expect(record.error, 'The laptop could not be reached.');
      expect(record.destinationSaved, isFalse);
    });

    test('a cancelled transfer is recorded', () async {
      final store = TransferHistoryStore();

      await store.recordTerminal(
        _task(
          status: TransferStatus.cancelled,
          destinationSaved: false,
        ),
        accountId: 'acc-a',
      );

      final record = (await store.load(accountId: 'acc-a')).single;

      expect(record.status, TransferStatus.cancelled);
    });

    test('an active transfer is never recorded', () async {
      final store = TransferHistoryStore();
      final task = _task(status: TransferStatus.running);

      await store.recordTerminal(task, accountId: 'acc-a');

      expect(await store.load(accountId: 'acc-a'), isEmpty);
    });

    test('a fresh store instance loads records written earlier', () async {
      await TransferHistoryStore().recordTerminal(
        _task(id: 'survivor'),
        accountId: 'acc-a',
      );

      // A new instance holds no memory; this proves the record is on disk.
      final restored = await TransferHistoryStore().load(accountId: 'acc-a');

      expect(restored, hasLength(1));
      expect(restored.single.fileName, 'report.pdf');
    });
  });

  group('account isolation', () {
    test('two accounts never see each other\'s history', () async {
      final store = TransferHistoryStore();

      await store.recordTerminal(
        _task(id: 'a1', fileName: 'account-a.pdf'),
        accountId: 'acc-a',
      );
      await store.recordTerminal(
        _task(id: 'b1', fileName: 'account-b.pdf'),
        accountId: 'acc-b',
      );

      final a = await store.load(accountId: 'acc-a');
      final b = await store.load(accountId: 'acc-b');

      expect(a.map((r) => r.fileName), <String>['account-a.pdf']);
      expect(b.map((r) => r.fileName), <String>['account-b.pdf']);
    });

    test('clearForAccount removes only the requested account', () async {
      final store = TransferHistoryStore();

      await store.recordTerminal(
        _task(id: 'a1'),
        accountId: 'acc-a',
      );
      await store.recordTerminal(
        _task(id: 'b1', fileName: 'keep.pdf'),
        accountId: 'acc-b',
      );

      expect(await store.clearForAccount('acc-a'), isTrue);

      final prefs = await SharedPreferences.getInstance();
      final aKeys = prefs
          .getKeys()
          .where((key) => key.startsWith('transfer_history_v1_acc-a_'))
          .toList();

      expect(aKeys, isEmpty);
      expect(prefs.getString(_indexKey('acc-a')), isNull);
      expect(await store.load(accountId: 'acc-a'), isEmpty);

      final b = await store.load(accountId: 'acc-b');
      expect(b, hasLength(1));
      expect(b.single.fileName, 'keep.pdf');
    });

    test('clearForAccount removes orphaned months not in the index', () async {
      final store = TransferHistoryStore();
      final prefs = await SharedPreferences.getInstance();
      final date = DateTime(2026, 11, 1);

      await _seedDay('acc-a', date, <Map<String, dynamic>>[
        _recordJson('orphan', date),
      ]);
      await prefs.setString(
        _indexKey('acc-a'),
        jsonEncode(<String, dynamic>{
          'v': 1,
          'months': <String>[], // deliberately stale
        }),
      );

      expect(await store.clearForAccount('acc-a'), isTrue);

      expect(
        prefs.getKeys().where((k) => k.startsWith('transfer_history_v1_acc-a_')),
        isEmpty,
      );
    });

    test('clearForAccount protects a longer account id sharing its prefix',
        () async {
      final store = TransferHistoryStore();
      final prefs = await SharedPreferences.getInstance();

      await store.recordTerminal(
        _task(id: 'acc-one', fileName: 'acc-one.pdf'),
        accountId: 'acc_1',
      );
      await prefs.setString(
        _rawKey('acc_1', 'bogus'),
        'acc_1 malformed data',
      );
      await prefs.setString(
        _rawKey('acc', 'bogus'),
        'acc malformed data',
      );

      expect(await store.clearForAccount('acc'), isTrue);

      // 'acc' must not consume the longer account's valid or malformed
      // keys, even though 'acc_1' starts with 'acc_'.
      final accOne = await store.load(accountId: 'acc_1');
      expect(accOne, hasLength(1));
      expect(accOne.single.fileName, 'acc-one.pdf');
      expect(
        prefs.getString('transfer_history_v1_acc_1_bogus'),
        'acc_1 malformed data',
      );

      expect(await store.clearForAccount('acc_1'), isTrue);
      expect(
        prefs.getKeys().where((k) => k.startsWith('transfer_history_v1_acc_1_')),
        isEmpty,
      );
    });

    test('clearForAccount removes malformed keys under the same account',
        () async {
      final prefs = await SharedPreferences.getInstance();
      final store = TransferHistoryStore();

      await prefs.setString(
        _rawKey('acc-a', '2026_13'),
        'not a real month',
      );
      await prefs.setString(
        _rawKey('acc-a', 'bogus'),
        'personal data in a malformed key',
      );
      await prefs.setString(
        _rawKey('acc-b', '2026_13'),
        'another account must keep this',
      );

      expect(await store.clearForAccount('acc-a'), isTrue);

      final keys = prefs.getKeys();

      expect(
        keys.where((k) => k.startsWith('transfer_history_v1_acc-a_')),
        isEmpty,
      );
      expect(
        keys,
        contains('transfer_history_v1_acc-b_2026_13'),
      );
      expect(
        prefs.getString('transfer_history_v1_acc-b_2026_13'),
        'another account must keep this',
      );
    });
  });

  group('corruption recovery', () {
    test('one corrupt month does not block the other months', () async {
      final store = TransferHistoryStore();
      final prefs = await SharedPreferences.getInstance();
      final good = DateTime(2026, 10, 4);

      await _seedDay('acc-a', good, <Map<String, dynamic>>[
        _recordJson('good', good),
      ]);
      await prefs.setString(
        _dayKey('acc-a', DateTime(2026, 11, 4)),
        '{this is not json',
      );

      final records = await store.load(accountId: 'acc-a');

      expect(records, hasLength(1));
      expect(records.single.id, 'good');
    });

    test('a malformed record is skipped but its siblings load', () async {
      final store = TransferHistoryStore();
      final date = DateTime(2026, 11, 4);

      await _seedDay('acc-a', date, <Map<String, dynamic>>[
        <String, dynamic>{'i': '', 'f': 'bad', 'st': 'completed'},
        _recordJson('valid', date),
      ]);

      final records = await store.load(accountId: 'acc-a');

      expect(records, hasLength(1));
      expect(records.single.id, 'valid');
    });

    test('a malformed month key is ignored, not treated as history',
        () async {
      final store = TransferHistoryStore();
      final prefs = await SharedPreferences.getInstance();

      await prefs.setString(
        _rawKey('acc-a', '2026_13'),
        jsonEncode(<Map<String, dynamic>>[
          _recordJson('bad-month', DateTime(2026, 12, 1)),
        ]),
      );

      expect(await store.load(accountId: 'acc-a'), isEmpty);
    });

    test('a missing index is rebuilt from the account prefix', () async {
      final store = TransferHistoryStore();
      final date = DateTime(2026, 11, 4);

      await _seedDay('acc-a', date, <Map<String, dynamic>>[
        _recordJson('scan', date),
      ]);

      final records = await store.load(accountId: 'acc-a');

      expect(records, hasLength(1));
      expect(records.single.id, 'scan');

      final prefs = await SharedPreferences.getInstance();
      final day = DateTime(2026, 11, 4);
      final index = prefs.getString(_indexKey('acc-a'));

      expect(index, isNotNull);
      expect(
        (jsonDecode(index!) as Map<String, dynamic>)['months'],
        contains('${_monthKeyString(day)}_04'),
      );
    });

    test('a corrupt index is rebuilt and the records still load', () async {
      final store = TransferHistoryStore();
      final prefs = await SharedPreferences.getInstance();
      final date = DateTime(2026, 11, 4);

      await _seedDay('acc-a', date, <Map<String, dynamic>>[
        _recordJson('still-here', date),
      ]);
      await prefs.setString(_indexKey('acc-a'), 'not-json');

      final records = await store.load(accountId: 'acc-a');

      expect(records, hasLength(1));
      expect(records.single.id, 'still-here');

      final rebuilt = jsonDecode(prefs.getString(_indexKey('acc-a'))!);
      expect(
        (rebuilt as Map<String, dynamic>)['months'],
        contains('${_monthKeyString(DateTime(2026, 11, 4))}_04'),
      );
    });
  });

  group('limits and retention', () {
    test('the 2,000-record cap removes the oldest, never the newest',
        () async {
      final store = TransferHistoryStore();
      final date = DateTime(2026, 11, 4);
      final base = date.millisecondsSinceEpoch;

      final seeded = <Map<String, dynamic>>[];

      for (var i = 0; i < TransferHistoryStore.maxRecordsPerMonth; i++) {
        seeded.add(<String, dynamic>{
          'i': 'old-$i',
          'f': 'old-$i.txt',
          's': 1,
          'ty': 'download',
          'st': 'completed',
          'ra': base + i,
          'fa': base + i,
          'sa': base + i,
        });
      }

      await _seedDay('acc-a', date, seeded);

      await store.recordTerminal(
        _task(
          id: 'newest',
          finishedAt: date.add(const Duration(minutes: 5)),
        ),
        accountId: 'acc-a',
      );

      final records = await store.load(accountId: 'acc-a');

      expect(
        records,
        hasLength(TransferHistoryStore.maxRecordsPerMonth),
      );
      expect(
        records.any((r) => r.id == 'old-0'),
        isFalse,
        reason: 'the oldest record must be evicted first',
      );
      expect(records.any((r) => r.id == 'task:newest'), isTrue);

      final prefs = await SharedPreferences.getInstance();
      final stored = jsonDecode(
        prefs.getString(_dayKey('acc-a', date))!,
      ) as List<dynamic>;

      expect(stored, hasLength(TransferHistoryStore.maxRecordsPerMonth));
    });

    test('12-month pruning removes only expired months', () async {
      final store = TransferHistoryStore();
      final now = DateTime.now();
      final expired = DateTime(now.year, now.month - 13, 15);
      final kept = DateTime(now.year, now.month - 11, 15);

      await _seedDay('acc-a', expired, <Map<String, dynamic>>[
        _recordJson('expired', expired),
      ]);
      await _seedDay('acc-a', kept, <Map<String, dynamic>>[
        _recordJson('kept', kept),
      ]);

      await store.pruneAllAccounts();

      final prefs = await SharedPreferences.getInstance();

      expect(prefs.getString(_dayKey('acc-a', expired)), isNull);
      expect(prefs.getString(_dayKey('acc-a', kept)), isNotNull);

      final records = await store.load(accountId: 'acc-a');
      expect(records.map((r) => r.id), <String>['kept']);
    });

    test('writing new history also prunes expired months', () async {
      final store = TransferHistoryStore();
      final now = DateTime.now();
      final expired = DateTime(now.year, now.month - 13, 15);

      await _seedDay('acc-a', expired, <Map<String, dynamic>>[
        _recordJson('expired', expired),
      ]);

      await store.recordTerminal(
        _task(id: 'current', finishedAt: now),
        accountId: 'acc-a',
      );

      final prefs = await SharedPreferences.getInstance();

      expect(prefs.getString(_dayKey('acc-a', expired)), isNull);
    });
  });

  group('deduplication and concurrency', () {
    test('a restored cloud save upserts the same cloud job record', () async {
      final store = TransferHistoryStore();

      await store.recordTerminal(
        _task(
          id: 'local-first',
          cloudJobId: 'job-77',
          cloudProvider: 'onedrive',
          destinationLabel: 'OneDrive › My files',
          type: TransferType.cloudSave,
          finishedAt: DateTime(2026, 11, 19, 10),
        ),
        accountId: 'acc-a',
      );

      // Restored as a NEW local task id, same laptop job.
      await store.recordTerminal(
        _task(
          id: 'local-restored',
          cloudJobId: 'job-77',
          cloudProvider: 'onedrive',
          destinationLabel: 'OneDrive › My files',
          type: TransferType.cloudSave,
          status: TransferStatus.completed,
          notice: 'Saved to OneDrive › My files',
          finishedAt: DateTime(2026, 11, 19, 10, 5),
        ),
        accountId: 'acc-a',
      );

      final records = await store.load(accountId: 'acc-a');

      expect(records, hasLength(1));
      expect(records.single.id, 'cloud:job-77');
      expect(records.single.status, TransferStatus.completed);
      expect(records.single.notice, 'Saved to OneDrive › My files');
      expect(records.single.transferType, TransferType.cloudSave);
    });

    test('concurrent terminal writes do not corrupt the stored records',
        () async {
      final store = TransferHistoryStore();
      final date = DateTime(2026, 11, 19, 10, 30);

      await Future.wait(
        List<Future<void>>.generate(
          10,
          (i) => store.recordTerminal(
            _task(
              id: 'concurrent-$i',
              fileName: 'file-$i.txt',
              finishedAt: date.add(Duration(seconds: i)),
            ),
            accountId: 'acc-a',
          ),
        ),
      );

      final records = await store.load(accountId: 'acc-a');

      expect(records, hasLength(10));
      expect(
        records.map((r) => r.fileName).toSet(),
        List<String>.generate(10, (i) => 'file-$i.txt').toSet(),
      );
    });
  });

  group('account deletion does not touch local history', () {
    test('deleting an account keeps its records and other accounts\'',
        () async {
      final store = TransferHistoryStore();

      await store.recordTerminal(
        _task(id: 'deleted-account'),
        accountId: 'acc-a',
      );
      await store.recordTerminal(
        _task(id: 'other-account', fileName: 'other.pdf'),
        accountId: 'acc-b',
      );

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('last_signed_in_online_user_id', 'acc-a');

      ApiService.setAuthStateForTesting(onlineToken: 'opaque-token');

      var signedOut = 0;
      ApiService.onSignedOut = () => signedOut++;

      await ApiService.handleDeletedAccount();

      // Existing session/credential clearing is unchanged.
      expect(signedOut, 1);
      expect(ApiService.hasOnlineToken, isFalse);

      // Stage 2A must not add a new local history-deletion process to
      // account deletion. The records remain until the separately
      // approved deletion UX decides how to handle them.
      final deleted = await store.load(accountId: 'acc-a');
      expect(deleted, hasLength(1));
      expect(deleted.single.fileName, 'report.pdf');

      final other = await store.load(accountId: 'acc-b');
      expect(other, hasLength(1));
      expect(other.single.fileName, 'other.pdf');
    });
  });

  group('day-key migration', () {
    test('a month key is rewritten into one key per day', () async {
      final store = TransferHistoryStore();
      final prefs = await SharedPreferences.getInstance();

      // History as it was written before the rewrite: two days in one
      // month sharing a single key.
      final early = DateTime(2026, 11, 4, 9);
      final late = DateTime(2026, 11, 19, 9);
      final monthJson = jsonEncode(<Map<String, dynamic>>[
        _recordJson('early', early),
        _recordJson('early-again', early.add(const Duration(hours: 1))),
        _recordJson('late', late),
      ]);
      await prefs.setString(_rawKey('acc-a', '2026_11'), monthJson);

      expect(await store.migrateToDayKeys(), isTrue);

      expect(prefs.getString(_rawKey('acc-a', '2026_11')), isNull);
      expect(prefs.getString(_dayKey('acc-a', early)), isNotNull);
      expect(prefs.getString(_dayKey('acc-a', late)), isNotNull);

      final records = await store.load(accountId: 'acc-a');
      expect(
        records.map((r) => r.id),
        <String>['late', 'early-again', 'early'],
      );

      // The original month value is kept verbatim for recovery.
      final backup = jsonDecode(prefs.getString(_backupKey())!)
          as Map<String, dynamic>;
      expect(backup['v'], 1);
      expect(
        (backup['months'] as Map<String, dynamic>)['acc-a_2026_11'],
        monthJson,
      );
    });

    test('a second run rewrites nothing and keeps the backup', () async {
      final store = TransferHistoryStore();
      final prefs = await SharedPreferences.getInstance();
      final day = DateTime(2026, 11, 4, 9);

      await prefs.setString(
        _rawKey('acc-a', '2026_11'),
        jsonEncode(<Map<String, dynamic>>[_recordJson('kept', day)]),
      );

      expect(await store.migrateToDayKeys(), isTrue);
      final backup = prefs.getString(_backupKey());
      expect(backup, isNotNull);

      expect(await store.migrateToDayKeys(), isFalse);
      expect(prefs.getString(_backupKey()), backup);
      expect((await store.load(accountId: 'acc-a')).single.id, 'kept');
    });

    test('an unreadable month key is left for the next run', () async {
      final store = TransferHistoryStore();
      final prefs = await SharedPreferences.getInstance();

      await prefs.setString(
        _rawKey('acc-a', '2026_11'),
        'this is not json',
      );

      expect(await store.migrateToDayKeys(), isFalse);
      expect(prefs.getString(_rawKey('acc-a', '2026_11')), 'this is not json');

      // The rest of the account still reads.
      await store.recordTerminal(
        _task(id: 'readable'),
        accountId: 'acc-a',
      );
      expect(
        (await store.load(accountId: 'acc-a')).map((r) => r.id),
        <String>['task:readable'],
      );
    });

    test('a rewritten cloud save still upserts under its laptop job id',
        () async {
      final store = TransferHistoryStore();
      final prefs = await SharedPreferences.getInstance();
      final day = DateTime(2026, 11, 4, 10);

      await prefs.setString(
        _rawKey('acc-a', '2026_11'),
        jsonEncode(<Map<String, dynamic>>[
          _recordJson('cloud:job-77', day),
        ]),
      );

      expect(await store.migrateToDayKeys(), isTrue);

      // Restored as a new local task id, same laptop job, same day.
      await store.recordTerminal(
        _task(
          id: 'local-restored',
          cloudJobId: 'job-77',
          cloudProvider: 'onedrive',
          type: TransferType.cloudSave,
          notice: 'Saved to OneDrive › My files',
          finishedAt: day.add(const Duration(minutes: 5)),
        ),
        accountId: 'acc-a',
      );

      final records = await store.load(accountId: 'acc-a');
      expect(records, hasLength(1));
      expect(records.single.id, 'cloud:job-77');
      expect(records.single.notice, 'Saved to OneDrive › My files');
    });

    test('another account\'s month keys are rewritten independently',
        () async {
      final store = TransferHistoryStore();
      final prefs = await SharedPreferences.getInstance();
      final day = DateTime(2026, 11, 4, 9);

      await prefs.setString(
        _rawKey('acc-a', '2026_11'),
        jsonEncode(<Map<String, dynamic>>[_recordJson('a', day)]),
      );
      await prefs.setString(
        _rawKey('acc-b', '2026_11'),
        jsonEncode(<Map<String, dynamic>>[_recordJson('b', day)]),
      );

      expect(await store.migrateToDayKeys(), isTrue);

      expect(prefs.getString(_dayKey('acc-a', day)), isNotNull);
      expect(prefs.getString(_dayKey('acc-b', day)), isNotNull);
      expect(prefs.getString(_rawKey('acc-a', '2026_11')), isNull);
      expect(prefs.getString(_rawKey('acc-b', '2026_11')), isNull);

      expect((await store.load(accountId: 'acc-a')).single.id, 'a');
      expect((await store.load(accountId: 'acc-b')).single.id, 'b');
    });
  });
}
