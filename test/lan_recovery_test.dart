// test/lan_recovery_test.dart
//
// LAN recovery, transient failure handling, and resolution-lock tests.
//
// Exercises the REAL production code in lib/services/api_service.dart:
//   * resolveActiveUrl() with its shared resolution lock (_resolveFlight)
//   * probeSavedLanAddress() for LAN recovery while on Relay/Quick Tunnel
//   _checkHealth() for health probing (via scripted HttpPool client)
//   * waitForLaptopRestart() racing against an active resolution
//
// No production logic is duplicated. The only test-only pieces are the
// existing seams:
//   * ApiService.setHttpClientForTesting (HttpPool seam) - no network,
//   * ApiService.setSecureStorageForTesting - in-memory credentials,
//   * SharedPreferences mock - saved addresses and subscription,
//   * setUpSecureStorageMock() - in-memory flutter_secure_storage.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/connectivity_service.dart';
import 'package:my_cloud_app/services/relay_service.dart';

import 'support/fake_secure_storage.dart';

const String _laptopBase = 'http://192.168.1.50:8000';
const String _relayBase = 'http://127.0.0.1:9090';
const String _tunnelBase = 'https://tunnel.test';
const String _onlineBase = 'http://online.test';

// The LAN laptop, the relay proxy and the online backend are three
// DIFFERENT hosts that share request paths (/api/v1/health above all),
// so scripts are pinned per host where the distinction matters.
const String _laptopHost = '192.168.1.50';
const String _relayHost = '127.0.0.1';
const String _tunnelHost = 'tunnel.test';
const String _onlineHost = 'online.test';

// The offline default the app wakes up on (see
// simulateColdStartForTesting): no request may ever be sent to it by a
// recovery probe or the restart poller.
const String _offlineDefaultHost = '127.0.0.1';

const String _healthPath = '/api/v1/health';
const String _statusPath = '/api/v1/subscriptions/status';
const String _devicesPath = '/api/v1/devices';

const Map<String, String> _jsonHeaders = <String, String>{
  'content-type': 'application/json',
};

const Map<String, dynamic> _laptopHealth = <String, dynamic>{
  'service': 'j-cloud-laptop',
};

const Map<String, dynamic> _activeSubscription = <String, dynamic>{
  'plan': 'Premium',
  'status': 'active',
};

const Map<String, dynamic> _lockedSubscription = <String, dynamic>{
  'plan': 'Locked',
  'status': 'inactive',
};

const Map<String, dynamic> _devicesResponse = <String, dynamic>{
  'devices': <Map<String, dynamic>>[
    <String, dynamic>{'id': 'laptop-1', 'tunnel_url': _tunnelBase},
  ],
};

/// One scripted response. A null [host] matches any host, which keeps the
/// single-endpoint cases short; a pinned host is what makes "LAN is dead
/// but the relay is healthy" expressible at all.
class _Script extends Object {
  _Script(this.response, this.host);

  final Object response;
  final String? host;
}

/// Scripted http.Client. Responses are queued per path - optionally pinned
/// to one host - and consumed in order; once the matching queue is
/// exhausted the last response for that path+host is replayed, so a
/// repeated probe (health) stays stable. A host-pinned entry always wins
/// over a wildcard one either way.
///
/// An exception entry is thrown (that is how a dead host behaves); any
/// path that was never scripted answers 404, so an unexpected request can
/// never hang a test.
class _ScriptedClient extends http.BaseClient {
  final List<http.Request> requests = <http.Request>[];

  final Map<String, List<_Script>> _queues = <String, List<_Script>>{};

  /// Last response per host+path, replayed once a queue runs dry.
  final Map<String, Object> _last = <String, Object>{};

  void ok(String path, [Map<String, dynamic>? body, String? host]) {
    _enqueue(
      path,
      _Script(
        http.Response(jsonEncode(body ?? <String, dynamic>{}), 200,
            headers: _jsonHeaders),
        host,
      ),
    );
  }

