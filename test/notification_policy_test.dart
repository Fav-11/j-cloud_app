import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/models/notification_policy.dart';
import 'package:my_cloud_app/models/transfer.dart';

CompletionObservation observation(String id, TransferStatus status,
    {int epoch = 0, bool eligible = true}) => CompletionObservation(
      id: id, status: status, epoch: epoch, eligible: eligible,
    );

void main() {
  test('queued then completed is one event, including a fast transfer', () {
    final tracker = CompletionTracker();
    expect(tracker.observe([observation('a', TransferStatus.queued)], 0), isEmpty);
    expect(tracker.observe([observation('a', TransferStatus.completed)], 0), ['a']);
    expect(tracker.observe([observation('a', TransferStatus.completed)], 0), isEmpty);
  });
  test('running progress is not completion', () {
    final tracker = CompletionTracker();
    tracker.observe([observation('a', TransferStatus.running)], 0);
    expect(tracker.observe([observation('a', TransferStatus.running)], 0), isEmpty);
    expect(tracker.observe([observation('a', TransferStatus.completed)], 0), ['a']);
  });
  test('existing completed history is not a new alert', () {
    final tracker = CompletionTracker();
    expect(tracker.observe([observation('a', TransferStatus.completed)], 0), isEmpty);
  });
  for (final status in [TransferStatus.failed, TransferStatus.cancelled]) {
    test('$status is never success', () {
      final tracker = CompletionTracker();
      tracker.observe([observation('a', TransferStatus.running)], 0);
      expect(tracker.observe([observation('a', status)], 0), isEmpty);
    });
  }
  test('restored tasks are ineligible even after running', () {
    final tracker = CompletionTracker();
    tracker.observe([observation('a', TransferStatus.running, eligible: false)], 0);
    expect(tracker.observe([
      observation('a', TransferStatus.completed, eligible: false),
    ], 0), isEmpty);
  });
  test('logout prevents old task completion after another login', () {
    final tracker = CompletionTracker();
    tracker.observe([observation('a', TransferStatus.running)], 0);
    expect(tracker.observe([observation('a', TransferStatus.completed)], 1), isEmpty);
    tracker.observe([observation('b', TransferStatus.running, epoch: 1)], 1);
    expect(tracker.observe([
      observation('b', TransferStatus.completed, epoch: 1),
    ], 1), ['b']);
  });
  test('clearing and redisplaying completed entries does not replay success', () {
    final tracker = CompletionTracker();
    tracker.observe([observation('a', TransferStatus.running)], 0);
    expect(tracker.observe([observation('a', TransferStatus.completed)], 0), ['a']);
    tracker.observe([], 0);
    expect(tracker.observe([observation('a', TransferStatus.completed)], 0), isEmpty);
  });
  test('concurrent jobs are independent', () {
    final tracker = CompletionTracker();
    tracker.observe([
      observation('a', TransferStatus.running),
      observation('b', TransferStatus.queued),
    ], 0);
    expect(tracker.observe([
      observation('a', TransferStatus.completed),
      observation('b', TransferStatus.running),
    ], 0), ['a']);
    expect(tracker.observe([
      observation('a', TransferStatus.completed),
      observation('b', TransferStatus.completed),
    ], 0), ['b']);
  });
  test('connection startup is silent, subsequent loss/restoration alerts', () {
    final tracker = ConnectionTracker();
    expect(tracker.accept(NotificationConnection.connected), isNull);
    expect(tracker.accept(NotificationConnection.connected), isNull);
    expect(tracker.accept(NotificationConnection.unavailable),
        NotificationConnection.unavailable);
    expect(tracker.accept(NotificationConnection.unavailable), isNull);
    expect(tracker.accept(NotificationConnection.connected),
        NotificationConnection.connected);
  });
  test('initial offline is not a false disconnect', () {
    final tracker = ConnectionTracker();
    expect(tracker.accept(NotificationConnection.unavailable), isNull);
    expect(tracker.accept(NotificationConnection.connected),
        NotificationConnection.connected);
  });
  test('auth/plan/unknown states are not classified as laptop offline', () {
    final tracker = ConnectionTracker();
    tracker.accept(NotificationConnection.connected);
    expect(tracker.accept(NotificationConnection.blocked), isNull);
    expect(tracker.accept(NotificationConnection.connected), isNull);
    expect(tracker.accept(NotificationConnection.unknown), isNull);
    expect(tracker.accept(NotificationConnection.unavailable), isNull);
  });
}
