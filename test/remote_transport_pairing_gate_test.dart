// test/remote_transport_pairing_gate_test.dart
//
// Regression suite for the two defects fixed on 2026-12-13:
//
//   1. A fresh install that was signed in but NOT paired with the laptop
//      opened a remote transport (relay session first, otherwise the
//      laptop's Quick Tunnel) and reported it as connected, because the
//      public health endpoint answers without a pairing.
//   2. Automatic priority was relay-first inside one lookup, so a relay
//      URL that failed its health probe went straight to offline instead of
//      falling back to the Quick Tunnel, and the manual Quick Tunnel tile
//      could silently connect through the relay.
//
// Everything below drives the REAL production code in
// lib/services/api_service.dart and lib/screens/connection_screen.dart.
// Only the existing seams are used: the scripted HttpPool client, the relay
// transport seams, in-memory secure storage and SharedPreferences.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/connection_screen.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/connectivity_service.dart';
import 'package:my_cloud_app/services/relay_service.dart';

import 'support/fake_secure_storage.dart';

const String _laptopBase = 'https://192.168.1.50:8443';
const String _relayBase = 'http://127.0.0.1:9090';
const String _tunnelBase = 'https://tunnel.test';
const String _onlineBase = 'http://online.test';

const String _laptopHost = '192.168.1.50';
const String _relayHost = '127.0.0.1';
const String _tunnelHost = 'tunnel.test';
const String _onlineHost = 'online.test';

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

const Map<String, dynamic> _devicesResponse = <String, dynamic>{
  'devices': <Map<String, dynamic>>[
    <String, dynamic>{'id': 'laptop-1', 'tunnel_url': _tunnelBase},
  ],
};

class _Script {
  _Script(this.response, this.host);

  final Object response;
  final String? host;
}

/// Scripted http.Client keyed by path, optionally pinned to a host. Only
/// one response per path+host is needed here, so the last response replays;
/// an unscripted path answers 404 instead of hanging.
class _ScriptedClient extends http.BaseClient {
  final List<http.Request> requests = <http.Request>[];

  final Map<String, List<_Script>> _queues = <String, List<_Script>>{};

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

  void fail(String path, Object error, [String? host]) {
    _enqueue(path, _Script(error, host));
  }

  int callsTo(String path, {String? host}) => requests
      .where((http.Request r) =>
          r.url.path == path && (host == null || r.url.host == host))
      .length;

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

    final scripted = _take(request.url.path, request.url.host);

    if (scripted != null) {
      (_last[request.url.path] ??= <String, Object>{})[request.url.host] =
          scripted.response;
    }

    final step =
        scripted?.response ?? _last[request.url.path]?[request.url.host];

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

  final Map<String, Map<String, Object>> _last =
      <String, Map<String, Object>>{};
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _ScriptedClient client;
  late int relayEnsures;
  late int relayShutdowns;
  late List<String> relayShutdownModes;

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

    ApiService.setBaseUrlsForTesting(laptop: _laptopBase, online: _onlineBase);

    relayEnsures = 0;
    relayShutdowns = 0;
    relayShutdownModes = <String>[];

    RelayService.ensureRelayBaseUrlForTesting = () async {
      relayEnsures++;
      return null;
    };

    RelayService.shutdownForTesting = () async {
      relayShutdowns++;
      relayShutdownModes.add(ApiService.connectionMode);
    };

