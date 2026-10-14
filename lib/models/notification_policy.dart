// Pure notification policy: no platform plugins, requests or file contents.
import 'transfer.dart';

class CompletionObservation {
  const CompletionObservation({
    required this.id,
    required this.status,
    required this.epoch,
    this.eligible = true,
  });

  final String id;
  final TransferStatus status;
  final int epoch;
  final bool eligible;
}

/// Copies enum values, never mutable TransferTask references.
class CompletionTracker {
  final Map<String, CompletionObservation> _previous =
      <String, CompletionObservation>{};

  List<String> observe(List<CompletionObservation> observations, int epoch) {
    final completed = <String>[];
    final ids = <String>{};
    for (final current in observations) {
      ids.add(current.id);
      final previous = _previous[current.id];
      if (current.eligible &&
          previous != null &&
          previous.eligible &&
          previous.epoch == epoch &&
          current.epoch == epoch &&
          (previous.status == TransferStatus.queued ||
              previous.status == TransferStatus.running) &&
          current.status == TransferStatus.completed) {
        completed.add(current.id);
      }
      _previous[current.id] = current;
    }
    _previous.removeWhere((id, _) => !ids.contains(id));
    return completed;
  }
}

enum NotificationConnection { connected, unavailable, blocked, unknown }

/// Initial state is a baseline, not an invented connection transition.
/// Auth/plan/unknown failures are never relabelled as laptop offline.
class ConnectionTracker {
  NotificationConnection? _baseline;

  void reset() => _baseline = null;

  NotificationConnection? accept(NotificationConnection state) {
    if (state == NotificationConnection.unknown ||
        state == NotificationConnection.blocked) {
      reset();
      return null;
    }
    final previous = _baseline;
    _baseline = state;
    return previous != null && previous != state ? state : null;
  }
}
