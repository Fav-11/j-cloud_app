// premium_plan_gate_test.dart
//
// Contract for the backend's `can_buy_premium` hint (Rule B: Premium is
// an upgrade, so a free account must buy Basic first). The decision is
// the backend's; the client only mirrors it so it does not offer a
// purchase that would be refused.
import 'package:flutter_test/flutter_test.dart';

import 'package:my_cloud_app/services/api_service.dart';

void main() {
  group('ApiService.parseCanBuyPremium', () {
    test('an absent field keeps the upgrade visible (older backend)', () {
      expect(ApiService.parseCanBuyPremium(null), isTrue);
    });

    test('an explicit false hides the upgrade', () {
      expect(ApiService.parseCanBuyPremium(false), isFalse);
    });

    test('an explicit true keeps the upgrade visible', () {
      expect(ApiService.parseCanBuyPremium(true), isTrue);
    });

    test('the value before any status read is fail-open', () {
      // A stale true can only cost a refused tap, because the payment
      // endpoint re-checks the rule from the database.
      expect(ApiService.subscriptionCanBuyPremium, isTrue);
    });
  });
}
