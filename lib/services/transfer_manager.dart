// lib/services/transfer_manager.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/transfer.dart';
// Second, prefixed import of the same library so the static wrappers at
// the bottom can reach the top-level formatters without resolving to
// themselves (an unprefixed formatBytes() inside the class would call
// TransferManager.formatBytes and recurse forever).
import '../models/transfer.dart' as fmt;
import 'api_service.dart';
import 'cloud/cloud_save_records.dart';
import 'download_location_service.dart';

/// Re-exported so every existing
/// `import '../services/transfer_manager.dart'` keeps resolving
/// TransferTask / TransferStatus / TransferDirection after they moved to
/// models/transfer.dart. transfers_screen.dart needs no edit.
export '../models/transfer.dart';

/// Engine that owns every in-flight upload and download.
///
/// UI listens via [tasks] and issues work through [enqueueUpload] /
/// [enqueueDownload]. It is a singleton so any screen can observe the
/// same queue without passing a reference down the widget tree.
///
/// Changes in this revision:
/// - D18: at most [maxConcurrent] transfers run at once; the rest wait
///   in a real queue instead of all starting immediately.
/// - D17: [_emit] hands listeners a genuinely new list.
/// - D16: upload cancellation is passed through to ApiService, so
///   cancelling actually stops the bytes.
/// - D52: download total is taken from Content-Length at the start, so
///   progress is live rather than 0 until the end.
class TransferManager {
  TransferManager._();

  static final TransferManager instance = TransferManager._();

  /// D18. Two at a time: enough to overlap a slow start, few enough
  /// that a phone on a weak link does not starve every transfer at once.
  static const int maxConcurrent = 2;

  /// Bumped on every mutation so listeners rebuild.
  final ValueNotifier<List<TransferTask>> tasks =
      ValueNotifier<List<TransferTask>>(<TransferTask>[]);

  int _counter = 0;

  /// Jobs accepted but not yet started.
  final List<_PendingJob> _pending = <_PendingJob>[];

  /// Jobs currently running.
  int _running = 0;

  String _nextId() {
    _counter += 1;
    return 't$_counter-${DateTime.now().microsecondsSinceEpoch}';
  }

  // ------------------------------------------------------------
  // NOTIFICATION
  // ------------------------------------------------------------

  /// Coalescing window for progress-driven repaints.
  ///
  /// Progress callbacks fire per network chunk, which on a LAN transfer
  /// can be hundreds of times a second. Every one of those used to
  /// rebuild the whole transfers list. Lifecycle changes bypass this
  /// with force: true so they are never delayed.
  static const Duration _emitInterval = Duration(milliseconds: 120);

  DateTime _lastEmit = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _pendingEmit;

  void _publish() {
    _lastEmit = DateTime.now();
    // D17: List.unmodifiable(alreadyUnmodifiableList) can return the
    // SAME instance, and ValueNotifier compares by identity, so the
    // notification was silently dropped. List.from always allocates.
    tasks.value = List<TransferTask>.from(tasks.value);
  }

  void _emit({bool force = false}) {
    if (force) {
      _pendingEmit?.cancel();
      _pendingEmit = null;
      _publish();
      return;
    }

    final since = DateTime.now().difference(_lastEmit);
    if (since >= _emitInterval) {
      _pendingEmit?.cancel();
      _pendingEmit = null;
      _publish();
      return;
    }

    // Already a repaint scheduled; let it carry this update too.
    if (_pendingEmit != null) return;

    _pendingEmit = Timer(_emitInterval - since, () {
      _pendingEmit = null;
      _publish();
    });
  }

  TransferTask? taskById(String id) {
    for (final t in tasks.value) {
      if (t.id == id) return t;
    }
    return null;
  }

  /// Remove a finished task from the list.
  void clearTask(String id) {
    final list = List<TransferTask>.from(tasks.value)
      ..removeWhere((t) => t.id == id && t.isFinished);
    tasks.value = list;
  }

  /// Remove every finished task.
  void clearFinished() {
    final list = List<TransferTask>.from(tasks.value)
      ..removeWhere((t) => t.isFinished);
    tasks.value = list;
  }

