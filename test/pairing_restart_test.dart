// test/pairing_restart_test.dart
//
// Task 2: prove that a completed phone -> laptop pairing survives an app
// restart, using production code for both halves:
//
//   1. finishSecurePairing() writes the local session token and the
//      laptop pin to secure storage and the laptop address to
//      SharedPreferences.
//   2. ApiService.simulateColdStartForTesting() then drops every
//      in-memory value (this is the restart), and init() restores the
//      saved state from those persistent stores - the same call main()
//      makes on a fresh launch.
//   3. ConnectionScreen runs its real decision chain
//      (fetchSubscriptionStatus -> resolveActiveUrl ->
//      hasValidLocalSession) and must reconnect without asking the user
//      to pair again.
//
// Only the existing test seams are used: a scripted http.Client behind
// HttpPool, the scripted pairing transport, and the in-memory
// flutter_secure_storage platform. No production logic is duplicated.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/connection_screen.dart';
import 'package:my_cloud_app/screens/root_shell.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/connectivity_service.dart';
import 'package:my_cloud_app/services/laptop_trust.dart';

import 'support/fake_secure_storage.dart';

const String _laptopHost = '192.168.1.50';
const String _laptopBase = 'https://$_laptopHost:8443';
const String _onlineBase = 'http://online.test';

/// 64 hex characters - the shape LaptopTrust saves.
final String _pin = List<String>.filled(32, 'ab').join();

const String _statusPath = '/api/v1/subscriptions/status';
const String _healthPath = '/api/v1/health';
const String _systemInfoPath = '/api/v1/system/info';
const String _renewalPath = '/api/v1/auth/local-renewal';
const String _pairPath = '/api/v1/system/pair';

const String _localKey = 'local_auth_token';
const String _onlineKey = 'online_auth_token';

const Map<String, String> _jsonHeaders = <String, String>{
  'content-type': 'application/json',
};

/// Scripted http.Client keyed by "host + path", so the LAN sweep that
/// probes 192.168.1.200-220 cannot be mistaken for the saved laptop.
/// Queued responses are consumed in order; after a key's queue is empty
/// its last response is reused. Anything unscripted answers 404, so no
/// request can ever reach the network or hang.
class _ScriptedClient extends http.BaseClient {
  final List<http.Request> requests = <http.Request>[];

  final Map<String, List<Object>> _queues = <String, List<Object>>{};

  final Map<String, Object> _last = <String, Object>{};

  void json(String key, Object body, [int status = 200]) {
    _enqueue(
      key,
      http.Response(jsonEncode(body), status, headers: _jsonHeaders),
    );
  }

  void status(String key, int status) {
    _enqueue(key, http.Response('{}', status, headers: _jsonHeaders));
  }

  void fail(String key, Object error) {
    _enqueue(key, error);
  }

  int callsTo(String path) =>
      requests.where((http.Request r) => r.url.path == path).length;

  int callsToHost(String host) =>
      requests.where((http.Request r) => r.url.host == host).length;

  void _enqueue(String key, Object step) {
    (_queues[key] ??= <Object>[]).add(step);
  }

  String _key(http.BaseRequest request) =>
      '${request.url.host}${request.url.path}';

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);

    final key = _key(request);
    final queue = _queues[key];

    Object? step;

    if (queue != null && queue.isNotEmpty) {
      step = queue.removeAt(0);
      _last[key] = step;
    } else {
      step = _last[key];
    }

    if (step is Exception) throw step;
    if (step is Error) throw step;

    final response = (step as http.Response?) ??
        http.Response('{}', 404, headers: _jsonHeaders);

    return http.StreamedResponse(
      Stream<List<int>>.fromIterable(<List<int>>[response.bodyBytes]),
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }
}

/// A body the real _isLaptopHealth() accepts.
const Map<String, dynamic> _laptopHealth = <String, dynamic>{
  'service': 'j-cloud-laptop',
};

