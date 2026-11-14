// Relay session-lifecycle helper tests (P0 fix set).
//
// The pairing/state machine of RelayService needs sockets, HTTP backends
// and shared preferences, so full-cycle behaviour is exercised by the
// laptop/relay integration suites on the Python side. THIS test file
// covers the pure, device-independent helpers the phone lifecycle added:
//
//   * parseBackendUtc — backend stamps are NAIVE ISO-8601 UTC; Dart
//     would otherwise parse them as device-LOCAL time, skewing the
//     session-TTL and the pairing-ack deadlines on non-UTC phones.
//
// Regression guard: on a UTC+02:00 device, "2026-06-01T12:00:00" must be
// 10:00Z, not 12:00Z. The default test timezone is arbitrary — the
// assertions below hold regardless of the ambient zone because they
// compare instants, not wall clocks.
import 'package:flutter_test/flutter_test.dart';
import 'package:my_cloud_app/services/relay_service.dart';

void main() {
  group('parseBackendUtc', () {
    test('naive stamp is interpreted as UTC, not device local', () {
      final parsed = RelayService.parseBackendUtc('2026-06-01T12:00:00');

      expect(parsed, isNotNull);
      // Zone-less stamps must NOT adopt the ambient local zone offset.
      expect(parsed!.isUtc, isTrue);
      expect(parsed.millisecondsSinceEpoch,
          DateTime.utc(2026, 6, 1, 12, 0, 0).millisecondsSinceEpoch);
    });

    test('naive stamp with fractional seconds keeps precision', () {
      final parsed =
          RelayService.parseBackendUtc('2026-06-01T12:00:00.250000');

      expect(parsed!.millisecondsSinceEpoch,
          DateTime.utc(2026, 6, 1, 12, 0, 0, 250).millisecondsSinceEpoch);
    });

    test('explicit Z suffix stays UTC', () {
      final parsed = RelayService.parseBackendUtc('2026-06-01T12:00:00Z');

      expect(parsed!.isUtc, isTrue);
      expect(parsed.millisecondsSinceEpoch,
          DateTime.utc(2026, 6, 1, 12).millisecondsSinceEpoch);
    });

    test('explicit numeric offset is honored', () {
      final parsed = RelayService.parseBackendUtc('2026-06-01T12:00:00+02:00');

      expect(parsed!.millisecondsSinceEpoch,
          DateTime.utc(2026, 6, 1, 10).millisecondsSinceEpoch);
    });

    test('negative numeric offset is honored', () {
      final parsed =
          RelayService.parseBackendUtc('2026-06-01T10:00:00-05:00');

      expect(parsed!.millisecondsSinceEpoch,
          DateTime.utc(2026, 6, 1, 15).millisecondsSinceEpoch);
    });

    test('datetime objects formatted by the backend round-trip', () {
      // datetime.isoformat() of a naive UTC timestamp — exactly what
      // create/pending/status endpoints emit.
      final iso = DateTime.utc(2026, 3, 8, 14, 30, 5).toIso8601String();

      final parsed = RelayService.parseBackendUtc(iso);

      expect(parsed!.millisecondsSinceEpoch,
          DateTime.utc(2026, 3, 8, 14, 30, 5).millisecondsSinceEpoch);
    });

    test('empty, null and garbage inputs are null (no throw)', () {
      expect(RelayService.parseBackendUtc(null), isNull);
      expect(RelayService.parseBackendUtc(''), isNull);
      expect(RelayService.parseBackendUtc('   '), isNull);
      expect(RelayService.parseBackendUtc('not-a-date'), isNull);
    });

    test('TTL arithmetic stays sane across the local-offset boundary', () {
      // A session created "now" with the backend's naive format must
      // still yield ~600 s of TTL on ANY device (regression: parsing it
      // as local time made the TTL jump by the local offset).
      final backendStamp =
          DateTime.now().toUtc().subtract(const Duration(seconds: 1));
      // Strip the zone suffix — the backend's isoformat() is naive.
      final naive = backendStamp.toString().replaceFirst('Z', '');

      final createdAt = RelayService.parseBackendUtc(naive)!;

      final expiresAt =
          createdAt.add(const Duration(seconds: 600));

      final remaining = expiresAt.difference(DateTime.now().toUtc());

      expect(remaining.inSeconds, inInclusiveRange(560, 599));
    });
  });

  // P0 #2 — session reuse. A refused pairing must NOT create a new
  // session: the two "timing" reasons keep the session and re-auth,
  // every authorization refusal is terminal. This is the difference
  // between one long-lived session and the observed churn
  // (~3 sessions per 80 s under bad connectivity).
  group('pairing rejection policy (session reuse)', () {
    test('pairing_timeout keeps the session and re-auths', () {
      expect(RelayService.isReusableRejectReason('pairing_timeout'), isTrue);
    });

    test('pairing_failed keeps the session and re-auths', () {
      expect(RelayService.isReusableRejectReason('pairing_failed'), isTrue);
    });

    test('authorization refusals are never retried', () {
      // Blindly re-authing any of these would hammer the backend with a
      // session that can never pair.
      for (final reason in <String>[
        'auth_failed',
        'unauthorized',
        'session_limit',
        'device_revoked',
        'premium_required',
        'account_locked',
        'expired',
        'revoked',
      ]) {
        expect(
          RelayService.isReusableRejectReason(reason),
          isFalse,
          reason: '"$reason" must be terminal, not reusable',
        );
      }
    });

    test('missing or unknown reject reason is conservatively terminal', () {
      expect(RelayService.isReusableRejectReason(null), isFalse);
      expect(RelayService.isReusableRejectReason(''), isFalse);
      expect(RelayService.isReusableRejectReason('unknown'), isFalse);
    });
  });

  // P0 #2/#3 — the retry envelope. One first attempt plus at most three
  // re-auths, inside the original 600 s session TTL, with the ack
  // budget the plan specifies (45-60 s) and a clamped retry delay.
  group('pairing retry envelope', () {
    test('at most three re-auths on the same session', () {
      // 4 total attempts == 1 first + 3 re-auths.
      expect(RelayService.maxPairingAttempts, 4);
    });

    test('ack budget sits in the 45-60 s window', () {
      final budget = RelayService.pairingAckBudget;

      expect(budget.inSeconds, greaterThanOrEqualTo(45));
      expect(budget.inSeconds, lessThanOrEqualTo(60));
    });

    test('retry_after_seconds cannot stall the pairing loop', () {
      // Server-supplied delays are clamped, and the clamp must itself
      // be small enough to leave room for a retry inside the TTL.
      expect(RelayService.maxRetryAfterSeconds, greaterThan(0));
      expect(RelayService.maxRetryAfterSeconds, lessThanOrEqualTo(60));
    });
  });
}
