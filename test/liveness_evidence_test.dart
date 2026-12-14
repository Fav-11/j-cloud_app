// test/liveness_evidence_test.dart
//
// P0-2: evidence-based liveness.
//
// The field failure this covers: during a 50 MB transfer the periodic
// verifier's 3 s health probe times out (the link is busy delivering the
// file), the verifier escalates to a full resolution, that resolution's
// probes also time out, and the app declares the laptop OFFLINE while the
// transfer is still moving bytes. The UI then reports "Laptop offline",
// the tabs stop fetching, and the transfer is fighting a reconnect.
//
// The rule under test is deliberately narrow: bytes that arrived from the
// laptop are proof of life on their own, so a probe timeout inside the
// evidence window must NOT become an offline verdict. Outside the window
// nothing changes - a laptop that has sent nothing for 30 s and does not
// answer a probe is still treated as gone.
//
// Two seams only, both @visibleForTesting:
//   * ApiService.setLaptopEvidenceForTesting(...) - seeds the payload
//     timestamp / in-flight transfer count without a socket.
//   * ApiService.setConnectionModeForTesting(...) - lets the banner test
//     start from a connected session, since the mode is seeded 'offline'.
// No production logic is duplicated here.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/widgets/connection_snackbar.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    ApiService.reconnecting.value = false;
    ApiService.setLaptopEvidenceForTesting();
    ApiService.setConnectionModeForTesting('offline');
    ApiService.onlineUnreachable.value = false;
  });

  tearDown(() {
    ApiService.reconnecting.value = false;
    ApiService.setLaptopEvidenceForTesting();
    ApiService.setConnectionModeForTesting('offline');
    ApiService.onlineUnreachable.value = false;
  });

  group('evidence window', () {
    test('a payload a few seconds old counts as fresh evidence', () {
      ApiService.setLaptopEvidenceForTesting(
        lastPayloadAt: DateTime.now().subtract(const Duration(seconds: 5)),
      );

      expect(ApiService.hasFreshLaptopEvidence, isTrue);
      expect(ApiService.shouldHoldOffOfflineVerdict, isTrue);
    });

    test('a payload older than the window stops counting', () {
      ApiService.setLaptopEvidenceForTesting(
        lastPayloadAt: DateTime.now().subtract(const Duration(seconds: 31)),
      );

      expect(ApiService.hasFreshLaptopEvidence, isFalse);
      expect(ApiService.shouldHoldOffOfflineVerdict, isFalse);
    });

    test('no payload ever recorded is never evidence', () {
      expect(ApiService.hasFreshLaptopEvidence, isFalse);
      expect(ApiService.shouldHoldOffOfflineVerdict, isFalse);
    });

    test('noteLaptopPayload refreshes the evidence and clears reconnecting',
        () {
      ApiService.reconnecting.value = true;
      ApiService.setLaptopEvidenceForTesting(
        lastPayloadAt: DateTime.now().subtract(const Duration(seconds: 45)),
      );
      expect(ApiService.hasFreshLaptopEvidence, isFalse);

      ApiService.noteLaptopPayload();

      expect(ApiService.hasFreshLaptopEvidence, isTrue);
      expect(ApiService.reconnecting.value, isFalse);
    });
  });

  group('probe budget', () {
    test('idle sessions keep the short 3 s probe', () {
      expect(ApiService.healthProbeTimeout, const Duration(seconds: 3));
    });

    test('a live transfer widens the probe instead of failing it early', () {
      ApiService.beginLaptopTransfer();
      addTearDown(ApiService.endLaptopTransfer);

      expect(ApiService.healthProbeTimeout, const Duration(seconds: 12));
    });

    test('the transfer count is balanced across overlapping transfers', () {
      ApiService.beginLaptopTransfer();
      ApiService.beginLaptopTransfer();
      expect(ApiService.hasActiveLaptopTransfer, isTrue);

      ApiService.endLaptopTransfer();
      expect(ApiService.hasActiveLaptopTransfer, isTrue);

      ApiService.endLaptopTransfer();
      expect(ApiService.hasActiveLaptopTransfer, isFalse);

      // Never negative: an extra end cannot fake a permanent "busy" state.
      ApiService.endLaptopTransfer();
      expect(ApiService.hasActiveLaptopTransfer, isFalse);
      expect(ApiService.healthProbeTimeout, const Duration(seconds: 3));
    });
  });

  group('Reconnecting banner', () {
    Widget host() => MaterialApp(
          home: Scaffold(
            body: ConnectionSnackbar(
              showPairPrompt: false,
              onPairPressed: () {},
            ),
          ),
        );

    testWidgets('reports reconnecting instead of offline', (tester) async {
      ApiService.setConnectionModeForTesting('local');
      expect(ApiService.isOffline, isFalse);

      ApiService.reconnecting.value = true;
      await tester.pumpWidget(host());
      await tester.pump();

      expect(find.text('Reconnecting…'), findsOneWidget);
      expect(find.text('Laptop offline'), findsNothing);
    });

    testWidgets('a real offline session still says offline', (tester) async {
      // Mode stays 'offline': the reconnecting flag must never mask a
      // genuine loss of the laptop.
      ApiService.setConnectionModeForTesting('offline');
      ApiService.reconnecting.value = true;

      await tester.pumpWidget(host());
      await tester.pump();

      expect(find.text('Laptop offline'), findsOneWidget);
      expect(find.text('Reconnecting…'), findsNothing);
    });

    testWidgets('clearing the flag removes the banner', (tester) async {
      ApiService.setConnectionModeForTesting('local');

      ApiService.reconnecting.value = true;
      await tester.pumpWidget(host());
      await tester.pump();
      expect(find.text('Reconnecting…'), findsOneWidget);

      ApiService.reconnecting.value = false;
      await tester.pump();
      expect(find.text('Reconnecting…'), findsNothing);
    });
  });
}