    // No real NetworkInterface.list(): an empty list makes step 2 skip the
    // LAN sweep, exactly as the other connection suites do.
    ConnectivityService.instance.localInterfacesForTesting =
        () async => <LocalNetworkInterface>[];
  });

  tearDown(() {
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
    ApiService.setBaseUrlsForTesting();
    ApiService.setLocalAddressForTesting(null);
    ApiService.setLaptopEvidenceForTesting();
    RelayService.ensureRelayBaseUrlForTesting = null;
    RelayService.shutdownForTesting = null;
    ConnectivityService.instance.localInterfacesForTesting = null;
  });

  void relaySucceeds() {
    RelayService.ensureRelayBaseUrlForTesting = () async {
      relayEnsures++;
      return _relayBase;
    };
  }

  void tunnelAvailable() {
    client.ok(_devicesPath, _devicesResponse, _onlineHost);
    client.ok(_healthPath, _laptopHealth, _tunnelHost);
  }

  group('pairing is a precondition for remote transports', () {
    testWidgets('an unpaired phone opens no relay session and reads no tunnel',
        (WidgetTester tester) async {
      ApiService.setAuthStateForTesting(onlineToken: 'online-access-token');
      ApiService.setLocalAddressForTesting(null);

      relaySucceeds();
      tunnelAvailable();
      client.ok(_statusPath, _activeSubscription, _onlineHost);

      expect(await ApiService.resolveActiveUrl(), isFalse);

      expect(ApiService.connectionMode, 'offline');
      expect(ApiService.isOffline, isTrue);
      expect(relayEnsures, 0, reason: 'no relay session may be opened');
      expect(client.callsTo(_devicesPath), 0,
          reason: 'the tunnel URL and E2E key must not be fetched');
      expect(client.callsToHost(_tunnelHost), 0);
      expect(client.callsTo(_healthPath, host: _relayHost), 0);
      expect(ApiService.hasLaptopToken, isFalse);
    });

    testWidgets('manual Relay and Quick Tunnel are refused while unpaired',
        (WidgetTester tester) async {
      ApiService.setAuthStateForTesting(onlineToken: 'online-access-token');
      ApiService.setLocalAddressForTesting(null);

      print('DEBUG: _localToken = ${ApiService.localTokenForTesting}');
      print('DEBUG: hasLaptopToken = ${ApiService.hasLaptopToken}');

      relaySucceeds();
      tunnelAvailable();

      print('DEBUG: Before selectConnectionMethod');
      final result = ApiService.selectConnectionMethod(ConnectionMethod.relay);
      print('DEBUG: Got future: $result');
      await result;
      print('DEBUG: After selectConnectionMethod');
      print('DEBUG: _switchInProgress = ${ApiService.manualSwitchInProgress}');
      print('DEBUG: relayFailure = ${ApiService.relayFailure}');
      expect(ApiService.relayFailure, 'Pair your laptop first.');
      expect(ApiService.connectionMode, 'offline');
      expect(relayEnsures, 0);

      await ApiService.selectConnectionMethod(ConnectionMethod.quickTunnel);

      expect(ApiService.quickTunnelFailure, 'Pair your laptop first.');
      expect(ApiService.connectionMode, 'offline');
      expect(client.callsTo(_devicesPath), 0);
      expect(client.callsToHost(_tunnelHost), 0);
    });

    testWidgets('the connection screen asks to pair instead of failing',
        (WidgetTester tester) async {
      ApiService.setAuthStateForTesting(onlineToken: 'online-access-token');
      ApiService.setLocalAddressForTesting(null);

      client.ok(_statusPath, _activeSubscription, _onlineHost);
      tunnelAvailable();

      await tester.pumpWidget(
        const MaterialApp(home: ConnectionScreen()),
      );

      for (int i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }

      expect(find.text('Pair your laptop'), findsOneWidget);
      expect(find.text('Pair now'), findsOneWidget);
      expect(client.callsToHost(_tunnelHost), 0);
    });
  });

  group('LAN → relay → Quick Tunnel with fallback (paired)', () {
    testWidgets('a healthy relay is chosen and the tunnel is never probed',
        (WidgetTester tester) async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-access-token',
        localToken: 'local-token-1',
      );
      ApiService.setLocalAddressForTesting(null);

      relaySucceeds();
      client.ok(_healthPath, _laptopHealth, _relayHost);
      client.ok(_statusPath, _activeSubscription, _onlineHost);
      tunnelAvailable();

      expect(await ApiService.resolveActiveUrl(), isTrue);

      expect(ApiService.connectionMode, 'remote');
      expect(ApiService.baseUrl, _relayBase);
      expect(ApiService.connectionType, 'RELAY');
      expect(relayEnsures, 1);
      expect(client.callsToHost(_tunnelHost), 0);
      expect(client.callsTo(_devicesPath), 0);
      expect(relayShutdowns, 0);
    });

    testWidgets(
        'a relay URL that fails health falls back to the tunnel and is closed',
        (WidgetTester tester) async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-access-token',
        localToken: 'local-token-1',
      );
      ApiService.setLocalAddressForTesting(null);

      relaySucceeds();
      client.fail(
        _healthPath,
        const SocketException('relay proxy unreachable'),
        _relayHost,
      );
      client.ok(_statusPath, _activeSubscription, _onlineHost);
      tunnelAvailable();

      expect(await ApiService.resolveActiveUrl(), isTrue);

      expect(ApiService.connectionMode, 'remote');
      expect(ApiService.baseUrl, _tunnelBase);
      expect(ApiService.connectionType, 'QUICK TUNNEL');
      expect(relayShutdowns, 1,
          reason: 'the relay is not the chosen transport any more');
      expect(relayShutdownModes, <String>['remote'],
          reason: 'the relay is closed only after the tunnel was committed');
    });

    testWidgets('with no relay session the tunnel is used', (tester) async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-access-token',
        localToken: 'local-token-1',
      );
      ApiService.setLocalAddressForTesting(null);

      client.ok(_statusPath, _activeSubscription, _onlineHost);
      tunnelAvailable();

      expect(await ApiService.resolveActiveUrl(), isTrue);

      expect(ApiService.baseUrl, _tunnelBase);
      expect(ApiService.connectionType, 'QUICK TUNNEL');
      expect(relayEnsures, 1, reason: 'relay was attempted first');
      expect(relayShutdowns, 0);
    });

    testWidgets('transport is not switched while a transfer is in flight',
        (WidgetTester tester) async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-access-token',
        localToken: 'local-token-1',
      );
      ApiService.setLocalAddressForTesting(null);
      ApiService.setLaptopEvidenceForTesting(transfersInFlight: 1);

      relaySucceeds();
      client.fail(
        _healthPath,
        const SocketException('relay proxy unreachable'),
        _relayHost,
      );
      client.ok(_statusPath, _activeSubscription, _onlineHost);
      tunnelAvailable();

      await ApiService.resolveActiveUrl();

      expect(client.callsToHost(_tunnelHost), 0,
          reason: 'do not move an in-flight transfer to another transport');
      expect(ApiService.baseUrl, isNot(_tunnelBase));
      expect(relayShutdowns, 0);
    });

    testWidgets('manual Quick Tunnel never silently uses the relay',
        (WidgetTester tester) async {
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-access-token',
        localToken: 'local-token-1',
      );
      ApiService.setLocalAddressForTesting(null);

      relaySucceeds();
      tunnelAvailable();

      await ApiService.selectConnectionMethod(ConnectionMethod.quickTunnel);

      expect(ApiService.connectionMode, 'remote');
      expect(ApiService.baseUrl, _tunnelBase);
      expect(ApiService.connectionType, 'QUICK TUNNEL');
      expect(relayEnsures, 0,
          reason: 'the Quick Tunnel tile must not open a relay session');
    });
  });

  group('a failed manual tile says why', () {
    void paired() {
      ApiService.setAuthStateForTesting(
        onlineToken: 'online-access-token',
        localToken: 'local-token-1',
      );
      ApiService.setLocalAddressForTesting(null);
    }

    testWidgets('Quick Tunnel with no published address names the address',
        (tester) async {
      paired();
      client.ok(
        _devicesPath,
        <String, dynamic>{'devices': <Map<String, dynamic>>[]},
        _onlineHost,
      );

      await ApiService.selectConnectionMethod(ConnectionMethod.quickTunnel);

      expect(ApiService.quickTunnelFailure, isNotNull,
          reason: 'the tile must not show a bare Failed');
      expect(ApiService.quickTunnelFailure, contains('secondary remote address'));
      expect(ApiService.connectionMode, 'offline');
    });

    testWidgets('Quick Tunnel that does not answer says it did not answer',
        (tester) async {
      paired();
      client.ok(_devicesPath, _devicesResponse, _onlineHost);
      client.fail(
        _healthPath,
        const SocketException('tunnel unreachable'),
        _tunnelHost,
      );

      await ApiService.selectConnectionMethod(ConnectionMethod.quickTunnel);

      expect(ApiService.quickTunnelFailure, isNotNull);
      expect(ApiService.quickTunnelFailure, contains('secondary remote did not answer'));
      expect(ApiService.connectionMode, 'offline');
    });

    testWidgets('Relay with no session names the missing relay connection',
        (tester) async {
      paired();

      await ApiService.selectConnectionMethod(ConnectionMethod.relay);

      expect(relayEnsures, 1, reason: 'the relay tile did try');
      expect(ApiService.relayFailure, isNotNull,
          reason: 'the tile must not show a bare Failed');
      expect(ApiService.relayFailure, contains('remote connection'));
      expect(ApiService.connectionMode, 'offline');
    });

    testWidgets('Relay that does not answer says it did not answer',
        (tester) async {
      paired();
      relaySucceeds();
      client.fail(
        _healthPath,
        const SocketException('relay proxy unreachable'),
        _relayHost,
      );

      await ApiService.selectConnectionMethod(ConnectionMethod.relay);

      expect(ApiService.relayFailure, isNotNull);
      expect(ApiService.relayFailure, contains('primary remote did not answer'));
      expect(ApiService.connectionMode, 'offline');
    });
  });
}
