// test/connection_state_consistency_test.dart
//
// The HomeTab connection card and the manual connection tiles used to derive
// their state from two different places:
//
//   * the card read ApiService.connectionMode / connectionType live, and
//   * each tile read a per-method ValueNotifier that was only written on a
//     connect attempt, so it stayed green after the link dropped and turned
//     red when a re-tap of the live transport failed.
//
// These tests pin one source of truth: ApiService decides which transport is
// active, the card and the tiles both read that decision, and a transition
// notifies both. No database, no real network.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/home_tab.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/connectivity_service.dart';
import 'package:my_cloud_app/services/relay_service.dart';

import 'support/fake_secure_storage.dart';

const String _tunnelBase = 'https://tunnel.test';
const String _laptopBase = 'http://127.0.0.1:8000';

/// Scripted laptop + online backend for HomeTab and the manual attempts.
class _Backend {
  bool tunnelUp = true;

  http.Client get client => MockClient((http.Request request) async {
        final path = request.url.path;

        if (path == '/api/v1/devices') {
          return http.Response(
            jsonEncode(<String, dynamic>{
              'devices': <Map<String, dynamic>>[
                <String, dynamic>{'id': 'laptop-1', 'tunnel_url': _tunnelBase},
              ],
            }),
            200,
            headers: _json,
          );
        }

        if (path == '/api/v1/subscriptions/status') {
          return http.Response(
            jsonEncode(<String, dynamic>{'plan': 'Premium', 'status': 'active'}),
            200,
            headers: _json,
          );
        }

        if (path == '/api/v1/health') {
          if (!tunnelUp) {
            throw const SocketException('tunnel gone');
          }

          return http.Response(
            jsonEncode(<String, dynamic>{'service': 'j-cloud-laptop'}),
            200,
            headers: _json,
          );
        }

        if (path == '/api/v1/storage') {
          return http.Response(
            jsonEncode(<String, dynamic>{'used_gb': 1.0, 'total_gb': 10.0}),
            200,
            headers: _json,
          );
        }

        if (path == '/api/v1/files/recent') {
          return http.Response(
            jsonEncode(<String, dynamic>{'items': <dynamic>[]}),
            200,
            headers: _json,
          );
        }

        if (path == '/api/v1/system/info') {
          return http.Response(
            jsonEncode(<String, dynamic>{'cpu': 0, 'ram': 0}),
            200,
            headers: _json,
          );
        }

        return http.Response('{}', 404, headers: _json);
      });

  static const Map<String, String> _json = <String, String>{
    'content-type': 'application/json',
  };
}

Future<void> _pairAndPump(WidgetTester tester, _Backend backend) async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    'online_backend_address': 'http://online.test',
  });

  setUpSecureStorageMock();

  // No relay session in these tests: the resolver must fall through to the
  // tunnel, and LAN discovery must not race it.
  RelayService.ensureRelayBaseUrlForTesting = () async => null;
  RelayService.shutdownForTesting = () async {};
  ConnectivityService.instance.localInterfacesForTesting =
      () async => <LocalNetworkInterface>[];

  ApiService.setHttpClientForTesting(backend.client);
  ApiService.setSecureStorageForTesting(
    read: (String key) async => null,
    write: (String key, String value) async {},
    delete: (String key) async {},
  );
  ApiService.simulateColdStartForTesting();
  ApiService.setAuthStateForTesting(
    onlineToken: 'online-access-token',
    localToken: 'local-token-1',
  );
  ApiService.setBaseUrlsForTesting(laptop: _laptopBase, online: 'http://online.test');
  ApiService.setLocalAddressForTesting(null);

  await tester.pumpWidget(const MaterialApp(home: HomeTab()));
  await tester.pumpAndSettle();
}

