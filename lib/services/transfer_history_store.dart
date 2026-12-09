// lib/services/transfer_history_store.dart
//
// Feature 1: durable history of finished transfers.
//
// Only terminal transfers are stored. The live queue in TransferManager
// stays the source of truth for active work; this store is written once
// when a task completes, fails or is cancelled.
//
// Layout, one account at a time:
//
//   transfer_history_v1_<accountId>_index        {"v":1,"months":[...]}
//   transfer_history_v1_<accountId>_<YYYY_MM_DD> [record, ...]
//
// Keys group one day. `migrateToDayKeys` rewrites the older
// YYYY_MM keys once, after first copying them to
// `transfer_history_v1_migration_backup`; a key of either shape still
// reads, so an unfinished rewrite loses nothing.
//
// A record is upserted by a stable id. Cloud saves use their laptop job
// id, so a save restored under a new local task id updates the same
// record instead of creating a second one.
//
// File names and paths are personal data. They stay in app-private
// SharedPreferences, are never logged, and are never sent to the laptop,
// the online backend or the relay.

import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/transfer.dart';

/// One terminal transfer, as persisted.
class TransferHistoryRecord {
  const TransferHistoryRecord({
    required this.id,
    required this.fileName,
    required this.status,
    required this.recordedAt,
    this.cloudJobId,
    this.sizeBytes = -1,
    this.transferType,
    this.sourcePath,
    this.destinationPath,
    this.destinationSaved,
    this.startedAt,
    this.finishedAt,
    this.error,
    this.notice,
    this.cloudProvider,
    this.destinationLabel,
  });

  /// Stable identity for upserts: `cloud:<jobId>` or `task:<taskId>`.
  final String id;

  final String? cloudJobId;
  final String fileName;

  /// -1 when the size was never known.
  final int sizeBytes;

  /// Null for an older record that did not store it.
  final TransferType? transferType;

  /// Always terminal (completed, failed or cancelled).
  final TransferStatus status;

  final String? sourcePath;
  final String? destinationPath;

  /// True only when the bytes reached the selected folder or the cloud.
  final bool? destinationSaved;

  final DateTime? startedAt;
  final DateTime? finishedAt;
  final String? error;
  final String? notice;
  final String? cloudProvider;
  final String? destinationLabel;
  final DateTime recordedAt;

  /// The transfer's own timestamp, or null when neither end was stored.
  DateTime? get transferTime => finishedAt ?? startedAt;

  /// Used for ordering and grouping. A record always has [recordedAt],
  /// so this never invents a transfer time -- it only falls back to the
  /// moment the record was written.
  DateTime get sortTime => transferTime ?? recordedAt;

