// connection_screen_state_test.dart
//
// Exercises the REAL ConnectionScreen decision logic
// (lib/screens/connection_screen.dart, _connectAutomatically):
//
//   fetchSubscriptionStatus()  -> account reachable, stay on screen
//   resolveActiveUrl()         -> saved laptop address reachable?
//   hasValidLocalSession()     -> is the saved pairing still usable?
//
// The point of this file is the distinction the audit asked for: a
// temporary failure to VERIFY a pairing must never be rendered as
// "pair your laptop" (pairing invalidated).
//
// Everything here goes through production code paths: ApiService.init()
// restores the saved address from SharedPreferences, the real
// hasValidLocalSession()/renewLocalSession() perform the probes, and the
// only test-only pieces are the existing seams:
//   * ApiService.setHttpClientForTesting (HttpPool seam) - no network,
//   * ApiService.setSecureStorageForTesting - in-memory credentials,
//   * the fake flutter_secure_storage platform (LaptopTrust pin).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/connection_screen.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/laptop_trust.dart';

import 'support/fake_secure_storage.dart';

const String _laptopBase = 'https://192.168.1.50:8443';
const String _onlineBase = 'http://online.test';

const String _statusPath = '/api/v1/subscriptions/status';
const String _healthPath = '/api/v1/health';
const String _systemInfoPath = '/api/v1/system/info';
const String _renewalPath = '/api/v1/auth/local-renewal';

/// 64 hex characters — the shape LaptopTrust stores.
final String _pin = List<String>.filled(32, 'ab').join();

const Map<String, String> _jsonHeaders = <String, String>{
  'content-type': 'application/json',
};

/// Scripted http.Client. Responses are queued per path and consumed in
/// order; once a path's queue is exhausted the last response for that
/// path is reused, so a repeated probe (health, system info) is stable.
/// Any path never scripted answers 404, so an unexpected request can
/// never hang the test.
class _ScriptedClient extends http.BaseClient {
  final List<http.Request> requests = <http.Request>[];

  final Map<String, List<Object>> _queues = <String, List<Object>>{};

  final Map<String, Object> _last = <String, Object>{};

  void ok(String path, [Map<String, dynamic>? body]) {
    _enqueue(path, http.Response(jsonEncode(body ?? <String, dynamic>{}), 200,
        headers: _jsonHeaders));
  }

  void status(String path, int code) {
    _enqueue(path, http.Response('{}', code, headers: _jsonHeaders));
  }

  void fail(String path, Object error) {
    _enqueue(path, error);
  }

  int callsTo(String path) =>
      requests.where((http.Request r) => r.url.path == path).length;

  void _enqueue(String path, Object step) {
    (_queues[path] ??= <Object>[]).add(step);
  }

  String _methodPath(http.BaseRequest request) =>
      '${request.method} ${request.url.path}';

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);

    final queue = _queues[request.url.path];

    Object? step;

    if (queue != null && queue.isNotEmpty) {
      step = queue.removeAt(0);
      _last[request.url.path] = step;
    } else {
      step = _last[request.url.path];
    }

    if (step is Exception) {
      throw step;
    }

    if (step is Error) {
      throw step;
    }

    final response = (step as http.Response?) ??
        http.Response('{}', 404, headers: _jsonHeaders);

    return http.StreamedResponse(
      Stream<List<int>>.fromIterable(<List<int>>[response.bodyBytes]),
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }

  @override
  String toString() =>
      'ScriptedClient(${requests.map(_methodPath).join(', ')})';
}

/// A laptop health body the real _isLaptopHealth() accepts.
const Map<String, dynamic> _laptopHealth = <String, dynamic>{
  'service': 'j-cloud-laptop',
};

