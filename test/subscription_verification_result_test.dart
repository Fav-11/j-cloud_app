import 'package:flutter_test/flutter_test.dart';

import 'package:my_cloud_app/services/online_service.dart';

void main() {
  group('PaymentVerifyResult verification states', () {
    test('a confirmed but unverified payment is preserved, not failed', () {
      final result = PaymentVerifyResult.requiresEmailVerification(
        message: 'Verify your email address to apply this payment.',
      );

      // The payment exists; the backend is holding the entitlement.
      expect(result.verified, isFalse);
      expect(result.authenticated, isTrue);
      expect(result.emailVerificationRequired, isTrue);
      expect(result.appliedNow, isFalse);
      expect(result.message, contains('Verify your email'));
    });

    test('a reconciled payment reports that it applied the entitlement', () {
      final result = PaymentVerifyResult.reconciled(
        plan: 'Premium',
        subscriptionStatus: 'active',
        applied: true,
      );

      expect(result.verified, isTrue);
      expect(result.authenticated, isTrue);
      expect(result.appliedNow, isTrue);
      expect(result.emailVerificationRequired, isFalse);
      expect(result.message, contains('active'));
    });

    test('an already-applied reference is idempotent, not a second term', () {
      final result = PaymentVerifyResult.reconciled(
        plan: 'Basic',
        subscriptionStatus: 'active',
        applied: false,
      );

      expect(result.verified, isTrue);
      expect(result.appliedNow, isFalse);
      expect(result.message, contains('already applied'));
    });

    test('an ordinary successful verify does not claim verification was needed',
        () {
      final result = PaymentVerifyResult.success(
        plan: 'Basic',
        subscriptionStatus: 'active',
      );

      expect(result.verified, isTrue);
      expect(result.emailVerificationRequired, isFalse);
      expect(result.appliedNow, isFalse);
    });
  });
}