  /// Builds a record from a finished task, or null while it is active.
  static TransferHistoryRecord? fromTask(
    TransferTask task, {
    DateTime? now,
  }) {
    if (task.isActive) return null;

    final jobId = task.cloudJobId;
    final stableId = (jobId != null && jobId.isNotEmpty)
        ? 'cloud:$jobId'
        : 'task:${task.id}';

    return TransferHistoryRecord(
      id: stableId,
      cloudJobId: jobId,
      fileName: task.fileName,
      sizeBytes: task.totalBytes > 0 ? task.totalBytes : -1,
      transferType: task.transferType,
      status: task.status,
      sourcePath: task.sourcePath,
      destinationPath: task.destinationPath,
      destinationSaved: task.destinationSaved,
      startedAt: task.startedAt,
      finishedAt: task.finishedAt,
      error: task.error,
      notice: task.notice,
      cloudProvider: task.cloudProvider,
      destinationLabel: task.destinationLabel,
      recordedAt: now ?? DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() {
    final json = <String, dynamic>{
      'i': id,
      'f': fileName,
      's': sizeBytes,
      'st': status.name,
      'ra': recordedAt.millisecondsSinceEpoch,
    };

    final type = transferType;
    if (type != null) json['ty'] = type.name;
    if (cloudJobId != null) json['c'] = cloudJobId;
    if (sourcePath != null) json['sp'] = sourcePath;
    if (destinationPath != null) json['dp'] = destinationPath;
    if (destinationSaved != null) json['ds'] = destinationSaved;
    if (startedAt != null) json['sa'] = startedAt!.millisecondsSinceEpoch;
    if (finishedAt != null) json['fa'] = finishedAt!.millisecondsSinceEpoch;
    if (error != null) json['e'] = error;
    if (notice != null) json['n'] = notice;
    if (cloudProvider != null) json['cp'] = cloudProvider;
    if (destinationLabel != null) json['dl'] = destinationLabel;

    return json;
  }

  /// Returns null only when the entry cannot represent a terminal
  /// transfer. Missing optional fields degrade to null / unknown so an
  /// older or partial record still loads.
  static TransferHistoryRecord? fromJson(Object? value) {
    if (value is! Map) return null;

    final id = _string(value['i']);
    final fileName = _string(value['f']);
    final status = _terminalStatus(value['st']);

    if (id == null || fileName == null || status == null) return null;

    DateTime? date(Object? raw) {
      if (raw is! num) return null;
      final ms = raw.toInt();
      if (ms <= 0) return null;
      return DateTime.fromMillisecondsSinceEpoch(ms);
    }

    final startedAt = date(value['sa']);
    final finishedAt = date(value['fa']);
    final recordedAt = date(value['ra']) ?? finishedAt ?? startedAt;

    if (recordedAt == null) return null;

    final size = value['s'];
    final saved = value['ds'];

    return TransferHistoryRecord(
      id: id,
      cloudJobId: _string(value['c']),
      fileName: fileName,
      sizeBytes: size is num && size.toInt() > 0 ? size.toInt() : -1,
      transferType: _transferType(value['ty']),
      status: status,
      sourcePath: _string(value['sp']),
      destinationPath: _string(value['dp']),
      destinationSaved: saved is bool ? saved : null,
      startedAt: startedAt,
      finishedAt: finishedAt,
      error: _string(value['e']),
      notice: _string(value['n']),
      cloudProvider: _string(value['cp']),
      destinationLabel: _string(value['dl']),
      recordedAt: recordedAt,
    );
  }

  static String? _string(Object? value) {
    if (value is! String || value.isEmpty) return null;
    return value;
  }

  static TransferStatus? _terminalStatus(Object? value) {
    if (value is! String) return null;

    for (final status in TransferStatus.values) {
      if (status.name != value) continue;
      if (status == TransferStatus.completed ||
          status == TransferStatus.failed ||
          status == TransferStatus.cancelled) {
        return status;
      }
      return null;
    }

    return null;
  }

  static TransferType? _transferType(Object? value) {
    if (value is! String) return null;

    for (final type in TransferType.values) {
      if (type.name == value) return type;
    }

    return null;
  }
}

class _IndexState {
  const _IndexState(this.months, this.valid);

  final List<String> months;
  final bool valid;
}

/// Durable terminal-transfer history, isolated per account and month.
class TransferHistoryStore {
  TransferHistoryStore();

  /// The app uses one store; tests use fresh instances to prove that
  /// nothing is held only in memory.
  static final TransferHistoryStore instance = TransferHistoryStore();

  static const String _prefix = 'transfer_history_v1_';

  /// Hard cap per month. Oldest records are removed first.
  static const int maxRecordsPerMonth = 2000;

  /// 12 months including the current one.
  static const int retentionMonths = 12;

  static final RegExp _monthPattern = RegExp(r'^\d{4}_(0[1-9]|1[0-2])$');

  /// Day grouping, added by the one-time `migrateToDayKeys` sweep. A day key
  /// still sorts before its month's later days, so ordering is unchanged.
  static final RegExp _dayPattern =
      RegExp(r'^\d{4}_(0[1-9]|1[0-2])_(0[1-9]|[12]\d|3[01])$');

  /// Where the pre-migration month keys are kept verbatim.
  static const String _migrationBackupKey =
      '${_prefix}migration_backup';

  /// Writes run one after another. Reads do not join the queue: a
  /// SharedPreferences write is atomic, and load() merges the index with
  /// a prefix scan, so a read mid-write still sees consistent data.
  ///
  /// An explicit job list is used rather than a retained Future chain:
  /// a Future created in one widget-test fake-async zone can never be
  /// chained onto from a later test zone. The list has no zone affinity
  /// and drains immediately, so serialization has nothing to leak.
  final List<_HistoryWrite> _writes = <_HistoryWrite>[];
  bool _draining = false;

  Future<void> _serialized(Future<void> Function() action) {
    final job = _HistoryWrite(action);
    _writes.add(job);
    _drainWrites();
    return job.done.future;
  }

  void _drainWrites() {
    if (_draining) return;
    _draining = true;
    unawaited(_runWrites());
  }

  Future<void> _runWrites() async {
    try {
      while (_writes.isNotEmpty) {
        final job = _writes.removeAt(0);

        try {
          await job.action();
        } catch (_) {
          // History is best-effort: a storage failure must never break
          // a transfer or the Transfers screen.
        }

        job.done.complete();
      }
    } finally {
      _draining = false;
    }
  }

  // ------------------------------------------------------------
  // KEYS
  // ------------------------------------------------------------

  static String _indexKey(String accountId) =>
      '$_prefix${accountId}_index';

  static String _monthKey(String accountId, String month) =>
      '$_prefix${accountId}_$month';

  static String _accountPrefix(String accountId) =>
      '$_prefix${accountId}_';

  static String _dayFor(DateTime date) {
    final day = date.day.toString().padLeft(2, '0');
    return '${_monthForRaw(date)}_$day';
  }

  static String _monthForRaw(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}_'
      '${date.month.toString().padLeft(2, '0')}';

  /// The month half of a month key or a day key (`YYYY_MM`), so retention
  /// compares like with like after the day-key rewrite.
  static String _monthOf(String monthOrDay) =>
      monthOrDay.length >= 7 ? monthOrDay.substring(0, 7) : monthOrDay;

  /// Oldest month still retained (current month plus the previous 11).
  static String _cutoffMonth(DateTime now) {
    final total = now.year * 12 + (now.month - 1) - (retentionMonths - 1);
    final year = total ~/ 12;
    final month = total % 12 + 1;
    return '${year.toString().padLeft(4, '0')}_'
        '${month.toString().padLeft(2, '0')}';
  }

  static bool _isMonthKey(String suffix) => _monthPattern.hasMatch(suffix);

  static bool _isDayKey(String suffix) => _dayPattern.hasMatch(suffix);

  /// A month key is pre-migration; a day key is after it. Both are readable
  /// history, so every scan, index and clear path accepts both.
  static bool _isMonthOrDayKey(String suffix) =>
      _isMonthKey(suffix) || _isDayKey(suffix);

  /// The known account with the longest prefix of [key], or null.
  ///
  /// Account ids can contain '_', so `acc` is a prefix of `acc_1`. Without
  /// this check, clearing `acc` could delete `acc_1`'s keys.
  static String? _knownAccountFor(String key, Set<String> knownAccounts) {
    String? best;

    for (final accountId in knownAccounts) {
      if (!key.startsWith(_accountPrefix(accountId))) continue;
      if (best == null || accountId.length > best.length) best = accountId;
    }

    return best;
  }

  static bool _belongsToAccount(
    String key,
    String accountId,
    Set<String> knownAccounts,
  ) {
    final prefix = _accountPrefix(accountId);

    if (!key.startsWith(prefix)) return false;

    final suffix = key.substring(prefix.length);
    if (suffix == 'index' || _isMonthOrDayKey(suffix)) return true;

    // A malformed suffix is still this account's private data unless a
    // more specific known account claims the key. Loading ignores such a
    // key, but clearing must not leave it behind.
    final owner = _knownAccountFor(key, knownAccounts);

    return owner == null || owner == accountId;
  }

  // ------------------------------------------------------------
  // READING
  // ------------------------------------------------------------

  /// Every terminal record for [accountId], newest first.
  ///
  /// A malformed month is skipped on its own; the other months still
  /// load. A missing or corrupt index is rebuilt from the key prefix.
  Future<List<TransferHistoryRecord>> load({required String accountId}) async {
    if (accountId.isEmpty) return <TransferHistoryRecord>[];

    try {
      final prefs = await SharedPreferences.getInstance();
      final index = _readIndex(prefs, accountId);
      final scanned = _scanMonths(prefs, accountId);
      final months = <String>{...index.months, ...scanned}.toList()..sort();

      if (!index.valid) {
        await _serialized(() async {
          final current = _scanMonths(prefs, accountId);
          await _writeIndex(prefs, accountId, current);
        });
      }

      final byId = <String, TransferHistoryRecord>{};

      for (final month in months) {
        for (final record in await _readMonth(prefs, accountId, month)) {
          final existing = byId[record.id];
          if (existing == null ||
              record.sortTime.isAfter(existing.sortTime)) {
            byId[record.id] = record;
          }
        }
      }

      final records = byId.values.toList()
        ..sort((a, b) => b.sortTime.compareTo(a.sortTime));

      return records;
    } catch (_) {
      return <TransferHistoryRecord>[];
    }
  }

  _IndexState _readIndex(SharedPreferences prefs, String accountId) {
    final raw = prefs.getString(_indexKey(accountId));
    if (raw == null || raw.isEmpty) {
      return const _IndexState(<String>[], false);
    }

    try {
      final data = jsonDecode(raw);
      if (data is! Map) return const _IndexState(<String>[], false);

      final months = data['months'];
      if (months is! List) return const _IndexState(<String>[], false);

      var clean = true;
      final valid = <String>{};

      for (final value in months) {
        if (value is String && _isMonthOrDayKey(value)) {
          valid.add(value);
        } else {
          clean = false;
        }
      }

      final sorted = valid.toList()..sort();
      return _IndexState(sorted, clean);
    } catch (_) {
      return const _IndexState(<String>[], false);
    }
  }

  List<String> _scanMonths(SharedPreferences prefs, String accountId) {
    final prefix = _accountPrefix(accountId);
    final months = <String>[];

    for (final key in prefs.getKeys()) {
      if (!key.startsWith(prefix)) continue;

      final suffix = key.substring(prefix.length);
      if (_isMonthOrDayKey(suffix)) months.add(suffix);
    }

    months.sort();
    return months;
  }

  Future<List<TransferHistoryRecord>> _readMonth(
    SharedPreferences prefs,
    String accountId,
    String month,
  ) async {
    try {
      final raw = prefs.getString(_monthKey(accountId, month));
      if (raw == null || raw.isEmpty) return <TransferHistoryRecord>[];

      final data = jsonDecode(raw);
      if (data is! List) return <TransferHistoryRecord>[];

      final records = <TransferHistoryRecord>[];

      for (final value in data) {
        final record = TransferHistoryRecord.fromJson(value);
        if (record != null) records.add(record);
      }

      return records;
    } catch (_) {
      // This month is unreadable; leave it in place and load the rest.
      return <TransferHistoryRecord>[];
    }
  }

  // ------------------------------------------------------------
  // WRITING
  // ------------------------------------------------------------

  /// Records (or updates) one terminal transfer.
  Future<void> recordTerminal(
    TransferTask task, {
    required String accountId,
  }) async {
    final record = TransferHistoryRecord.fromTask(task);
    if (record == null || accountId.isEmpty) return;

    await _serialized(() async {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();

      await _pruneAccount(prefs, accountId, now);

      final day = _dayFor(record.sortTime);

      // A record older than the retention window is not history any
      // more; writing it would reintroduce a month pruning just removed.
      // Comparing the day's month keeps the same 12-month window as before.
      if (_monthOf(day).compareTo(_cutoffMonth(now)) < 0) return;

      final records = await _readMonth(prefs, accountId, day);

      final index = records.indexWhere((r) => r.id == record.id);
      if (index >= 0) {
        records[index] = record;
      } else {
        records.add(record);
      }

      _trim(records);

      await prefs.setString(
        _monthKey(accountId, day),
        jsonEncode(records.map((r) => r.toJson()).toList()),
      );

      await _updateIndex(prefs, accountId);
    });
  }

  /// Keeps the newest [maxRecordsPerMonth] records.
  void _trim(List<TransferHistoryRecord> records) {
    if (records.length <= maxRecordsPerMonth) return;

    records.sort((a, b) => a.sortTime.compareTo(b.sortTime));
    records.removeRange(0, records.length - maxRecordsPerMonth);
  }

  Future<void> _updateIndex(
    SharedPreferences prefs,
    String accountId,
  ) async {
    final index = _readIndex(prefs, accountId);
    final scanned = _scanMonths(prefs, accountId);
    final months = <String>{...index.months, ...scanned}.toList()..sort();

    await _writeIndex(prefs, accountId, months);
  }

  Future<void> _writeIndex(
    SharedPreferences prefs,
    String accountId,
    List<String> months,
  ) async {
    await prefs.setString(
      _indexKey(accountId),
      jsonEncode(<String, dynamic>{
        'v': 1,
        'months': months,
      }),
    );
  }

  /// Removes this account's expired months and rewrites its index.
  Future<void> _pruneAccount(
    SharedPreferences prefs,
    String accountId,
    DateTime now,
  ) async {
    final cutoff = _cutoffMonth(now);
    final index = _readIndex(prefs, accountId);
    final scanned = _scanMonths(prefs, accountId);
    final months = <String>{...index.months, ...scanned}.toList()..sort();

    final kept = <String>[];
    var removed = false;

    for (final month in months) {
      if (_monthOf(month).compareTo(cutoff) < 0) {
        await prefs.remove(_monthKey(accountId, month));
        removed = true;
      } else {
        kept.add(month);
      }
    }

    if (removed || !index.valid) {
      await _writeIndex(prefs, accountId, kept);
    }
  }

  // ------------------------------------------------------------
  // MIGRATION
  // ------------------------------------------------------------

  /// Rewrites every account's month keys into day keys, once, and keeps a
  /// one-time backup of the original month data first.
  ///
  /// Day keys split a month's records by the day the transfer finished (or
  /// started, when no finish time was stored). Records keep their id, so
  /// a cloud save restored later still upserts the same record.
  ///
  /// Returns true when at least one month key was rewritten. A second run
  /// finds no month keys and does nothing, so this is safe to call on every
  /// app start. A month that cannot be rewritten is left in place for the
  /// next run rather than deleted.
  Future<bool> migrateToDayKeys() async {
    var rewrote = false;

    await _serialized(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        var changed = false;

        for (final accountId in _accountsIn(prefs.getKeys())) {
          final monthKeys = prefs
              .getKeys()
              .where((key) => key.startsWith(_accountPrefix(accountId)))
              .where((key) {
                final suffix = key.substring(_accountPrefix(accountId).length);
                return _isMonthKey(suffix);
              })
              .toList()
            ..sort();

          if (monthKeys.isEmpty) continue;

          // Backup before the first change of this run: the raw values,
          // so a recovery path does not depend on the record schema.
          if (!changed) {
            await _writeMigrationBackup(prefs);
          }

          for (final monthKey in monthKeys) {
            final raw = prefs.getString(monthKey);
            if (raw == null || raw.isEmpty) continue;

            final List<dynamic> data;
            try {
              final decoded = jsonDecode(raw);
              if (decoded is! List) continue;
              data = decoded;
            } catch (_) {
              // Unreadable month: leave it for the next run instead of
              // failing the sweep for every other account.
              continue;
            }

            final byDay = <String, Map<String, TransferHistoryRecord>>{};

            for (final value in data) {
              final record = TransferHistoryRecord.fromJson(value);
              if (record == null) continue;

              final day = _dayFor(record.sortTime);
              byDay.putIfAbsent(day, () => {})[record.id] = record;
            }

            if (byDay.isEmpty) {
              // Nothing recoverable: keeping an unreadable month would
              // retry this account on every launch forever.
              await prefs.remove(monthKey);
              changed = true;
              continue;
            }

            for (final entry in byDay.entries) {
              final records = entry.value.values.toList()
                ..sort((a, b) => a.sortTime.compareTo(b.sortTime));
              _trim(records);

              await prefs.setString(
                _monthKey(accountId, entry.key),
                jsonEncode(records.map((r) => r.toJson()).toList()),
              );
            }

            await prefs.remove(monthKey);
            changed = true;
          }

          await _updateIndex(prefs, accountId);
        }

        rewrote = changed;
      } catch (_) {
        // History is best-effort: a storage failure must never break
        // startup. The month keys stay for the next run.
      }
    });

    return rewrote;
  }