  /// Request cancellation of an in-flight or queued task.
  ///
  /// A queued task settles immediately -- it has no bytes in flight, so
  /// there is nothing to wait for. A running task is flagged; the
  /// in-flight operation observes the flag and aborts.
  void cancel(String id) {
    final t = taskById(id);
    if (t == null || !t.isActive) return;

    t.cancelRequested = true;

    if (t.status == TransferStatus.queued) {
      _pending.removeWhere((j) => j.task.id == id);
      t.status = TransferStatus.cancelled;
      t.finishedAt = DateTime.now();
    }

    _emit(force: true);
  }

  // ------------------------------------------------------------
  // SCHEDULING (D18)
  // ------------------------------------------------------------

  void _schedule(TransferTask task, Future<void> Function() run) {
    _pending.add(_PendingJob(task, run));
    _pump();
  }

  void _pump() {
    while (_running < maxConcurrent && _pending.isNotEmpty) {
      final job = _pending.removeAt(0);

      // Cancelled while it sat in the queue.
      if (job.task.cancelRequested) {
        if (!job.task.isFinished) {
          job.task.status = TransferStatus.cancelled;
          job.task.finishedAt = DateTime.now();
        }
        _emit(force: true);
        continue;
      }

      _running += 1;
      unawaited(_runJob(job));
    }
  }

  Future<void> _runJob(_PendingJob job) async {
    try {
      await job.run();
    } catch (e) {
      // A throw here used to escape as an unhandled async error and
      // leave the task stuck on 'running' forever.
      if (kDebugMode) {
        print('TransferManager: job failed -> $e');
      }
      final t = job.task;
      if (!t.isFinished) {
        t.status = TransferStatus.failed;
        t.error = 'Transfer failed unexpectedly.';
        t.finishedAt = DateTime.now();
      }
    } finally {
      _running -= 1;
      _emit(force: true);
      _pump();
    }
  }

  // ------------------------------------------------------------
  // UPLOAD
  // ------------------------------------------------------------

  /// Queue an upload. Returns the task id.
  String enqueueUpload({
    required File file,
    String? destinationDirectory,
  }) {
    final id = _nextId();

    final task = TransferTask(
      id: id,
      direction: TransferDirection.upload,
      fileName: file.path.split(Platform.pathSeparator).last,
      status: TransferStatus.queued,
    );

    try {
      task.totalBytes = file.lengthSync();
    } catch (_) {
      task.totalBytes = -1;
    }

    _add(task);
    _schedule(task, () => _runUpload(task, file, destinationDirectory));

    return id;
  }

  Future<void> _runUpload(
    TransferTask task,
    File file,
    String? destinationDirectory,
  ) async {
    task.status = TransferStatus.running;
    // Reset the clock: time spent queued must not be counted as
    // transfer time, or the first rate sample is meaningless.
    task.startedAt = DateTime.now();
    _emit(force: true);

    // uploadFileTyped rather than uploadFile: it returns the server's
    // actual reason, so a 403 (outside an allowed folder), a 409
    // (already exists) and an unreachable laptop no longer all read as
    // the same 'Upload failed.'
    final result = await ApiService.uploadFileTyped(
      file: file,
      destinationDirectory: destinationDirectory,
      onProgress: (p) {
        if (task.cancelRequested) return;
        task.progress = p;
        if (task.totalBytes > 0) {
          task.bytesTransferred = (task.totalBytes * p).round();
        }
        task.recordSample();
        _emit();
      },
      // D16. This is the whole fix: without it, cancelRequested was
      // only ever read inside onProgress, so the request ran to
      // completion while the UI claimed it had stopped.
      isCancelled: () => task.cancelRequested,
    );

    if (task.cancelRequested) {
      task.status = TransferStatus.cancelled;
    } else if (result.success) {
      task.status = TransferStatus.completed;
      task.notice = result.notice; // S6: e.g. daily limit now reached.
      task.progress = 1.0;
      task.bytesTransferred = task.totalBytes > 0 ? task.totalBytes : 0;
    } else {
      task.status = TransferStatus.failed;
      task.error = result.message;
      task.errorStatusCode = result.statusCode;
    }

    task.finishedAt = DateTime.now();
    _emit(force: true);
  }