/// A subscription body that keeps the account check successful.
const Map<String, dynamic> _activeSubscription = <String, dynamic>{
  'plan': 'Premium',
  'status': 'active',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _ScriptedClient client;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'saved_local_address': _laptopBase,
      'online_backend_address': _onlineBase,
    });

    setUpSecureStorageMock();

    client = _ScriptedClient();
    client
      ..ok(_statusPath, _activeSubscription)
      ..ok(_healthPath, _laptopHealth);

    // A paired laptop: the pin gates LAN discovery and keeps the saved
    // https address through init().
    await LaptopTrust.savePin(_pin);

    ApiService.resetRenewalStateForTesting();
    ApiService.setAuthStateForTesting();
    ApiService.setHttpClientForTesting(client);
    ApiService.setSecureStorageForTesting(
      read: (String key) async => null,
      write: (String key, String value) async {},
      delete: (String key) async {},
    );

    await ApiService.init();
  });

  tearDown(() {
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
  });

  Future<void> pumpConnectionScreen(WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: ConnectionScreen()),
    );

    // Let the async decision chain run; no test waits on real timers.
    for (int i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  testWidgets(
      'a timed-out pairing check shows "could not verify", not "pair your laptop"',
      (WidgetTester tester) async {
    ApiService.setAuthStateForTesting(
      onlineToken: 'online-access-token',
      localToken: 'local-token-1',
    );

    // The laptop answers its public health probe (it is up and on the
    // network); only the authenticated system/info probe times out.
    client.fail(_systemInfoPath, TimeoutException('simulated timeout'));

    await pumpConnectionScreen(tester);

    expect(
      find.text('Could not verify your laptop'),
      findsOneWidget,
      reason: 'a temporary failure to verify is its own state',
    );
    expect(
      find.text('Pair your laptop'),
      findsNothing,
      reason: 'a timeout must never be shown as an unpaired phone',
    );
    expect(find.text('Pair now'), findsNothing);

    // The saved pairing survives the failed probe untouched.
    expect(ApiService.lastLocalSessionCheckTemporary, isTrue);
    expect(ApiService.hasLaptopToken, isTrue);
    expect(ApiService.localAddress, _laptopBase);
    expect(ApiService.isOffline, isFalse);
    expect(client.callsTo(_systemInfoPath), 1);
  });

  testWidgets('a socket error is also temporary, not a lost pairing',
      (WidgetTester tester) async {
    ApiService.setAuthStateForTesting(
      onlineToken: 'online-access-token',
      localToken: 'local-token-1',
    );

    client.fail(
      _systemInfoPath,
      const SocketException('simulated connection refused'),
    );

    await pumpConnectionScreen(tester);

    expect(find.text('Could not verify your laptop'), findsOneWidget);
    expect(find.text('Pair your laptop'), findsNothing);
    expect(ApiService.lastLocalSessionCheckTemporary, isTrue);
    expect(ApiService.hasLaptopToken, isTrue);
  });

  testWidgets('a definitive 403 asks the user to pair again',
      (WidgetTester tester) async {
    ApiService.setAuthStateForTesting(
      onlineToken: 'online-access-token',
      localToken: 'local-token-1',
    );

    // The laptop answers, and says this credential is not accepted:
    // that is a definitive (non-renewable) answer.
    client.status(_systemInfoPath, 403);

    await pumpConnectionScreen(tester);

    expect(ApiService.lastLocalSessionCheckTemporary, isFalse);
    expect(find.text('Pair your laptop'), findsOneWidget);
    expect(find.text('Pair now'), findsOneWidget);
    expect(find.text('Could not verify your laptop'), findsNothing);
  });

  testWidgets('an expired local session is renewed instead of re-pairing',
      (WidgetTester tester) async {
    ApiService.setAuthStateForTesting(
      onlineToken: 'online-access-token',
      localToken: 'local-token-1',
    );

    client
      ..status(_systemInfoPath, 401)
      ..ok(_systemInfoPath, _laptopHealth)
      ..ok(_renewalPath, <String, dynamic>{
        'local_token': 'local-token-2',
        'expires_at': '2030-01-01T00:00:00Z',
      });

    await pumpConnectionScreen(tester);

    // The real renewal ran, the renewed credential replaced the expired
    // one, and the user was never sent to the pairing screen.
    expect(client.callsTo(_renewalPath), 1);
    expect(ApiService.localTokenForTesting, 'local-token-2');
    expect(ApiService.lastLocalSessionCheckTemporary, isFalse);
    expect(find.text('Pair your laptop'), findsNothing);
    expect(find.text('Could not verify your laptop'), findsNothing);
  });

  testWidgets('a genuinely unpaired phone is asked to pair, without a probe',
      (WidgetTester tester) async {
    ApiService.setAuthStateForTesting(
      onlineToken: 'online-access-token',
      localToken: null,
    );

    await pumpConnectionScreen(tester);

    expect(find.text('Pair your laptop'), findsOneWidget);
    expect(ApiService.lastLocalSessionCheckTemporary, isFalse);
    expect(ApiService.hasLaptopToken, isFalse);
    expect(
      client.callsTo(_systemInfoPath),
      0,
      reason: 'with no local session the decision needs no signed probe',
    );
  });
}