/// A body that keeps the account check successful.
const Map<String, dynamic> _activeSubscription = <String, dynamic>{
  'plan': 'Premium',
  'status': 'active',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _ScriptedClient pairingClient;
  late _ScriptedClient launchClient;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'online_backend_address': _onlineBase,
      'subscription_plan': 'Premium',
      'subscription_status': 'active',
      'last_signed_in_online_user_id': '42',
    });

    // Production FlutterSecureStorage (ApiService and LaptopTrust both
    // use it directly) needs a platform implementation in the test VM.
    setUpSecureStorageMock();

    pairingClient = _ScriptedClient();
    launchClient = _ScriptedClient();

    ApiService.simulateColdStartForTesting();
    ApiService.setHttpClientForTesting(pairingClient);
    ApiService.setPairingClientForTesting(pairingClient);

    // No overrides: the real storage helpers run against the fake
    // platform above, so the test inspects what production wrote.
    ApiService.setSecureStorageForTesting();

    // Describe the transport instead of waiting on a platform stream, so
    // a failed connection reaches the offline decision deterministically
    // instead of entering a LAN sweep that needs real I/O.
    ConnectivityService.instance.onWifiOverrideForTesting = false;
  });

  tearDown(() {
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
    ApiService.setPairingClientForTesting(null);
    ConnectivityService.instance.onWifiOverrideForTesting = null;
  });

  /// Completes a pairing through the real finishSecurePairing().
  Future<void> establishPairing() async {
    ApiService.setAuthStateForTesting(onlineToken: 'phone-access-1');

    ApiService.setPairingStateForTesting(
      base: _laptopBase,
      sessionId: 'session-1',
      fingerprint: _pin,
      expectedCode: '123456',
    );

    pairingClient.json(
      '$_laptopHost$_pairPath',
      <String, dynamic>{
        'local_token': 'local-paired-1',
        'cert_sha256': _pin,
      },
    );

    expect(await ApiService.finishSecurePairing('123456'), isTrue);

    // As the sign-in flow would have stored it before the app closed.
    await const FlutterSecureStorage().write(
      key: _onlineKey,
      value: 'phone-access-1',
    );
  }

  /// Kills every in-memory value, exactly as process death would, while
  /// SharedPreferences and secure storage keep their contents.
  void restartApp() {
    ApiService.simulateColdStartForTesting();
    LaptopTrust.forgetPinForTesting();
    ApiService.setHttpClientForTesting(launchClient);
    ApiService.setPairingClientForTesting(null);

    // The restart is real: nothing is left in memory to lean on.
    expect(ApiService.hasLaptopToken, isFalse);
    expect(ApiService.localAddress, isNull);
    expect(LaptopTrust.hasPin, isFalse);
  }

  Future<void> pumpConnectionScreen(WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: ConnectionScreen()),
    );

    for (int i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  testWidgets(
      'a pairing made before the restart reconnects after init(), without pairing again',
      (WidgetTester tester) async {
    await establishPairing();

    // What survived on disk after pairing.
    expect(
      await const FlutterSecureStorage().read(key: _localKey),
      'local-paired-1',
    );

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('saved_local_address'), _laptopBase);

    restartApp();

    // The second launch only knows about the account the saved credentials
    // belong to; every URL and credential must come back from storage.
    launchClient
      ..json('online.test$_statusPath', _activeSubscription)
      ..json('$_laptopHost$_healthPath', _laptopHealth)
      ..json('$_laptopHost$_systemInfoPath', _laptopHealth);

    await ApiService.init();

    // init() restored the real production state.
    expect(ApiService.localTokenForTesting, 'local-paired-1');
    expect(ApiService.onlineTokenForTesting, 'phone-access-1');
    expect(ApiService.localAddress, _laptopBase);
    expect(ApiService.hasLaptopToken, isTrue);
    expect(LaptopTrust.pin, _pin);

    await pumpConnectionScreen(tester);

    // The real decision chain connected and entered the app.
    expect(find.byType(RootShell), findsOneWidget);
    expect(find.text('Pair your laptop'), findsNothing);
    expect(find.text('Pair now'), findsNothing);
    expect(ApiService.connectionMode, 'local');
    expect(ApiService.baseUrl, _laptopBase);

    // The restored session was used for the authenticated probes, and
    // no pairing or renewal request was made.
    expect(launchClient.callsTo(_systemInfoPath), greaterThanOrEqualTo(1));
    expect(launchClient.callsTo(_pairPath), 0);
    expect(launchClient.callsTo(_renewalPath), 0);
  });

  testWidgets(
      'an expired local session after the restart is renewed instead of re-pairing',
      (WidgetTester tester) async {
    await establishPairing();
    restartApp();

    launchClient
      ..json('online.test$_statusPath', _activeSubscription)
      ..json('$_laptopHost$_healthPath', _laptopHealth)
      ..status('$_laptopHost$_systemInfoPath', 401)
      ..json('$_laptopHost$_systemInfoPath', _laptopHealth)
      ..json('$_laptopHost$_renewalPath', <String, dynamic>{
        'local_token': 'local-paired-2',
        'expires_at': '2030-01-01T00:00:00Z',
      });

    await ApiService.init();

    await pumpConnectionScreen(tester);

    // The renewal ran on the restored pairing and the new credential was
    // persisted for the next launch.
    expect(launchClient.callsTo(_renewalPath), 1);
    expect(ApiService.localTokenForTesting, 'local-paired-2');
    expect(
      await const FlutterSecureStorage().read(key: _localKey),
      'local-paired-2',
    );

    expect(find.byType(RootShell), findsOneWidget);
    expect(find.text('Pair your laptop'), findsNothing);
  });

  testWidgets(
      'a laptop that is offline after the restart is not shown as unpaired',
      (WidgetTester tester) async {
    await establishPairing();
    restartApp();

    // The account is reachable but not Premium, so no remote path is
    // attempted; the saved laptop simply does not answer on the LAN.
    launchClient
      ..json('online.test$_statusPath', <String, dynamic>{
        'plan': 'Free',
        'status': 'active',
      })
      ..fail(
        '$_laptopHost$_healthPath',
        const SocketException('laptop offline'),
      );

    await ApiService.init();

    await pumpConnectionScreen(tester);

    // "Laptop unreachable" is its own state - never "pair your laptop".
    expect(find.text('Could not connect to your laptop'), findsOneWidget);
    expect(find.text('Pair your laptop'), findsNothing);
    expect(find.text('Pair now'), findsNothing);

    // The pairing survived the failure untouched.
    expect(ApiService.localTokenForTesting, 'local-paired-1');
    expect(ApiService.localAddress, _laptopBase);
    expect(LaptopTrust.pin, _pin);
    expect(
      await const FlutterSecureStorage().read(key: _localKey),
      'local-paired-1',
    );
    expect(launchClient.callsTo(_renewalPath), 0);
    expect(launchClient.callsTo(_pairPath), 0);
  });

  testWidgets(
      'an unreachable online backend after the restart does not cost the pairing',
      (WidgetTester tester) async {
    await establishPairing();
    restartApp();

    // The account service cannot be reached, but the laptop is up and
    // still accepts the restored session.
    launchClient
      ..fail(
        'online.test$_statusPath',
        const SocketException('backend unavailable'),
      )
      ..json('$_laptopHost$_healthPath', _laptopHealth)
      ..json('$_laptopHost$_systemInfoPath', _laptopHealth);

    await ApiService.init();

    await pumpConnectionScreen(tester);

    // The signed-in user stays in the app on the saved session instead
    // of being sent to login or pairing.
    expect(find.byType(RootShell), findsOneWidget);
    expect(find.text('Pair your laptop'), findsNothing);
    expect(find.text('Pair now'), findsNothing);
    expect(ApiService.localTokenForTesting, 'local-paired-1');
    expect(ApiService.localAddress, _laptopBase);
    expect(launchClient.callsTo(_pairPath), 0);
  });
}
