// test/package_b_pairing_outcomes_test.dart
//
// Package B: the phone classifies initial-pairing responses by their
// stable code, never by HTTP 409 alone. `pairing_in_progress` is an
// honest busy state (no Reactivate, no removed-laptop claim, no
// automatic retry, no stale code); an active-foreign-account conflict
// is not removal; and a recovery refusal keeps its separate meaning.
//
// The real finishSecurePairing() runs against a scripted transport.
// The widget test uses the screen's explicit testing seam so no LAN
// discovery sweep or real socket is needed.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/pairing_screen.dart';
import 'package:my_cloud_app/services/api_service.dart';

import 'support/fake_secure_storage.dart';

/// Valid 64-hex-character fingerprint accepted by LaptopTrust.savePin().
final String _fingerprint = List<String>.filled(32, 'ab').join();

const String _pairPath = '/api/v1/system/pair';

class _ScriptedClient extends http.BaseClient {
  final Map<String, http.Response> _responses = <String, http.Response>{};
  final List<http.Request> requests = <http.Request>[];

  void json(String method, String path, Object body, [int status = 200]) {
    _responses['$method $path'] = http.Response(
      jsonEncode(body),
      status,
      headers: <String, String>{'content-type': 'application/json'},
    );
  }

  int callsTo(String path) =>
      requests.where((http.Request r) => r.url.path == path).length;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final req = request as http.Request;
    requests.add(req);

    final response = _responses['${req.method} ${req.url.path}'] ??
        http.Response(
          '{}',
          404,
          headers: <String, String>{'content-type': 'application/json'},
        );