  /// Copies every month key's raw JSON into
  /// `_migrationBackupKey`. Only called once per sweep, before the first
  /// rewrite, so a later partial failure still sees the original data.
  Future<void> _writeMigrationBackup(SharedPreferences prefs) async {
    final accounts = _accountsIn(prefs.getKeys());
    final months = <String, dynamic>{};

    for (final accountId in accounts) {
      for (final key in prefs.getKeys()) {
        if (!key.startsWith(_accountPrefix(accountId))) continue;

        final suffix = key.substring(_accountPrefix(accountId).length);
        if (!_isMonthKey(suffix)) continue;

        final raw = prefs.getString(key);
        if (raw == null || raw.isEmpty) continue;

        months['${accountId}_$suffix'] = raw;
      }
    }

    if (months.isEmpty) return;

    await prefs.setString(
      _migrationBackupKey,
      jsonEncode(<String, dynamic>{'v': 1, 'months': months}),
    );
  }

  // ------------------------------------------------------------
  // CLEARING
  // ------------------------------------------------------------

  /// Removes every history key for [accountId] -- the index, every month
  /// or day (including months missing from a stale index), and any
  /// malformed key under the same account prefix. Other accounts are
  /// untouched. Returns false when storage could not be written.
  Future<bool> clearForAccount(String accountId) async {
    if (accountId.isEmpty) return true;

    var cleared = true;

    await _serialized(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final knownAccounts = _accountsIn(prefs.getKeys());

        final keys = prefs
            .getKeys()
            .where(
              (key) =>
                  _belongsToAccount(key, accountId, knownAccounts),
            )
            .toList();

        for (final key in keys) {
          await prefs.remove(key);
        }
      } catch (_) {
        cleared = false;
      }
    });

    return cleared;
  }

  // ------------------------------------------------------------
  // RETENTION
  // ------------------------------------------------------------

  /// Called once at app start. Prunes every account's expired months.
  Future<void> pruneAllAccounts() {
    return _serialized(() async {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();

      for (final accountId in _accountsIn(prefs.getKeys())) {
        await _pruneAccount(prefs, accountId, now);
      }
    });
  }

  /// Account ids present in the key set, parsed from the END of each key
  /// so an id that itself looks like a month is not misread.
  Set<String> _accountsIn(Set<String> keys) {
    final accounts = <String>{};

    for (final key in keys) {
      if (!key.startsWith(_prefix)) continue;

      final rest = key.substring(_prefix.length);

      if (rest.endsWith('_index')) {
        final id = rest.substring(0, rest.length - 6);
        if (id.isNotEmpty) accounts.add(id);
        continue;
      }

      if (rest.length >= 9) {
        final separator = rest[rest.length - 8];
        final month = rest.substring(rest.length - 7);
        if (separator == '_' && _isMonthKey(month)) {
          final id = rest.substring(0, rest.length - 8);
          if (id.isNotEmpty) accounts.add(id);
          continue;
        }
      }

      if (rest.length >= 11) {
        final separator = rest[rest.length - 11];
        final day = rest.substring(rest.length - 10);
        if (separator == '_' && _isDayKey(day)) {
          final id = rest.substring(0, rest.length - 11);
          if (id.isNotEmpty) accounts.add(id);
        }
      }
    }

    return accounts;
  }
}

class _HistoryWrite {
  _HistoryWrite(this.action);

  final Future<void> Function() action;
  final Completer<void> done = Completer<void>();
}