  // ------------------------------------------------------------
  // DOWNLOAD
  // ------------------------------------------------------------

  /// Queue a streaming download. Returns the task id.
  ///
  /// The bytes always land in [savePath] first, because that is the
  /// only path the app can write without asking Android for a
  /// permission. When the user has chosen a download folder in
  /// Settings, the finished file is copied there and the temporary
  /// copy is deleted afterwards.
  ///
  /// [moveToDownloadFolder] is false when the download must stay where
  /// it is. [keepTempCopy] keeps the local file after it has been copied
  /// into the chosen folder - the Share / Save as hand-off needs it.
  String enqueueDownload({
    required String filePath,
    required String fileName,
    required String savePath,
    bool moveToDownloadFolder = true,
    bool keepTempCopy = false,
  }) {
    final id = _nextId();

    final task = TransferTask(
      id: id,
      direction: TransferDirection.download,
      fileName: fileName,
      status: TransferStatus.queued,
    );

    _add(task);
    _schedule(
      task,
      () => _runDownload(
        task,
        filePath,
        savePath,
        moveToDownloadFolder: moveToDownloadFolder,
        keepTempCopy: keepTempCopy,
      ),
    );

    return id;
  }

  Future<void> _runDownload(
    TransferTask task,
    String filePath,
    String savePath, {
    bool moveToDownloadFolder = true,
    bool keepTempCopy = false,
  }) async {
    task.status = TransferStatus.running;
    task.startedAt = DateTime.now();
    _emit(force: true);

    final file = await ApiService.downloadFileStreamed(
      filePath: filePath,
      savePath: savePath,
      onFailure: (failure) {
        task.error = failure.message;
        task.errorStatusCode = failure.statusCode;
        task.errorCode = failure.code;
      },
      // D52. The size was previously unknown for the entire download,
      // so the `totalBytes > 0` guard below never passed and
      // bytesTransferred read 0 all the way through, then jumped to the
      // full size at the end. Content-Length is available before the
      // first chunk; take it.
      onTotalBytes: (total) {
        if (total > 0) {
          task.totalBytes = total;
          _emit(force: true);
        }
      },
      onProgress: (p) {
        task.progress = p;
        if (task.totalBytes > 0) {
          task.bytesTransferred = (task.totalBytes * p).round();
        }
        task.recordSample();
        _emit();
      },
      isCancelled: () => task.cancelRequested,
    );

    if (task.cancelRequested) {
      task.status = TransferStatus.cancelled;
    } else if (file != null) {
      task.status = TransferStatus.completed;
      task.progress = 1.0;
      try {
        task.totalBytes = file.lengthSync();
        task.bytesTransferred = task.totalBytes;
      } catch (_) {
        // size unknown; leave counters as-is
      }
      if (moveToDownloadFolder) {
        await _moveToDownloadFolder(task, file, keepTempCopy: keepTempCopy);
      }
    } else {
      task.status = TransferStatus.failed;
      task.error ??= 'Download failed.';
    }

    task.finishedAt = DateTime.now();
    _emit(force: true);
  }

  /// Copies the finished download into the folder the user chose in
  /// Settings and removes the temporary copy.
  ///
  /// When no folder has been chosen, or the copy fails, the temporary
  /// file stays where it is and the transfer note says so: the user
  /// must not lose a download because a folder write went wrong.
  Future<void> _moveToDownloadFolder(
    TransferTask task,
    File file, {
    required bool keepTempCopy,
  }) async {
    final location = await DownloadLocationService.current();
    if (location == null) return;

    final savedName = await DownloadLocationService.saveDownload(
      path: file.path,
      fileName: task.fileName,
    );

    if (savedName == null) {
      task.notice =
          'Could not save to ${location.name}. The file is still in the app folder.';
      return;
    }

    task.notice = 'Saved to ${location.name}';

    if (keepTempCopy) return;
    try {
      await file.delete();
    } catch (_) {
      // The copy is safe in the chosen folder; a leftover temporary
      // file is not worth failing the transfer over.
    }
  }

