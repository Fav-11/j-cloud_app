// continue_offline_test.dart
//
// Task C: when the laptop is unreachable, "Continue Offline" must enter
// RootShell, RootShell must show its persistent laptop-offline banner,
// and the signed-in account surfaces (the Settings tab) must stay
// reachable.
//
// Production decision logic runs: ConnectionScreen._connectAutomatically,
// ApiService.resolveActiveUrl (local health probe fails, LAN discovery is
// gated off through the existing ConnectivityService seam, remote branch
// finds no laptop) and the real RootShell. Only existing test seams are
// used.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/screens/connection_screen.dart';
import 'package:my_cloud_app/screens/pairing_screen.dart';
import 'package:my_cloud_app/screens/root_shell.dart';
import 'package:my_cloud_app/screens/settings_tab.dart';
import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/connectivity_service.dart';
import 'package:my_cloud_app/services/laptop_trust.dart';

import 'support/fake_secure_storage.dart';

const String _laptopBase = 'https://192.168.1.50:8443';
const String _onlineBase = 'http://online.test';

const String _statusPath = '/api/v1/subscriptions/status';
const String _healthPath = '/api/v1/health';

/// 64 hex characters - the shape LaptopTrust stores.
final String _pin = List<String>.filled(32, 'ab').join();

const Map<String, String> _jsonHeaders = <String, String>{
  'content-type': 'application/json',
};

/// Scripted client: the account answers, the laptop never does, and any
/// unscripted path is a 404 so nothing can hang.
class _OfflineClient extends http.BaseClient {
  final List<http.Request> requests = <http.Request>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);

    final path = request.url.path;
    if (path == _statusPath) {
      final body = jsonEncode(<String, dynamic>{
        'plan': 'Premium',
        'status': 'active',
      });
      return http.StreamedResponse(
        Stream<List<int>>.fromIterable(<List<int>>[utf8.encode(body)]),
        200,
        headers: _jsonHeaders,
        request: request,
      );
    }

    if (path == _healthPath) {
      // The laptop is off: every health attempt fails.
      throw const SocketException('simulated laptop offline');
    }

    return http.StreamedResponse(
      const Stream<List<int>>.empty(),
      404,
      headers: _jsonHeaders,
      request: request,
    );
  }

  int callsTo(String path) =>
      requests.where((http.Request r) => r.url.path == path).length;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _OfflineClient client;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'saved_local_address': _laptopBase,
      'online_backend_address': _onlineBase,
    });

    setUpSecureStorageMock();

    client = _OfflineClient();

    // A paired laptop, so init() keeps the saved https address.
    await LaptopTrust.savePin(_pin);

    // No usable local interface: resolveActiveUrl must not start a LAN
    // sweep when there is nothing to sweep.
    ConnectivityService.instance.localInterfacesForTesting =
        () async => <LocalNetworkInterface>[];

    ApiService.resetRenewalStateForTesting();
    ApiService.setSecureStorageForTesting(
      read: (String key) async => null,
      write: (String key, String value) async {},
      delete: (String key) async {},
    );
    ApiService.setHttpClientForTesting(client);

    await ApiService.init();

    // init() restores tokens from (empty) storage, so seed the signed-in
    // state afterwards, exactly as the existing connection tests do.
    ApiService.setAuthStateForTesting(
      onlineToken: 'online-access-token',
      localToken: 'local-token-1',
    );
  });

  tearDown(() {
    ConnectivityService.instance.localInterfacesForTesting = null;
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
  });

  Future<void> pumpConnectionScreen(WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: ConnectionScreen()),
    );

    // Let the account check, the two failed health probes and the
    // remote branch complete.
    for (int i = 0; i < 16; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('Continue Offline enters RootShell and keeps the account reachable',
      (WidgetTester tester) async {
    await pumpConnectionScreen(tester);

    expect(ApiService.isOffline, isTrue);
    expect(find.text('Your laptop server is offline'), findsOneWidget);
    expect(find.text('Continue Offline'), findsOneWidget);
    expect(client.callsTo(_healthPath), greaterThanOrEqualTo(2),
        reason: 'the saved local address was probed and failed');

    await tester.tap(find.text('Continue Offline'));

    // Route replacement, its transition, and the frame that disposes the
    // replaced ConnectionScreen route.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(RootShell), findsOneWidget);
    expect(find.byType(ConnectionScreen), findsNothing);
    expect(
      find.textContaining('Laptop offline'),
      findsOneWidget,
      reason: 'the laptop-offline state must be represented in RootShell',
    );

    // Signed-in account navigation remains available: every destination is
    // in the capsule bar (an icon above a visible label), and Settings
    // opens the real SettingsTab.
    expect(find.byKey(const ValueKey('root_nav_Home')), findsOneWidget);
    expect(find.byKey(const ValueKey('root_nav_Files')), findsOneWidget);
    expect(find.byKey(const ValueKey('root_nav_Transfers')), findsOneWidget);
    expect(find.byKey(const ValueKey('root_nav_Settings')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('root_nav_Settings')));
    await tester.pump(const Duration(milliseconds: 400));
    // Let SettingsTab's quiet-phase spinner and first loads run.
    await tester.pump(const Duration(milliseconds: 1200));

    expect(find.byType(SettingsTab), findsOneWidget,
        reason: 'the signed-in account tab must still open offline');
    expect(
      find.descendant(
        of: find.byType(SettingsTab),
        matching: find.text('Settings'),
      ),
      findsOneWidget,
      reason: 'the Settings app bar is present',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'the laptop-offline failure state stays reachable in landscape',
    (WidgetTester tester) async {
      // Package D app defect 3: every failure state is a column of
      // fixed-height rows (64 px icon + texts + 52 px actions) that
      // Center() kept vertically centred. In the device's landscape
      // orientation that column needs more height than the viewport
      // provides, so it overflowed symmetrically by 66 px and pushed
      // "Continue Offline" and "Pair anyway" off both edges.
      //
      // The scroll wrapper is what keeps them reachable, so this test
      // fails if that wrapper is removed.
      tester.view.physicalSize = const Size(2400, 1080);
      tester.view.devicePixelRatio = 3.0;

      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await pumpConnectionScreen(tester);

      expect(find.text('Your laptop server is offline'), findsOneWidget);
      expect(find.text('Continue Offline'), findsOneWidget);
      expect(find.text('Try Again'), findsOneWidget);
      expect(find.text('Pair anyway'), findsOneWidget);

      expect(
        tester.takeException(),
        isNull,
        reason: 'a landscape viewport must not overflow the failure column',
      );

      // "Pair anyway" starts below the fold, so the state must scroll
      // for it to be reachable at all.
      await tester.drag(
        find.byType(SingleChildScrollView).first,
        const Offset(0, -400),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Pair anyway'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(
        find.byType(PairDeviceScreen),
        findsOneWidget,
        reason: 'an off-screen action must still open pairing',
      );
      expect(tester.takeException(), isNull);
    },
  );
}