    return http.StreamedResponse(
      Stream<List<int>>.fromIterable(<List<int>>[response.bodyBytes]),
      response.statusCode,
      headers: response.headers,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _ScriptedClient client;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'last_signed_in_online_user_id': 'account-b',
    });
    setUpSecureStorageMock();
    client = _ScriptedClient();

    ApiService.simulateColdStartForTesting();
    ApiService.setPairingClientForTesting(client);
    ApiService.setAuthStateForTesting(
      onlineToken: 'online-b',
      accountId: 'account-b',
    );
    ApiService.setBaseUrlsForTesting(
      laptop: 'https://laptop.test',
      online: 'https://online.test',
    );
  });

  tearDown(() {
    ApiService.setPairingClientForTesting(null);
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
    ApiService.cancelSecurePairing();
  });

  Future<bool> attemptPairing({
    required int status,
    required Map<String, dynamic> body,
  }) async {
    client.json('POST', _pairPath, body, status);

    ApiService.setPairingStateForTesting(
      base: 'https://laptop.test',
      sessionId: 'session-b',
      fingerprint: _fingerprint,
      expectedCode: '123456',
    );

    return ApiService.finishSecurePairing('123456');
  }

  test('busy code stops honestly with one request and no reactivation',
      () async {
    final success = await attemptPairing(
      status: 409,
      body: <String, dynamic>{
        'detail':
            'This pairing request is already being completed. Please wait.',
        'code': 'pairing_in_progress',
      },
    );

    expect(success, isFalse);
    expect(ApiService.lastPairInProgress, isTrue);
    expect(ApiService.lastPairNeedsRestart, isFalse);
    expect(ApiService.securePairingInProgress, isFalse);
    expect(ApiService.lastPairError, contains('already being completed'));
    expect(ApiService.lastPairError!.toLowerCase(), isNot(contains('removed')));
    expect(client.callsTo(_pairPath), 1);
  });

  test('active-foreign-account conflict names the conflict, never removal',
      () async {
    final success = await attemptPairing(
      status: 409,
      body: <String, dynamic>{
        'detail': 'This laptop is already registered to another active '
            'account. Contact support if this is an error.',
        'code': 'device_registered_to_other_account',
      },
    );

    expect(success, isFalse);
    expect(ApiService.lastPairInProgress, isFalse);
    expect(ApiService.lastPairNeedsRestart, isTrue);
    expect(ApiService.lastPairError, contains('another active account'));
    expect(ApiService.lastPairError!.toLowerCase(), isNot(contains('removed')));
    expect(
      ApiService.lastPairError!.toLowerCase(),
      isNot(contains('reactivate')),
    );
    expect(client.callsTo(_pairPath), 1);
  });

  test('an uncoded 409 makes no removal, reactivation or restart claim',
      () async {
    final success = await attemptPairing(
      status: 409,
      body: <String, dynamic>{'detail': 'This pairing could not continue.'},
    );

    expect(success, isFalse);
    expect(ApiService.lastPairInProgress, isFalse);
    expect(ApiService.lastPairNeedsRestart, isFalse);
    expect(ApiService.lastPairError, 'This pairing could not continue.');
    expect(ApiService.lastPairError!.toLowerCase(), isNot(contains('removed')));
    expect(
      ApiService.lastPairError!.toLowerCase(),
      isNot(contains('reactivate')),
    );
    expect(client.callsTo(_pairPath), 1);
  });

  test('session-ended and invalid-code codes keep their distinct meanings',
      () async {
    final ended = await attemptPairing(
      status: 400,
      body: <String, dynamic>{
        'detail':
            'This pairing request has ended. Start pairing again on the phone.',
        'code': 'pairing_session_ended',
      },
    );

    expect(ended, isFalse);
    expect(ApiService.lastPairNeedsRestart, isTrue);
    expect(ApiService.lastPairInProgress, isFalse);
    expect(ApiService.securePairingInProgress, isFalse);

    final invalid = await attemptPairing(
      status: 400,
      body: <String, dynamic>{
        'detail': 'Invalid pairing code',
        'code': 'pairing_code_invalid',
      },
    );

    expect(invalid, isFalse);
    expect(ApiService.lastPairNeedsRestart, isTrue);
    expect(
      ApiService.lastPairError,
      'Pairing failed. Check the code and try again.',
    );
    expect(ApiService.lastPairInProgress, isFalse);
  });

  test('a recovery-prefixed refusal stays distinct from busy', () async {
    final success = await attemptPairing(
      status: 409,
      body: <String, dynamic>{
        'detail': 'A newer session replaced this pairing, so it was not '
            'continued. Start a new pairing.',
        'code': 'recovery_superseded',
      },
    );

    expect(success, isFalse);
    expect(ApiService.lastPairInProgress, isFalse);
    expect(ApiService.lastPairNeedsRestart, isTrue);
    expect(ApiService.lastPairError, contains('newer session'));
    expect(client.callsTo(_pairPath), 1);
  });

  testWidgets('busy pairing hides the code and offers only a safe exit',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: PairDeviceScreen(showCodeForTesting: true)),
    );
    await tester.pump();

    ApiService.setPairingStateForTesting(
      base: 'https://laptop.test',
      sessionId: 'session-ui',
      fingerprint: _fingerprint,
      expectedCode: '123456',
    );

    client.json('POST', _pairPath, <String, dynamic>{
      'detail': 'This pairing request is already being completed. Please wait.',
      'code': 'pairing_in_progress',
    }, 409);

    await tester.enterText(find.byType(TextField), '123456');
    await tester.tap(find.text('PAIR LAPTOP'));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(
      find.text('Another pairing step is still running. Wait a moment, '
          'then open this screen again.'),
      findsOneWidget,
    );
    expect(find.byType(TextField), findsNothing);
    expect(find.text('PAIR LAPTOP'), findsNothing);
    expect(find.text('START PAIRING'), findsNothing);
    expect(find.text('Start again'), findsNothing);
    expect(find.text('Not now'), findsOneWidget);
    expect(find.textContaining('removed'), findsNothing);
    expect(find.textContaining('Reactivate'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    expect(client.callsTo(_pairPath), 1);
  });
}