  void status(String path, int code, [String? host]) {
    _enqueue(
      path,
      _Script(http.Response('{}', code, headers: _jsonHeaders), host),
    );
  }

  void fail(String path, Object error, [String? host]) {
    _enqueue(path, _Script(error, host));
  }

  /// Requests seen for [path], optionally restricted to one host.
  int callsTo(String path, {String? host}) => requests
      .where((http.Request r) =>
          r.url.path == path && (host == null || r.url.host == host))
      .length;

  /// Requests seen for ANY path on [host].
  int callsToHost(String host) =>
      requests.where((http.Request r) => r.url.host == host).length;

  void _enqueue(String path, _Script script) {
    (_queues[path] ??= <_Script>[]).add(script);
  }

  _Script? _take(String path, String host) {
    final queue = _queues[path];

    if (queue == null || queue.isEmpty) return null;

    var index = queue.indexWhere((_Script s) => s.host == host);

    if (index < 0) {
      index = queue.indexWhere((_Script s) => s.host == null);
    }

    if (index < 0) return null;

    return queue.removeAt(index);
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);

    final host = request.url.host;
    final key = '$host${request.url.path}';

    final scripted = _take(request.url.path, host);

    if (scripted != null) {
      _last[key] = scripted.response;
    }

    final step = scripted?.response ?? _last[key];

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
  String toString() => 'ScriptedClient('
      '${requests.map((http.Request r) => r.url.toString()).join(', ')})';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _ScriptedClient client;

  /// Relay teardown observation: how many times the proxy was shut down,
  /// and the connection mode that was live at that moment (so "torn down
  /// only AFTER LAN was selected" is an assertion, not a comment).
  late int relayShutdowns;
  late List<String> relayShutdownModes;

