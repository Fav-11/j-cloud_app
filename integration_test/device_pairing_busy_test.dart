// Device verification for the Package B busy outcome.
//
// This runs on a real phone (not the host Dart VM). It mounts the real
// PairDeviceScreen, drives the pairing button through a scripted
// transport that answers /pair exactly the way the laptop does for a
// busy pairing (coded 409), then asserts the busy state renders on the
// device and captures a screenshot for evidence.
//
// Run: flutter test integration_test/device_pairing_busy_test.dart -d <device>
// with the phone attached and authorized via USB.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:my_cloud_app/screens/pairing_screen.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test/support/fake_secure_storage.dart';

const String _pairPath = '/api/v1/system/pair';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('busy pairing 409 renders the honest busy state on device',
      (WidgetTester tester) async {
    setUpSecureStorageMock();

    // `currentAccountId()` reads the id saved by the last sign-in when the
    // token carries no `user_id` claim, so the device test must seed the
    // same key the host test seeds or pairing stops as "not signed in".
    SharedPreferences.setMockInitialValues(<String, Object>{
      'last_signed_in_online_user_id': 'device-verify-account',
    });

    final List<String> pairCalls = <String>[];
    final http.Client client = MockClient((http.Request request) async {
      if (request.url.path == _pairPath) {
        pairCalls.add(request.url.path);
        return http.Response(
          jsonEncode(<String, dynamic>{
            'detail': 'This pairing request is already being completed. '
                'Please wait.',
            'code': 'pairing_in_progress',
          }),
          409,
          headers: <String, String>{
            'content-type': 'application/json',
            'x-jcloud-error': 'pairing_in_progress',
          },
        );
      }
      return http.Response('{}', 200,
          headers: <String, String>{'content-type': 'application/json'});
    });

    ApiService.simulateColdStartForTesting();
    ApiService.setPairingClientForTesting(client);
    ApiService.setAuthStateForTesting(
      onlineToken: 'device-verify-online',
      accountId: 'device-verify-account',
    );
    ApiService.setBaseUrlsForTesting(
      laptop: 'https://laptop.test',
      online: 'https://online.test',
    );

    runApp(const MaterialApp(home: PairDeviceScreen(showCodeForTesting: true)));
    await tester.pumpAndSettle();

    // PairDeviceScreen.initState() calls ApiService.cancelSecurePairing(),
    // which drops any pairing state set earlier, so seed it after mount to
    // stand in for the completed /pair/start handshake.
    ApiService.setPairingStateForTesting(
      base: 'https://laptop.test',
      sessionId: 'device-verify-session',
      fingerprint: 'AA' * 32,
      expectedCode: '123456',
    );

    await tester.enterText(find.byType(TextField), '123456');
    await tester.tap(find.text('PAIR LAPTOP'));
    await tester.pump();
    await tester.pumpAndSettle();

    // The real ApiService classified the 409 by its code, on this device.
    expect(ApiService.lastPairInProgress, isTrue);
    expect(ApiService.securePairingInProgress, isFalse);
    expect(ApiService.lastPairError, contains('already being completed'));
    expect(pairCalls, hasLength(1));

    expect(
      find.text('Another pairing step is still running. Wait a moment, '
          'then open this screen again.'),
      findsOneWidget,
    );
    expect(find.byType(TextField), findsNothing);
    expect(find.text('PAIR LAPTOP'), findsNothing);
    expect(find.text('Start again'), findsNothing);
    expect(find.text('Not now'), findsOneWidget);
    expect(find.textContaining('removed'), findsNothing);
    expect(find.textContaining('Reactivate'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);

    // Android requires the surface to be converted to an image first.
    // This runs while the busy state is on screen: the exit tap below returns
    // to the app's HomeTab, whose infinite animations never settle, so
    // pumpAndSettle() would hang here and the capture would show the wrong
    // subject anyway.
    //
    // Bounded, because the Android surface swap only produces a drawable
    // image once a frame is scheduled after it, and some builds never
    // complete the capture at all. A stuck capture must not turn a passing
    // verification into a timeout: the state is asserted above either way and
    // the host-side screencap supplies the image evidence.
    List<int>? screenshotBytes;
    try {
      await binding.convertFlutterSurfaceToImage()
          .timeout(const Duration(seconds: 30));
      // The Android surface swap only produces a drawable image once frames
      // are scheduled after it, so pump a few short frames before asking for
      // the capture.
      for (var frame = 0; frame < 3; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      screenshotBytes = await binding.takeScreenshot('package_b_busy_real_device')
          .timeout(const Duration(seconds: 60));
    } catch (error) {
      debugPrint('DEVICE SCREENSHOT SKIPPED: $error');
    }

    if (screenshotBytes != null) {
      // takeScreenshot only returns bytes on the device, so write them to
      // this app's cache dir and pull them to the workspace afterwards.
      final tempDir = await getTemporaryDirectory();
      final screenshotFile =
          File('${tempDir.path}/package_b_busy_real_device.png');
      await screenshotFile.writeAsBytes(screenshotBytes, flush: true);
      debugPrint('DEVICE SCREENSHOT: ${screenshotFile.path}');
    }

    // A tap on the only offered exit must not fire a second request. A
    // bounded pump keeps HomeTab's infinite animations out of the wait.
    await tester.tap(find.text('Not now'));
    await tester.pump(const Duration(milliseconds: 600));
    expect(pairCalls, hasLength(1));
  });
}