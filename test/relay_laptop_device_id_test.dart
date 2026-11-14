// test/relay_laptop_device_id_test.dart
//
// Regression tests for RelayService._findLaptopDeviceId(): it must return
// the account's explicitly paired laptop device id, verify that id is still
// active in the online device list, and never fall back to another laptop.
//
// The production path under test is RelayService.findLaptopDeviceIdForTesting,
// which runs _findLaptopDeviceId against a scripted devices-list transport.

import 'dart:async';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_cloud_app/services/api_service.dart';
import 'package:my_cloud_app/services/paired_laptop_device_id.dart';
import 'package:my_cloud_app/services/relay_service.dart';

const String _onlineBase = 'http://online.test';

const String _devicesPath = '/api/v1/devices';

/// Sets the account id that currentAccountId() returns, without a JWT.
Future<void> seedAccountId(String accountId) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString('last_signed_in_online_user_id', accountId);
}

/// Saves a paired laptop id for an account via PairedLaptopDeviceId.
Future<void> seedPairedLaptop(String accountId, String deviceId) async {
  await PairedLaptopDeviceId.save(accountId, deviceId);
}

/// Builds a devices-list response body.
Map<String, dynamic> devicesBody(List<Map<String, dynamic>> devices) =>
    <String, dynamic>{'devices': devices};

/// Scripted GET /api/v1/devices transport. Each call appends the token so
/// tests can assert which token was used.
class _DevicesTransport {
  final List<String> tokens = <String>[];

  final List<Object> _queue = <Object>[];

  void enqueue(Object step) => _queue.add(step);

  /// A successful device list.
  void ok(List<Map<String, dynamic>> devices, {int status = 200}) {
    _queue.add(http.Response(
      jsonEncode(devicesBody(devices)),
      status,
      headers: const <String, String>{'content-type': 'application/json'},
    ));
  }

  /// A network failure (returns null from _sendOnline).
  void fail(Object error) => _queue.add(error);

  /// A non-200 HTTP response.
  void status(int code, [String body = '{}']) {
    _queue.add(http.Response(
      body,
      code,
      headers: const <String, String>{'content-type': 'application/json'},
    ));
  }

  /// Malformed JSON body.
  void malformed() => _queue.add(http.Response('not json', 200));

  /// devices is not a list.
  void devicesNotList() {
    _queue.add(http.Response(
      jsonEncode(<String, dynamic>{'devices': 'not-a-list'}),
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    ));
  }

  /// Not a map at all.
  void notMap() {
    _queue.add(http.Response(
      jsonEncode(<dynamic>[1, 2, 3]),
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    ));
  }

