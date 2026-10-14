// lib/models/transfer.dart
//
// SINGLE SOURCE OF TRUTH for transfer types.
//
// What used to be here: a display-only `Transfer` class and a
// `TransferState` enum, both left over from the UI-design phase. Every
// field was a pre-rendered string ('4.2 MB/s', '1m 12s left') or a
// Flutter IconData stored in a model. It had no id, no byte counts, no
// cancel flag and no error, so it could not represent a real transfer --
// only hand-built mock data. It has been deleted.
//
// What is here now: the real types, moved out of transfer_manager.dart
// where they did not belong. transfer_manager.dart re-exports this file,
// so every existing `import '../services/transfer_manager.dart'` keeps
// compiling unchanged.

/// Direction of a transfer.
enum TransferDirection { upload, download }

/// Lifecycle of a transfer.
///
/// Note `queued` and `cancelled`, which the old mock `TransferState` had
/// no equivalent for, and the absence of `paused`, which the engine has
/// never supported. The two vocabularies were never reconcilable; this
/// one describes what the code actually does.
enum TransferStatus { queued, running, completed, failed, cancelled }

/// A single upload or download tracked by the TransferManager.
class TransferTask {
  TransferTask({
    required this.id,
    required this.direction,
    required this.fileName,
    required this.status,
    this.cloudProvider,
    this.destinationLabel,
    this.notifyCompletion = true,
  });

  final String id;
  final TransferDirection direction;
  final String fileName;

  /// Item 3A: history restored from the laptop is not a new local event.
  /// Server-origin background/restored alerts belong to the next push batch.
  final bool notifyCompletion;

  /// F10. Set only for a cloud save: 'onedrive' (later 'google_drive').
  /// The laptop sends the bytes to the cloud; the phone only follows the
  /// job. [direction] stays [TransferDirection.download] for these, so
  /// any screen not yet taught about cloud saves still shows a sensible
  /// icon instead of breaking.
  final String? cloudProvider;

  /// F10. Where a cloud save is going, e.g. "OneDrive › My files".
  final String? destinationLabel;

  /// F10 Phase 3. The laptop's id for this cloud save, once the laptop
  /// has accepted it. Lets restored saves be matched so none is shown
  /// twice.
  String? cloudJobId;

  /// F10. True for a laptop-to-cloud save.
  bool get isCloudSave => cloudProvider != null;

  TransferStatus status;

  /// 0.0 .. 1.0, or null when the total size is not yet known.
  double? progress;

  /// Bytes transferred so far.
  int bytesTransferred = 0;

  /// Total bytes, or -1 when unknown.
  int totalBytes = -1;

  /// User-facing error message on failure.
  String? error;

  /// F4: refusal metadata. Null for failures without an HTTP reply.
  int? errorStatusCode;
  String? errorCode;

  /// User-facing note on a COMPLETED transfer, e.g. "You've now
  /// reached today's upload limit." Null when there is nothing to
  /// add beyond the normal success display.
  String? notice;

  /// Set when the task starts running, not when it is queued, so rate
  /// and ETA are not diluted by time spent waiting behind other work.
  DateTime startedAt = DateTime.now();

  DateTime? finishedAt;

  /// Set by the manager; consulted by the in-flight operation.
  bool cancelRequested = false;

  bool get isActive =>
      status == TransferStatus.queued || status == TransferStatus.running;

  bool get isFinished => !isActive;

  // ------------------------------------------------------------
  // DERIVED RATE AND ETA
  //
  // The old mock model accepted speedLabel and etaLabel as finished
  // strings, which meant whoever built the model had to compute them --
  // and nothing ever did. These are derived from bytes and wall-clock
  // time instead, so they cannot be out of step with the transfer.
  //
  // Both return null rather than a guess when there is not enough
  // information yet. Callers must render that honestly.
  // ------------------------------------------------------------

  DateTime? _sampleAt;
  int _sampleBytes = 0;
  double? _bytesPerSecond;

  /// Minimum window between rate samples. Shorter windows on a fast
  /// local network produce wildly swinging numbers.
  static const Duration _minSampleWindow = Duration(milliseconds: 600);

  /// Smoothing factor for the exponential moving average.
  static const double _smoothing = 0.3;

  /// Smoothed transfer rate in bytes per second, or null until it can
  /// actually be measured.
  double? get bytesPerSecond => _bytesPerSecond;

  /// Call after every update to [bytesTransferred]. Cheap, and ignores
  /// samples taken too close together.
  void recordSample() {
    final now = DateTime.now();
    final lastAt = _sampleAt;

    if (lastAt == null) {
      _sampleAt = now;
      _sampleBytes = bytesTransferred;
      return;
    }

    final elapsedMs = now.difference(lastAt).inMilliseconds;
    if (elapsedMs < _minSampleWindow.inMilliseconds) return;

    final delta = bytesTransferred - _sampleBytes;

    // A negative delta means the counter was reset (a retry). Rebase
    // rather than reporting a negative rate.
    if (delta < 0) {
      _sampleAt = now;
      _sampleBytes = bytesTransferred;
      _bytesPerSecond = null;
      return;
    }

    final instant = delta * 1000 / elapsedMs;
    final previous = _bytesPerSecond;

    _bytesPerSecond = previous == null
        ? instant
        : previous * (1 - _smoothing) + instant * _smoothing;

    _sampleAt = now;
    _sampleBytes = bytesTransferred;
  }

  /// Time remaining, or null when it cannot be computed (no measured
  /// rate yet, or an unknown total).
  Duration? get eta {
    final rate = _bytesPerSecond;
    if (rate == null || rate <= 0) return null;
    if (totalBytes <= 0) return null;

    final remaining = totalBytes - bytesTransferred;
    if (remaining <= 0) return Duration.zero;

    final seconds = remaining / rate;

    // Anything beyond a day is not a useful estimate; say nothing.
    if (seconds > 86400) return null;

    return Duration(seconds: seconds.round());
  }
}

// ------------------------------------------------------------
// FORMATTING
//
// Top-level so any transfers UI can use them without reaching through
// the manager. TransferManager.formatBytes still exists and delegates
// here, so existing call sites are untouched.
// ------------------------------------------------------------

/// Human-readable byte count. Returns an em dash for a negative value,
/// which is how an unknown total is represented.
String formatBytes(int bytes) {
  if (bytes < 0) return '\u2014';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}

/// Transfer rate, or null when there is nothing measured to show.
String? formatRate(double? bytesPerSecond) {
  if (bytesPerSecond == null || bytesPerSecond <= 0) return null;
  return '${formatBytes(bytesPerSecond.round())}/s';
}

/// Coarse remaining-time label, or null when unknown.
String? formatEta(Duration? remaining) {
  if (remaining == null) return null;

  final seconds = remaining.inSeconds;
  if (seconds <= 0) return 'Almost done';
  if (seconds < 60) return '${seconds}s left';

  final minutes = remaining.inMinutes;
  if (minutes < 60) {
    final restSeconds = seconds % 60;
    return restSeconds == 0
        ? '${minutes}m left'
        : '${minutes}m ${restSeconds}s left';
  }

  final hours = remaining.inHours;
  final restMinutes = minutes % 60;
  return restMinutes == 0 ? '${hours}h left' : '${hours}h ${restMinutes}m left';
}

// ------------------------------------------------------------
// CLOUD SAVE ERRORS (F10)
// ------------------------------------------------------------

/// A cloud-save failure whose [message] is safe to show the user.
class CloudSaveException implements Exception {
  const CloudSaveException(this.message);

  final String message;

  @override
  String toString() => message;
}