  /// How many times the relay transport was asked for a tunnel.
  late int relayEnsures;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'saved_local_address': _laptopBase,
      'online_backend_address': _onlineBase,
    });

    setUpSecureStorageMock();

    client = _ScriptedClient();

    ApiService.resetRenewalStateForTesting();
    ApiService.setAuthStateForTesting();
    ApiService.setHttpClientForTesting(client);
    ApiService.setSecureStorageForTesting(
      read: (String key) async => null,
      write: (String key, String value) async {},
      delete: (String key) async {},
    );
    ApiService.simulateColdStartForTesting();

    // simulateColdStartForTesting() drops every in-memory value and stops
    // on the offline default base URL, so re-point the mock hosts and
    // restore the saved laptop address init() would have loaded.
    ApiService.setBaseUrlsForTesting(laptop: _laptopBase, online: _onlineBase);
    ApiService.setLocalAddressForTesting(_laptopBase);

    relayShutdowns = 0;
    relayShutdownModes = <String>[];
    relayEnsures = 0;

    // Relay transport is stubbed: a real session needs a socket, a live
    // backend and a paired laptop. Everything above it - the resolution,
    // the LAN recovery and the teardown policy - is the real code.
    // Default: relay unavailable, so a test opts in with relayAvailable().
    RelayService.ensureRelayBaseUrlForTesting = () async {
      relayEnsures++;
      return null;
    };

    RelayService.shutdownForTesting = () async {
      relayShutdowns++;
      relayShutdownModes.add(ApiService.connectionMode);
    };

    // Avoid real NetworkInterface.list() at step 2 (LAN discovery).
    // hasLocalNetworkInterface() would otherwise call _realInterfaces()
    // which hangs in this environment. No local interface means step 2
    // skips the LAN sweep and proceeds to step 3 (remote), exactly as
    // connectivity_service_test.dart does with its own seam.
    ConnectivityService.instance.localInterfacesForTesting =
        () async => <LocalNetworkInterface>[];
  });

  tearDown(() {
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
    ApiService.setBaseUrlsForTesting();
    ApiService.setLocalAddressForTesting(null);
    RelayService.ensureRelayBaseUrlForTesting = null;
    RelayService.shutdownForTesting = null;
    ConnectivityService.instance.localInterfacesForTesting = null;
  });

  // ------------------------------------------------------------
  // Scripting helpers
  // ------------------------------------------------------------

  /// The saved laptop address answers a healthy J-Cloud laptop.
  void lanHealthy({String host = _laptopHost}) =>
      client.ok(_healthPath, _laptopHealth, host);

  /// The saved laptop address is unreachable. The failure is replayed, so
  /// this models a LAN that STAYS down rather than a single bad packet.
  void lanDown({String host = _laptopHost}) => client.fail(
        _healthPath,
        const SocketException('LAN unreachable'),
        host,
      );

  /// Premium backend answers for the subscription gate.
  void subscriptionPremium() =>
      client.ok(_statusPath, _activeSubscription, _onlineHost);

  /// Locked backend: remote access is not permitted.
  void subscriptionLocked() =>
      client.ok(_statusPath, _lockedSubscription, _onlineHost);

  /// The relay tunnel opens at [_relayBase] and answers health, and the
  /// online backend lists the laptop.
  void relayAvailable() {
    RelayService.ensureRelayBaseUrlForTesting = () async {
      relayEnsures++;
      return _relayBase;
    };
    client.ok(_healthPath, _laptopHealth, _relayHost);
    client.ok(_devicesPath, _devicesResponse, _onlineHost);
  }

  /// Drives the production remote path: LAN down, Premium, relay healthy.
  Future<void> connectViaRelay() async {
    relayAvailable();
    subscriptionPremium();

    expect(await ApiService.resolveActiveUrl(), isTrue);
    expect(ApiService.connectionMode, 'remote');
    expect(ApiService.baseUrl, _relayBase);
  }

  group('LAN recovery and transient failure handling', () {
    testWidgets(
      '1. LAN succeeds initially; a temporary probe failure occurs; '
      'LAN recovers; final mode is local.',
      (WidgetTester tester) async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'online-access-token',
          localToken: 'local-token-1',
        );

        // Initial resolution: the saved LAN address answers healthy.
        lanHealthy();

        expect(await ApiService.resolveActiveUrl(), isTrue);
        expect(ApiService.connectionMode, 'local');
        expect(ApiService.baseUrl, _laptopBase);
        expect(ApiService.connectionType, 'LAN');

        // A transient probe failure: the FIRST health check fails and the
        // retry succeeds, so resolveActiveUrl() keeps the LAN connection
        // instead of abandoning it after one bad packet.
        lanDown();
        lanHealthy();

        expect(await ApiService.resolveActiveUrl(), isTrue);
        expect(ApiService.connectionMode, 'local');
        expect(ApiService.baseUrl, _laptopBase);
        expect(ApiService.isConnected, isTrue);
        expect(ApiService.isOffline, isFalse);
      },
    );

    testWidgets(
      '2. LAN is unavailable; Relay succeeds; LAN later recovers; '
      'application switches from Relay to LAN.',
      (WidgetTester tester) async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'online-access-token',
          localToken: 'local-token-1',
        );

        // LAN is down (both the probe and its retry fail), Premium is
        // active and the relay is healthy → the phone goes remote.
        lanDown();
        await connectViaRelay();

        expect(ApiService.isConnected, isTrue);
        expect(ApiService.connectionType, 'RELAY');
        expect(relayShutdowns, 0, reason: 'the relay is in use');

        // The hotspot and laptop come back: the saved LAN address answers.
        lanHealthy();

        expect(await ApiService.probeSavedLanAddress(), isTrue);

        expect(ApiService.connectionMode, 'local');
        expect(ApiService.baseUrl, _laptopBase);
        expect(ApiService.connectionType, 'LAN');
        expect(ApiService.isConnected, isTrue);
        expect(ApiService.isOffline, isFalse);
        expect(relayShutdowns, 1);
        // Torn down only once LAN was established AND selected.
        expect(relayShutdownModes, <String>['local']);
      },
    );

    testWidgets(
      '3. LAN remains unavailable while Relay is healthy; '
      'application stays on Relay.',
      (WidgetTester tester) async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'online-access-token',
          localToken: 'local-token-1',
        );

        // LAN unreachable (every probe fails), Premium active and the
        // relay healthy → the phone goes remote through the relay.
        lanDown();
        await connectViaRelay();

        expect(ApiService.connectionType, 'RELAY');
        expect(relayEnsures, 1, reason: 'the relay tunnel was opened once');

        // The hotspot stays off: each periodic LAN probe fails again.
        for (var i = 0; i < 3; i++) {
          expect(await ApiService.probeSavedLanAddress(), isFalse);
        }

        // Relay is untouched: same address, same mode, still connected,
        // and the tunnel was neither reopened nor torn down.
        expect(ApiService.connectionMode, 'remote');
        expect(ApiService.baseUrl, _relayBase);
        expect(ApiService.connectionType, 'RELAY');
        expect(ApiService.isConnected, isTrue);
        expect(ApiService.isOffline, isFalse);
        expect(relayEnsures, 1);
        expect(relayShutdowns, 0);
      },
    );

    testWidgets(
      '4. LAN remains unavailable and remote access is not permitted; '
      'application reports offline.',
      (WidgetTester tester) async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'online-access-token',
          localToken: 'local-token-1',
        );

        // LAN down and the plan is Locked, so remote access is refused.
        lanDown();
        subscriptionLocked();

        expect(await ApiService.resolveActiveUrl(), isFalse);

        expect(ApiService.connectionMode, 'offline');
        expect(ApiService.connectionType, 'OFFLINE');
        expect(ApiService.isConnected, isFalse);
        expect(ApiService.isOffline, isTrue);
        // The Premium gate meant no relay session was ever opened.
        expect(relayEnsures, 0);
        expect(relayShutdowns, 0);
        // A recovery probe cannot resurrect the connection on its own.
        expect(await ApiService.probeSavedLanAddress(), isFalse);
        expect(ApiService.connectionMode, 'offline');
      },
    );

    testWidgets(
      '5. Relay is shut down after a successful return to LAN.',
      (WidgetTester tester) async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'online-access-token',
          localToken: 'local-token-1',
        );

        // LAN down → the relay carries the connection.
        lanDown();
        await connectViaRelay();

        expect(relayShutdowns, 0, reason: 'the relay is still serving');

        // LAN comes back: the recovery probe must establish LAN first and
        // only then tear the relay down, so the shutdown is observed while
        // the active mode is already 'local'.
        lanHealthy();

        expect(await ApiService.probeSavedLanAddress(), isTrue);

        expect(ApiService.connectionMode, 'local');
        expect(ApiService.baseUrl, _laptopBase);
        expect(relayShutdowns, 1);
        expect(relayShutdownModes, <String>['local']);
        expect(ApiService.isConnected, isTrue);
        expect(ApiService.isOffline, isFalse);
      },
    );

    testWidgets(
      '6. An unsuccessful LAN recovery probe does not disrupt '
      'a healthy relay connection.',
      (WidgetTester tester) async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'online-access-token',
          localToken: 'local-token-1',
        );

        // The relay is up and healthy.
        lanDown();
        await connectViaRelay();

        final relayBaseBefore = ApiService.baseUrl;
        final relayAddressBefore = ApiService.remoteAddress;

        // A failed recovery probe - one bad packet while the hotspot is
        // coming up - must not knock the healthy relay over or reopen it.
        expect(await ApiService.probeSavedLanAddress(), isFalse);

        expect(ApiService.baseUrl, relayBaseBefore);
        expect(ApiService.remoteAddress, relayAddressBefore);
        expect(ApiService.connectionMode, 'remote');
        expect(ApiService.connectionType, 'RELAY');
        expect(ApiService.isConnected, isTrue);
        expect(ApiService.isOffline, isFalse);
        expect(relayShutdowns, 0);
        expect(relayEnsures, 1, reason: 'the tunnel was not reopened');
      },
    );
  });

  group('Resolution lock (concurrent call protection)', () {
    testWidgets(
      '7. Two simultaneous resolution requests do not produce '
      'inconsistent connection state.',
      (WidgetTester tester) async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'online-access-token',
          localToken: 'local-token-1',
        );

        // One healthy LAN answer, two simultaneous requests.
        lanHealthy();

        final results = await Future.wait(<Future<bool>>[
          ApiService.resolveActiveUrl(),
          ApiService.resolveActiveUrl(),
        ]);

        // Both callers get the same successful result.
        expect(results, <bool>[true, true]);
        // Only ONE resolution actually ran: the shared lock made the
        // second caller observe the flight already in progress instead of
        // racing it and overwriting the state afterwards.
        expect(client.callsTo(_healthPath, host: _laptopHost), 1);

        // State is consistent.
        expect(ApiService.connectionMode, 'local');
        expect(ApiService.baseUrl, _laptopBase);
        expect(ApiService.connectionType, 'LAN');
        expect(ApiService.isConnected, isTrue);
        expect(ApiService.isOffline, isFalse);
      },
    );

    testWidgets(
      '8. waitForLaptopRestart() cannot race against another active resolution.',
      (WidgetTester tester) async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'online-access-token',
          localToken: 'local-token-1',
        );

        // Start from the stale cold-start address; the resolution below is
        // about to replace it with the saved laptop address.
        ApiService.setBaseUrlsForTesting(laptop: 'http://127.0.0.1:8000');
        lanHealthy();

        final resolveFuture = ApiService.resolveActiveUrl();

        final restartResult = await ApiService.waitForLaptopRestart(
          timeout: const Duration(seconds: 5),
          interval: const Duration(milliseconds: 100),
        );

        expect(await resolveFuture, isTrue);

        // The poller waited for the in-flight resolution instead of
        // judging - and then re-judging - the address it was about to
        // replace: nothing was ever sent to the stale address.
        expect(client.callsToHost(_offlineDefaultHost), 0);

        expect(restartResult, isTrue);
        expect(ApiService.connectionMode, 'local');
        expect(ApiService.baseUrl, _laptopBase);
        expect(ApiService.isConnected, isTrue);
      },
    );
  });

  group('Quick Tunnel and manual connection selection', () {
    testWidgets(
      '10. Quick Tunnel and manual connection selection retain '
          'their existing behaviour.',
      (WidgetTester tester) async {
        ApiService.setAuthStateForTesting(
          onlineToken: 'online-access-token',
          localToken: 'local-token-1',
        );

        // (a) A manual LAN selection still lands on the saved address.
        lanHealthy();

        await ApiService.selectConnectionMethod(ConnectionMethod.lan);

        expect(ApiService.connectionMode, 'local');
        expect(ApiService.baseUrl, _laptopBase);
        expect(ApiService.connectionType, 'LAN');
        expect(ApiService.isConnected, isTrue);

        // (b) A manual Relay selection still opens the relay proxy.
        relayAvailable();

        await ApiService.selectConnectionMethod(ConnectionMethod.relay);

        expect(ApiService.connectionMode, 'remote');
        expect(ApiService.baseUrl, _relayBase);
        expect(ApiService.connectionType, 'RELAY');
        expect(relayEnsures, 1);
        expect(relayShutdowns, 0);

        // (c) A manual Quick Tunnel selection still uses the tunnel URL
        // when no relay session can be opened.
        RelayService.ensureRelayBaseUrlForTesting = () async => null;
        client.ok(_healthPath, _laptopHealth, _tunnelHost);

        await ApiService.selectConnectionMethod(ConnectionMethod.quickTunnel);

        expect(ApiService.connectionMode, 'remote');
        expect(ApiService.baseUrl, _tunnelBase);
        expect(ApiService.connectionType, 'QUICK TUNNEL');
        expect(ApiService.isConnected, isTrue);
      },
    );
  });
}