  Future<http.Response?> call(String token, String path) async {
    tokens.add(token);

    if (path != _devicesPath) {
      return http.Response('{}', 404);
    }

    if (_queue.isEmpty) {
      return http.Response('{}', 404);
    }

    final step = _queue.removeAt(0);

    if (step is Exception) throw step;
    if (step is Error) throw step;

    return step as http.Response;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _DevicesTransport transport;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    ApiService.simulateColdStartForTesting();
    ApiService.setBaseUrlsForTesting(online: _onlineBase);

    transport = _DevicesTransport();
  });

  tearDown(() {
    ApiService.setBaseUrlsForTesting();
    ApiService.setAuthStateForTesting();
    ApiService.resetRenewalStateForTesting();
  });

  // ---------------------------------------------------------------
  // 9. Returns the saved ID when it exists and has active status.
  // ---------------------------------------------------------------

  test('returns the saved id when it is active', () async {
    await seedAccountId('account-1');
    await seedPairedLaptop('account-1', 'laptop-active');

    transport.ok(<Map<String, dynamic>>[
      <String, dynamic>{'device_id': 'laptop-active', 'status': 'active'},
      <String, dynamic>{'device_id': 'laptop-other', 'status': 'active'},
    ]);

    final result = await RelayService.findLaptopDeviceIdForTesting(
      'token-1',
      get: transport.call,
    );

    expect(result, 'laptop-active');
    expect(transport.tokens, ['token-1']);
  });

  // ---------------------------------------------------------------
  // 10. Returns null if no paired ID is saved.
  // ---------------------------------------------------------------

  test('returns null when no paired id is saved', () async {
    await seedAccountId('account-1');
    // Nothing saved for account-1.

    transport.ok(<Map<String, dynamic>>[
      <String, dynamic>{'device_id': 'laptop-active', 'status': 'active'},
    ]);

    final result = await RelayService.findLaptopDeviceIdForTesting(
      'token-1',
      get: transport.call,
    );

    expect(result, isNull);
  });

  // ---------------------------------------------------------------
  // 11. Returns null if the saved ID is missing from the online device list.
  // ---------------------------------------------------------------

  test('returns null when saved id is not in the device list', () async {
    await seedAccountId('account-1');
    await seedPairedLaptop('account-1', 'laptop-missing');

    transport.ok(<Map<String, dynamic>>[
      <String, dynamic>{'device_id': 'laptop-active', 'status': 'active'},
    ]);

    final result = await RelayService.findLaptopDeviceIdForTesting(
      'token-1',
      get: transport.call,
    );

    expect(result, isNull);
  });

  // ---------------------------------------------------------------
  // 12. Returns null if the saved ID has revoked status.
  // ---------------------------------------------------------------

  test('returns null when saved id has revoked status', () async {
    await seedAccountId('account-1');
    await seedPairedLaptop('account-1', 'laptop-revoked');

    transport.ok(<Map<String, dynamic>>[
      <String, dynamic>{'device_id': 'laptop-revoked', 'status': 'revoked'},
    ]);

    final result = await RelayService.findLaptopDeviceIdForTesting(
      'token-1',
      get: transport.call,
    );

    expect(result, isNull);
  });

  // ---------------------------------------------------------------
  // 13. Returns null if the saved ID has inactive or another non-active status.
  // ---------------------------------------------------------------

  for (final String status in <String>['inactive', 'offline', 'pending', '']) {
    test('returns null when saved id status is $status', () async {
      await seedAccountId('account-1');
      await seedPairedLaptop('account-1', 'laptop-inactive');

      transport.ok(<Map<String, dynamic>>[
        <String, dynamic>{'device_id': 'laptop-inactive', 'status': status},
      ]);

      final result = await RelayService.findLaptopDeviceIdForTesting(
        'token-1',
        get: transport.call,
      );

      expect(result, isNull);
    });
  }

  // ---------------------------------------------------------------
  // 14. Never falls back to the first non-phone device.
  // ---------------------------------------------------------------

  test('never falls back to another device when saved id is inactive', () async {
    await seedAccountId('account-1');
    await seedPairedLaptop('account-1', 'laptop-inactive');

    transport.ok(<Map<String, dynamic>>[
      <String, dynamic>{'device_id': 'laptop-inactive', 'status': 'inactive'},
      <String, dynamic>{'device_id': 'laptop-other', 'status': 'active'},
    ]);

    final result = await RelayService.findLaptopDeviceIdForTesting(
      'token-1',
      get: transport.call,
    );

    // Must not return laptop-other even though it is active.
    expect(result, isNull);
  });

  // ---------------------------------------------------------------
  // 15. Does not accept a different laptop merely because it belongs to
  //     the same account.
  // ---------------------------------------------------------------

  test('does not accept a different laptop from the same account', () async {
    await seedAccountId('account-1');
    await seedPairedLaptop('account-1', 'laptop-saved');

    // The online list has a different active laptop for this account,
    // but it is not the saved id.
    transport.ok(<Map<String, dynamic>>[
      <String, dynamic>{'device_id': 'laptop-saved', 'status': 'revoked'},
      <String, dynamic>{'device_id': 'laptop-other', 'status': 'active'},
    ]);

    final result = await RelayService.findLaptopDeviceIdForTesting(
      'token-1',
      get: transport.call,
    );

    expect(result, isNull);
  });

  // ---------------------------------------------------------------
  // 16. Handles online API errors without selecting another laptop.
  // ---------------------------------------------------------------

  for (final Object failure in <Object>[
    http.Response('{}', 500),
    http.Response('{}', 429),
    http.Response('{}', 503),
    TimeoutException('slow'),
  ]) {
    final String label = failure is http.Response
        ? 'HTTP ${failure.statusCode}'
        : failure.runtimeType.toString();

    test('$label returns null without selecting another laptop', () async {
      await seedAccountId('account-1');
      await seedPairedLaptop('account-1', 'laptop-active');

      if (failure is http.Response) {
        transport.status(failure.statusCode);
      } else {
        transport.fail(failure);
      }

      final result = await RelayService.findLaptopDeviceIdForTesting(
        'token-1',
        get: transport.call,
      );

      expect(result, isNull);
    });
  }

  // ---------------------------------------------------------------
  // 17. Handles malformed device-list responses safely.
  // ---------------------------------------------------------------

  test('malformed json returns null', () async {
    await seedAccountId('account-1');
    await seedPairedLaptop('account-1', 'laptop-active');

    transport.malformed();

    final result = await RelayService.findLaptopDeviceIdForTesting(
      'token-1',
      get: transport.call,
    );

    expect(result, isNull);
  });

  test('devices not a list returns null', () async {
    await seedAccountId('account-1');
    await seedPairedLaptop('account-1', 'laptop-active');

    transport.devicesNotList();

    final result = await RelayService.findLaptopDeviceIdForTesting(
      'token-1',
      get: transport.call,
    );

    expect(result, isNull);
  });

  test('response body is not a map returns null', () async {
    await seedAccountId('account-1');
    await seedPairedLaptop('account-1', 'laptop-active');

    transport.notMap();

    final result = await RelayService.findLaptopDeviceIdForTesting(
      'token-1',
      get: transport.call,
    );

    expect(result, isNull);
  });

  test('non-200 status returns null', () async {
    await seedAccountId('account-1');
    await seedPairedLaptop('account-1', 'laptop-active');

    transport.status(500);

    final result = await RelayService.findLaptopDeviceIdForTesting(
      'token-1',
      get: transport.call,
    );

    expect(result, isNull);
  });
}