Future<void> _connectTunnel(WidgetTester tester) async {
  await ApiService.selectConnectionMethod(ConnectionMethod.quickTunnel);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    ApiService.setConnectionModeForTesting('offline');
    ApiService.setBaseUrlForTesting(null);
    ApiService.setBaseUrlsForTesting();
    ApiService.setAuthStateForTesting();
    RelayService.ensureRelayBaseUrlForTesting = null;
    RelayService.shutdownForTesting = null;
    ConnectivityService.instance.localInterfacesForTesting = null;
  });

  group('one derivation of the active transport', () {
    test('LAN is the local mode', () {
      ApiService.setConnectionModeForTesting('local');
      ApiService.setBaseUrlForTesting(_laptopBase);

      expect(ApiService.activeConnectionMethod, ConnectionMethod.lan);
      expect(ApiService.connectionType, 'LAN');
    });

    test('an https remote base is the Quick Tunnel', () {
      ApiService.setConnectionModeForTesting('remote');
      ApiService.setBaseUrlForTesting(_tunnelBase);

      expect(ApiService.activeConnectionMethod, ConnectionMethod.quickTunnel);
      expect(ApiService.connectionType, 'QUICK TUNNEL');
    });

    test('a loopback remote base is the relay', () {
      ApiService.setConnectionModeForTesting('remote');
      ApiService.setBaseUrlForTesting('http://127.0.0.1:9090');

      expect(ApiService.activeConnectionMethod, ConnectionMethod.relay);
      expect(ApiService.connectionType, 'RELAY');
    });

    test('offline has no active transport', () {
      ApiService.setConnectionModeForTesting('offline');
      ApiService.setBaseUrlForTesting(_tunnelBase);

      expect(ApiService.activeConnectionMethod, isNull);
      expect(ApiService.connectionType, 'OFFLINE');
      expect(ApiService.isConnected, isFalse);
    });
  });

  group('the card and the tiles agree', () {
    testWidgets('after the link drops neither surface claims connected',
        (tester) async {
      final backend = _Backend();

      await _pairAndPump(tester, backend);
      await _connectTunnel(tester);

      // Card status + the connected tile.
      expect(find.text('Connected'), findsNWidgets(2));
      expect(find.text('QUICK TUNNEL'), findsOneWidget);

      backend.tunnelUp = false;
      // The card's latency probe counts as recent laptop evidence, and the
      // resolver deliberately holds "connected" while bytes are recent.
      // Clear the evidence, as a silent laptop would.
      ApiService.setLaptopEvidenceForTesting();
      await ApiService.resolveActiveUrl();
      await tester.pumpAndSettle();

      expect(ApiService.isConnected, isFalse);
      expect(find.text('Disconnected'), findsOneWidget,
          reason: 'the card must report the drop');
      expect(find.text('Connected'), findsNothing,
          reason: 'no tile may stay green after the link dropped');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a failed re-tap of the live transport keeps it green',
        (tester) async {
      final backend = _Backend();

      await _pairAndPump(tester, backend);
      await _connectTunnel(tester);

      // Already connected through the tunnel; the next probe blips.
      backend.tunnelUp = false;
      await ApiService.selectConnectionMethod(ConnectionMethod.quickTunnel);
      await tester.pumpAndSettle();

      expect(ApiService.isConnected, isTrue,
          reason: 'a failed attempt must not drop the live link');
      expect(ApiService.activeBaseUrl, _tunnelBase);
      expect(find.text('Connected'), findsNWidgets(2),
          reason: 'the live transport tile must stay green, with the card');
      expect(find.text('Failed'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the card badge follows a transport switch immediately',
        (tester) async {
      final backend = _Backend();

      await _pairAndPump(tester, backend);
      await _connectTunnel(tester);

      expect(find.text('QUICK TUNNEL'), findsOneWidget);

      // The resolver moves to LAN and the tile + badge must agree before
      // the 15 s badge poll would have run.
      ApiService.setConnectionModeForTesting('local');
      ApiService.setBaseUrlForTesting(_laptopBase);
      await tester.pump();

      expect(find.text('LAN'), findsNWidgets(2),
          reason: 'card badge and LAN tile');
      expect(find.text('QUICK TUNNEL'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