  // ------------------------------------------------------------
  // CLOUD SAVE (F10 Phase 1b)
  //
  // The laptop sends the file to the cloud. This only starts the job,
  // follows it and cancels it. It does NOT use the phone queue
  // (maxConcurrent): no bytes pass through the phone, and the laptop
  // keeps its own queue, so a long cloud save must not hold up phone
  // downloads.
  // ------------------------------------------------------------

  static const Duration _cloudPoll = Duration(seconds: 2);
  static const Duration _cloudPollMax = Duration(seconds: 15);

  /// How long the laptop may be unreachable before the phone stops
  /// following the job. The laptop itself carries on regardless.
  static const Duration _cloudLostAfter = Duration(minutes: 15);

  /// Start a laptop-to-cloud save. Returns the task id.
  ///
  /// [createSession] asks the cloud for an upload address. It runs here,
  /// at the start of the task, so the address is fresh when the laptop
  /// receives it. It must throw [CloudSaveException] for failures the
  /// user should read.
  String enqueueCloudSave({
    required String filePath,
    required String fileName,
    required int totalBytes,
    required String provider,
    required String destinationLabel,
    required Future<String> Function() createSession,
  }) {
    final id = _nextId();
    // Starts as running, not queued: cancel() settles a queued task
    // locally, which would leave the laptop job going.
    final task = TransferTask(
      id: id,
      direction: TransferDirection.download,
      fileName: fileName,
      status: TransferStatus.running,
      cloudProvider: provider,
      destinationLabel: destinationLabel,
    );
    task.totalBytes = totalBytes > 0 ? totalBytes : -1;
    _add(task);
    unawaited(
      _runCloudGuarded(task, filePath, totalBytes, provider, createSession),
    );
    return id;
  }

  Future<void> _runCloudGuarded(
    TransferTask task,
    String filePath,
    int totalBytes,
    String provider,
    Future<String> Function() createSession,
  ) async {
    try {
      await _runCloudSave(task, filePath, totalBytes, provider, createSession);
    } catch (e) {
      if (kDebugMode) {
        print('TransferManager: cloud save failed -> ${e.runtimeType}');
      }
      if (!task.isFinished) {
        _finishCloud(
          task,
          TransferStatus.failed,
          error: 'Cloud save failed unexpectedly.',
        );
      }
    } finally {
      _emit(force: true);
    }
  }

  /// [settled] is false when the phone stopped following but the laptop
  /// has not confirmed the end; the save is then shown again later.
  void _finishCloud(
    TransferTask task,
    TransferStatus status, {
    String? error,
    String? notice,
    bool settled = true,
  }) {
    task.status = status;
    task.error = error;
    task.notice = notice;
    task.finishedAt = DateTime.now();
    final jobId = task.cloudJobId;
    if (settled && jobId != null) {
      unawaited(CloudSaveRecords.markSeen(jobId));
    }
    _emit(force: true);
  }

  Future<void> _runCloudSave(
    TransferTask task,
    String filePath,
    int totalBytes,
    String provider,
    Future<String> Function() createSession,
  ) async {
    task.startedAt = DateTime.now();
    _emit(force: true);

    // 1. Upload address from the cloud.
    String sessionUrl;
    try {
      sessionUrl = await createSession();
    } on CloudSaveException catch (e) {
      _finishCloud(task, TransferStatus.failed, error: e.message);
      return;
    }
    if (task.cancelRequested) {
      _finishCloud(task, TransferStatus.cancelled);
      return;
    }

    // 2. Hand it to the laptop.
    final start = await ApiService.startExport(
      path: filePath,
      provider: provider,
      sessionUrl: sessionUrl,
      totalBytes: totalBytes,
      fileName: task.fileName,
    );
    final jobId = start.jobId;
    if (jobId == null) {
      task.errorStatusCode = start.statusCode;
      task.errorCode = start.code;
      _finishCloud(
        task,
        TransferStatus.failed,
        error: start.message ?? 'The laptop could not start the cloud save.',
      );
      return;
    }

    task.cloudJobId = jobId;
    unawaited(
      CloudSaveRecords.remember(
        jobId,
        provider,
        task.destinationLabel ?? '',
      ),
    );

    // 3. Follow it until the laptop says it is finished.
    await _followCloudJob(task, jobId);
  }

