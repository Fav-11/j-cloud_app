// test/connectivity_service_test.dart
//
// Focused regression tests for ConnectivityService.hasLocalNetworkInterface().
//
// These prove the hotspot LAN-discovery fix: an interface such as `ap0` with a
// usable IPv4 address gates the LAN sweep on, while cellular-only interfaces
// (`ccmni*`, `rmnet*`) gate it off — regardless of what connectivity_plus
// reports as the default internet transport.
//
// Only the existing testing seam (localInterfacesForTesting) is used; no
// production logic is duplicated and no new dependencies are introduced.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:my_cloud_app/services/connectivity_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ConnectivityService service;

  setUp(() {
    service = ConnectivityService.instance;

    // Clear all testing seams so each test starts clean.
    service.onWifiOverrideForTesting = null;
    service.localInterfacesForTesting = null;
  });

  tearDown(() {
    service.onWifiOverrideForTesting = null;
    service.localInterfacesForTesting = null;
  });

  /// Builds a LocalNetworkInterface with the given name and IPv4 addresses.
  LocalNetworkInterface iface(String name, List<String> addresses) {
    return LocalNetworkInterface(
      name,
      addresses
          .map((a) => InternetAddress(a, type: InternetAddressType.IPv4))
          .toList(),
    );
  }

  group('hasLocalNetworkInterface', () {
    testWidgets(
      'returns true for an ap0-style hotspot interface with IPv4 while the '
      'default transport is cellular',
      (WidgetTester tester) async {
        service.localInterfacesForTesting = () async => <LocalNetworkInterface>[
          iface('ccmni1', ['10.78.18.115']), // cellular — default transport
          iface('ap0', ['10.17.61.251']), // hotspot — local network
        ];

        expect(await service.hasLocalNetworkInterface(), isTrue);
      },
    );

    testWidgets(
      'returns true for a wlan0 interface with IPv4',
      (WidgetTester tester) async {
        service.localInterfacesForTesting = () async => <LocalNetworkInterface>[
          iface('wlan0', ['192.168.1.50']),
        ];

        expect(await service.hasLocalNetworkInterface(), isTrue);
      },
    );

    testWidgets(
      'returns true for an eth interface with IPv4',
      (WidgetTester tester) async {
        service.localInterfacesForTesting = () async => <LocalNetworkInterface>[
          iface('eth0', ['192.168.1.10']),
        ];

        expect(await service.hasLocalNetworkInterface(), isTrue);
      },
    );

    testWidgets(
      'returns false when only cellular interfaces (ccmni, rmnet) are present',
      (WidgetTester tester) async {
        service.localInterfacesForTesting = () async => <LocalNetworkInterface>[
          iface('ccmni1', ['10.78.18.115']),
          iface('rmnet0', ['100.115.92.3']),
        ];

        expect(await service.hasLocalNetworkInterface(), isFalse);
      },
    );

    testWidgets(
      'returns false when there are no usable interfaces',
      (WidgetTester tester) async {
        service.localInterfacesForTesting = () async => <LocalNetworkInterface>[];

        expect(await service.hasLocalNetworkInterface(), isFalse);
      },
    );

    testWidgets(
      'does not report an interface that exists but has no usable IPv4 address',
      (WidgetTester tester) async {
        service.localInterfacesForTesting = () async => <LocalNetworkInterface>[
          LocalNetworkInterface('ap0', <InternetAddress>[]),
        ];

        expect(await service.hasLocalNetworkInterface(), isFalse);
      },
    );

    testWidgets(
      'excludes loopback addresses even on a local-network interface',
      (WidgetTester tester) async {
        service.localInterfacesForTesting = () async => <LocalNetworkInterface>[
          iface('wlan0', ['127.0.0.1']),
        ];

        expect(await service.hasLocalNetworkInterface(), isFalse);
      },
    );

    testWidgets(
      'respects onWifiOverrideForTesting deterministically',
      (WidgetTester tester) async {
        // With no interfaces at all but the seam set to true, it returns true.
        service.localInterfacesForTesting = () async => <LocalNetworkInterface>[];
        service.onWifiOverrideForTesting = true;

        expect(await service.hasLocalNetworkInterface(), isTrue);

        // With a hotspot interface present but the seam set to false, it returns false.
        service.localInterfacesForTesting = () async => <LocalNetworkInterface>[
          iface('ap0', ['10.17.61.251']),
        ];
        service.onWifiOverrideForTesting = false;

        expect(await service.hasLocalNetworkInterface(), isFalse);
      },
    );

  });
}