  /// F10 Phase 3. Follows a laptop cloud save until it ends. Used for new
  /// saves and for saves restored after the app was closed.
  Future<void> _followCloudJob(TransferTask task, String jobId) async {
    final where = task.destinationLabel ?? 'the cloud';
    var cancelSent = false;
    var delay = _cloudPoll;
    var lastContact = DateTime.now();

    while (true) {
      if (task.cancelRequested && !cancelSent) {
        cancelSent = true;
        // The answer is not trusted on its own; the next poll confirms.
        await ApiService.cancelExport(jobId);
      }

      await Future<void>.delayed(delay);
      final s = await ApiService.fetchExport(jobId);

      if (s == null) {
        if (DateTime.now().difference(lastContact) > _cloudLostAfter) {
          _finishCloud(
            task,
            TransferStatus.failed,
            error: cancelSent
                ? 'Lost contact with the laptop before it confirmed the '
                    'cancel. Check $where.'
                : 'Lost contact with the laptop. It may still finish the '
                    'save. Check $where later.',
            settled: false,
          );
          return;
        }
        delay = delay * 2;
        if (delay > _cloudPollMax) delay = _cloudPollMax;
        continue;
      }

      lastContact = DateTime.now();
      delay = _cloudPoll;

      if (s.status == 'missing') {
        _finishCloud(
          task,
          TransferStatus.failed,
          error: 'The laptop no longer has a record of this save.',
        );
        return;
      }
      if (s.status == 'signed_out') {
        _finishCloud(
          task,
          TransferStatus.failed,
          error: 'Your laptop session has ended. Sign in again, then '
              'check $where.',
          settled: false,
        );
        return;
      }

      if (s.totalBytes > 0) task.totalBytes = s.totalBytes;
      task.bytesTransferred = s.sentBytes;
      if (task.totalBytes > 0) {
        final p = s.sentBytes / task.totalBytes;
        task.progress = p < 0 ? 0.0 : (p > 1 ? 1.0 : p);
      }
      task.recordSample();
      _emit();

      switch (s.status) {
        case 'done':
          task.progress = 1.0;
          if (task.totalBytes > 0) task.bytesTransferred = task.totalBytes;
          _finishCloud(
            task,
            TransferStatus.completed,
            notice: 'Saved to $where',
          );
          return;
        case 'failed':
          _finishCloud(
            task,
            TransferStatus.failed,
            error: s.message ?? 'The cloud save failed.',
          );
          return;
        case 'cancelled':
          _finishCloud(task, TransferStatus.cancelled);
          return;
      }
      // 'queued' or 'running': keep following.
    }
  }

  // ------------------------------------------------------------
  // F10 PHASE 3: RESTORED CLOUD SAVES
  // ------------------------------------------------------------

  Future<void>? _restoring;
  DateTime? _lastRestore;
  static const Duration _restoreGap = Duration(seconds: 10);

  /// Shows cloud saves the laptop is still working on, and saves this
  /// phone started that finished while the app was closed (each shown
  /// once). Runs one at a time and, unless [force], at most every 10 s.
  Future<void> restoreCloudSaves({bool force = false}) {
    final running = _restoring;
    if (running != null) return running;

    final last = _lastRestore;
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < _restoreGap) {
      return Future<void>.value();
    }

    final work = _restoreCloudSaves().whenComplete(() {
      _restoring = null;
      _lastRestore = DateTime.now();
    });
    _restoring = work;
    return work;
  }

  Future<void> _restoreCloudSaves() async {
    try {
      final jobs = await ApiService.listExports();
      if (jobs == null) return;
      final records = await CloudSaveRecords.load();

      final known = <String>{};
      for (final t in tasks.value) {
        final id = t.cloudJobId;
        if (id != null) known.add(id);
      }

      // The laptop lists newest first; add oldest first.
      for (final job in jobs.reversed) {
        final jobId = job.jobId;
        final provider = job.provider;
        if (jobId == null || provider == null) continue;
        if (known.contains(jobId)) continue;

        final record = records[jobId];
        final active = job.status == 'queued' || job.status == 'running';
        if (!active && (record == null || record.seenFinished)) continue;

        final label = (record != null && record.label.isNotEmpty)
            ? record.label
            : _cloudName(provider);

        final task = TransferTask(
          id: _nextId(),
          direction: TransferDirection.download,
          fileName: job.fileName ?? 'File',
          status: TransferStatus.running,
          cloudProvider: provider,
          destinationLabel: label,
          notifyCompletion: false,
        );
        task.cloudJobId = jobId;
        if (job.totalBytes > 0) task.totalBytes = job.totalBytes;
        task.bytesTransferred = job.sentBytes;
        if (task.totalBytes > 0) {
          final p = job.sentBytes / task.totalBytes;
          task.progress = p < 0 ? 0.0 : (p > 1 ? 1.0 : p);
        }
        _add(task);
        known.add(jobId);

        if (active) {
          unawaited(_followRestored(task, jobId));
        } else {
          _finishRestored(task, job);
        }
      }
    } catch (e) {
      if (kDebugMode) {
        print('TransferManager: restore failed -> ${e.runtimeType}');
      }
    } finally {
      _emit(force: true);
    }
  }

  Future<void> _followRestored(TransferTask task, String jobId) async {
    try {
      await _followCloudJob(task, jobId);
    } catch (e) {
      if (kDebugMode) {
        print('TransferManager: restored save failed -> ${e.runtimeType}');
      }
      if (!task.isFinished) {
        _finishCloud(
          task,
          TransferStatus.failed,
          error: 'Lost track of this cloud save. Check '
              '${task.destinationLabel ?? 'the cloud'} later.',
          settled: false,
        );
      }
    } finally {
      _emit(force: true);
    }
  }

  void _finishRestored(TransferTask task, ExportJobStatus job) {
    final where = task.destinationLabel ?? 'the cloud';
    switch (job.status) {
      case 'done':
        task.progress = 1.0;
        if (task.totalBytes > 0) task.bytesTransferred = task.totalBytes;
        _finishCloud(
          task,
          TransferStatus.completed,
          notice: 'Saved to $where',
        );
        return;
      case 'cancelled':
        _finishCloud(task, TransferStatus.cancelled);
        return;
      default:
        _finishCloud(
          task,
          TransferStatus.failed,
          error: job.message ?? 'The cloud save failed.',
        );
    }
  }

  static String _cloudName(String provider) {
    if (provider == 'google_drive') return 'Google Drive';
    if (provider == 'onedrive') return 'OneDrive';
    return 'the cloud';
  }

  /// Cloud saves to [provider] that have not finished.
  List<TransferTask> activeCloudSaves(String provider) => tasks.value
      .where((t) => t.cloudProvider == provider && t.isActive)
      .toList();

  /// Cancels every unfinished save to [provider] and waits up to
  /// [timeout] for the laptop to confirm. Returns how many did not
  /// confirm in time.
  Future<int> cancelCloudSaves(
    String provider, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final targets = activeCloudSaves(provider);
    for (final t in targets) {
      cancel(t.id);
    }

    final until = DateTime.now().add(timeout);
    while (targets.any((t) => t.isActive) &&
        DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    return targets.where((t) => t.isActive).length;
  }

  void _add(TransferTask task) {
    final list = List<TransferTask>.from(tasks.value)..add(task);
    tasks.value = list;
  }

  // ------------------------------------------------------------
  // FORMATTING HELPERS
  //
  // Kept as statics so existing call sites (transfers_screen.dart)
  // compile unchanged. The implementations now live in
  // models/transfer.dart.
  // ------------------------------------------------------------

  static String formatBytes(int bytes) => fmt.formatBytes(bytes);

  /// Rate label, or null when nothing measurable yet.
  static String? formatRate(double? bytesPerSecond) =>
      fmt.formatRate(bytesPerSecond);

  /// Remaining-time label, or null when unknown.
  static String? formatEta(Duration? remaining) => fmt.formatEta(remaining);
}

class _PendingJob {
  _PendingJob(this.task, this.run);

  final TransferTask task;
  final Future<void> Function() run;
}
